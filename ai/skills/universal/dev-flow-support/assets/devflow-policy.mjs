#!/usr/bin/env node
// devflow-run-profiles-v1
// devflow-schema-v3-scopes-v1
// devflow-rigor-by-risk-v1
// devflow-finder-evidence-v1
// devflow-session-defaults-v1
// devflow-finder-models-v1
// dev-flow-capability: merge-base-absent-v1
// (The marker trusted callers select a governing copy by — dev-flow-support
// SKILL.md, step 0, "First adoption". Keep the line exact.)
//
// devflow-policy.mjs — the shared v2 `.devflow.toml` reader.
//
// Every Dev flow v2 consumer (the exit script, the round-push broker, the
// integrator, the stage skills) resolves policy through this one module
// rather than parsing TOML itself, so shape refusal and resolution never
// drift between consumers (design.md decision 13). See
// openspec/changes/dev-flow-v2/specs/config/spec.md for the normative
// contract this implements, and AGENTS.md "Round caps are resolved, not
// stated here" / "Tier and strategy" for the legacy-repo policy this
// repository's OWN live .devflow.toml still uses (never operated under by
// this module — see "Shape detection" below).
//
// Usable as a CLI (`node devflow-policy.mjs resolve|detect ...`)
// or as a library (`import { resolvePolicy, detectShape } from
// "./devflow-policy.mjs"`), notably by dev-flow-exit.mjs and
// orchestrate/assets/consumer-pin-audit.sh.
//
// CLI exit codes (stable; orchestrate/assets/consumer-pin-audit.sh and the vendored
// stage skills branch on them, so treat them as the contract):
//
//   detect --policy <file>
//     0  the policy is schema_version 2 or 3 (shape `v2` or `v3`; a v3 file
//        carrying an older-shape marker is `mixed`). Detection reads shape
//        markers only; `resolve` decides whether the tables are valid.
//     1  it is not — a legacy, v1, mixed, or unknown shape. With --json the
//        `migration` field carries the one actionable refusal message
//        (`copier update`, the release to run it against, and the pin
//        guidance). `policy_schema_version` reports whatever version the
//        POLICY declares, which is null only when it declares no positive
//        integer `schema_version` at all — a shape this reader cannot
//        operate under (say version 4) is still reported as that version,
//        so a caller can tell "no version" from "a version I refuse".
//        Without --json the same message goes to stderr.
//     2  usage error, or the file could not be read or parsed as TOML
//
//   resolve --policy <file> [...]
//     0  resolved, with no cross-validation errors
//     1  refused: an operating shape that is neither v2 nor v3, an
//        undecodable merge base, an invalid v2 or v3 policy, an option the
//        governing shape does not take (--run against v3; --profile, --lanes auto,
//        --orchestration-rigor, --risk-at-start,
//        --risk-accepted, --risk-decrease-confirmed or --finder-evidence against anything but
//        v3), or a hard
//        cross-validation error
//     2  usage error (including a malformed tier input), or a file could not
//        be read or parsed. A --policy path with no entry in an existing
//        directory resolves the built-in fallback. A dangling symlink, or a
//        parent that is missing, dangling or not a directory, exits 2.
//     3  resolved, but cross-validation was indeterminate, or the issue's
//        derived Tier could not be computed where it decides the implementer.
//        A valid schema v3 policy still exits 3 (harmon-devkit#2261):
//        its output is the `orchestration` and `run` scopes plus the `batch`
//        and `batch_pr` blocks (harmon-devkit#2266), every value a
//        { value, source } pair, and full registry cross-validation and tier
//        offsets are not resolved yet (see resolveV3). Its gate tables are
//        resolved (harmon-devkit#2265, see resolveV3Gates): a target the
//        selected cadence names that is not in the Taskfile list exits 1.
//        Its rigor follows the issue's Risk as of the orchestration's start
//        (harmon-devkit#2262), reported under `run.risk` and `exceptions`.
//        A stage entry point (resolveStagePolicy) stops on that as
//        indeterminate rather than refusing the file (harmon-devkit#2268).
//
//   The tier inputs (--rigor-source, --tier-overrides, --tier-labels, --risk,
//   --complexity, --stored-tier, --pinned-tier, --pin-marker-trusted,
//   --pin-value-trusted) and the `tier_matrix`/`issue_tier`/`pin`/
//   `disclosures`/`warnings` output are harmon-init's (#1475), ported here by
//   harmon-devkit#1248 and held to the same answers by the vendored
//   conformance corpus `.devflow-conformance-v2.json` beside this file.

import { lstatSync, readFileSync, readdirSync, realpathSync, statSync } from "node:fs";
import { execFileSync, spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { isDeepStrictEqual } from "node:util";
import { createHash } from "node:crypto";
import path from "node:path";
import { parseToml, TomlError } from "./lib/toml-lite.mjs";

export class PolicyError extends Error {}

const ROUND_KEYS = ["challenge", "review", "integration", "remediation", "min_rounds", "wall_clock_min"];
export const FULL_GATE_RUNS_MIN = 1;
export const FULL_GATE_RUNS_MAX = 100;
export const MAX_CONCURRENT_FULL_GATES_MIN = 1;
export const MAX_CONCURRENT_FULL_GATES_MAX = 100;
const GATE_BUDGET_CAPABILITY_MARKER = "devflow-gate-budget-v1";
const GATE_BUDGET_OPTIONS = ["full-gate-runs", "max-concurrent-full-gates"];
const BREADTH_KEYS = ["max_agent_runs", "max_parallel_agents", "max_in_flight"];
const GATE_KEYS = ["round_code", "round_docs", "secret_scan", "pre_pr"];
const RUN_GATE_KEYS = [...GATE_KEYS, "docs_only_paths"];
const RUN_PROFILE_KEYS = ["rigor", "breadth", "strategy", "gates"];
const ROLES = ["orchestrator", "implementer", "challenger", "reviewer", "integrator"];
const CONFIDENCE_STAGES = ["challenge", "review"];
const STAGES = ["implement", "challenge", "review", "integration"];
const PRE_PR_STAGES = new Set(["implement", "challenge", "review"]);
// [stage.integration].review_trigger (harmon-init#1571): WHEN the integration
// stage requests its PR-side reviews relative to CI on the head. Timing only —
// it never adds or removes a finder, and never suppresses or adds a cycle the
// resolved [rounds.*] policy decides. Absent resolves to the first value, the
// serial order (wait for CI green, then request).
const REVIEW_TRIGGERS = ["after-ci", "with-push", "after-ci-first"];
const DEFAULT_REVIEW_TRIGGER = REVIEW_TRIGGERS[0];
// The keys a [stage.<name>] table may carry. review_trigger is integration's
// alone: no other stage requests a review on a PR, so the key anywhere else is
// a misplaced setting, not a no-op.
const STAGE_KEYS = ["finders", "finder_fallbacks", "pool"];
// Per-finder model and effort (harmon-devkit#942). The effort vocabulary is
// the one scripts/codex-review.sh --reasoning shares with every harness that
// has an effort axis; `max`/`ultra` stay CLI-only escapes, never policy.
const FINDER_EFFORTS = Object.freeze(["low", "medium", "high", "xhigh"]);
const FINDER_SETTING_KEYS = ["model", "effort"];
const FINDER_SLUG_RE = /^[a-z0-9]+(?:-[a-z0-9]+)*$/;
// A registry model LINE slug (`astra`, `coder-plus`), never a harness CLI id.
const MODEL_SLUG_RE = /^[a-z0-9][a-z0-9.-]*$/;
const PREDICATES = new Set(["no_gating_findings", "provenance_share", "count_rising", "repeat_after_fix"]);
// specs/config/spec.md "Rigor uses the revised six-level ladder": rigor_order
// SHALL be exactly this list, weakest to strongest — not merely a nonempty
// array containing the selected level (review round 3, confirmed).
const CANONICAL_RIGOR_ORDER = Object.freeze(["cursory", "light", "standard", "thorough", "deep", "forensic"]);
// specs/dev-flow-v2.md "Convergence model v0" § Finding fields: `class ∈
// design | correctness | consistency | hardening | nit` — the same enum
// ai/schemas/result*.schema.json ships for `finding.class`.
const FINDING_CLASSES = new Set(["design", "correctness", "consistency", "hardening", "nit"]);

// A cap, floor, or breadth ceiling is read from branch-controlled TOML and
// used directly as a loop bound (challenge round 3, confirmed): unvalidated
// it accepts negatives (a negative cap reads as "reached before any round
// ran"), fractions, NaN, and Infinity. Every numeric policy value that gates
// a round or a resource ceiling must be a plain non-negative integer.
function requireNonNegativeInt(value, label, errorPath) {
  if (!Number.isInteger(value) || value < 0) {
    throw new PolicyError(`${errorPath}: "${label}" must be a non-negative integer, got ${JSON.stringify(value)}`);
  }
}

function requireBoundedPositiveInt(value, min, max, label, errorPath) {
  if (!Number.isInteger(value) || value < min || value > max) {
    throw new PolicyError(`${errorPath}: "${label}" must be an integer between ${min} and ${max}, got ${JSON.stringify(value)}`);
  }
}

// Built-in defaults supplied only on the historical merge-base decode path
// (legacy/v1 → v2), per the 2026-09-02 lane addenda: the decoder's scope is
// an INVARIANT, not a field list — every merge-base-protected value
// (defaults, rounds, breadth, convergence, gates, roles, stages, strategy,
// tier_order) resolves from the older copy's own semantics (only `rounds`
// and the rigor level name qualify) or from these built-in defaults, NEVER
// from the branch's v2 copy. Where the older shape has no equivalent
// concept at all (breadth, convergence predicates, roles, stages), the
// built-in default below is the only admissible source — decodeHistoricalPolicy()
// never reads those fields from `doc` (the branch copy) to fill the gap.
// These are this module's own documented choice, not a value copied from
// any spec text except where cited — see "## Deferred findings" in the
// shipping PR.
const BUILTIN_GATE_DEFAULTS = {
  round_code: "verify",
  round_docs: "check",
  secret_scan: "security:secrets",
  pre_pr: "security",
  docs_only_paths: ["**/*.md", "docs/**"],
  max_concurrent_full_gates: null,
};
// Legacy/v1 shapes have no [rounds].remediation or .wall_clock_min at all
// (remediation is a v2-only finer split of what legacy calls "shepherd";
// wall_clock_min is new in v2 outright). Built-in fallbacks, documented for
// the same reason as the gate defaults above.
const BUILTIN_REMEDIATION_FALLBACK = (integrationCap) => integrationCap;
const BUILTIN_WALL_CLOCK_MIN_FALLBACK = 240;
// No legacy/v1 equivalent of [breadth.*] exists at all (breadth is a v2-only
// axis separating horizontal scale from vertical round appetite —
// design.md decision 2). Default to 8 runs, 3 Working lanes and 9 in-flight
// lanes: the in-flight allowance is three times the Working cap.
const BUILTIN_BREADTH_DEFAULT = Object.freeze({ policy: "builtin-default", max_agent_runs: 8, max_parallel_agents: 3, max_in_flight: 9 });
// tier_order is a spec-pinned constant (specs/dev-flow-v2.md § Configuration:
// "tier_order is micro → economy → standard → frontier → apex and is the
// only definition of one-rung escalation"), not a per-repo choice — using it
// here is citing the spec, not inventing a default.
//
// The bottom rung was renamed from `local` to `micro` (harmon-devkit#2518):
// it names a capability, the smallest qualified model, hosted or
// self-hosted; where a model runs is a harness fact. `local` is a deprecated
// ALIAS for a transition window, and the rule is: a policy's declared
// tier_order names the bottom rung, and the other spelling, wherever it
// appears, is an alias for that rung. A policy still declaring the previous
// ladder therefore resolves exactly as it always did. The alias is removed by
// harmon-devkit#2521. tier-inputs.mjs imports these, so the
// consumer and the reader cannot disagree about the ladder or the alias.
const BOTTOM_TIER = "micro";
const BOTTOM_TIER_ALIAS = "local";
export const BUILTIN_TIER_ORDER = Object.freeze([BOTTOM_TIER, "economy", "standard", "frontier", "apex"]);
export const LEGACY_TIER_ORDER = Object.freeze([BOTTOM_TIER_ALIAS, ...BUILTIN_TIER_ORDER.slice(1)]);
export const BOTTOM_TIER_SPELLINGS = Object.freeze([BOTTOM_TIER, BOTTOM_TIER_ALIAS]);

function sameLadder(a, b) {
  return Array.isArray(a) && a.length === b.length && a.every((v, i) => v === b[i]);
}

// True for exactly the two accepted ladders: the canonical one and the
// previous one with `local` at the bottom.
export function isAcceptedTierOrder(order) {
  return sameLadder(order, BUILTIN_TIER_ORDER) || sameLadder(order, LEGACY_TIER_ORDER);
}

// The bottom-rung spelling a ladder does NOT declare, or null for a ladder
// whose bottom rung is neither spelling.
export function tierAliasOf(ladder) {
  const bottom = Array.isArray(ladder) ? ladder[0] : undefined;
  if (bottom === BOTTOM_TIER) return BOTTOM_TIER_ALIAS;
  if (bottom === BOTTOM_TIER_ALIAS) return BOTTOM_TIER;
  return null;
}

// A tier value in the spelling `ladder` declares: the other bottom-rung
// spelling becomes the ladder's bottom rung, and every other value is
// returned unchanged.
export function canonicalTier(value, ladder) {
  const alias = tierAliasOf(ladder);
  return alias !== null && value === alias ? ladder[0] : value;
}

// Two tier values name the same rung: equal, or the two bottom spellings.
function sameTier(a, b) {
  return a === b || (BOTTOM_TIER_SPELLINGS.includes(a) && BOTTOM_TIER_SPELLINGS.includes(b));
}

function tierAliasMessage(value, ladder, where) {
  return `${where} names "${value}", which this policy's tier_order spells "${ladder[0]}"; it resolves as "${ladder[0]}" (the bottom rung was renamed from "${BOTTOM_TIER_ALIAS}" to "${BOTTOM_TIER}", and "${BOTTOM_TIER_ALIAS}" is a deprecated alias)`;
}

// Refuse a tier_order that is not one of the two accepted ladders, always
// naming the canonical one.
function requireAcceptedTierOrder(tierOrder) {
  if (isAcceptedTierOrder(tierOrder)) return;
  const canonical = `[${BUILTIN_TIER_ORDER.join(", ")}]`;
  const got = Array.isArray(tierOrder) ? `, got [${tierOrder.join(", ")}]` : "";
  if (Array.isArray(tierOrder) && BOTTOM_TIER_SPELLINGS.every((s) => tierOrder.includes(s))) {
    throw new PolicyError(
      `policy's tier_order names both "${BOTTOM_TIER}" and "${BOTTOM_TIER_ALIAS}", which are one rung ("${BOTTOM_TIER_ALIAS}" is the deprecated alias of "${BOTTOM_TIER}"); it must be exactly ${canonical} (weakest to strongest)${got}`,
    );
  }
  throw new PolicyError(
    `policy's tier_order must be exactly ${canonical} (weakest to strongest; "${BOTTOM_TIER_ALIAS}" in place of "${BOTTOM_TIER}" is accepted as a deprecated alias)${got}`,
  );
}
// The issue-classification scales the [tier.matrix] is keyed by
// (ADR 2026-09-30 D2): rows are Complexity, columns Risk. Like tier_order they
// are vocabulary, not a per-repo choice; only the cells are retunable.
export const RISK_SCALE = Object.freeze(["trivial", "low", "medium", "high", "critical"]);
export const COMPLEXITY_SCALE = Object.freeze(["xs", "s", "m", "l", "xl"]);
// `adaptive` was a tier value until ADR 2026-09-30 D8 retired it. It is named
// here only so the reader can say "retired" rather than "unknown" about it.
const RETIRED_TIER = "adaptive";
// The no-policy fallback is the stable, deliberately small vocabulary promised
// by AGENTS.md: standard rigor plus plan strategy. Keep these values independent
// of the branch policy so deleting or weakening .devflow.toml cannot rewrite the
// fallback that a trusted copy of this reader applies. Vendored from
// harmon-init 81bbe787 (harmon-devkit#1248) — the same values its reader
// applies, so the shared conformance corpus resolves identically here.
const BUILTIN_ABSENT_ROUNDS = Object.freeze({
  policy: "builtin:standard",
  challenge: 3,
  review: 3,
  integration: 4,
  // Derived, never authored — see resolveRounds's integration_exempt comment.
  integration_exempt: 4,
  remediation: 4,
  min_rounds: 1,
  wall_clock_min: 720,
  full_gate_runs: null,
  shared_budget: false,
});
const BUILTIN_ABSENT_BREADTH = Object.freeze({
  policy: "builtin:standard",
  max_agent_runs: 6,
  max_parallel_agents: 3,
  max_in_flight: 9,
});
const BUILTIN_ABSENT_STRATEGY = Object.freeze({
  name: "plan",
  topology: "single-agent",
  planning: "explicit",
  delegation: "optional",
  human_gates: [],
  description: "Built-in plan strategy",
});
// The v0 predicate catalog exactly as specs/dev-flow-v2.md § "Convergence
// model v0" ships it as its own worked example — legacy/v1 have no
// [convergence] table at all, so this is the built-in default rather than
// something decoded from either older shape.
const BUILTIN_CONVERGENCE_DEFAULT = Object.freeze({
  converged: { kind: "all", list: [{ predicate: "no_gating_findings" }] },
  diverging: {
    kind: "any",
    list: [
      { predicate: "count_rising", increases: 2 },
      { predicate: "repeat_after_fix" },
      { predicate: "provenance_share", min: 0.5, exclude_classes: ["design"] },
    ],
  },
  overridden: false,
});
// specs/dev-flow-v2.md § Configuration's own "shipped baselines" for the
// five roles' tiers ("orchestrator apex, implementer standard, challenger
// frontier, reviewer standard, and integrator economy") — legacy/v1 tier
// concepts ([tier.*] family maps, default_tier) are not structurally
// equivalent to v2's per-role [role.<slug>] baseline, so this is the
// built-in default rather than a decoded value. families/harnesses are
// empty: "finders" and "roles" are both named in the addenda as having no
// legacy/v1 equivalent, and no registry-independent default family exists —
// cross-validation against a registry (when supplied) reports the resulting
// unresolvable family honestly rather than inventing one.
const BUILTIN_ROLE_TIER_DEFAULTS = Object.freeze({
  orchestrator: "apex",
  implementer: "standard",
  challenger: "frontier",
  reviewer: "standard",
  integrator: "economy",
});
// No legacy/v1 equivalent of [stage.*] exists. An empty finder set is the
// built-in default; dev-flow-exit.mjs treats an empty resolved
// finders[] as "no configured authority" and falls back to the observed
// passes' own slots for logical-round assembly rather than trivially
// treating every round as complete.
function builtinStagesDefault() {
  const result = {};
  for (const stage of STAGES) result[stage] = { finders: [], finder_fallbacks: [], pool: null };
  result.integration.review_trigger = DEFAULT_REVIEW_TRIGGER;
  return result;
}
function builtinRolesDefault() {
  const result = {};
  for (const [role, tier] of Object.entries(BUILTIN_ROLE_TIER_DEFAULTS)) {
    result[role] = { tier, source: "builtin-default", families: [], harnesses: [] };
  }
  return result;
}
// No legacy/v1 equivalent of [strategy.*] exists. The simplest, safest
// topology (a single accountable lead, no delegation) is the built-in
// default.
const BUILTIN_STRATEGY_DEFAULT = Object.freeze({
  name: "builtin-default",
  topology: "single-agent",
  planning: "inline",
  delegation: "none",
});

// ── Session defaults — orchestrate start-of-session intake defaults (#2511) ──
// Optional [session_defaults] table governing how an orchestration session
// behaves around the execution policy (dispatch order, slot refill, mid-session
// additions, usage-limit behavior, follow-up filing, additive always-ask
// triggers, lane permission prompts, escalation channel, post-merge teardown,
// retro, status board posting cadence, and status board style).
//
// Session behavior only — never gates: no key or value here may skip a
// deterministic gate, a handoff-check condition, or a mandatory human approval.
// Enumerations are closed so gate-bypassing or approval-skipping settings
// (such as a permission prompt mode that widens to always-allow, or removing
// mandatory human approvals from always_ask) are unrepresentable and refused.
//
// An operator's per-slate intake answer overrides these defaults (and any
// off-default selection is disclosed in the PR body). Under the merge-base
// rule, a branch editing [session_defaults] is governed by the merge-base
// copy once a reader that knows [session_defaults] is the merge-base reader.
export const SESSION_DEFAULT_ENUMS = Object.freeze({
  dispatch_order: Object.freeze([
    "orchestrator-choice",
    "highest-impact",
    "largest",
    "smallest",
    "priority-labels",
    "as-listed",
  ]),
  mid_session_additions: Object.freeze(["none", "same-milestone", "any-ready", "ask"]),
  on_usage_limit: Object.freeze(["pause-until-reset", "switch-family", "wrap-up"]),
  follow_up_filing: Object.freeze(["required-only", "anything-useful", "ask-each-time"]),
  always_ask: Object.freeze([
    "scope-changes",
    "cap-overrides",
    "fence-expansions",
    "family-fallback",
    "follow-up-issues",
    "off-default-rigor",
  ]),
  lane_permission_prompts: Object.freeze(["single-approval-only", "ask-operator"]),
  escalation_channel: Object.freeze(["chat-only", "push-notification"]),
  status_board_style: Object.freeze(["combined", "table-only", "cards-only"]),
});

// Mandatory human approvals that always_ask may extend, never remove.
export const SESSION_DEFAULT_MANDATORY_ALWAYS_ASK = Object.freeze(["scope-changes", "cap-overrides"]);

export const SESSION_DEFAULT_BOUNDS = Object.freeze({
  status_board_cadence_minutes: Object.freeze({ min: 1, max: 1440 }),
});

export const SESSION_DEFAULT_TEARDOWN_KEYS = Object.freeze(["branches", "worktrees", "tabs"]);

export const DEFAULT_SESSION_DEFAULTS = Object.freeze({
  dispatch_order: "orchestrator-choice",
  refill_freed_slot: true,
  mid_session_additions: "same-milestone",
  on_usage_limit: "pause-until-reset",
  follow_up_filing: "required-only",
  always_ask: Object.freeze(["scope-changes", "cap-overrides"]),
  lane_permission_prompts: "single-approval-only",
  escalation_channel: "push-notification",
  teardown_after_merge: Object.freeze({
    branches: true,
    worktrees: true,
    tabs: true,
  }),
  run_retro: true,
  status_board_cadence_minutes: 30,
  status_board_style: "combined",
});

const SESSION_DEFAULT_KEYS = Object.freeze(Object.keys(DEFAULT_SESSION_DEFAULTS));
const SESSION_DEFAULT_KEY_SET = new Set(SESSION_DEFAULT_KEYS);
const SESSION_DEFAULT_TEARDOWN_KEY_SET = new Set(SESSION_DEFAULT_TEARDOWN_KEYS);
const SESSION_DEFAULT_SCALAR_ENUM_KEYS = Object.freeze([
  "dispatch_order",
  "mid_session_additions",
  "on_usage_limit",
  "follow_up_filing",
  "lane_permission_prompts",
  "escalation_channel",
  "status_board_style",
]);
const SESSION_DEFAULT_BOOL_KEYS = Object.freeze(["refill_freed_slot", "run_retro"]);
const SESSION_DEFAULT_BOUNDED_INT_KEYS = Object.freeze(["status_board_cadence_minutes"]);
const RETIRED_RESOLVED_SESSION_DEFAULT_KEYS = new Set([
  "end_condition",
  "end_merge_ready_count",
  "end_wall_clock_minutes",
]);

function formatUnknownKeys(keys) {
  return keys
    .map((key) =>
      JSON.stringify(key).replace(
        /[^\x20-\x7E]/g,
        (ch) => `\\u${ch.charCodeAt(0).toString(16).padStart(4, "0")}`,
      ),
    )
    .join(", ");
}

function defaultSessionDefaults() {
  return {
    ...DEFAULT_SESSION_DEFAULTS,
    always_ask: [...DEFAULT_SESSION_DEFAULTS.always_ask],
    teardown_after_merge: { ...DEFAULT_SESSION_DEFAULTS.teardown_after_merge },
  };
}

/**
 * Validate and resolve the optional `[session_defaults]` table.
 * Absent table or absent keys resolve to DEFAULT_SESSION_DEFAULTS.
 * Unknown keys, wrong types, out-of-range values, invalid cross-key pairings,
 * duplicate list entries, or attempts to remove mandatory human approvals throw
 * PolicyError.
 */
export function resolveSessionDefaults(doc) {
  const resolved = defaultSessionDefaults();
  if (!doc || !Object.hasOwn(doc, "session_defaults")) {
    return resolved;
  }
  const table = doc.session_defaults;
  if (!isPlainTable(table)) {
    throw new PolicyError("[session_defaults] must be a table");
  }
  const unknownKeys = Object.keys(table).filter((key) => !SESSION_DEFAULT_KEY_SET.has(key));
  if (unknownKeys.length > 0) {
    throw new PolicyError(
      `[session_defaults] contains unknown key(s): ${formatUnknownKeys(unknownKeys)}; allowed keys are [${SESSION_DEFAULT_KEYS.join(", ")}]`,
    );
  }
  for (const key of SESSION_DEFAULT_SCALAR_ENUM_KEYS) {
    if (!Object.hasOwn(table, key)) continue;
    const value = table[key];
    const allowed = SESSION_DEFAULT_ENUMS[key];
    if (typeof value !== "string" || !allowed.includes(value)) {
      throw new PolicyError(
        `[session_defaults].${key} must be one of [${allowed.join(", ")}], got ${JSON.stringify(value)}`,
      );
    }
    resolved[key] = value;
  }
  for (const key of SESSION_DEFAULT_BOOL_KEYS) {
    if (!Object.hasOwn(table, key)) continue;
    const value = table[key];
    if (typeof value !== "boolean") {
      throw new PolicyError(`[session_defaults].${key} must be a boolean, got ${JSON.stringify(value)}`);
    }
    resolved[key] = value;
  }
  for (const key of SESSION_DEFAULT_BOUNDED_INT_KEYS) {
    if (!Object.hasOwn(table, key)) continue;
    const value = table[key];
    const { min, max } = SESSION_DEFAULT_BOUNDS[key];
    if (typeof value !== "number" || !Number.isInteger(value) || value < min || value > max) {
      throw new PolicyError(
        `[session_defaults].${key} must be an integer between ${min} and ${max}, got ${JSON.stringify(value)}`,
      );
    }
    resolved[key] = value;
  }
  if (Object.hasOwn(table, "always_ask")) {
    const value = table.always_ask;
    if (!Array.isArray(value)) {
      throw new PolicyError(`[session_defaults].always_ask must be an array of strings, got ${JSON.stringify(value)}`);
    }
    const allowed = SESSION_DEFAULT_ENUMS.always_ask;
    const seen = new Set();
    for (const item of value) {
      if (typeof item !== "string" || !allowed.includes(item)) {
        throw new PolicyError(
          `[session_defaults].always_ask entries must be from [${allowed.join(", ")}], got ${JSON.stringify(item)}`,
        );
      }
      if (seen.has(item)) {
        throw new PolicyError(`[session_defaults].always_ask contains duplicate entry ${JSON.stringify(item)}`);
      }
      seen.add(item);
    }
    const missingMandatory = SESSION_DEFAULT_MANDATORY_ALWAYS_ASK.filter((req) => !seen.has(req));
    if (missingMandatory.length > 0) {
      throw new PolicyError(
        `[session_defaults].always_ask cannot remove mandatory human approvals; missing: ${missingMandatory.join(", ")}`,
      );
    }
    resolved.always_ask = [...value];
  }
  if (Object.hasOwn(table, "teardown_after_merge")) {
    const sub = table.teardown_after_merge;
    if (!isPlainTable(sub)) {
      throw new PolicyError("[session_defaults].teardown_after_merge must be a table");
    }
    const unknownSubKeys = Object.keys(sub).filter((key) => !SESSION_DEFAULT_TEARDOWN_KEY_SET.has(key));
    if (unknownSubKeys.length > 0) {
      throw new PolicyError(
        `[session_defaults].teardown_after_merge contains unknown key(s): ${formatUnknownKeys(unknownSubKeys)}; ` +
          `allowed keys are [${SESSION_DEFAULT_TEARDOWN_KEYS.join(", ")}]`,
      );
    }
    for (const key of SESSION_DEFAULT_TEARDOWN_KEYS) {
      if (!Object.hasOwn(sub, key)) continue;
      if (typeof sub[key] !== "boolean") {
        throw new PolicyError(
          `[session_defaults].teardown_after_merge.${key} must be a boolean, got ${JSON.stringify(sub[key])}`,
        );
      }
      resolved.teardown_after_merge[key] = sub[key];
    }
    if (resolved.teardown_after_merge.branches && !resolved.teardown_after_merge.worktrees) {
      throw new PolicyError(
        "[session_defaults].teardown_after_merge cannot set branches = true when worktrees = false (a branch checked out in a retained worktree cannot be deleted)",
      );
    }
  }
  return resolved;
}

/**
 * Resolve the documented fallback used only when .devflow.toml is absent
 * (AGENTS.md: "use the reader's built-in fallback only when the policy file
 * is absent"). A present-but-unreadable or malformed file is never absent —
 * the CLI still refuses it. Here the DERIVED Tier is recorded but inert;
 * a pin, a tier:<role>:* label, and an operator tier still apply
 * (applyTierInputs; corpus case absent-policy-classified-issue-keeps-an-honored-pin).
 */
export function resolveAbsentPolicy({
  rigor: requestedRigor,
  rigorSource,
  strategy: requestedStrategy,
  strategySource,
  breadth: requestedBreadth,
  run: requestedRun,
  ...limits
} = {}) {
  if (requestedRun !== undefined) {
    throw new PolicyError("named run selection is unavailable without .devflow.toml");
  }
  if (requestedRigor !== undefined && requestedRigor !== "standard") {
    throw new PolicyError(
      `requested rigor ${JSON.stringify(requestedRigor)} is unavailable without .devflow.toml; the built-in fallback supports only "standard"`,
    );
  }
  if (requestedStrategy !== undefined && requestedStrategy !== "plan") {
    throw new PolicyError(
      `requested strategy ${JSON.stringify(requestedStrategy)} is unavailable without .devflow.toml; the built-in fallback supports only "plan"`,
    );
  }

  if (requestedBreadth !== undefined) {
    throw new PolicyError("explicit breadth selection is unavailable without .devflow.toml");
  }

  const roles = builtinRolesDefault();
  roles.orchestrator.tier = "frontier";
  roles.implementer.tier = "standard";
  roles.challenger.tier = "frontier";
  roles.reviewer.tier = "standard";
  roles.integrator.tier = "economy";

  return applySessionLimits({
    source: "built-in-fallback",
    rigor: {
      level: "standard",
      order: ["standard"],
      tier_escalation: false,
      chosen_by: requestedRigor === undefined ? null : (rigorSource ?? "operator"),
    },
    rounds: { ...BUILTIN_ABSENT_ROUNDS },
    breadth: { ...BUILTIN_ABSENT_BREADTH, chosen_by: null },
    spend: { policy: null, max_tokens: null, max_usd: null, status: "UNENFORCED" },
    gates: { ...BUILTIN_GATE_DEFAULTS, source: "builtin-default" },
    convergence: {
      converged: { ...BUILTIN_CONVERGENCE_DEFAULT.converged },
      diverging: { ...BUILTIN_CONVERGENCE_DEFAULT.diverging },
      overridden: false,
    },
    tier_order: [...BUILTIN_TIER_ORDER],
    roles,
    stages: builtinStagesDefault(),
    strategy: {
      ...BUILTIN_ABSENT_STRATEGY,
      human_gates: [],
      chosen_by: requestedStrategy === undefined ? null : (strategySource ?? "operator"),
    },
    session_defaults: defaultSessionDefaults(),
    // Empty role/stage preferences are intentional when no policy exists;
    // crossValidate uses this marker to distinguish them from a malformed v2
    // policy that silently omitted all executable actors.
    decodedFrom: "absent",
  }, limits);
}

// ---------------------------------------------------------------------------
// Shape detection
// ---------------------------------------------------------------------------

/**
 * Detect which `.devflow.toml` shape a parsed document is, from controlling
 * markers only (never [tier.*], which can occur in either older shape).
 * Returns { shape: "v3"|"v2"|"v1"|"legacy"|"mixed"|"unknown", markers: string[] }.
 */
export function detectShape(doc) {
  const hasV2 = doc.schema_version === 2;

  const rigorTable = doc.rigor && typeof doc.rigor === "object" ? doc.rigor : {};
  const rigorLevels = Object.keys(rigorTable);

  const hasRigorOrder = Array.isArray(doc.rigor_order);
  const hasReviewTables = !!(doc.review && typeof doc.review === "object" && Object.keys(doc.review).length > 0);
  // A scalar [rigor] entry is malformed, never a marker: resolve refuses it.
  const hasReviewPointer = rigorLevels.some((l) => isPlainTable(rigorTable[l]) && typeof rigorTable[l].review === "string");
  const v1Markers = [];
  if (hasRigorOrder) v1Markers.push("rigor_order");
  if (hasReviewTables) v1Markers.push("[review.*]");
  if (hasReviewPointer) v1Markers.push("[rigor.<level>].review pointer");
  const hasV1 = hasRigorOrder && hasReviewTables && hasReviewPointer;

  const directCapFields = ["challenge", "review", "shepherd", "min_rounds"];
  const hasDirectCaps = rigorLevels.some((l) => {
    const level = rigorTable[l];
    return isPlainTable(level) && directCapFields.every((f) => typeof level[f] === "number");
  });
  // Any ONE direct-cap field — not only a complete four-field set — is
  // itself a legacy marker for the mixed-with-v2 check below. Shepherd-
  // stage cloud finding (round 2, about round 1's own single-stray-marker
  // fix), confirmed: hasDirectCaps requires all four fields together, so a
  // lone `challenge = 99` under a v2 [rigor.standard] registered as no
  // marker at all — an incomplete legacy marker set at the level of
  // individual fields, exactly what specs/config/spec.md's "incomplete"
  // text already covers, not only a complete alternate-shape table.
  // Presence, not value type: a wrong-typed legacy cap (`challenge = "3"`)
  // is exactly as much a marker as a correctly-typed one — shepherd-stage
  // cloud finding (round 4), confirmed: requiring `typeof === "number"`
  // here meant `detect` reported pure v2 for a partially-migrated file
  // whose stray legacy field happened to be malformed, silently ignoring
  // it rather than refusing the file as mixed/incomplete. Value-type
  // validation for a GENUINE v2 field is a separate, already-enforced
  // concern (resolveRounds's own numeric-type checks); this is only about
  // whether the marker is present at all.
  const hasAnyDirectCapField = rigorLevels.some((l) => {
    const level = rigorTable[l];
    return isPlainTable(level) && directCapFields.some((f) => f in level);
  });
  const hasDefaultMethod = typeof doc.default_method === "string";
  const hasMethodTable = !!(doc.method && typeof doc.method === "object");
  const legacyMarkers = [];
  if (hasAnyDirectCapField) legacyMarkers.push("[rigor.<level>] direct cap field(s) (challenge/review/shepherd/min_rounds)");
  if (hasDefaultMethod) legacyMarkers.push("default_method");
  if (hasMethodTable) legacyMarkers.push("[method]");
  const hasLegacy = hasDirectCaps && hasDefaultMethod && hasMethodTable;

  // specs/config/spec.md: "A mixed OR INCOMPLETE marker set SHALL be
  // rejected... not guessed into either shape" — review round 3 closed the
  // COMPLETE-old-shape-alongside-v2 case, but a single coexisting older
  // marker is exactly the spec's "incomplete" case too, not only "every
  // marker of some other complete shape." Shepherd-stage cloud finding,
  // confirmed: checking hasV1/hasLegacy (each requiring ALL of that
  // shape's own markers) let a lone stray marker — e.g. `default_method`
  // alone, with neither direct caps nor a `[method]` table — coexist with
  // `schema_version = 2` and still resolve as pure v2, even though the
  // file literally carries markers from two different shape vocabularies
  // at once. `rigor_order` is the one exception: v2 itself REQUIRES it
  // (resolveRigorLevel), so its mere presence can never signal v1 the way
  // `[review.*]`/the `.review` pointer genuinely do — counting it here
  // would make every valid v2 policy "mixed" (self-caught in this same
  // fix: the hand-rolled test-dev-flow-exit.sh breadth-shortfall check
  // constructs a v2 policy and immediately hit exactly this).
  const hasV1ExclusiveMarker = hasReviewTables || hasReviewPointer;
  if (hasV2 && (hasV1ExclusiveMarker || legacyMarkers.length > 0)) {
    return { shape: "mixed", markers: ["schema_version = 2", ...v1Markers, ...legacyMarkers] };
  }
  if (hasV2) return { shape: "v2", markers: ["schema_version = 2"] };
  // Schema v3 under the same rule (harmon-devkit#2268): a stray older marker
  // makes it mixed. Whether its tables are valid v3 is resolveV3's question,
  // not a shape marker's — a v2 key moved in v3 is refused there by name.
  if (doc.schema_version === V3_POLICY_SCHEMA_VERSION) {
    if (hasV1ExclusiveMarker || legacyMarkers.length > 0) {
      return { shape: "mixed", markers: ["schema_version = 3", ...v1Markers, ...legacyMarkers] };
    }
    return { shape: "v3", markers: ["schema_version = 3"] };
  }
  if (hasV1 && hasLegacy) return { shape: "mixed", markers: [...v1Markers, ...legacyMarkers] };
  if (hasV1) return { shape: "v1", markers: v1Markers };
  if (hasLegacy) return { shape: "legacy", markers: legacyMarkers };

  const partial = [...v1Markers, ...legacyMarkers];
  return { shape: "unknown", markers: partial };
}

// The policy schema version every Dev flow v2 consumer operates under, and
// the harmon-init release that first ships a `.devflow.toml` template of that
// shape (harmon-init#1081, delivered by harmon-init PRs #1159/#1167). Both are
// stated once, here, so the reader's refusal message, the consumer-pin audit
// (`orchestrate/assets/consumer-pin-audit.sh`), the vendored skills' `policy-contract.json`
// declarations, and docs/guides/skills-pin-policy.md cannot drift apart.
export const POLICY_SCHEMA_VERSION = 2;
export const V2_TEMPLATE_RELEASE = "harmon-init v4.43.0";

const V2_SHAPE_TABLES = "[rounds.*], [breadth.*], [gates], [convergence], [role.*], and [stage.*]";

// Two directions, because the two refusals ask different things of different
// people. The OPERATING refusal is the one an operator can act on right now,
// so it names the single command that migrates the file, the release to run it
// against, and what to do in the meantime — a consumer whose file has not
// migrated stays on its existing pre-v2 skills pin rather than advancing it
// (harmon-devkit#604). The HISTORICAL refusal is about a merge-base copy,
// which is immutable git history: telling an operator to `copier update` a
// commit that already happened would be nonsense, so it only names the shape.
const OPERATING_MIGRATION_DIRECTION =
  `run \`copier update\` against ${V2_TEMPLATE_RELEASE} or later, the release carrying the ` +
  // "migrate to schema_version" is also the phrase the shared conformance
  // runner (scripts/test-devflow-conformance.py, vendored from harmon-init)
  // reads as the `migration_required` diagnostic — keep it verbatim.
  `schema_version = 2 template, to migrate to schema_version = 2 (${V2_SHAPE_TABLES}); until it has migrated, keep ` +
  "`.skills-sync.yaml` pinned to the last pre-v2 skills release rather than advancing it";
const HISTORICAL_MIGRATION_DIRECTION = `it must be schema_version = 2 with ${V2_SHAPE_TABLES}`;

// A policy declaring a version ABOVE the supported one is not behind, it is
// ahead: telling its operator to `copier update` down to 2 is a downgrade that
// cannot restore compatibility. Codex cloud review round 2, confirmed — the
// earlier fix corrected only the pin audit's own branch, while `detect`,
// `resolve`, and every stage skill that echoes this message kept the wrong
// remedy.
const AHEAD_MIGRATION_DIRECTION =
  "this reader supports schema_version " +
  `${POLICY_SCHEMA_VERSION} and cannot operate a newer policy — upgrade the tooling ` +
  "(and the vendored skills, whose contracts must declare the policy's version) " +
  "rather than migrating the policy backwards";

// The exact older-shape (legacy or v1) keys a file carries, by the same
// markers detectShape counts — rigor_order excepted, since v2 and v3 require
// it. A mixed file's repair is removing these, so its refusal names them.
export function strayShapeKeys(doc) {
  const keys = [];
  const rigorTable = isPlainTable(doc?.rigor) ? doc.rigor : {};
  for (const [level, table] of Object.entries(rigorTable)) {
    if (!isPlainTable(table)) continue;
    for (const field of ["challenge", "review", "shepherd", "min_rounds"]) {
      if (field in table) keys.push(`[rigor.${level}].${field}`);
    }
  }
  // detectShape's [review.*] criterion is any non-empty object, an array too.
  if (isPlainTable(doc?.review)) keys.push(...Object.keys(doc.review).map((name) => `[review.${name}]`));
  else if (doc?.review && typeof doc.review === "object" && Object.keys(doc.review).length > 0) keys.push("review");
  if (typeof doc?.default_method === "string") keys.push("default_method");
  if (doc?.method && typeof doc.method === "object") keys.push("[method]");
  return keys;
}

export function shapeRefusalMessage(detection, { forOperating = true, declaredVersion = null, doc = null } = {}) {
  const markers = detection.markers.length > 0 ? detection.markers.join(", ") : "none";
  const scope = forOperating ? "the operating .devflow.toml" : "the merge-base .devflow.toml";
  // A mixed file that declares a version this reader reads is one repair away
  // from that version: name the stray keys rather than a migration or a
  // tooling upgrade (harmon-devkit#2268).
  const mixedReadable = detection.shape === "mixed" &&
    (declaredVersion === POLICY_SCHEMA_VERSION || declaredVersion === V3_POLICY_SCHEMA_VERSION);
  if (mixedReadable) {
    const stray = doc ? strayShapeKeys(doc) : [];
    // Never name what the declared version requires (schema_version, rigor_order).
    const removable = detection.markers.filter((m) => !m.startsWith("schema_version") && m !== "rigor_order");
    const named = (stray.length > 0 ? stray : removable).join(", ") || "none identified";
    const found = `it declares schema_version ${declaredVersion} but also carries older-shape (legacy or v1) keys: ${named}`;
    // A merge-base copy is history: it is named, never told to change.
    if (!forOperating) return `${scope} mixes shapes: ${found} (detected shape: mixed; markers found: ${markers})`;
    return `${scope} mixes shapes: ${found} — ` +
      `remove those keys to keep schema_version ${declaredVersion}; they mean nothing in it (detected shape: mixed; markers found: ${markers})`;
  }
  const ahead = !mixedReadable && Number.isInteger(declaredVersion) && declaredVersion > POLICY_SCHEMA_VERSION;
  const direction = ahead
    ? AHEAD_MIGRATION_DIRECTION
    : forOperating
      ? OPERATING_MIGRATION_DIRECTION
      : HISTORICAL_MIGRATION_DIRECTION;
  return `${scope} is not schema_version ${POLICY_SCHEMA_VERSION} (detected shape: ${detection.shape}; markers found: ${markers}) — ${direction}`;
}

/** The positive integer `schema_version` a document declares, else null. */
export function declaredSchemaVersion(doc) {
  return Number.isInteger(doc?.schema_version) && doc.schema_version > 0 ? doc.schema_version : null;
}

/** Require a v2 shape for the *operating* policy; throws PolicyError otherwise. */
export function requireOperatingV2(doc) {
  const detection = detectShape(doc);
  if (detection.shape !== "v2") {
    throw new PolicyError(
      shapeRefusalMessage(detection, { forOperating: true, declaredVersion: declaredSchemaVersion(doc), doc }),
    );
  }
  return detection;
}

// A schema v3 file is refused when it carries an older-shape key, before any
// resolution reads it — the same rule requireOperatingV2 applies to v2, so a
// mixed v3 candidate cannot pass under a merge base that governs.
function refuseMixedV3(doc, { forOperating = true } = {}) {
  const detection = detectShape(doc);
  if (detection.shape === "mixed") {
    throw new PolicyError(shapeRefusalMessage(detection, { forOperating, declaredVersion: declaredSchemaVersion(doc), doc }));
  }
}

// ---------------------------------------------------------------------------
// v2 resolution
// ---------------------------------------------------------------------------

function resolveRigorLevel(doc, requestedRigor) {
  const order = doc.rigor_order;
  if (!Array.isArray(order) || order.length === 0) {
    throw new PolicyError("policy has no rigor_order ranking");
  }
  // The ladder is a FIXED vocabulary and ordering (specs/config/spec.md),
  // not merely "any nonempty array containing the selected level" — review
  // round 3, confirmed: an arbitrary subset or reordering resolved
  // successfully as long as the requested/default level was present,
  // silently losing the contractually fixed strongest-wins ordering every
  // downstream tier/strategy/method resolution depends on.
  if (order.length !== CANONICAL_RIGOR_ORDER.length || order.some((v, i) => v !== CANONICAL_RIGOR_ORDER[i])) {
    throw new PolicyError(`policy's rigor_order must be exactly [${CANONICAL_RIGOR_ORDER.join(", ")}] (weakest to strongest), got [${order.join(", ")}]`);
  }
  // default_rigor is a REQUIRED top-level v2 field (specs/dev-flow-v2.md
  // "Top level: schema_version = 2, default_rigor, default_strategy, and
  // two rankings"), not merely a fallback consulted only when no override
  // is given — post-merge cloud review, confirmed: `requestedRigor ||
  // doc.default_rigor` short-circuited on ANY override, so a policy with a
  // missing or invalid default_rigor resolved successfully under
  // `--rigor standard` and then failed as soon as a later run had no
  // override. Validated independently of whether this call happens to
  // carry an override.
  if (!doc.default_rigor) throw new PolicyError("policy has no default_rigor");
  if (!order.includes(doc.default_rigor)) {
    throw new PolicyError(`policy's default_rigor "${doc.default_rigor}" is not in rigor_order (${order.join(", ")})`);
  }
  const level = requestedRigor || doc.default_rigor;
  if (!order.includes(level)) {
    throw new PolicyError(`rigor level "${level}" is not in rigor_order (${order.join(", ")})`);
  }
  const profile = doc.rigor?.[level];
  if (!profile || typeof profile !== "object") {
    throw new PolicyError(`rigor level "${level}" has no [rigor.${level}] table`);
  }
  return { level, profile, order };
}

function resolveRounds(doc, profile, levelName) {
  const policyName = profile.rounds;
  if (typeof policyName !== "string") {
    throw new PolicyError(`[rigor.${levelName}] has no "rounds" pointer`);
  }
  const table = doc.rounds?.[policyName];
  if (!table || typeof table !== "object") {
    throw new PolicyError(`[rounds.${policyName}] is missing (pointed to by [rigor.${levelName}])`);
  }
  const rounds = { policy: policyName };
  // remediation/wall_clock_min are required v2 fields here, not optional —
  // BUILTIN_REMEDIATION_FALLBACK/BUILTIN_WALL_CLOCK_MIN_FALLBACK exist for
  // decodeLegacyRounds/decodeV1Rounds's OWN separately-constructed rounds
  // object (neither of which calls this function at all), not for this,
  // the operating-v2-only path — this function has exactly one call site,
  // resolveV2. Shepherd-stage cloud finding (round 3), confirmed: the
  // comment's stated intent (fallback for historical decoding) never
  // matched the actual call graph, so a v2 rounds table missing either
  // field silently got a historical-decoder default instead of being
  // rejected, letting a typo change how many fixes or how much runtime is
  // permitted with no validation error.
  for (const key of ["challenge", "review", "integration", "min_rounds", "remediation", "wall_clock_min"]) {
    if (typeof table[key] !== "number") {
      throw new PolicyError(`[rounds.${policyName}] is missing numeric "${key}"`);
    }
    requireNonNegativeInt(table[key], key, `[rounds.${policyName}]`);
    rounds[key] = table[key];
  }
  // specs/config/spec.md: "The forensic rounds policy SHALL require at
  // least two rounds before the empty-round shortcut can end a confidence
  // stage" — review round 3, confirmed: forensic accepted min_rounds 0 or
  // 1 like any other level, letting its first empty round exit through the
  // shortcut the ladder's strongest level is specifically meant to forbid.
  // The floor is waived only when every reviewed stage is off: a cap of 0
  // never opens a stage (AGENTS.md "Loop cap and exit"), and harmon-init
  // renders challenge = review = integration = min_rounds = 0 here when Codex
  // review is off, so an unconditional floor would refuse selecting forensic
  // rigor in such a repository (harmon-devkit#734, #2055).
  const reviewedStageOn = rounds.challenge > 0 || rounds.review > 0 || rounds.integration > 0;
  if (levelName === "forensic" && reviewedStageOn && rounds.min_rounds < 2) {
    throw new PolicyError(`[rounds.${policyName}]: forensic rigor requires min_rounds >= 2 (got ${rounds.min_rounds})`);
  }
  // harmon-init#1326. `integration` bounds cycles that review something new. A
  // cycle whose head differs from the last reviewed head ONLY by a base merge
  // that changed nothing under review re-reads identical code by construction,
  // so charging it measures the base branch's traffic rather than the change's
  // difficulty. Those cycles are EXEMPT and counted against this equal,
  // separate ceiling instead.
  //
  // Derived rather than authored: there is no rigor level at which re-reviewing
  // identical code should cost a charged cycle, so a knob could only ever hold
  // the wrong value — and one set to 0 would silently restore the bug. Equal to
  // `integration` rather than unbounded because exempt is not free: every cycle
  // still spends a polling window and a review. It tracks `integration`
  // including at 0, where cloud review is off and there is no cycle of either
  // kind to run.
  rounds.integration_exempt = rounds.integration;
  if (Object.hasOwn(table, "full_gate_runs")) {
    requireBoundedPositiveInt(table.full_gate_runs, FULL_GATE_RUNS_MIN, FULL_GATE_RUNS_MAX, "full_gate_runs", `[rounds.${policyName}]`);
    rounds.full_gate_runs = table.full_gate_runs;
  } else {
    rounds.full_gate_runs = null;
  }
  return rounds;
}

function resolveBreadth(doc, profile, levelName, requestedBreadth) {
  const policyName = requestedBreadth ?? profile.breadth;
  if (typeof policyName !== "string") {
    throw new PolicyError(`[rigor.${levelName}] has no "breadth" pointer`);
  }
  const table = doc.breadth?.[policyName];
  if (!table || typeof table !== "object") {
    throw new PolicyError(`[breadth.${policyName}] is missing (pointed to by [rigor.${levelName}])`);
  }
  const breadth = { policy: policyName };
  for (const key of BREADTH_KEYS) {
    const value = key === "max_in_flight" && !Object.hasOwn(table, key) ? table.max_parallel_agents : table[key];
    if (typeof value !== "number") {
      throw new PolicyError(`[breadth.${policyName}] is missing numeric "${key}"`);
    }
    requireNonNegativeInt(value, key, `[breadth.${policyName}]`);
    breadth[key] = value;
  }
  if (breadth.max_in_flight < breadth.max_parallel_agents) {
    throw new PolicyError(`[breadth.${policyName}]: max_in_flight must be >= max_parallel_agents`);
  }
  return breadth;
}

function resolveSpend(doc, profile, levelName) {
  // Only an absent pointer means "no spend policy". A present one that is not
  // a non-empty string (`spend = 123`, `spend = true`) is malformed and is
  // refused, matching .devflow.schema.json, rather than silently resolving to
  // no ceilings at all (harmon-devkit#733).
  if (!Object.hasOwn(profile, "spend")) {
    return { policy: null, max_tokens: null, max_usd: null, status: "UNENFORCED" };
  }
  const policyName = profile.spend;
  if (typeof policyName !== "string" || policyName.length === 0) {
    throw new PolicyError(
      `[rigor.${levelName}]: "spend" must be a string naming an existing [spend.*] table, got ${JSON.stringify(policyName)}`,
    );
  }
  const table = doc.spend?.[policyName];
  if (!table || typeof table !== "object") {
    throw new PolicyError(`[spend.${policyName}] is missing (named by [rigor.*].spend)`);
  }
  // A present-but-invalid ceiling must not silently become `null` (read as
  // "absent") or be trusted as-is — shepherd-stage cloud finding (round 2,
  // about pre-existing code), confirmed: `status: "UNENFORCED"` today does
  // not make this a dead value; it is a shared resolved-policy field later
  // dispatchers already consume, so a negative/fractional/non-finite
  // max_tokens or a string-valued max_usd must be rejected, not disappear.
  if (table.max_tokens !== undefined) requireNonNegativeInt(table.max_tokens, "max_tokens", `[spend.${policyName}]`);
  if (table.max_usd !== undefined && !(typeof table.max_usd === "number" && Number.isFinite(table.max_usd) && table.max_usd >= 0)) {
    throw new PolicyError(`[spend.${policyName}]: "max_usd" must be a finite non-negative number, got ${JSON.stringify(table.max_usd)}`);
  }
  return {
    policy: policyName,
    max_tokens: typeof table.max_tokens === "number" ? table.max_tokens : null,
    max_usd: typeof table.max_usd === "number" ? table.max_usd : null,
    status: "UNENFORCED",
  };
}

const GATE_SLUG_RE = /^[a-z0-9]+(?:-[a-z0-9]+)*(?::[a-z0-9]+(?:-[a-z0-9]+)*)*$/;

function resolveGates(doc, { allowMissing = false, fallback = null, overrides = null } = {}) {
  const gates = doc.gates;
  if (!gates || typeof gates !== "object") {
    if (allowMissing && fallback) return { ...fallback, source: "built-in-default" };
    throw new PolicyError("policy has no [gates] table");
  }
  const resolved = { source: overrides ? "run-profile" : "policy" };
  for (const key of GATE_KEYS) {
    const value = overrides && Object.hasOwn(overrides, key) ? overrides[key] : gates[key];
    if (typeof value !== "string" || value.length === 0) {
      throw new PolicyError(`${overrides && Object.hasOwn(overrides, key) ? "run-profile gates" : "[gates]"} is missing string "${key}"`);
    }
    if (!GATE_SLUG_RE.test(value)) {
      throw new PolicyError(
        `${overrides && Object.hasOwn(overrides, key) ? "run-profile gates" : "[gates]"}.${key} = "${value}" is not a bare Taskfile target slug (no spaces, slashes, or arguments allowed)`,
      );
    }
    resolved[key] = value;
  }
  const docsOnly = overrides && Object.hasOwn(overrides, "docs_only_paths") ? overrides.docs_only_paths : gates.docs_only_paths;
  if (!Array.isArray(docsOnly) || docsOnly.length === 0 || docsOnly.some((p) => typeof p !== "string")) {
    throw new PolicyError(`${overrides && Object.hasOwn(overrides, "docs_only_paths") ? "run-profile gates" : "[gates]"}.docs_only_paths must be a non-empty array of strings`);
  }
  resolved.docs_only_paths = docsOnly;
  if (Object.hasOwn(gates, "max_concurrent_full_gates")) {
    requireBoundedPositiveInt(
      gates.max_concurrent_full_gates,
      MAX_CONCURRENT_FULL_GATES_MIN,
      MAX_CONCURRENT_FULL_GATES_MAX,
      "max_concurrent_full_gates",
      "[gates]",
    );
    resolved.max_concurrent_full_gates = gates.max_concurrent_full_gates;
  } else {
    resolved.max_concurrent_full_gates = null;
  }
  return resolved;
}

// Named run profiles are an operator-only bundle of existing policy choices.
// Validate the full catalog, including unselected entries, so a typo cannot
// lie dormant until a later run selects it. The references are names only;
// every axis still resolves through the same policy-table validators as a
// direct selection.
function validateRunProfiles(doc) {
  if (!Object.hasOwn(doc, "run")) return {};
  const profiles = doc.run;
  if (profiles === null || typeof profiles !== "object" || Array.isArray(profiles) || Object.keys(profiles).length === 0) {
    throw new PolicyError("[run] must be a non-empty table of named profiles");
  }
  for (const [name, profile] of Object.entries(profiles)) {
    const errorPath = `[run.${name}]`;
    if (!name || profile === null || typeof profile !== "object" || Array.isArray(profile)) {
      throw new PolicyError(`${errorPath} must be a named profile table`);
    }
    const required = ["rigor", "breadth", "strategy"];
    const missing = required.filter((key) => !Object.hasOwn(profile, key));
    const extra = Object.keys(profile).filter((key) => !RUN_PROFILE_KEYS.includes(key));
    if (missing.length > 0 || extra.length > 0) {
      throw new PolicyError(
        `${errorPath} must contain rigor, breadth, strategy, and optional gates` +
          `${missing.length > 0 ? `; missing: ${missing.join(", ")}` : ""}` +
          `${extra.length > 0 ? `; unsupported: ${extra.join(", ")}` : ""}`,
      );
    }
    for (const key of required) {
      if (typeof profile[key] !== "string" || profile[key].length === 0) {
        throw new PolicyError(`${errorPath}.${key} must be a non-empty string`);
      }
    }
    const rigorProfile = doc.rigor?.[profile.rigor];
    if (!rigorProfile || typeof rigorProfile !== "object") {
      throw new PolicyError(`${errorPath}.rigor = ${JSON.stringify(profile.rigor)} has no [rigor.${profile.rigor}] table`);
    }
    resolveRounds(doc, rigorProfile, profile.rigor);
    resolveBreadth(doc, { breadth: profile.breadth }, profile.rigor);
    resolveStrategy(doc, profile.strategy);

    if (Object.hasOwn(profile, "gates")) {
      const overrides = profile.gates;
      if (overrides === null || typeof overrides !== "object" || Array.isArray(overrides) || Object.keys(overrides).length === 0) {
        throw new PolicyError(`${errorPath}.gates must be a non-empty table when present`);
      }
      for (const [key, value] of Object.entries(overrides)) {
        if (!RUN_GATE_KEYS.includes(key) || !Object.hasOwn(doc.gates ?? {}, key)) {
          throw new PolicyError(`${errorPath}.gates.${key} does not name a key in [gates]`);
        }
        if (key === "docs_only_paths") {
          if (!Array.isArray(value) || value.length === 0 || value.some((entry) => typeof entry !== "string" || entry.length === 0)) {
            throw new PolicyError(`${errorPath}.gates.docs_only_paths must be a non-empty array of non-empty strings`);
          }
        } else if (typeof value !== "string" || value.length === 0 || !GATE_SLUG_RE.test(value)) {
          throw new PolicyError(`${errorPath}.gates.${key} must be a bare Taskfile target slug`);
        }
      }
    }
  }
  return profiles;
}

// specs/dev-flow-v2.md "Convergence model v0" example TOML: `count_rising`
// takes `increases`, `provenance_share` takes `min` (+ optional
// `exclude_classes`); `no_gating_findings`/`repeat_after_fix` take none.
// Unvalidated (challenge round 3, confirmed), a degenerate parameter — e.g.
// `provenance_share.min = 2` — parses cleanly but can never be satisfied,
// silently defeating a divergence predicate it was configured to catch, and
// `count_rising` with a non-positive `increases` drives undefined arithmetic
// in the evaluator.
const PREDICATE_PARAM_VALIDATORS = {
  count_rising(entry, errorPath) {
    if (!Number.isInteger(entry.increases) || entry.increases < 1) {
      throw new PolicyError(`${errorPath}: "increases" must be a positive integer, got ${JSON.stringify(entry.increases)}`);
    }
  },
  provenance_share(entry, errorPath) {
    if (typeof entry.min !== "number" || !Number.isFinite(entry.min) || entry.min < 0 || entry.min > 1) {
      throw new PolicyError(`${errorPath}: "min" must be a number in [0, 1], got ${JSON.stringify(entry.min)}`);
    }
    if (entry.exclude_classes !== undefined) {
      const bad = !Array.isArray(entry.exclude_classes) || entry.exclude_classes.some((c) => !FINDING_CLASSES.has(c));
      if (bad) {
        throw new PolicyError(
          `${errorPath}: "exclude_classes" must be an array drawn from (${[...FINDING_CLASSES].join(", ")}), got ${JSON.stringify(entry.exclude_classes)}`,
        );
      }
    }
  },
};
// Every catalog predicate's own allowed key set, `predicate` included —
// shepherd-stage cloud finding, confirmed: PREDICATE_PARAM_VALIDATORS only
// ever checked its OWN expected keys were present and valid, never that no
// OTHER keys were present, so e.g. `{predicate = "no_gating_findings",
// increases = 99}` resolved cleanly with `increases` silently ignored — a
// misspelled parameter (or one copied from the wrong predicate) can look
// like it tightens convergence while having no effect at all.
const PREDICATE_ALLOWED_KEYS = {
  no_gating_findings: new Set(["predicate"]),
  provenance_share: new Set(["predicate", "min", "exclude_classes"]),
  count_rising: new Set(["predicate", "increases"]),
  repeat_after_fix: new Set(["predicate"]),
};

// Recursive: a composition list entry is either a leaf (`{predicate, ...}`)
// or a nested `{any: [...]} | {all: [...]}` node — specs/dev-flow-v2.md
// normatively incorporates "nested any or all composition" (exit-computation
// spec.md "Scenario: A policy composes predicates from the anchor catalog").
// Round 3 (confirmed): the prior flat-only shape rejected every nested
// composition outright, so no policy could actually use the grammar the spec
// requires every implementation to accept.
function validatePredicateExpr(expr, errorPath) {
  if (!expr || typeof expr !== "object") throw new PolicyError(`${errorPath} must be an object`);
  const kinds = Object.keys(expr).filter((k) => k === "all" || k === "any");
  if (kinds.length !== 1) throw new PolicyError(`${errorPath} must have exactly one of "all"/"any"`);
  const kind = kinds[0];
  // A composition node is closed exactly like a leaf (PREDICATE_ALLOWED_KEYS):
  // a sibling key such as `require_finder` beside `all` would otherwise be
  // silently ignored and read as a condition it never enforces
  // (harmon-devkit#734 gap 5).
  const siblingKeys = Object.keys(expr).filter((k) => k !== kind);
  if (siblingKeys.length > 0) {
    throw new PolicyError(`${errorPath}: a composition node accepts only "${kind}", not ${siblingKeys.join(", ")}`);
  }
  const list = expr[kind];
  if (!Array.isArray(list) || list.length === 0) throw new PolicyError(`${errorPath}.${kind} must be a non-empty array`);
  // A predicate name appearing twice in one composition list is rejected
  // outright, not silently collapsed. Shepherd-stage cloud finding (round
  // 2, about round 1's own checkTightenOnly rewrite — but the underlying
  // Map-based `new Map(list.map(e => [e.predicate, e]))` keying predates
  // it), confirmed: keying by predicate name silently kept only the LAST
  // occurrence of a repeated predicate, so checkTightenOnly's base/override
  // comparison never saw the earlier one at all — a base list carrying a
  // predicate twice with different parameters could have its override
  // compared against only one of them, hiding a genuine loosening in the
  // occurrence the comparison never looks at.
  const seenPredicates = new Set();
  for (const entry of list) {
    if (entry && typeof entry === "object" && typeof entry.predicate === "string") {
      if (seenPredicates.has(entry.predicate)) {
        throw new PolicyError(`${errorPath}.${kind} lists predicate "${entry.predicate}" more than once — each predicate may appear at most once per composition list`);
      }
      seenPredicates.add(entry.predicate);
    }
  }
  for (const [i, entry] of list.entries()) {
    const entryPath = `${errorPath}.${kind}[${i}]`;
    if (!entry || typeof entry !== "object") {
      throw new PolicyError(`${entryPath} must be an object`);
    }
    const nestedKinds = Object.keys(entry).filter((k) => k === "all" || k === "any");
    if (nestedKinds.length > 0) {
      if (typeof entry.predicate === "string") {
        throw new PolicyError(`${entryPath} must not mix "predicate" with nested "any"/"all" composition`);
      }
      validatePredicateExpr(entry, entryPath); // recurse; throws on any nested problem
      continue;
    }
    if (typeof entry.predicate !== "string") {
      throw new PolicyError(`${entryPath} must be an object with a "predicate" string, or a nested "any"/"all" composition`);
    }
    if (!PREDICATES.has(entry.predicate)) {
      throw new PolicyError(`${entryPath}.predicate "${entry.predicate}" is not in the v0 catalog (${[...PREDICATES].join(", ")})`);
    }
    PREDICATE_PARAM_VALIDATORS[entry.predicate]?.(entry, entryPath);
    const allowedKeys = PREDICATE_ALLOWED_KEYS[entry.predicate];
    const extraKeys = Object.keys(entry).filter((k) => !allowedKeys.has(k));
    if (extraKeys.length > 0) {
      throw new PolicyError(`${entryPath}: predicate "${entry.predicate}" does not accept parameter(s) ${extraKeys.join(", ")}`);
    }
  }
  return { kind, list };
}

function checkTightenOnly(base, over, stageName, errorPath) {
  if (base.kind !== over.kind) {
    throw new PolicyError(
      `${errorPath}: rigor override changes composition from "${base.kind}" to "${over.kind}", which is not a defined tightening move`,
    );
  }
  const kind = base.kind;
  // A nested any/all node has no `.predicate` identity to key a tighten-only
  // comparison by (every nested node would collide under the same
  // `undefined` key), so it is matched between base and override by full
  // structural identity instead — specs/dev-flow-v2.md (the recursive
  // composition section): "adding a whole new nested subtree to a
  // converged all list or a diverging any list is exactly as well-defined
  // a tightening move as adding a flat leaf to either", and likewise for
  // removal; "what has no defined direction, and is refused, is an
  // override that changes the internal structure of a nested subtree the
  // base already carries." Shepherd-stage cloud finding, confirmed: this
  // lane's own earlier fix (round 2, closing the prior blanket "ANY nested
  // entry anywhere is refused" bug) stopped at "unchanged nested entries
  // don't count as added/removed" and never wired a genuinely added or
  // removed nested subtree into the SAME directional addTightens/
  // removeTightens check flat entries already get below — so it still
  // refused an added-in-a-tightening-position nested subtree outright.
  // Folding nested add/remove into the SAME added/removed arrays flat
  // entries use (keyed by structural identity instead of `.predicate`)
  // fixes that: a pure add is checked by addTightens like any flat leaf; a
  // pure remove is checked by removeTightens (never true for either stage
  // this catalog defines today, so removal stays refused, matching prior
  // behavior); a CHANGED subtree (present in base, replaced by a
  // different one in override) decomposes into a remove of the old shape
  // plus an add of the new one — its remove half is refused by the same
  // removeTightens=false rule, so it is refused overall without a special
  // case, matching the spec's "no defined direction" text.
  const isNested = (e) => !e || typeof e !== "object" || typeof e.predicate !== "string";
  const baseFlat = base.list.filter((e) => !isNested(e));
  const overFlat = over.list.filter((e) => !isNested(e));
  const baseNested = base.list.filter(isNested);
  const overNested = over.list.filter(isNested);
  const nestedKey = (e) => `nested:${JSON.stringify(e)}`;
  const baseNestedKeys = new Set(baseNested.map(nestedKey));
  const overNestedKeys = new Set(overNested.map(nestedKey));
  const nestedAdded = [...overNestedKeys].filter((k) => !baseNestedKeys.has(k));
  const nestedRemoved = [...baseNestedKeys].filter((k) => !overNestedKeys.has(k));

  const baseByName = new Map(baseFlat.map((e) => [e.predicate, e]));
  const overByName = new Map(overFlat.map((e) => [e.predicate, e]));
  const added = [...overByName.keys()].filter((k) => !baseByName.has(k)).concat(nestedAdded);
  const removed = [...baseByName.keys()].filter((k) => !overByName.has(k)).concat(nestedRemoved);

  // converged: all-add / any-remove tightens. diverging: any-add / all-remove tightens.
  const addTightens = (stageName === "converged" && kind === "all") || (stageName === "diverging" && kind === "any");
  const removeTightens = (stageName === "converged" && kind === "any") || (stageName === "diverging" && kind === "all");

  if (added.length > 0 && !addTightens) {
    throw new PolicyError(`${errorPath}: adding ${added.join(", ")} to a "${kind}"-composed ${stageName} list loosens it`);
  }
  if (removed.length > 0 && !removeTightens) {
    throw new PolicyError(`${errorPath}: removing ${removed.join(", ")} from a "${kind}"-composed ${stageName} list loosens it`);
  }

  // Per-parameter comparison for entries present in BOTH lists. Only a
  // verified numeric raise (converged) or lower (diverging) is a
  // recognized tightening move; every other kind of change — dropping a
  // parameter the base declared, adding one the base never had, or
  // changing a non-numeric value (e.g. widening exclude_classes) — has no
  // provably-safe direction, and "anything else is loosening" (the anchor
  // spec's own rule) means it is refused rather than silently accepted.
  // The comparison walks the UNION of base and override keys, not just the
  // override's own — a dropped key is otherwise invisible to a loop that
  // only iterates what the override still declares.
  for (const [name, overEntry] of overByName) {
    const baseEntry = baseByName.get(name);
    if (!baseEntry) continue;
    const allKeys = new Set([...Object.keys(baseEntry), ...Object.keys(overEntry)]);
    for (const key of allKeys) {
      if (key === "predicate") continue;
      const bv = baseEntry[key];
      const ov = overEntry[key];
      if (JSON.stringify(bv) === JSON.stringify(ov)) continue;
      if (typeof bv === "number" && typeof ov === "number") {
        const raises = ov > bv;
        const wantsRaise = stageName === "converged";
        if (raises === wantsRaise) continue;
        throw new PolicyError(`${errorPath}: ${name}.${key} moved from ${bv} to ${ov}, which loosens ${stageName}`);
      }
      throw new PolicyError(
        `${errorPath}: ${name}.${key} changed from ${JSON.stringify(bv)} to ${JSON.stringify(ov)} — only a verified numeric ${
          stageName === "converged" ? "raise" : "lower"
        } is a recognized tightening move for a non-identical parameter`,
      );
    }
  }
}

function resolveConvergence(doc, levelName) {
  const base = doc.convergence;
  if (!base || typeof base !== "object" || !base.converged || !base.diverging) {
    throw new PolicyError("policy has no [convergence] table with converged/diverging");
  }
  const baseConverged = validatePredicateExpr(base.converged, "[convergence].converged");
  const baseDiverging = validatePredicateExpr(base.diverging, "[convergence].diverging");

  const overrideTable = doc.rigor?.[levelName]?.convergence;
  if (overrideTable === undefined) {
    return { converged: baseConverged, diverging: baseDiverging, overridden: false };
  }
  // Anything else reports `overridden: true` while overriding nothing
  // (harmon-devkit#734 gap 4, #2406). Presence is the key, never its truth.
  requireClosedStageTable(overrideTable, ["converged", "diverging"], `[rigor.${levelName}].convergence`);
  if (Object.keys(overrideTable).length === 0) {
    throw new PolicyError(`[rigor.${levelName}].convergence must name at least one of converged, diverging`);
  }
  const hasConverged = Object.hasOwn(overrideTable, "converged");
  const hasDiverging = Object.hasOwn(overrideTable, "diverging");
  const overConverged = hasConverged
    ? validatePredicateExpr(overrideTable.converged, `[rigor.${levelName}.convergence].converged`)
    : baseConverged;
  const overDiverging = hasDiverging
    ? validatePredicateExpr(overrideTable.diverging, `[rigor.${levelName}.convergence].diverging`)
    : baseDiverging;

  if (hasConverged) checkTightenOnly(baseConverged, overConverged, "converged", `[rigor.${levelName}.convergence]`);
  if (hasDiverging) checkTightenOnly(baseDiverging, overDiverging, "diverging", `[rigor.${levelName}.convergence]`);

  return { converged: overConverged, diverging: overDiverging, overridden: true };
}

// The cross-role floor judges an authored file at load, not a record that
// validateResolvedPolicy replays (harmon-devkit#2406); only it holds this key.
const REPLAY = Symbol("replay");

function resolveRoles(doc, profile, levelName, tierOrder, { replay = false, warnings = [] } = {}) {
  const result = {};
  for (const role of ROLES) {
    const profileKey = `${role}_tier`;
    const roleTable = doc.role?.[role] || {};
    const fromProfile = profile[profileKey];
    let tier = fromProfile !== undefined ? fromProfile : roleTable.tier;
    if (Array.isArray(tierOrder) && canonicalTier(tier, tierOrder) !== tier) {
      const where = fromProfile !== undefined ? `[rigor.${levelName}].${profileKey}` : `[role.${role}].tier`;
      warnings.push(tierWarning("tier-alias", `role.${role}`, tierAliasMessage(tier, tierOrder, where)));
      tier = canonicalTier(tier, tierOrder);
    }
    if (typeof tier !== "string") {
      throw new PolicyError(
        `role "${role}" has no resolvable tier: [rigor.${levelName}].${profileKey} and [role.${role}].tier are both absent`,
      );
    }
    // `adaptive` is no longer a configurable tier (ADR 2026-09-30 D8): it is
    // refused like any other off-ladder value, and named as retired so the
    // author knows why a once-valid policy stopped resolving.
    if (tier === RETIRED_TIER) {
      throw new PolicyError(
        `role "${role}" tier "${RETIRED_TIER}" is retired (ADR 2026-09-30 D8); name one of [${(tierOrder || BUILTIN_TIER_ORDER).join(", ")}]`,
      );
    }
    if (Array.isArray(tierOrder) && !tierOrder.includes(tier)) {
      throw new PolicyError(`role "${role}" tier "${tier}" is not in tier_order (${tierOrder.join(", ")})`);
    }
    result[role] = {
      tier,
      source: fromProfile !== undefined ? "rigor-profile" : "role-baseline",
      // A present scalar (`harnesses = "codex-cli"`) is rejected, never
      // widened to [] — no restriction at all (harmon-devkit#734 gap 3).
      families: resolveNameList(roleTable.families, `[role.${role}].families`),
      harnesses: resolveNameList(roleTable.harnesses, `[role.${role}].harnesses`),
    };
    // Only an omitted list means "no preference" (harmon-devkit#2406).
    if (roleTable.harnesses !== undefined && result[role].harnesses.length === 0) {
      throw new PolicyError(`[role.${role}].harnesses is empty — list at least one harness, or omit the key for no preference`);
    }
  }
  // specs/dev-flow-v2.md: "Orchestrator, challenger, and reviewer are each at
  // least as capable as implementer" (harmon-devkit#734 gap 2). This checks the
  // configured tiers only; a runtime override that breaks the floor stays a
  // `role-tier-floor` disclosure in applyTierInputs.
  if (!replay && Array.isArray(tierOrder)) {
    const implementerRank = tierOrder.indexOf(result.implementer.tier);
    for (const role of FLOOR_ROLES) {
      if (tierOrder.indexOf(result[role].tier) < implementerRank) {
        throw new PolicyError(
          `[rigor.${levelName}]: role "${role}" tier "${result[role].tier}" is below the implementer tier "${result.implementer.tier}"; ${FLOOR_ROLES.join(", ")} must each be at least as capable as the implementer`,
        );
      }
    }
  }
  return result;
}

// Present-but-wrong-type SHALL be rejected, never silently widened to the
// absent-key default — review round 3, confirmed: a malformed
// `[stage.implement].pool = "local"` (a string, not an array — a plausible
// typo for a single-entry allowlist) previously became `null` ("no
// restriction", i.e. every implementer-capable harness eligible), turning
// a mistaken narrow allowlist into the WIDEST possible one. Absent stays
// the documented default (`fallback`); present-and-wrong-type is a
// PolicyError.
function resolveStageArray(value, label, fallback) {
  if (value === undefined) return fallback;
  if (!Array.isArray(value)) {
    throw new PolicyError(`${label} must be an array, got ${JSON.stringify(value)}`);
  }
  return value;
}

// Element by element: a table in the list crashed cross-validation (#2406).
function resolveNameList(value, label) {
  const list = resolveStageArray(value, label, []);
  const index = list.findIndex((name) => typeof name !== "string" || name.length === 0);
  if (index !== -1) throw new PolicyError(`${label}[${index}] must be a nonempty string, got ${JSON.stringify(list[index])}`);
  return list;
}

// Reviewer configuration is declarative data. Consumers implement the signals;
// this reader never posts a trigger or infers completion from untrusted text.
const FINDER_KEYS = ["id", "trigger", "trigger_incremental", "budget", "rounds", "completion", "gates", "carry"];
function validateFinder(entry, label, partial = false) {
  requireClosedStageTable(entry, FINDER_KEYS, label);
  if (typeof entry.id !== "string" || !/^[a-z0-9][a-z0-9-]*$/.test(entry.id)) {
    throw new PolicyError(`${label}.id must be a finder slug`);
  }
  for (const key of ["trigger", "trigger_incremental"]) {
    if (entry[key] !== undefined && (typeof entry[key] !== "string" || !entry[key].trim())) {
      throw new PolicyError(`${label}.${key} must be a nonempty comment body`);
    }
  }
  if (entry.budget !== undefined && (!Number.isSafeInteger(entry.budget) || entry.budget < 0)) {
    throw new PolicyError(`${label}.budget must be a nonnegative integer`);
  }
  if (entry.gates !== undefined && typeof entry.gates !== "boolean") {
    throw new PolicyError(`${label}.gates must be a boolean`);
  }
  if (entry.carry !== undefined && !["identity", "identity-or-incremental", "fresh"].includes(entry.carry)) {
    throw new PolicyError(`${label}.carry must be identity, identity-or-incremental, or fresh`);
  }
  if (entry.rounds !== undefined) {
    if (typeof entry.rounds === "number") {
      if (!Number.isSafeInteger(entry.rounds) || entry.rounds < 1) {
        throw new PolicyError(`${label}.rounds must be a positive first-N count`);
      }
    } else {
      requireClosedStageTable(entry.rounds, ["full", "incremental"], `${label}.rounds`);
      if (Object.keys(entry.rounds).length === 0) throw new PolicyError(`${label}.rounds must name full or incremental rounds`);
      const seen = new Set();
      for (const [mode, rounds] of Object.entries(entry.rounds)) {
        if (!Array.isArray(rounds) || rounds.length === 0) throw new PolicyError(`${label}.rounds.${mode} must be a nonempty array`);
        for (const round of rounds) {
          if (!Number.isSafeInteger(round) || round < 1 || seen.has(round)) {
            throw new PolicyError(`${label}.rounds must contain distinct positive round numbers`);
          }
          seen.add(round);
        }
      }
    }
  }
  if (entry.completion !== undefined) {
    const c = entry.completion;
    const fields = {
      review: ["kind", "actor_id"],
      comment: ["kind", "actor_id", "body"],
      reaction: ["kind", "actor_id", "reaction"],
      workflow: ["kind", "actor_id", "workflow", "conclusion"],
    };
    if (!c || typeof c !== "object" || Array.isArray(c) || !Object.hasOwn(fields, c.kind)) throw new PolicyError(`${label}.completion.kind must name a completion signal`);
    requireClosedStageTable(c, fields[c.kind], `${label}.completion.${c.kind}`);
    for (const key of fields[c.kind]) {
      if (!Object.hasOwn(c, key)) throw new PolicyError(`${label}.completion.${c.kind} requires ${key}`);
    }
    if (!Number.isSafeInteger(c.actor_id) || c.actor_id < 1) throw new PolicyError(`${label}.completion.actor_id must be a positive trusted actor ID`);
    for (const key of ["body", "reaction", "workflow", "conclusion"]) {
      if (c[key] !== undefined && (typeof c[key] !== "string" || !c[key].trim())) throw new PolicyError(`${label}.completion.${key} must be a nonempty string`);
    }
  }
  if (!partial) {
    if (entry.gates === true && entry.budget === 0) throw new PolicyError(`${label}: gates=true contradicts budget=0`);
    if ((entry.rounds?.incremental !== undefined || entry.carry === "identity-or-incremental") && !entry.trigger_incremental) {
      throw new PolicyError(`${label}: incremental rounds/carry requires trigger_incremental`);
    }
    const roundCount = typeof entry.rounds === "number" ? entry.rounds
      : Object.values(entry.rounds ?? {}).reduce((count, rounds) => count + rounds.length, 0);
    // An explicitly disabled advisory reviewer keeps its schedule as data.
    if (entry.budget !== undefined && !(entry.gates === false && entry.budget === 0) && entry.budget < roundCount) {
      throw new PolicyError(`${label}: budget is below the declared rounds`);
    }
  }
  return structuredClone(entry);
}

function resolveFinderEntries(value, label, partial = false) {
  const entries = resolveStageArray(value, label, []).map((entry, i) => validateFinder(entry, `${label}[${i}]`, partial));
  if (new Set(entries.map((entry) => entry.id)).size !== entries.length) throw new PolicyError(`${label} contains duplicate finder IDs`);
  return entries;
}

// The caller supplies only an operator instruction already retained in the run.
// Labels and issue/PR prose are never accepted as an override source.
function applyFinderOverrides(resolved, override, runId) {
  if (override === undefined) return resolved;
  requireClosedStageTable(override, ["run_id", "instruction", "finders"], "finderOverrides");
  for (const key of ["run_id", "instruction"]) {
    if (typeof override[key] !== "string" || !override[key].trim()) throw new PolicyError(`finderOverrides.${key} must identify the recorded operator instruction`);
  }
  if (typeof runId !== "string" || !runId.trim() || override.run_id !== runId) {
    throw new PolicyError("finderOverrides.run_id must match the run_id being resolved");
  }
  if (!Array.isArray(override.finders) || override.finders.length === 0) throw new PolicyError("finderOverrides.finders must be a nonempty array");
  const entries = resolveFinderEntries(override.finders, "finderOverrides.finders", true);
  const stage = resolved.stages.integration;
  resolved.finder_repository ??= structuredClone(stage.finder ?? []);
  const byId = new Map((stage.finder ?? []).map((entry) => [entry.id, entry]));
  for (const entry of entries) {
    if (!stage.finders.includes(entry.id)) throw new PolicyError(`finderOverrides references unconfigured integration finder "${entry.id}"`);
    const merged = validateFinder({ ...byId.get(entry.id), ...entry }, `finderOverrides.${entry.id}`);
    byId.set(entry.id, merged);
  }
  stage.finder = [...byId.values()];
  if (stage.expected_activity !== undefined) resolveExpectedActivity(stage.expected_activity, stage.finder);
  resolved.run_id = runId;
  resolved.finder_overrides = { ...structuredClone(override), instruction_sha256: instructionDigest(override.instruction) };
  return resolved;
}

function instructionDigest(instruction) {
  return createHash("sha256").update(instruction, "utf8").digest("hex");
}

// Replay the retained repository settings and disclosed override: no effective
// setting may differ without appearing in the instruction's field projection.
function validateFinderDisclosure(policy) {
  const stage = policy.stages.integration;
  if (stage?.finder === undefined && policy.finder_overrides === undefined && policy.finder_repository === undefined) return;
  if (!Array.isArray(policy.finder_repository)) throw new PolicyError("resolved policy is missing finder_repository");
  const baseline = resolveFinderEntries(policy.finder_repository, "finder_repository");
  const replay = { stages: { integration: { ...structuredClone(stage), finder: baseline } } };
  const disclosure = policy.finder_overrides;
  if (disclosure !== undefined) {
    requireClosedStageTable(disclosure, ["run_id", "instruction", "instruction_sha256", "finders"], "finder_overrides");
    const { instruction_sha256, ...input } = disclosure;
    // The override must not mask a conflict in the recorded repository settings.
    if (stage.expected_activity !== undefined) resolveExpectedActivity(stage.expected_activity, baseline);
    applyFinderOverrides(replay, input, policy.run_id);
    if (instruction_sha256 !== replay.finder_overrides.instruction_sha256) {
      throw new PolicyError("finder_overrides.instruction_sha256 does not match the instruction");
    }
  }
  if (!isDeepStrictEqual(stage.finder, replay.stages.integration.finder)) {
    throw new PolicyError("finder_overrides must disclose every difference from finder_repository");
  }
}

function resolveExpectedActivity(table, finders = [], stage = "integration") {
  const path = `[stage.${stage}].expected_activity`;
  requireClosedStageTable(table, ["notices", "workflows"], path);
  if (!Object.keys(table).length) throw new PolicyError(`${path} requires notices or workflows`);

  function list(key, validate) {
    const label = `${path}.${key}`;
    const values = resolveStageArray(table[key], label, []);
    if (values.length > 16) throw new PolicyError(`${label} allows at most 16 entries`);
    const result = values.map((value, i) => validate(value, `${label}[${i}]`));
    if (new Set(result.map(value => JSON.stringify(value))).size !== result.length) throw new PolicyError(`${label} contains duplicate entries`);
    return result;
  }

  const notices = list("notices", (notice, label) => {
    requireClosedStageTable(notice, ["actor_id", "surface", "body"], label, true);
    const { actor_id, surface, body } = notice;
    if (!Number.isSafeInteger(actor_id) || actor_id < 1) throw new PolicyError(`${label}.actor_id must be a positive safe integer`);
    if (finders.some(f => f.gates !== false && f.completion?.actor_id === actor_id)) {
      throw new PolicyError(`${label}.actor_id belongs to a finder that gates; only gates = false opts out`);
    }
    if (!["review", "comment"].includes(surface)) throw new PolicyError(`${label}.surface must be review or comment`);
    const literal = /^(?![\s\S]*[\x00-\x08\x0b-\x1f\x7f-\x9f\p{Bidi_Control}])[\s\S]*(?![\p{Default_Ignorable_Code_Point}\u2800])[\p{L}\p{N}\p{P}\p{S}]/u;
    if (typeof body !== "string" || [...body].length > 2048 || !literal.test(body)) {
      throw new PolicyError(`${label}.body must include visible text (max 2048 characters), with no bidi controls or controls except LF and tab`);
    }
    return { actor_id, surface, body };
  });
  const workflows = list("workflows", (file, label) => {
    if (typeof file !== "string" || file.length > 255 || !/^\.github\/workflows\/[A-Za-z0-9][A-Za-z0-9._-]*\.ya?ml$/u.test(file)) {
      throw new PolicyError(`${label} must match .github/workflows/[A-Za-z0-9][A-Za-z0-9._-]*.yml or .yaml (no spaces, max 255 characters)`);
    }
    return file;
  });
  return { notices, workflows };
}

function resolveStages(doc) {
  if (doc.expected_activity !== undefined) throw new PolicyError("expected_activity belongs under [stage.integration]");
  if (doc.stage !== undefined) {
    try {
      requireClosedStageTable(doc.stage, STAGES, "[stage]");
    } catch (err) {
      if (err instanceof PolicyError && err.message.startsWith("[stage] has invalid keys")) {
        throw new PolicyError(`${err.message} (known: ${STAGES.join(", ")})`);
      }
      throw err;
    }
  }
  const result = {};
  for (const stage of STAGES) {
    const table = doc.stage?.[stage];
    // An absent table resolves to the defaults below; a present one is closed,
    // so a misspelled or misplaced key is refused rather than silently
    // ignored (harmon-init#1571 ported the same rule, in the same shape).
    if (table !== undefined) {
      const keys = stage === "integration" ? [...STAGE_KEYS, "review_trigger", "finder", "expected_activity"] : STAGE_KEYS;
      requireClosedStageTable(table, keys, `[stage.${stage}]`);
    }
    const finders = [...resolveStageArray(table?.finders, `[stage.${stage}].finders`, [])];
    const entries = stage === "integration" && table?.finder !== undefined
      ? resolveFinderEntries(table.finder, "[stage.integration].finder") : undefined;
    for (const entry of entries ?? []) if (!finders.includes(entry.id)) finders.push(entry.id);
    // Each entry in `finders` is its own all-of primary slot (dev-flow-exit.mjs
    // keys logical-round assembly by slot name) — a duplicate slug collapses
    // two nominally distinct slots onto the same map key. Shepherd-stage
    // cloud finding, confirmed: `finders = ["codex-cli", "codex-cli"]`
    // resolved cleanly, let ONE real pass silently satisfy BOTH nominal
    // slots, and breadth's worst-case calculation (finders.length * ...)
    // charged for two slots a single pass could actually fill.
    const dup = finders.find((f, i) => finders.indexOf(f) !== i);
    if (dup !== undefined) {
      throw new PolicyError(`[stage.${stage}].finders contains duplicate primary slot "${dup}" — each finder may fill at most one primary slot`);
    }
    const finderFallbacks = resolveStageArray(table?.finder_fallbacks, `[stage.${stage}].finder_fallbacks`, []);
    // A single-primary stage's own primary finder listed in its OWN
    // finder_fallbacks is unconditionally dead configuration — post-merge
    // cloud review, confirmed: dev-flow-exit.mjs's assembleLogicalRounds
    // already refuses this at runtime (`finder !== slot`, a substitute
    // must differ from the slot it fills), so with exactly one primary
    // slot the finder can never validly serve as its own fallback,
    // advertising a recovery chain entry that will always be discarded and
    // a breadth budget that pays for an attempt that can only fail. Scoped
    // to the single-primary case specifically (matching the reproduction):
    // with multiple primaries, the same finder in finder_fallbacks is only
    // dead for ITS OWN slot, not necessarily for a different one, which
    // this finding neither reproduced nor asked to reject.
    if (finders.length === 1 && finderFallbacks.includes(finders[0])) {
      throw new PolicyError(
        `[stage.${stage}].finder_fallbacks includes "${finders[0]}", which is also this stage's only primary finder — a finder can never validly substitute for its own slot`,
      );
    }
    result[stage] = {
      finders,
      finder_fallbacks: finderFallbacks,
      pool: resolveStageArray(table?.pool, `[stage.${stage}].pool`, null),
    };
    if (stage === "integration") {
      result[stage].review_trigger = resolveReviewTrigger(table?.review_trigger);
      if (entries !== undefined) result[stage].finder = entries;
      if (table?.expected_activity !== undefined) {
        result[stage].expected_activity = resolveExpectedActivity(table.expected_activity, entries);
      }
    }
  }
  return result;
}

// The finder settings a v2 policy can author (harmon-devkit#942): the selected
// rigor level's optional `effort`, and a `[finder.<slug>]` block per finder
// that overrides its model and/or effort. The stage arrays stay plain slugs —
// every consumer (the exit engine, run records, Foreman, harmon-init's
// conformance corpus) reads `finders` as strings — so the override lives
// beside them, keyed by the registry slug, and applies wherever that finder
// is listed (primary or fallback). Registry facts (does the finder exist, is
// the model in its family) are checked by resolveFinderModels, which needs
// the registry; this is the shape check every resolution performs.
function resolveFinderPolicy(doc, profile, levelName) {
  const rigorEffort = profile.effort;
  if (rigorEffort !== undefined && !FINDER_EFFORTS.includes(rigorEffort)) {
    throw new PolicyError(`[rigor.${levelName}].effort must be one of [${FINDER_EFFORTS.join(", ")}], got ${JSON.stringify(rigorEffort)}`);
  }
  const overrides = {};
  if (doc.finder !== undefined) {
    if (!isPlainTable(doc.finder)) throw new PolicyError("[finder] must be a table of [finder.<slug>] tables");
    for (const [slug, table] of Object.entries(doc.finder)) {
      const label = `[finder.${slug}]`;
      if (!FINDER_SLUG_RE.test(slug)) throw new PolicyError(`${label} must be keyed by a registry finder slug`);
      requireClosedStageTable(table, FINDER_SETTING_KEYS, label);
      if (Object.keys(table).length === 0) throw new PolicyError(`${label} must set model, effort, or both`);
      if (table.model !== undefined && (typeof table.model !== "string" || !MODEL_SLUG_RE.test(table.model))) {
        throw new PolicyError(`${label}.model must be a registry model slug of the finder's family, got ${JSON.stringify(table.model)}`);
      }
      if (table.effort !== undefined && !FINDER_EFFORTS.includes(table.effort)) {
        throw new PolicyError(`${label}.effort must be one of [${FINDER_EFFORTS.join(", ")}], got ${JSON.stringify(table.effort)}`);
      }
      overrides[slug] = { ...table };
    }
  }
  return { rigor_effort: rigorEffort ?? null, overrides };
}

// The diagnostic shape is harmon-init's requireClosedTable, which the shared
// conformance runner classifies as `unsupported_key`.
function requireClosedStageTable(table, allowedKeys, errorPath, required = false) {
  if (table === null || typeof table !== "object" || Array.isArray(table)) {
    throw new PolicyError(`${errorPath} must be a table`);
  }
  const extra = Object.keys(table).filter((key) => !allowedKeys.includes(key));
  const missing = required ? allowedKeys.filter((key) => !Object.hasOwn(table, key)) : [];
  if (missing.length || extra.length) {
    throw new PolicyError(`${errorPath} has invalid keys` +
      (missing.length ? `; missing: ${missing.join(", ")}` : "") + (extra.length ? `; unsupported: ${extra.join(", ")}` : ""));
  }
}

// Absent is the documented default; present-but-invalid is refused, never
// widened to the default — the same rule resolveStageArray applies.
function resolveReviewTrigger(value) {
  if (value === undefined) return DEFAULT_REVIEW_TRIGGER;
  if (!REVIEW_TRIGGERS.includes(value)) {
    throw new PolicyError(
      `[stage.integration].review_trigger must be one of [${REVIEW_TRIGGERS.join(", ")}], got ${JSON.stringify(value)}`,
    );
  }
  return value;
}

function resolveStrategy(doc, requestedStrategy) {
  // default_strategy is a REQUIRED top-level v2 field (specs/dev-flow-v2.md
  // "Top level: schema_version = 2, default_rigor, default_strategy, and..."
  // — the same requirement default_rigor has, validated unconditionally
  // above in resolveRigorLevel for the identical reason: `requestedStrategy
  // || doc.default_strategy` short-circuits on ANY override, so a policy
  // with a missing default_strategy resolved successfully whenever
  // --strategy was supplied. Shepherd-stage cloud finding, confirmed.
  if (!doc.default_strategy) throw new PolicyError("policy has no default_strategy");
  const name = requestedStrategy || doc.default_strategy;
  if (!name) return null;
  const table = doc.strategy?.[name];
  if (!table) {
    throw new PolicyError(`strategy "${name}" has no [strategy.${name}] table`);
  }
  // `name` spread AFTER `table` (never before): the selected TOML section
  // key is the authoritative name. A `table` carrying its own `name` field
  // (e.g. `[strategy.council] name = "solo"`) must not be able to overwrite
  // it — spreading `table` first then `name` is what makes the outer
  // assignment win either way. Shepherd-stage cloud finding, confirmed: the
  // old `{ name, ...table }` let exactly that field silently relabel a
  // selected "council" as resolved.strategy.name === "solo", which made
  // crossValidate's council/orchestrate anchor-rule check skip entirely —
  // an incompatible council execution plan would then pass validation.
  return { ...table, name };
}

/**
 * Cross-file validation against the registry and the Taskfile's known
 * target names. `registryDoc` may be null (skip registry-dependent checks —
 * only legitimate when the caller has no registry to check against at all).
 * A null registry is reported as an indeterminate entry unless the caller
 * passes `{ registryRequired: false }`, which the CLI does only when there is
 * no policy file and no registry was requested: the built-in fallback is then
 * the whole policy and there is nothing to cross-validate against.
 * A registry of the wrong shape (registryShapeErrors) is reported the same
 * way, as indeterminate entries naming what is malformed, and its
 * registry-dependent checks are skipped rather than run against it.
 * `{ registrySupplied }` says whether a registry was supplied at all; it
 * defaults to "registryDoc is not null/undefined", and the CLI passes it
 * explicitly so a supplied file whose JSON is `null` is refused as not an
 * object instead of reported as absent.
 * `taskTargets` is a Set<string> of bare target names, null, or `{ unusable }`.
 */
// The tier a role's AUTHORED configuration resolves to, before any issue,
// pin, operator, or label tier input (applyTierInputs keeps it as
// `profile_tier`). Every capability check in crossValidate reads this one
// helper: those checks ask whether the POLICY can serve its own roles, while an
// input-driven tier no family can serve is tierAchievabilityWarnings()'s
// advisory — so a classified issue can never turn a sound policy invalid.
function authoredTierOf(roleEntry) {
  return roleEntry?.profile_tier ?? roleEntry?.tier;
}

const STAGE_ROLES = {
  implement: "implementer",
  challenge: "challenger",
  review: "reviewer",
  integration: "integrator",
};

// Capability is one tuple, including the intersection of role preferences
// and an optional stage pool. Historical registries can omit model metadata;
// callers that need affirmative model evidence set requireModel.
function hasExecutableTuple({
  role,
  roleConfig,
  tier,
  pool,
  harnessBySlug,
  familyBySlug,
  requireModel = false,
}) {
  if (!roleConfig) return false;
  const preferences = roleConfig.harnesses ?? [];
  const candidates =
    pool ?? (preferences.length > 0 ? preferences : [...harnessBySlug.keys()]);
  return roleConfig.families.some((familySlug) => {
    const family = familyBySlug.get(familySlug);
    if (!family) return false;
    if (Array.isArray(family.models)) {
      if (!family.models.some((model) => sameTier(model.tier, tier))) return false;
    } else if (requireModel) {
      return false;
    }
    // The orchestrator is the driving session, not a registry-dispatched
    // result-producing role (the existing exemption from eb199d03d).
    if (role === "orchestrator") return true;
    return candidates.some((slug) => {
      const harness = harnessBySlug.get(slug);
      if (!harness || (preferences.length > 0 && !preferences.includes(slug)))
        return false;
      return (
        (!Array.isArray(harness.roles) || harness.roles.includes(role)) &&
        (harness.family_constraint?.kind !== "fixed" ||
          harness.family_constraint.family === familySlug)
      );
    });
  });
}

const REGISTRY_COLLECTIONS = ["families", "harnesses", "finders"];

// The registry shape every lookup below assumes: a JSON object whose
// families/harnesses/finders, where present, are arrays of objects. A missing
// collection stays an empty one. Anything else is reported indeterminate
// (harmon-devkit#730): the registry cannot be checked against, and a lookup
// over it would throw a TypeError or silently match nothing.
export function registryShapeErrors(registryDoc) {
  const isObject = (value) => value !== null && typeof value === "object" && !Array.isArray(value);
  const unchecked = "finders/pools/families/harnesses could not be checked";
  if (!isObject(registryDoc)) return [`indeterminate: the registry is not a JSON object — ${unchecked}`];
  const errors = [];
  for (const key of REGISTRY_COLLECTIONS) {
    const collection = registryDoc[key];
    if (collection === undefined) continue;
    if (!Array.isArray(collection)) {
      errors.push(`indeterminate: registry ${key} is not an array — ${unchecked}`);
      continue;
    }
    const index = collection.findIndex((entry) => !isObject(entry));
    if (index !== -1) errors.push(`indeterminate: registry ${key}[${index}] is not an object — ${unchecked}`);
  }
  // A family's models list stays optional (no tier evidence when absent or
  // not an array), but the entries of one that IS an array are read as
  // objects (`m.tier`), so each must be one.
  if (Array.isArray(registryDoc.families)) {
    registryDoc.families.forEach((family, familyIndex) => {
      if (!isObject(family) || !Array.isArray(family.models)) return;
      const modelIndex = family.models.findIndex((model) => !isObject(model));
      if (modelIndex !== -1) {
        errors.push(`indeterminate: registry families[${familyIndex}].models[${modelIndex}] is not an object — ${unchecked}`);
      }
    });
  }
  return errors;
}

// Malformed registry objects can shadow toString and break implicit conversion.
function formatFinderField(value) {
  return typeof value === "string" ? value : JSON.stringify(value);
}

// Kind constrains the stage even when a registry's stages list is too broad.
// Keep the surface check for older, kind-less registry snapshots. Availability
// evidence chooses among candidates and cannot grant a new stage capability.
function checkFinder(stage, slug, finder, errors, governingInputs, added = false) {
  const action = added ? "per-run selection adds" : "finders/finder_fallbacks includes";
  const label = `[stage.${stage}] ${action} "${slug}"`;
  if (!finder) {
    errors.push(`[stage.${stage}] ${added ? action : "references"} unknown finder "${slug}"`);
    return;
  }
  if (PRE_PR_STAGES.has(stage) && finder.surface === "pr-cloud") {
    errors.push(`${label}, whose surface is pr-cloud, on a pre-PR stage`);
  }
  // lane_pr is the v3 name for the registry's integration stage.
  const slot = stage === "lane_pr" ? "integration" : stage;
  if (finder.kind !== undefined) {
    const compatible = finder.kind === "pr" ? slot === "integration"
      : ["cli", "agent"].includes(finder.kind) && CONFIDENCE_STAGES.includes(slot) && finder.role === STAGE_ROLES[slot];
    if (!compatible) errors.push(`${label}, whose kind "${formatFinderField(finder.kind)}" and role "${formatFinderField(finder.role)}" cannot run here`);
  }
  if (Array.isArray(finder.stages) && !finder.stages.includes(slot)) {
    errors.push(`${label}, whose registry entry permits only stage(s) ${finder.stages.map(formatFinderField).join(", ")}`);
  }
  if (finder.kind === "agent") {
    const prompt = finder.prompt_file;
    if (typeof prompt !== "string" || !prompt.trim() || /[\\:\x00-\x1f]/.test(prompt) ||
        prompt.split("/").some((part) => !part || part === "." || part === "..")) {
      errors.push(`${label} without a repository-relative prompt_file`);
    } else {
      governingInputs?.add(prompt);
    }
  }
}

// v3 keeps the authored lists separate from its selected breadth. Check every
// primary and fallback, including lane PR entries. Record eligibility by
// stage so a rejection for one slot cannot exclude the same ID elsewhere.
export function crossValidateV3Finders(doc, registryDoc, governingInputs, rejected = new Map()) {
  // List syntax belongs to the policy. Only lookup needs a usable registry.
  const errors = registryDoc === undefined ? [] : registryShapeErrors(registryDoc);
  const bySlug = registryDoc !== undefined && !errors.length
    ? new Map((registryDoc.finders ?? []).map((f) => [f.slug, f]))
    : null;
  for (const [stage, table] of Object.entries(doc.stage ?? {})) {
    const slugs = new Set();
    for (const key of ["finders", "finder_fallbacks", "finder"]) {
      if (table?.[key] === undefined) continue;
      if (!Array.isArray(table[key])) {
        errors.push(`[stage.${stage}].${key} must be an array`);
        continue;
      }
      for (const [index, entry] of table[key].entries()) {
        const slug = key === "finder" ? entry?.id : entry;
        if (typeof slug !== "string" || !slug.trim()) {
          errors.push(`[stage.${stage}].${key}[${index}]${key === "finder" ? ".id" : ""} must be a non-empty string`);
          continue;
        }
        slugs.add(slug);
      }
    }
    if (bySlug) {
      const invalid = new Set();
      for (const slug of slugs) {
        const before = errors.length;
        checkFinder(stage, slug, bySlug.get(slug), errors, governingInputs);
        if (errors.length > before) invalid.add(slug);
      }
      rejected.set(stage, invalid);
    }
  }
  return errors;
}

// The optional fields of $defs.strategy_profile, checked against the schema
// by the conformance suite. A strategy's table name never determines its shape.
const TOPOLOGY_SPECIFIC_FIELDS = Object.freeze(["coordination", "selection", "synthesis", "min_agents", "distinct_families"]);
export const TOPOLOGY_FIELDS = Object.freeze({
  "single-agent": Object.freeze([]),
  "lead-and-workers": Object.freeze(["coordination", "min_agents"]),
  "independent-proposals": TOPOLOGY_SPECIFIC_FIELDS,
  "human-directed": Object.freeze([]),
});

// Intake id, v2 breadth field, reader option and CLI flag.
export const SESSION_LIMITS = [
  ["parallel-lanes", "max_parallel_agents", "lanes", "--lanes"],
  ["in-flight", "max_in_flight", "maxInFlight", "--max-in-flight"],
  ["agent-runs", "max_agent_runs", "maxAgentRuns", "--max-agent-runs"],
];

function checkFlight(errors, lanes, flight, strategy) {
  if (lanes === "auto" || flight >= lanes) return;
  const floor = strategy?.coordination === "parallel-when-independent" ? strategy.min_agents : 1;
  errors.unshift(`in-flight ${flight} is below parallel-lanes ${lanes}; raise in-flight to ${Math.max(lanes, floor)}` +
    (lanes < floor ? ` and parallel-lanes to ${floor}` : flight >= floor ? ` or lower parallel-lanes to ${flight}` : " (no lower lane count fits the strategy and in-flight limit)"));
}

// V2 budgets include the lead. V3 budgets cover only the lane's sub-agents.
function strategyBudgetErrors(strategy, breadth, breadthName, { countLead, numeric }) {
  const { name, topology, min_agents: minAgents, synthesis, coordination } = strategy ?? {};
  const topologies = Object.keys(TOPOLOGY_FIELDS);
  if (!topologies.includes(topology)) {
    const choices = `${topologies.slice(0, -1).join(", ")} or ${topologies.at(-1)}`;
    return [`[strategy.${name}].topology must be ${choices}, got ${JSON.stringify(topology) ?? "missing"}`];
  }
  const allowed = TOPOLOGY_FIELDS[topology];
  const errors = [];
  for (const field of TOPOLOGY_SPECIFIC_FIELDS) {
    if (strategy[field] !== undefined && !allowed.includes(field)) {
      errors.push(`[strategy.${name}].${field} is not allowed with topology ${topology}`);
    }
  }
  if (errors.length || !allowed.includes("min_agents")) return errors;
  if (coordination !== undefined && coordination !== "parallel-when-independent") {
    errors.push(`[strategy.${name}].coordination must be "parallel-when-independent" or absent, got ${JSON.stringify(coordination)}`);
  }
  if (synthesis !== undefined && typeof synthesis !== "boolean") {
    errors.push(`[strategy.${name}].synthesis must be a boolean, got ${JSON.stringify(synthesis)}`);
  }
  if (!Number.isInteger(minAgents) || minAgents < 1) {
    errors.push(`[strategy.${name}].min_agents must be a positive integer, got ${JSON.stringify(minAgents)}`);
    return errors;
  }
  const agents = topology === "lead-and-workers" && !countLead ? minAgents - 1 : minAgents;
  const requiredRuns = synthesis === true ? agents + 1 : agents;
  const { max_parallel_agents: maxParallel, max_agent_runs: maxRuns } = breadth;
  const unmet = [];
  if (maxRuns < requiredRuns) unmet.push(`max_agent_runs >= ${requiredRuns}`);
  if (coordination === "parallel-when-independent" && maxParallel < agents) unmet.push(`max_parallel_agents >= ${agents}`);
  if (unmet.length) {
    const parallel = coordination === "parallel-when-independent";
    if (numeric && parallel && countLead && breadth.max_in_flight < agents) unmet.push(`max_in_flight >= ${agents}`);
    const fits = Math.min(maxRuns - Number(synthesis === true), parallel ? maxParallel : Infinity) + (minAgents - agents);
    const repair = !numeric ? "" : fits >= 2 ? ` — lower min_agents to ${fits} or raise limits` : " — no smaller legal strategy of this topology fits";
    errors.push(
      `strategy "${name}" (min_agents=${minAgents}, coordination=${coordination ?? "sequential"}` +
        `${allowed.includes("synthesis") ? `, synthesis=${synthesis === true}` : ""}) is incompatible with ` +
        `[breadth.${breadthName}] (max_parallel_agents=${maxParallel}, max_agent_runs=${maxRuns})${repair}: needs ${unmet.join(" and ")}`,
    );
  }
  return errors;
}

export function crossValidate(
  resolved,
  registryDoc,
  taskTargets,
  { registryRequired = true, registrySupplied = registryDoc !== null && registryDoc !== undefined, governingInputs } = {},
) {
  const errors = [];

  for (const key of GATE_KEYS) {
    const target = resolved.gates[key];
    if (taskTargets instanceof Set && !taskTargets.has(target)) {
      const gateTable = resolved.run?.gates && Object.hasOwn(resolved.run.gates, key)
        ? `[run.${resolved.run.name}].gates`
        : "[gates]";
      errors.push(`${gateTable}.${key} = "${target}" is not an existing Taskfile target`);
    }
  }
  if (!(taskTargets instanceof Set)) {
    errors.push("indeterminate: no Taskfile target list was supplied — gate slugs could not be checked");
    if (taskTargets?.unusable) errors.push(taskTargets.unusable);
  }

  // Stage-has-no-finders uses only the already-resolved policy shape
  // (rounds, stages) — no registry needed — so it runs UNCONDITIONALLY,
  // independent of whether a registry was supplied.
  //
  // Confidence finders (challenge, review) spend the independent rounds
  // envelope ([rounds.<policy>]) and never consume [breadth].max_agent_runs
  // (specs/dev-flow-v2.md § breadth, review/SKILL.md).
  // max_agent_runs is reserved for implementer lanes, synthesis, and
  // remediation. No breadth-sufficiency check is owed here.
  for (const stage of CONFIDENCE_STAGES) {
    const s = resolved.stages[stage];
    const cap = resolved.rounds[stage];
    // A merge-base HISTORICAL DECODE (decodeHistoricalPolicy, the only
    // source that sets `decodedFrom`) always reports built-in-default empty
    // stage finders by construction — addendum 6 (registry-sourced finders/
    // roles/tiers for the decode path) is deliberately deferred, low
    // priority. That is a documented, deferred LIMITATION, not the kind of
    // genuine "[stage.*] misconfigured" mistake this check exists to catch
    // on the operating v2 path (or a v2-shaped merge-base, which resolves
    // its OWN real stages via resolveV2 and is not exempted here) — review
    // round 2, confirmed: without this exemption, the breadth/finders check
    // this same round's fix made unconditional (see the comment above) made
    // EVERY historical-decode resolution with a nonzero cap fail cross-
    // validation outright, a regression this fix introduced while closing
    // that gap.
    if (cap > 0 && s.finders.length === 0 && resolved.decodedFrom === undefined) {
      errors.push(`[stage.${stage}] has no finders configured but [rounds.${resolved.rounds.policy}].${stage} is ${cap} (> 0)`);
    }
  }

  // The same "no finders but nonzero cap" defect the loop above catches for
  // CONFIDENCE_STAGES, but integration is deliberately not one of those
  // (it is not a confidence stage — no challenge/review-style primary+
  // retry+fallback chain claim to breadth-check, so it stays out of the
  // loop above rather than widening CONFIDENCE_STAGES' own meaning).
  // Shepherd-stage cloud finding, confirmed: a positive
  // [rounds.*].integration with no configured [stage.integration] finders
  // exited 0 — the resolved integration stage then has no configured
  // source for checks, the Codex cycle, or thread evidence, so it could
  // never actually obtain the current-head result its own nonzero
  // allowance requires. Same historical-decode exemption as above, for the
  // same reason (addendum 6, deferred).
  const integrationCap = resolved.rounds.integration;
  if (integrationCap > 0 && resolved.stages.integration.finders.length === 0 && resolved.decodedFrom === undefined) {
    errors.push(`[stage.integration] has no finders configured but [rounds.${resolved.rounds.policy}].integration is ${integrationCap} (> 0)`);
  }

  errors.push(...strategyBudgetErrors(resolved.strategy, resolved.breadth, resolved.breadth.policy, { countLead: true }));

  // Supplied-ness is tracked apart from the parsed value: a --registry file
  // holding null, false, 0 or "" was supplied, and is refused as not an
  // object rather than reported as absent (harmon-devkit#730).
  const registryShape = registrySupplied ? registryShapeErrors(registryDoc) : [];
  errors.push(...registryShape);
  if (registrySupplied) {
    // These two read only the resolved policy, so a malformed registry
    // does not skip them: they ran whenever a registry was supplied before
    // the shape check existed, and still do (harmon-devkit#730).
    //
    // Same historical-decode exemption as the stage-finders check above,
    // for the same reason: builtinRolesDefault() always reports empty
    // families on that path by construction (addendum 6's registry-
    // sourced roles is deferred) — a documented, deferred limitation,
    // not a genuine [role.*] misconfiguration on the operating path.
    for (const [role, r] of Object.entries(resolved.roles)) {
      if (r.families.length === 0 && resolved.decodedFrom === undefined) {
        errors.push(`[role.${role}] has no resolvable family: "families" is empty`);
      }
    }
    // Present-but-empty is not the documented "unrestricted" default
    // (that's absent/null) — it is a narrower-than-anything allowlist
    // admitting NO harness at all, so dispatch for this stage can never
    // succeed. Shepherd-stage cloud finding (round 3), confirmed: `[]`
    // is truthy in JS, so `if (s.pool)` entered the pool branch, but the
    // loop over zero entries raised nothing — the stage's dispatch
    // deadlock was never reported as a policy validation error.
    for (const [stage, s] of Object.entries(resolved.stages)) {
      if (s.pool && s.pool.length === 0) {
        errors.push(`[stage.${stage}].pool is present but empty — no harness could ever implement this stage; omit it for "every eligible harness" or list at least one`);
      }
    }
  }
  if (registrySupplied && registryShape.length === 0) {
    const familySlugs = new Set((registryDoc.families || []).map((f) => f.slug));
    const familyBySlug = new Map((registryDoc.families || []).map((f) => [f.slug, f]));
    const harnessSlugs = new Set((registryDoc.harnesses || []).map((h) => h.slug));
    const harnessBySlug = new Map((registryDoc.harnesses || []).map((h) => [h.slug, h]));
    const finderBySlug = new Map((registryDoc.finders || []).map((f) => [f.slug, f]));

    for (const [role, r] of Object.entries(resolved.roles)) {
      for (const fam of r.families) {
        if (!familySlugs.has(fam)) errors.push(`[role.${role}].families references unknown family "${fam}"`);
      }
      // Family/harness/tier are checked jointly, not as independent slug
      // memberships — shepherd-stage cloud finding, confirmed: existence
      // checks alone let a role select a harness whose registry-declared
      // family_constraint excludes every family the role itself declared,
      // or a harness whose own `roles[]` list does not include this role
      // (e.g. an implementer-only harness assigned to `reviewer`), or a
      // tier no model in any of the role's families can ever provide —
      // every one of those resolves with no cross-validation error today.
      const knownHarnesses = [];
      for (const h of r.harnesses) {
        const harness = harnessBySlug.get(h);
        if (!harness) {
          errors.push(`[role.${role}].harnesses references unknown harness "${h}"`);
          continue;
        }
        knownHarnesses.push({ slug: h, harness });
        if (harness.roles !== undefined && !Array.isArray(harness.roles)) {
          errors.push(`[role.${role}].harnesses includes "${h}", whose registry roles field is not an array`);
        } else if (harness.roles !== undefined && !harness.roles.includes(role)) {
          errors.push(`[role.${role}].harnesses includes "${h}", whose registry entry permits only role(s) ${harness.roles.join(", ")}`);
        }
      }
      // Family compatibility is an ORDERED PREFERENCE, not a per-entry
      // requirement (openspec/changes/dev-flow-v2/specs/registry/spec.md
      // "Harnesses advertise executable role support": "select a family
      // first and then the first compatible, available harness within
      // that family; an incompatible harness SHALL be skipped without
      // changing families") — post-merge cloud review, confirmed: the
      // prior per-harness loop hard-errored on the FIRST harness whose
      // fixed family_constraint excluded the role's families, even when a
      // LATER harness in the same list was compatible (e.g. families =
      // ["gpt"], harnesses = ["claude-code", "codex-cli"] refused outright
      // instead of falling through to codex-cli). "broker" family_constraint
      // means the harness resolves its family at runtime (no fixed family
      // to check against, so always counts as compatible here); only
      // "fixed" constrains which of the role's own families can satisfy
      // it. Only error when NONE of the role's known harnesses can serve
      // the resolved family — unknown-harness-reference and
      // role-permission stay per-entry absolute errors above, since
      // neither is the family-preference-skip this spec text covers.
      if (knownHarnesses.length > 0) {
        const anyFamilyCompatible = knownHarnesses.some(
          ({ harness }) => harness.family_constraint?.kind !== "fixed" || r.families.includes(harness.family_constraint.family),
        );
        if (!anyFamilyCompatible) {
          const fixedFamilies = knownHarnesses
            .filter(({ harness }) => harness.family_constraint?.kind === "fixed")
            .map(({ harness }) => harness.family_constraint.family);
          errors.push(
            `[role.${role}].harnesses (${knownHarnesses.map(({ slug }) => slug).join(", ")}) has no entry compatible with ` +
              `[role.${role}].families (${r.families.join(", ") || "none"}) — checked fixed families: ${fixedFamilies.join(", ") || "none"}`,
          );
        }
      }
      // A family's own `models[].tier` list is additive, like `finder.stages`
      // above: a registry that doesn't populate it (or doesn't populate it
      // for any family this role declares) carries no tier-achievability
      // evidence either way and is unrestricted, not an error. Only once at
      // least one declared family DOES carry model-tier data does an
      // unachievable tier become checkable — and, having that data, refused.
      //
      // This asks whether the POLICY can serve its own roles, so it reads the
      // AUTHORED tier (authoredTierOf); an input-driven tier no family can
      // serve is tierAchievabilityWarnings()'s advisory instead.
      const authoredTier = authoredTierOf(r);
      if (r.families.length > 0) {
        const tierAwareFamilies = r.families.filter((famSlug) => Array.isArray(familyBySlug.get(famSlug)?.models));
        if (tierAwareFamilies.length > 0) {
          const achievable = tierAwareFamilies.some((famSlug) => familyBySlug.get(famSlug).models.some((m) => sameTier(m.tier, authoredTier)));
          if (!achievable) {
            errors.push(`[role.${role}] tier "${authoredTier}" is not achievable by any model in its declared families (${r.families.join(", ")})`);
          }
        }
      }
    }

    for (const [stage, s] of Object.entries(resolved.stages)) {
      for (const slug of [...s.finders, ...s.finder_fallbacks]) {
        checkFinder(stage, slug, finderBySlug.get(slug), errors, governingInputs);
      }
      if (s.pool) {
        // An empty pool is reported above, independent of the registry.
        const errorsBeforePool = errors.length;
        for (const slug of s.pool) {
          if (!harnessSlugs.has(slug)) {
            errors.push(`[stage.${stage}].pool references unknown harness "${slug}"`);
            continue;
          }
          // Role fitness, as for [role.*].harnesses above. Only an ABSENT
          // roles field (a registry predating it) stays unrestricted; a
          // present non-array is malformed (harmon-devkit#734 gap 6).
          const harness = harnessBySlug.get(slug);
          const role = STAGE_ROLES[stage];
          if (harness.roles === undefined) continue;
          if (!Array.isArray(harness.roles)) {
            errors.push(`[stage.${stage}].pool includes "${slug}", whose registry roles field is not an array`);
          } else if (!harness.roles.includes(role)) {
            errors.push(`[stage.${stage}].pool includes "${slug}", whose registry entry permits only role(s) ${harness.roles.join(", ")}, not ${role}`);
          }
        }
        // One member must also run the role at its authored tier (#2406). The
        // role's families and harnesses are preferences and stay out of it.
        const role = STAGE_ROLES[stage];
        const tier = authoredTierOf(resolved.roles[role]);
        const anyFamily = { families: [...familyBySlug.keys()] };
        if (errors.length === errorsBeforePool && s.pool.length > 0 &&
          !hasExecutableTuple({ role, roleConfig: anyFamily, tier, pool: s.pool, harnessBySlug, familyBySlug })) {
          errors.push(`[stage.${stage}].pool (${s.pool.join(", ")}) has no harness that can run the ${role} at tier "${tier}"`);
        }
      }
    }

    // specs/dev-flow-v2.md: "A council requiring N distinct families...
    // requires at least N eligible families in the implement-stage pool."
    // Shepherd-stage cloud finding (round 3), confirmed: the pool-harness
    // loop above only proves each slug EXISTS, never how many DISTINCT
    // families the eligible harnesses collectively span — a council
    // requiring 3 distinct families could resolve successfully against a
    // pool of harnesses all fixed to the SAME family, which can never
    // actually dispatch 3 distinct-family proposals. Only "fixed"
    // family_constraint harnesses count toward the guaranteed-distinct set
    // — a "broker" harness's actual family is chosen at runtime and cannot
    // be statically proven distinct from another broker's choice, so
    // counting it here would risk silently accepting an unsatisfiable
    // pool, the opposite of what this check exists to catch.
    if (resolved.strategy?.topology === "independent-proposals" && resolved.strategy.distinct_families === true && Number.isInteger(resolved.strategy.min_agents)) {
      const requiredFamilies = resolved.strategy.min_agents;
      const configuredPool = resolved.stages.implement.pool;
      const eligibleSlugs = Array.isArray(configuredPool)
        ? configuredPool.filter((slug) => harnessSlugs.has(slug))
        : (registryDoc.harnesses || []).filter((h) => Array.isArray(h.roles) && h.roles.includes("implementer")).map((h) => h.slug);
      const eligibleFamilies = new Set();
      for (const slug of eligibleSlugs) {
        const harness = harnessBySlug.get(slug);
        if (harness?.family_constraint?.kind === "fixed") eligibleFamilies.add(harness.family_constraint.family);
      }
      if (eligibleFamilies.size < requiredFamilies) {
        errors.push(
          `[strategy.${resolved.strategy.name}].distinct_families requires ${requiredFamilies} distinct eligible families in the implement-stage pool, ` +
            `but only ${eligibleFamilies.size} (${[...eligibleFamilies].join(", ") || "none"}) are available from fixed-family harnesses`,
        );
      }
    }
  } else if (!registrySupplied && registryRequired) {
    errors.push("indeterminate: no registry was supplied — finders/pools/families/harnesses could not be checked");
  }

  return errors;
}

/**
 * Resolve a v2-shaped, already-detected-as-v2 document into the full policy
 * shape. Throws PolicyError on any structural problem. Does not run
 * crossValidate — callers that have a registry/task-target list call that
 * separately and decide whether "indeterminate" blocks them.
 */
const RESOLUTION_AXES = ["rigor", "breadth", "strategy"];

// Capture each selected axis and its source once before any policy path is
// resolved. In particular, callers that validate a branch beside a
// merge-base resolution must carry the same provenance as the governing
// resolution.
function resolveV2WithSources(doc, opts = {}) {
  refuseV3Options(opts);
  const selections = {};
  for (const axis of RESOLUTION_AXES) {
    const value = opts[axis];
    const explicitSource = opts[`${axis}Source`];
    if (explicitSource !== undefined && !["operator", "label"].includes(explicitSource)) {
      throw new PolicyError(`${axis}Source must be "operator" or "label", got ${JSON.stringify(explicitSource)}`);
    }
    if (value === undefined && explicitSource !== undefined) {
      throw new PolicyError(`${axis}Source was given without a ${axis} selection`);
    }
    selections[axis] = {
      value,
      source: value === undefined ? "default" : (explicitSource ?? "operator"),
    };
  }
  return applySessionLimits(resolveV2Core(doc, { ...opts, selections }), opts);
}

function applySessionLimits(resolved, opts) {
  if (!SESSION_LIMITS.some(([, , key]) => opts[key] !== undefined)) return resolved;
  const { breadth, strategy } = resolved;
  resolved.disclosures = SESSION_LIMITS.map(([id, field, key]) => {
    const baseline = breadth[field];
    const supplied = opts[key] !== undefined;
    if (supplied) checkOrchestrationValue(field, opts[key], `operator.${id}`);
    breadth[field] = opts[key] ?? baseline;
    return { kind: "session limit", detail: `${id} ${breadth[field]} (default ${baseline}, source ${supplied ? "operator" : "profile"})` };
  });
  const errors = strategyBudgetErrors(strategy, breadth, breadth.policy, { countLead: true, numeric: true });
  checkFlight(errors, breadth.max_parallel_agents, breadth.max_in_flight, strategy);
  if (errors.length) throw new PolicyError(errors.join("; "));
  return resolved;
}

export function resolveV2(doc, opts = {}) {
  return resolveV2WithSources(doc, opts);
}

// ---------------------------------------------------------------------------
// v3 resolution: the orchestration and run scopes (harmon-devkit#2261), with
// the batch and batch_pr blocks (#2266)
// ---------------------------------------------------------------------------
//
// A schema v3 file resolves by scope (specs/dev-flow-v3.md § "Scopes"):
// `orchestration` ([orchestration] and the selected [profile.*]) and `run`
// (the rigor level, the [rounds.*], [breadth.*] and [gates.*] tables it
// selects, and its checker tier keys). `batch` and `batch_pr` report [batch]
// and [stage.batch_pr] (harmon-devkit#2266). Every value is { value, source },
// the source being one of V3_SOURCES: operator, profile, label, derived
// (selected by the rigor level or implied by other values) or default (the
// repository's own [orchestration], [batch], [stage.batch_pr] or default_*
// value, or the spec's default for it). An operator value records what it
// replaced under `overrides`, so an operator instruction is always visible as
// one.
//
// Deliberately partial. The checker tier keys are reported exactly as the file
// has them until #2263. A v3 resolution always carries an `indeterminate`
// entry, and the CLI exits 3 for it, never 0.
//
// Rigor follows the issue's Risk (harmon-devkit#2262, spec § "Rigor
// resolution"). First match wins: an operator instruction for the issue, one
// for the orchestration, the selected profile's rigor, a trusted rigor:*
// label, [rigor.by_risk] of the effective Risk, then default_rigor. The
// effective Risk is the Risk the issue had when the orchestration started: a
// later increase applies at once, a later decrease only when the maintainer
// confirms that exact value. It is the one value every Risk-keyed safeguard
// reads — the derived rigor, landing alone and the ultrareview
// recommendation — so an orchestration cannot lower any of them by
// reclassifying an issue it executes. `exceptions` lists what the opening
// announcement and the exceptions report must show: every rigor that differs
// from the derived level, every run below default_rigor, every ignored
// decrease, and a start value that was never supplied.
//
// A stage accepts a v3 policy (harmon-devkit#2268): `detect` reports it as
// shape `v3`, every vendored policy-contract.json lists version 3 beside 2,
// and a stage entry point resolves through resolveStagePolicy, which stops a
// v3 resolution as indeterminate — naming the entries above — rather than
// refusing it as an older shape or handing a stage values it cannot read yet.
export const V3_POLICY_SCHEMA_VERSION = 3;
export const V3_SOURCES = Object.freeze(["operator", "profile", "label", "derived", "default"]);
// The top-level keys .devflow.schema.json's policy_v3 allows.
const V3_TOP_LEVEL_KEYS = new Set([
  "schema_version", "default_rigor", "default_strategy", "rigor_order", "tier_order", "orchestration", "batch",
  "profile", "rigor", "rounds", "breadth", "tiers", "review_guidelines", "spend", "tier", "gates", "convergence",
  "role", "stage", "strategy", "findings", "session_defaults",
]);
const V3_ORCHESTRATION_KEYS = ["tier", "lanes", "max_lanes", "max_in_flight", "max_filling_batches"];
const V3_ORCHESTRATION_REQUIRED = ["tier", "lanes", "max_lanes", "max_in_flight"];
const V3_PROFILE_RUN_KEYS = ["rigor", "breadth", "strategy", "gates"];
const V3_ROUND_KEYS = ["challenge", "review", "integration", "fix_pushes", "min_rounds", "wall_clock_min"];
const V3_RIGOR_KEYS = new Set([
  "rounds", "breadth", "gates", "spend", "challenger_tier", "reviewer_tier", "integrator_tier", "effort",
  "implementer_tier_bump", "tier_escalation", "description", "convergence",
]);
const V3_RIGOR_REPORTED_KEYS = ["challenger_tier", "reviewer_tier", "integrator_tier", "effort", "implementer_tier_bump"];
// The [gates] entries that are not a cadence table. max_concurrent_full_gates
// is #2502's scalar and is never read as one.
const V3_GATE_SETTING_TABLES = new Set(["cost", "reuse", "max_concurrent_full_gates"]);
const V3_GATE_MOMENTS = ["after_implement", "after_fix", "before_pr", "after_pr"];
const V3_GATE_TARGET_KEYS = ["after_implement", "after_fix", "after_pr", "every_push", "docs_only"];
const V3_GATE_REQUIRED_KEYS = [...V3_GATE_TARGET_KEYS, "before_pr", "targeted_tests", "fix_proof"];
const V3_GATE_COST_CLASSES = ["light", "medium", "heavy"];
// The schema leaves a cadence table's name free. One name is refused: assigned
// to a plain object it sets the prototype instead of adding a key.
const V3_REFUSED_CADENCE_NAME = "__proto__";
const V3_NO_TARGET_LIST = "indeterminate: no Taskfile target list was supplied — gate slugs could not be checked";
// Keys whose meaning moved in v3 (the spec's "What moves from schema v2"
// table): refused with the new name rather than silently ignored.
const V3_MOVED_KEYS = {
  "top:run": "[run.*] is not a schema v3 table: v3 names its profiles [profile.*]",
  "rigor:orchestrator_tier": "orchestrator_tier moved to [orchestration].tier in schema v3",
  "rigor:implementer_tier": "implementer_tier is not a schema v3 rigor key: the issue's Tier chooses the implementer, and implementer_tier_bump is the opt-in",
  "rounds:remediation": "remediation is renamed fix_pushes in schema v3",
};
// The v3-only options, as library key → CLI flag. Each is refused against a
// governing policy that is not v3, and never handed to a candidate of the
// other shape (candidateOptions).
const V3_ONLY_OPTIONS = [
  ["profile", "--profile"],
  ["orchestrationRigor", "--orchestration-rigor"], ["startRisk", "--risk-at-start"],
  ["riskDecreaseConfirmed", "--risk-decrease-confirmed"], ["riskAccepted", "--risk-accepted"],
  ["finderEvidence", "--finder-evidence"],
];
// How an unset Risk is spelled where a Risk is an input value: the start
// value and the confirmed value. Off RISK_SCALE, so it never names a level.
export const RISK_UNSET = "none";
// What the effective Risk governs. #2262 resolves the value and [batch]
// resolves alone_at_risk (#2266). Resolving
// [stage.batch_pr].recommend_ultrareview_at_risk is still open: its value is
// checked, not reported.
const RISK_SAFEGUARDS = Object.freeze(["rigor", "alone_at_risk", "recommend_ultrareview_at_risk"]);
const V3_INDETERMINATE =
  "indeterminate: schema v3 full registry cross-validation and tier offsets are not resolved yet (harmon-devkit#2263)";

export function isV3Policy(doc) {
  return doc !== null && typeof doc === "object" && doc.schema_version === V3_POLICY_SCHEMA_VERSION;
}

function refuseV3Options(opts) {
  if (opts.lanes === "auto") throw new PolicyError("--lanes auto requires schema_version = 3");
  const given = V3_ONLY_OPTIONS.filter(([key]) => opts[key] !== undefined).map(([, flag]) => flag);
  if (given.length > 0) {
    throw new PolicyError(`${given.join(", ")} select schema v3 orchestration settings, but the governing policy is not schema_version 3`);
  }
}

function isPlainTable(value) {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

function checkV3Keys(table, allowed, kind, errorPath) {
  for (const key of Object.keys(table)) {
    if (allowed.has(key)) continue;
    const moved = V3_MOVED_KEYS[`${kind}:${key}`];
    throw new PolicyError(moved ? `${errorPath}: ${moved}` : `${errorPath} has unknown key "${key}"`);
  }
}

function checkOrchestrationValue(key, value, errorPath, tierOrder) {
  const positive = Number.isSafeInteger(value) && value >= 1;
  const ok = key === "tier" ? typeof value === "string" && tierOrder.includes(value)
    : key === "lanes" ? value === "auto" || positive
      : positive;
  if (!ok) {
    const want = key === "tier" ? `a tier in tier_order (${tierOrder.join(", ")})`
      : key === "lanes" ? '"auto" or an integer >= 1' : "an integer >= 1";
    throw new PolicyError(`${errorPath}.${key} must be ${want}, got ${JSON.stringify(value)}`);
  }
}

function v3Entry(value, source, replaced = null) {
  const entry = { value: structuredClone(value), source };
  if (replaced !== null && !isDeepStrictEqual(replaced.value, value)) {
    entry.overrides = { value: structuredClone(replaced.value), source: replaced.source };
  }
  return entry;
}

function v3TableEntries(table, source) {
  return Object.fromEntries(Object.entries(table).map(([key, value]) => [key, v3Entry(value, source)]));
}

// The caller supplies a snapshot of usable finders, keyed by slug with their
// actual family as the value. A configured name alone proves neither fact.
// Keep the first finder of each other family, then fill from the remaining
// families in preference order, using the implementer's family last on ties.
function selectV3Finders(list, count, { implementer_family: implementer, available }) {
  const seen = new Set();
  const distinct = [], repeated = [], own = [];
  for (const id of list) {
    if (!Object.hasOwn(available, id)) continue;
    const family = available[id];
    if (family === implementer) own.push(id);
    else if (seen.has(family)) repeated.push(id);
    else {
      distinct.push(id);
      seen.add(family);
    }
  }
  // The first own-family finder still adds a distinct family.
  return [...distinct, ...own.slice(0, 1), ...repeated, ...own.slice(1)].slice(0, count);
}

// Only these internal reporting paths collect errors that ordinary library
// callers must receive as PolicyError. Candidate diagnostics never govern.
const V3_REPORT = Symbol("v3-report");

function resolveV3Breadth(doc, pick, table, rounds, evidence, { warnings, exceptions, indeterminate, rejected, validation, report }) {
  const keys = ["challenge_finders", "review_finders", "max_parallel_agents", "max_agent_runs"];
  const mode = Object.hasOwn(doc.breadth, "on_shortfall") ? doc.breadth.on_shortfall : "disclose";
  if (!["disclose", "refuse"].includes(mode)) throw new PolicyError('[breadth].on_shortfall must be "disclose" or "refuse"');
  const lists = {};
  for (const stage of CONFIDENCE_STAGES) {
    const path = `[stage.${stage}].finders`;
    const list = resolveStageArray(doc.stage?.[stage]?.finders, path, []);
    if (new Set(list).size !== list.length || list.some((id) => typeof id !== "string" || !id.trim())) {
      throw new PolicyError(`${path} must contain distinct nonempty finder names`);
    }
    lists[stage] = list;
  }
  // Configuration warnings cover every level, independent of this machine
  // and of the level selected for this run.
  for (const [name, level] of Object.entries(doc.breadth)) {
    if (name === "on_shortfall") continue;
    const path = `[breadth.${name}]`;
    requireExactTable(level, keys, path);
    for (const key of keys) {
      if (!Number.isSafeInteger(level[key]) || level[key] < 1) throw new PolicyError(`${path}.${key} must be a positive integer`);
    }
    for (const stage of CONFIDENCE_STAGES) {
      const requested = level[`${stage}_finders`];
      const configured = lists[stage].length;
      if (configured < requested) warnings.push({
        code: "finder-list-short", stage, breadth: name, configured, requested,
        message: `[stage.${stage}] lists ${configured} finders but ${path} requests ${requested}`,
      });
    }
  }
  if (evidence !== undefined) {
    requireExactTable(evidence, ["implementer_family", "available"], "finderEvidence");
    if (!isPlainTable(evidence.available) || [evidence.implementer_family, ...Object.values(evidence.available)]
      .some((family) => typeof family !== "string" || !/^[a-z0-9]+(?:-[a-z0-9]+)*$/.test(family))) {
      throw new PolicyError("finderEvidence requires an implementer_family slug and an available map of finder IDs to family slugs");
    }
  }
  const breadth = {
    table: pick, ...v3TableEntries(table, pick.source),
    on_shortfall: v3Entry(mode, "default"),
    budget_scope: v3Entry("Only sub-agents started for the lane's own work, excluding flow-dispatched passes", "derived"),
  };
  // Report both stages even when the first one already refuses a shortfall.
  const errors = [];
  for (const stage of CONFIDENCE_STAGES) {
    if (rounds[stage] === 0) continue;
    const requested = table[`${stage}_finders`];
    const configured = lists[stage].length;
    if (evidence === undefined && configured > 0) {
      if (mode === "refuse" && configured < requested) {
        errors.push(`[stage.${stage}] finder shortfall: ${configured} configured of ${requested} requested`);
      } else {
        indeterminate.push(`indeterminate: [stage.${stage}] finder availability unknown without finder evidence`);
      }
      continue;
    }
    // Only primaries define slots. Fallbacks substitute after a runtime retry.
    const eligible = lists[stage].filter((id) => !rejected.get(stage)?.has(id));
    const selected = evidence === undefined ? [] : selectV3Finders(eligible, requested, evidence);
    if (!selected.length) {
      errors.push(`[stage.${stage}] finder unavailable: no usable finder for a positive cap`);
      continue;
    }
    // With a malformed registry no IDs have been rejected yet. The evidence
    // is an upper bound: it can prove a shortage but cannot prove eligibility.
    const shortfall = selected.length < requested
      ? `[stage.${stage}] finder shortfall: ${selected.length} usable of ${requested} requested` : null;
    if (!validation.indeterminate.length) breadth[`${stage}_selected`] = v3Entry(selected, "derived");
    if (shortfall && mode === "refuse") {
      errors.push(shortfall);
    } else if (validation.indeterminate.length) {
      indeterminate.push(`indeterminate: [stage.${stage}] finder availability unknown with a malformed registry`);
    } else if (shortfall) {
      exceptions.push({ code: "finder-shortfall", stage, requested, selected, message: shortfall });
    }
  }
  // Preserve structured registry diagnostics on invalid configurations,
  // even when excluding a rejected primary leaves no usable finder.
  if (errors.length && (report !== "cli" || evidence === undefined || !validation.errors.length)) throw new PolicyError(errors.join("; "));
  validation.errors.push(...errors);
  return breadth;
}

// Schema v3 gates (harmon-devkit#2265, spec § "Gate cadence"). Every
// [gates.<name>] cadence table is validated on every resolution, with
// [gates.cost] and [gates.reuse]: a wrong structure is refused whichever table
// the run selects, so a cadence without its secret scan never waits for the
// level that reaches it. The reader sees no diff: for each moment it reports
// the code list and the docs list, and the consumer that holds the diff picks.
// The secret scan (every_push) is owed on every push, docs-only included, and
// can never be listed for reuse. Cost class describes machine capacity only.
// The full gate is the after_implement target, the one definition #2502's two
// ceilings count, whatever its cost class.
function v3GateTarget(value, where) {
  if (typeof value !== "string" || !GATE_SLUG_RE.test(value)) {
    throw new PolicyError(`${where} = ${JSON.stringify(value)} is not a bare Taskfile target slug (no spaces, slashes, or arguments allowed)`);
  }
}

// Every target a cadence table names, with where it names it.
function v3CadenceTargets(name, table) {
  return [
    ...V3_GATE_TARGET_KEYS.map((key) => [`[gates.${name}].${key}`, table[key]]),
    ...table.before_pr.map((target, i) => [`[gates.${name}].before_pr[${i}]`, target]),
  ];
}

function resolveV3Gates(doc, pick, taskTargets, { warnings, indeterminate, errors }) {
  // Prototype-free, so every accepted table name is an ordinary key of it.
  const cadences = Object.create(null);
  for (const [name, table] of Object.entries(doc.gates)) {
    if (V3_GATE_SETTING_TABLES.has(name)) continue;
    if (!isPlainTable(table)) {
      throw new PolicyError(`[gates].${name} is not a schema v3 gate table: v3 names its cadences [gates.<name>] and a rigor level selects one`);
    }
    const path = `[gates.${name}]`;
    if (name === V3_REFUSED_CADENCE_NAME) throw new PolicyError(`${path} is not a cadence name: a cadence table cannot be named ${name}`);
    checkV3Keys(table, new Set([...V3_GATE_REQUIRED_KEYS, "docs_only_paths"]), "gates", path);
    for (const key of V3_GATE_REQUIRED_KEYS) {
      if (!Object.hasOwn(table, key)) throw new PolicyError(`${path} is missing "${key}"`);
    }
    if (!Array.isArray(table.before_pr) || table.before_pr.length === 0 || new Set(table.before_pr).size !== table.before_pr.length) {
      throw new PolicyError(`${path}.before_pr must be a non-empty array of distinct Taskfile targets`);
    }
    for (const [where, target] of v3CadenceTargets(name, table)) v3GateTarget(target, where);
    if (typeof table.targeted_tests !== "boolean") throw new PolicyError(`${path}.targeted_tests must be a boolean`);
    if (table.fix_proof !== "fail-then-pass") {
      throw new PolicyError(`${path}.fix_proof must be "fail-then-pass", got ${JSON.stringify(table.fix_proof)}`);
    }
    // Absent means no diff is docs-only. A present list is held to the schema.
    const paths = table.docs_only_paths;
    if (paths !== undefined && (!Array.isArray(paths) || paths.length === 0 || new Set(paths).size !== paths.length ||
      paths.some((p) => typeof p !== "string" || p.length === 0))) {
      throw new PolicyError(`${path}.docs_only_paths must be a non-empty array of distinct non-empty strings when present`);
    }
    cadences[name] = table;
  }
  const cost = doc.gates.cost;
  if (!isPlainTable(cost)) throw new PolicyError("schema v3 policy has no [gates.cost] table");
  for (const [gate, costClass] of Object.entries(cost)) {
    v3GateTarget(gate, "[gates.cost] key");
    if (!V3_GATE_COST_CLASSES.includes(costClass)) {
      throw new PolicyError(`[gates.cost].${gate} = ${JSON.stringify(costClass)} is not a cost class (${V3_GATE_COST_CLASSES.join(", ")})`);
    }
  }
  const reuse = doc.gates.reuse ?? {};
  if (!isPlainTable(reuse)) throw new PolicyError("[gates.reuse] must be a table");
  for (const [gate, on] of Object.entries(reuse)) {
    v3GateTarget(gate, "[gates.reuse] key");
    // Listing is refused whatever the value: `false` today is one edit from `true`.
    const scan = Object.keys(cadences).find((name) => cadences[name].every_push === gate);
    if (scan !== undefined) {
      throw new PolicyError(`[gates.reuse] lists "${gate}", the secret scan [gates.${scan}].every_push names: it reads the pushed history and is never reused`);
    }
    if (gate === "security" || gate.startsWith("security:")) {
      throw new PolicyError(`[gates.reuse] lists "${gate}": security and every security: target are never reused`);
    }
    if (typeof on !== "boolean") throw new PolicyError(`[gates.reuse].${gate} must be a boolean`);
  }

  // An unknown target stops the run only where the selected cadence names it.
  // Elsewhere it is a warning, so a dormant typo in the governing copy never
  // refuses the change that repairs it.
  const references = Object.entries(cadences).flatMap(([name, table]) => v3CadenceTargets(name, table).map((ref) => [name, ...ref]));
  if (taskTargets instanceof Set) {
    for (const [name, where, target] of references) {
      if (taskTargets.has(target)) continue;
      const message = `${where} = "${target}" is not an existing Taskfile target`;
      if (name === pick.value) errors.push(message);
      else warnings.push({ code: "gate-target-unknown", subject: where, message });
    }
    for (const [key, entries] of [["cost", cost], ["reuse", reuse]]) {
      for (const gate of Object.keys(entries)) {
        if (taskTargets.has(gate)) continue;
        warnings.push({ code: "gate-target-unknown", subject: `[gates.${key}].${gate}`, message: `[gates.${key}] names "${gate}", which is not an existing Taskfile target` });
      }
    }
  } else {
    indeterminate.push(V3_NO_TARGET_LIST);
    if (taskTargets?.unusable) indeterminate.push(taskTargets.unusable);
  }
  // One class for every gate the gate tables name, a cadence or the reuse
  // table: a gate without an entry is heavy, so an unclassified gate is never
  // admitted as a cheap one.
  const unlisted = [...new Set([...references.map(([, , target]) => target), ...Object.keys(reuse)])].filter((gate) => !Object.hasOwn(cost, gate));
  if (unlisted.length > 0) {
    warnings.push({ code: "gate-cost-default", gates: unlisted, message: `[gates.cost] has no entry for ${unlisted.join(", ")}: resolved as heavy` });
  }
  const table = cadences[pick.value];
  const selected = (value) => v3Entry(value, pick.source);
  return {
    table: pick,
    ...v3TableEntries(table, pick.source),
    docs_only_paths: v3Entry(table.docs_only_paths ?? [], Object.hasOwn(table, "docs_only_paths") ? pick.source : "default"),
    moments: selected(Object.fromEntries(V3_GATE_MOMENTS.map((moment) => [moment, { code: [].concat(table[moment]), docs: [table.docs_only] }]))),
    owed_every_push: selected([table.every_push]),
    full_gate: selected(table.after_implement),
    cost: v3Entry({ ...Object.fromEntries(unlisted.map((gate) => [gate, "heavy"])), ...cost }, "default"),
    reuse: v3Entry(Object.keys(reuse).filter((gate) => reuse[gate]).sort(), "default"),
  };
}

// [batch] and [stage.batch_pr] (harmon-devkit#2266) are closed tables of single
// values. Each key is [spec default, rule], the rule being the smallest integer
// allowed or the list of values allowed.
const V3_BATCH_KEYS = Object.freeze({
  target_issues: [5, 1],
  target_hours: [24, 1],
  max_issues: [15, 1],
  max_hours: [72, 1],
  max_fix_prs: [3, 0],
  alone_at_risk: ["critical", RISK_SCALE],
  single_issue: ["direct", ["direct"]],
  tip_ci: ["build", ["none", "build", "full"]],
});
const V3_BATCH_PR_KEYS = Object.freeze({
  min_other_families: [1, 0],
  on_no_other_family: ["disclose", ["disclose", "refuse"]],
  recommend_ultrareview_at_risk: ["critical", RISK_SCALE],
});
// Each target and the hard cap it may not pass.
const V3_BATCH_CAPS = [["target_issues", "max_issues"], ["target_hours", "max_hours"]];

// An absent table or key takes the spec's default.
function readV3Values(table, path, keys) {
  const given = table === undefined ? {} : table;
  if (!isPlainTable(given)) throw new PolicyError(`${path} must be a table`);
  checkV3Keys(given, new Set(Object.keys(keys)), "batch", path);
  return Object.fromEntries(Object.entries(keys).map(([key, [fallback, rule]]) => {
    const value = Object.hasOwn(given, key) ? given[key] : fallback;
    const listed = Array.isArray(rule);
    if (!(listed ? rule.includes(value) : Number.isSafeInteger(value) && value >= rule)) {
      const want = listed ? `one of ${rule.join(", ")}` : `an integer >= ${rule}`;
      throw new PolicyError(`${path}.${key} must be ${want}, got ${JSON.stringify(value)}`);
    }
    return [key, value];
  }));
}

function resolveV3Batch(doc) {
  const values = readV3Values(doc.batch, "[batch]", V3_BATCH_KEYS);
  // Compared after defaults, so one side set alone can break a pair.
  for (const [target, cap] of V3_BATCH_CAPS) {
    if (values[target] <= values[cap]) continue;
    const shown = (key) => `${key} = ${values[key]}${Object.hasOwn(doc.batch ?? {}, key) ? "" : " (the spec's default)"}`;
    throw new PolicyError(`[batch].${shown(target)} is above its hard cap [batch].${shown(cap)}`);
  }
  const batch = v3TableEntries(values, "default");
  // What the configuration means; the orchestrator does the landing (#2284).
  if (values.target_issues === 1 && values.single_issue === "direct") {
    batch.landing = v3Entry("every issue lands through its own pull request", "derived");
  }
  // The third key is checked with its table but not reported: see RISK_SAFEGUARDS.
  const { recommend_ultrareview_at_risk: _open, ...batchPr } = readV3Values(doc.stage?.batch_pr, "[stage.batch_pr]", V3_BATCH_PR_KEYS);
  return { batch, batch_pr: v3TableEntries(batchPr, "default") };
}

// The values a Risk input (the start value, a confirmed decrease) may take.
export const RISK_INPUT_VALUES = Object.freeze([...RISK_SCALE, RISK_UNSET]);

function checkRiskInput(value, what) {
  if (RISK_INPUT_VALUES.includes(value)) return value;
  throw new PolicyError(`${what} must be one of [${RISK_INPUT_VALUES.join(", ")}], got ${JSON.stringify(value)}`);
}

// [rigor.by_risk]: every Risk, each naming a level on rigor_order that has its
// own [rigor.<level>] table. Checked on every resolution, not only when a
// Risk selects the entry, so a broken map never waits for the issue that
// reaches it.
function validateByRisk(doc) {
  const byRisk = doc.rigor?.by_risk;
  if (byRisk === undefined) throw new PolicyError("schema v3 policy has no [rigor.by_risk] table");
  requireExactTable(byRisk, RISK_SCALE, "[rigor.by_risk]");
  for (const risk of RISK_SCALE) {
    const level = byRisk[risk];
    if (typeof level !== "string" || !doc.rigor_order.includes(level)) {
      throw new PolicyError(`[rigor.by_risk].${risk} must name a level on rigor_order (${doc.rigor_order.join(", ")}), got ${JSON.stringify(level)}`);
    }
    if (!isPlainTable(doc.rigor[level])) {
      throw new PolicyError(`[rigor.by_risk].${risk} names "${level}", which has no [rigor.${level}] table`);
    }
  }
  return byRisk;
}

// The effective Risk (spec § "Rigor resolution"): the Risk as of the
// orchestration's start, raised at once by a later increase and lowered only
// by a decrease the maintainer confirmed to exactly the current value. Raise
// and decrease are decided by RISK_SCALE rank alone, an unset Risk ranking
// below every value. A decrease is measured from the higher of the start Risk
// and the accepted Risk (the high-water of raises this orchestration already
// applied), so falling back from an applied raise is a decrease too. Without
// a start value the current Risk is used and the gap is reported, because a
// decrease cannot be detected.
//
// One rigor-only hold sits beside it: an issue with no Risk at the start ran
// at default_rigor, so a first Risk that derives a lower level holds the rigor
// at default_rigor until the maintainer confirms that Risk. The effective Risk
// itself still rises, for landing alone and the ultrareview recommendation.
function resolveEffectiveRisk(doc, byRisk, opts) {
  const exceptions = [];
  const warnings = [];
  const indeterminate = [];
  // The current Risk is --risk: absent means unset, and any value off
  // RISK_SCALE (the `conflict` sentinel, a literal "none") is unknowable, as
  // it is for the derived Tier.
  const rawCurrent = opts.issueTier?.risk;
  const currentUnset = rawCurrent === undefined || rawCurrent === null;
  const current = currentUnset ? RISK_UNSET : rawCurrent;
  const currentKnown = currentUnset || RISK_SCALE.includes(current);
  let start = null;
  if (opts.startRisk !== undefined) {
    const input = opts.startRisk;
    if (!isPlainTable(input)) throw new PolicyError("startRisk must be { value, actor, trusted }");
    const unknown = Object.keys(input).filter((key) => !["value", "actor", "trusted"].includes(key));
    if (unknown.length > 0) throw new PolicyError(`startRisk has unknown key(s) ${unknown.join(", ")}`);
    checkRiskInput(input.value, "the Risk at the orchestration's start");
    if (input.actor !== undefined && input.actor !== null && (typeof input.actor !== "string" || input.actor.length === 0)) {
      throw new PolicyError(`the actor that set the start Risk must be a non-empty login, got ${JSON.stringify(input.actor)}`);
    }
    if (input.trusted !== undefined && typeof input.trusted !== "boolean") {
      throw new PolicyError(`whether the start Risk's actor is trusted must be a boolean, got ${JSON.stringify(input.trusted)}`);
    }
    start = { value: input.value, actor: input.actor ?? null, trusted: input.trusted === true };
  }
  const confirmed = opts.riskDecreaseConfirmed === undefined ? null : checkRiskInput(opts.riskDecreaseConfirmed, "the confirmed Risk decrease");
  // The accepted Risk: the highest Risk a raise during this orchestration
  // already applied. It is always a Risk value, and only meaningful beside a
  // start value.
  let accepted = null;
  if (opts.riskAccepted !== undefined) {
    if (!RISK_SCALE.includes(opts.riskAccepted)) {
      throw new PolicyError(`the accepted Risk must be one of [${RISK_SCALE.join(", ")}], got ${JSON.stringify(opts.riskAccepted)}`);
    }
    if (start === null) throw new PolicyError("the accepted Risk needs the Risk at the orchestration's start");
    accepted = opts.riskAccepted;
  }
  const rank = (risk) => (risk === RISK_UNSET ? -1 : RISK_SCALE.indexOf(risk));
  const levelRank = (level) => doc.rigor_order.indexOf(level);
  const shown = (risk) => (risk === RISK_UNSET ? null : risk);
  const named = (risk) => (risk === RISK_UNSET ? "unset" : risk);
  // The Risk a decrease is measured from, and where it came from.
  const [base, baseSource] = start === null ? [null, null]
    : accepted !== null && rank(accepted) > rank(start.value) ? [accepted, "accepted"] : [start.value, "start"];

  let effective;
  let source;
  let ignored = null;
  let confirmedDecrease = null;
  let heldAtDefault = null;
  let confirmationUsed = false;
  if (!currentKnown) {
    indeterminate.push(
      `indeterminate: the current Risk ${JSON.stringify(rawCurrent)} is not one of [${RISK_SCALE.join(", ")}]; ` +
        (start === null ? "no Risk can be derived, so default_rigor applies"
          : `${baseSource === "accepted" ? `the accepted Risk ${named(base)}, raised during the orchestration,` : `the Risk at the orchestration's start, ${named(base)},`} ` +
            "governs, and an increase since then cannot be applied"),
    );
  }
  if (start === null) {
    exceptions.push({
      code: "risk-start-missing",
      message: "the Risk at the orchestration's start was not supplied (--risk-at-start); the current Risk governs, so a decrease since the start cannot be detected",
    });
    indeterminate.push("indeterminate: the Risk at the orchestration's start was not supplied (--risk-at-start), so a decrease since the start cannot be detected");
    [effective, source] = currentKnown ? [current, "current"] : [RISK_UNSET, "indeterminate"];
  } else if (!currentKnown) {
    [effective, source] = [base, baseSource];
  } else if (rank(current) >= rank(base)) {
    [effective, source] = [current, current === base ? baseSource : "current"];
  } else if (confirmed === current) {
    [effective, source] = [current, "confirmed"];
    confirmationUsed = true;
    confirmedDecrease = { from: shown(base), to: shown(current) };
    warnings.push({
      code: "risk-decrease-confirmed",
      message: `the maintainer confirmed the Risk decrease from ${named(base)} to ${named(current)} since the orchestration's start; ${named(current)} governs`,
    });
  } else {
    [effective, source] = [base, baseSource];
    ignored = { from: shown(base), to: shown(current) };
    const from = baseSource === "accepted"
      ? `Risk was raised to ${named(base)} during the orchestration`
      : `Risk was ${named(base)} when the orchestration started${start.actor ? ` (set by ${start.actor})` : ""}`;
    exceptions.push({
      code: "risk-decrease-ignored",
      from: ignored.from,
      to: ignored.to,
      message: `${from} and is now ${named(current)}; ` +
        `the decrease is ignored until the maintainer confirms it, so ${named(base)} still governs the rigor, landing alone and the ultrareview recommendation`,
    });
  }
  // The default_rigor hold: the issue ran at default_rigor at the start.
  if (start !== null && start.value === RISK_UNSET && effective !== RISK_UNSET &&
      levelRank(byRisk[effective]) < levelRank(doc.default_rigor)) {
    if (confirmed === effective) {
      confirmationUsed = true;
      warnings.push({
        code: "rigor-hold-released",
        message: `the maintainer confirmed the first Risk ${effective}, so its level ${byRisk[effective]} applies below default_rigor ${doc.default_rigor}`,
      });
    } else {
      heldAtDefault = { risk: effective, level: byRisk[effective], default_rigor: doc.default_rigor };
      exceptions.push({
        code: "rigor-held-at-default",
        risk: effective,
        level: byRisk[effective],
        default_rigor: doc.default_rigor,
        message: `the issue had no Risk when the orchestration started, so it ran at default_rigor ${doc.default_rigor}; its Risk ${effective} derives ${byRisk[effective]}, ` +
          `below that, so the rigor holds at ${doc.default_rigor} until the maintainer confirms ${effective}`,
      });
    }
  }
  if (confirmed !== null && !confirmationUsed) {
    warnings.push({
      code: "risk-confirmation-unused",
      message: `the confirmed Risk decrease to ${named(confirmed)} does not match a decrease since the orchestration's start, so it changes nothing`,
    });
  }
  const risk = {
    current: currentKnown ? shown(current) : rawCurrent,
    start: start === null ? null : { value: shown(start.value), actor: start.actor, trusted: start.trusted },
    accepted,
    effective: { value: shown(effective), source },
    ignored_decrease: ignored,
    confirmed_decrease: confirmedDecrease,
    held_at_default: heldAtDefault,
    governs: [...RISK_SAFEGUARDS],
  };
  const derived = effective === RISK_UNSET || heldAtDefault !== null
    ? v3Entry(doc.default_rigor, "default")
    : v3Entry(byRisk[effective], "derived");
  return { risk, derived, exceptions, warnings, indeterminate };
}

// The rigor ladder, first match wins: an operator instruction for the issue,
// one for the orchestration, the profile's rigor, a trusted label, then the
// derived level (from [rigor.by_risk], or default_rigor without a Risk).
// Each rung records the one beneath it under `overrides`; an operator entry
// names its scope.
function selectV3Rigor(doc, opts, profile, warnings, derived) {
  const value = opts.rigor;
  const source = opts.rigorSource;
  if (source !== undefined && !["operator", "label"].includes(source)) {
    throw new PolicyError(`rigorSource must be "operator" or "label", got ${JSON.stringify(source)}`);
  }
  if (value === undefined && source !== undefined) throw new PolicyError("rigorSource was given without a rigor selection");
  for (const [what, given] of [["rigor", value], ["orchestration rigor", opts.orchestrationRigor]]) {
    if (given !== undefined && (typeof given !== "string" || given.length === 0)) {
      throw new PolicyError(`${what} selection must be a non-empty name, got ${JSON.stringify(given)}`);
    }
  }
  const fromIssueOperator = value !== undefined && (source ?? "operator") === "operator";
  let entry = derived;
  if (value !== undefined && !fromIssueOperator) entry = v3Entry(value, "label", entry);
  if (profile !== null && Object.hasOwn(profile, "rigor")) {
    if (value !== undefined && !fromIssueOperator && profile.rigor !== value) {
      warnings.push({ code: "profile-override", message: `profile ${JSON.stringify(opts.profile)} overrides rigor ${JSON.stringify(value)} from label with ${JSON.stringify(profile.rigor)}` });
    }
    entry = v3Entry(profile.rigor, "profile", entry);
  }
  if (opts.orchestrationRigor !== undefined) {
    // Validated even when an issue instruction outranks it: an operator typo
    // fails loudly rather than waiting for the issue it would govern.
    resolveRigorLevel(doc, opts.orchestrationRigor);
    entry = { ...v3Entry(opts.orchestrationRigor, "operator", entry), scope: "orchestration" };
  }
  if (fromIssueOperator) entry = { ...v3Entry(value, "operator", entry), scope: "issue" };
  return entry;
}

// What the opening announcement and the exceptions report list about a
// lane's rigor: a level other than the derived one, in either direction, and
// a level below default_rigor, whatever chose it.
function v3RigorExceptions(doc, rigor, derived, risk) {
  const exceptions = [];
  const rank = (level) => doc.rigor_order.indexOf(level);
  const basis = derived.source === "derived" ? `[rigor.by_risk].${risk.effective.value}`
    : risk.held_at_default !== null ? `default_rigor, held until the maintainer confirms Risk ${risk.held_at_default.risk}`
      : "default_rigor, the issue having no Risk";
  if (rigor.source !== "derived" && rigor.source !== "default" && rigor.value !== derived.value) {
    const direction = rank(rigor.value) > rank(derived.value) ? "above" : "below";
    const chosenBy = rigor.source === "operator" ? `an operator instruction for the ${rigor.scope}` : rigor.source === "profile" ? "the selected profile" : "a rigor:* label";
    exceptions.push({
      code: "rigor-off-default",
      source: rigor.source,
      ...(rigor.scope ? { scope: rigor.scope } : {}),
      level: rigor.value,
      derived_level: derived.value,
      direction,
      message: `rigor ${rigor.value}, from ${chosenBy}, is ${direction} the derived level ${derived.value} (${basis})`,
    });
  }
  if (rank(rigor.value) < rank(doc.default_rigor)) {
    exceptions.push({
      code: "rigor-below-default",
      source: rigor.source,
      level: rigor.value,
      default_rigor: doc.default_rigor,
      message: `rigor ${rigor.value} (${rigor.source}) is below default_rigor ${doc.default_rigor}`,
    });
  }
  return exceptions;
}

/**
 * Resolve exactly the supplied schema v3 document into its orchestration and run scopes and
 * its batch tables ([batch] and [stage.batch_pr]).
 * opts: profile (a [profile.*] name), lanes ("auto" or an integer),
 * maxInFlight and maxAgentRuns (integers), rigor/strategy/breadth with rigorSource/
 * strategySource ("operator" | "label"), as for v2: an operator rigor is the
 * instruction for this issue. orchestrationRigor is the operator instruction
 * for the orchestration. The Risk inputs: issueTier.risk (the current Risk),
 * startRisk ({ value, actor, trusted }: the Risk when the orchestration
 * started, `value` a Risk or RISK_UNSET), riskAccepted (the highest Risk a
 * raise during this orchestration already applied) and riskDecreaseConfirmed
 * (the value the maintainer confirmed a decrease to). `run` (a v2 [run.*] profile) is
 * refused. The other tier inputs are not applied and are reported as such.
 * finderEvidence (--finder-evidence JSON file) is a machine snapshot, e.g.
 * { implementer_family: "gpt", available: { "review-a": "gemini" } }.
 * Omission leaves availability indeterminate. An empty map means none usable.
 * registryDoc constrains selection to finders eligible for the stage.
 * taskTargets (a Set of Taskfile target names) lets the gate tables be checked;
 * without one that check is reported indeterminate (resolveV3Gates).
 * resolveMergeBase supplies the governing document and registry for merge-base resolution.
 */
export function resolveV3(doc, opts = {}) {
  if (!isV3Policy(doc)) throw new PolicyError(`the policy is not schema_version ${V3_POLICY_SCHEMA_VERSION}`);
  checkV3Keys(doc, V3_TOP_LEVEL_KEYS, "top", "schema v3 policy");
  for (const [stage, table] of Object.entries(doc.stage ?? {})) {
    if (stage === "expected_activity" || (stage !== "lane_pr" && table?.expected_activity !== undefined))
      throw new PolicyError(`[stage.${stage}]: expected_activity belongs under [stage.lane_pr]`);
  }
  const lane = doc.stage?.lane_pr;
  const activity = lane?.expected_activity === undefined ? undefined :
    resolveExpectedActivity(lane.expected_activity, resolveFinderEntries(lane.finder, "[stage.lane_pr].finder"), "lane_pr");
  if (opts.run !== undefined) {
    throw new PolicyError("--run selects a v2 [run.*] profile; a schema v3 policy names its profiles [profile.*] — select one with --profile");
  }
  const tierOrder = doc.tier_order;
  requireAcceptedTierOrder(tierOrder);

  // ── orchestration scope ─────────────────────────────────────────────────
  const orch = doc.orchestration;
  if (!isPlainTable(orch)) throw new PolicyError("schema v3 policy has no [orchestration] table");
  checkV3Keys(orch, new Set(V3_ORCHESTRATION_KEYS), "orchestration", "[orchestration]");
  for (const key of V3_ORCHESTRATION_REQUIRED) {
    if (!Object.hasOwn(orch, key)) throw new PolicyError(`[orchestration] is missing "${key}"`);
  }
  let profile = null;
  if (opts.profile !== undefined) {
    if (typeof opts.profile !== "string" || !isPlainTable(doc.profile) || !Object.hasOwn(doc.profile, opts.profile)) {
      throw new PolicyError(`profile ${JSON.stringify(opts.profile)} has no [profile.${opts.profile}] table`);
    }
    profile = doc.profile[opts.profile];
    if (!isPlainTable(profile)) throw new PolicyError(`[profile.${opts.profile}] must be a table`);
    checkV3Keys(profile, new Set([...V3_PROFILE_RUN_KEYS, ...V3_ORCHESTRATION_KEYS]), "profile", `[profile.${opts.profile}]`);
    for (const key of V3_PROFILE_RUN_KEYS) {
      if (Object.hasOwn(profile, key) && (typeof profile[key] !== "string" || profile[key].length === 0)) {
        throw new PolicyError(`[profile.${opts.profile}].${key} must be a non-empty string`);
      }
    }
  }
  const orchestration = { profile: profile === null ? v3Entry(null, "default") : v3Entry(opts.profile, "operator") };
  // The other bottom-rung spelling in an [orchestration] or [profile.*] tier
  // resolves as the declared one, with a warning (BUILTIN_TIER_ORDER).
  const tierAliasWarnings = [];
  const orchestrationValue = (key, value, errorPath) => {
    if (key === "tier" && canonicalTier(value, tierOrder) !== value) {
      tierAliasWarnings.push(tierWarning("tier-alias", `${errorPath}.tier`, tierAliasMessage(value, tierOrder, `${errorPath}.tier`)));
      return canonicalTier(value, tierOrder);
    }
    return value;
  };
  for (const key of V3_ORCHESTRATION_KEYS) {
    let entry = Object.hasOwn(orch, key) ? v3Entry(orchestrationValue(key, orch[key], "[orchestration]"), "default") : v3Entry(1, "default");
    checkOrchestrationValue(key, entry.value, "[orchestration]", tierOrder);
    if (profile !== null && Object.hasOwn(profile, key)) {
      const value = orchestrationValue(key, profile[key], `[profile.${opts.profile}]`);
      checkOrchestrationValue(key, value, `[profile.${opts.profile}]`, tierOrder);
      entry = v3Entry(value, "profile");
    }
    orchestration[key] = entry;
  }
  for (const [key, value] of [["lanes", opts.lanes], ["max_in_flight", opts.maxInFlight]]) {
    if (value === undefined) continue;
    checkOrchestrationValue(key, value, "operator", tierOrder);
    orchestration[key] = v3Entry(value, "operator", orchestration[key]);
  }
  // An operator lane count is this orchestration's ceiling too: eight lanes
  // under max_lanes = 5 means eight (the spec's "an operator sets the lane
  // count" scenario), so the ceiling rises with it, reported as an override.
  if (Number.isSafeInteger(opts.lanes) && opts.lanes > orchestration.max_lanes.value) {
    orchestration.max_lanes = v3Entry(opts.lanes, "operator", orchestration.max_lanes);
  }
  const batchBlocks = resolveV3Batch(doc);

  // ── run scope ───────────────────────────────────────────────────────────
  const warnings = [...tierAliasWarnings];
  const select = (axis, fallback) => {
    const value = opts[axis];
    const source = opts[`${axis}Source`];
    if (source !== undefined && !["operator", "label"].includes(source)) {
      throw new PolicyError(`${axis}Source must be "operator" or "label", got ${JSON.stringify(source)}`);
    }
    if (value === undefined && source !== undefined) throw new PolicyError(`${axis}Source was given without a ${axis} selection`);
    // An explicitly empty selection is refused, never read as "no selection".
    if (value !== undefined && (typeof value !== "string" || value.length === 0)) {
      throw new PolicyError(`${axis} selection must be a non-empty name, got ${JSON.stringify(value)}`);
    }
    const fromProfile = profile !== null && Object.hasOwn(profile, axis) ? { value: profile[axis], source: "profile" } : null;
    const lower = fromProfile ?? fallback;
    if (value === undefined) return v3Entry(lower.value, lower.source);
    if ((source ?? "operator") === "operator") return v3Entry(value, "operator", lower);
    if (fromProfile !== null) {
      if (fromProfile.value !== value) {
        warnings.push({ code: "profile-override", message: `profile ${JSON.stringify(opts.profile)} overrides ${axis} ${JSON.stringify(value)} from label with ${JSON.stringify(fromProfile.value)}` });
      }
      return v3Entry(fromProfile.value, "profile");
    }
    return v3Entry(value, "label", fallback);
  };
  resolveRigorLevel(doc, doc.default_rigor); // rigor_order and default_rigor, before by_risk reads them
  const byRisk = validateByRisk(doc);
  const effectiveRisk = resolveEffectiveRisk(doc, byRisk, opts);
  warnings.push(...effectiveRisk.warnings);
  const rigor = selectV3Rigor(doc, opts, profile, warnings, effectiveRisk.derived);
  const { level, profile: rigorTable } = resolveRigorLevel(doc, rigor.value);
  const exceptions = [
    ...v3RigorExceptions(doc, rigor, effectiveRisk.derived, effectiveRisk.risk),
    ...effectiveRisk.exceptions,
  ];
  // The default_rigor hold describes the rigor only when the Risk chose it:
  // when an operator, profile or label level wins, nothing is held.
  if (rigor.source !== "derived" && rigor.source !== "default" && effectiveRisk.risk.held_at_default !== null) {
    exceptions.splice(exceptions.findIndex((e) => e.code === "rigor-held-at-default"), 1);
    effectiveRisk.risk.held_at_default = null;
  }
  checkV3Keys(rigorTable, V3_RIGOR_KEYS, "rigor", `[rigor.${level}]`);
  const strategy = select("strategy", { value: doc.default_strategy, source: "default" });
  const strategyTable = resolveStrategy(doc, strategy.value);

  const roundsName = rigorTable.rounds;
  if (typeof roundsName !== "string") throw new PolicyError(`[rigor.${level}] has no "rounds" pointer`);
  const roundsTable = doc.rounds?.[roundsName];
  if (!isPlainTable(roundsTable)) throw new PolicyError(`[rounds.${roundsName}] is missing (pointed to by [rigor.${level}])`);
  checkV3Keys(roundsTable, new Set([...V3_ROUND_KEYS, "full_gate_runs"]), "rounds", `[rounds.${roundsName}]`);
  for (const key of V3_ROUND_KEYS) {
    if (!Object.hasOwn(roundsTable, key)) throw new PolicyError(`[rounds.${roundsName}] is missing numeric "${key}"`);
    requireNonNegativeInt(roundsTable[key], key, `[rounds.${roundsName}]`);
  }
  let v3FullGateRunsBaseline = null;
  let v3FullGateRunsSource = "default";
  if (Object.hasOwn(roundsTable, "full_gate_runs")) {
    requireBoundedPositiveInt(roundsTable.full_gate_runs, FULL_GATE_RUNS_MIN, FULL_GATE_RUNS_MAX, "full_gate_runs", `[rounds.${roundsName}]`);
    v3FullGateRunsBaseline = roundsTable.full_gate_runs;
    v3FullGateRunsSource = "derived";
  }
  let v3FullGateRunsEntry = v3Entry(v3FullGateRunsBaseline, v3FullGateRunsSource);
  if (opts.fullGateRuns !== undefined) {
    requireBoundedPositiveInt(opts.fullGateRuns, FULL_GATE_RUNS_MIN, FULL_GATE_RUNS_MAX, "full_gate_runs", "operator override");
    v3FullGateRunsEntry = v3Entry(
      opts.fullGateRuns,
      "operator",
      opts.fullGateRuns !== v3FullGateRunsBaseline ? { value: v3FullGateRunsBaseline, source: v3FullGateRunsSource } : undefined,
    );
  }
  let v3MaxConcurrentBaseline = null;
  let v3MaxConcurrentSource = "default";
  if (isPlainTable(doc.gates) && Object.hasOwn(doc.gates, "max_concurrent_full_gates")) {
    requireBoundedPositiveInt(
      doc.gates.max_concurrent_full_gates,
      MAX_CONCURRENT_FULL_GATES_MIN,
      MAX_CONCURRENT_FULL_GATES_MAX,
      "max_concurrent_full_gates",
      "[gates]",
    );
    v3MaxConcurrentBaseline = doc.gates.max_concurrent_full_gates;
    v3MaxConcurrentSource = "default";
  }
  let v3MaxConcurrentEntry = v3Entry(v3MaxConcurrentBaseline, v3MaxConcurrentSource);
  if (opts.maxConcurrentFullGates !== undefined) {
    requireBoundedPositiveInt(
      opts.maxConcurrentFullGates,
      MAX_CONCURRENT_FULL_GATES_MIN,
      MAX_CONCURRENT_FULL_GATES_MAX,
      "max_concurrent_full_gates",
      "operator override",
    );
    v3MaxConcurrentEntry = v3Entry(
      opts.maxConcurrentFullGates,
      "operator",
      opts.maxConcurrentFullGates !== v3MaxConcurrentBaseline ? { value: v3MaxConcurrentBaseline, source: v3MaxConcurrentSource } : undefined,
    );
  }
  // The same forensic floor v2 enforces (resolveRounds).
  const reviewedStageOn = roundsTable.challenge > 0 || roundsTable.review > 0 || roundsTable.integration > 0;
  if (level === "forensic" && reviewedStageOn && roundsTable.min_rounds < 2) {
    throw new PolicyError(`[rounds.${roundsName}]: forensic rigor requires min_rounds >= 2 (got ${roundsTable.min_rounds})`);
  }

  const pointer = (key, entry) => {
    if (typeof entry.value !== "string" || entry.value.length === 0) {
      throw new PolicyError(`[rigor.${level}] has no "${key}" pointer`);
    }
    if (key === "gates" && entry.value === V3_REFUSED_CADENCE_NAME) {
      throw new PolicyError(`gates = ${JSON.stringify(entry.value)} is not a cadence name (selected by ${entry.source === "derived" ? `[rigor.${level}]` : entry.source})`);
    }
    const table = doc[key]?.[entry.value];
    if (!isPlainTable(table) || !Object.hasOwn(doc[key], entry.value) || (key === "gates" && V3_GATE_SETTING_TABLES.has(entry.value))) {
      throw new PolicyError(`[${key}.${entry.value}] is missing (selected by ${entry.source === "derived" ? `[rigor.${level}]` : entry.source})`);
    }
    return table;
  };
  const breadthPick = select("breadth", { value: rigorTable.breadth, source: "derived" });
  const breadthTable = pointer("breadth", breadthPick);
  const gatesPick = profile !== null && Object.hasOwn(profile, "gates")
    ? v3Entry(profile.gates, "profile")
    : v3Entry(rigorTable.gates, "derived");
  pointer("gates", gatesPick);
  // The level's own pointer is checked even when a profile overrides it (#2435).
  if (gatesPick.source === "profile") pointer("gates", v3Entry(rigorTable.gates, "derived"));

  const indeterminate = [
    V3_INDETERMINATE,
    ...effectiveRisk.indeterminate,
  ];
  const rejected = new Map();
  const governingInputs = new Set();
  const issues = crossValidateV3Finders(doc, opts.registryDoc, governingInputs, rejected);
  const validation = {
    errors: issues.filter((e) => !e.startsWith("indeterminate:")),
    indeterminate: issues.filter((e) => e.startsWith("indeterminate:")),
  };
  const breadth = resolveV3Breadth(doc, breadthPick, breadthTable, roundsTable, opts.finderEvidence,
    { warnings, exceptions, indeterminate, rejected, validation, report: opts[V3_REPORT] });
  // Only a resolved primary selection can use runtime substitutes. Keep
  // eligible fallbacks in the governing order, outside the breadth count.
  const stages = activity ? { integration: { expected_activity: activity } } : {};
  for (const stage of CONFIDENCE_STAGES) {
    const selected = breadth[`${stage}_selected`]?.value;
    const chain = doc.stage?.[stage]?.finder_fallbacks;
    if (!selected || !Array.isArray(chain)) continue;
    stages[stage] = {
      finder_fallbacks: [...new Set(chain)].filter((id) => typeof id === "string" && id.trim() &&
        !selected.includes(id) && !rejected.get(stage)?.has(id) && Object.hasOwn(opts.finderEvidence.available, id)),
    };
  }
  const gates = resolveV3Gates(doc, gatesPick, opts.taskTargets, { warnings, indeterminate, errors: validation.errors });
  if (opts.maxAgentRuns !== undefined) {
    checkOrchestrationValue("max_agent_runs", opts.maxAgentRuns, "operator");
    breadth.max_agent_runs = v3Entry(opts.maxAgentRuns, "operator", breadth.max_agent_runs);
  }
  const numeric = SESSION_LIMITS.some(([, , key]) => Number.isSafeInteger(opts[key]));
  const budgetErrors = strategyBudgetErrors(strategyTable, { ...breadthTable, max_agent_runs: breadth.max_agent_runs.value },
    breadthPick.value, { countLead: false, numeric });
  if (numeric) checkFlight(budgetErrors, orchestration.lanes.value, orchestration.max_in_flight.value);
  if (opts[V3_REPORT] === "candidate") validation.errors.push(...budgetErrors);
  else if (budgetErrors.length) throw new PolicyError(budgetErrors.join("; "));
  // --risk is applied above, to the rigor; the inputs that choose the
  // implementer's tier are not, until the v3 tier resolution exists.
  const tierInputs = [
    ...(opts.tierOverrides !== undefined ? ["--tier-overrides"] : []),
    ...(opts.tierLabels !== undefined ? ["--tier-labels"] : []),
    ...(opts.issueTier?.complexity != null || opts.issueTier?.tier != null ? ["--complexity/--stored-tier"] : []),
    ...(opts.pinnedTier !== undefined ? ["--pinned-tier"] : []),
  ];
  if (tierInputs.length > 0) {
    indeterminate.push(`indeterminate: tier inputs (${tierInputs.join(", ")}) are not applied to a schema v3 policy until harmon-devkit#2263`);
  }
  const rigorDerived = (key) => [key, v3Entry(rigorTable[key], "derived")];
  const sessionDefaults = resolveSessionDefaults(doc);
  return {
    policy_schema_version: V3_POLICY_SCHEMA_VERSION,
    source: "operating",
    cross_validation: validation,
    ...(governingInputs.size ? { governing_inputs: [...governingInputs] } : {}),
    orchestration: { ...orchestration, max_concurrent_full_gates: v3MaxConcurrentEntry },
    ...batchBlocks,
    ...(Object.keys(stages).length && { stages }),
    session_defaults: v3TableEntries(sessionDefaults, "default"),
    run: {
      rigor,
      strategy,
      rounds: {
        table: v3Entry(roundsName, "derived"),
        ...v3TableEntries(Object.fromEntries(V3_ROUND_KEYS.map((key) => [key, roundsTable[key]])), "derived"),
        full_gate_runs: v3FullGateRunsEntry,
      },
      breadth,
      gates,
      roles: Object.fromEntries(V3_RIGOR_REPORTED_KEYS.filter((key) => Object.hasOwn(rigorTable, key)).map(rigorDerived)),
      risk: effectiveRisk.risk,
    },
    exceptions,
    warnings,
    indeterminate,
  };
}

function resolveV2Core(doc, opts = {}) {
  const { selections } = opts;
  const runProfiles = validateRunProfiles(doc);
  let selectedRun = null;
  if (opts.run !== undefined) {
    if (typeof opts.run !== "string" || opts.run.length === 0 || !Object.hasOwn(runProfiles, opts.run)) {
      throw new PolicyError(`run profile ${JSON.stringify(opts.run)} has no [run.${opts.run}] table`);
    }
    selectedRun = runProfiles[opts.run];
  }
  // A run profile is one explicit operator instruction, but it must not erase
  // a conflicting scalar operator instruction. It replaces label selections
  // with one warning per changed axis; defaults are not competing choices.
  const runWarnings = [];
  if (selectedRun) {
    const selectedRigorDefaultBreadth = doc.rigor?.[selectedRun.rigor]?.breadth;
    const profileValues = {
      rigor: selectedRun.rigor,
      breadth: selectedRun.breadth,
      strategy: selectedRun.strategy,
    };
    const baselineValues = {
      rigor: doc.default_rigor,
      breadth: selectedRigorDefaultBreadth,
      strategy: doc.default_strategy,
    };
    for (const axis of ["rigor", "breadth", "strategy"]) {
      const { value: requestedValue, source } = selections[axis];
      const value = requestedValue === undefined ? baselineValues[axis] : requestedValue;
      const selected = profileValues[axis];
      const valueText = (v) => JSON.stringify(v) ?? "undefined";
      if (requestedValue !== undefined && source === "operator" && value !== selected) {
        throw new PolicyError(
          `run profile ${JSON.stringify(opts.run)} conflicts with explicit operator ${axis} ${valueText(value)}; profile selects ${valueText(selected)}`,
        );
      }
      if (source === "label" && requestedValue !== undefined && value !== selected) {
        runWarnings.push({
          code: "run-profile-override",
          message: `run profile ${JSON.stringify(opts.run)} overrides ${axis} ${valueText(value)} from ${source} with ${valueText(selected)}`,
        });
      }
    }
  }
  // The named profile resolves its three axes atomically after the explicit
  // operator-conflict check above.
  const requestedRigor = selectedRun ? selectedRun.rigor : selections.rigor.value;
  const requestedStrategy = selectedRun ? selectedRun.strategy : selections.strategy.value;
  const requestedBreadth = selectedRun ? selectedRun.breadth : selections.breadth.value;
  const chosenBy = (axis) => selectedRun
    ? "operator"
    : selections[axis].source === "default" ? null : selections[axis].source;
  const { level, profile, order } = resolveRigorLevel(doc, requestedRigor);
  const rounds = resolveRounds(doc, profile, level);
  const breadth = resolveBreadth(doc, profile, level, requestedBreadth);
  const spend = resolveSpend(doc, profile, level);
  const gates = resolveGates(doc, { overrides: selectedRun?.gates ?? null });
  const convergence = resolveConvergence(doc, level);
  const tierOrder = doc.tier_order;
  if (!Array.isArray(tierOrder) || tierOrder.length === 0) {
    throw new PolicyError("policy has no tier_order ranking");
  }
  // tier_order is a spec-pinned constant (BUILTIN_TIER_ORDER's own comment:
  // "the ONLY definition of one-rung escalation"), not a per-repo choice —
  // exactly like rigor_order, it must equal the canonical ladder exactly,
  // not merely be nonempty. Shepherd-stage cloud finding, confirmed: a
  // reversed list, or one containing only `local`, resolved with no
  // cross-validation error, letting strongest-wins conflicts and one-rung
  // escalation silently select weaker tiers or lose required rungs. The one
  // permitted variation is the bottom rung's spelling (BUILTIN_TIER_ORDER's
  // comment): the previous ladder, `local` at the bottom, is still accepted.
  requireAcceptedTierOrder(tierOrder);
  const replay = opts[REPLAY] === true;
  const roles = resolveRoles(doc, profile, level, tierOrder, { replay, warnings: runWarnings });
  const stages = resolveStages(doc);
  const strategy = resolveStrategy(doc, requestedStrategy);

  // A present-but-wrong-typed tier_escalation (e.g. the string "true", a
  // plausible TOML-authoring mistake) silently coerced to `false` under
  // `=== true` — accepting a malformed profile while disabling the very
  // escalation behavior it appears to request. Shepherd-stage cloud
  // finding, confirmed; scoped narrowly to a PRESENT wrong-typed value —
  // an earlier round considered and explicitly deferred the broader
  // "require every profile to declare it explicitly" fix (a wide,
  // mechanical ripple to every fixture relying on the absent-defaults-
  // false convention); rejecting only a present non-boolean carries no
  // such ripple, since an omitted field is untouched by this check.
  checkTierEscalation(profile, level);
  // A --breadth or run-profile override replaced the selected profile's
  // authored breadth pointer above; validate that pointer too, so the
  // override cannot mask a broken one (harmon-devkit#734).
  if (requestedBreadth !== undefined) resolveBreadth(doc, profile, level);
  const tierMatrix = resolveTierMatrix(doc, tierOrder, runWarnings);
  const sessionDefaults = resolveSessionDefaults(doc);
  const finderPolicy = resolveFinderPolicy(doc, profile, level);
  return {
    source: "operating",
    rigor: { level, order, tier_escalation: profile.tier_escalation === true, chosen_by: chosenBy("rigor") },
    rounds,
    breadth: { ...breadth, chosen_by: chosenBy("breadth") },
    spend,
    gates,
    convergence,
    tier_order: tierOrder,
    tier_matrix: tierMatrix,
    roles,
    stages,
    strategy: strategy === null ? null : { ...strategy, chosen_by: chosenBy("strategy") },
    session_defaults: sessionDefaults,
    finder_policy: finderPolicy,
    ...(runWarnings.length > 0 ? { warnings: runWarnings } : {}),
    ...(selectedRun ? {
      run: {
        name: opts.run,
        source: "operator",
        ...(selectedRun.gates ? { gates: structuredClone(selectedRun.gates) } : {}),
      },
    } : {}),
  };
}

function checkTierEscalation(profile, level) {
  if (Object.hasOwn(profile, "tier_escalation") && typeof profile.tier_escalation !== "boolean") {
    throw new PolicyError(`[rigor.${level}].tier_escalation must be a boolean, got ${JSON.stringify(profile.tier_escalation)}`);
  }
}

// A TOML table with exactly `keys` — no more, no fewer. [tier.matrix] is a
// closed grid, so a missing row/column and a misspelled one are both refused
// (a misspelling would otherwise leave a cell silently underivable).
function requireExactTable(table, keys, errorPath) {
  if (table === null || typeof table !== "object" || Array.isArray(table)) {
    throw new PolicyError(`${errorPath} must be a table`);
  }
  const missing = keys.filter((key) => !Object.hasOwn(table, key));
  const extra = Object.keys(table).filter((key) => !keys.includes(key));
  if (missing.length > 0 || extra.length > 0) {
    throw new PolicyError(
      `${errorPath} must have exactly [${keys.join(", ")}]` +
        `${missing.length > 0 ? `; missing: ${missing.join(", ")}` : ""}` +
        `${extra.length > 0 ? `; unsupported: ${extra.join(", ")}` : ""}`,
    );
  }
}

// [tier.matrix] is optional: a policy without it simply has no derived-Tier
// rung, and an issue that carries a classification then resolves that rung
// as indeterminate (applyTierInputs) rather than guessing. When present it is
// validated whole — every Complexity row and every Risk column, every cell a
// tier_order rung — whether or not this invocation classifies an issue, so a
// malformed matrix fails at authoring time, not on the first issue that hits
// the bad cell. Ported from harmon-init 81bbe787 (harmon-devkit#1248).
function resolveTierMatrix(doc, tierOrder, warnings = []) {
  if (!Object.hasOwn(doc, "tier")) return null;
  requireExactTable(doc.tier, ["matrix"], "[tier]");
  const matrix = doc.tier.matrix;
  requireExactTable(matrix, COMPLEXITY_SCALE, "[tier.matrix]");
  const result = {};
  for (const complexity of COMPLEXITY_SCALE) {
    const errorPath = `[tier.matrix].${complexity}`;
    requireExactTable(matrix[complexity], RISK_SCALE, errorPath);
    result[complexity] = {};
    for (const risk of RISK_SCALE) {
      let cell = matrix[complexity][risk];
      if (canonicalTier(cell, tierOrder) !== cell) {
        warnings.push(tierWarning("tier-alias", `tier.matrix.${complexity}.${risk}`, tierAliasMessage(cell, tierOrder, `${errorPath}.${risk}`)));
        cell = canonicalTier(cell, tierOrder);
      }
      if (cell === RETIRED_TIER) {
        throw new PolicyError(
          `${errorPath}.${risk} is "${RETIRED_TIER}", which is retired (ADR 2026-09-30 D8); every cell must be one of [${tierOrder.join(", ")}]`,
        );
      }
      if (!tierOrder.includes(cell)) {
        throw new PolicyError(`${errorPath}.${risk} must be one of [${tierOrder.join(", ")}], got ${JSON.stringify(cell)}`);
      }
      result[complexity][risk] = cell;
    }
  }
  return result;
}

/**
 * Derive an issue's Tier from its Risk and Complexity over a validated
 * [tier.matrix] (the resolved policy's `tier_matrix`). Throws PolicyError when
 * there is no matrix or either input is off its scale — the caller decides
 * what an underivable Tier means; this never guesses one.
 */
export function deriveTier(matrix, { risk, complexity } = {}) {
  if (matrix === null || typeof matrix !== "object") {
    throw new PolicyError("no [tier.matrix] is configured, so no Tier can be derived");
  }
  if (!RISK_SCALE.includes(risk)) {
    throw new PolicyError(`risk must be one of [${RISK_SCALE.join(", ")}], got ${JSON.stringify(risk)}`);
  }
  if (!COMPLEXITY_SCALE.includes(complexity)) {
    throw new PolicyError(`complexity must be one of [${COMPLEXITY_SCALE.join(", ")}], got ${JSON.stringify(complexity)}`);
  }
  return matrix[complexity][risk];
}

// ---------------------------------------------------------------------------
// Historical merge-base decode (legacy/v1 → v2), reachable only from the
// merge-base path — see the "Merge-base rule" section of resolvePolicy()
// below. Never invoked for the operating policy.
// ---------------------------------------------------------------------------

function decodeLegacyRounds(doc, levelName) {
  const level = doc.rigor?.[levelName];
  if (!level || typeof level !== "object") {
    throw new PolicyError(`merge-base legacy policy has no [rigor.${levelName}] table`);
  }
  for (const key of ["challenge", "review", "shepherd", "min_rounds"]) {
    if (typeof level[key] !== "number") {
      throw new PolicyError(`merge-base legacy [rigor.${levelName}] is missing numeric "${key}"`);
    }
    requireNonNegativeInt(level[key], key, `merge-base legacy [rigor.${levelName}]`);
  }
  return {
    policy: `legacy:${levelName}`,
    challenge: level.challenge,
    review: level.review,
    integration: level.shepherd,
    // A historical policy has no base-merge exemption, so a decode may not
    // invent one: these shapes spend integration and remediation from ONE
    // shared total, and an exempt ceiling on top would let a branch buy cycles
    // the merge-base policy never permitted (harmon-init#1326).
    integration_exempt: 0,
    remediation: BUILTIN_REMEDIATION_FALLBACK(level.shepherd),
    min_rounds: level.min_rounds,
    wall_clock_min: BUILTIN_WALL_CLOCK_MIN_FALLBACK,
    full_gate_runs: null,
    // Decoder-only marker (see decodeHistoricalPolicy's own comment): legacy
    // had ONE undifferentiated "shepherd" cap, never two independent ones,
    // so integration and remediation here are not separate budgets that
    // each independently allow N actions — together they must never permit
    // more than N total. The unit charged against that shared total is one
    // legacy ROUND: one fix push, or one no-change cycle where nothing
    // needed fixing (AGENTS.md's legacy shepherd definition, carried
    // forward unchanged by this decode). A Codex cycle that surfaces a
    // finding and the fix push that answers it are the SAME round, charged
    // once — never two separate charges for one cycle-then-fix sequence.
    shared_budget: true,
  };
}

function decodeV1Rounds(doc, levelName) {
  const level = doc.rigor?.[levelName];
  if (!level || typeof level !== "object" || typeof level.review !== "string") {
    throw new PolicyError(`merge-base v1 policy has no [rigor.${levelName}].review pointer`);
  }
  const policyName = level.review;
  const table = doc.review?.[policyName];
  if (!table || typeof table !== "object") {
    throw new PolicyError(`merge-base v1 policy has no [review.${policyName}] (pointed to by [rigor.${levelName}].review)`);
  }
  for (const key of ["challenge", "review", "shepherd", "min_rounds"]) {
    if (typeof table[key] !== "number") {
      throw new PolicyError(`merge-base v1 [review.${policyName}] is missing numeric "${key}"`);
    }
    requireNonNegativeInt(table[key], key, `merge-base v1 [review.${policyName}]`);
  }
  return {
    policy: `v1:${policyName}`,
    challenge: table.challenge,
    review: table.review,
    integration: table.shepherd,
    // A historical policy has no base-merge exemption, so a decode may not
    // invent one: these shapes spend integration and remediation from ONE
    // shared total, and an exempt ceiling on top would let a branch buy cycles
    // the merge-base policy never permitted (harmon-init#1326).
    integration_exempt: 0,
    remediation: BUILTIN_REMEDIATION_FALLBACK(table.shepherd),
    min_rounds: table.min_rounds,
    wall_clock_min: BUILTIN_WALL_CLOCK_MIN_FALLBACK,
    full_gate_runs: null,
    // Decoder-only marker — see decodeLegacyRounds's comment; v1's
    // [review.<policy>] carried the identical single undifferentiated
    // "shepherd" cap legacy did.
    shared_budget: true,
  };
}

/**
 * Decode a merge-base `.devflow.toml` that is NOT v2 (legacy or v1) into a
 * COMPLETE v2-shaped resolution. Per the lane addenda, the decoder's scope
 * is an invariant, not a field list: every field is populated from either
 * the older shape's own semantics (rounds, the rigor level name) or a fixed
 * built-in default (breadth, convergence, gates, roles, stages, strategy,
 * tier_order) — this function never reads a field it cannot decode from
 * `doc` and falls back to reading the BRANCH copy instead; it uses the
 * BUILTIN_* constants above unconditionally. Only reachable via the
 * merge-base path in resolvePolicy(); never call this for an operating
 * policy (see requireOperatingV2 above).
 */
export function decodeHistoricalPolicy(doc, detection, {
  rigor: requestedRigor,
  rigorSource,
  breadth: requestedBreadth,
  run: requestedRun,
} = {}) {
  if (requestedRun !== undefined) {
    throw new PolicyError("named run selection is unavailable in a historical policy");
  }
  if (requestedBreadth !== undefined) throw new PolicyError("explicit breadth selection is unavailable in a historical policy");
  if (detection.shape !== "legacy" && detection.shape !== "v1") {
    throw new PolicyError(`cannot decode a "${detection.shape}"-shaped merge-base policy (only legacy and v1 are decodable)`);
  }
  const level = requestedRigor || doc.default_rigor;
  if (!level) throw new PolicyError("no rigor level given and merge-base policy has no default_rigor");

  const rounds = detection.shape === "legacy" ? decodeLegacyRounds(doc, level) : decodeV1Rounds(doc, level);
  const gates = resolveGates(doc, { allowMissing: true, fallback: BUILTIN_GATE_DEFAULTS });

  return {
    source: `merge-base-historical-decode:${detection.shape}`,
    rigor: {
      level,
      order: null,
      tier_escalation: false,
      chosen_by: requestedRigor === undefined ? null : (rigorSource ?? "operator"),
    },
    rounds,
    breadth: { ...BUILTIN_BREADTH_DEFAULT, chosen_by: null },
    spend: { policy: null, max_tokens: null, max_usd: null, status: "UNENFORCED" },
    gates,
    convergence: {
      converged: { ...BUILTIN_CONVERGENCE_DEFAULT.converged },
      diverging: { ...BUILTIN_CONVERGENCE_DEFAULT.diverging },
      overridden: false,
    },
    tier_order: [...BUILTIN_TIER_ORDER],
    roles: builtinRolesDefault(),
    stages: builtinStagesDefault(),
    strategy: { ...BUILTIN_STRATEGY_DEFAULT, chosen_by: null },
    session_defaults: defaultSessionDefaults(),
    decodedFrom: detection.shape,
  };
}

// ---------------------------------------------------------------------------
// Tier inputs: overrides, the pinned Tier, and the derived Tier
// ---------------------------------------------------------------------------
//
// Ported from harmon-init 81bbe787 (harmon-init#1475) by harmon-devkit#1248;
// the shared conformance corpus (assets/.devflow-conformance-v2.json) is what
// holds the two readers to the same answers.
//
// ADR 2026-09-30 D5, its order amended by harmon-init's ADR 2026-12-26, adds
// two implementer-only rungs to resolution. Every
// input here arrives ALREADY authorized by the consumer — this reader still
// reads no labels, issue fields, or GitHub actors. Label parsing and label
// conflict reconciliation are the consumer's (assets/tier-inputs.mjs for the
// stage skills). What this reader owns is the ORDER, the derive-on-read
// rule, the pin's two-part provenance requirement, and disclosure.
//
// Implementer tier, strongest first:
//   1. operator tier instruction            (tierOverrides.implementer)
//   2. pinned Tier, both halves trusted     (pinnedTier)
//   3. tier:implementer:* label             (tierLabels.implementer)
//   4. derived Tier                         (issueTier risk × [tier.matrix])
//   5. the resolved rigor profile's tier
// A chosen rigor (operator, rigor:* label or run profile) selects the profile
// and is no rung of its own: an operator who means to set the implementer tier
// gives a tier instruction. It matters here only when a classification yields
// no Tier: a chosen rigor's profile then decides, while without one the result
// is indeterminate (an unclassified issue takes the profile either way). Every
// other role: operator tier > label tier > profile.
//
// Nothing here corrects a result. A role tier that differs from its profile,
// or a companion left below the implementer, is DISCLOSED (`disclosures`) for
// the PR body.

const TIER_INPUT_ROLES = new Set(ROLES);
const FLOOR_ROLES = ["orchestrator", "challenger", "reviewer"];

function tierWarning(code, subject, message) {
  return { code, subject, message };
}

function normalizeTierMap(input, source, ladder, warnings) {
  if (input === undefined || input === null) return {};
  if (typeof input !== "object" || Array.isArray(input)) {
    throw new PolicyError(`${source} tier inputs must be a { role: tier } map`);
  }
  const result = {};
  for (const [role, tier] of Object.entries(input)) {
    if (!TIER_INPUT_ROLES.has(role)) {
      throw new PolicyError(`${source} tier input names unknown role ${JSON.stringify(role)}; roles are ${ROLES.join(", ")}`);
    }
    if (canonicalTier(tier, ladder) !== tier) {
      const where = source === "operator" ? `the operator tier instruction for ${role}` : `a tier:${role}:${tier} label`;
      warnings.push(tierWarning("tier-alias", `tier:${role}`, tierAliasMessage(tier, ladder, where)));
      result[role] = canonicalTier(tier, ladder);
      continue;
    }
    if (tier === RETIRED_TIER) {
      if (source === "operator") {
        throw new PolicyError(
          `operator tier instruction for ${role} names "${RETIRED_TIER}", which is retired (ADR 2026-09-30 D8); name one of [${ladder.join(", ")}]`,
        );
      }
      warnings.push(
        tierWarning("tier-retired", `tier:${role}`, `a tier:${RETIRED_TIER} label for ${role} is retired (ADR 2026-09-30 D8) and resolves as if absent`),
      );
      continue;
    }
    if (!ladder.includes(tier)) {
      if (source === "operator") {
        throw new PolicyError(`operator tier instruction for ${role} must be one of [${ladder.join(", ")}], got ${JSON.stringify(tier)}`);
      }
      warnings.push(tierWarning("tier-unknown", `tier:${role}`, `tier label value ${JSON.stringify(tier)} for ${role} names no rung and is ignored`));
      continue;
    }
    result[role] = tier;
  }
  return result;
}

function resolvePinInput(input, ladder, warnings) {
  if (input === undefined || input === null) return { status: "absent" };
  if (typeof input !== "object" || Array.isArray(input)) {
    throw new PolicyError("pinnedTier must be { tier, markerTrusted, valueTrusted }");
  }
  for (const key of ["markerTrusted", "valueTrusted"]) {
    if (Object.hasOwn(input, key) && typeof input[key] !== "boolean") {
      throw new PolicyError(`pinnedTier.${key} must be a boolean`);
    }
  }
  let { tier } = input;
  if (canonicalTier(tier, ladder) !== tier) {
    warnings.push(tierWarning("tier-alias", "pin", tierAliasMessage(tier, ladder, "the pinned Tier")));
    tier = canonicalTier(tier, ladder);
  }
  if (tier === RETIRED_TIER) {
    warnings.push(
      tierWarning("tier-retired", "pin", `the pinned value "${RETIRED_TIER}" is retired (ADR 2026-09-30 D8); the issue resolves as unpinned`),
    );
    return { status: "ignored", tier, reason: "retired" };
  }
  if (!ladder.includes(tier)) {
    warnings.push(
      tierWarning("pin-invalid", "pin", `tier:pinned names no Tier value on the ladder (${JSON.stringify(tier)}); the issue resolves as unpinned`),
    );
    return { status: "ignored", tier: tier ?? null, reason: "invalid" };
  }
  // A pin is two independently mutable values: the tier:pinned marker and
  // the Tier it pins. Trusting the marker alone would let an untrusted actor
  // change the value under a still-trusted marker, so BOTH must be verified.
  const untrusted = [];
  if (input.markerTrusted !== true) untrusted.push("marker");
  if (input.valueTrusted !== true) untrusted.push("value");
  if (untrusted.length > 0) {
    warnings.push(
      tierWarning("pin-untrusted", "pin", `the pin's ${untrusted.join(" and ")} provenance is not verified; the issue resolves as unpinned`),
    );
    return { status: "ignored", tier, reason: "untrusted", untrusted };
  }
  return { status: "honored", tier };
}

// Derive-on-read: an unpinned issue's Tier is recomputed from Risk ×
// Complexity every time, so a partial write that updated an input but not
// the stored Tier can never be read as current. The stored Tier is a cache
// to compare against, never an input — not even when the inputs are absent.
function resolveIssueTierInput(input, matrix, pin, warnings, ladder) {
  // The pin suppresses cache warnings; applyTierInputs records its cache
  // state after the classification status has been decided.
  const pinned = pin.status === "honored";
  if (input === undefined || input === null) {
    return { status: "absent", cache: "absent" };
  }
  if (typeof input !== "object" || Array.isArray(input)) {
    throw new PolicyError("issueTier must be { risk, complexity, tier }");
  }
  for (const key of ["risk", "complexity", "tier"]) {
    if (input[key] !== undefined && input[key] !== null && typeof input[key] !== "string") {
      throw new PolicyError(`issueTier.${key} must be a string`);
    }
  }
  const risk = input.risk ?? null;
  const complexity = input.complexity ?? null;
  let storedTier = input.tier ?? null;
  if (storedTier !== null && canonicalTier(storedTier, ladder) !== storedTier) {
    warnings.push(tierWarning("tier-alias", "issue.tier", tierAliasMessage(storedTier, ladder, `the stored Tier (a tier:${storedTier} label)`)));
    storedTier = canonicalTier(storedTier, ladder);
  }
  // A leftover tier:adaptive label is a stored-Tier value that no longer
  // names a rung (ADR 2026-09-30 D8): it resolves as if absent.
  if (storedTier === RETIRED_TIER) {
    warnings.push(
      tierWarning(
        "tier-retired",
        "issue.tier",
        `the stored Tier "${RETIRED_TIER}" (a leftover tier:${RETIRED_TIER} label) is retired (ADR 2026-09-30 D8) and resolves as if absent`,
      ),
    );
    storedTier = null;
  }
  const base = { risk, complexity, stored_tier: storedTier };
  if (risk === null && complexity === null) {
    if (storedTier !== null && !pinned) {
      warnings.push(
        tierWarning(
          "tier-cache-unverifiable",
          "issue.tier",
          `the issue stores Tier ${JSON.stringify(storedTier)} without Risk and Complexity; a stored Tier is a cache, never an input, so it is not used`,
        ),
      );
    }
    let cache = "unverifiable";
    if (storedTier === null) cache = "absent";
    return { status: "absent", ...base, cache };
  }
  let reason = null;
  if (risk === null || complexity === null) {
    reason = `the issue has ${risk === null ? "Complexity" : "Risk"} but no ${risk === null ? "Risk" : "Complexity"}`;
  } else if (!RISK_SCALE.includes(risk)) {
    reason = `Risk ${JSON.stringify(risk)} is not one of [${RISK_SCALE.join(", ")}]`;
  } else if (!COMPLEXITY_SCALE.includes(complexity)) {
    reason = `Complexity ${JSON.stringify(complexity)} is not one of [${COMPLEXITY_SCALE.join(", ")}]`;
  } else if (matrix === null) {
    reason = "the governing policy has no [tier.matrix]";
  }
  if (reason !== null) return { status: "indeterminate", ...base, reason };
  const tier = deriveTier(matrix, { risk, complexity });
  let cache = "absent";
  if (storedTier !== null && !pinned) {
    cache = storedTier === tier ? "match" : "stale";
    if (cache === "stale") {
      warnings.push(
        tierWarning(
          "tier-cache-stale",
          "issue.tier",
          `the stored Tier ${JSON.stringify(storedTier)} disagrees with Risk ${risk} × Complexity ${complexity} = ${tier}; the derived Tier is used`,
        ),
      );
    }
  }
  return { status: "derived", ...base, tier, cache };
}

function applyTierInputs(resolved, opts = {}) {
  const { rigor: requestedRigor, rigorSource, tierOverrides, tierLabels, issueTier, pinnedTier } = opts;
  if (rigorSource !== undefined) {
    if (rigorSource !== "operator" && rigorSource !== "label") {
      throw new PolicyError(`rigorSource must be "operator" or "label", got ${JSON.stringify(rigorSource)}`);
    }
    if (requestedRigor === undefined && resolved.run === undefined) {
      throw new PolicyError("rigorSource was given without a rigor selection");
    }
  }
  const ladder = resolved.tier_order;
  const matrix = resolved.tier_matrix ?? null;
  const warnings = [...(resolved.warnings ?? [])];
  const indeterminate = [];
  const operator = normalizeTierMap(tierOverrides, "operator", ladder, warnings);
  const labels = normalizeTierMap(tierLabels, "label", ladder, warnings);
  const pin = resolvePinInput(pinnedTier, ladder, warnings);
  let issue = resolveIssueTierInput(issueTier, matrix, pin, warnings, ladder);
  // No .devflow.toml at all: the built-in fallback keeps tiers inert
  // (ADR 2026-08-16 D5), so a classified issue is recorded, never applied —
  // and never indeterminate, which would stop a policy-less repository from
  // running the loop. A PRESENT policy without [tier.matrix] stays
  // indeterminate: its author could have written the table.
  if (resolved.decodedFrom === "absent" && issue.status === "indeterminate") {
    const reason =
      "no .devflow.toml: the built-in fallback derives no Tier (ADR 2026-08-16 D5); the classification is recorded, not applied";
    let cache = "unverifiable";
    if (issue.stored_tier === null) cache = "absent";
    issue = {
      status: "inert",
      risk: issue.risk,
      complexity: issue.complexity,
      stored_tier: issue.stored_tier,
      tier: null,
      cache,
      reason,
    };
    warnings.push(tierWarning("tier-inert-absent-policy", "issue_tier", reason));
  }
  // An honored pin is the issue's Tier on every classification path.
  if (pin.status === "honored") issue.cache = "pinned";
  const rigorChosen = resolved.rigor.chosen_by !== null && resolved.rigor.chosen_by !== undefined;

  const roles = {};
  for (const [role, entry] of Object.entries(resolved.roles)) {
    const profileTier = entry.tier;
    let tier = profileTier;
    let source = entry.source;
    if (Object.hasOwn(operator, role)) {
      tier = operator[role];
      source = "operator";
    } else if (role === "implementer" && pin.status === "honored") {
      tier = pin.tier;
      source = "pinned";
    } else if (Object.hasOwn(labels, role)) {
      tier = labels[role];
      source = "label";
    } else if (role === "implementer") {
      if (issue.status === "derived") {
        tier = issue.tier;
        source = "derived";
      } else if (issue.status === "indeterminate" && !rigorChosen) {
        // Only when no stronger rung and no chosen rigor decides instead.
        indeterminate.push(`indeterminate: the implementer's derived Tier cannot be computed — ${issue.reason}`);
      }
    }
    roles[role] = { ...entry, tier, source, profile_tier: profileTier };
  }

  const disclosures = [...(resolved.disclosures ?? [])];
  for (const [role, r] of Object.entries(roles)) {
    if (r.tier !== r.profile_tier) {
      disclosures.push({ code: "off-profile-tier", role, tier: r.tier, profile_tier: r.profile_tier, source: r.source });
    }
  }
  const implementerRank = ladder.indexOf(roles.implementer.tier);
  for (const role of FLOOR_ROLES) {
    if (ladder.indexOf(roles[role].tier) < implementerRank) {
      disclosures.push({
        code: "role-tier-floor",
        role,
        tier: roles[role].tier,
        implementer_tier: roles.implementer.tier,
        implementer_source: roles.implementer.source,
      });
    }
  }

  return {
    ...resolved,
    tier_matrix: matrix,
    roles,
    issue_tier: issue,
    pin,
    disclosures,
    warnings,
    tier_indeterminate: indeterminate,
  };
}

/**
 * Report an input-driven role tier that none of the role's declared families
 * has a model for. Advisory, not a cross-validation error: the AUTHORED
 * profile is still validated hard by crossValidate; an issue whose derived
 * tier (say `micro`) this repository cannot serve is a dispatch-time fact,
 * escalated on failure where tier_escalation allows or stopped with a report.
 */
// A registry model whose `tier` is the other bottom-rung spelling serves the
// declared bottom rung (sameTier, in every capability check above); this
// names each one so the rename stays visible (BUILTIN_TIER_ORDER). Only a
// policy that DECLARES a tier_order names a spelling: the absent-policy
// fallback and a historical decode declare none, so neither warns.
export function registryTierAliasWarnings(resolved, registryDoc) {
  if (!registryDoc || registryShapeErrors(registryDoc).length > 0) return [];
  if (resolved?.decodedFrom !== undefined) return [];
  const ladder = resolved?.tier_order;
  const alias = tierAliasOf(ladder);
  if (alias === null) return [];
  const warnings = [];
  for (const family of registryDoc.families || []) {
    if (!Array.isArray(family.models)) continue;
    for (const model of family.models) {
      if (model.tier !== alias) continue;
      const name = `${formatFinderField(family.slug)}/${formatFinderField(model.slug ?? model.id ?? "?")}`;
      warnings.push(tierWarning("tier-alias", `registry.${name}`, tierAliasMessage(alias, ladder, `registry model ${name}`)));
    }
  }
  return warnings;
}

export function tierAchievabilityWarnings(resolved, registryDoc) {
  // A malformed registry is already indeterminate in crossValidate.
  if (!registryDoc || registryShapeErrors(registryDoc).length > 0) return [];
  const familyBySlug = new Map((registryDoc.families || []).map((f) => [f.slug, f]));
  const harnessBySlug = new Map((registryDoc.harnesses || []).map((h) => [h.slug, h]));
  const warnings = [];
  for (const [role, r] of Object.entries(resolved.roles)) {
    if (r.profile_tier === undefined || r.tier === r.profile_tier) continue;
    const families = r.families.map((slug) => familyBySlug.get(slug)).filter(Boolean);
    if (!families.some((family) => Array.isArray(family.models))) continue;
    const stage = Object.keys(STAGE_ROLES).find((name) => STAGE_ROLES[name] === role);
    const achievable = hasExecutableTuple({
      role,
      roleConfig: r,
      tier: r.tier,
      pool: resolved.stages[stage]?.pool,
      harnessBySlug,
      familyBySlug,
      requireModel: true,
    });
    if (!achievable) {
      warnings.push(
        tierWarning(
          "tier-unachievable",
          role,
          `${role} tier "${r.tier}" (${r.source}) has no executable family/harness/model-tier tuple in its declared families (${r.families.join(", ")})`,
        ),
      );
    }
  }
  return warnings;
}

// ---------------------------------------------------------------------------
// Top-level resolve(): operating-path shape gate + optional merge-base rule
// ---------------------------------------------------------------------------

/**
 * doc: the parsed operating (branch/working-tree) policy — MUST be v2, or
 *   null when the policy file is ABSENT (the built-in fallback; a merge-base
 *   policy, when given, still governs).
 * opts:
 *   - rigor, strategy: requested overrides (else default_rigor/default_strategy)
 *   - breadth: operator-selected breadth profile (else the rigor profile pointer)
 *   - run: explicit operator-selected [run.<name>] profile. Its rigor,
 *     breadth, and strategy references atomically replace scalar selections.
 *   - rigorSource / strategySource: "operator" | "label" — provenance for
 *     the corresponding scalar. A selected run profile is one operator
 *     choice for rigor, breadth, and strategy, even when an axis equals its
 *     default; label scalars it replaces are disclosed by the reader.
 *     A chosen rigor's profile decides the implementer tier only when an
 *     issue's classification yields no Tier; it never outranks a derived one.
 *   - tierOverrides / tierLabels: { role: tier } from an operator tier
 *     instruction (an unqualified one targets the implementer) / from
 *     authorized role-scoped tier:<role>:* labels — the only label overrides.
 *     An unqualified tier:<value> label is NOT a role override: it is the
 *     issue's stored Tier (ADR 2026-09-30) — a cache of the derived Tier,
 *     passed as issueTier.tier, or, with tier:pinned also present, the pinned
 *     Tier, passed as pinnedTier. One value per role: label conflicts are the
 *     consumer's to reconcile first.
 *   - runId: the run being resolved, required with finderOverrides.
 *   - finderOverrides: { run_id, instruction, finders: [{ id, ...fields }] }
 *     from an operator instruction already recorded in that run, never labels.
 *     Applied after the governing repository policy; nested fields replace whole.
 *   - pinnedTier: { tier, markerTrusted, valueTrusted } — the tier:pinned
 *     marker's value and whether each half's provenance was verified.
 *   - issueTier: { risk, complexity, tier } — the issue's classification and
 *     its stored Tier (a cache to compare against, never an input).
 *   See applyTierInputs() for the order these resolve in.
 *   - mergeBaseDoc: parsed merge-base policy, when the diff under review
 *     touches .devflow.toml or agent-registry.json. When given, resolution
 *     uses ITS content instead of `doc`'s — v2-shaped merge-base content
 *     resolves normally; legacy/v1-shaped merge-base content is decoded
 *     via decodeHistoricalPolicy(). `doc` is still required to be v2 (the
 *     operating-path gate applies regardless of whether the merge-base
 *     rule also applies).
 *   - mergeBasePolicyAbsent: explicit absent merge-base policy; validate
 *     the candidate independently, then govern with the built-in fallback.
 */
function applyGateBudgetOverrides(resolved, opts = {}) {
  const disclosures = Array.isArray(resolved.disclosures) ? [...resolved.disclosures] : [];
  let rounds = resolved.rounds;
  let gates = resolved.gates;
  if (opts.fullGateRuns !== undefined) {
    requireBoundedPositiveInt(opts.fullGateRuns, FULL_GATE_RUNS_MIN, FULL_GATE_RUNS_MAX, "full_gate_runs", "operator override");
    const baseline = rounds.full_gate_runs ?? null;
    rounds = { ...rounds, full_gate_runs: opts.fullGateRuns };
    if (opts.fullGateRuns !== baseline) {
      disclosures.push({
        code: "gate-budget-override",
        setting: "full_gate_runs",
        value: String(opts.fullGateRuns),
        baseline: baseline === null ? "unbounded" : String(baseline),
        source: "operator",
      });
    }
  }
  if (opts.maxConcurrentFullGates !== undefined) {
    requireBoundedPositiveInt(
      opts.maxConcurrentFullGates,
      MAX_CONCURRENT_FULL_GATES_MIN,
      MAX_CONCURRENT_FULL_GATES_MAX,
      "max_concurrent_full_gates",
      "operator override",
    );
    const baseline = gates.max_concurrent_full_gates ?? null;
    gates = { ...gates, max_concurrent_full_gates: opts.maxConcurrentFullGates };
    if (opts.maxConcurrentFullGates !== baseline) {
      disclosures.push({
        code: "gate-budget-override",
        setting: "max_concurrent_full_gates",
        value: String(opts.maxConcurrentFullGates),
        baseline: baseline === null ? "unbounded" : String(baseline),
        source: "operator",
      });
    }
  }
  return { ...resolved, rounds, gates, disclosures };
}

export function resolvePolicy(doc, opts = {}) {
  const governing = resolveGoverningPolicy(doc, opts);
  // A v3 resolution is its own shape (resolveV3): the orchestration and run
  // scopes and the batch and batch_pr blocks. The v2 tier and finder steps
  // below do not apply to it.
  if (governing.policy_schema_version === V3_POLICY_SCHEMA_VERSION) return governing;
  const resolved = applyGateBudgetOverrides(applyTierInputs(governing, opts), opts);
  if (resolved.stages.integration.finder !== undefined) resolved.finder_repository = structuredClone(resolved.stages.integration.finder);
  return applyFinderOverrides(resolved, opts.finderOverrides, opts.runId);
}

const RUNTIME_TIER_SOURCES = ["operator", "label"];
const IMPLEMENTER_TIER_SOURCES = ["pinned", "derived"];

// A record's role tiers must agree with its disclosures (harmon-devkit#2406).
// This catches mistakes, not tampering. Older records disclose as one sentence.
// Every role of a record that has any profile_tier is checked.
function checkRecordedTier(policy, role) {
  const { tier, profile_tier: authored, source } = policy.roles[role];
  const where = `resolved policy roles.${role}`;
  if (authored === undefined) throw new PolicyError(`${where}.profile_tier is missing, although other roles carry it`);
  if (!policy.tier_order.includes(authored)) {
    throw new PolicyError(`${where}.profile_tier ${JSON.stringify(authored)} is not in tier_order (${policy.tier_order.join(", ")})`);
  }
  if (tier === authored) return;
  const differs = `${where}.tier "${tier}" differs from profile_tier "${authored}"`;
  if (!RUNTIME_TIER_SOURCES.includes(source) && !(role === "implementer" && IMPLEMENTER_TIER_SOURCES.includes(source))) {
    throw new PolicyError(`${differs} but its source ${JSON.stringify(source)} is not a runtime source`);
  }
  const sentence = `${role} tier ${tier} (profile ${authored}), source ${source}`;
  // As render-dev-flow.mjs reads them, an entry with a `kind` is the older form.
  const disclosed = Array.isArray(policy.disclosures) && policy.disclosures.some((d) => (d?.kind === undefined
    ? d?.code === "off-profile-tier" && d.role === role && d.tier === tier && d.profile_tier === authored && d.source === source
    : d.kind === "off-profile-tier" && typeof d.detail === "string" && (d.detail === sentence || d.detail.startsWith(`${sentence}: `))));
  if (!disclosed) throw new PolicyError(`${differs} with no matching off-profile-tier disclosure`);
}

// Validate the retained projection's internal consistency, including replay of
// its disclosures against its retained repository baseline. Resolution checks
// override run IDs against the caller-supplied ID only; binding the projection
// to the actual recorded run is the caller's responsibility.
export function validateResolvedPolicy(policy) {
  for (const key of ["rigor", "rounds", "breadth", "spend", "gates", "convergence", "tier_order", "roles", "stages", "strategy"]) {
    if (!policy || !Object.hasOwn(policy, key) || policy[key] === null) {
      throw new PolicyError(`resolved policy is missing ${key}`);
    }
  }
  validateFinderDisclosure(policy);
  const { rigor, rounds, breadth, spend, convergence, strategy } = policy;
  if (policy.run !== undefined && (
    policy.run === null || typeof policy.run !== "object" || Array.isArray(policy.run) ||
    typeof policy.run.name !== "string" || policy.run.name.length === 0 ||
    policy.run.source !== "operator" ||
    (policy.run.gates !== undefined && (policy.run.gates === null || typeof policy.run.gates !== "object" || Array.isArray(policy.run.gates)))
  )) {
    throw new PolicyError("resolved policy run must name an operator-selected profile and may contain gate overrides");
  }
  const profile = { rounds: rounds.policy, breadth: breadth.policy, tier_escalation: rigor.tier_escalation };
  if (spend.policy !== null) profile.spend = spend.policy;
  // Projections from readers before harmon-devkit#942 carry no finder_policy;
  // a present one is replayed like every other retained execution field.
  const hasFinderPolicy = Object.hasOwn(policy, "finder_policy");
  if (hasFinderPolicy) {
    const fp = policy.finder_policy;
    if (!isPlainTable(fp) || !isPlainTable(fp.overrides) || !Object.hasOwn(fp, "rigor_effort")) {
      throw new PolicyError("resolved policy finder_policy must carry rigor_effort and overrides");
    }
    if (fp.rigor_effort !== null) profile.effort = fp.rigor_effort;
  }
  const hasSessionDefaults = Object.hasOwn(policy, "session_defaults");
  const hasRetiredSessionDefaults =
    hasSessionDefaults &&
    isPlainTable(policy.session_defaults) &&
    Object.keys(policy.session_defaults).some((key) => RETIRED_RESOLVED_SESSION_DEFAULT_KEYS.has(key));
  const normalizedSessionDefaults = hasRetiredSessionDefaults
    ? Object.fromEntries(
        Object.entries(policy.session_defaults).filter(
          ([key]) => !RETIRED_RESOLVED_SESSION_DEFAULT_KEYS.has(key),
        ),
      )
    : policy.session_defaults;
  const replayRounds = { ...rounds };
  if (replayRounds.full_gate_runs === null) delete replayRounds.full_gate_runs;
  const replayGates = { ...policy.gates };
  if (replayGates.max_concurrent_full_gates === null) delete replayGates.max_concurrent_full_gates;
  const doc = {
    rigor_order: CANONICAL_RIGOR_ORDER,
    default_rigor: rigor.level,
    rigor: { [rigor.level]: profile },
    rounds: { [rounds.policy]: replayRounds },
    breadth: { [breadth.policy]: breadth },
    spend: { [spend.policy]: Object.fromEntries(Object.entries(spend).filter(([, value]) => value !== null)) },
    gates: replayGates,
    tier_order: policy.tier_order,
    // A record writes an omitted harnesses list as []; authored, that is refused.
    role: Object.fromEntries(Object.entries(policy.roles).map(([name, table]) =>
      [name, table?.harnesses?.length === 0 ? { ...table, harnesses: undefined } : table])),
    stage: Object.fromEntries(Object.entries(policy.stages).map(([name, table]) => {
      const copy = { ...table };
      if (copy.pool === null) delete copy.pool;
      return [name, copy];
    })),
    convergence: Object.fromEntries(["converged", "diverging"].map((name) =>
      [name, { [convergence[name]?.kind]: convergence[name]?.list }])),
    default_strategy: strategy.name,
    strategy: { [strategy.name]: strategy },
    ...(hasSessionDefaults ? { session_defaults: normalizedSessionDefaults } : {}),
    ...(hasFinderPolicy && Object.keys(policy.finder_policy.overrides).length > 0
      ? { finder: policy.finder_policy.overrides } : {}),
    ...(policy.tier_matrix == null ? {} : { tier: { matrix: policy.tier_matrix } }),
    ...(policy.run ? {
      run: {
        [policy.run.name]: {
          rigor: rigor.level,
          breadth: breadth.policy,
          strategy: strategy.name,
          ...(policy.run.gates ? { gates: policy.run.gates } : {}),
        },
      },
    } : {}),
  };
  const checkedOptions = policy.run ? { run: policy.run.name } : {};
  if (!policy.run) {
    const axisFields = { rigor: "level", breadth: "policy", strategy: "name" };
    for (const axis of RESOLUTION_AXES) {
      const chosenBy = policy[axis]?.chosen_by;
      if (chosenBy !== undefined && chosenBy !== null) {
        checkedOptions[axis] = policy[axis][axisFields[axis]];
        checkedOptions[`${axis}Source`] = chosenBy;
      }
    }
  }
  const checked = resolveV2WithSources(doc, { ...checkedOptions, [REPLAY]: true });
  // Defaults in authored TOML must not silently repair an incomplete resolved
  // document: the retained execution fields must already be the full output.
  const fields = {
    rounds: ["policy", ...ROUND_KEYS, "integration_exempt"],
    breadth: ["policy", ...BREADTH_KEYS],
    spend: ["policy", "max_tokens", "max_usd", "status"],
  };
  for (const [key, names] of Object.entries(fields)) for (const name of names) {
    // Older retained projections predate this optional ceiling. Their consumers
    // apply the same parallel-cap fallback as authored policies.
    if (key === "breadth" && name === "max_in_flight" && !Object.hasOwn(policy.breadth, name)) continue;
    if (!isDeepStrictEqual(policy[key][name], checked[key][name])) {
      throw new PolicyError(`resolved policy ${key}.${name} is incomplete or noncanonical`);
    }
  }
  if (!isDeepStrictEqual(policy.stages, checked.stages)) {
    throw new PolicyError("resolved policy stages is incomplete or noncanonical");
  }
  const { chosen_by: _policyStrategySource, ...policyStrategy } = policy.strategy;
  const { chosen_by: _checkedStrategySource, ...checkedStrategy } = checked.strategy;
  if (!isDeepStrictEqual(policyStrategy, checkedStrategy)) {
    throw new PolicyError("resolved policy strategy is incomplete or noncanonical");
  }
  for (const axis of RESOLUTION_AXES) {
    if (Object.hasOwn(policy[axis] ?? {}, "chosen_by") && policy[axis].chosen_by !== checked[axis]?.chosen_by) {
      throw new PolicyError(`resolved policy ${axis}.chosen_by is inconsistent with its selections`);
    }
  }
  if (!isDeepStrictEqual(policy.run ?? null, checked.run ?? null)) {
    throw new PolicyError("resolved policy run is incomplete or noncanonical");
  }
  for (const key of [...GATE_KEYS, "docs_only_paths"]) {
    if (!isDeepStrictEqual(policy.gates[key], checked.gates[key])) {
      throw new PolicyError(`resolved policy gates.${key} is incomplete or noncanonical`);
    }
  }
  if (Object.hasOwn(policy.rounds, "full_gate_runs") && !isDeepStrictEqual(policy.rounds.full_gate_runs, checked.rounds.full_gate_runs)) {
    throw new PolicyError("resolved policy rounds.full_gate_runs is incomplete or noncanonical");
  }
  if (Object.hasOwn(policy.gates, "max_concurrent_full_gates") && !isDeepStrictEqual(policy.gates.max_concurrent_full_gates, checked.gates.max_concurrent_full_gates)) {
    throw new PolicyError("resolved policy gates.max_concurrent_full_gates is incomplete or noncanonical");
  }
  if (Array.isArray(policy.disclosures)) {
    for (const d of policy.disclosures) {
      if (d?.code !== "gate-budget-override") continue;
      if (d.setting !== "full_gate_runs" && d.setting !== "max_concurrent_full_gates") {
        throw new PolicyError(`resolved policy disclosures gate-budget-override has unsupported setting ${JSON.stringify(d.setting)}`);
      }
      const actual = d.setting === "full_gate_runs" ? policy.rounds.full_gate_runs : policy.gates.max_concurrent_full_gates;
      if (d.source !== "operator" || typeof d.baseline !== "string" || d.baseline.trim() === "" || d.value !== String(actual)) {
        throw new PolicyError(`resolved policy disclosures gate-budget-override for ${d.setting} is inconsistent with resolved policy`);
      }
    }
  }
  for (const role of ROLES) for (const key of ["tier", "families", "harnesses"]) {
    if (!isDeepStrictEqual(policy.roles[role]?.[key], checked.roles[role][key])) {
      throw new PolicyError(`resolved policy roles.${role}.${key} is incomplete or noncanonical`);
    }
  }
  // A record from before the field has it on no role and is left alone.
  if (ROLES.some((role) => policy.roles[role].profile_tier !== undefined)) ROLES.forEach((role) => checkRecordedTier(policy, role));
  if (hasSessionDefaults && !isDeepStrictEqual(normalizedSessionDefaults, checked.session_defaults)) {
    throw new PolicyError("resolved policy session_defaults is incomplete or noncanonical");
  }
  if (hasFinderPolicy && !isDeepStrictEqual(policy.finder_policy, checked.finder_policy)) {
    throw new PolicyError("resolved policy finder_policy is incomplete or noncanonical");
  }
  return hasRetiredSessionDefaults ? { ...policy, session_defaults: normalizedSessionDefaults } : policy;
}

function resolveGoverningPolicy(doc, opts) {
  if (opts.mergeBasePolicyAbsent && opts.mergeBaseDoc) {
    throw new PolicyError("an absent merge-base policy cannot also supply mergeBaseDoc");
  }
  if (opts.mergeBasePolicyAbsent) {
    // The absent-base state exists only for a branch that adds a policy, so
    // every caller (CLI and library) must supply that branch policy.
    if (doc === null || doc === undefined) {
      throw new PolicyError("an absent merge-base policy requires a branch policy (a branch that adds it)");
    }
    // Validate the candidate exactly as the present-base path below does
    // (validateBranchPolicy(doc, opts)), under the requested selections. This reader
    // later resolves the branch under those selections again for
    // branch_cross_validation, so a candidate checked only under its own
    // defaults let a broken selected table escape as an uncaught exception
    // instead of the usual invalid-policy exit. (harmon-init's reader
    // validates the whole catalog instead; harmon-init#1484 tracks the
    // convergence.)
    // The built-in fallback governs, and it is v2-shaped.
    const candidate = validateBranchPolicy(doc, candidateOptions(doc, null, opts));
    refuseV3Options(opts);
    return withCandidateFinders(resolveAbsentPolicy(opts), candidate, opts.registryDoc);
  }
  if (doc === null || doc === undefined) {
    if (!opts.mergeBaseDoc) {
      refuseV3Options(opts);
      return resolveAbsentPolicy(opts);
    }
    // The branch deleted .devflow.toml while the merge base still has one:
    // the merge-base rule governs exactly as it does for an edited file.
    return resolveMergeBase(opts);
  }

  if (!opts.mergeBaseDoc) {
    return validateBranchPolicy(doc, opts);
  }

  // requireOperatingV2 (in validateBranchPolicy) only checks doc's SHAPE MARKER, never that it
  // actually resolves — the merge-base rule protects which VALUES govern
  // review, not whether the branch's own v2 content is well-formed. A
  // branch doc carrying nothing but `schema_version = 2` would otherwise
  // resolve successfully here (borrowing the merge-base's real values) and
  // then fail every future resolution the moment this PR merges and there
  // is no more merge-base to fall back to. Resolve doc independently and
  // retain only advisory diagnostics. Shepherd-stage cloud finding (round
  // 2, about round 1's own fix), confirmed: this validation must run for
  // EVERY merge-base branch, not only the v2 one — a legacy/v1 merge-base
  // (the more common migration shape, since that is what this whole
  // decoder exists for) skipped it entirely. A v3 branch is held to the same
  // rule under its own shape (harmon-devkit#2261): validated by resolveV3,
  // governed by whatever the merge base is.
  const candidate = validateBranchPolicy(doc, candidateOptions(doc, opts.mergeBaseDoc, opts));
  return withCandidateFinders(resolveMergeBase(opts), candidate, opts.registryDoc);
}

// Candidate diagnostics are advisory. Never carry its prompt paths, machine
// selection or other values into the governing result.
function withCandidateFinders(governing, candidate, registryDoc) {
  if (candidate.policy_schema_version !== V3_POLICY_SCHEMA_VERSION) return governing;
  const { errors, indeterminate } = candidate.cross_validation;
  return {
    ...governing,
    branch_cross_validation: {
      errors,
      indeterminate: [
        "indeterminate: the branch policy is schema v3, whose registry checks cover only finders",
        ...(registryDoc === undefined ? ["indeterminate: no candidate registry supplied — candidate finder references were not checked"] : []),
        ...indeterminate,
        // The branch's own gate targets: say so when no list could check them.
        ...candidate.indeterminate.filter((e) => e === V3_NO_TARGET_LIST || e.startsWith("indeterminate: --task-targets ")),
      ],
      warnings: candidate.warnings.filter((w) => ["finder-list-short", "gate-target-unknown", "gate-cost-default"].includes(w.code)),
    },
  };
}

// The branch (or operating) policy resolved under its own shape: a v3 file by
// resolveV3 (only for a caller that opted in, see acceptsV3), anything else
// exactly as before — refused unless it is v2.
function validateBranchPolicy(doc, opts) {
  if (acceptsV3(doc, opts)) {
    refuseMixedV3(doc);
    return resolveV3(doc, opts);
  }
  requireOperatingV2(doc);
  return resolveV2WithSources(doc, opts);
}

// A v3 resolution is a different shape from the v2 projection every stage
// entry point reads (dev-flow-exit.mjs, record-pass.sh, dispatch-preflight.mjs
// …), so a library caller receives one only by asking with
// `acceptSchemaV3: true`; the CLI and resolveStagePolicy ask. Any other caller
// keeps the v2 reader's refusal of a v3 file, byte for byte.
function acceptsV3(doc, opts) {
  return isV3Policy(doc) && opts.acceptSchemaV3 === true;
}

// ---------------------------------------------------------------------------
// Stage entry (harmon-devkit#2268)
// ---------------------------------------------------------------------------

// A schema v3 policy a stage has accepted but cannot operate under yet. A
// PolicyError, so a caller that only knows refusal still fails closed; a
// caller with an indeterminate outcome checks for this first.
export class PolicyIndeterminate extends PolicyError {}

// The one place a stage turns a resolution into the round caps it reads, in
// the names the stage gates expect: v3's [rounds.*].fix_pushes is the gates'
// `remediation` cap (readiness-gate.sh --remediation-cap), and
// integration_exempt is derived equal to integration exactly as resolveRounds
// derives it for v2. No stage reads `fix_pushes` or a v3 `run` block itself.
export function stageRounds(resolution) {
  if (resolution?.policy_schema_version === V3_POLICY_SCHEMA_VERSION) {
    const rounds = resolution.run?.rounds ?? {};
    const value = (key) => rounds[key]?.value;
    return {
      challenge: value("challenge"),
      review: value("review"),
      integration: value("integration"),
      integration_exempt: value("integration"),
      remediation: value("fix_pushes"),
      min_rounds: value("min_rounds"),
      wall_clock_min: value("wall_clock_min"),
    };
  }
  const rounds = resolution?.rounds ?? {};
  return Object.fromEntries(["challenge", "review", "integration", "integration_exempt", "remediation", "min_rounds", "wall_clock_min"]
    .map((key) => [key, rounds[key]]));
}

// Hard registry errors take precedence over stage indeterminacy. A v3
// resolution is accepted here but never operated: its registry checks and
// tiers are not resolved yet (V3_INDETERMINATE), and a stage reading the
// v2 fields of a v3 object would fail open — no `stages.integration.finders`
// reads as "no Codex review required".
export function requireStageResolution(resolution) {
  const errors = resolution?.cross_validation?.errors;
  if (errors?.length) throw new PolicyError(errors.join("; "));
  if (resolution?.policy_schema_version !== V3_POLICY_SCHEMA_VERSION) return resolution;
  const entries = Array.isArray(resolution.indeterminate) && resolution.indeterminate.length > 0
    ? resolution.indeterminate
    : ["indeterminate: no stage reads a schema v3 resolution yet"];
  throw new PolicyIndeterminate(`schema v3 policy accepted, but the stage cannot operate under it yet — ${entries.join("; ")}`);
}

export function resolveStagePolicy(doc, opts = {}) {
  return requireStageResolution(resolvePolicy(doc, { ...opts, acceptSchemaV3: true }));
}

// The names a label or operator selection may name in a policy, for a caller
// that checks selections before it resolves (tier-inputs.mjs), so no skill
// reads a .devflow.toml table itself. It lists the [rigor.*] levels (in v3
// only names on its rigor ladder: [rigor.by_risk] is a Risk mapping, not a
// level), the [strategy.*] names, and the profiles ([profile.*] in v3, [run.*]
// otherwise). A legacy or v1 file is listed too: a merge-base copy of either
// governs during first adoption. Names only: resolve validates the tables
// they point at, and refuses a mixed or unknown file.
export function policyCatalog(doc) {
  const detection = detectShape(doc);
  const isV3 = detection.shape === "v3";
  const table = (value) => (isPlainTable(value) ? value : {});
  const order = Array.isArray(doc.rigor_order) ? doc.rigor_order.filter((v) => typeof v === "string") : [];
  const ladder = order.length > 0 ? order : CANONICAL_RIGOR_ORDER;
  const levels = Object.entries(table(doc.rigor)).filter(([name]) => !isV3 || ladder.includes(name));
  const profiles = (value) => Object.fromEntries(Object.entries(table(value)).filter(([, p]) => isPlainTable(p))
    .map(([name, p]) => [name, { rigor: p.rigor, breadth: p.breadth, strategy: p.strategy }]));
  return {
    schema_version: isV3 ? V3_POLICY_SCHEMA_VERSION : detection.shape === "v2" ? POLICY_SCHEMA_VERSION : null,
    rigors: levels.map(([name]) => name),
    strategies: Object.keys(table(doc.strategy)),
    runs: isV3 ? {} : profiles(doc.run),
    profiles: isV3 ? profiles(doc.profile) : {},
    rigor_breadths: Object.fromEntries(levels.filter(([, level]) => isPlainTable(level) && typeof level.breadth === "string").map(([name, level]) => [name, level.breadth])),
    default_rigor: typeof doc.default_rigor === "string" ? doc.default_rigor : null,
    default_strategy: typeof doc.default_strategy === "string" ? doc.default_strategy : null,
    rigor_order: order.length > 0 ? order : null,
    // One of the two accepted ladders, as declared (it names the bottom
    // rung's spelling), or null when the policy declares neither.
    tier_order: isAcceptedTierOrder(doc.tier_order) ? [...doc.tier_order] : null,
  };
}

// The options a candidate that does not govern is validated with. Operator
// selections name tables in the GOVERNING document: a candidate of the same
// shape is validated under them, exactly as before, but a candidate of the
// other shape is validated with none of them, because nothing guarantees it
// has the tables they name. The governing base always receives them all. The
// v3 Risk inputs ride with them: a v2 candidate would refuse them as v3-only.
const SELECTION_OPTIONS = [
  "rigor", "rigorSource", "strategy", "strategySource", "breadth", "run",
  ...V3_ONLY_OPTIONS.map(([key]) => key),
];
function candidateOptions(doc, governingDoc, opts) {
  const unselected = { ...opts, [V3_REPORT]: "candidate" };
  // Machine availability applies only to the governing stage lists. A
  // proposed replacement finder need not be installed to review that change.
  delete unselected.finderEvidence;
  for (const [, , key] of SESSION_LIMITS) delete unselected[key];
  if (isV3Policy(doc) === isV3Policy(governingDoc)) return unselected;
  for (const key of SELECTION_OPTIONS) delete unselected[key];
  return unselected;
}

function resolveMergeBase(opts) {
  // Checked first: an opted-in caller resolves a v3 merge base under v3.
  if (acceptsV3(opts.mergeBaseDoc, opts)) {
    refuseMixedV3(opts.mergeBaseDoc, { forOperating: false });
    return { ...resolveV3(opts.mergeBaseDoc, { ...opts, registryDoc: opts.mergeBaseRegistryDoc }), source: "merge-base" };
  }
  const mbDetection = detectShape(opts.mergeBaseDoc);
  if (mbDetection.shape === "v2") {
    return { ...resolveV2WithSources(opts.mergeBaseDoc, opts), source: "merge-base" };
  }
  if (mbDetection.shape === "legacy" || mbDetection.shape === "v1") {
    refuseV3Options(opts);
    if (SESSION_LIMITS.some(([, , key]) => opts[key] !== undefined)) throw new PolicyError("numeric limits require v2, v3 or the built-in fallback");
    return decodeHistoricalPolicy(opts.mergeBaseDoc, mbDetection, opts);
  }
  throw new PolicyError(
    `cannot be decoded: ${shapeRefusalMessage(mbDetection, { forOperating: false })}`,
  );
}

// ---------------------------------------------------------------------------
// CLI
// ---------------------------------------------------------------------------

// Deliberately never falls back to running `task --list --json` in the
// caller's own cwd: per the lane addenda, this reader must be runnable from
// a materialized merge-base tree and must not resolve anything relative to
// the worktree it happens to be invoked from. A caller either hands over a
// precomputed target list (--task-targets, e.g. from `task --list --json`
// run inside an extracted merge-base closure) or an explicit directory to
// run `task` against (--taskfile-dir, go-task's own `--dir`); with neither,
// gate-slug checking is indeterminate rather than silently cwd-scoped.
function readTaskTargets(explicitFile, taskfileDir) {
  if (explicitFile) {
    // A file that cannot be used resolves indeterminate, never an uncaught
    // exception (harmon-devkit#734 gap 8), and says which file and why (#2406).
    let cause = "could not be read";
    try {
      const text = readFileSync(explicitFile, "utf8");
      cause = "did not parse as JSON";
      const list = JSON.parse(text);
      if (Array.isArray(list) && list.every((name) => typeof name === "string")) return new Set(list);
      cause = "is not a JSON array of target names";
    } catch {
      // `cause` names the step that threw.
    }
    return { unusable: ["indeterminate: --task-targets", JSON.stringify(explicitFile), cause].join(" ") };
  }
  if (taskfileDir) {
    try {
      const out = execFileSync("task", ["--dir", taskfileDir, "--list", "--json"], { encoding: "utf8" });
      const parsed = JSON.parse(out);
      return new Set((parsed.tasks || []).map((t) => t.name));
    } catch {
      return null;
    }
  }
  return null;
}

// Pull every occurrence of a repeatable `--flag value` pair out of an argv,
// returning the values and the argv without them. parseArgs is last-wins by
// design and is shared with every other flag, so a repeatable option is
// separated here rather than by changing how all of them parse.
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

// Every option a command accepts is named exactly once, here; an option a
// command does not name, and a stray positional argument, is a usage error
// (exit 2). That is the one invariant that keeps an input from being
// silently lost: before it, a misspelled `--tier-lables=…` fell through to
// a lenient catch-all and resolved the default tier with exit 0 (challenge
// round 2, C2-2) — the same shape harmon-init's reader enforces.
// `--add-finder`/`--select-finder` are lifted out by extractRepeatable and
// `--closure` is handled by tryDelegateToClosure before parsing, so neither
// reaches this table.
//
// Two parsing rules live under that invariant:
//   - The LEGACY valued options keep their original lenient semantics: one
//     takes the next word unless it starts with `--`, and otherwise reads
//     as `true` (the command then reports the missing value itself).
//     `--json` is a pure boolean: it never took a meaningful value, and
//     letting it take one would swallow a stray positional.
//   - The tier inputs (harmon-devkit#1248) — the same spellings harmon-init's
//     reader takes — are STRICT: each may appear once, a valued one requires
//     its value (`--opt value` or `--opt=value`), and the two provenance
//     flags are pure booleans that never take a value (challenge round 1,
//     C1-1: `--pin-marker-trusted false` must not read as trusted).
const LEGACY_OPTIONS = new Set(["policy", "registry", "merge-base-policy", "merge-base-registry", "task-targets", "taskfile-dir", "rigor", "strategy"]);
const BOOLEAN_OPTIONS = new Set(["json", "merge-base-policy-absent", "pin-marker-trusted", "pin-value-trusted", "risk-at-start-trusted"]);
const TIER_VALUE_OPTIONS = new Set(["rigor-source", "strategy-source", "tier-overrides", "tier-labels", "risk", "complexity", "stored-tier", "pinned-tier"]);
const TIER_BOOLEAN_OPTIONS = new Set(["pin-marker-trusted", "pin-value-trusted"]);
// Only --profile and --lanes auto require v3. Numeric limits also work in v2 and the built-in fallback.
const V3_OPTIONS = ["profile", "lanes", "max-in-flight", "max-agent-runs"];
// The schema v3 rigor inputs (harmon-devkit#2262): the orchestration-scope
// operator instruction, the Risk at the orchestration's start with its setter
// and trust, and a maintainer-confirmed decrease. Strict and once-only.
const V3_RIGOR_OPTIONS = ["orchestration-rigor", "risk-at-start", "risk-at-start-actor", "risk-at-start-trusted", "risk-accepted", "risk-decrease-confirmed"];
const COMMAND_OPTIONS = {
  detect: new Set(["policy", "json"]),
  resolve: new Set([...LEGACY_OPTIONS, "breadth", "run", "run-id", "finder-overrides", "finder-evidence", "json", "merge-base-policy-absent", ...GATE_BUDGET_OPTIONS, ...TIER_VALUE_OPTIONS, ...TIER_BOOLEAN_OPTIONS, ...V3_OPTIONS, ...V3_RIGOR_OPTIONS]),
};

function parseArgs(argv, allowed) {
  const args = {};
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (!a.startsWith("--")) {
      throw new PolicyError(`unexpected positional argument ${JSON.stringify(a)}`);
    }
    const key = a.slice(2);
    const equalsAt = key.indexOf("=");
    const bareKey = equalsAt === -1 ? key : key.slice(0, equalsAt);
    if (!allowed.has(bareKey)) {
      throw new PolicyError(`unsupported option ${JSON.stringify(a)}`);
    }
    if (LEGACY_OPTIONS.has(bareKey)) {
      if (equalsAt !== -1) {
        throw new PolicyError(`option --${bareKey} takes its value as a separate word, not --${bareKey}=…`);
      }
      const next = argv[i + 1];
      if (next === undefined || next.startsWith("--")) {
        args[key] = true;
      } else {
        args[key] = next;
        i++;
      }
      continue;
    }
    // Every tier option — valued or boolean — is once-only; `--json` stays
    // repeatable as it always was. The check precedes the boolean branch so
    // a duplicated provenance flag is refused too (challenge round 3, C3-1).
    if (bareKey !== "json" && Object.hasOwn(args, bareKey)) {
      throw new PolicyError(`option --${bareKey} may be supplied only once`);
    }
    if (BOOLEAN_OPTIONS.has(bareKey)) {
      const following = argv[i + 1];
      if (equalsAt !== -1 || (following !== undefined && !following.startsWith("--"))) {
        throw new PolicyError(`boolean option --${bareKey} does not take a value`);
      }
      args[bareKey] = true;
      continue;
    }
    if (equalsAt !== -1) {
      const inline = key.slice(equalsAt + 1);
      if (inline === "") throw new PolicyError(`option --${bareKey} requires a value`);
      args[bareKey] = inline;
      continue;
    }
    const value = argv[i + 1];
    if (value === undefined || value.startsWith("--")) {
      throw new PolicyError(`option --${bareKey} requires a value`);
    }
    args[bareKey] = value;
    i++;
  }
  return args;
}

// `--tier-overrides implementer=frontier,reviewer=apex` → { implementer:
// "frontier", reviewer: "apex" }. Operator values are checked here so malformed
// instructions report usage status 2; label values retain library diagnostics.
function parseTierMapOption(value, option) {
  const result = {};
  for (const entry of value.split(",")) {
    const equalsAt = entry.indexOf("=");
    const role = equalsAt === -1 ? "" : entry.slice(0, equalsAt);
    const tier = equalsAt === -1 ? "" : entry.slice(equalsAt + 1);
    if (!role || !tier) {
      throw new PolicyError(`--${option} entries must be role=tier, got ${JSON.stringify(entry)}`);
    }
    // Checked here, not only in applyTierInputs: assigning a key such as
    // `__proto__` to a plain object is silently dropped, so an unknown role
    // must be refused before it is ever stored.
    if (!ROLES.includes(role)) {
      throw new PolicyError(`--${option} names unknown role ${JSON.stringify(role)}`);
    }
    if (Object.hasOwn(result, role)) {
      throw new PolicyError(`--${option} names ${role} more than once`);
    }
    result[role] = tier;
  }
  // Before the governing policy is known, either bottom-rung spelling is a
  // rung: the value is validated here but kept as given, and applyTierInputs
  // maps it onto the governing policy's own ladder.
  if (option === "tier-overrides") {
    for (const [role, tier] of Object.entries(result)) {
      const ladder = BOTTOM_TIER_SPELLINGS.includes(tier) && tier !== BUILTIN_TIER_ORDER[0] ? LEGACY_TIER_ORDER : BUILTIN_TIER_ORDER;
      normalizeTierMap({ [role]: tier }, "operator", ladder, []);
    }
  }
  return result;
}

function tierInputsFromArgs(args) {
  const inputs = {};
  if (args["rigor-source"] !== undefined) {
    if (!["operator", "label"].includes(args["rigor-source"])) {
      throw new PolicyError('--rigor-source must be "operator" or "label"');
    }
    if (args.rigor === undefined) {
      throw new PolicyError("--rigor-source requires --rigor");
    }
    inputs.rigorSource = args["rigor-source"];
  }
  if (args["strategy-source"] !== undefined) {
    if (!["operator", "label"].includes(args["strategy-source"])) {
      throw new PolicyError('--strategy-source must be "operator" or "label"');
    }
    if (args.strategy === undefined) {
      throw new PolicyError("--strategy-source requires --strategy");
    }
    inputs.strategySource = args["strategy-source"];
  }
  if (args["tier-overrides"] !== undefined) {
    inputs.tierOverrides = parseTierMapOption(args["tier-overrides"], "tier-overrides");
  }
  if (args["tier-labels"] !== undefined) {
    inputs.tierLabels = parseTierMapOption(args["tier-labels"], "tier-labels");
  }
  if (["risk", "complexity", "stored-tier"].some((key) => args[key] !== undefined)) {
    inputs.issueTier = { risk: args.risk, complexity: args.complexity, tier: args["stored-tier"] };
  }
  if (args["pinned-tier"] !== undefined) {
    inputs.pinnedTier = {
      tier: args["pinned-tier"],
      markerTrusted: args["pin-marker-trusted"] === true,
      valueTrusted: args["pin-value-trusted"] === true,
    };
  } else if (args["pin-marker-trusted"] || args["pin-value-trusted"]) {
    throw new PolicyError("--pin-marker-trusted/--pin-value-trusted require --pinned-tier");
  }
  return inputs;
}

// The schema v3 rigor inputs, checked here so a malformed one is a usage
// error (exit 2). The library refuses them against a policy that is not v3.
function v3RigorInputsFromArgs(args) {
  const inputs = {};
  if (args["orchestration-rigor"] !== undefined) inputs.orchestrationRigor = args["orchestration-rigor"];
  const riskValue = (option) => {
    const value = args[option];
    if (!RISK_INPUT_VALUES.includes(value)) {
      throw new PolicyError(`--${option} must be one of [${RISK_INPUT_VALUES.join(", ")}], got ${JSON.stringify(value)}`);
    }
    return value;
  };
  if (args["risk-at-start"] !== undefined) {
    inputs.startRisk = {
      value: riskValue("risk-at-start"),
      actor: args["risk-at-start-actor"] ?? null,
      trusted: args["risk-at-start-trusted"] === true,
    };
  } else if (args["risk-at-start-actor"] !== undefined || args["risk-at-start-trusted"] || args["risk-accepted"] !== undefined) {
    throw new PolicyError("--risk-at-start-actor/--risk-at-start-trusted/--risk-accepted require --risk-at-start");
  }
  if (args["risk-accepted"] !== undefined) {
    if (!RISK_SCALE.includes(args["risk-accepted"])) {
      throw new PolicyError(`--risk-accepted must be one of [${RISK_SCALE.join(", ")}], got ${JSON.stringify(args["risk-accepted"])}`);
    }
    inputs.riskAccepted = args["risk-accepted"];
  }
  if (args["risk-decrease-confirmed"] !== undefined) inputs.riskDecreaseConfirmed = riskValue("risk-decrease-confirmed");
  return inputs;
}

// Union the configured finders for a stage with the ones this run asked for.
// Never removes: `configured` always comes first and always survives, which
// is what makes an operator request incapable of reducing coverage.
// Returns { error } on a malformed request, or { disclosures } — one entry
// per stage the request touched, whether or not it changed anything, because
// "you asked for a subset and got the union" is exactly the outcome that has
// to reach the PR body.
export function applyFinderSelection(resolved, addRequests, selectRequests) {
  const parse = (raw, flag) => {
    const text = String(raw ?? "");
    const at = text.indexOf(":");
    if (at <= 0 || at === text.length - 1) {
      return { error: `${flag} expects <stage>:<finder-slug>, got "${text}"` };
    }
    const stage = text.slice(0, at);
    const slug = text.slice(at + 1);
    if (!STAGES.includes(stage)) {
      return { error: `${flag} names unknown stage "${stage}" (expected one of ${STAGES.join(", ")})` };
    }
    return { stage, slug };
  };

  const requested = new Map();
  for (const [flag, list] of [["--add-finder", addRequests], ["--select-finder", selectRequests]]) {
    for (const raw of list) {
      const parsed = parse(raw, flag);
      if (parsed.error) return { error: parsed.error };
      const key = parsed.stage;
      const entry = requested.get(key) ?? { added: [], selected: [] };
      const bucket = flag === "--add-finder" ? entry.added : entry.selected;
      if (!bucket.includes(parsed.slug)) bucket.push(parsed.slug);
      requested.set(key, entry);
    }
  }

  const disclosures = [];
  for (const [stage, entry] of requested) {
    const configured = [...(resolved.stages?.[stage]?.finders ?? [])];
    const fallbacks = resolved.stages?.[stage]?.finder_fallbacks ?? [];
    // A finder already in this stage's fallback chain cannot simply be
    // promoted to a primary. specs/dev-flow-v2.md is explicit that "an actor
    // already serving as a primary or substitute in the round cannot satisfy
    // a second slot", so the promoted finder would fill its own slot and then
    // be unavailable to substitute for the primary it was the fallback FOR —
    // turning a previously viable chain into capped/finder_unavailable. The
    // selection is refused rather than silently reshaping the chain: which
    // finder should stop being a fallback is a configuration decision, not
    // one a per-run request can make on the operator's behalf.
    for (const slug of [...entry.added, ...entry.selected]) {
      if (configured.includes(slug)) continue;
      if (fallbacks.includes(slug)) {
        return {
          error:
            `cannot add "${slug}" as a primary finder for stage "${stage}": it is already in ` +
            `[stage.${stage}].finder_fallbacks, and one actor cannot fill two slots in a round — ` +
            `remove it from the fallback chain in the config first`,
        };
      }
    }
    const wanted = [...entry.added, ...entry.selected];
    const effective = [...configured];
    for (const slug of wanted) if (!effective.includes(slug)) effective.push(slug);
    // Only a --select-finder request can be narrower than the config; an
    // --add-finder one says nothing about what to drop.
    const retained =
      entry.selected.length > 0 ? configured.filter((slug) => !entry.selected.includes(slug)) : [];
    if (resolved.stages?.[stage]) resolved.stages[stage].finders = effective;
    disclosures.push({
      stage,
      configured,
      requested: wanted,
      effective,
      retained_despite_selection: retained,
    });
  }
  if (disclosures.length > 0) resolved.finder_selection = disclosures;
  return { disclosures };
}

// The same registry checks apply to per-run additions.
export function validateSelectedFinders(
  resolved,
  registryDoc,
  disclosures,
  { registrySupplied = registryDoc !== null && registryDoc !== undefined, governingInputs } = {},
) {
  const errors = [];
  if (!registrySupplied || registryShapeErrors(registryDoc).length > 0) {
    if (disclosures.some((d) => d.requested.length > 0)) {
      errors.push(
        `indeterminate: ${registrySupplied ? "the registry is malformed" : "no registry was supplied"} — per-run finder additions could not be checked`,
      );
    }
    return errors;
  }
  const finderBySlug = new Map((registryDoc.finders || []).map((f) => [f.slug, f]));
  for (const disclosure of disclosures) {
    const added = disclosure.effective.filter((slug) => !disclosure.configured.includes(slug));
    for (const slug of added) {
      checkFinder(disclosure.stage, slug, finderBySlug.get(slug), errors, governingInputs, true);
    }
  }
  return errors;
}

// The one model of a family at a tier: the only one there, or the one marked
// `default: true` where the family has two at that rung. null when none or
// when two compete with no default (the registry validator refuses that).
// A family's model list as an array of objects. registryShapeErrors leaves a
// family's `models` optional and tolerates a non-array there (no tier
// evidence), so every finder-model lookup reads it through this one guard
// rather than calling array methods on whatever the registry holds.
function familyModels(family) {
  return Array.isArray(family?.models) ? family.models.filter((model) => model !== null && typeof model === "object") : [];
}

function familyModelAtTier(family, tier) {
  const at = familyModels(family).filter((model) => sameTier(model.tier, tier));
  if (at.length === 1) return at[0];
  const defaults = at.filter((model) => model.default === true);
  return defaults.length === 1 ? defaults[0] : null;
}

// Per-finder model and effort for the confidence stages (harmon-devkit#942).
// For every primary and fallback finder of challenge and review it resolves,
// from the governing policy's finder_policy and the governing registry:
//
//   model   [finder.<slug>].model > the registry finder's own `model` >
//           the family's model at the registry finder's `tier`, else at the
//           role's resolved tier > none (the harness/script default)
//   effort  [finder.<slug>].effort > the registry finder's own `effort` >
//           [rigor.<level>].effort > none (the script default)
//
// An explicit CLI flag outranks all of it, and is applied (and disclosed) by
// the runner, never here. Returns { finder_models, errors, warnings,
// disclosures }: a model outside the finder's family is an error; a model
// whose tier differs from the role's resolved tier is an off-profile choice,
// disclosed exactly like an operator tier pin; an effort the finder's harness
// cannot take is ignored with a disclosure, never an error.
export function resolveFinderModels(resolved, registryDoc) {
  const errors = [], warnings = [], disclosures = [];
  const policy = resolved.finder_policy ?? { rigor_effort: null, overrides: {} };
  const overrides = policy.overrides ?? {};
  const finderBySlug = new Map((registryDoc.finders ?? []).map((f) => [f.slug, f]));
  const familyBySlug = new Map((registryDoc.families ?? []).map((f) => [f.slug, f]));
  const harnessBySlug = new Map((registryDoc.harnesses ?? []).map((h) => [h.slug, h]));
  const listed = new Set();
  for (const [slug] of Object.entries(overrides)) {
    const finder = finderBySlug.get(slug);
    if (!finder) errors.push(`[finder.${slug}] names no registered finder`);
    else if (finder.kind === "pr" || finder.surface === "pr-cloud") {
      errors.push(`[finder.${slug}] configures a PR-side finder; model and effort apply only to challenge and review finders`);
    }
  }
  const finderModels = {};
  for (const stage of CONFIDENCE_STAGES) {
    const role = STAGE_ROLES[stage];
    const roleTier = resolved.roles?.[role]?.tier ?? null;
    const slots = [];
    for (const [key, slot] of [["finders", "primary"], ["finder_fallbacks", "fallback"]]) {
      for (const slug of resolved.stages?.[stage]?.[key] ?? []) {
        if (!slots.some((entry) => entry[0] === slug)) slots.push([slug, slot]);
      }
    }
    finderModels[stage] = [];
    for (const [slug, slot] of slots) {
      const finder = finderBySlug.get(slug);
      // Unknown or wrong-kind finders are crossValidate's errors already.
      if (!finder || finder.kind === "pr" || finder.surface === "pr-cloud") continue;
      listed.add(slug);
      const override = overrides[slug] ?? {};
      const harnessSlug = typeof finder.harness === "string" ? finder.harness : null;
      const harness = harnessSlug === null ? null : harnessBySlug.get(harnessSlug) ?? null;
      const familySlug = typeof finder.family === "string" ? finder.family
        : harness?.family_constraint?.kind === "fixed" ? harness.family_constraint.family : null;
      const family = familySlug === null ? null : familyBySlug.get(familySlug) ?? null;
      const pinned = (value, source, where) => {
        if (family === null) {
          errors.push(`${where} names model "${value}" for finder "${slug}", which declares no registry family to check it against`);
          return null;
        }
        const model = familyModels(family).find((m) => m.slug === value);
        if (!model) {
          errors.push(`${where} names model "${value}", which is not a model of finder "${slug}"'s family "${familySlug}" ` +
            `(models: ${familyModels(family).map((m) => m.slug).join(", ") || "none"})`);
          return null;
        }
        return { model, source };
      };
      let chosen = null;
      if (override.model !== undefined) chosen = pinned(override.model, "finder-override", `[finder.${slug}].model`);
      else if (typeof finder.model === "string") chosen = pinned(finder.model, "registry", `registry finder "${slug}" model`);
      let modelSource = chosen?.source ?? null;
      let model = chosen?.model ?? null;
      if (modelSource === null && override.model === undefined && typeof finder.model !== "string") {
        const tier = typeof finder.tier === "string" ? finder.tier : roleTier;
        if (family !== null && tier !== null) {
          model = familyModelAtTier(family, tier);
          modelSource = model === null ? "unresolved" : typeof finder.tier === "string" ? "registry-tier" : "role-tier";
          if (model === null) {
            warnings.push({ code: "finder-model-unresolved", stage, finder: slug,
              message: `finder "${slug}" (${stage}): family "${familySlug}" has no single model at tier ${tier}; ${finder.kind === "agent" ? agentWithoutModel(modelSource) : "its runner keeps its default model"}` });
          }
        } else {
          modelSource = "harness-default";
        }
      }
      if (modelSource === null) modelSource = "unresolved"; // a pinned model was refused above
      const cliIds = model !== null && model.cli_ids !== null && typeof model.cli_ids === "object" ? model.cli_ids : {};
      const cliModel = model !== null && harnessSlug !== null && typeof cliIds[harnessSlug] === "string" ? cliIds[harnessSlug] : null;
      let unselectableModel = null;
      if (model !== null && harnessSlug !== null && cliModel === null) {
        const message = `finder "${slug}" (${stage}): model "${model.slug}" has no ${harnessSlug} CLI id in the registry, so its runner cannot select it`;
        if (modelSource === "finder-override" || modelSource === "registry") {
          // An explicit pin the runner cannot honour stays fail-closed.
          errors.push(message);
        } else {
          // A derived model the runner cannot select is not what runs: the
          // projection says what actually does (the runner's default), and
          // names the model it could not select, so no claim outruns the run.
          warnings.push({ code: "finder-model-no-cli-id", stage, finder: slug, message: `${message}; ${finder.kind === "agent" ? agentWithoutModel("no-cli-id") : "it keeps its default model"}` });
          unselectableModel = model.slug;
          model = null;
          modelSource = "no-cli-id";
        }
      }
      if (model !== null && roleTier !== null && (modelSource === "finder-override" || modelSource === "registry" || modelSource === "registry-tier") &&
          !sameTier(model.tier, roleTier)) {
        disclosures.push({ code: "off-profile-finder-model", role, stage, finder: slug, model: model.slug,
          tier: model.tier, role_tier: roleTier, source: modelSource });
      }
      let effort = null, effortSource = "unset";
      if (override.effort !== undefined) [effort, effortSource] = [override.effort, "finder-override"];
      else if (typeof finder.effort === "string") [effort, effortSource] = [finder.effort, "registry"];
      else if (policy.rigor_effort !== null && policy.rigor_effort !== undefined) [effort, effortSource] = [policy.rigor_effort, "rigor"];
      let effortIgnored = false;
      if (effort !== null && !(Array.isArray(harness?.efforts) && harness.efforts.includes(effort))) {
        effortIgnored = true;
        disclosures.push({ code: "finder-effort-ignored", role, stage, finder: slug, effort, source: effortSource,
          reason: harness === null ? "the finder names no harness with an effort axis" : `harness ${harnessSlug} has no ${effort} effort level` });
      }
      finderModels[stage].push({
        finder: slug, kind: finder.kind ?? null, slot, family: familySlug, harness: harnessSlug,
        model: model?.slug ?? null, cli_model: cliModel, tier: model?.tier ?? null, role_tier: roleTier,
        model_source: modelSource,
        effort: effortIgnored ? null : effort, requested_effort: effort, effort_source: effortSource,
        ...(unselectableModel === null ? {} : { unselectable_model: unselectableModel }),
      });
    }
  }
  for (const slug of Object.keys(overrides)) {
    if (!listed.has(slug) && finderBySlug.has(slug) && finderBySlug.get(slug).kind !== "pr") {
      warnings.push({ code: "finder-override-unused", finder: slug,
        message: `[finder.${slug}] configures a finder no confidence stage lists this run` });
    }
  }
  return { finder_models: finderModels, errors, warnings, disclosures };
}

// An agent finder has no default model to keep (harmon-devkit#2298).
const agentWithoutModel = (source) => `the finder is unavailable until the registry ${source === "unresolved" ? "has one default model at its tier, or a `model` on the finder" : "names a model id for its harness"}`;

// One finder_models entry as the (finder → model, effort, source) line the
// text report prints; render-dev-flow.mjs renders the same fields for the PR.
function formatFinderModel(entry) {
  const model = entry.model === null
    ? `${entry.kind === "agent" ? `none, ${agentWithoutModel(entry.model_source)}` : "harness default"} (${entry.model_source}${entry.unselectable_model ? `: ${entry.unselectable_model} not selectable` : ""})`
    : `${entry.cli_model ?? entry.model} (${entry.model}, ${entry.tier}; ${entry.model_source})`;
  const effort = entry.requested_effort === null ? `default (${entry.effort_source})`
    : entry.effort === null ? `${entry.requested_effort} ignored (${entry.effort_source})`
      : `${entry.effort} (${entry.effort_source})`;
  return `${entry.finder} [${entry.slot}]: model ${model} · effort ${effort}`;
}

function loadTomlFile(filePath) {
  const text = readFileSync(filePath, "utf8");
  return parseToml(text);
}

function cliDetect(args) {
  // Shepherd-stage cloud finding, confirmed: a missing --policy, a missing
  // file, or malformed TOML previously threw UNCAUGHT — a raw Node stack
  // trace to stderr and exit 1, the SAME status this function's own normal
  // "successfully detected a non-v2 policy" path returns, so nothing could
  // distinguish the two from the exit code alone. --json produced no
  // structured result at all in that case either, unlike every other
  // failure path in this CLI (cliResolve's identical read/parse guard).
  if (!args.policy) {
    console.error("devflow-policy detect: --policy <file> is required");
    return 2;
  }
  let doc;
  try {
    doc = loadTomlFile(args.policy);
  } catch (err) {
    console.error(`devflow-policy: could not read/parse --policy: ${err.message}`);
    if (args.json) {
      console.log(JSON.stringify({ shape: null, error: "could not read/parse --policy", message: err.message }));
    }
    return 2;
  }
  const detection = detectShape(doc);
  // A shape a stage accepts: v2, or v3 (harmon-devkit#2268).
  const accepted = detection.shape === "v2" || detection.shape === "v3";
  // The refusal message rides the detection result rather than being
  // rebuilt by each caller: `detect` is the shape oracle every non-Node
  // consumer (orchestrate/assets/consumer-pin-audit.sh, a vendored skill's shell
  // recipe) reaches for, and a caller that has to compose its own migration
  // wording is a second place for the release name and the pin guidance to
  // drift from this file's own (harmon-devkit#604).
  const migration = accepted
    ? null
    : shapeRefusalMessage(detection, { forOperating: true, declaredVersion: declaredSchemaVersion(doc), doc });
  // `policy_schema_version` describes THIS POLICY, not the reader: null only
  // where the policy declares no version at all. Emitting the reader's own
  // supported version unconditionally would be a field whose name says one
  // thing and whose value says another, and a numeric consumer (the
  // consumer-pin audit compares it against the version its vendored skills
  // require) would read every older shape as version 2 — challenge round 1,
  // confirmed.
  //
  // A version this reader cannot OPERATE under is still a version it can
  // REPORT. Challenge round 3, confirmed: a version past the reader's then
  // supported one detected as `unknown` and reported null, so the pin audit
  // read a policy that had migrated ahead as having no version at all and
  // called pre-v2 skills over it compatible — defeating the equality
  // comparison outright. Refusal is unaffected: `detect` still exits non-zero
  // for any version it does not accept (now above 3).
  const policySchemaVersion = detection.shape === "v2" ? POLICY_SCHEMA_VERSION : declaredSchemaVersion(doc);
  if (args.json) {
    console.log(JSON.stringify({ ...detection, policy_schema_version: policySchemaVersion, migration }));
  } else {
    console.log(`shape: ${detection.shape}`);
    console.log(`markers: ${detection.markers.join(", ") || "none"}`);
  }
  if (!accepted) console.error(`devflow-policy: ${migration}`);
  return accepted ? 0 : 1;
}

// readBranchPolicy PATH — the one rule for a --policy file: its parsed
// document, or null (the built-in fallback) when the path has no directory
// entry at all in a parent that resolves to a directory; anything else that
// cannot be read or parsed throws a PolicyError. dev-flow-exit.mjs loads
// --policy through this too, so the engine and this reader resolve the same
// governing policy for every merge-base state (harmon-devkit#1345).
export function readBranchPolicy(policyPath) {
  try {
    return loadTomlFile(policyPath);
  } catch (err) {
    // Only a path with no directory entry takes the built-in fallback.
    // ENOENT from reading can also mean an existing dangling symlink.
    if (err?.code !== "ENOENT") throw new PolicyError(`could not read/parse --policy: ${err.message}`);
    try {
      lstatSync(policyPath);
    } catch (statErr) {
      if (statErr?.code !== "ENOENT") throw new PolicyError(`could not inspect --policy: ${statErr.message}`);
      try {
        // Fallback requires an absent final entry in a resolvable parent directory.
        if (!statSync(realpathSync(path.dirname(policyPath))).isDirectory()) {
          throw new PolicyError("parent is not a directory");
        }
      } catch (parentErr) {
        throw new PolicyError(
          `could not read/parse --policy: parent directory cannot be resolved: ${parentErr.message}`,
        );
      }
      return null;
    }
    throw new PolicyError(`could not read/parse --policy: ${err.message}`);
  }
}

// Report a v3 resolution (resolveV3). It always carries an indeterminate
// entry, so it exits 3 until registry validation and tier offsets land.
function cliReportV3(resolved, args, branchCrossValidation) {
  const finderInputs = [
    ...(args.addFinders.length > 0 ? ["--add-finder"] : []),
    ...(args.selectFinders.length > 0 ? ["--select-finder"] : []),
    ...["finder-overrides", "run-id"].filter((key) => args[key] !== undefined).map((key) => `--${key}`),
  ];
  if (finderInputs.length > 0) {
    console.error(`devflow-policy: ${finderInputs.join(", ")} are not supported for a schema v3 policy yet`);
    return 2;
  }
  const { indeterminate, ...reported } = resolved;
  const { errors, indeterminate: registryPending } = resolved.cross_validation;
  const pending = [...indeterminate, ...registryPending];
  const output = { ...reported, cross_validation: { errors, indeterminate: pending }, branch_cross_validation: branchCrossValidation };
  if (args.json) {
    console.log(JSON.stringify(output, null, 2));
  } else {
    const show = (entry) => `${JSON.stringify(entry.value)} (${entry.source}${entry.scope ? ` for the ${entry.scope}` : ""}` +
      `${entry.overrides ? `; overrides ${JSON.stringify(entry.overrides.value)} from ${entry.overrides.source}` : ""})`;
    const line = (label, block) => console.log(`${label}: ${Object.entries(block).map(([k, e]) => `${k}=${show(e)}`).join(" ")}`);
    console.log(`schema_version: 3 (source: ${resolved.source})`);
    line("orchestration", resolved.orchestration);
    line("batch", resolved.batch);
    line("batch_pr", resolved.batch_pr);
    line("session_defaults", resolved.session_defaults);
    line("run", { rigor: resolved.run.rigor, strategy: resolved.run.strategy });
    for (const block of ["rounds", "breadth", "gates", "roles"]) line(`run.${block}`, resolved.run[block]);
    const risk = resolved.run.risk;
    const start = risk.start === null ? "not supplied" : `${JSON.stringify(risk.start.value)}${risk.start.actor ? ` by ${risk.start.actor}` : ""}${risk.start.trusted ? " (trusted)" : ""}`;
    console.log(`risk: effective=${JSON.stringify(risk.effective.value)} (${risk.effective.source}) current=${JSON.stringify(risk.current)} start=${start}` +
      `${risk.accepted !== null ? ` accepted=${JSON.stringify(risk.accepted)}` : ""}`);
    for (const e of resolved.exceptions) console.log(`exception: [${e.code}] ${e.message}`);
    for (const w of resolved.warnings) console.log(`warning: [${w.code}] ${w.message}`);
    for (const prompt of resolved.governing_inputs ?? []) console.log(`governing input: ${prompt}`);
    for (const e of [...errors, ...pending]) console.log(`cross-validation ${e}`);
    printBranchValidation(branchCrossValidation);
  }
  return errors.length ? 1 : 3;
}

function printBranchValidation(branchCrossValidation) {
  for (const w of branchCrossValidation?.warnings ?? []) console.log(`branch warning: [${w.code}] ${w.message}`);
  if (branchCrossValidation && branchCrossValidation.errors.length > 0) {
    console.log("branch cross-validation errors (branch copy, not the merge-base values this run operates under):");
    for (const e of branchCrossValidation.errors) console.log(`  - ${e}`);
  }
  // Advisory like the errors above: a malformed branch registry is
  // reported, never folded into this command's exit (harmon-devkit#730).
  if (branchCrossValidation && branchCrossValidation.indeterminate.length > 0) {
    console.log("branch cross-validation indeterminate (branch copy, not the merge-base values this run operates under):");
    for (const e of branchCrossValidation.indeterminate) console.log(`  - ${e}`);
  }
}

function cliResolve(args) {
  if (!args.policy) {
    console.error("devflow-policy resolve: --policy <file> is required");
    return 2;
  }
  let doc;
  try {
    doc = readBranchPolicy(args.policy);
  } catch (err) {
    console.error(`devflow-policy: ${err.message}`);
    return 2;
  }

  let mergeBaseDoc = null;
  const mergeBasePolicyAbsent = args["merge-base-policy-absent"] === true;
  if (mergeBasePolicyAbsent && doc === null) {
    console.error(
      "devflow-policy: --merge-base-policy-absent requires an existing --policy file (a branch that adds .devflow.toml)",
    );
    return 2;
  }
  if (args["merge-base-policy"] !== undefined) {
    try {
      mergeBaseDoc = loadTomlFile(args["merge-base-policy"]);
    } catch (err) {
      console.error(`devflow-policy: could not read/parse --merge-base-policy: ${err.message}`);
      return 2;
    }
  }

  let finderOverrides;
  if (args["finder-overrides"] !== undefined) {
    try {
      finderOverrides = JSON.parse(readFileSync(args["finder-overrides"], "utf8"));
    } catch (err) {
      console.error(`devflow-policy: could not read/parse --finder-overrides: ${err.message}`);
      return 2;
    }
  }
  let finderEvidence;
  if (args["finder-evidence"] !== undefined) {
    try {
      finderEvidence = JSON.parse(readFileSync(args["finder-evidence"], "utf8"));
    } catch (err) {
      console.error(`devflow-policy: could not read/parse --finder-evidence: ${err.message}`);
      return 2;
    }
  }
  // Keep candidate and governing registries separate even when the base
  // registry is missing. A branch cannot grant its own finders eligibility.
  const usesMergeBase = mergeBaseDoc !== null || mergeBasePolicyAbsent;
  let branchRegistryDoc, mergeBaseRegistryDoc;
  try {
    if (args.registry && (!usesMergeBase || doc)) branchRegistryDoc = JSON.parse(readFileSync(args.registry, "utf8"));
    if (usesMergeBase && args["merge-base-registry"]) {
      mergeBaseRegistryDoc = JSON.parse(readFileSync(args["merge-base-registry"], "utf8"));
    }
  } catch (err) {
    console.error(`devflow-policy: could not read/parse --registry: ${err.message}`);
    return 2;
  }
  const registryDoc = usesMergeBase ? mergeBaseRegistryDoc : branchRegistryDoc;
  const registrySupplied = registryDoc !== undefined;
  let resolved;
  let resolutionOptions;
  // A v3 policy has its gate targets checked during resolution, whether it
  // governs or is the branch copy under another base, so its list is read
  // first. Two v2 documents read it afterwards, as before.
  const v3TaskTargets = isV3Policy(doc) || isV3Policy(mergeBaseDoc)
    ? readTaskTargets(args["task-targets"], args["taskfile-dir"]) : undefined;
  try {
    resolutionOptions = {
      [V3_REPORT]: "cli",
      taskTargets: v3TaskTargets,
      rigor: args.rigor,
      rigorSource: args["rigor-source"],
      strategy: args.strategy,
      strategySource: args["strategy-source"],
      breadth: args.breadth,
      run: args.run,
      profile: args.profile,
      lanes: args.lanes === undefined || args.lanes === "auto" ? args.lanes : Number(args.lanes),
      maxInFlight: args["max-in-flight"] === undefined ? undefined : Number(args["max-in-flight"]),
      maxAgentRuns: args["max-agent-runs"] === undefined ? undefined : Number(args["max-agent-runs"]),
      fullGateRuns: args["full-gate-runs"] === undefined ? undefined : Number(args["full-gate-runs"]),
      maxConcurrentFullGates: args["max-concurrent-full-gates"] === undefined ? undefined : Number(args["max-concurrent-full-gates"]),
      acceptSchemaV3: true,
      finderEvidence,
      registryDoc: branchRegistryDoc,
      mergeBaseRegistryDoc,
      mergeBaseDoc,
      mergeBasePolicyAbsent,
      ...tierInputsFromArgs(args),
      ...v3RigorInputsFromArgs(args),
    };
    resolved = resolvePolicy(doc, resolutionOptions);
  } catch (err) {
    if (err instanceof PolicyError || err instanceof TomlError) {
      console.error(`devflow-policy: ${err.message}`);
      return 1;
    }
    throw err;
  }
  // Candidate diagnostics never affect the governing exit or prompt paths.
  // The v3 candidate has already been checked during resolution.
  let branchCrossValidation = resolved.branch_cross_validation ?? null;
  const v3 = resolved.policy_schema_version === V3_POLICY_SCHEMA_VERSION;
  const checkV2Branch = usesMergeBase && doc && !isV3Policy(doc) && args.registry;
  const taskTargets = v3TaskTargets !== undefined ? v3TaskTargets : readTaskTargets(args["task-targets"], args["taskfile-dir"]);
  if (checkV2Branch) {
    try {
      const candidate = resolveV2WithSources(doc, candidateOptions(doc, mergeBaseDoc, resolutionOptions));
      const issues = crossValidate(candidate, branchRegistryDoc, taskTargets, { registrySupplied: true });
      // The candidate's [finder.*] settings are checked against the candidate
      // registry too, so a branch learns its override is invalid before it
      // lands. Diagnostics only: nothing here reaches the governing
      // finder_models, disclosures, governing inputs or exit status.
      if (registryShapeErrors(branchRegistryDoc).length === 0) {
        issues.push(...resolveFinderModels(candidate, branchRegistryDoc).errors);
      }
      branchCrossValidation = {
        errors: issues.filter((e) => !e.startsWith("indeterminate:")),
        indeterminate: issues.filter((e) => e.startsWith("indeterminate:")),
      };
    } catch (err) {
      if (!(err instanceof PolicyError || err instanceof TomlError)) throw err;
      console.error(`devflow-policy: ${err.message}`);
      return 1;
    }
  }
  if (v3) return cliReportV3(resolved, args, branchCrossValidation);
  // ── per-run finder selection (#796) ──────────────────────────────────────
  // An attributable operator may ask this RUN to use finders the config does
  // not name — a second reviewer family for one risky change, say. What it
  // can never do is take one away: the effective set is the UNION of the
  // configured finders and the requested ones, in that order, so a request
  // that names a subset does not narrow coverage, it just adds nothing.
  // `--select-finder` exists to express "run exactly these" and is honoured
  // to the extent it can be — the configured finders it omits stay in, and
  // the fact that they stayed is DISCLOSED rather than silently applied.
  //
  // Applied before cross-validation on purpose: an added slug the registry
  // does not know, or one whose surface or stage affinity forbids it here,
  // must fail the same way a configured one would.
  // Cross-validate the CONFIGURED policy first, then apply the per-run
  // selection. Confidence finders never consume [breadth].max_agent_runs
  // (specs/dev-flow-v2.md, SKILL.md), so crossValidate does not size their
  // attempts against that envelope — configured and per-run finders resolve
  // identically.
  // An absent branch policy with no requested registry is wholly defined by
  // the built-ins. Keep every other cross-validation check, and do not extend
  // this exception to merge-base governance or an explicitly requested file.
  const registryRequired =
    doc !== null ||
    usesMergeBase ||
    args.registry !== undefined ||
    args["merge-base-registry"] !== undefined;
  const governingInputs = new Set();
  const crossErrors = crossValidate(resolved, registryDoc, taskTargets, { registryRequired, registrySupplied, governingInputs });
  const selectionResult = applyFinderSelection(resolved, args.addFinders ?? [], args.selectFinders ?? []);
  if (selectionResult.error) {
    console.error(`devflow-policy: ${selectionResult.error}`);
    return 2;
  }
  try {
    applyFinderOverrides(resolved, finderOverrides, args["run-id"]);
  } catch (err) {
    if (!(err instanceof PolicyError)) throw err;
    console.error(`devflow-policy: ${err.message}`);
    return 1;
  }
  // Added finders are checked against the registry — existence, surface,
  // and stage affinity — because an added slug the registry does not know
  // is exactly as unrunnable as a configured one.
  crossErrors.push(...validateSelectedFinders(resolved, registryDoc, selectionResult.disclosures ?? [], { registrySupplied, governingInputs }));
  // Per-finder model and effort (harmon-devkit#942), from the governing
  // registry and the governing policy's finder_policy — after the per-run
  // selection, so an added finder is resolved like a configured one. Without
  // a usable registry there is nothing to resolve against: finder_models is
  // omitted and the runners fall back to their script defaults, saying so.
  const finderSettings = resolved.finder_policy?.overrides ?? {};
  const finderWarnings = [];
  if (registrySupplied && registryShapeErrors(registryDoc).length === 0) {
    const finderModels = resolveFinderModels(resolved, registryDoc);
    resolved.finder_models = finderModels.finder_models;
    crossErrors.push(...finderModels.errors);
    finderWarnings.push(...finderModels.warnings);
    resolved.disclosures = [...(resolved.disclosures ?? []), ...finderModels.disclosures];
  } else if (Object.keys(finderSettings).length > 0) {
    crossErrors.push(`indeterminate: ${registrySupplied ? "the registry is malformed" : "no registry was supplied"} — [finder.*] model and effort settings could not be checked`);
  }

  // A derived Tier the governing policy cannot compute is indeterminate, not
  // an error and never a guess (applyTierInputs): it folds into exit 3.
  const indeterminate = [...crossErrors.filter((e) => e.startsWith("indeterminate:")), ...resolved.tier_indeterminate];
  const hardErrors = crossErrors.filter((e) => !e.startsWith("indeterminate:"));
  const warnings = [...resolved.warnings, ...registryTierAliasWarnings(resolved, registryDoc), ...tierAchievabilityWarnings(resolved, registryDoc), ...finderWarnings];

  const { tier_indeterminate: _tierIndeterminate, ...reported } = resolved;
  const output = { ...reported, warnings, cross_validation: { errors: hardErrors, indeterminate }, branch_cross_validation: branchCrossValidation };

  if (governingInputs.size) output.governing_inputs = [...governingInputs];
  if (args.json) {
    console.log(JSON.stringify(output, null, 2));
  } else {
    for (const prompt of governingInputs) console.log(`governing input: ${prompt}`);
    if (resolved.run) console.log(`run: ${resolved.run.name} (source: ${resolved.run.source})`);
    console.log(`rigor: ${resolved.rigor.level} (source: ${resolved.source})`);
    console.log(
      `rounds[${resolved.rounds.policy}]: challenge<=${resolved.rounds.challenge} review<=${resolved.rounds.review} ` +
        `integration<=${resolved.rounds.integration} (+${resolved.rounds.integration_exempt} exempt) ` +
        `remediation<=${resolved.rounds.remediation} ` +
        `min_rounds=${resolved.rounds.min_rounds} wall_clock_min=${resolved.rounds.wall_clock_min} ` +
        `full_gate_runs=${resolved.rounds.full_gate_runs ?? "unbounded"}`,
    );
    if (resolved.breadth) {
      console.log(`breadth[${resolved.breadth.policy}]: max_agent_runs=${resolved.breadth.max_agent_runs} max_parallel_agents=${resolved.breadth.max_parallel_agents} max_in_flight=${resolved.breadth.max_in_flight}`);
    }
    console.log(`spend: ${resolved.spend.status}${resolved.spend.policy ? ` (${resolved.spend.policy})` : ""}`);
    for (const disclosure of resolved.finder_selection ?? []) {
      console.log(
        `finders[${disclosure.stage}]: ${disclosure.effective.join(", ")}` +
          ` (config: ${disclosure.configured.join(", ") || "none"}; requested this run: ${disclosure.requested.join(", ")})` +
          (disclosure.retained_despite_selection.length > 0
            ? ` — config-required and NOT removable: ${disclosure.retained_despite_selection.join(", ")}`
            : ""),
      );
    }
    console.log(
      `gates[${resolved.gates.source}]: round_code=${resolved.gates.round_code} round_docs=${resolved.gates.round_docs} ` +
        `secret_scan=${resolved.gates.secret_scan} pre_pr=${resolved.gates.pre_pr} ` +
        `max_concurrent_full_gates=${resolved.gates.max_concurrent_full_gates ?? "unbounded"}`,
    );
    const integration = resolved.stages.integration;
    console.log(`stage[integration]: finders=[${integration.finders.join(", ")}] review_trigger=${integration.review_trigger}`);
    for (const [stage, entries] of Object.entries(resolved.finder_models ?? {})) {
      for (const entry of entries) console.log(`finder[${stage}] ${formatFinderModel(entry)}`);
    }
    if (resolved.session_defaults) {
      const sd = resolved.session_defaults;
      console.log(
        `session_defaults: dispatch_order=${sd.dispatch_order} refill_freed_slot=${sd.refill_freed_slot} ` +
          `mid_session_additions=${sd.mid_session_additions} ` +
          `on_usage_limit=${sd.on_usage_limit} follow_up_filing=${sd.follow_up_filing} ` +
          `always_ask=[${sd.always_ask.join(", ")}] lane_permission_prompts=${sd.lane_permission_prompts} ` +
          `escalation_channel=${sd.escalation_channel} ` +
          `teardown_after_merge={branches=${sd.teardown_after_merge.branches},worktrees=${sd.teardown_after_merge.worktrees},tabs=${sd.teardown_after_merge.tabs}} ` +
          `run_retro=${sd.run_retro} status_board_cadence_minutes=${sd.status_board_cadence_minutes} status_board_style=${sd.status_board_style}`,
      );
    }
    const implementer = resolved.roles.implementer;
    console.log(
      `implementer tier: ${implementer.tier} (source: ${implementer.source}; profile: ${implementer.profile_tier})` +
        `${resolved.issue_tier.status !== "absent" ? ` · issue tier: ${resolved.issue_tier.status}${resolved.issue_tier.tier ? ` ${resolved.issue_tier.tier}` : ""}` : ""}` +
        `${resolved.pin.status !== "absent" ? ` · pin: ${resolved.pin.status}` : ""}`,
    );
    const finderOverrides = resolved.finder_overrides?.finders ?? [];
    if (resolved.disclosures.length > 0 || finderOverrides.length > 0) {
      console.log("disclosures (for the PR body):");
      for (const d of resolved.disclosures) {
        if (d.kind === "session limit") { console.log(`  - ${d.detail}`); continue; }
        console.log(
          d.code === "gate-budget-override"
            ? `  - gate ${d.setting} ${d.value} overrides policy baseline ${d.baseline} (source ${d.source})`
            : d.code === "role-tier-floor"
              ? `  - ${d.role} tier ${d.tier} is below the implementer's ${d.implementer_tier} (${d.implementer_source})`
              : d.code === "off-profile-finder-model"
                ? `  - ${d.stage} finder ${d.finder} model ${d.model} (${d.tier}) is off-profile (${d.role} tier ${d.role_tier}; source ${d.source})`
                : d.code === "finder-effort-ignored"
                  ? `  - ${d.stage} finder ${d.finder} effort ${d.effort} ignored: ${d.reason} (source ${d.source})`
                  : `  - ${d.role} tier ${d.tier} is off-profile (profile ${d.profile_tier}; source ${d.source})`,
        );
      }
      for (const entry of finderOverrides) {
        const baseline = resolved.finder_repository.find((finder) => finder.id === entry.id);
        const changes = Object.fromEntries(Object.entries(entry).filter(
          ([key, value]) => key !== "id" && !isDeepStrictEqual(baseline?.[key], value),
        ));
        console.log(`  - finder ${entry.id} per-PR override: changed fields=${JSON.stringify(changes)}; instruction_sha256=${resolved.finder_overrides.instruction_sha256}`);
      }
    }
    if (warnings.length > 0) {
      console.log("warnings:");
      for (const w of warnings) console.log(`  - [${w.code}] ${w.message}`);
    }
    if (hardErrors.length > 0) {
      console.log("cross-validation errors:");
      for (const e of hardErrors) console.log(`  - ${e}`);
    }
    if (indeterminate.length > 0) {
      console.log("cross-validation indeterminate:");
      for (const e of indeterminate) console.log(`  - ${e}`);
    }
    printBranchValidation(branchCrossValidation);
  }

  if (hardErrors.length > 0) return 1;
  if (indeterminate.length > 0) return 3;
  return 0;
}

// The self-modification boundary protects the READER itself, not only the
// TOML/JSON data it reads: a change touching devflow-policy.mjs, .devflow.toml,
// or agent-registry.json must resolve under the merge-base copy of ALL
// three, because a branch could otherwise lower its own gate by editing the
// resolution CODE instead of the config data (the identical concern the
// merge-base rule already applies to .devflow.toml/agent-registry.json —
// see AGENTS.md's "Self-modified policy is read from the merge base"). This
// is the one thing running this SAME (possibly branch-modified) file cannot
// prove about itself, so `--closure <dir>` re-execs the TRUSTED copy inside
// `<dir>` — materialized outside the worktree by the caller (e.g.
// `git show <merge-base>:<reader path>`, the same closure that supplies the
// merge-base .devflow.toml/agent-registry.json) — before this file's own
// (possibly untrusted) code has done anything else with the arguments.
// Checked first, ahead of every other line of main().
//
// The reader's path inside that closure is PROBED rather than fixed, because
// it is not the same in every tree this runs against (harmon-devkit#974):
// this reader is a vendored skill asset now, it was a repository-root
// `scripts/` script before, and a consumer's flattened `.claude/skills/` tree
// puts it somewhere else again. A merge base that predates the relocation
// still carries it at `scripts/devflow-policy.mjs`, so that layout stays in
// the list; dropping it would turn every in-flight branch's self-modification
// check into a hard refusal. Order is fixed and first-existing wins, so the
// resolution is deterministic. Every candidate lives inside the SAME
// caller-materialized closure directory and is therefore equally trusted —
// the probe widens where the trusted copy may sit, never whose copy counts.
// Where the trusted reader may sit inside a `--closure` directory, most
// specific first. `assets/` alone covers a closure materialized as just the
// package's asset directory; the two skill layouts cover a whole-tree export
// of harmon-devkit's source and of a consumer's vendored tree; `scripts/` is
// the pre-#974 layout, retained for a merge base that predates the move.
const CLOSURE_READER_PATHS = [
  ["devflow-policy.mjs"],
  ["assets", "devflow-policy.mjs"],
  ["ai", "skills", "universal", "dev-flow-support", "assets", "devflow-policy.mjs"],
  [".claude", "skills", "dev-flow-support", "assets", "devflow-policy.mjs"],
  [".agents", "skills", "dev-flow-support", "assets", "devflow-policy.mjs"],
  ["scripts", "devflow-policy.mjs"],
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

function tryDelegateToClosure(argv) {
  const idx = argv.indexOf("--closure");
  if (idx === -1) return null;
  const closureDir = argv[idx + 1];
  if (!closureDir) {
    console.error("devflow-policy: --closure requires a directory argument");
    return 1;
  }
  let trustedScript;
  try {
    trustedScript = probeClosure(closureDir, CLOSURE_READER_PATHS);
  } catch (err) {
    console.error(`devflow-policy: ${err.message}`);
    return 1;
  }
  if (!trustedScript) {
    // A merge base that predates this reader's own existence (this change
    // may be the one introducing it) has no trusted copy to delegate to at
    // all — refuse outright rather than falling through to the untrusted
    // branch copy, which is exactly the gate a missing merge-base reader
    // would otherwise let a self-modifying branch bypass. Name every path
    // that was probed: "no reader here" is only actionable if the caller can
    // see which layouts were looked for.
    console.error(
      `devflow-policy: --closure directory has no devflow-policy.mjs (${closureDir}) — probed ${CLOSURE_READER_PATHS.map((rel) => rel.join("/")).join(", ")}; the reader must land on the merge base before a self-referential check can run; never falling back to the branch copy`,
    );
    return 1;
  }
  const passthrough = [...argv.slice(0, idx), ...argv.slice(idx + 2)];
  // A merge-base reader predating named run profiles would silently drop an
  // explicit profile selection and resolve labels/defaults instead. Keep the
  // self-modification boundary fail-closed with a capability marker unique
  // to this feature.
  const wantsRun = passthrough.some((a) => a === "--run" || a.startsWith("--run="));
  if (wantsRun) {
    let trustedSource = "";
    try {
      trustedSource = readFileSync(trustedScript, "utf8");
    } catch (err) {
      console.error(`devflow-policy: could not read the --closure reader to check named run support: ${err.message}`);
      return 1;
    }
    if (!trustedSource.includes("devflow-run-profiles-v1")) {
      console.error(
        `devflow-policy: the --closure reader (${trustedScript}) predates named run profiles and would silently drop --run — refusing`,
      );
      return 1;
    }
  }
  // A per-run finder selection may NOT cross into a reader that predates it.
  // The merge-base copy is deliberately the one that decides a self-modifying
  // change, and one written before --add-finder/--select-finder existed
  // ignores them: the run would resolve to the configured finders alone, exit
  // 0, and disclose nothing — an explicitly requested review slot silently
  // gone, which is the one outcome per-run selection may never produce.
  // Refuse, exactly as a missing merge-base reader is refused above; a
  // narrower reader is no more trustworthy than an absent one.
  const wantsSelection = passthrough.some(
    (a) => a === "--add-finder" || a === "--select-finder" || a.startsWith("--add-finder=") || a.startsWith("--select-finder="),
  );
  if (wantsSelection) {
    let trustedSource = "";
    try {
      trustedSource = readFileSync(trustedScript, "utf8");
    } catch (err) {
      console.error(`devflow-policy: could not read the --closure reader to check its flag support: ${err.message}`);
      return 1;
    }
    if (!trustedSource.includes("--add-finder") || !trustedSource.includes("--select-finder")) {
      console.error(
        `devflow-policy: the --closure reader (${trustedScript}) predates --add-finder/--select-finder and would silently drop the requested finder(s) — refusing rather than resolving a narrower set with no disclosure`,
      );
      return 1;
    }
  }
  if (passthrough.some((arg) => arg === "--finder-overrides" || arg.startsWith("--finder-overrides="))) {
    try {
      if (!readFileSync(trustedScript, "utf8").includes('"finder-overrides"')) {
        console.error("devflow-policy: the --closure reader predates --finder-overrides; refusing to drop an operator instruction");
        return 1;
      }
    } catch (err) {
      console.error(`devflow-policy: could not inspect --closure finder override support: ${err.message}`);
      return 1;
    }
  }
  // The same hazard for the tier inputs (harmon-devkit#1248): a merge-base
  // reader written before them ignores --pinned-tier/--risk/... and would
  // resolve a pinned or classified issue as unclassified, exit 0, with no
  // disclosure. Refuse rather than drop them.
  const tierFlags = [...TIER_VALUE_OPTIONS, ...TIER_BOOLEAN_OPTIONS];
  const wantsTierInputs = passthrough.some((a) => tierFlags.some((flag) => a === `--${flag}` || a.startsWith(`--${flag}=`)));
  if (wantsTierInputs) {
    let trustedSource = "";
    try {
      trustedSource = readFileSync(trustedScript, "utf8");
    } catch (err) {
      console.error(`devflow-policy: could not read the --closure reader to check its flag support: ${err.message}`);
      return 1;
    }
    if (!trustedSource.includes("pinned-tier") || !trustedSource.includes("tier-labels")) {
      console.error(
        `devflow-policy: the --closure reader (${trustedScript}) predates the tier inputs (--pinned-tier, --tier-labels, --risk/--complexity, ...) and would silently drop them — refusing rather than resolving the issue as unclassified with no disclosure`,
      );
      return 1;
    }
  }
  // Check the closure reader's v3 options and its separate support for --max-agent-runs.
  const wantsV3Options = passthrough.some((a) => V3_OPTIONS.some((flag) => a === `--${flag}` || a.startsWith(`--${flag}=`)));
  if (wantsV3Options) {
    let trustedSource = "";
    try {
      trustedSource = readFileSync(trustedScript, "utf8");
    } catch (err) {
      console.error(`devflow-policy: could not read the --closure reader to check its flag support: ${err.message}`);
      return 1;
    }
    if (passthrough.some((a) => /^--max-agent-runs(?:=|$)/.test(a)) && !trustedSource.includes("devflow-session-limits-v1")) {
      console.error(`devflow-policy: the --closure reader (${trustedScript}) predates --max-agent-runs — refusing`);
      return 1;
    }
    if (!trustedSource.includes("devflow-schema-v3-scopes-v1")) {
      console.error(
        `devflow-policy: the --closure reader (${trustedScript}) predates --profile/--lanes/--max-in-flight and would drop them — refusing`,
      );
      return 1;
    }
  }
  // The same hazard for the v3 rigor inputs (harmon-devkit#2262): a reader
  // that predates them would drop the start Risk and resolve a lowered Risk
  // as the governing one, the decrease this input exists to catch.
  const wantsV3RigorOptions = passthrough.some((a) => V3_RIGOR_OPTIONS.some((flag) => a === `--${flag}` || a.startsWith(`--${flag}=`)));
  if (wantsV3RigorOptions) {
    let trustedSource = "";
    try {
      trustedSource = readFileSync(trustedScript, "utf8");
    } catch (err) {
      console.error(`devflow-policy: could not read the --closure reader to check its flag support: ${err.message}`);
      return 1;
    }
    if (!trustedSource.includes("devflow-rigor-by-risk-v1")) {
      console.error(
        `devflow-policy: the --closure reader (${trustedScript}) predates --orchestration-rigor/--risk-at-start/--risk-decrease-confirmed and would drop them — refusing`,
      );
      return 1;
    }
  }
  if (passthrough.some((a) => a === "--finder-evidence" || a.startsWith("--finder-evidence="))) {
    try {
      if (!readFileSync(trustedScript, "utf8").includes("devflow-finder-evidence-v1")) {
        console.error(`devflow-policy: the --closure reader (${trustedScript}) predates --finder-evidence — refusing`);
        return 1;
      }
    } catch (err) {
      console.error(`devflow-policy: could not inspect --closure finder evidence support: ${err.message}`);
      return 1;
    }
  }
  // The same hazard for the explicit absent merge-base policy: a reader
  // written before it (one that accepts any flag) would ignore
  // --merge-base-policy-absent and let the branch's own policy govern, the
  // one outcome the flag exists to prevent. Refuse rather than drop it.
  const wantsGateBudgetOptions = passthrough.some((a) => GATE_BUDGET_OPTIONS.some((flag) => a === `--${flag}` || a.startsWith(`--${flag}=`)));
  if (wantsGateBudgetOptions) {
    try {
      if (!readFileSync(trustedScript, "utf8").includes(GATE_BUDGET_CAPABILITY_MARKER)) {
        console.error(
          `devflow-policy: the --closure reader (${trustedScript}) predates --full-gate-runs/--max-concurrent-full-gates — refusing`,
        );
        return 1;
      }
    } catch (err) {
      console.error(`devflow-policy: could not inspect --closure gate-budget support: ${err.message}`);
      return 1;
    }
  }
  const wantsAbsentBase = passthrough.some((a) => a === "--merge-base-policy-absent" || a.startsWith("--merge-base-policy-absent="));
  if (wantsAbsentBase) {
    let trustedSource = "";
    try {
      trustedSource = readFileSync(trustedScript, "utf8");
    } catch (err) {
      console.error(`devflow-policy: could not read the --closure reader to check its flag support: ${err.message}`);
      return 1;
    }
    if (!trustedSource.includes("merge-base-policy-absent")) {
      console.error(
        `devflow-policy: the --closure reader (${trustedScript}) predates --merge-base-policy-absent and would silently drop it, letting the branch policy govern — refusing`,
      );
      return 1;
    }
  }
  const result = spawnSync(process.execPath, [trustedScript, ...passthrough], { stdio: "inherit" });
  if (result.error) {
    console.error(`devflow-policy: could not exec the --closure reader: ${result.error.message}`);
    return 1;
  }
  return result.status === null ? 1 : result.status;
}

// mergeBaseUsageError ARGV — the merge-base argument checks, on the raw argv
// so main() runs them BEFORE --closure delegation: an older closure would skip
// them, and an empty --merge-base-policy would then let the branch policy
// govern (harmon-devkit#1345, review round 1). Pure argument checks: they need
// nothing from the closure. Same order and messages as before the move. An
// equals spelling of either option is refused here too (integration cycle 1):
// `--merge-base-policy=` carries an empty value past the separate-word check.
function mergeBaseUsageError(argv) {
  const equalsForm = argv.find((a) => a.startsWith("--merge-base-policy=") || a.startsWith("--merge-base-policy-absent="));
  if (equalsForm !== undefined) {
    return `"${equalsForm.slice(0, equalsForm.indexOf("=") + 1)}…" is not accepted — pass --merge-base-policy <file> or a bare --merge-base-policy-absent`;
  }
  const given = argv.some((a) => a === "--merge-base-policy" || a.startsWith("--merge-base-policy="));
  const absent = argv.some((a) => a === "--merge-base-policy-absent" || a.startsWith("--merge-base-policy-absent="));
  if (given && absent) return "--merge-base-policy-absent cannot be combined with --merge-base-policy";
  if (argv.some((a, i) => a === "--merge-base-policy" && argv[i + 1] === "")) {
    return "--merge-base-policy must be a non-empty file path";
  }
  return null;
}

function main() {
  const argv = process.argv.slice(2);
  const mergeBaseError = mergeBaseUsageError(argv);
  if (mergeBaseError) {
    console.error(`devflow-policy: ${mergeBaseError}`);
    return 2;
  }
  const delegated = tryDelegateToClosure(argv);
  if (delegated !== null) return delegated;

  const cmd = argv[0];
  // --add-finder / --select-finder are REPEATABLE, and parseArgs keeps only
  // the last value for a repeated key. Lifting them out before it runs is
  // what lets a run name several finders without silently dropping all but
  // the last — a dropped finder is reduced coverage, which is the one thing
  // per-run selection may never cause.
  const usage =
    "usage: devflow-policy.mjs <detect|resolve> --policy <file> [--registry <file>] [--run <name> | --breadth <name>] [--rigor <level> [--rigor-source operator|label]] [--strategy <name> [--strategy-source operator|label]]\n" +
    "       [--add-finder <stage>:<slug>]... [--select-finder <stage>:<slug>]...\n" +
    "       [--finder-overrides <recorded-operator-instruction.json> --run-id <run-id>]\n" +
    "       [--tier-overrides role=tier,...] [--tier-labels role=tier,...]\n" +
    "       [--risk <risk>] [--complexity <complexity>] [--stored-tier <tier>]\n" +
    "       [--pinned-tier <tier> [--pin-marker-trusted] [--pin-value-trusted]]\n" +
    "       [--lanes <n>] [--max-in-flight <n>] [--max-agent-runs <n>]  (v2, v3 and the built-in fallback)\n" +
    "       [--profile <name>] [--lanes auto] [--orchestration-rigor <level>]\n" +
    "       [--risk-at-start <risk|none> [--risk-at-start-actor <login>] [--risk-at-start-trusted] [--risk-accepted <risk>]]\n" +
    "       [--risk-decrease-confirmed <risk|none>] [--finder-evidence <file.json>]  (schema v3 only) [--json]";
  if (!Object.hasOwn(COMMAND_OPTIONS, cmd ?? "")) {
    console.error(usage);
    return 2;
  }
  const addFinders = extractRepeatable(argv.slice(1), "--add-finder");
  const selectFinders = extractRepeatable(addFinders.rest, "--select-finder");
  let args;
  try {
    if (cmd !== "resolve" && (addFinders.values.length > 0 || selectFinders.values.length > 0)) {
      throw new PolicyError(`--add-finder/--select-finder apply to resolve, not ${cmd}`);
    }
    args = parseArgs(selectFinders.rest, COMMAND_OPTIONS[cmd]);
    // Validate the tier inputs' own syntax up front, so a malformed one is a
    // usage error (exit 2) rather than a policy refusal (exit 1).
    if (cmd === "resolve") {
      tierInputsFromArgs(args);
      v3RigorInputsFromArgs(args);
      // A legacy option with no value parses as `true`; for --task-targets that,
      // and an explicit empty path, must be a usage error before any read, not
      // an indeterminate result or a silent fall-back to --taskfile-dir.
      if (args["task-targets"] === true || args["task-targets"] === "") {
        throw new PolicyError("option --task-targets requires a file path");
      }
      const count = (value) => /^[1-9][0-9]*$/.test(value) && Number.isSafeInteger(Number(value));
      if (args.lanes !== undefined && args.lanes !== "auto" && !count(args.lanes)) {
        throw new PolicyError('option --lanes must be "auto" or an integer >= 1');
      }
      for (const flag of ["max-in-flight", "max-agent-runs"]) {
        if (args[flag] !== undefined && !count(args[flag])) throw new PolicyError(`option --${flag} must be an integer >= 1`);
      }
      if (args["full-gate-runs"] !== undefined) {
        const parsed = count(args["full-gate-runs"]) ? Number(args["full-gate-runs"]) : NaN;
        requireBoundedPositiveInt(parsed, FULL_GATE_RUNS_MIN, FULL_GATE_RUNS_MAX, "full_gate_runs", "option --full-gate-runs");
      }
      if (args["max-concurrent-full-gates"] !== undefined) {
        const parsed = count(args["max-concurrent-full-gates"]) ? Number(args["max-concurrent-full-gates"]) : NaN;
        requireBoundedPositiveInt(
          parsed,
          MAX_CONCURRENT_FULL_GATES_MIN,
          MAX_CONCURRENT_FULL_GATES_MAX,
          "max_concurrent_full_gates",
          "option --max-concurrent-full-gates",
        );
      }
    }
  } catch (err) {
    if (err instanceof PolicyError) {
      console.error(`devflow-policy: ${err.message}`);
      return 2;
    }
    throw err;
  }
  args.addFinders = addFinders.values;
  args.selectFinders = selectFinders.values;
  return cmd === "detect" ? cliDetect(args) : cliResolve(args);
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
  process.exitCode = main();
}
