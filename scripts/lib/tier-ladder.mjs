// tier-ladder.mjs — the model-tier ladder, stated once for the scripts that
// ship without the policy reader: classification-reconcile.mjs,
// lib/registry-roles.mjs and validate-agent-registry.mjs import it, and none
// of them restates the rungs. harmon-init's own reader
// (scripts/devflow-policy.mjs) keeps its own copy because it must run as a
// single materialized file; test-devflow-config.sh fails when the two
// disagree.
//
// The ladder is vocabulary, not policy (specs/dev-flow-v2.md § Configuration):
// micro → economy → standard → frontier → apex. The bottom rung was renamed
// from `local` to `micro` (ADR 2026-12-20): it names a capability, the
// smallest qualified model, hosted or self-hosted; where a model runs is a
// harness fact. `local` is a deprecated ALIAS for a transition window: a
// policy's declared tier_order names the bottom rung, and the other spelling,
// wherever it appears, is an alias for that rung. Removing the alias is
// tracked by evanharmon1/harmon-init#2299.

export const BOTTOM_TIER = 'micro'
export const BOTTOM_TIER_ALIAS = 'local' // deprecated alias; removal: evanharmon1/harmon-init#2299
export const TIER_ORDER = Object.freeze([BOTTOM_TIER, 'economy', 'standard', 'frontier', 'apex'])
// The previous ladder, still accepted as a policy's declared tier_order.
export const LEGACY_TIER_ORDER = Object.freeze([BOTTOM_TIER_ALIAS, ...TIER_ORDER.slice(1)])
export const BOTTOM_TIER_SPELLINGS = Object.freeze([BOTTOM_TIER, BOTTOM_TIER_ALIAS])
// Every value a tier label or a registry model tier may carry: the five rungs
// plus the deprecated bottom-rung spelling.
export const TIER_VALUES = Object.freeze([...TIER_ORDER, BOTTOM_TIER_ALIAS])

const sameLadder = (a, b) =>
  Array.isArray(a) && a.length === b.length && a.every((v, i) => v === b[i])

/** True for exactly the canonical ladder and the previous one. */
export function isAcceptedTierOrder(order) {
  return sameLadder(order, TIER_ORDER) || sameLadder(order, LEGACY_TIER_ORDER)
}

/** The bottom-rung spelling `ladder` does NOT declare, or null. */
export function tierAliasOf(ladder) {
  const bottom = Array.isArray(ladder) ? ladder[0] : undefined
  if (bottom === BOTTOM_TIER) return BOTTOM_TIER_ALIAS
  if (bottom === BOTTOM_TIER_ALIAS) return BOTTOM_TIER
  return null
}

/**
 * A tier value in the spelling `ladder` declares (default: the canonical
 * ladder): the other bottom-rung spelling becomes the ladder's bottom rung,
 * and every other value is returned unchanged.
 */
export function canonicalTier(value, ladder = TIER_ORDER) {
  const alias = tierAliasOf(ladder)
  return alias !== null && value === alias ? ladder[0] : value
}

/** Two tier values name the same rung: equal, or the two bottom spellings. */
export function sameTier(a, b) {
  return a === b || (BOTTOM_TIER_SPELLINGS.includes(a) && BOTTOM_TIER_SPELLINGS.includes(b))
}
