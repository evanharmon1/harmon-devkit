#!/usr/bin/env node
// dev-flow-stats.mjs — Dev flow v2 evidence harvesting, the closed-
// cohort unattended-success metric, per-run trajectory rendering, and
// convergence-policy replay (specs/dev-flow-v2.md § Evidence / § Success
// metric, openspec/changes/dev-flow-v2/specs/evidence/spec.md, issue #663).
//
// Evidence is read back from GitHub issue/PR comments via `gh api` (never
// written — posting is #638/#639's job). The marker/digest grammar this
// reads is documented in ai/schemas/README.md "Evidence marker and digest
// grammar" — read that first if this file is confusing on its own.
//
// Trust model: current `dev-flow-v2-evidence` markers count when their
// immutable GitHub actor id is in the caller's configured
// --trusted-actor-id set at read time. Legacy run-record/evidence comments
// additionally require membership in agent-registry.json's historical
// `trusted_orchestrator_actor_ids` allowlist at the registry revision in
// effect when the comment was written (issue #741; evaluated per write,
// fail closed — see createRegistryTrustResolver below). Legacy evidence
// comments further narrow to the run record's own author. Nothing inside a
// payload is ever trusted to name its own author — see "Trust" below.

import { spawnSync } from "node:child_process";
import { itemRepository, repository, requireId, Refusal, UsageError } from "../../dev-flow-support/assets/run-record.mjs";
import { authorizedCeiling } from "../../dev-flow-support/assets/lib/cap-authorizations.mjs";
import { isAutomaticCapture } from "../../dev-flow-support/assets/lib/integrator-review-authority.mjs";
import { createHash } from "node:crypto";
import { copyFileSync, existsSync, mkdtempSync, mkdirSync, opendirSync, readdirSync, rmSync, writeFileSync, readFileSync, realpathSync, statSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const MAX_SYNC_BUFFER_BYTES = 64 * 1024 * 1024;
// The schema validator and the exit engine are assets of the sibling
// dev-flow-support PACKAGE, not of this skill (harmon-devkit#974). Resolved
// two levels up from this file, which is the same hop in harmon-devkit's
// source tree and in a consumer's flattened .claude/skills/ tree, because
// categories are flattened on vendor.
const SUPPORT_DIR = path.join(path.dirname(fileURLToPath(import.meta.url)), "..", "..", "dev-flow-support", "assets");
const EXIT_VALIDATOR = path.join(SUPPORT_DIR, "validate-result-schemas.mjs");

// ---------------------------------------------------------------------------
// gh api wrapper
// ---------------------------------------------------------------------------

class GhError extends Error {}

// Resolved via $PATH (never an absolute path) so a test's stub directory,
// prepended to PATH ahead of the real gh, transparently shadows it — the
// same shim pattern scripts/test-claim-transaction.sh already establishes.
function ghApiPaginated(endpoint, project = null) {
  // gh 2.89+ / 2.98+ rejects `--slurp` combined with `--jq` or `--template`
  // ("cannot use `--slurp` with `--jq` or `--template`"). Keep `--paginate
  // --slurp` and apply any per-item projection in Node after flattening.
  const argv = ["api", "--paginate", "--slurp", endpoint];
  const result = spawnSync("gh", argv, { encoding: "utf8", maxBuffer: MAX_SYNC_BUFFER_BYTES });
  if (result.error) throw new GhError(`gh api ${endpoint} failed to execute: ${result.error.message}`);
  if (result.status !== 0) throw new GhError(`gh api ${endpoint} exited ${result.status}: ${(result.stderr || "").trim()}`);
  let pages;
  try {
    pages = JSON.parse(result.stdout);
  } catch (err) {
    throw new GhError(`gh api ${endpoint} returned malformed JSON: ${err.message}`);
  }
  // --paginate --slurp yields one array per page; flatten.
  const items = pages.flat();
  if (typeof project === "function") return items.map(project);
  if (project !== null) {
    throw new GhError(`gh api ${endpoint}: unsupported ghApiPaginated projection: ${String(project)}`);
  }
  return items;
}

function ghApiOne(endpoint) {
  const result = spawnSync("gh", ["api", endpoint], { encoding: "utf8", maxBuffer: MAX_SYNC_BUFFER_BYTES });
  if (result.error) throw new GhError(`gh api ${endpoint} failed to execute: ${result.error.message}`);
  if (result.status !== 0) throw new GhError(`gh api ${endpoint} exited ${result.status}: ${(result.stderr || "").trim()}`);
  try {
    return JSON.parse(result.stdout);
  } catch (err) {
    throw new GhError(`gh api ${endpoint} returned malformed JSON: ${err.message}`);
  }
}

// A field a pusher fully controls (committer/author date) cannot prove
// when a commit became visible on GitHub — a cherry-pick can carry any
// date its author chooses. `Commit.pushedDate` (an earlier version of
// this fix) turned out not to be a working substitute — verified directly
// against six real commits spanning two weeks in this repo, every one
// null, so it is not an occasional gap here but a value this repo's
// commits never carry. first_seen(sha) instead uses whichever of two
// REST endpoints actually returns real, server-recorded data for a given
// commit: the merging PR's own `merged_at` for a commit already on the
// default branch (direct pushes to main are ruleset-blocked, so a commit
// there has exactly one merging PR), or the earliest check-suite's
// `created_at` for a commit not yet merged — both independently verified
// against this branch's own history before use. review round 4 of #663,
// maintainer-directed (twice-revised) fix for the two P1s deferred at
// review's own cap. Resolves to null (indeterminate) when neither source
// has data — every caller treats that as indeterminate, never a silent
// "not yet visible".
function firstSeen(repo, sha) {
  const prs = ghApiPaginated(`repos/${repo}/commits/${sha}/pulls`);
  const merged = prs.find((pr) => pr.merged_at);
  const suites = ghApiPaginated(`repos/${repo}/commits/${sha}/check-suites`);
  // The check-suites endpoint wraps its array in a `check_suites` object
  // per page rather than returning a bare array — ghApiPaginated's
  // --slurp flattening only flattens the page array itself, not this
  // endpoint's own nested field.
  const flatSuites = suites.flatMap((page) => (Array.isArray(page.check_suites) ? page.check_suites : []));
  const timestamps = flatSuites.map((s) => Date.parse(s.created_at)).filter((t) => Number.isFinite(t));
  // Take the EARLIEST of every available signal, never merged_at alone —
  // shepherd round 1, Codex-confirmed (P2): a commit's check-suites can run
  // (and be visible) well before its PR merges, so preferring merged_at
  // unconditionally let the SAME immutable --as-of cutoff flip a commit
  // from visible to not-visible depending on whether the query ran before
  // or after the eventual merge, defeating the exact reproducibility
  // first_seen exists to guarantee.
  if (merged) timestamps.push(Date.parse(merged.merged_at));
  if (timestamps.length > 0) return new Date(Math.min(...timestamps)).toISOString();
  return null;
}

const defaultBranchCache = new Map();

// shepherd round 2, Codex-confirmed (P2): sha=main was hardcoded — a
// target repo whose default branch is not literally "main" would search
// the wrong (or a nonexistent) ref, hit the catch below, and silently
// fall back to full CLI trust. The CLI is explicitly repository-generic
// (--repo <owner/repo>, any repo), so this resolves and caches the real
// default branch instead of assuming.
function resolveDefaultBranch(repo) {
  if (!defaultBranchCache.has(repo)) {
    defaultBranchCache.set(repo, ghApiOne(`repos/${repo}`).default_branch);
  }
  return defaultBranchCache.get(repo);
}

// "When did this commit land on the default branch" — narrower than
// firstSeen(sha)'s "when did this commit first become visible anywhere in
// the repo". shepherd round 2, Codex-confirmed (P1): reusing firstSeen's
// MIN-of-(merged_at, any check-suite) for registry-revision selection was
// wrong — a registry commit's check suite can run on its OWN feature
// branch, before it ever merges, and that pre-merge time is not when the
// revision actually took effect on the default branch. Every commit
// reachable via the default-branch path listing (resolveRegistryTrustedActorIds's
// own commits?path=...&sha=<default> call) has exactly one merging PR
// (direct pushes to the default branch are ruleset-blocked), so merged_at
// alone is always available here and is the only correct signal — no
// check-suite fallback, unlike firstSeen.
// Only a PR whose BASE is the default branch lands a commit there —
// challenge round 1 of #741, confirmed (P1): `commits/{sha}/pulls` lists
// every PR containing the commit, and a commit first merged into a
// staging/release branch and later carried to the default branch by a
// second PR has two merged PRs, the staging one earlier. Taking "any merged
// PR" would backdate the revision to the staging merge and authenticate
// writes made before it reached the default branch (or apply a removal
// prematurely). The base is compared against the resolved default branch
// (never a hardcoded name — see resolveDefaultBranch) and against this
// repo, since a fork's PR into its own default branch is not a landing
// here either. Among qualifying PRs the EARLIEST merge is the landing
// time; a commit with none is unresolvable (null), which voids the whole
// history — see resolveRegistryRevisionHistory.
function defaultBranchLandedAt(repo, sha) {
  const defaultBranch = resolveDefaultBranch(repo);
  const prs = ghApiPaginated(`repos/${repo}/commits/${sha}/pulls`);
  const landings = prs
    .filter((pr) => pr && pr.merged_at && pr.base && pr.base.ref === defaultBranch)
    .filter((pr) => !pr.base.repo || !pr.base.repo.full_name || pr.base.repo.full_name.toLowerCase() === repo.toLowerCase())
    .map((pr) => Date.parse(pr.merged_at))
    .filter((t) => Number.isFinite(t));
  if (landings.length === 0) return null;
  return new Date(Math.min(...landings)).toISOString();
}

// The registry's trusted-orchestrator allowlist (issue #741, the field
// `trusted_orchestrator_actor_ids` in agent-registry.json) is the ROOT of
// trust for run records and evidence comments, evaluated per write against
// the revision of that file in effect at the write's own server-side time
// — never the file's current content, which a later edit could otherwise
// retroactively (re)grant or revoke. specs/dev-flow-v2.md § Evidence and
// the evidence delta spec: authority "derives solely from configured
// trusted-orchestrator actor IDs ... declared in agent-registry.json", and
// "until a repository configures that list, a run record has no authority
// to validate against and its evidence is reported unauthenticated rather
// than silently accepted on an unproven identity."
//
// So this is FAIL-CLOSED, in every direction (maintainer ruling on #741,
// 2026-09-03: an unresolvable governing revision "is indeterminate (fail
// closed)"): no registry revision landed by the write's time, an
// unresolvable revision history, an unreadable file, a revision whose
// allowlist is absent, empty, or malformed — each yields `indeterminate`
// with a reason, and the caller reports the run indeterminate rather than
// falling back to any other source. The --trusted-actor-id /
// --trusted-actors-file set requireTrustedActorIds establishes is the
// OPERATOR'S SELECTION among the registry's trusted orchestrators (which
// of them this harvest is about); it can only ever NARROW the registry's
// set, never widen it, so the registry stays the sole root the specs
// require. (#751 first shipped this mechanism as an additive narrowing
// layer that fell back to CLI-only trust while the field did not exist at
// any commit; that fallback is gone now that the field ships.)
//
// "Revision in effect" is selected by defaultBranchLandedAt(sha) — its own
// merged_at, never a committer/author date (the same spoofable-by-cherry-
// pick field review round 4 of #663 already closed once for post-ready-fix
// detection above) and never firstSeen's broader "visible anywhere"
// signal (shepherd round 2 of #751, Codex-confirmed — see
// defaultBranchLandedAt's own comment) — so a hostile or merely pre-merge-
// visible revision cannot be backdated into looking like it predates the
// write it is meant to govern. Among commits whose landing time is on or
// before atIso, the one with the LATEST landing time wins (the newest
// registry state actually in effect on the default branch by that moment).
//
// The full per-repo revision history (every agent-registry.json-touching
// commit reachable from the default branch, each with its own landed-at
// time) is resolved and cached ONCE per repo, not once per (issue,
// timestamp) pair — shepherd round 4 of #751, Codex-confirmed (P2): a
// --repo scan of R runs against C registry revisions previously re-walked
// the full commit list AND re-issued a commits/{sha}/pulls request per
// revision on EVERY call, roughly 2×R×C synchronous API calls; a moderate
// history could exhaust GitHub's rate limit before ordinary issue
// harvesting even finished. History resolution is now O(C) once; every
// subsequent atIso lookup is an O(C) in-memory scan.
//
// A commit with no merging PR (defaultBranchLandedAt returns null) is only
// possible when the target --repo permits direct pushes to its default
// branch — this repo's own ruleset blocks that (see defaultBranchLandedAt's
// comment), but the CLI is explicitly repository-generic, so a permissive
// target repo cannot be assumed away — shepherd round 4 of #751,
// Codex-confirmed (P1). The unresolvable commit's OWN committer/author
// date is deliberately never used as a fallback: this file's firstSeen
// already established that a pusher-controlled date cannot prove when a
// commit became visible (see firstSeen's own comment) and a cherry-picked
// commit can carry any date its author chooses. Silently SKIPPING the
// unresolvable commit instead (continuing the scan past it) is worse than
// either: a newer revision that happens to be a direct push could be
// silently invisible forever, so the scan would keep selecting a stale,
// resolvable, older revision as if it were current — confidently wrong
// rather than admittedly unknown. So: any unresolvable commit voids the
// WHOLE repo's history (cached as null, same as an API failure), and a
// void history is indeterminate for every write in that repo.
const registryRevisionHistoryCache = new Map();

function resolveRegistryRevisionHistory(repo) {
  if (registryRevisionHistoryCache.has(repo)) return registryRevisionHistoryCache.get(repo);
  let history;
  // The snapshot boundary is the moment the commit list is REQUESTED, not
  // when the per-commit landing lookups finish — shepherd round 2 of #741,
  // Codex-confirmed (P2): a revision landing during those lookups is
  // absent from this snapshot, so a write between the two instants must
  // trigger the refresh below rather than being judged older than a
  // boundary the snapshot's contents do not actually reflect.
  const resolvedAtEpoch = Date.now();
  try {
    const defaultBranch = resolveDefaultBranch(repo);
    const commits = ghApiPaginated(`repos/${repo}/commits?path=agent-registry.json&sha=${defaultBranch}`);
    const resolved = [];
    // The listing is the default branch's own history, newest first. An
    // unresolvable commit (no merging PR into the default branch) voids
    // everything it could govern: when it is the NEWEST revision, or newer
    // than any resolvable one, nothing after it can be proven and the
    // whole history is void (null). When every unresolvable commit is
    // OLDER than a resolvable revision — the common "initial scaffold was
    // pushed directly before branch protection" shape — the later,
    // resolvable revision fully establishes the registry contents from its
    // own landing onward, so only writes before the oldest resolvable
    // landing are unprovable: they find no revision landed and are
    // indeterminate by the ordinary rule — shepherd round 3 of #741,
    // Codex-confirmed (P2).
    let sawResolvable = false;
    let voided = false;
    for (const c of commits) {
      const seen = defaultBranchLandedAt(repo, c.sha);
      if (seen === null) {
        if (!sawResolvable) {
          voided = true;
          break;
        }
        // Older than a resolvable revision: everything from here back is
        // unprovable, and nothing resolvable older than this may be used
        // either (it could have been superseded by this unknown landing).
        break;
      }
      sawResolvable = true;
      resolved.push({ sha: c.sha, landedAtEpoch: Date.parse(seen) });
    }
    history = voided ? null : { revisions: resolved, resolvedAtEpoch };
  } catch {
    history = null;
  }
  registryRevisionHistoryCache.set(repo, history);
  return history;
}

// The allowlist a registry document declares, read STRICTLY: the field
// must be a non-empty array of positive JSON integers, exactly the shape
// agent-registry.schema.json binds and scripts/validate-agent-registry.mjs
// enforces at commit time. A historical revision that predates the field,
// or was hand-edited past the validator, is read here without that gate,
// so a malformed entry (a digits-only string, a float, a null) poisons the
// WHOLE list rather than being coerced or skipped — the same "never
// silently converted to an actor id" rule requireTrustedActorIds applies
// to --trusted-actors-file. Returns { ids: Set } or { problem: string }.
function readRegistryAllowlist(doc) {
  if (!Object.hasOwn(doc, "trusted_orchestrator_actor_ids")) {
    return { problem: "declares no trusted_orchestrator_actor_ids allowlist" };
  }
  const raw = doc.trusted_orchestrator_actor_ids;
  if (!Array.isArray(raw)) {
    return { problem: `declares a malformed trusted_orchestrator_actor_ids allowlist (expected an array, found ${raw === null ? "null" : typeof raw})` };
  }
  if (raw.length === 0) {
    return { problem: "declares an empty trusted_orchestrator_actor_ids allowlist" };
  }
  const bad = raw.find((v) => typeof v !== "number" || !Number.isInteger(v) || v < 1);
  if (bad !== undefined) {
    return { problem: `declares a malformed trusted_orchestrator_actor_ids entry ${JSON.stringify(bad)} (every entry must be a positive JSON integer; a string is never coerced)` };
  }
  // uniqueItems is part of the declared shape too — review round 2 of
  // #741, confirmed (P2): collapsing duplicates into the Set silently
  // accepted a revision the schema rejects, unlike every other malformed
  // shape above. A duplicate is not a security widening on its own, but
  // "schema-invalid history fails closed" has to mean the whole shape.
  const seen = new Set();
  const dup = raw.find((v) => seen.has(v) || (seen.add(v), false));
  if (dup !== undefined) {
    return { problem: `declares a malformed trusted_orchestrator_actor_ids allowlist (duplicate entry ${dup}; the schema requires unique items)` };
  }
  // The two trust roles stay distinct at every revision, not only at the
  // validator's commit-time gate — shepherd round 1 of #741, Codex-
  // confirmed (P2): a historical or hand-edited revision listing a
  // finder's own trusted_actor_id (a review bot) as a trusted orchestrator
  // would let that bot authenticate run records. A revision predating
  // finders[] (pre-#635) has no finder identities to collide with.
  if (Array.isArray(doc.finders)) {
    for (const finder of doc.finders) {
      const id = finder && typeof finder.trusted_actor_id === "string" && /^[1-9][0-9]*$/.test(finder.trusted_actor_id) ? Number(finder.trusted_actor_id) : null;
      if (id !== null && seen.has(id)) {
        return { problem: `declares a malformed trusted_orchestrator_actor_ids allowlist (entry ${id} is finder ${finder.slug}'s own trusted_actor_id; a finder identity never vouches for a run record)` };
      }
    }
  }
  return { ids: seen };
}

// The registry allowlist in effect at atIso: { ids: Set, sha } when a
// revision landed by then and declares a well-formed allowlist, otherwise
// { indeterminate: reason } — never null-means-anything. Every caller
// treats `indeterminate` as fail-closed.
function resolveRegistryTrustedActorIds(repo, atIso) {
  const cutoff = Date.parse(atIso);
  if (!Number.isFinite(cutoff)) {
    return { indeterminate: `write time ${JSON.stringify(atIso)} is not a parseable timestamp, so no registry revision can be selected for it` };
  }
  let history = resolveRegistryRevisionHistory(repo);
  // The cached history is a snapshot taken at resolvedAtEpoch; a write
  // newer than that snapshot may be governed by a revision the snapshot
  // never saw — shepherd round 1 of #741, Codex-confirmed (P2): a live
  // (no --as-of) scan spans wall-clock time, so a removal landing after the
  // first lookup but before a later issue's comments were fetched would be
  // evaluated against stale, pre-removal history. Refresh once for such a
  // write; a write still newer than the refreshed snapshot is in this
  // process's future and has no provable revision — indeterminate.
  // Boundary at SECOND granularity — shepherd round 3 of #741, Codex-
  // confirmed (P2): created_at carries seconds while the boundary carries
  // milliseconds, so a write in the boundary's own second parses as older
  // than a landing that happened later within that second. The whole
  // boundary second is therefore unprovable: a write in it (or later)
  // refreshes once, and one still in the refreshed boundary's second is
  // indeterminate.
  const boundarySecond = (h) => Math.floor(h.resolvedAtEpoch / 1000) * 1000;
  if (history !== null && cutoff >= boundarySecond(history)) {
    registryRevisionHistoryCache.delete(repo);
    history = resolveRegistryRevisionHistory(repo);
  }
  if (history === null) {
    return { indeterminate: "the agent-registry.json revision history could not be resolved (a registry-touching commit with no merging PR, or an API failure), so no revision can be proven in effect" };
  }
  if (cutoff >= boundarySecond(history)) {
    return { indeterminate: `write time ${atIso} postdates the registry revision history snapshot (${new Date(history.resolvedAtEpoch).toISOString()}, boundary second inclusive), so no revision can be proven in effect for it` };
  }
  let bestSha = null;
  let bestSeen = -Infinity;
  for (const { sha, landedAtEpoch } of history.revisions) {
    // Strictly BEFORE the write, never at the same instant — challenge
    // round 1 of #741, confirmed (P2, fixed in place): GitHub's REST
    // merged_at and created_at carry second precision, so a revision that
    // landed in the same second as the write has no knowable order
    // relative to it. Treating it as earlier could retroactively
    // authenticate a write posted just before an addition landed; treating
    // it as later could keep a just-removed actor authorized for one more
    // write. Neither is provable, so the write is indeterminate (below).
    if (landedAtEpoch === cutoff) {
      return { indeterminate: `agent-registry.json revision ${sha} landed on the default branch in the same second as the write (${atIso}); their order is not knowable from second-precision timestamps, so no revision can be proven in effect` };
    }
    if (landedAtEpoch < cutoff && landedAtEpoch > bestSeen) {
      bestSeen = landedAtEpoch;
      bestSha = sha;
    }
  }
  if (bestSha === null) {
    return { indeterminate: `no agent-registry.json revision had landed on the default branch by ${atIso}, so there is no trusted-orchestrator allowlist to validate against` };
  }
  const allowlist = resolveRegistryAllowlistAt(repo, bestSha);
  if (allowlist.problem) {
    return { indeterminate: `agent-registry.json at revision ${bestSha} (in effect at ${atIso}) ${allowlist.problem} — no trusted-orchestrator authority to validate against` };
  }
  return { ids: allowlist.ids, sha: bestSha };
}

// The parsed allowlist of one registry revision, fetched and read ONCE per
// (repo, sha) — challenge round 1 of #741, confirmed (P1): per-write
// evaluation means nearly every evidence comment in a --repo harvest has
// its own timestamp, so the per-timestamp cache in createRegistryTrustResolver
// misses almost every time, and without this cache each miss re-fetched the
// same registry file — thousands of synchronous API calls over a few
// hundred ordinary runs, enough to exhaust the rate limit and turn a whole
// harvest indeterminate. Revision SELECTION is an in-memory scan of the
// per-repo history; only the CONTENT read is remote, and a revision's
// content is immutable, so caching by sha is exact. Problems are cached
// too: an unreadable or malformed revision is unreadable for every write
// it governs, and re-fetching it would only re-spend the call.
const registryAllowlistCache = new Map();

function resolveRegistryAllowlistAt(repo, sha) {
  const key = `${repo}@${sha}`;
  if (registryAllowlistCache.has(key)) return registryAllowlistCache.get(key);
  let result;
  let doc;
  try {
    const file = ghApiOne(`repos/${repo}/contents/agent-registry.json?ref=${sha}`);
    doc = JSON.parse(Buffer.from(file.content, "base64").toString("utf8"));
  } catch (err) {
    result = { problem: `could not be read: ${err.message}` };
  }
  if (!result) {
    if (doc === null || typeof doc !== "object" || Array.isArray(doc)) {
      result = { problem: "is not a JSON object" };
    } else {
      result = readRegistryAllowlist(doc);
    }
  }
  registryAllowlistCache.set(key, result);
  return result;
}

// The per-harvest trust resolver: effectiveTrustAt(atIso) is the set of
// actor ids trusted for a write made at atIso — the registry allowlist in
// effect at that moment, narrowed by the operator's configured selection
// (trustedActorIds; see requireTrustedActorIds). Throws EvidenceError when
// the registry cannot answer (fail closed). Cached by timestamp: the same
// kickoff time is looked up for a run's record author and its index author,
// and many evidence writes can share a timestamp.
//
// Per WRITE, not per run — #741's own invariant (maintainer, 2026-09-02):
// "each evidence write is authenticated against the registry revision
// current at that write's time — kickoff-time presence does not authorize
// later writes. Earlier writes stay valid under whatever revision was
// current when they were made, even if the authoring actor is later
// removed from the allowlist." A single run-wide kickoff snapshot would let
// an actor removed mid-run keep authoring that run's remaining evidence.
function createRegistryTrustResolver(repo, trustedActorIds) {
  const cache = new Map();
  return function effectiveTrustAt(atIso) {
    if (!cache.has(atIso)) {
      const resolved = resolveRegistryTrustedActorIds(repo, atIso);
      if (resolved.indeterminate) {
        throw new EvidenceError(`trust cannot be evaluated for a write at ${atIso}: ${resolved.indeterminate}`);
      }
      cache.set(atIso, new Set([...trustedActorIds].filter((id) => resolved.ids.has(id))));
    }
    return cache.get(atIso);
  };
}

function fetchIssueList(repo, includePrs = false) {
  // state=all: a closed (merged, capped, abandoned) issue's run still
  // belongs in the closed-cohort denominator — the metric explicitly
  // counts abandoned/capped runs as failures, not as absent.
  return ghApiPaginated(
    `repos/${repo}/issues?state=all&per_page=100`,
    (item) => ({ number: item.number, pull_request: item.pull_request ?? null }),
  ).filter((i) => includePrs || !i.pull_request);
}

function issueNumberFromRunId(runId) {
  const match = /^run-([1-9][0-9]*)-/.exec(runId);
  if (!match) return null;
  const issueNumber = Number(match[1]);
  return Number.isSafeInteger(issueNumber) ? issueNumber : null;
}

function fetchIssueComments(repo, issueNumber) {
  return ghApiPaginated(`repos/${repo}/issues/${issueNumber}/comments?per_page=100`);
}

function fetchPrComments(repo, prNumber) {
  return ghApiPaginated(`repos/${repo}/issues/${prNumber}/comments?per_page=100`);
}

// GitHub's issues API returns a `pull_request` object on the issue resource
// only when that "issue" is actually a pull request — the one way to
// distinguish the two before trusting a fetch made against the generic
// issue-comments endpoint (harmon-devkit#1001 item 3).
function isActuallyPullRequest(repo, number) {
  try {
    const result = ghApiOne(`repos/${repo}/issues/${number}`);
    return Boolean(result && result.pull_request);
  } catch (err) {
    // harmon-devkit#1001 challenge round 2 (P2), confirmed: collapsing
    // every GhError to false conflated "confirmed 404, genuinely not a
    // pull request" with an operational failure (auth, rate limit,
    // timeout, server error) — the latter would misreport as a
    // data-integrity accusation instead of surfacing as the transient
    // failure it actually is. Mirrors discoverRunsForId's own 404-only
    // check just below.
    if (err instanceof GhError && /\bHTTP 404\b/.test(err.message)) return false;
    throw err;
  }
}

// ---------------------------------------------------------------------------
// Marker grammar (ai/schemas/README.md "Evidence marker and digest grammar")
// ---------------------------------------------------------------------------

const RUN_STAGES = ["kickoff", "claim", "explore", "plan", "implement", "verify", "challenge", "review", "security", "integration"];

// <!-- devflow:<kind> v2 run_id=<id> stage=<stage> dest=<issue|pr> round=<n|-> seq=<n> -->
// round=(-|\d+): the literal "-" or a plain digit run — never a bare \S+.
// shepherd round 1, Codex-confirmed (P2): \S+ let round=1junk parse as
// round:1 (Number.parseInt ignores trailing garbage), silently accepting
// an edited marker the payload digest doesn't cover (it protects only the
// fenced JSON, never the marker comment line itself).
const MARKER_RE =
  /<!--\s*devflow:(run-index|run-record|evidence)\s+v2\s+run_id=(\S+)\s+stage=(\S+)\s+dest=(issue|pr)\s+round=(-|\d+)\s+seq=(\d+)\s*-->/;
const EVIDENCE_SUMMARY_MARKER_RE = /^[ \t]*<!--[ \t]*dev-flow-v2-evidence:[ \t]*(\{[^\r\n]*\})[ \t]*-->(?=\r?\n|$)/;
const EVIDENCE_SUMMARY_PREFIX_RE = /^[ \t]*<!--[ \t]*dev-flow-v2[- \t]+evidence(?=[ \t:]|-->|\r?\n|$)/;
const FENCE_RE = /```json\r?\n([\s\S]*?)\r?\n```/;

function malformedEvidenceSummaryRunId(body) {
  if (typeof body !== "string") return null;
  const firstLine = body.replace(/\r/g, "").split("\n", 1)[0];
  const jsonMatch = /^[ \t]*<!--[ \t]*dev-flow-v2[- \t]+evidence[ \t]*:?[ \t]*(\{[^\r\n]*\})[ \t]*-->/.exec(firstLine);
  if (jsonMatch) {
    // JSON.parse keeps the LAST duplicate key, so a second run_id could scope
    // away a marker that names this run first: more than one is ambiguous, and
    // so is any \u escape, which could spell the key without matching it.
    if (/\\u/.test(jsonMatch[1]) || (jsonMatch[1].match(/"run_id"[ \t]*:/g) || []).length !== 1) return null;
    try {
      const parsed = JSON.parse(jsonMatch[1]);
      if (
        parsed &&
        typeof parsed === "object" &&
        !Array.isArray(parsed) &&
        typeof parsed.run_id === "string" &&
        parsed.run_id.length > 0
      ) {
        return parsed.run_id;
      }
    } catch {
      return null;
    }
    return null;
  }
  if (/^[ \t]*<!--[ \t]*dev-flow-v2-evidence:/.test(firstLine) || !/-->[ \t]*$/.test(firstLine)) return null;
  const kvMatches = [...firstLine.matchAll(/(?:^|[ \t])run(?:_id)?=([^\s>]+)(?=[ \t]|-->|$)/g)];
  if (kvMatches.length !== 1) return null;
  const candidate = kvMatches[0][1];
  if (/["'\\]/.test(candidate)) return null;
  return candidate;
}

class EvidenceError extends Error {}

function parseMarker(body) {
  const current = parseEvidenceSummaryMarker(body);
  if (current) return current;
  const m = MARKER_RE.exec(body);
  if (!m) return null;
  const [, kind, runId, stage, dest, roundRaw, seqRaw] = m;
  if (!RUN_STAGES.includes(stage)) return null;
  const round = roundRaw === "-" ? null : Number.parseInt(roundRaw, 10);
  const seq = Number.parseInt(seqRaw, 10);
  return { kind, runId, stage, dest, round, seq };
}

function parseEvidenceSummaryMarker(body) {
  if (typeof body !== "string") return null;
  const match = EVIDENCE_SUMMARY_MARKER_RE.exec(body.replace(/\r/g, ""));
  if (!match) return null;
  let value;
  try {
    value = JSON.parse(match[1]);
  } catch {
    return null;
  }
  if (typeof value !== "object" || value === null || Array.isArray(value)) return null;
  if (canonicalJson(Object.keys(value).sort()) !== canonicalJson(["destination", "round", "run_id", "sequence", "stage"])) return null;
  if (typeof value.run_id !== "string" || value.run_id.length === 0) return null;
  if (!RUN_STAGES.includes(value.stage)) return null;
  if (value.destination !== "issue" && value.destination !== "pr") return null;
  if (value.round !== null && (!Number.isInteger(value.round) || value.round < 1)) return null;
  if ((value.destination === "issue") !== (value.round !== null)) return null;
  if (!Number.isInteger(value.sequence) || value.sequence < 1) return null;
  return { kind: "evidence", runId: value.run_id, stage: value.stage, dest: value.destination, round: value.round, seq: value.sequence, grammar: "dev-flow-v2-evidence" };
}

function fencedPayloadText(body) {
  const m = FENCE_RE.exec(body);
  return m ? m[1] : null;
}

function sha256(text) {
  return createHash("sha256").update(text, "utf8").digest("hex");
}

// The schema-canonical payload-digest representation (ai/schemas/README.md
// "Digest" — "Payload digest"): sha256:<64 lowercase hex>, WITH the
// algorithm prefix. Distinct from a bare sha256() call, which every
// run.schema.json evidence_comments[].digest / evidence_registrations[].
// payload_digest field is NOT shaped like — comparing a bare hash against
// either field always fails for real, schema-valid evidence. review round 1,
// confirmed (P1): the prior bare comparison rejected every real
// evidence-bearing run as tampered, hidden by a matching bug in this
// file's own test fixtures (which built schema-invalid bare digests too).
function payloadDigest(text) {
  return `sha256:${sha256(text)}`;
}

// Canonical digest of a parsed, already-trusted structured value — sorted
// keys, so it is reproducible across implementations (unlike the raw-text
// comment digest, which hashes exactly the bytes posted). See
// ai/schemas/README.md's distinction between the two digest kinds.
function canonicalDigest(value) {
  return sha256(canonicalJson(value));
}

function canonicalJson(value) {
  if (value === undefined) return undefined;
  if (value === null || typeof value !== "object") return JSON.stringify(value);
  if (Array.isArray(value)) return `[${value.map((v) => (v === undefined ? "null" : canonicalJson(v))).join(",")}]`;
  // Matches native JSON.stringify's own behavior for objects: a key whose
  // value is undefined is omitted entirely, not serialized as the literal
  // word "undefined" — required for optional content fields (e.g. a
  // stage_transitions entry's still-open `exit`) to hash identically
  // whether the key is explicitly absent or JS-undefined after a lookup.
  const keys = Object.keys(value)
    .filter((k) => value[k] !== undefined)
    .sort();
  return `{${keys.map((k) => `${JSON.stringify(k)}:${canonicalJson(value[k])}`).join(",")}}`;
}

// ---------------------------------------------------------------------------
// Trust
// ---------------------------------------------------------------------------

// A comment's immutable actor id — never .login (renamable) and never
// anything the payload itself claims.
function commentActorId(comment) {
  return comment.user && typeof comment.user.id === "number" ? comment.user.id : null;
}

// A local run record's evidence_comments[].author_actor_id is producer-
// asserted, untrusted data — `actorId !== Number(entry.author_actor_id)`
// let a non-integer value authenticate by accident of loose coercion
// (`Number("123abc")` is NaN and correctly never matches, but
// `Number(" 123 ")`, `Number("0x7b")`, `Number(true)`, and `Number([123])`
// all coerce to a real number that CAN match a genuine actor id). Requiring
// the field to already be a JS safe-integer number, strictly equal to the
// observed actor id, closes every coercion path at once rather than
// special-casing the ones noticed so far.
function isStrictPositiveIntegerActorId(value) {
  return typeof value === "number" && Number.isSafeInteger(value) && value > 0;
}

// Evidence-comment trust narrows to the SPECIFIC actor who authored this
// run's own record — never the full configured set. "There is exactly one
// writer per run" (ai/schemas/README.md "Duplicate markers"): with more
// than one globally trusted actor id configured, falling back to "any of
// them" would let one trusted orchestrator's actor id inject rounds into
// a DIFFERENT orchestrator's run and alter its replay/metric results —
// challenge round 1, confirmed.
function isTrustedFor(comment, { runRecordAuthorId }) {
  const actorId = commentActorId(comment);
  return actorId !== null && runRecordAuthorId !== null && actorId === runRecordAuthorId;
}

// ---------------------------------------------------------------------------
// Evidence comment collection: parse every comment, keep the ones with a
// recognizable marker, and classify trust — but do NOT resolve duplicates
// or trust the run-record's declared authority yet (the run record itself
// must be found and trusted first; every other comment's trust may depend
// on it).
// ---------------------------------------------------------------------------

function markedComments(comments) {
  const out = [];
  for (const c of comments) {
    const marker = parseMarker(c.body || "");
    if (!marker) continue;
    const payloadText = fencedPayloadText(c.body || "");
    if (payloadText === null) continue;
    out.push({ comment: c, marker, payloadText, actorId: commentActorId(c) });
  }
  return out;
}

// Among comments sharing an identical marker key (kind/run_id/stage/dest/
// round/seq), the lowest comment id is canonical; every other trusted
// comment with the same key is a superseded duplicate. Untrusted comments
// never participate in this resolution — they are reported separately and
// never suppress a legitimate write (ai/schemas/README.md "Duplicate
// markers").
function markerKey(m) {
  return `${m.kind}|${m.runId}|${m.stage}|${m.dest}|${m.round}|${m.seq}`;
}

// The lowest-id rule (ai/schemas/README.md "Duplicate markers") applies
// only to a duplicate post of the IDENTICAL event — content, not just
// marker, must agree. Two trusted comments sharing a marker but carrying
// DIFFERENT payload text are not a legitimate resume; the grammar's own
// text says so explicitly, but the prior code picked the lowest id
// regardless of content, silently resolving genuine inconsistent data as
// an ordinary retry — challenge round 1, confirmed (P2).
// Lowest-id wins UNCONDITIONALLY, even when concurrent duplicates carry
// different payload snapshots — the evidence spec's own text (§ "Evidence
// writes are reserve-first and idempotent") does not condition this on
// content agreement: "Harvesting SHALL resolve duplicate markers by this
// rule RATHER THAN report them as ambiguous." Requiring payload agreement
// (an earlier version of this function) was this lane's own
// over-generalization of the chain-fork rule (ai/schemas/README.md
// "Duplicate markers" — which is about the run record's OWN internal
// append-only arrays, a single-writer, single-comment, sequentially-edited
// context) onto SEPARATE GitHub comments, where the spec explicitly
// expects and tolerates a race between concurrent writers — challenge
// round 3, confirmed as a regression this lane introduced in round 1.
function resolveCanonical(markedTrusted) {
  const byKey = new Map();
  for (const entry of markedTrusted) {
    const key = markerKey(entry.marker);
    const existing = byKey.get(key);
    if (!existing || entry.comment.id < existing.comment.id) byKey.set(key, entry);
  }
  return byKey;
}

// ---------------------------------------------------------------------------
// Run record discovery and authentication
// ---------------------------------------------------------------------------

// Finds and authenticates the run record among an issue's comments. Returns
// null if no run-record marker exists at all (issue was never kicked off).
// Throws EvidenceError for anything that IS a run-record marker but fails
// authentication or digest verification — never silently reinterprets
// tampered/forged evidence as "no run happened" (evidence spec: "reject
// deleted-entry tampering ... never reinterpret it as a run that did not
// happen").
// Index-first discovery (ai/schemas/README.md "Comment kinds", run-index):
// a run-record comment is never trusted merely for existing and looking
// right — it must be the comment a trusted run-index entry names, by id,
// digest, and author. Deleting the run-record comment alone (leaving the
// index behind) is deleted-entry tampering, reported as such, never
// silently read as "this issue was never kicked off" — challenge round 1,
// confirmed (the prior version scanned only for run-record markers, with
// no independent anchor to notice the deletion at all).
function findRunRecord(issueComments, { trustedActorIds, repo, effectiveTrustAt: effectiveTrustAtIn }) {
  const byId = new Map(issueComments.map((c) => [c.id, c]));
  // The grammar reserves exactly ONE tuple for a run-index marker
  // (kickoff/issue/-/1) — shepherd round 1, Codex-confirmed (P2): checking
  // only `kind` accepted a trusted-but-noncanonical index (a stray
  // stage/dest/round/seq) that the protocol does not actually sanction.
  const canonicalIndexShape = (marker) =>
    marker !== null &&
    marker.kind === "run-index" &&
    marker.stage === "kickoff" &&
    marker.dest === "issue" &&
    marker.round === null &&
    marker.seq === 1;

  // Registry-revision pinning (issue #741): the trusted set for a write is
  // the registry allowlist in effect at that write's own time, narrowed by
  // trustedActorIds — see createRegistryTrustResolver for the contract and
  // why an unanswerable lookup throws (fail closed). Evaluated per
  // comment/run rather than once for the whole issue, because two runs on
  // the same issue can kick off under two different registry revisions.
  // The caller normally shares one resolver across discovery and evidence
  // assembly so the per-timestamp cache is shared too.
  const effectiveTrustAt = effectiveTrustAtIn ?? createRegistryTrustResolver(repo, trustedActorIds);

  // ONE unified candidate list for run-index discovery — every trusted,
  // canonical-marker comment for this issue, well-formed or not — shepherd
  // round 6, Codex-confirmed (P1): the round-5 malformed-index fix treated
  // malformed and well-formed candidates as two SEPARATE pools, each
  // independently narrowed to its own "best" candidate, so a well-formed
  // duplicate posted AFTER a malformed original silently won canonical
  // status regardless of comment id. The evidence contract's lowest-id-
  // wins rule (ai/schemas/README.md "Duplicate markers") applies to every
  // trusted candidate sharing this run's one reserved index marker, not
  // only the ones that still happen to carry a payload — the invariant is
  // canonical selection, not "canonical selection among comments a
  // parser could fully read." canonicalIndexShape's own single reserved
  // tuple (kickoff/issue/-/1) means every candidate for one run_id already
  // shares the identical marker key, so resolveCanonical's ordinary
  // lowest-id resolution (below, used unchanged — no special-casing
  // needed) picks the one true canonical entry across a mix of both kinds
  // at once. Loosely, TIME-INDEPENDENTLY pre-filtered to the raw
  // CLI-configured set (never registry-narrowed): the real,
  // registry-narrowed decision for this index's own author can only be
  // evaluated once the named run-record — and so its authoritative
  // created_at — is known, inside the per-run_id loop below.
  const indexCandidates = [];
  for (const c of issueComments) {
    const marker = parseMarker(c.body || "");
    if (!canonicalIndexShape(marker)) continue;
    if (!trustedActorIds.has(commentActorId(c))) continue;
    indexCandidates.push({ comment: c, marker, actorId: commentActorId(c), payloadText: fencedPayloadText(c.body || "") });
  }

  // An untrusted-authored (or entirely absent) index is forged noise, not
  // evidence of tampering with a real run — never a trusted index to begin
  // with, so there is nothing here that WAS real Dev Flow activity.
  // Returning null (matching the "no index at all" case) rather than
  // throwing keeps a random commenter's marker-shaped paste out of
  // indeterminate_count — shepherd round 1, Codex-confirmed (P2): the
  // prior throw's own message said "ignored" but the code did not
  // actually ignore it, letting --repo's noise floor scale with how many
  // issues an untrusted party happens to paste a marker-shaped comment on.
  if (indexCandidates.length === 0) {
    return null;
  }

  // One run_id's tampered/malformed index or record must not lose track of
  // WHICH run_id it was about, and must not prevent discovering this
  // issue's OTHER runs — each run_id is isolated exactly the way
  // harvestOneRunRecord already isolates later per-run failures.
  const results = [];
  // Lowest-id canonical selection runs among candidates authenticated at
  // their OWN write time, per run — shepherd round 1 of #741, Codex-
  // confirmed (P2): selecting first and authenticating the winner let a
  // CLI-selected but registry-unauthorized actor's lower-id index shadow a
  // legitimate later one, turning the run indeterminate — exactly the
  // "forged-author markers never suppress or shadow" rule ai/schemas/
  // README.md states. When a run has NO authenticated candidate at all,
  // the unauthenticated ones still go through the per-entry checks below,
  // which report that run indeterminate (an untrusted-at-kickoff author is
  // evidence of a problem, never silently "no run"). An unanswerable trust
  // lookup throws here and reports the whole issue indeterminate — fail
  // closed, as everywhere else.
  const byRun = new Map();
  for (const c of indexCandidates) {
    const list = byRun.get(c.marker.runId) ?? [];
    list.push(c);
    byRun.set(c.marker.runId, list);
  }
  const selectionPool = [];
  for (const [runId, candidates] of byRun) {
    // Every write of a candidate — its post and, when edited later, its
    // last edit — shepherd round 2 of #741, Codex-confirmed (P2): an index
    // posted while listed but edited after removal is a post-removal
    // write, and authenticating only created_at here let it win lowest-id
    // selection and shadow a legitimate later index.
    const authenticatedAtItsWrites = (c) => {
      if (!effectiveTrustAt(c.comment.created_at).has(c.actorId)) return false;
      const editedAt = typeof c.comment.updated_at === "string" ? c.comment.updated_at : null;
      if (editedAt !== null && Date.parse(editedAt) > Date.parse(c.comment.created_at)) {
        return effectiveTrustAt(editedAt).has(c.actorId);
      }
      return true;
    };
    // Ascending id, stopping at the first authenticated candidate —
    // shepherd round 4 of #741, Codex-confirmed (P2): lowest id wins
    // canonical selection, so once an authenticated candidate is found no
    // higher-id duplicate can be canonical, and evaluating one anyway let
    // a later duplicate with an unanswerable write time (posted in the
    // snapshot-boundary second, say) throw and sink a run whose legitimate
    // index was already established. Below that point an unanswerable
    // lookup still fails the run closed, as before.
    let authenticated = [];
    try {
      for (const c of [...candidates].sort((a, b) => a.comment.id - b.comment.id)) {
        if (authenticatedAtItsWrites(c)) {
          authenticated = [c];
          break;
        }
      }
    } catch (err) {
      // Isolated per run_id, like every other per-run failure below: the
      // run stays discoverable (by id) as indeterminate rather than
      // vanishing into a whole-issue failure with no run_id attached.
      if (err instanceof EvidenceError) {
        const kickoffCreatedAt = candidates.map((c) => c.comment.created_at).sort()[0] ?? null;
        results.push({ status: "indeterminate", runId, reason: err.message, kickoffCreatedAt });
        continue;
      }
      throw err;
    }
    selectionPool.push(...(authenticated.length > 0 ? authenticated : candidates));
  }
  for (const indexEntry of resolveCanonical(selectionPool).values()) {
    const runId = indexEntry.marker.runId;
    // Declared outside the try so the catch below can still read it —
    // shepherd round 2/3, Codex-confirmed (P2): see the catch block's own
    // comment for why.
    let recordComment;
    try {
      // A trusted-by-marker run-index whose canonical shape survives but
      // whose fenced payload is missing or malformed previously vanished
      // entirely: an earlier discovery pass required a parseable payload
      // before the comment was even considered, so a corrupted anchor was
      // indistinguishable from "this issue was never kicked off" instead
      // of being reported as tampered evidence — shepherd round 5,
      // Codex-confirmed (P1), the same silent-erasure challenge round 1
      // already closed for a fully DELETED comment, reopened here for a
      // payload-only corruption of a comment that is still physically
      // present. Routed through the SAME EvidenceError/indeterminate path
      // as every other tampering case below (rather than a separate,
      // hand-assembled result) so it automatically inherits the catch
      // block's own kickoffCreatedAt fallback — shepherd round 6,
      // Codex-confirmed (P2): a hand-rolled result the round-5 fix pushed
      // directly hardcoded kickoffCreatedAt to null instead of this
      // comment's own GitHub-assigned created_at, inflating
      // indeterminate_count for --since windows that should have excluded
      // it.
      if (indexEntry.payloadText === null) {
        throw new EvidenceError(`run-index ${runId} (comment ${indexEntry.comment.id}) has a canonical marker but no fenced payload — edited-entry tampering`);
      }
      let indexPayload;
      try {
        indexPayload = JSON.parse(indexEntry.payloadText);
      } catch (err) {
        throw new EvidenceError(`run-index ${runId} (comment ${indexEntry.comment.id}) is not valid JSON: ${err.message}`);
      }
      const named = indexPayload.run_record || {};
      const namedId = Number(named.id);
      recordComment = byId.get(namedId);
      if (!recordComment) {
        throw new EvidenceError(`run-index ${runId} names run-record comment ${named.id}, which no longer exists — deleted-entry tampering`);
      }
      // The INDEX's own author, evaluated at the INDEX's own write time —
      // its created_at, and its updated_at when it was edited afterwards.
      // The index is a write in its own right, and #741's per-write
      // invariant binds every write to the revision in effect when it was
      // made: an actor removed between the record post and the index post
      // must not have their later index accepted on the strength of the
      // earlier kickoff — challenge round 2 of #741, confirmed (P1). (#751's
      // shepherd round 5 first evaluated this author at the RECORD's
      // created_at, the pre-#741 run-wide kickoff-snapshot reading; the
      // record author's own check just below still uses the record's
      // created_at, which is that write's own time.) The candidate list
      // above only proved CLI-raw membership; this is the real,
      // registry-narrowed decision.
      if (!effectiveTrustAt(indexEntry.comment.created_at).has(indexEntry.actorId)) {
        throw new EvidenceError(`run-index ${runId} (comment ${indexEntry.comment.id}) author is not a registry-trusted actor as of this run's kickoff (the index's own post time ${indexEntry.comment.created_at})`);
      }
      const indexEditedAt = typeof indexEntry.comment.updated_at === "string" ? indexEntry.comment.updated_at : null;
      if (indexEditedAt !== null && Date.parse(indexEditedAt) > Date.parse(indexEntry.comment.created_at)) {
        if (!effectiveTrustAt(indexEditedAt).has(indexEntry.actorId)) {
          throw new EvidenceError(`run-index ${runId} (comment ${indexEntry.comment.id}) was last edited at ${indexEditedAt}, when its author ${indexEntry.actorId} was no longer on the trusted-orchestrator allowlist in effect — a write after removal`);
        }
      }
      // The record's OWN created_at, never the index's — shepherd round 3,
      // Codex-confirmed (P2): the record must exist (and so has already
      // been posted) before the index can name its comment id, so the
      // record's timestamp is always the earlier, truer kickoff moment;
      // the index's is later by however long that round-trip took. A
      // registry revision landing in that gap must be evaluated as of
      // when the record's author actually posted, not as of the index's
      // later timestamp, or a not-yet-trusted author could be admitted
      // retroactively.
      if (!effectiveTrustAt(recordComment.created_at).has(named.author_actor_id)) {
        throw new EvidenceError(`run-index ${runId} names run-record author ${named.author_actor_id}, which is not a configured trusted actor`);
      }
      if (commentActorId(recordComment) !== named.author_actor_id) {
        throw new EvidenceError(`run-index ${runId} names run-record author ${named.author_actor_id}, but comment ${named.id}'s current author is ${commentActorId(recordComment)} — edited-entry tampering`);
      }
      // The run record is edited in place at every transition, and each
      // edit is a write in its own right (#741's per-write invariant: "a
      // write made after an actor's removal" is rejected). GitHub's
      // server-side updated_at is the only timestamp the record's LAST
      // edit carries — intermediate edits leave no trace — so an author
      // no longer trusted at that moment means the record's current
      // content was written without authority and the run is
      // indeterminate, fail closed, rather than trusted on the strength of
      // a kickoff that happened while they were still listed. An
      // updated_at equal to created_at (or absent — a fixture, or an API
      // shape without it) is "never edited" and adds nothing to check.
      const recordEditedAt = typeof recordComment.updated_at === "string" ? recordComment.updated_at : null;
      if (recordEditedAt !== null && Date.parse(recordEditedAt) > Date.parse(recordComment.created_at)) {
        if (!effectiveTrustAt(recordEditedAt).has(named.author_actor_id)) {
          throw new EvidenceError(`run record ${runId} (comment ${named.id}) was last edited at ${recordEditedAt}, when its author ${named.author_actor_id} was no longer on the trusted-orchestrator allowlist in effect — a write after removal`);
        }
      }
      // No digest check here: the run-record is explicitly edited in
      // place at every transition, so a digest captured once at kickoff
      // would stop matching after the run's very first legitimate edit —
      // challenge round 2, confirmed as a P0 in an earlier version of this
      // check. The index authenticates the comment's IDENTITY (id +
      // author, both checked above); the record's own CONTENT integrity
      // comes from its internal append-only chains (verifyRunRecordChains
      // below), not from an outer digest pinned to a moment its content
      // is designed to outgrow.
      const recordPayloadText = fencedPayloadText(recordComment.body || "");
      if (recordPayloadText === null) {
        throw new EvidenceError(`run-index ${runId} names run-record comment ${named.id}, which no longer carries a fenced payload — edited-entry tampering`);
      }
      // The run-record comment's reserved tuple (ai/schemas/README.md
      // "run-record": "stage is always kickoff... and round/seq are
      // always -/1 — the run record has exactly one comment, never split,
      // never duplicated by sequence") — the same rigor indexMarked's own
      // filter already applies to run-index above, mirrored here — shepherd
      // round 4, Codex-confirmed (P2): checking only kind and runId let an
      // edited marker claim any stage/dest/round/seq (e.g. a comment
      // physically on the issue claiming stage=review dest=pr round=1
      // seq=9) and still authenticate as this run's one true run-record.
      const recordMarker = parseMarker(recordComment.body || "");
      if (
        !recordMarker ||
        recordMarker.kind !== "run-record" ||
        recordMarker.runId !== runId ||
        recordMarker.stage !== "kickoff" ||
        recordMarker.dest !== "issue" ||
        recordMarker.round !== null ||
        recordMarker.seq !== 1
      ) {
        throw new EvidenceError(`run-index ${runId} names comment ${named.id}, whose current marker no longer identifies it as this run's run-record — edited-entry tampering`);
      }
      let body;
      try {
        body = JSON.parse(recordPayloadText);
      } catch (err) {
        throw new EvidenceError(`run record ${runId} (comment ${named.id}) is not valid JSON: ${err.message}`);
      }
      // The MARKER line's run_id (checked above, recordMarker.runId) and
      // the JSON PAYLOAD's own run_id field are two independent pieces of
      // text in the same comment — nothing before this point requires
      // them to agree. review round 3, confirmed (P1): a record whose
      // payload names a different run_id than its own marker/index was
      // accepted, processed, and rendered/replayed under the WRONG
      // identity for its actual content.
      if (body.run_id !== runId) {
        throw new EvidenceError(`run-index ${runId} names comment ${named.id}, whose parsed payload declares run_id ${JSON.stringify(body.run_id)} — identity mismatch`);
      }
      // initiated_by lives in the MUTABLE record body, edited in place
      // throughout the run, and is not chain-protected — shepherd round 1,
      // Codex-confirmed (P1): a valid-looking in-place edit passes every
      // other check. The run-index payload carries its own copy, fixed
      // once at kickoff and never edited again, so cross-checking the
      // mutable body against it closes the gap the same way the run_id
      // check above does. initiated_by directly gates whether
      // computeIssueVerdict counts a human re-kick as an intervention — an
      // edit from human to foreman here would launder a real failure into
      // unattended success, the primary metric this tool exists to
      // compute.
      if (body.initiated_by !== indexPayload.initiated_by) {
        throw new EvidenceError(`run-index ${runId} names comment ${named.id}, whose parsed payload declares initiated_by ${JSON.stringify(body.initiated_by)} but the run-index recorded ${JSON.stringify(indexPayload.initiated_by)} — edited-entry tampering`);
      }
      // started_at is NEVER read from the body at all (see reconstructAsOf)
      // — shepherd round 2, Codex-confirmed (P1): round 1's cross-check
      // against the run-INDEX comment's created_at was too strict for a
      // legitimate writer. The index cannot be posted until the record's
      // own POST returns a comment id to name, so an index posted even
      // moments after the record — ordinary network latency, not
      // tampering — could cross a second boundary and fail exact
      // equality. recordComment.created_at (this SAME comment, GitHub-
      // assigned, available the instant it posts, no round-trip
      // dependency) is the authoritative kickoff time everywhere
      // instead; body.started_at becomes purely decorative payload text,
      // never trusted for cohort/staleness/display logic.
      results.push({
        status: "ok",
        runId,
        commentId: recordComment.id,
        recordCreatedAt: recordComment.created_at,
        authorActorId: named.author_actor_id,
        authorLogin: named.login,
        body,
        rawText: recordPayloadText,
      });
    } catch (err) {
      if (err instanceof EvidenceError) {
        // Prefer recordComment.created_at over indexEntry's — shepherd
        // round 3, Codex-confirmed (P2): the record is always posted
        // first (the index cannot name a comment id that doesn't exist
        // yet), so once the record's OWN identity is confirmed to exist,
        // its timestamp is the truer, earlier kickoff moment; the index's
        // is later by however long that round-trip took, and using it
        // instead could admit an issue whose real kickoff (the record's
        // own time) actually predates a --since window. Falls back to the
        // index's timestamp only when no record was ever identified (a
        // deleted-entry case has nothing else to anchor to). shepherd
        // round 2, Codex-confirmed (P2): firstKickoffEpoch only ever
        // looked at status:"ok" runs, so an issue whose EARLIEST run
        // turned out indeterminate reported kickoff:null, which the
        // --since filter's `kickoff !== null` guard reads as "always
        // inside the window" — inflating indeterminate_count for issues
        // that actually predate the requested window. Recording this
        // fallback whenever an identity was already confirmed closes that
        // gap without trusting anything the failed verification didn't
        // already establish.
        const kickoffCreatedAt = recordComment ? recordComment.created_at : indexEntry ? indexEntry.comment.created_at : null;
        results.push({ status: "indeterminate", runId, reason: err.message, kickoffCreatedAt });
        continue;
      }
      throw err;
    }
  }
  return results;
}

// The run record's own evidence_comments[] is the authoritative index of
// every evidence comment that exists — discovery is LIST-DRIVEN, not
// marker-scan-driven (evidence spec: "the harvester SHALL accept only
// comments named by the trusted run record"; "the issue-level index...
// SHALL anchor run discovery... SHALL reject deleted-entry tampering,
// never reinterpret it as a run that did not happen"). Scanning for
// matching markers and trusting anything the author's own actor id could
// have posted (the prior design) accepted an ORPHAN evidence comment the
// author posted but never indexed — challenge round 2, confirmed — which
// is exactly backwards from "accept only comments NAMED by the record".
// withinCutoff scopes which VERIFIED entries are assembled into rounds
// (an --as-of reconstruction should not see a round posted after the
// cutoff) — but every listed entry is still verified for tampering
// against the full, unfiltered comment set regardless of cutoff, for the
// same reason findRunRecord's own cutoff filtering only ever applies to
// discovery, never to whether a listed entry was deleted or edited.
function assembleListedEvidence(runRecord, allComments, withinCutoff, runRecordAuthorId, effectiveTrustAt) {
  const byId = new Map(allComments.map((c) => [c.id, c]));
  const verified = [];
  for (const entry of runRecord.evidence_comments || []) {
    const id = Number(entry.id);
    const comment = byId.get(id);
    if (!comment) {
      throw new EvidenceError(`evidence_comments[] names comment ${entry.id} (marker ${JSON.stringify(entry.marker)}), which no longer exists — deleted-entry tampering`);
    }
    // Per-write registry binding (#741): the run's author must have been on
    // the trusted-orchestrator allowlist in effect at THIS comment's own
    // server-side created_at — kickoff-time trust does not authorize a
    // later write, and a write made after the author's removal is
    // rejected. The converse holds by the same rule: a comment written
    // while the author was still listed stays authenticated however the
    // registry changes afterwards, because the revision consulted is the
    // one in effect at created_at, never the current file. Checked before
    // the author-identity checks below so the reason names the actual
    // defect (authority at write time) rather than a downstream symptom.
    if (!effectiveTrustAt(comment.created_at).has(runRecordAuthorId)) {
      throw new EvidenceError(`evidence_comments[] entry for comment ${entry.id} was posted at ${comment.created_at}, when this run's author ${runRecordAuthorId} was not on the trusted-orchestrator allowlist in effect — a write after removal (or before listing) is never authenticated`);
    }
    if (commentActorId(comment) !== entry.author_actor_id) {
      throw new EvidenceError(`evidence_comments[] entry for comment ${entry.id} names author ${entry.author_actor_id} but the comment's current author is ${commentActorId(comment)}`);
    }
    // Self-consistency (the check above) is not trust: entry.author_actor_id
    // is itself just a claim the run record makes about who posted this
    // comment, so it must ALSO be the run's own already-validated author —
    // never merely equal to whatever the entry claims, and never any other
    // member of the broader configured trust set. ai/schemas/README.md
    // "Trust: actor ID, never a payload claim" is explicit that
    // evidence_comments[]'s author_actor_id "narrows the same root to the
    // SPECIFIC already-trusted actor" — an evidence comment authored by
    // anyone else is never trusted, run record or no. review round 2,
    // confirmed (P1): this narrowing (already applied to the
    // marker-scanning path via isTrustedFor) was never applied to this
    // list-driven path at all — the function did not even receive the run
    // record's own author id to check against.
    if (entry.author_actor_id !== runRecordAuthorId) {
      throw new EvidenceError(`evidence_comments[] entry for comment ${entry.id} names author ${entry.author_actor_id}, which is not this run's own trusted author ${runRecordAuthorId} — forged-author entry`);
    }
    // The payload can be untouched while only the marker line changes —
    // author agreement alone would miss that, and grouping-by-marker below
    // would then attribute this SAME indexed comment to a different
    // run/stage/round/destination/sequence than the one it was actually
    // indexed for, defeating the sequence the marker exists to
    // authenticate — challenge round 1, confirmed.
    const currentMarker = parseMarker(comment.body || "");
    const listed = entry.marker || {};
    // Bound to the run being harvested, not just internally self-consistent
    // with the list entry: a stale or buggy record could list an entry
    // whose OWN marker names a DIFFERENT run_id than runRecord.run_id
    // (e.g. copy-paste across a retry's two run records) and the check
    // above would still pass, since it only compares the comment's current
    // marker against the list entry — never against the run actually being
    // harvested. `kind` is checked for the same reason: nothing before this
    // point requires the referenced comment to BE an evidence comment at
    // all. Both — challenge round 3, confirmed.
    // currentMarker.dest is the comment's OWN claim; comment._fetchedFrom
    // is which API endpoint actually returned it — shepherd round 1,
    // Codex-confirmed (P2): checking the claim against the listed entry
    // alone let a PR-posted comment claim dest=issue (or vice versa) and
    // still pass, since nothing tied either side to physical reality.
    const markersAgree =
      currentMarker &&
      currentMarker.kind === "evidence" &&
      currentMarker.runId === runRecord.run_id &&
      currentMarker.runId === listed.run_id &&
      currentMarker.stage === listed.stage &&
      currentMarker.dest === listed.destination &&
      currentMarker.dest === comment._fetchedFrom &&
      currentMarker.round === listed.round &&
      currentMarker.seq === listed.sequence;
    if (!markersAgree) {
      throw new EvidenceError(`evidence_comments[] entry for comment ${entry.id} no longer matches its recorded marker, does not bind to run ${runRecord.run_id}, or claims a destination its comment was not actually fetched from (listed ${JSON.stringify(listed)}, current ${JSON.stringify(currentMarker)}, fetched from ${JSON.stringify(comment._fetchedFrom)}) — edited-entry tampering`);
    }
    // ai/schemas/README.md "Comment kinds": destination=pr is reserved for
    // the per-STAGE rollup (round=null); every per-round comment is
    // destination=issue. shepherd round 3, Codex-confirmed (P2): a
    // dest=pr entry with a non-null round passed every check above (self-
    // consistent, correctly fetched from the PR) yet is grammatically
    // illegal — renderTrajectory's own rounds filter (dest === "issue")
    // would then silently drop it from the trajectory entirely, an
    // incomplete result rather than a reported one.
    if (currentMarker.dest === "pr" && currentMarker.round !== null) {
      throw new EvidenceError(`evidence_comments[] entry for comment ${entry.id} claims destination=pr with a non-null round (${currentMarker.round}) — pr is reserved for stage rollups (round=null), never a per-round comment`);
    }
    const payloadText = fencedPayloadText(comment.body || "");
    if (payloadText === null) {
      throw new EvidenceError(`evidence_comments[] entry for comment ${entry.id} no longer carries a fenced payload — edited-entry tampering`);
    }
    verified.push({ marker: listed, entryDigest: entry.digest, comment, payloadText });
  }

  // Duplicate markers resolve by lowest comment id, unconditionally
  // (ai/schemas/README.md "Duplicate markers") — a resumed writer that
  // registered BOTH its original post and a retry under the identical
  // marker (same stage/destination/round/sequence) is a harmless
  // duplicate, not two segments. review round 3, confirmed (P1): this
  // list-driven path had no duplicate resolution at all (resolveCanonical
  // exists only for the marker-scanning path), so two verified entries
  // sharing every marker field including sequence reached the
  // sequence-gap check below as literal duplicate sequence numbers and
  // were misreported as a gap instead of resolved.
  const byFullMarkerKey = new Map();
  for (const v of verified) {
    const key = `${v.marker.stage} ${v.marker.destination} ${v.marker.round} ${v.marker.sequence}`;
    const existing = byFullMarkerKey.get(key);
    if (!existing || v.comment.id < existing.comment.id) byFullMarkerKey.set(key, v);
  }
  const deduped = [...byFullMarkerKey.values()];

  // Group by (stage, destination, round) — ignoring sequence, since a
  // split payload's segments share every marker field except that one
  // (ai/schemas/README.md "Segment reassembly"). Cutoff-filtered here,
  // AFTER every entry above was already verified unconditionally.
  const groups = new Map();
  for (const v of deduped) {
    if (!withinCutoff(v.comment)) continue;
    const key = `${v.marker.stage} ${v.marker.destination} ${v.marker.round}`;
    const list = groups.get(key) || [];
    list.push(v);
    groups.set(key, list);
  }

  const rounds = [];
  for (const [key, entries] of groups) {
    entries.sort((a, b) => a.marker.sequence - b.marker.sequence);
    for (let i = 0; i < entries.length; i++) {
      if (entries[i].marker.sequence !== i + 1) {
        throw new EvidenceError(`${key}: segment sequence has a gap or does not start at 1 (present: ${entries.map((e) => e.marker.sequence).join(",")})`);
      }
    }
    // Every segment in a split payload carries the digest of the FULL
    // reassembled text (ai/schemas/README.md "Digest") — not its own
    // individual segment text. Hashing each segment against its own
    // indexed digest (the prior code, inherited from the pre-list-driven
    // design) fails authentication for every real split payload even
    // though reassembly itself succeeds — challenge round 2, confirmed.
    const digests = new Set(entries.map((e) => e.entryDigest));
    if (digests.size > 1) {
      throw new EvidenceError(`${key}: segments disagree on the reassembled-payload digest they were indexed with — tampering`);
    }
    const fullText = entries.map((e) => e.payloadText).join("");
    if (payloadDigest(fullText) !== entries[0].entryDigest) {
      throw new EvidenceError(`${key}: reassembled payload does not match its indexed digest — edited-entry tampering`);
    }
    let payload;
    try {
      payload = JSON.parse(fullText);
    } catch (err) {
      throw new EvidenceError(`${key}: reassembled segments are not valid JSON: ${err.message}`);
    }
    // JSON.parse succeeds for any valid JSON VALUE, not only objects —
    // shepherd round 6, Codex-confirmed (P1): a digest- and marker-
    // authenticated round whose reassembled text is legitimately valid
    // JSON but not an object (bare `null`, a string, a number, an array)
    // parsed cleanly here and was retained as this round's payload; every
    // downstream reader (`--run`'s own rendering, --replay's
    // buildRunDirectory) unconditionally dereferences `round.payload.
    // passes`, so one such round threw an uncaught TypeError instead of
    // an EvidenceError — aborting the entire replay batch or --run
    // invocation over one run, rather than making only that run
    // indeterminate. Validate the shape every real consumer actually
    // requires immediately after parsing, at the one place this payload
    // is reassembled.
    if (typeof payload !== "object" || payload === null || Array.isArray(payload)) {
      throw new EvidenceError(`${key}: reassembled payload is valid JSON but not an object (got ${JSON.stringify(payload)}) — malformed round payload`);
    }
    const { stage, destination: dest, round } = entries[0].marker;
    rounds.push({ stage, dest, round, payload, commentIds: entries.map((e) => e.comment.id) });
  }
  return rounds;
}

// ---------------------------------------------------------------------------
// Append-only entry chaining (ai/schemas/README.md "Append-only entry
// chaining") — draft extension pending #738, not yet enforced by
// run.schema.json itself. digest = canonicalDigest({...content, prev_digest}):
// binds each entry's own content AND its link to the previous entry, so
// tampering with an earlier entry is caught either at that entry itself
// (its digest no longer matches its content) or at the following entry
// (whose prev_digest no longer matches the retroactively-changed digest),
// from a single read of the current array — no comment edit history needed.
// ---------------------------------------------------------------------------

const GENESIS = "genesis";

function entryDigest(contentFields, prevDigest) {
  return canonicalDigest({ ...contentFields, prev_digest: prevDigest });
}

// A resumed writer's own retry re-appends an entry that already landed,
// byte-identical to the one already there — same seq, same prev_digest,
// same digest (the digest is computed FROM content+prev_digest, so
// identical content necessarily produces an identical digest). The
// evidence spec requires collapsing that harmless case to one entry
// BEFORE raw sequence validation runs, since the un-normalized array
// otherwise has two entries claiming the same seq and the strict
// `entries[i].seq === i` check below rejects it as broken — review round
// 1, confirmed (P1): this normalization was never implemented, so any
// writer retry broke the whole chain. Two entries sharing a seq but
// carrying DIFFERENT digests are the opposite case — a genuine FORK — and
// must still fail closed rather than have either one silently picked
// (scenario "fork" in test-dev-flow-stats.sh proves this).
function normalizeExactDuplicates(rawEntries, contentKeys) {
  const bySeq = new Map();
  for (const entry of rawEntries) {
    const list = bySeq.get(entry.seq) || [];
    list.push(entry);
    bySeq.set(entry.seq, list);
  }
  const normalized = [];
  for (const [seq, group] of bySeq) {
    const first = group[0];
    // Compare full canonical CONTENT (plus prev_digest AND digest itself),
    // never content alone — review round 3, confirmed (P1): an entry edited
    // after being appended, whose content no longer matches its own
    // (now-stale) digest, would still equal a genuine original sharing
    // that same stale digest, so the edited copy could be silently
    // discarded here — DISCARDED, before verifyChain's own per-entry
    // digest-vs-content check ever runs on it — hiding exactly the
    // tampering that check exists to catch. Comparing content directly
    // means an edited copy no longer equals the original at all, so it
    // falls through to the fork branch below instead. digest is ALSO
    // compared — shepherd round 1, Codex-confirmed (P2): two entries
    // sharing identical content+prev_digest but disagreeing on their own
    // digest field (one right, one corrupted) still equaled each other
    // under a content-only comparison, so the corrupted one could be
    // silently discarded as a "duplicate" instead of surfacing as the
    // tampering evidence it actually is.
    const canonicalOf = (e) => {
      const content = {};
      for (const k of contentKeys) content[k] = e[k];
      return canonicalJson({ content, prev_digest: e.prev_digest, digest: e.digest });
    };
    const firstKey = canonicalOf(first);
    const allIdentical = group.every((e) => canonicalOf(e) === firstKey);
    if (!allIdentical) {
      return { ok: false, reason: `two entries at seq ${seq} share a predecessor but carry different content — forked chain`, brokenAtSeq: seq };
    }
    normalized.push(first);
  }
  return { ok: true, entries: normalized };
}

// contentKeys names the entry's semantic fields (excluding seq/digest/
// prev_digest themselves). Returns { ok: true, entries: [...sorted by seq] }
// or { ok: false, reason, brokenAtSeq }.
function verifyChain(rawEntries, contentKeys) {
  if (!Array.isArray(rawEntries)) return { ok: false, reason: "not an array", brokenAtSeq: null };
  if (rawEntries.some((entry) => !Number.isSafeInteger(entry?.seq))) {
    return { ok: false, reason: "expected integer seq", brokenAtSeq: null };
  }
  const deduped = normalizeExactDuplicates(rawEntries, contentKeys);
  if (!deduped.ok) return deduped;
  const entries = deduped.entries.sort((a, b) => (a.seq ?? -1) - (b.seq ?? -1));
  for (let i = 0; i < entries.length; i++) {
    if (entries[i].seq !== i) {
      return { ok: false, reason: `expected seq ${i}, got ${entries[i].seq}`, brokenAtSeq: i };
    }
  }
  let prevDigest = GENESIS;
  for (const entry of entries) {
    if (entry.prev_digest !== prevDigest) {
      return { ok: false, reason: `prev_digest at seq ${entry.seq} does not match the preceding entry's digest`, brokenAtSeq: entry.seq };
    }
    const content = {};
    for (const k of contentKeys) content[k] = entry[k];
    const expected = entryDigest(content, entry.prev_digest);
    if (entry.digest !== expected) {
      return { ok: false, reason: `digest at seq ${entry.seq} does not match its own content — tampered`, brokenAtSeq: entry.seq };
    }
    prevDigest = entry.digest;
  }
  return { ok: true, entries };
}

const CHAIN_FIELDS = {
  stage_transitions: ["stage", "entered_at", "exit"],
  interventions: ["kind", "at", "note", "decision", "command", "answered_by"],
  settlements: ["finding_id", "disposition", "settled_at", "reference"],
  splits: ["mechanism", "stage", "round", "issue", "milestone", "finding_ids", "split_at"],
  // The three chains below protect evidence_comments[]/pr/outcome — round 4
  // of #663, closing the gap ai/schemas/README.md documented as an open
  // design question after challenge round 3. Unlike the three above, these
  // three ARE part of the shipped run.schema.json (not blocked on #738):
  // the flat fields stay in the schema for existing direct consumers
  // (dev-flow-support/assets/render-dev-flow.mjs reads record.run.pr.number/.url), but are
  // now DERIVED and cross-checked against their chain rather than trusted
  // as bare mutable fields — see deriveProjections/verifyProjections below.
  evidence_registrations: ["id", "author_actor_id", "login", "payload_digest", "marker", "registered_at"],
  pr_bindings: ["number", "url", "bound_at"],
  outcome_transitions: ["outcome", "at"],
  takeover_history: ["kind", "slate", "session", "actor", "reason", "pr", "terminal_digest", "at", "head", "gate_fingerprint"],
};
const CHAIN_TIMESTAMP_FIELD = {
  stage_transitions: "entered_at",
  interventions: "at",
  settlements: "settled_at",
  splits: "split_at",
  evidence_registrations: "registered_at",
  pr_bindings: "bound_at",
  outcome_transitions: "at",
  takeover_history: "at",
};

// #738 (open, unimplemented as of this writing): these three arrays are
// not yet schema-enforced to carry seq/digest/prev_digest at all — a
// genuinely schema-conformant record from today's shipped run.schema.json
// legitimately has NONE of them. shepherd round 1, Codex-confirmed (P1):
// requiring the chain fields unconditionally rejected every such record
// outright ("expected seq 0, got undefined"), including the schema's own
// committed valid fixtures — this file's entire test suite masked the gap
// because every fixture builds these arrays via the chain() helper, which
// always adds the fields.
const CHAINS_PENDING_SCHEMA = new Set(["stage_transitions", "interventions", "settlements", "splits"]);

// Validates all six append-only arrays in a run-record body. Throws
// EvidenceError on any broken chain — the record is not trusted past the
// break (evidence spec: "fail closed"). For the three CHAINS_PENDING_SCHEMA
// arrays specifically, an array whose entries ALL lack seq is treated as
// pre-#738 and passed through unprotected (natural array order, no digest
// check) rather than rejected — this is exactly what today's schema
// allows, no more. An array with SOME but not all entries carrying seq is
// a mixed, suspicious shape with no legitimate writer behind it (only an
// attempt to look chain-protected) and still fails closed via the normal
// path below.
function verifyRunRecordChains(body) {
  const result = {};
  for (const [arrayName, contentKeys] of Object.entries(CHAIN_FIELDS)) {
    const rawEntries = body[arrayName] || [];
    if (CHAINS_PENDING_SCHEMA.has(arrayName) && rawEntries.length > 0 && rawEntries.every((e) => e.seq === undefined)) {
      result[arrayName] = rawEntries;
      continue;
    }
    const outcome = verifyChain(rawEntries, contentKeys);
    if (!outcome.ok) {
      throw new EvidenceError(`run record ${arrayName} chain broken: ${outcome.reason}`);
    }
    // outcome_transitions[]'s own enum (ready-for-review/capped/escalated/
    // abandoned) is the FULL terminal set — every entry it could ever hold
    // is by definition a terminal outcome, so more than one entry means a
    // second terminal value was appended after the run already ended.
    // shepherd round 2, Codex-confirmed (P1, severe): a chain- and
    // digest-valid second entry (e.g. capped then ready-for-review) passed
    // every existing check and laundered a real failure into a success via
    // deriveProjections' own last-entry-wins rule — directly corrupting
    // the primary unattended-success metric. A retry after a terminal
    // outcome is a NEW run_id (the run-index/findRunRecord grouping
    // already treats it that way); it is never another entry on this
    // chain.
    if (arrayName === "outcome_transitions" && outcome.entries.length > 1) {
      throw new EvidenceError(`run record outcome_transitions has ${outcome.entries.length} entries — a run may reach only one terminal outcome, any retry is a new run_id`);
    }
    result[arrayName] = outcome.entries;
  }
  return result;
}

function verifyTakeoverHistory(document) {
  const errors = [];

  const entries = document.takeover_history ?? [];
  if (!Array.isArray(entries) || entries.some((entry) => entry === null || typeof entry !== 'object' || Array.isArray(entry))) throw new EvidenceError('invalid takeover history');
  if (entries.length === 0) return;
  const terminal = document.outcome_transitions?.at(-1);
  const start = entries[0];
  if (!['escalated', 'capped'].includes(document.outcome) || !terminal || !document.pr) {
    errors.push('$run.takeover_history: requires an escalated or capped run with a bound PR');
  }
  for (const [index, entry] of entries.entries()) {
    if (entry.kind !== (index === 0 ? 'takeover' : 'promotion') || index > 1) {
      errors.push('$run.takeover_history: expected one takeover followed by at most one promotion');
    }
    if (canonicalJson(entry.pr) !== canonicalJson(document.pr) || entry.terminal_digest !== terminal?.digest) {
      errors.push('$run.takeover_history: must bind the original terminal outcome digest and same PR');
    }
    for (const field of ['slate', 'session', 'actor', 'reason']) {
      if (typeof entry[field] !== 'string' || entry[field].trim() === '' || entry[field] !== start[field]) {
        errors.push(`$run.takeover_history: ${field} must retain the taking-over orchestrator identity and reason`);
      }
    }
    if (!Number.isFinite(Date.parse(entry.at)) || Date.parse(entry.at) < Date.parse(index === 0 ? terminal?.at : entries[index - 1].at)) {
      errors.push('$run.takeover_history: timestamp must not precede terminal outcome or takeover');
    }
    if (index === 0 ? (entry.head !== undefined || entry.gate_fingerprint !== undefined)
      : (!/^[0-9a-f]{40}$/.test(entry.head ?? '') || typeof entry.gate_fingerprint !== 'string' || entry.gate_fingerprint.trim() === '')) {
      errors.push('$run.takeover_history: only promotion records an exact head and gate fingerprint, both required');
    }
  }
  if (errors.length) throw new EvidenceError(errors.join("; "));
}

// Recomputes the flat evidence_comments[]/pr/outcome fields from their
// verified chains — the projection deriveProjections/verifyProjections
// compare the live record against, so an edited or deleted registration is
// caught the same way an edited transition already is (round 4's ask).
function deriveProjections(chains) {
  const evidence_comments = chains.evidence_registrations.map((r) => ({
    id: r.id,
    author_actor_id: r.author_actor_id,
    login: r.login,
    digest: r.payload_digest,
    marker: r.marker,
  }));
  const lastPr = chains.pr_bindings[chains.pr_bindings.length - 1];
  const pr = lastPr ? { number: lastPr.number, url: lastPr.url } : null;
  const lastOutcome = chains.outcome_transitions[chains.outcome_transitions.length - 1];
  const outcome = lastOutcome ? lastOutcome.outcome : null;
  return { evidence_comments, pr, outcome };
}

// Throws EvidenceError when a flat field has drifted from its chain-derived
// value — this is what makes the chain actually PROTECT the flat field,
// rather than merely existing alongside it unread. A drift means either the
// chain was tampered (caught above, before this ever runs) or the flat
// field was overwritten out-of-band; either way the record is untrustworthy
// past this point.
function verifyProjections(body, chains) {
  const derived = deriveProjections(chains);
  if (canonicalJson(body.evidence_comments || []) !== canonicalJson(derived.evidence_comments)) {
    throw new EvidenceError("run record evidence_comments[] does not match its evidence_registrations[] chain — out-of-band edit");
  }
  if (canonicalJson(body.pr ?? null) !== canonicalJson(derived.pr)) {
    throw new EvidenceError("run record pr does not match its pr_bindings[] chain — out-of-band edit");
  }
  if (canonicalJson(body.outcome ?? null) !== canonicalJson(derived.outcome)) {
    throw new EvidenceError("run record outcome does not match its outcome_transitions[] chain — out-of-band edit");
  }
}

const ESCAPE_FIELDS = ["introducing_pr", "missed_stage", "finder", "class", "at"];

// `--as-of` reconstruction: validate the COMPLETE chain first (a break
// after the cutoff still means nothing before it can be trusted, since the
// break could be a rewrite of earlier history too — ai/schemas/README.md),
// then keep only entries at or before the cutoff. recordCreatedAt is the
// run-record COMMENT's own (GitHub-assigned) created_at, the authoritative
// kickoff time — never body.started_at, a mutable, unprotected payload
// field (see the caller, findRunRecord, for why round 1's cross-check
// against it was itself too strict and was replaced with this instead).
function reconstructAsOf(body, cutoffIso, recordCreatedAt) {
  const chains = verifyRunRecordChains(body);
  // Tamper check against CURRENT (unfiltered) state, once, regardless of
  // cutoff — a chain broken or drifted from its flat projection right now
  // means the record is untrustworthy at any --as-of, the same reasoning
  // the complete-chain-first rule already applies below (round 4 of #663).
  verifyProjections(body, chains);
  verifyTakeoverHistory(body);
  const cutoff = cutoffIso ? Date.parse(cutoffIso) : Infinity;
  // evidence_registrations[]'s own registered_at is never actually
  // consumed below (this function's return value carries no
  // evidence_comments[] projection — assembleListedEvidence separately
  // governs which evidence a --as-of read assembles, using each comment's
  // own authoritative created_at, never registration time), but the
  // filtering runs uniformly across every chain anyway for consistency —
  // review round 1, confirmed: leaving it out of this loop as a special
  // case was itself only possible because the field did not exist yet.
  const filtered = {};
  for (const [arrayName, entries] of Object.entries(chains)) {
    const field = CHAIN_TIMESTAMP_FIELD[arrayName];
    filtered[arrayName] = entries.filter((e) => Date.parse(e[field]) <= cutoff);
  }
  const promotion =
    body.promotion && Date.parse(body.promotion.promoted_at) <= cutoff ? body.promotion : null;
  // pr/outcome now have their own timestamped, chain-verified history
  // (pr_bindings[]/outcome_transitions[] — round 4 of #663), so "as of a
  // cutoff" is simply the last filtered entry in each, replacing the
  // fragile transition-exit-text heuristic this function used before that
  // chain existed (it had no outcome timestamp to reconstruct from at all).
  const lastPr = filtered.pr_bindings[filtered.pr_bindings.length - 1];
  const pr = lastPr ? { number: lastPr.number, url: lastPr.url } : null;
  const lastOutcome = filtered.outcome_transitions[filtered.outcome_transitions.length - 1];
  const outcome = lastOutcome ? lastOutcome.outcome : null;
  // A transition's own claim is never sufficient for "ready-for-review" —
  // that specific value requires promotion (itself cutoff-checked above),
  // the same invariant challenge round 1 established when this was the
  // only way to derive outcome at all: an integration-stage exit does not
  // mean ready-for-review by itself if promotion never landed (or, for an
  // --as-of read, had not yet landed by the cutoff). A chain-verified entry
  // claiming otherwise is an inconsistent record, not a quiet downgrade.
  if (outcome === "ready-for-review" && !promotion) {
    throw new EvidenceError("run record outcome_transitions[] claims ready-for-review without a corresponding promotion — inconsistent record");
  }
  // "Ready-for-review" is itself a PR state (AGENTS.md: "Ready-for-review
  // PR — non-draft"), so a promotion with no reconstructed PR binding is
  // just as inconsistent as one with no promotion at all — shepherd round
  // 5, Codex-confirmed (P2): this check previously required only
  // promotion, so a chain-consistent record claiming ready-for-review
  // with an empty pr_bindings[] (pr: null) passed here and reached
  // computePostReadyFix, which unconditionally reads
  // readyRun.state.pr.number — a TypeError that aborted the ENTIRE
  // --repo metric over one malformed record, not just that one run.
  if (outcome === "ready-for-review" && !pr) {
    throw new EvidenceError("run record outcome_transitions[] claims ready-for-review without a corresponding PR binding — inconsistent record");
  }
  return {
    run_id: body.run_id,
    initiated_by: body.initiated_by,
    started_at: recordCreatedAt,
    stage_transitions: filtered.stage_transitions,
    interventions: filtered.interventions,
    settlements: filtered.settlements,
    splits: filtered.splits,
    // Raw, cutoff-filtered — carried through so isStale can treat these as
    // activity too (an actively-updated run posting new round evidence
    // within one stage, with no NEW stage_transitions entry yet, is not
    // stale) — review round 2, confirmed (P1): lastActivity previously
    // could not see this at all, since it was never part of this return
    // value in the first place.
    evidence_registrations: filtered.evidence_registrations,
    pr_bindings: filtered.pr_bindings,
    outcome_transitions: filtered.outcome_transitions,
    takeover_history: filtered.takeover_history,
    pr,
    promotion,
    outcome,
  };
}

// ---------------------------------------------------------------------------
// Orphan and forged-marker detection (reporting only — neither is ever
// trusted or assembled; assembleListedEvidence above never accepts either
// regardless). Two DIFFERENT signals, previously conflated into one
// "untrusted_comments" field that actually only ever held the first kind
// — shepherd round 2, Codex-confirmed (P2), verified directly against
// ai/schemas/README.md's own "Trust: actor ID, never a payload claim":
// "A comment whose marker matches but whose author fails this check is a
// forged-author comment: reported, ignored" — this file previously just
// dropped forged markers silently instead.
//   - trusted orphan: a comment shaped like evidence for this run, posted
//     by an actor who could legitimately author it, but never added to
//     evidence_comments[] — a signal something may have failed to index
//     (a crash between posting and updating the list).
//   - forged marker: a comment shaped like evidence for this run, posted
//     by an actor who is NOT this run's trusted author — noise or an
//     attempted forgery, reported so it is visible, never treated as
//     evidence.
// ---------------------------------------------------------------------------

// Reporting-only classification, but under the same per-write trust
// boundary as assembly — challenge round 3 of #741, confirmed (P2): author
// equality alone called a marker posted by the run's own author AFTER their
// removal from the allowlist an "orphan" (trusted-but-unlisted), when the
// per-write rule says that write was never trusted at all. Such a comment
// is a forged-class comment for the report's purposes. A write whose trust
// cannot be evaluated (no registry revision in effect, unresolvable
// history) is likewise NOT provably trusted and is reported as forged
// rather than aborting a reporting path with an EvidenceError — assembly,
// not this report, is where indeterminacy makes the run indeterminate.
function findOrphanEvidence(comments, { runId, runRecordAuthorId, listedIds, effectiveTrustAt }) {
  const marked = markedComments(comments).filter((e) => e.marker.kind === "evidence" && e.marker.runId === runId);
  const trusted = [];
  const forged = [];
  const trustedAtWrite = (comment) => {
    if (!isTrustedFor(comment, { runRecordAuthorId })) return false;
    if (typeof effectiveTrustAt !== "function") return true;
    try {
      if (!effectiveTrustAt(comment.created_at).has(runRecordAuthorId)) return false;
      // An orphan has no run-record digest to expose a later edit, so its
      // server-side updated_at is the only trace — shepherd round 1 of
      // #741, Codex-confirmed (P2): the same edit-time check the record
      // and index get applies before an orphan is reported as trusted.
      const editedAt = typeof comment.updated_at === "string" ? comment.updated_at : null;
      if (editedAt !== null && Date.parse(editedAt) > Date.parse(comment.created_at)) {
        return effectiveTrustAt(editedAt).has(runRecordAuthorId);
      }
      return true;
    } catch (err) {
      if (err instanceof EvidenceError) return false;
      throw err;
    }
  };
  for (const e of marked) {
    if (trustedAtWrite(e.comment)) {
      if (!listedIds.has(e.comment.id)) trusted.push(e);
    } else {
      forged.push(e);
    }
  }
  return { trusted, forged };
}

// ---------------------------------------------------------------------------
// Run directory reconstruction — the shape dev-flow-support/assets/dev-flow-exit.mjs's
// loadRunDir() reads (run.json + passes/*.json + adjudications/*.json).
// receipts[] IS derived here from harvested evidence, entirely as an
// implementation detail of this harvester: dev-flow-exit.mjs already
// expects it (evanharmon1/harmon-devkit#727 tracks giving it a canonical
// durable schema of its own; this reconstruction does not wait on that).
// Chronology comes directly from ascending comment id order, which IS
// creation order on GitHub. slot_failures[] is NOT derived — always []
// below — shepherd round 1, Codex-confirmed (P1): a finder_unavailable or
// breadth_exhausted slot has no pass and is indistinguishable from a
// still-pending one without it, so a capped/finder-unavailable round can
// replay to the wrong exit. Left unimplemented here rather than guessed at:
// deriving the FAILURE REASON needs a settled writer-side evidence contract
// for what gets posted (if anything) for a failed slot, which does not
// exist yet (the writer, #638/#639, is itself unbuilt) — filed as a
// follow-up once that contract is settled, the same "blocked on a
// capability this file doesn't have" category as the registry-trust gap.
// Published round payloads carry reviewed heads, but no per-fix change
// ledger. Heads alone cannot establish line provenance, so reconstruction
// leaves attribution unverified. Local records can supply the retained
// history.<stage>.json/heads.json through the frozen snapshot below.
// ---------------------------------------------------------------------------

function buildRunDirectory(runRecord, roundEvidence, destDir) {
  const passesDir = path.join(destDir, "passes");
  const adjDir = path.join(destDir, "adjudications");
  mkdirSync(passesDir, { recursive: true });
  mkdirSync(adjDir, { recursive: true });

  // Chronological order across every issue-side round comment, by comment
  // id (ascending == creation order on GitHub).
  const issueRounds = roundEvidence.filter((r) => r.dest === "issue" && r.round !== null);
  issueRounds.sort((a, b) => Math.min(...a.commentIds) - Math.min(...b.commentIds));

  const receipts = [];
  let currentStage = null;
  let passIndex = 0;
  for (const round of issueRounds) {
    if (round.stage !== currentStage) {
      receipts.push({ kind: "transition", stage: round.stage });
      currentStage = round.stage;
    }
    const passes = Array.isArray(round.payload.passes) ? round.payload.passes : [];
    for (const envelope of passes) {
      const name = `${round.stage}-r${round.round}-${passIndex++}`;
      writeFileSync(path.join(passesDir, `${name}.json`), JSON.stringify(envelope, null, 2));
      receipts.push({ kind: "pass", stage: round.stage, file: name });
    }
    if (round.payload.adjudication) {
      writeFileSync(
        path.join(adjDir, `${round.stage}-r${round.round}.json`),
        JSON.stringify(round.payload.adjudication, null, 2),
      );
    }
  }

  const runJson = {
    run_id: runRecord.run_id,
    initiated_by: runRecord.initiated_by,
    receipts,
    slot_failures: [],
  };
  writeFileSync(path.join(destDir, "run.json"), JSON.stringify(runJson, null, 2));
  return destDir;
}

// ---------------------------------------------------------------------------
// Harvest one run in full: run record, --as-of state, and every retained
// round's evidence, cutoff-filtered by comment creation time so that a
// comment posted after the cutoff (a concurrent writer racing the
// reconstruction) never affects it — the same stability the marker/digest
// grammar's lowest-id rule gives duplicate resolution.
// ---------------------------------------------------------------------------

// A broken chain (evidence-spec "reject deleted-entry tampering, never
// reinterpret it as a run that did not happen") or a forged-author run
// record disqualifies only THAT one run — never the whole harvest. Every
// return here carries `status: "ok" | "indeterminate"`; a caller iterating
// many issues keeps going past an indeterminate one rather than aborting.
function harvestOneRunRecord(repo, issueNumber, record, { asOf, issueComments, withinCutoff, effectiveTrustAt, commentsFor }) {
  try {
    const state = reconstructAsOf(record.body, asOf, record.recordCreatedAt);
    // The LIVE pr (record.body.pr), never the as-of-filtered state.pr:
    // assembleListedEvidence below verifies every LIVE evidence_comments[]
    // entry unconditionally (existence/author/marker, regardless of
    // --as-of — see its own comment), so it needs every comment that
    // entry list could name, including PR-side rollups posted after a
    // requested historical cutoff. Fetching by state.pr instead — review
    // round 1, confirmed (P1) — made an as-of read taken before the run's
    // PR existed skip fetching PR comments entirely (state.pr correctly
    // null), so any evidence_comments[] entry the LIVE record later added
    // for a PR rollup could never be found and was reported as
    // deleted-entry tampering, even though nothing was deleted. The
    // as-of exclusion of those later entries from the ASSEMBLED
    // trajectory still happens correctly downstream, via withinCutoff.
    const allPrComments = record.body.pr ? commentsFor(record.body.pr.number) : [];
    // Tagged with the API endpoint each comment actually came from —
    // shepherd round 1, Codex-confirmed (P2): assembleListedEvidence below
    // only checked the marker's OWN self-declared dest against the run
    // record's listed destination, never against which endpoint physically
    // returned the comment, so a comment posted on the PR could claim
    // dest=issue and pass every self-consistency check.
    const allComments = [
      ...issueComments.map((c) => ({ ...c, _fetchedFrom: "issue" })),
      ...allPrComments.map((c) => ({ ...c, _fetchedFrom: "pr" })),
    ];
    // List-driven: verifies every evidence_comments[] entry (unconditionally
    // — a listed comment either genuinely exists, unedited, or it's
    // tampering, regardless of --as-of) and assembles only the entries
    // whose own comment predates the cutoff into rounds. A reassembly-time
    // error (missing segment, malformed JSON, digest mismatch) throws —
    // the evidence spec requires "indeterminate rather than a partial
    // trajectory" (§ "Split evidence reassembles deterministically");
    // silently keeping whatever DID reassemble (an earlier version of this
    // function) let metrics and replay operate on a trajectory the
    // producer never actually emitted — challenge round 1, confirmed.
    const rounds = assembleListedEvidence(record.body, allComments, withinCutoff, record.authorActorId, effectiveTrustAt);
    const listedIds = new Set((record.body.evidence_comments || []).map((e) => Number(e.id)));
    // Cutoff-filtered — shepherd round 4, Codex-confirmed (P2): unlike
    // assembleListedEvidence just above (which verifies every LIVE
    // evidence_comments[] entry unconditionally, by design — see its own
    // comment), orphan/forged detection is reporting-only, never a trust
    // decision (see this function's own block comment), so for a --run
    // --as-of C read it must reflect only what existed AS OF C — otherwise
    // a comment posted after C could appear in a supposedly historical
    // trajectory, and re-running the SAME --as-of C later (after more
    // comments land) could change its orphan/forged report even though
    // nothing about "as of C" should change.
    const { trusted: orphans, forged: forgedMarkers } = findOrphanEvidence(allComments.filter(withinCutoff), { runId: record.runId, runRecordAuthorId: record.authorActorId, listedIds, effectiveTrustAt });
    return {
      status: "ok",
      runId: record.runId,
      issueNumber,
      record,
      state,
      rounds,
      untrusted: orphans,
      forged: forgedMarkers,
    };
  } catch (err) {
    if (err instanceof EvidenceError) {
      // record itself was already fully authenticated by findRunRecord
      // (its author/identity checks passed) — only the LATER chain/
      // projection verification failed here, so record.recordCreatedAt
      // is still a genuine kickoff-time fallback. shepherd round 2,
      // Codex-confirmed (P2) — see findRunRecord's own kickoffCreatedAt
      // for the general reasoning; this is the same fallback, one level up.
      return { status: "indeterminate", runId: record.runId, issueNumber, reason: err.message, kickoffCreatedAt: record.recordCreatedAt };
    }
    throw err;
  }
}

function readJsonFile(file) {
  try {
    return JSON.parse(readFileSync(file, "utf8"));
  } catch (err) {
    throw new EvidenceError(`${file} is not readable JSON: ${err.message}`);
  }
}

function runExitValidator(args, label) {
  const result = spawnSync(process.execPath, [EXIT_VALIDATOR, ...args], {
    encoding: "utf8",
    maxBuffer: MAX_SYNC_BUFFER_BYTES,
  });
  if (result.error) throw new EvidenceError(`${label} validator could not run: ${result.error.message}`);
  if (result.status === 0) return;
  const firstError = `${result.stderr || ""}\n${result.stdout || ""}`
    .split(/\r?\n/)
    .map((line) => line.trim())
    .find(Boolean) || `validator exited ${result.status}`;
  throw new EvidenceError(`${label} failed exit-engine validation: ${firstError}`);
}

function collectTrustedEvidenceSummaries(comments, runId, { trustedActorIds, asOf, fetchedFrom }) {
  const cutoff = asOf ? Date.parse(asOf) : Infinity;
  const candidates = [];
  const untrusted = [];
  for (const comment of comments) {
    const marker = parseEvidenceSummaryMarker(comment.body || "");
    const actorId = commentActorId(comment);
    if (Date.parse(comment.created_at) > cutoff) continue;
    if (!marker) {
      if (EVIDENCE_SUMMARY_PREFIX_RE.test(comment.body || "") && trustedActorIds.has(actorId)) {
        const claimedRunId = malformedEvidenceSummaryRunId(comment.body || "");
        if (claimedRunId !== null && claimedRunId !== runId) continue;
        throw new EvidenceError(`trusted evidence comment ${comment.id} has a malformed dev-flow-v2-evidence marker`);
      }
      continue;
    }
    if (marker.runId !== runId) continue;
    if (!trustedActorIds.has(actorId) || marker.dest !== fetchedFrom) {
      // Tagged so a caller that needs to tell "the author cannot be
      // trusted at all" from "the author is fine, but this marker's own
      // destination is wrong" can — harmon-devkit#1001 item 7: the local-
      // record path must not report the second kind as a forged author.
      untrusted.push({ comment, marker, actorId, reason: !trustedActorIds.has(actorId) ? "untrusted-actor" : "wrong-destination" });
      continue;
    }
    candidates.push({ comment, marker, actorId });
  }
  return { trusted: [...resolveCanonical(candidates).values()], untrusted };
}

// A PR-only current marker needs the run's PR binding before it can be
// discovered. This probe is deliberately non-authoritative: malformed or
// stale local data cannot suppress a valid legacy GitHub record. Full local
// parsing happens only after a trusted marker selects the current run.
function probeLocalPrEvidence(repo, recordRoot, runId, options) {
  let prNumber;
  try {
    const root = realpathSync(recordRoot);
    const runDir = resolveContainedPath(root, path.join(root, runId), `local run directory for ${JSON.stringify(runId)}`, { allowMissing: true });
    const candidate = path.join(runDir, "run.json");
    if (!existsSync(candidate)) return { trusted: [], untrusted: [] };
    const body = readJsonFile(options.retainedOnly ? archiveFile(root, candidate) : resolveContainedPath(root, candidate, `${runId}/run.json`));
    prNumber = body && body.pr && body.pr.number;
    if (!Number.isInteger(prNumber) || prNumber <= 0) return { trusted: [], untrusted: [] };
  } catch (err) {
    if (err instanceof EvidenceError) return { trusted: [], untrusted: [] };
    throw err;
  }
  // The local binding above is only a non-authoritative probe, so an
  // unreadable local candidate is swallowed. Once that binding selects a
  // real PR, however, trusted remote evidence is authoritative: a malformed
  // marker must propagate as indeterminate rather than masquerade as absence.
  return collectTrustedEvidenceSummaries(options.commentsFor(prNumber), runId, { ...options, fetchedFrom: "pr" });
}

function markerFacts(markers) {
  return markers
    .map(({ marker }) => ({ stage: marker.stage, destination: marker.dest, round: marker.round, sequence: marker.seq }))
    .sort((a, b) => `${a.stage}|${a.round}|${a.sequence}`.localeCompare(`${b.stage}|${b.round}|${b.sequence}`));
}

function assertEvidenceMarkerSequenceContiguity(entries, label) {
  const groups = new Map();
  for (const entry of entries) {
    const marker = entry.marker;
    const destination = marker.dest ?? marker.destination;
    const sequence = marker.seq ?? marker.sequence;
    const key = `${destination}|${marker.stage}|${marker.round}`;
    const group = groups.get(key) || { destination, stage: marker.stage, round: marker.round, sequences: [] };
    group.sequences.push(sequence);
    groups.set(key, group);
  }
  for (const { destination, stage, round, sequences } of groups.values()) {
    const sorted = [...sequences].sort((a, b) => a - b);
    if (sorted.some((sequence, index) => sequence !== index + 1)) {
      throw new EvidenceError(`${label} marker group destination=${destination}, stage=${stage}, round=${round} must have unique contiguous sequences starting at 1; found [${sorted.join(", ")}]`);
    }
  }
}

function resolveContainedPath(root, candidate, label, { allowMissing = false } = {}) {
  const lexical = path.resolve(candidate);
  if (lexical !== root && !lexical.startsWith(`${root}${path.sep}`)) {
    throw new EvidenceError(`${label} escapes --record-dir`);
  }
  if (!existsSync(lexical)) {
    if (allowMissing) return lexical;
    throw new EvidenceError(`${label} does not exist`);
  }
  let resolved;
  try {
    resolved = realpathSync(lexical);
  } catch (err) {
    throw new EvidenceError(`${label} cannot be resolved: ${err.message}`);
  }
  if (resolved !== root && !resolved.startsWith(`${root}${path.sep}`)) {
    throw new EvidenceError(`${label} escapes --record-dir through a symbolic link`);
  }
  return resolved;
}

// ---------------------------------------------------------------------------
// Local-record trajectory (harmon-devkit#1001): one dev-flow-exit.mjs CLI
// invocation per confidence stage that has local evidence, consuming its
// `rounds` trajectory field instead of calling any of that module's
// exported helpers directly. The engine owns lifecycle/receipt/
// adjudication/contiguity validation and round assembly end to end now;
// what is left here is what genuinely is the harvester's own concern —
// marker trust/registration/sequence/destination (elsewhere in
// loadLocalEvidenceRun), and, below, the handful of raw facts the engine's
// CLI contract needs as INPUT before it can run at all.
// ---------------------------------------------------------------------------

// A bare directory listing, never a trust decision. loadRunDir (the
// engine's own reader, run inside the spawned process below) applies the
// real structural guards this file used to import; this duplicates only
// the thin slice needed to pick --current-head and to check artifact
// coverage for EVERY role (including integrator, which the engine's own
// confidence-stage trajectory never reports on) — never to decide whether
// a pass or adjudication is valid evidence. A file that fails to parse as
// a JSON object is skipped, not thrown on: it contributes to neither
// computation below, and the engine's own read is what actually decides
// whether the run directory as a whole is trustworthy.
function readLocalJsonEntries(dir) {
  if (!existsSync(dir)) return [];
  const entries = [];
  for (const file of readdirSync(dir).filter((f) => f.endsWith(".json"))) {
    let content;
    try {
      content = JSON.parse(readFileSync(path.join(dir, file), "utf8"));
    } catch {
      continue;
    }
    if (content !== null && typeof content === "object" && !Array.isArray(content)) {
      entries.push({ name: file.replace(/\.json$/, ""), file: path.join(dir, file), content });
    }
  }
  return entries;
}

// dev-flow-exit.mjs's --current-head must be "an independently captured
// value" of the head actually under evaluation, never derived from the
// evidence being certified (its own header comment). For a live PR that is
// straightforward; a purely local record has no live PR to ask, so —
// mirroring currentHeadForStage's existing precedent for --replay (same
// file, same underlying problem: no promotion to fall back to either) —
// the most recently dispatched pass naming this stage supplies its own
// reviewed head, falling back to an adjudication's own reviewed_head or a
// slot failure's own head when no pass survives (an orphan adjudication, or
// a slot exhausted with only a failure record, both still need SOME head to
// invoke the engine against). Returns null only when nothing at all names a
// usable head — the caller then has local evidence for this stage but no
// way to ask the engine about it, which is itself reported rather than
// silently skipped.
// Matches the engine's own --current-head shape gate exactly
// (dev-flow-exit.mjs: `--current-head must be a full 40-character commit
// SHA`) — not a trust/evidence decision, just the CLI's documented input
// contract. Integration cycle 6, confirmed and fixed: a malformed head from
// a rejected/unreceipted raw pass file used to still win the naive
// selection below, and the engine's own shape gate then rejected the WHOLE
// first invocation outright (indeterminate) before any round or trajectory
// was ever returned — leaving no validated evidence for the retry logic
// (below, in the caller) to correct from, so an otherwise-valid earlier
// round went indeterminate over a malformed LATER round's garbage head.
const CURRENT_HEAD_SHA_PATTERN = /^[0-9a-f]{40}$/;

function currentHeadForLocalStage(passEntries, adjudicationEntries, slotFailures, stage) {
  let best = null;
  const consider = (round, head) => {
    if (typeof head !== "string" || !CURRENT_HEAD_SHA_PATTERN.test(head) || !Number.isInteger(round)) return;
    if (!best || round > best.round) best = { round, head };
  };
  for (const entry of passEntries) {
    const payload = entry.content.payload;
    if (payload && payload.stage === stage) consider(payload.round, entry.content.head);
  }
  for (const entry of adjudicationEntries) {
    const doc = entry.content;
    if (doc.stage === stage) consider(doc.round, doc.reviewed_head);
  }
  for (const sf of slotFailures) {
    if (sf && sf.stage === stage) consider(sf.round, sf.head);
  }
  return best ? best.head : null;
}

// Best-effort: use the run's OWN recorded rigor level so the exit engine's
// cap-integrity checks are evaluated against the rigor the run actually
// executed under, rather than whatever .devflow.toml's default_rigor
// happens to resolve to today (defaults legitimately change over time). The
// policy projection is written beside run.json by the orchestrating session
// at dispatch time; a TRULY ABSENT file is an older or hand-built record
// that may not have one — return null and let the CLI apply .devflow.toml's
// own default_rigor, exactly as any other caller that omits --rigor.
//
// Integration cycle 7 (P2), confirmed and fixed: a PRESENT policy.json with
// a missing/malformed rigor.level or rigor.source used to collapse to the
// same null as genuine absence — but ai/schemas/README.md requires both as
// non-empty strings whenever policy.json exists at all, the same contract
// sentence that requires the `rounds` object recordedRoundsPolicy below
// already fails closed on. Omitting --rigor here silently substitutes
// TODAY's default_rigor level; if that level's numeric caps happen to match
// the run's own retained `rounds`, the cycle-6 drift check below would
// wrongly certify agreement without ever confirming which NAMED level
// actually governed. Only a truly absent file returns null now.
function recordedRigorLevel(runDir) {
  const policyFile = path.join(runDir, "policy.json");
  if (!existsSync(policyFile)) return null;
  let projection;
  try {
    projection = JSON.parse(readFileSync(policyFile, "utf8"));
  } catch (err) {
    throw new EvidenceError(`${policyFile} exists but is not readable JSON: ${err.message}`);
  }
  const level = projection?.rigor?.level;
  const source = projection?.rigor?.source;
  if (typeof level !== "string" || level.length === 0 || level.includes("\0") || typeof source !== "string" || source.length === 0) {
    throw new EvidenceError(
      `${policyFile} exists but its "rigor.level"/"rigor.source" is missing or malformed (ai/schemas/README.md requires both whenever policy.json exists)`,
    );
  }
  return level;
}

const ROUNDS_POLICY_KEYS = ["challenge", "review", "integration", "remediation", "min_rounds"];

// Integration cycle 5 (P2), confirmed and fixed: recordedRigorLevel above
// retains only the rigor NAME, so the engine re-resolves caps/min_rounds
// from TODAY's .devflow.toml — a run whose retained caps have since drifted
// (the level's [rounds.*] table edited after this run executed) gets
// silently verified against the wrong policy either way: tightening falsely
// indeterminates valid historical evidence, loosening falsely accepts
// rounds beyond the run's actual budget. This reads the run's own retained
// `rounds` object (same policy.json sibling, same absent-stays-absent
// contract as recordedRigorLevel — an older or hand-built record may not
// have one) so the caller can compare it against the engine's own
// additive `resolved_rounds` and fail closed on any disagreement, rather
// than silently trusting either side.
//
// Integration cycle 6 (P2), confirmed and fixed: absence and corruption are
// NOT the same fact. A policy.json that genuinely does not exist is the
// same "older or hand-built record" case recordedRigorLevel above already
// tolerates — but ai/schemas/README.md ("The record directory" table,
// policy.json row) is explicit that "rounds and every one of its five caps
// are required whenever policy.json exists at all". A PRESENT file with a
// missing/non-numeric rounds key, or one that fails to parse at all, is
// retained evidence that FAILS that contract — collapsing it to the same
// `null` as genuine absence let the drift check below silently skip
// exactly the run whose own retained policy is least trustworthy. Only a
// truly ABSENT file returns null; anything else that fails to produce a
// complete, well-typed rounds object throws.
function recordedRoundsPolicy(runDir) {
  const policyFile = path.join(runDir, "policy.json");
  if (!existsSync(policyFile)) return null;
  let projection;
  try {
    projection = JSON.parse(readFileSync(policyFile, "utf8"));
  } catch (err) {
    throw new EvidenceError(`${policyFile} exists but is not readable JSON: ${err.message}`);
  }
  const rounds = projection?.rounds;
  if (!rounds || typeof rounds !== "object" || Array.isArray(rounds) || !ROUNDS_POLICY_KEYS.every((key) => typeof rounds[key] === "number")) {
    throw new EvidenceError(`${policyFile} exists but its "rounds" object is missing or malformed (ai/schemas/README.md requires all five round values whenever policy.json exists)`);
  }
  return Object.fromEntries(ROUNDS_POLICY_KEYS.map((key) => [key, rounds[key]]));
}

function assertAuthorizedCeilingProjection(run, stage, cap, projected) {
  const ceiling = authorizedCeiling(run, stage, cap);
  const expected = ceiling > cap ? ceiling : undefined;
  if (projected !== expected) {
    throw new EvidenceError(
      `local-record trajectory for ${stage}: authorized ceiling projection disagrees — shared authorization resolves ${expected ?? "none"}, exit engine reported ${projected ?? "none"}`,
    );
  }
  return expected;
}

// harmon-devkit#1001 item 11 / challenge round 5/7 (P2): a comment's
// created_at alone answers "when was this comment first posted," not "is
// this comment's CURRENT content visible as of a historical --as-of
// cutoff" — the GitHub API always returns a comment's current, possibly
// edited, body. Shared by every reader that needs the latter question
// answered the same way, so a legacy-grammar reader cannot drift from the
// current-grammar one by checking only created_at.
function isCommentVisibleAsOf(comment, cutoff) {
  const created = Date.parse(comment.created_at);
  if (created > cutoff) return false;
  const updatedRaw = comment.updated_at;
  const updated = typeof updatedRaw === "string" ? Date.parse(updatedRaw) : NaN;
  return (Number.isFinite(updated) ? updated : created) <= cutoff;
}

// harmon-devkit#1001 challenge round 5/7 (P1): true only when `filePath`
// parses to an object whose .stage is a recognizable string naming a
// DIFFERENT stage — i.e. positively identified as not belonging to the
// engine snapshot being built for `stage`. Anything that fails to parse, or
// parses without a readable .stage, reads as false (include it) so the
// engine's own fail-closed rejection still applies to it exactly as it
// would on the unfiltered directory; only a clean, confident match against
// a different stage is excluded.
function adjudicationNamesOtherStage(filePath, stage) {
  let parsed;
  try {
    parsed = JSON.parse(readFileSync(filePath, "utf8"));
  } catch {
    return false;
  }
  return Boolean(parsed) && typeof parsed === "object" && !Array.isArray(parsed) && typeof parsed.stage === "string" && parsed.stage !== stage;
}

// The single engine-CLI invocation ruling 1 asks for, per stage: spawn
// dev-flow-exit.mjs in --verification-only --json mode (never the plain
// exit-code mode — this projection must work on an in-progress trajectory,
// not only a fully-adjudicated one) and return its parsed `rounds`/
// `diagnostics`. A spawn failure, an unparseable/empty stdout (the CLI's
// own usage/parse-error path prints plain text to stderr, never JSON —
// harmon-devkit#1001 item 2: this is exactly the "truncated/malformed
// retained JSON" case that must surface as evidence-indeterminate rather
// than a raw crash), or an indeterminate outcome are all reported back as
// one `error` string for the caller to fold into an EvidenceError. An
// indeterminate result's additive `code` field (harmon-devkit#1001, review
// round 1) is passed through alongside `error` so the caller can recognize
// one specific, EXPECTED indeterminate condition ("review requested while
// challenge is still active") without string-matching `error`'s free text.
function invokeExitScriptVerificationOnly(exitScriptPath, { runDir, stage, policyPath, rigor, currentHead, repoRoot, ledgerDir }) {
  const argv = [
    exitScriptPath, "--run", runDir, "--stage", stage, "--policy", policyPath,
    "--current-head", currentHead, "--repo-root", repoRoot, "--verification-only", "--json",
  ];
  for (const [flag, file] of [["--history", `history.${stage}.json`], ["--heads", "heads.json"]]) {
    const source = path.join(ledgerDir, file);
    if (existsSync(source)) argv.push(flag, source);
  }
  if (rigor) argv.push("--rigor", rigor);
  const result = spawnSync(process.execPath, argv, { encoding: "utf8", maxBuffer: MAX_SYNC_BUFFER_BYTES });
  if (result.error) {
    return { error: `could not exec exit script: ${result.error.message}` };
  }
  let parsed = null;
  try {
    parsed = JSON.parse(result.stdout);
  } catch {
    // parsed stays null — handled below exactly like an execution failure.
  }
  if (parsed === null || typeof parsed !== "object") {
    return { error: (result.stderr || result.stdout || `exit script exited ${result.status} with no parseable output`).trim() };
  }
  if (parsed.outcome === "indeterminate") {
    return { error: `exit script could not verify this trajectory: ${parsed.reason || "indeterminate"}`, code: parsed.code ?? null };
  }
  return { verification: parsed };
}

function loadLocalEvidenceRun(repo, recordRoot, runId, issueNumber, issueComments, markers, untrustedMarkers, asOf, trustedActorIds, effectiveTrustAt, legacyAlsoPresent = false, repoRoot = process.cwd(), exitScriptPath = DEFAULT_EXIT_SCRIPT, commentsFor, { retainedOnly, archivePlans }) {
  const root = realpathSync(recordRoot);
  const runDir = resolveContainedPath(root, path.join(root, runId), `local run directory for ${JSON.stringify(runId)}`, { allowMissing: true });
  const runFileCandidate = path.join(runDir, "run.json");
  if (!existsSync(runFileCandidate)) return { status: "record-missing", runId, issueNumber, markerFacts: markerFacts(markers), runDir };
  const runFile = retainedOnly ? archiveFile(root, runFileCandidate) : resolveContainedPath(root, runFileCandidate, `${runId}/run.json`);

  // harmon-devkit#1001 challenge round 5/7 (P1), confirmed: round 1's
  // snapshot (further down, now folded into this same freeze) only ever
  // protected consistency BETWEEN the two engine invocations — body,
  // localPasses, localAdjudications, and rigor were all still read straight
  // from the LIVE directory, at separate instants, before that copy was
  // even made, and the later blocked-pass re-validation resolved its file
  // path against the live passes/ dir even though the classification that
  // made it "blocked" came from the snapshot. A still-in-progress
  // orchestration can legitimately be writing to this exact directory while
  // it is harvested, so any of those live reads could disagree with what
  // the engine actually certified. Freeze the whole directory FIRST —
  // before body is even parsed — and derive every local read for the rest
  // of this function from that one frozen copy.
  const engineSnapshotDir = mkdtempSync(path.join(tmpdir(), "dev-flow-stats-snapshot-"));
  try {
    let runBytes, body;
    try {
      runBytes = readFileSync(runFile, "utf8");
      body = JSON.parse(runBytes);
    } catch (err) {
      if (!(err instanceof SyntaxError || err.syscall)) throw err;
      throw new EvidenceError(`${runFile} is not readable JSON: ${err.message}`);
    }
    writeFileSync(path.join(engineSnapshotDir, "run.json"), runBytes);
    // Byte-for-byte, unconditionally, exactly as round 2 established for
    // the engine's own consumption — a malformed file must still reach
    // whatever later reads it (this function's own `localPasses`/
    // `localAdjudications`, or the per-stage engine snapshots built from
    // this copy below) unchanged, so it fails closed instead of vanishing.
    function copySnapshotInput(relative, source = path.join(runDir, relative)) {
      if (retainedOnly) source = archiveFile(runDir, source);
      copyFileSync(source, path.join(engineSnapshotDir, relative));
    }
    for (const directory of ["passes", "adjudications"]) {
      const source = path.join(runDir, directory);
      mkdirSync(path.join(engineSnapshotDir, directory), { recursive: true });
      if (!existsSync(source)) continue;
      for (const file of readdirSync(source)) {
        if (file.endsWith(".json")) copySnapshotInput(path.join(directory, file));
      }
    }
    // Freeze policy and optional provenance with the snapshot. Stage-less
    // history.json has no stage binding and is never consumed.
    for (const file of ["policy.json", "history.challenge.json", "history.review.json", "heads.json"]) {
      const candidate = path.join(runDir, file);
      if (!existsSync(candidate)) continue;
      const source = file === "policy.json" ? candidate : resolveContainedPath(runDir, candidate, `${runId}/${file} (selected run)`);
      copySnapshotInput(file, source);
    }

    // Check only the containers we must unpack for canonical validation.
    // Validate nested values before reconstruction or timestamp coercion.
    if (!body || typeof body !== "object" || Array.isArray(body)) throw new EvidenceError(`${runFile} must contain a run object`);
    if (typeof body.run_id !== "string") throw new EvidenceError(`${runFile} must declare a string run_id`);
    if (body.run_id !== runId) throw new EvidenceError(`${runFile} declares run_id ${JSON.stringify(body.run_id)}, expected ${runId}`);
    // Raw, un-trust-bearing directory listings — see the block comment above
    // readLocalJsonEntries. Read once, used both to feed the engine CLI below
    // and for artifact coverage across every role afterward. Sourced from the
    // frozen snapshot (harmon-devkit#1001 challenge round 5/7), not runDir.
    const localPasses = readLocalJsonEntries(path.join(engineSnapshotDir, "passes"));
    const localAdjudications = readLocalJsonEntries(path.join(engineSnapshotDir, "adjudications"));
    const localPassFileByName = new Map(localPasses.map((p) => [p.name, p.file]));

    // Canonical run-record schema validation is unchanged from before this
    // lane: it spawns validate-result-schemas.mjs directly (a different
    // script from the exit engine) and was never part of the imported-helper
    // trajectory assembly this redesign replaces.
    const engineTmp = mkdtempSync(path.join(tmpdir(), "dev-flow-stats-exit-"));
    try {
      const canonicalRunFile = path.join(engineTmp, "run-record.json");
      const { receipts: _receipts, slot_failures: _slotFailures, ...canonicalRun } = body;
      for (const field of ["stage_transitions", "interventions", "settlements"]) {
        if (!Array.isArray(canonicalRun[field]) || canonicalRun[field].some((entry) => !entry || typeof entry !== "object" || Array.isArray(entry))) {
          throw new EvidenceError(`${runFile} contains malformed ${field}`);
        }
        canonicalRun[field] = canonicalRun[field].map(({ seq: _seq, digest: _digest, prev_digest: _previous, ...entry }) => entry);
      }
      let serialized;
      try {
        serialized = JSON.stringify(canonicalRun);
      } catch (error) {
        if (!(error instanceof RangeError)) throw error;
        throw new EvidenceError(`${runFile} exceeds JSON serialization limits`);
      }
      writeFileSync(canonicalRunFile, serialized);
      const runValidationArgs = ["run", canonicalRunFile];
      // --receipts now requires the bound file to carry a receipts array
      // (harmon-devkit#1000): bind strictly only when this record actually has
      // one, and fall back to the validator's plain-run mode otherwise, same as
      // any other caller that omits --receipts.
      if (Array.isArray(body.receipts)) runValidationArgs.push("--receipts", path.join(engineSnapshotDir, "run.json"));
      runValidationArgs.push("--receipt");
      if (localAdjudications.length === 0) {
        runValidationArgs.push("--no-adjudications");
      } else {
        for (const adjudication of localAdjudications) {
          runValidationArgs.push("--adjudication", adjudication.file);
        }
      }
      runExitValidator(runValidationArgs, `${runId}/run.json`);
    } finally {
      rmSync(engineTmp, { recursive: true, force: true });
    }

    // A retained local directory has no historical snapshot semantics. GitHub
    // marker visibility still selects/authenticates the run at the requested
    // cutoff, but once selected its local state is explicitly current-state.
    const state = reconstructAsOf(body, null, body.started_at);
    const cutoff = asOf ? Date.parse(asOf) : Infinity;
    const fetchedDestinations = new Set(["issue"]);
    const fetchedComments = issueComments.map((comment) => ({ ...comment, _fetchedFrom: "issue" }));
    const allMarkers = markers.map((observed) => ({ ...observed, comment: { ...observed.comment, _fetchedFrom: "issue" } }));
    const allUntrustedMarkers = untrustedMarkers.map((observed) => ({ ...observed, comment: { ...observed.comment, _fetchedFrom: "issue" } }));
    if (body.pr && Number.isInteger(body.pr.number) && body.pr.number > 0) {
      // repos/{repo}/issues/{n}/comments succeeds for a PLAIN issue too — it
      // is the generic issue-comments endpoint, and GitHub treats a PR as an
      // issue under the hood. Without checking that this number actually
      // names a pull request, a run record whose pr.number was corrupted (or
      // tampered) to point at an ordinary issue would have that issue's
      // comments silently trusted as PR-destination evidence.
      if (!isActuallyPullRequest(repo, body.pr.number)) {
        throw new EvidenceError(`local run record's pr.number ${body.pr.number} does not name a pull request in ${repo} — the generic issue-comments endpoint would otherwise accept a plain issue's comments as PR evidence`);
      }
      const prComments = commentsFor(body.pr.number);
      fetchedComments.push(...prComments.map((comment) => ({ ...comment, _fetchedFrom: "pr" })));
      const prSummaries = collectTrustedEvidenceSummaries(prComments, runId, { trustedActorIds, asOf: null, fetchedFrom: "pr" });
      allMarkers.push(...prSummaries.trusted.map((observed) => ({ ...observed, comment: { ...observed.comment, _fetchedFrom: "pr" } })));
      allUntrustedMarkers.push(...prSummaries.untrusted.map((observed) => ({ ...observed, comment: { ...observed.comment, _fetchedFrom: "pr" } })));
      fetchedDestinations.add("pr");
    }
    const visitedStages = new Set((state.stage_transitions || []).map((transition) => transition.stage));
    const authenticatedMarkers = allMarkers.filter((observed) => visitedStages.has(observed.marker.stage));
    // Demoted for naming a stage this run never transitioned into — a
    // structural anomaly in the MARKER, not evidence the author is untrusted
    // (harmon-devkit#1001 item 7: this must not read as a forged author).
    allUntrustedMarkers.push(...allMarkers.filter((observed) => !visitedStages.has(observed.marker.stage)).map((observed) => ({ ...observed, reason: "absent-stage" })));
    // created_at alone is not enough: a GitHub comment can be edited after
    // posting, and the API always returns its CURRENT (possibly-edited) body
    // — so a marker created before the cutoff but edited after it would be
    // admitted here from content that did not exist "as of" the cutoff.
    // isCommentVisibleAsOf falls back to created_at when updated_at is
    // missing/unparseable, rather than treating that as automatically
    // visible.
    const visibleMarkers = authenticatedMarkers.filter((observed) => isCommentVisibleAsOf(observed.comment, cutoff));
    if (visibleMarkers.length === 0) return { status: "no-current-evidence" };
    const hasIssueBinding = visibleMarkers.some((observed) => observed.marker.dest === "issue") || issueNumberFromRunId(runId) === issueNumber;
    if (!hasIssueBinding && visibleMarkers.some((observed) => observed.marker.dest === "pr")) {
      return { status: "indeterminate", runId, issueNumber, unverifiedPrOnly: true, reason: `PR-only evidence for noncanonical run ${JSON.stringify(runId)} is unverified for issue #${issueNumber}; an authenticated issue marker or canonical run-id issue binding is required` };
    }
    const registrationIds = new Set();
    for (const entry of body.evidence_comments) {
      const id = String(entry && entry.id);
      if (registrationIds.has(id)) throw new EvidenceError(`local run record repeats evidence comment id ${JSON.stringify(id)}`);
      registrationIds.add(id);
    }
    const registrations = new Map(body.evidence_comments.map((entry) => [String(entry.id), entry]));
    const observedById = new Map(fetchedComments.map((comment) => [String(comment.id), comment]));
    const unverifiedEvidenceDestinations = new Set();
    for (const entry of body.evidence_comments) {
      const destination = entry && entry.marker && entry.marker.destination;
      if (!fetchedDestinations.has(destination)) {
        unverifiedEvidenceDestinations.add(destination);
      } else if (!observedById.has(String(entry.id))) {
        throw new EvidenceError(`local run record registers evidence comment ${entry.id}, but that comment was not observed — deleted-entry tampering`);
      }
    }
    // A migration can retain both current summary markers and legacy fenced
    // evidence comments. Presence is checked across both grammars; legacy
    // registrations additionally retain their historical per-write trust rule.
    const runRecordAuthorIds = new Set(authenticatedMarkers
      .filter((observed) => observed.marker.grammar === "dev-flow-v2-evidence")
      .map((observed) => observed.actorId));
    if (runRecordAuthorIds.size !== 1) {
      throw new EvidenceError(`${runId} current evidence does not identify exactly one run-record author`);
    }
    const [runRecordAuthorId] = runRecordAuthorIds;
    for (const entry of body.evidence_comments) {
      const comment = observedById.get(String(entry.id));
      if (!comment) continue;
      // Legacy discovery accepts a marker only from the first line. Apply the
      // same boundary here so quoting or moving a registered marker is
      // tampering even though its separately-digested fenced payload survived.
      const firstLine = (comment.body || "").split(/\r?\n/, 1)[0];
      const marker = parseEvidenceSummaryMarker(comment.body || "") || parseMarker(firstLine);
      if (!marker || marker.kind !== "evidence" || marker.runId !== runId) {
        throw new EvidenceError(`local run record does not authenticate evidence comment ${entry.id}`);
      }
      const actorId = commentActorId(comment);
      const isCurrentMarker = marker.grammar === "dev-flow-v2-evidence";
      const trusted = isCurrentMarker
        ? trustedActorIds.has(actorId)
        : effectiveTrustAt(comment.created_at).has(actorId);
      const listed = entry.marker;
      const legacyPayload = isCurrentMarker ? null : fencedPayloadText(comment.body || "");
      const expectedDigest = isCurrentMarker ? payloadDigest(comment.body || "") : (legacyPayload === null ? null : payloadDigest(legacyPayload));
      if (!trusted || (!isCurrentMarker && actorId !== runRecordAuthorId) || !isStrictPositiveIntegerActorId(entry.author_actor_id) || actorId !== entry.author_actor_id || entry.digest !== expectedDigest ||
          marker.dest !== comment._fetchedFrom || !listed || listed.run_id !== runId || listed.stage !== marker.stage ||
          listed.destination !== marker.dest || listed.round !== marker.round || listed.sequence !== marker.seq) {
        throw new EvidenceError(`local run record does not authenticate evidence comment ${entry.id}`);
      }
    }
    for (const observed of authenticatedMarkers) {
      const entry = registrations.get(String(observed.comment.id));
      const listed = entry && entry.marker;
      if (observed.marker.dest !== observed.comment._fetchedFrom || !entry || !isStrictPositiveIntegerActorId(entry.author_actor_id) || entry.author_actor_id !== observed.actorId || entry.digest !== payloadDigest(observed.comment.body || "") ||
          !listed || listed.run_id !== runId || listed.stage !== observed.marker.stage || listed.destination !== observed.marker.dest ||
          listed.round !== observed.marker.round || listed.sequence !== observed.marker.seq) {
        throw new EvidenceError(`local run record does not authenticate evidence comment ${observed.comment.id}`);
      }
    }
    assertEvidenceMarkerSequenceContiguity(body.evidence_comments, `${runId} registered evidence`);
    assertEvidenceMarkerSequenceContiguity(visibleMarkers, `${runId} visible evidence`);

    // Only a bound, authenticated snapshot can contribute an escape. A PR
    // probe on another issue has already returned as unverified above.
    state.escape = body.escaped_defects?.findLast((entry) => Date.parse(entry.at) <= cutoff) ?? null;
    if (state.escape) {
      const owner = archiveOwner(root, runId, body.pr, archivePlans);
      if ((owner.repo && owner.repo !== repo.toLowerCase()) || (owner.issue && owner.issue !== issueNumber)) {
        throw new EvidenceError("escape ownership conflicts with the requested repository or issue");
      }
    }

    // ONE dev-flow-exit.mjs CLI invocation per confidence stage, unconditionally,
    // whenever this run directory exists at all (harmon-devkit#1001 ruling 1) —
    // replacing the loadRunDir/validateReceipts/validateAdjudicationSchema/
    // assembleLogicalRounds/applyVerification sequence this file used to call
    // directly. The engine is invoked once per confidence stage unconditionally:
    // loadRunDir (inside every invocation) loads and parses every file under
    // passes/ and adjudications/ regardless of --stage, so a malformed file
    // anywhere is always caught, and validateReceipts (not stage-scoped either)
    // always runs too, closing round 2's deferred finding #3 (no receipt
    // validation for a run whose only evidence is some other role entirely)
    // as a side effect.
    const localSlotFailures = Array.isArray(body.slot_failures) ? body.slot_failures : [];
    // harmon-devkit#1001 challenge round 6/7 (P2), confirmed and fixed: this
    // used to hardcode process.cwd(), ignoring the already-accepted,
    // already-validated --repo-root flag the --replay path respects (and
    // failing when invoked from a repository subdirectory even without the
    // flag) — repoRoot is now threaded in from the CLI's own resolution.
    const policyPath = path.join(repoRoot, ".devflow.toml");
    if (!existsSync(policyPath)) {
      throw new EvidenceError(`local-record trajectory requires the exit engine's policy at ${policyPath}, which does not exist`);
    }
    const rigor = recordedRigorLevel(engineSnapshotDir);
    const recordedRounds = recordedRoundsPolicy(engineSnapshotDir);
    const engineRoundsByStage = new Map();
    const authorizedCeilings = {};
    if (recordedRounds) {
      for (const stage of ["challenge", "review"]) {
        const ceiling = authorizedCeiling(body, stage, recordedRounds[stage]);
        if (ceiling > recordedRounds[stage]) authorizedCeilings[stage] = ceiling;
      }
    }
    // Integration's spend is not measured here, but its recorded permission
    // can be disclosed without inventing a cycle count.
    const integrationCap = recordedRounds?.integration;
    const integrationCeiling = authorizedCeiling(body, "integration", integrationCap);
    if (integrationCeiling > integrationCap) authorizedCeilings.integration = integrationCeiling;
    const diagnostics = [];
    const seenDiagnostics = new Set();
    // harmon-devkit#1001 challenge round 5/7 (P1), confirmed: the engine's
    // own orphan-adjudication check (assembleLogicalRounds) is not
    // stage-scoped — it rejects the WHOLE trajectory the instant ANY
    // adjudication in the directory names a round no pass could ever
    // satisfy. An integrator envelope's payload carries integration_round,
    // never stage/round, so it can never satisfy that check — meaning a
    // genuinely valid integration-round adjudication, sitting beside real
    // challenge/review evidence or entirely alone, made EVERY confidence-
    // stage invocation indeterminate. That is the ordinary shape for any
    // run that has actually reached integration, not an edge case. The
    // pre-redesign code avoided this by filtering adjudications to
    // challenge/review before calling assembleLogicalRounds directly;
    // restore the same filtering here, per invocation, by giving each
    // stage's engine snapshot ONLY that stage's own adjudications (passes
    // and run.json are unaffected — validateReceipts still sees every pass
    // regardless of stage). A file that fails to parse, or parses without a
    // readable .stage string, is copied through to EVERY stage unchanged,
    // so the engine's own fail-closed rejection still applies to it exactly
    // as it would on the unfiltered directory.
    for (const stage of ["challenge", "review"]) {
      const stageSnapshotDir = mkdtempSync(path.join(tmpdir(), `dev-flow-stats-stage-${stage}-`));
      try {
        copyFileSync(path.join(engineSnapshotDir, "run.json"), path.join(stageSnapshotDir, "run.json"));
        mkdirSync(path.join(stageSnapshotDir, "passes"), { recursive: true });
        for (const file of readdirSync(path.join(engineSnapshotDir, "passes")).filter((f) => f.endsWith(".json"))) {
          copyFileSync(path.join(engineSnapshotDir, "passes", file), path.join(stageSnapshotDir, "passes", file));
        }
        mkdirSync(path.join(stageSnapshotDir, "adjudications"), { recursive: true });
        for (const file of readdirSync(path.join(engineSnapshotDir, "adjudications")).filter((f) => f.endsWith(".json"))) {
          const src = path.join(engineSnapshotDir, "adjudications", file);
          if (adjudicationNamesOtherStage(src, stage)) continue;
          copyFileSync(src, path.join(stageSnapshotDir, "adjudications", file));
        }
        // A stage with no local evidence of its own has no round to be
        // ancestry-sensitive about (computeVerdict short-circuits to
        // outcome:"continue"/"no_rounds_yet" before ancestry is ever
        // consulted when there are zero rounds), so an all-zero placeholder
        // is safe here specifically — never for a stage that has real
        // rounds, which still uses its own genuine head below.
        let currentHead = currentHeadForLocalStage(localPasses, localAdjudications, localSlotFailures, stage) ?? "0".repeat(40);
        let { verification, error, code } = invokeExitScriptVerificationOnly(exitScriptPath, {
          runDir: stageSnapshotDir, stage, policyPath, rigor, currentHead, repoRoot, ledgerDir: engineSnapshotDir,
        });
        // Integration cycle 5 (P2), confirmed and fixed: the naive currentHead
        // above is picked from RAW local pass/adjudication/slot-failure
        // entries (currentHeadForLocalStage), unfiltered by the engine's own
        // validation (receipt-backing, run_id, schema) — an invalid later
        // round (an unreceipted or wrong-run pass, say) could still win the
        // "highest round" naive guess, poisoning ancestry-based retention for
        // an otherwise-valid earlier round. Correct it from the engine's OWN
        // validated trajectory rather than re-implementing validation here:
        // if none of the returned rounds' own reviewed_head matches the naive
        // guess, re-derive from the highest VALIDATED round's real head and
        // ask again. The common case (naive guess already matches real
        // evidence) costs nothing extra — only a genuine mismatch pays for a
        // second invocation.
        if (!error && Array.isArray(verification.rounds) && verification.rounds.length > 0) {
          const validated = verification.rounds;
          const naiveGuessValidated = validated.some((r) => r.reviewed_head === currentHead);
          if (!naiveGuessValidated) {
            // Integration cycle 6 (P2), confirmed and fixed: the highest
            // validated round is not necessarily the most useful one to
            // correct to — a legitimate terminal `capped/finder_unavailable`
            // round may carry no head at all (slot_failures[].head is
            // optional), and blindly taking `validated[length-1]` picked
            // that null/undefined value, failing the type guard below and
            // silently keeping the ORIGINAL poisoned naive head instead of
            // falling back to an earlier complete round's own real head.
            // Search backward for the newest round that actually has one.
            let correctedHead = null;
            for (let i = validated.length - 1; i >= 0; i--) {
              const candidate = validated[i].reviewed_head;
              if (typeof candidate === "string" && candidate.length > 0) {
                correctedHead = candidate;
                break;
              }
            }
            if (correctedHead && correctedHead !== currentHead) {
              currentHead = correctedHead;
              ({ verification, error, code } = invokeExitScriptVerificationOnly(exitScriptPath, {
                runDir: stageSnapshotDir, stage, policyPath, rigor, currentHead, repoRoot, ledgerDir: engineSnapshotDir,
              }));
            }
          }
        }
        if (error) {
          // harmon-devkit#1001 review round 1 (P1), confirmed and fixed: a
          // run genuinely still in progress on challenge, never yet having
          // reached review, is the ordinary, common case, not corruption —
          // and reporting the whole run indeterminate over it threw away
          // challenge's own perfectly good trajectory alongside it.
          // Recognized only via the engine's additive `code` field (never by
          // re-deriving the receipt-sequence check ourselves, which would
          // reintroduce exactly the "re-implement pieces of the engine's own
          // logic" pattern this whole redesign exists to eliminate) — review
          // is reported as not yet started, nothing else changes.
          //
          // Integration cycle 2, confirmed and fixed: the engine itself now
          // narrows this guard to exactly that case (review never entered).
          // Where review DID run before challenge was re-entered (a
          // remediation loop), the engine's verification-only projection
          // returns review's retained rounds directly instead of this error
          // — falling through to the ordinary assignment below, never
          // through this branch at all. This branch is therefore unreachable
          // for a genuine re-entry, and stays correct with no change of its
          // own beyond this comment; the fixture proving it lives in
          // test-dev-flow-stats.sh.
          if (stage === "review" && code === "stage-not-active") {
            engineRoundsByStage.set("review", []);
            continue;
          }
          // A malformed/truncated retained artifact, an over-cap trajectory,
          // or any other reason the engine cannot certify this record all
          // surface through the SAME structured "indeterminate" contract
          // inside invokeExitScriptVerificationOnly — translated here to
          // evidence-indeterminate rather than a raw crash (item 2).
          throw new EvidenceError(`local-record trajectory for ${stage}: ${error}`);
        }
        // Integration cycle 5 (P2), confirmed and fixed: recordedRoundsPolicy
        // (this run's own retained caps) and the engine's additive
        // resolved_rounds (what it actually resolved for THIS invocation)
        // must agree — a .devflow.toml edit since dispatch must never be
        // silently substituted for the policy the run actually executed
        // under, in either direction (tightened: falsely indeterminate;
        // loosened: falsely accepts extra rounds). Absent on either side
        // (an older/hand-built record, or a fixture that predates this
        // additive field) skips the check rather than forcing it.
        if (recordedRounds && verification.resolved_rounds) {
          const drift = ROUNDS_POLICY_KEYS.filter((key) => recordedRounds[key] !== verification.resolved_rounds[key]);
          if (drift.length > 0) {
            throw new EvidenceError(
              `local-record trajectory for ${stage}: resolved rounds policy has drifted since this run's dispatch — retained ${JSON.stringify(recordedRounds)}, engine resolved ${JSON.stringify(verification.resolved_rounds)}`,
            );
          }
        }
        engineRoundsByStage.set(stage, Array.isArray(verification.rounds) ? verification.rounds : []);
        if (recordedRounds) {
          const ceiling = assertAuthorizedCeilingProjection(body, stage, recordedRounds[stage], verification.authorized_ceiling);
          if (ceiling !== undefined) authorizedCeilings[stage] = ceiling;
        } else if (verification.authorized_ceiling !== undefined) {
          authorizedCeilings[stage] = verification.authorized_ceiling;
        }
        // validateReceipts (inside the spawned process) is not itself stage-
        // scoped — it validates every pass on disk regardless of --stage — so
        // two successful invocations report byte-identical diagnostics for
        // anything outside the stage under computation. Dedup by (pass, reason)
        // rather than concatenating.
        for (const d of Array.isArray(verification.diagnostics) ? verification.diagnostics : []) {
          const key = JSON.stringify([d.pass, d.reason]);
          if (seenDiagnostics.has(key)) continue;
          seenDiagnostics.add(key);
          diagnostics.push(d);
          // A rejected PASS is ordinary trajectory noise (an earlier retry,
          // a stale artifact) and stays merely diagnosed. A rejected
          // ADJUDICATION is different: the engine still returns a
          // successful verification-only projection around it (its
          // pre_adjudication/round-assembly logic just drops the
          // document), so accepting that projection here would silently
          // report `status: ok` with the round unadjudicated — corrupt
          // retained evidence read as an ordinary unadjudicated round.
          // Before this redesign, loadLocalEvidenceRun threw directly on
          // this same rejection; restore that fail-closed contract now
          // that the engine's own diagnostic discriminates it via
          // `subject`. Integration cycle 3, confirmed.
          if (d.subject === "adjudication" && d.level === "reject") {
            throw new EvidenceError(`exit engine rejected adjudication ${d.pass}: ${d.reason}`);
          }
        }
      } finally {
        rmSync(stageSnapshotDir, { recursive: true, force: true });
      }
    }

    // harmon-devkit#1001 item 10: the blocked-pass count must reflect only
    // receipt-backed attempts — a stale or never-dispatched blocked envelope
    // sitting on disk with no matching "pass" receipt must not inflate it.
    // The engine's own `blocked_passes` is deliberately unfiltered (its
    // header comment: "this module has no opinion on that"); restricting it
    // to receipt-backed names is this harvester's own concern.
    const receiptBackedNames = new Set(
      (Array.isArray(body.receipts) ? body.receipts : [])
        .filter((r) => r && r.kind === "pass" && typeof r.file === "string")
        .map((r) => r.file),
    );

    // harmon-devkit#1001 item 11: grouped from the CUTOFF-VISIBLE marker set,
    // not merely the authenticated one — an authenticated marker posted after
    // an --as-of cutoff must not leak a later round into a historical read.
    const byRound = new Map();
    for (const observed of visibleMarkers.filter(({ marker }) => marker.dest === "issue" && marker.round !== null)) {
      const key = `${observed.marker.stage}|${observed.marker.round}`;
      const group = byRound.get(key) || [];
      group.push(observed);
      byRound.set(key, group);
    }

    // Schema-validated independent of marker coverage below — a blocked pass
    // is worth validating even for a round this run's authenticated GitHub
    // markers never mention, exactly as before this lane (the original
    // validated every blockedConfidencePasses entry unconditionally, ahead of
    // and independent from the marker/round matching loop).
    //
    // Integration Codex cycle 1 (P2), confirmed and fixed: this used to be
    // built only from engineRoundsByStage's round.blocked_passes — but
    // validateReceipts (inside the engine) rejects `status !== "completed"`
    // BEFORE its run_id/schema checks, so a blocked pass never becomes part
    // of any valid pass the engine groups into a round; a round whose ONLY
    // artifact is a blocked pass therefore gets no round object from the
    // engine at all, and its blocked pass was silently never validated.
    // Scan the local pass files directly instead — every receipt-backed
    // envelope with status "blocked" naming a confidence stage/round is
    // validated regardless of whether the engine ever emitted a round for
    // it, restoring the unconditional parity the comment above already
    // claimed.
    // Integration Codex cycle 4 (P2 x2), confirmed and fixed: this single
    // predicate now governs both what gets VALIDATED and what gets COUNTED,
    // but the two questions are answered separately (see each call site) —
    // conflating them either dropped validation for an unreceipted envelope
    // (4015233883: schema/run-binding checks below never ran for it, so a
    // malformed or wrong-run_id blocked envelope with no receipt could still
    // slip through as "never checked") or let an unvalidated engine
    // round.blocked_passes entry get counted on receipt-backing alone
    // (4015233886: the engine's own blocked_passes list carries no role
    // opinion, so a wrong-role — e.g. integrator — envelope receipted for a
    // review round counted as blocked review evidence without ever passing
    // this predicate at all).
    // Integration cycle 6 (P2), confirmed and fixed: isConfidenceBlockedEnvelope
    // below requires a well-formed `payload` before it will even look at an
    // envelope — a receipted `status: "blocked"`/`role: "reviewer"` envelope
    // with a missing or null `payload` failed that check and was silently
    // excluded from `blockedPassesToValidate` entirely, so a malformed
    // confidence-role blocked result was never validated and never reported
    // as a problem. isBlockedConfidenceRole selects on the two fields that
    // are reliably present on ANY envelope worth validating (status, role);
    // it is the VALIDATION-selection predicate specifically so a malformed
    // payload reaches runExitValidator (the schema validator) and is
    // rejected there, on its own terms, rather than being filtered out
    // beforehand by a predicate standing in for that same check.
    // isConfidenceBlockedEnvelope stays strict — the per-round COUNTING call
    // site below genuinely needs a well-formed payload.stage/round to know
    // which round an entry belongs to, and every receipt-backed entry it
    // could possibly count has already passed through the validation loop
    // just below (which throws on anything malformed), so nothing reaches
    // it unvalidated.
    function isBlockedConfidenceRole(envelope) {
      return Boolean(envelope && envelope.status === "blocked" && (envelope.role === "challenger" || envelope.role === "reviewer"));
    }
    function isConfidenceBlockedEnvelope(envelope) {
      return Boolean(
        isBlockedConfidenceRole(envelope) &&
          envelope.payload &&
          (envelope.payload.stage === "challenge" || envelope.payload.stage === "review") &&
          Number.isInteger(envelope.payload.round),
      );
    }
    // VALIDATE every matching local envelope, receipted or not — receipt
    // status decides only whether it is later COUNTED/reported (below), never
    // whether corrupt retained evidence gets checked at all.
    const blockedPassesToValidate = localPasses.filter((entry) => isBlockedConfidenceRole(entry.content));
    for (const pass of blockedPassesToValidate) {
      const file = localPassFileByName.get(pass.name);
      if (!file) continue; // the engine can only ever name a file it read from this same passes/ dir
      runExitValidator(
        ["envelope", file, "--run-id", body.run_id, "--initiated-by", body.initiated_by],
        `blocked pass ${pass.name}`,
      );
    }

    const rounds = [];
    for (const stage of ["challenge", "review"]) {
      for (const round of engineRoundsByStage.get(stage) || []) {
        const key = `${stage}|${round.round}`;
        const group = byRound.get(key);
        if (!group) continue;
        // Reported blocked evidence is validated blocked evidence: the
        // validation loop above already throws on any receipt-backed entry
        // that fails isConfidenceBlockedEnvelope's own schema/role/stage
        // shape (via the exit-validator run on every matching local file),
        // so requiring the SAME predicate here — plus this round's own
        // stage, since the engine's blocked_passes carries no such opinion
        // — means nothing reaches this list unvalidated.
        const blockedPasses = (round.blocked_passes || []).filter(
          (entry) =>
            isConfidenceBlockedEnvelope(entry.envelope) &&
            entry.envelope.payload.stage === stage &&
            receiptBackedNames.has(entry.name),
        );
        const findingAttributions = round.findings.length === 0 ? null : round.findings.map((finding) => ({
          id: finding.id,
          provenance: finding.verified_provenance,
          provenance_status: finding.provenance_status,
          fingerprint: finding.verified_fingerprint,
          fingerprint_status: finding.fingerprint_status,
        }));
        rounds.push({
          stage,
          dest: "issue",
          round: round.round,
          payload: {
            passes: (round.passes || []).map((entry) => entry.envelope),
            blockedPasses: blockedPasses.map((entry) => entry.envelope),
            adjudication: round.adjudication || null,
            findingAttributions,
            incomplete: round.status !== "complete",
          },
          commentIds: group.map((entry) => entry.comment.id),
        });
        byRound.delete(key);
      }
    }

    // harmon-devkit#1001 challenge round 1 (P1), confirmed: building coverage
    // from raw, engine-unvalidated files let a marker whose only backing pass
    // the engine REJECTED (e.g. "stage was not active when this pass
    // arrived") still read as covered — the raw file's own payload.stage/
    // round satisfied this set even though assembleLogicalRounds never
    // admitted it, so the round silently vanished from the final `rounds`
    // projection instead of failing closed. For challenge/review, coverage
    // now means the engine's own trajectory actually produced this round
    // (complete or a recognized incomplete/slot-failure round alike) — never
    // a raw file's own unverified claim. Integration is the one exception:
    // the engine's confidence-stage trajectory never reports on that role at
    // all, so raw file presence remains its only available coverage signal.
    const artifactRoundKeys = new Set();
    for (const stage of ["challenge", "review"]) {
      for (const round of engineRoundsByStage.get(stage) || []) {
        artifactRoundKeys.add(`${stage}|${round.round}`);
      }
    }
    for (const pass of localPasses) {
      const envelope = pass.content;
      if (envelope.role !== "integrator") continue;
      const payload = envelope.payload || {};
      if (Number.isInteger(payload.integration_round)) artifactRoundKeys.add(`integration|${payload.integration_round}`);
    }
    for (const adjudication of localAdjudications) {
      const stage = adjudication.content.stage;
      if (stage === "challenge" || stage === "review") continue; // engine-validated coverage above is authoritative for these
      if (typeof stage === "string" && Number.isInteger(adjudication.content.round)) {
        artifactRoundKeys.add(`${stage}|${adjudication.content.round}`);
      }
    }
    for (const slotFailure of localSlotFailures) {
      if (slotFailure.stage === "challenge" || slotFailure.stage === "review") continue; // ditto
      if (typeof slotFailure.stage === "string" && Number.isInteger(slotFailure.round)) {
        artifactRoundKeys.add(`${slotFailure.stage}|${slotFailure.round}`);
      }
    }
    const missingMarkerKey = [...byRound.keys()].find((key) => !artifactRoundKeys.has(key));
    if (missingMarkerKey) {
      const [stage, round] = missingMarkerKey.split("|");
      throw new EvidenceError(`record-missing: authenticated ${stage} round ${round} marker group has no retained pass, adjudication, or slot failure`);
    }
    const unreceiptedPassFiles = diagnostics
      .filter((entry) => entry.reason === "no receipt entry for this pass in run.receipts")
      .map((entry) => entry.pass);

    // harmon-devkit#1001 item 6: a mixed-format run can carry legacy-grammar
    // evidence comments that were never registered at all — markedComments'
    // own fenced-payload requirement means this can only ever match the
    // legacy grammar (a current dev-flow-v2-evidence marker has no fenced
    // JSON block), so this never double-reports what collectTrustedEvidenceSummaries
    // already classified above. Classified with the SAME orphan/forgery rule
    // the GitHub-comment harvest path uses, instead of the record simply
    // being reported as if no such comments existed.
    //
    // harmon-devkit#1001 challenge round 5/7 (P2), confirmed and fixed: this
    // used to check only created_at, unlike visibleMarkers above (now
    // isCommentVisibleAsOf) which also falls back through updated_at — a
    // legacy comment edited after an --as-of cutoff could leak a post-cutoff
    // orphan/forgery finding into a historical read. Reuse the same helper.
    const listedIdsNumeric = new Set(body.evidence_comments.map((entry) => Number(entry.id)));
    const { trusted: legacyOrphans, forged: legacyForged } = findOrphanEvidence(
      fetchedComments.filter((comment) => isCommentVisibleAsOf(comment, cutoff)),
      { runId, runRecordAuthorId, listedIds: listedIdsNumeric, effectiveTrustAt },
    );

    // harmon-devkit#1001 item 7: a marker demoted for "wrong destination" or
    // "absent stage" is a structural anomaly in the MARKER, not evidence its
    // author is untrusted — keep it out of forged_comments (which claims a
    // forged AUTHOR) and report it under its own tampering label instead.
    const forged = [...allUntrustedMarkers.filter((observed) => observed.reason === "untrusted-actor"), ...legacyForged];
    const tampered = allUntrustedMarkers.filter((observed) => observed.reason !== "untrusted-actor");

    // The exit engine does not validate integrator passes. Only
    // receipt-backed envelopes validated for this run contribute to this
    // retained-record grouping; rejected integrators remain diagnostics.
    const integratorsByRound = new Map();
    for (const entry of localPasses) {
      if (entry.content.role !== "integrator" || !receiptBackedNames.has(entry.name)) continue;
      try {
        runExitValidator(
          ["integrator", entry.file, "--run-id", body.run_id, "--initiated-by", body.initiated_by],
          `integrator pass ${entry.name}`,
        );
        const round = entry.content.payload.integration_round;
        const entries = integratorsByRound.get(round) ?? [];
        entries.push(entry);
        integratorsByRound.set(round, entries);
      } catch (error) {
        if (!(error instanceof EvidenceError)) throw error;
        diagnostics.push({ pass: entry.name, level: "reject", reason: error.message });
      }
    }

    const retainedIntegratorPasses = [];
    for (const [round, entries] of integratorsByRound) {
      if (entries.length === 1) {
        retainedIntegratorPasses.push(entries[0].content);
      } else {
        const files = entries.map((entry) => entry.name).sort();
        diagnostics.push({
          level: "reject", passes: files,
          reason: `duplicate integrator passes for integration round ${round}: ${files.join(", ")}`,
        });
      }
    }

    // A receipt proves that this local artifact is immutable, but it does not
    // prove that the run published the corresponding integration round.  Keep
    // every retained receipt in the raw record projection while measuring the
    // authenticated metric only where the same trusted marker names its
    // integration-round coordinate.
    const authenticatedIntegrationRounds = new Set(
      visibleMarkers
        .filter(({ marker }) => marker.stage === "integration" && marker.round !== null)
        .map(({ marker }) => marker.round),
    );
    const authenticatedIntegratorPasses = retainedIntegratorPasses.filter(
      (pass) => authenticatedIntegrationRounds.has(pass?.payload?.integration_round),
    );

    return {
      status: "ok",
      runId,
      issueNumber,
      finderCountsSource: "retained-pass-files",
      record: { body },
      state,
      rounds,
      slotFailures: localSlotFailures,
      slotFailuresUnavailable: false,
      futureAdjudicationFiles: [],
      remediationCap: recordedRounds?.remediation ?? null,
      retainedIntegrationFinderCounts: integrationFinderCounts(retainedIntegratorPasses),
      authenticatedIntegrationFinderCounts: integrationFinderCounts(authenticatedIntegratorPasses),
      authenticatedIntegrationPassCount: authenticatedIntegratorPasses.length,
      localRecordCurrentState: Boolean(asOf),
      trajectoryDiagnostics: diagnostics,
      authorizedCeilings,
      untrusted: legacyOrphans,
      forged,
      tampered,
      unreceiptedPassFiles,
      legacyAlsoPresent,
      unverifiedEvidenceDestinations: [...unverifiedEvidenceDestinations],
    };
  } catch (err) {
    if (err instanceof Refusal || err instanceof UsageError) throw new EvidenceError("invalid escape ownership");
    // A read failure in this retained run is local to its evidence. Propagate
    // failures in the temporary workspace, tools and unrelated code.
    if (err.syscall && err.path?.startsWith(runDir + path.sep) &&
        ["EISDIR", "ENOTDIR", "ENOENT", "EACCES", "EPERM", "ELOOP"].includes(err.code)) {
      throw new EvidenceError(`${runId} cannot read retained evidence: ${err.message}`);
    }
    throw err;
  } finally {
    rmSync(engineSnapshotDir, { recursive: true, force: true });
  }
}

function harvestRunsForIssue(repo, issueNumber, {
  trustedActorIds, asOf, recordDir = null, requestedRunId = null, retainedOnly = false, archivePlans,
  repoRoot = process.cwd(), exitScriptPath = DEFAULT_EXIT_SCRIPT,
  commentsFor = commentReader(repo),
}, issueComments = commentsFor(issueNumber)) {
  const cutoffEpoch = asOf ? Date.parse(asOf) : Infinity;
  const withinCutoff = (comment) => Date.parse(comment.created_at) <= cutoffEpoch;

  // A run-record comment created AFTER the cutoff must not even be
  // discovered — the evidence spec's own scenario ("a new retry starts
  // after the cutoff... neither removes the issue from the earlier cohort
  // nor changes its earlier score") requires it to be as if it did not
  // exist yet, not merely to reconstruct in-flight. Discovery itself, not
  // just round evidence, needs the cutoff filter — challenge round 1,
  // confirmed.
  const summaries = requestedRunId
    ? collectTrustedEvidenceSummaries(issueComments, requestedRunId, { trustedActorIds, asOf, fetchedFrom: "issue" })
    : { trusted: [], untrusted: [] };
  const liveSummaries = requestedRunId && recordDir
    ? collectTrustedEvidenceSummaries(issueComments, requestedRunId, { trustedActorIds, asOf: null, fetchedFrom: "issue" })
    : summaries;
  let currentRun = null;
  if (summaries.trusted.length > 0 && !recordDir) {
    try {
      assertEvidenceMarkerSequenceContiguity(summaries.trusted, `${requestedRunId} visible evidence`);
      currentRun = { status: "evidence-only", runId: requestedRunId, issueNumber, markerFacts: markerFacts(summaries.trusted), untrustedMarkerFacts: markerFacts(summaries.untrusted), legacyAlsoPresent: false };
    } catch (err) {
      if (err instanceof EvidenceError) return [{ status: "indeterminate", runId: requestedRunId, issueNumber, reason: err.message }];
      throw err;
    }
  } else if (requestedRunId && recordDir) {
    const prSelection = summaries.trusted.length === 0
      ? probeLocalPrEvidence(repo, recordDir, requestedRunId, { trustedActorIds, asOf, commentsFor, retainedOnly })
      : { trusted: [], untrusted: [] };
    const selectedByCurrentEvidence = summaries.trusted.length > 0 || prSelection.trusted.length > 0;
    if (!selectedByCurrentEvidence) {
      // Fall through to legacy discovery. Local bytes are not authority to
      // select a current run and therefore are not fully parsed here.
    } else {
      try {
        const effectiveTrustAt = createRegistryTrustResolver(repo, trustedActorIds);
        const loaded = loadLocalEvidenceRun(repo, recordDir, requestedRunId, issueNumber, issueComments, liveSummaries.trusted, liveSummaries.untrusted, asOf, trustedActorIds, effectiveTrustAt, false, repoRoot, exitScriptPath, commentsFor, { retainedOnly, archivePlans });
        if (loaded.status !== "no-current-evidence" && (loaded.status !== "record-missing" || summaries.trusted.length > 0)) currentRun = loaded;
      } catch (err) {
        if (err instanceof EvidenceError) {
          const unverifiedPrOnly = !summaries.trusted.length && issueNumberFromRunId(requestedRunId) === null;
          return [{ status: "indeterminate", runId: requestedRunId, issueNumber, unverifiedPrOnly, reason: err.message }];
        }
        throw err;
      }
    }
  }
  // Escape metrics need only the current record. The cohort pass already
  // harvested all legacy runs once, including any with this same ID.
  if (retainedOnly) return currentRun ? [currentRun] : [];
  if (currentRun && currentRun.status === "record-missing") return [currentRun];

  // Current evidence is resolved before legacy discovery. A malformed legacy
  // record cannot suppress an authenticated current run; when legacy parsing
  // succeeds it contributes only this migration disclosure. With no current
  // evidence, the historical legacy trust path remains unchanged.
  const effectiveTrustAt = createRegistryTrustResolver(repo, trustedActorIds);
  let records;
  try {
    records = findRunRecord(issueComments.filter(withinCutoff), { trustedActorIds, repo, effectiveTrustAt });
  } catch (err) {
    if (currentRun && err instanceof EvidenceError) return [currentRun];
    if (err instanceof EvidenceError) return [{ status: "indeterminate", runId: null, issueNumber, reason: err.message }];
    throw err;
  }
  if (currentRun) {
    currentRun.legacyAlsoPresent = Boolean(records && records.some((record) => record.runId === requestedRunId));
    return [currentRun];
  }
  if (!records) return [];

  // findRunRecord already isolates per-run_id failures (status:
  // "indeterminate", with the runId it actually failed on) — pass those
  // straight through with issueNumber attached; only "ok" entries still
  // need harvestOneRunRecord's further (evidence-level) processing.
  return records.map((record) =>
    record.status === "indeterminate"
      ? { status: "indeterminate", runId: record.runId, issueNumber, reason: record.reason, kickoffCreatedAt: record.kickoffCreatedAt }
      : harvestOneRunRecord(repo, issueNumber, record, { asOf, issueComments, withinCutoff, effectiveTrustAt, commentsFor }),
  );
}

// Issues and PRs share the same comments endpoint. Reuse one observation
// per destination through discovery, binding probes and authentication.
function commentReader(repo) {
  const observations = new Map();
  return (number) => {
    if (!observations.has(number)) {
      try {
        observations.set(number, fetchIssueComments(repo, number));
      } catch (error) {
        if (!(error instanceof GhError)) throw error;
        observations.set(number, error);
      }
    }
    const result = observations.get(number);
    if (result instanceof GhError) throw result;
    return result;
  };
}

function discoverAllRuns(repo, options, coverage = null, summarize = (runs) => runs) {
  const issues = fetchIssueList(repo, Boolean(coverage));
  // Only coverage revisits issue threads. A targeted lookup can reuse
  // its PR probe across issues, while ordinary scans cache per issue.
  const commentsFor = coverage || options.requestedRunId ? commentReader(repo) : undefined;
  const runs = [];
  for (const issue of issues) {
    if (issue.pull_request) continue;
    const comments = coverage ? commentsFor(issue.number) : fetchIssueComments(repo, issue.number);
    runs.push(...harvestRunsForIssue(repo, issue.number, { ...options, commentsFor }, comments));
  }
  // Post-ready checks can also require API calls. Finish those before
  // spending any of the remaining quota on optional PR-only discovery.
  const result = summarize(runs);
  // Publish only a complete optional calculation. A failed snapshot must
  // neither leak partial totals nor suppress the ordinary cohort above.
  if (coverage) {
    try {
      Object.assign(coverage, discoverEscapes(repo, issues, { ...options, commentsFor }));
    } catch {
      coverage.unavailable = "discovery-failed";
    }
  }
  return result;
}

// A failed read has one unknown scope. Otherwise each missing or damaged
// comment needs its own binding, even when another run shares the PR.
function recordGap(target, commentId, issues = []) {
  const key = target.unread ? null : commentId;
  if (!target.gaps.has(key)) target.gaps.set(key, new Set());
  for (const issue of issues) target.gaps.get(key).add(issue);
}

function archiveFile(root, file) {
  const source = resolveContainedPath(root, file, file);
  const info = statSync(source);
  if (!info.isFile() || info.size > MAX_SYNC_BUFFER_BYTES) throw new EvidenceError("invalid inventory file");
  return source;
}

function matchesRegistration(seen, reg) {
  if (!seen || seen.actor !== reg.author_actor_id) return false;
  const { marker, body } = seen;
  const listed = reg.marker;
  const payload = marker.grammar === "dev-flow-v2-evidence" ? body : fencedPayloadText(body);
  return marker.runId === listed.run_id && marker.dest === listed.destination &&
    marker.stage === listed.stage && marker.round === listed.round && marker.seq === listed.sequence &&
    payload !== null && payloadDigest(payload) === reg.payload_digest;
}

// Publication requires a live lane and clone. Historical ownership survives
// retirement. Validate each available slate once, including earlier revisions.
function archiveOwner(root, id, pr, plans = new Map()) {
  const branch = path.join(root, id, "branch.json");
  const owner = path.join(root, id, "owner-slate");
  const binding = existsSync(branch) ? readJsonFile(archiveFile(root, branch)) : undefined;
  if (binding !== undefined && (binding?.version !== 1 || binding.run_id !== id ||
      typeof binding.branch !== "string" || !binding.branch || (binding.repo !== undefined && typeof binding.repo !== "string"))) {
    throw new EvidenceError("invalid branch binding");
  }
  const repos = new Set();
  if (binding?.repo !== undefined) repos.add(repository(binding.repo));
  function checkUrl(url, kind, number) {
    if (typeof url !== "string") throw new EvidenceError("invalid destination URL");
    const match = /^https?:\/\/[^/]+\/([^/]+\/[^/]+)\/(issues|pull)\/(\d+)\/?$/.exec(url.split(/[?#]/, 1)[0]);
    if (!match) return; // Legacy links without a repository path assert no ownership.
    if (match[2] !== kind || Number(match[3]) !== number) throw new EvidenceError("invalid destination URL");
    repos.add(repository(match[1]));
  }
  if (pr) {
    if (!Number.isSafeInteger(pr.number) || pr.number < 1) throw new EvidenceError("invalid PR number");
    checkUrl(pr.url, "pull", pr.number);
  }
  let issue = issueNumberFromRunId(id);
  if (existsSync(owner)) {
    const slate = requireId("slate", readFileSync(archiveFile(root, owner), "utf8").trim());
    const state = path.dirname(root);
    const file = path.join(state, "slates", slate, "plan.json");
    if (!plans.has(slate) && existsSync(file)) {
      const source = archiveFile(state, file);
      runExitValidator(["plan", source], slate);
      const document = readJsonFile(source);
      if (document.slate_id !== slate) throw new EvidenceError("wrong owner slate");
      plans.set(slate, document.revisions);
    }
    for (const { plan } of plans.get(slate) ?? []) {
      const lanes = [...plan.lanes, ...(plan.retained_lanes ?? []).map(entry => entry.lane)];
      for (const lane of lanes) {
        if (lane.run_id !== id) continue;
        if ((binding && binding.branch !== lane.branch) || (issue && issue !== lane.issue)) throw new EvidenceError("conflicting plan lane");
        issue = lane.issue;
        const repo = itemRepository(plan, lane);
        if (repo) repos.add(repo);
        const item = plan.issues.find(i => i.number === issue && itemRepository(plan, i) === repo);
        checkUrl(item?.url, "issues", issue);
        if (pr && item?.pr !== undefined && item.pr !== pr.number) throw new EvidenceError("escape ownership conflicts with the planned delivery PR");
      }
    }
  }
  if (repos.size > 1) throw new EvidenceError("contradictory repository bindings");
  return { issue, repo: [...repos][0] };
}

// Local records can reveal gaps, never select runs for counting.
function reconcileRegistrations(repo, options, candidates, destinations, coverage, plans, cutoff) {
  const since = options.since ? Date.parse(options.since) : -Infinity;
  let dir;
  try {
    const root = realpathSync(options.recordDir);
    dir = opendirSync(root);
    for (let entry; (entry = dir.readSync());) {
      if (!entry.isDirectory()) continue;
      const id = entry.name;
      const runDir = path.join(root, id);
      const file = path.join(runDir, "run.json");
      const candidate = candidates.get(id);
      try {
        if (!statSync(file, { throwIfNoEntry: false })) continue;
        const body = readJsonFile(archiveFile(root, file));
        if (body?.run_id !== id) throw new EvidenceError("invalid inventory run ID");
        const { evidence_registrations, pr_bindings, outcome_transitions } = body;
        if (![body.evidence_comments, evidence_registrations, pr_bindings, outcome_transitions].every(Array.isArray)) {
          throw new EvidenceError("missing registration or binding history");
        }
        const chains = verifyRunRecordChains({ evidence_registrations, pr_bindings, outcome_transitions });
        verifyProjections(body, chains);
        const registrations = chains.evidence_registrations.filter(reg => options.trustedActorIds.has(reg.author_actor_id));
        // An unpublished fix may end before its first registration.
        // Registrations exclusively outside the trust set remain excluded.
        const unpublished = !candidate && !evidence_registrations.length && Array.isArray(body.escaped_defects) &&
          body.escaped_defects.some(entry => {
            const at = typeof entry?.at === "string" ? Date.parse(entry.at) : NaN;
            return at >= since && at <= cutoff;
          });
        if (!registrations.length && !unpublished) continue;
        const owner = archiveOwner(root, id, body.pr, plans);
        if (owner.repo && owner.repo !== repo.toLowerCase()) {
          if (candidate) candidate.invalid = true;
          continue;
        }
        if (unpublished) {
          // Never select local data or displace a verified run for this issue.
          coverage.unverified = true;
          continue;
        }
        const issue = owner.issue ?? (candidate?.issues.size === 1 ? [...candidate.issues][0] : null);
        // A matching registered comment corroborates a copied archive even
        // without its original plan. A number alone cannot scope a deletion.
        let corroborated = Boolean(owner.repo);
        const gaps = [];
        for (const reg of registrations) {
          const dest = reg.marker?.destination;
          if (reg.marker?.run_id !== id || !["pr", "issue"].includes(dest) || typeof reg.id !== "string" || !reg.id) {
            throw new EvidenceError("invalid registration");
          }
          const number = dest === "pr" ? body.pr?.number : issue;
          const target = destinations.get(number);
          const seen = target?.dest === dest ? target.comments.get(reg.id) : undefined;
          if (dest === "pr" && !number) throw new EvidenceError("missing PR binding");
          if (seen === null) continue; // GitHub creation time is after the cutoff.
          if (matchesRegistration(seen, reg)) corroborated = true;
          else gaps.push({ dest, number, target, key: reg.id });
        }
        const scoped = corroborated && destinations.get(issue)?.dest === "issue";
        if (candidate && issue && !candidate.issues.has(issue)) {
          candidate.invalid = true;
          if (scoped) candidate.issues.add(issue);
        }
        for (const { dest, number, target, key } of gaps) {
          if (scoped) coverage.issues.add(issue);
          else coverage.partial = true;
          if (dest !== "pr") continue;
          coverage.prs.add(number);
          if (!scoped) coverage.unscoped.add(number);
          else if (target?.dest === "pr") recordGap(target, key, [issue]);
        }
      } catch (error) {
        if (!(error instanceof EvidenceError || error instanceof Refusal || error instanceof UsageError ||
              error instanceof RangeError || error.syscall)) throw error;
        if (candidate) candidate.invalid = true;
        coverage.partial = true;
      }
    }
  } catch (error) {
    if (!error.syscall) throw error;
    coverage.partial = true;
  } finally {
    dir?.closeSync();
  }
}

function discoverEscapes(repo, issues, options) {
  const coverage = { runs: [], issues: new Set(), prs: new Set(), unscoped: new Set(), partial: false };
  const candidates = new Map();
  const destinations = new Map(issues.map(({ number, pull_request }) => [number, {
    dest: pull_request ? "pr" : "issue", comments: new Map(), gaps: new Map(), unread: false,
  }]));
  const cutoff = options.asOf ? Date.parse(options.asOf) : Infinity;
  for (const [number, target] of destinations) {
    const { dest } = target;
    let comments;
    try {
      comments = options.commentsFor(number);
    } catch (error) {
      if (!(error instanceof GhError)) throw error;
      target.unread = true;
      recordGap(target, null);
      continue;
    }
    for (const comment of comments) {
      const key = String(comment.id);
      if (Date.parse(comment.created_at) > cutoff) {
        target.comments.set(key, null);
        continue;
      }
      const actor = commentActorId(comment);
      if (!options.trustedActorIds.has(actor)) continue;
      if (!isCommentVisibleAsOf(comment, cutoff)) {
        recordGap(target, key);
        continue;
      }
      const body = comment.body || "";
      const marker = parseEvidenceSummaryMarker(body);
      if (!marker && !EVIDENCE_SUMMARY_PREFIX_RE.test(body)) {
        const legacy = parseMarker(body.split(/\r?\n/, 1)[0]);
        if (legacy?.kind === "evidence" && legacy.dest === dest) target.comments.set(key, { marker: legacy, actor, body });
        continue;
      }
      const id = marker?.runId ?? malformedEvidenceSummaryRunId(body);
      const invalid = marker?.dest !== dest;
      if (invalid) recordGap(target, key);
      else target.comments.set(key, { marker, actor, body });
      if (!id) continue;
      if (!candidates.has(id)) candidates.set(id, { issues: new Set(), prs: [], invalid: false });
      const candidate = candidates.get(id);
      const canonical = issueNumberFromRunId(id);
      if (canonical !== null) {
        if (destinations.get(canonical)?.dest === "issue") candidate.issues.add(canonical);
        else candidate.invalid = true;
      }
      if (dest === "pr") candidate.prs.push({ number, key });
      else candidate.issues.add(number);
      candidate.invalid ||= invalid;
    }
  }

  const archivePlans = new Map();
  reconcileRegistrations(repo, options, candidates, destinations, coverage, archivePlans, cutoff);
  for (const [requestedRunId, candidate] of candidates) {
    const [number] = candidate.issues;
    let selected;
    if (!candidate.invalid && candidate.issues.size === 1) {
      try {
        [selected] = harvestRunsForIssue(repo, number, { ...options, requestedRunId, retainedOnly: true, archivePlans }, options.commentsFor(number));
      } catch (error) {
        if (!(error instanceof EvidenceError || error instanceof GhError)) throw error;
      }
    }
    for (const { number: pr, key } of candidate.prs) {
      if (selected?.record?.body.pr?.number !== pr) recordGap(destinations.get(pr), key, candidate.issues);
    }
    if (selected?.status !== "ok") {
      for (const issue of candidate.issues) coverage.issues.add(issue);
    } else if (selected.state.escape) coverage.runs.push({ issueNumber: number, entry: selected.state.escape });
  }
  for (const [number, target] of destinations) {
    if (!target.gaps.size) continue;
    if (target.dest === "issue") coverage.issues.add(number);
    else {
      coverage.prs.add(number);
      for (const scopes of target.gaps.values()) {
        for (const issue of scopes) coverage.issues.add(issue);
        if (scopes.size !== 1) coverage.unscoped.add(number);
      }
    }
  }
  return coverage;
}

function discoverRunsForId(repo, runId, options) {
  const issueNumber = issueNumberFromRunId(runId);
  if (issueNumber === null) {
    const discovered = discoverAllRuns(repo, { ...options, requestedRunId: runId });
    const matching = discovered.filter((run) => run.runId === runId);
    const authoritativelyBound = matching.filter((run) => !run.unverifiedPrOnly);
    if (authoritativelyBound.length > 1) {
      throw new EvidenceError(`run ${JSON.stringify(runId)} has more than one authoritative issue binding (${authoritativelyBound.map((run) => `#${run.issueNumber}`).join(", ")})`);
    }
    if (authoritativelyBound.length === 1) return authoritativelyBound;
    const unverifiedPrOnly = matching.find((run) => run.unverifiedPrOnly);
    return unverifiedPrOnly ? [unverifiedPrOnly] : discovered;
  }

  let issue;
  try {
    issue = ghApiOne(`repos/${repo}/issues/${issueNumber}`);
  } catch (err) {
    // Challenge round 1: a missing inferred issue means this run was not found.
    if (err instanceof GhError && /\bHTTP 404\b/.test(err.message)) return [];
    throw err;
  }
  if (issue.pull_request) return [];
  return harvestRunsForIssue(repo, issueNumber, { ...options, requestedRunId: runId });
}

// ---------------------------------------------------------------------------
// Closed-cohort unattended-success metric (specs/dev-flow-v2.md § Success
// metric). "Reached ready-for-review" requires the run record's own
// promotion entry, never a PR's isDraft==false alone (AGENTS.md's
// unexplained-promotion signature is exactly this gap: a flip with no
// promotion entry is never counted as success).
// ---------------------------------------------------------------------------

function isStale(state, staleAfterDays, asOfEpoch) {
  if (state.outcome !== null) return false; // already terminal
  // Every timestamped run-record update counts as activity (specs/
  // dev-flow-v2.md § Success metric: "no run-record update for
  // [convergence].stale_after"), not just stage/intervention/settlement
  // entries — review round 2, confirmed (P1): a run posting new round
  // evidence for days within a single stage, with no fresh
  // stage_transitions entry, was previously terminalized as abandoned
  // regardless of that activity, since these three arrays were not in
  // the union at all.
  const allEntries = [
    ...state.stage_transitions, ...state.interventions, ...state.settlements, ...state.splits,
    ...state.evidence_registrations, ...state.pr_bindings, ...state.outcome_transitions,
  ];
  const lastActivity = allEntries.reduce((max, e) => {
    const t = Date.parse(e.entered_at || e.at || e.settled_at || e.split_at || e.registered_at || e.bound_at);
    return t > max ? t : max;
  }, Date.parse(state.started_at));
  // >= , not > — shepherd round 4, Codex-confirmed (P2): specs/dev-flow-v2.md
  // defines staleness as "no run-record update for [convergence].stale_after"
  // (a duration REQUIREMENT, satisfied once that much time has elapsed with
  // no update), which is already true at exact equality; the strict `>`
  // this replaced left a run non-terminal for one extra millisecond at a
  // reproducible, exact --as-of boundary.
  return asOfEpoch - lastActivity >= staleAfterDays * 24 * 60 * 60 * 1000;
}

function runInterventionCount(state) {
  return state.interventions.filter((i) => i.kind === "other" && !isAutomaticCapture(i, state)).length;
}

function runAskedCount(state) {
  return state.interventions.filter((i) => i.kind === "asked").length;
}

// One issue's cohort verdict: "unattended success" only if the run that
// reached ready-for-review has zero interventions AND every earlier run on
// the same issue also had zero interventions (a human re-kick is itself an
// intervention on the issue's overall trajectory, per spec).
function computeIssueVerdict(issueRuns, { staleAfterDays, asOfEpoch }) {
  // A run whose own chain is broken or forged (status: "indeterminate")
  // makes the WHOLE issue's membership indeterminate too — never silently
  // dropped from the denominator (that would read as "no run happened")
  // and never counted as a plain failure either (that would assert
  // something about a trajectory this harvester could not actually
  // verify). Reported as its own category by the caller.
  const indeterminate = issueRuns.filter((r) => r.status === "indeterminate");
  if (indeterminate.length > 0) {
    return { closed: false, indeterminate: true, reasons: indeterminate.map((r) => r.reason) };
  }
  const terminalized = issueRuns.map((run) => {
    let state = run.state;
    if (state.outcome === null && isStale(state, staleAfterDays, asOfEpoch)) {
      state = { ...state, outcome: "abandoned" };
    }
    return { ...run, state };
  });
  // Not yet terminal (and not stale enough to terminalize) — excluded from
  // a CLOSED cohort; the caller filters these out of the denominator.
  if (terminalized.some((r) => r.state.outcome === null)) {
    return { closed: false };
  }
  // A human re-kicking a failed run is itself an intervention on the
  // issue's trajectory, while a Foreman automatic retry is not (specs/
  // dev-flow-v2.md § Success metric, verbatim) — review round 1, confirmed
  // (P1): this was documented in this function's own comment above but
  // never actually implemented; totalInterventions summed each run's OWN
  // interventions[] and never inspected initiated_by at all, so two
  // interventions-free runs (a failed Foreman-visible run, then a
  // human-initiated retry that reaches ready-for-review) reported success.
  // The FIRST run (earliest started_at) is the original kickoff, never
  // itself a "re-kick" regardless of who initiated it; every run after
  // that is a re-kick, counted here only when a human did it.
  const byStart = [...terminalized].sort((a, b) => Date.parse(a.state.started_at) - Date.parse(b.state.started_at));
  const rekickInterventions = byStart.slice(1).filter((r) => r.state.initiated_by === "human").length;
  const totalInterventions = terminalized.reduce((n, r) => n + runInterventionCount(r.state), 0) + rekickInterventions;
  const totalAsked = terminalized.reduce((n, r) => n + runAskedCount(r.state), 0);
  const readyRun = terminalized.find((r) => r.state.outcome === "ready-for-review");
  const success = Boolean(readyRun) && totalInterventions === 0;
  return { closed: true, success, interventions: totalInterventions, asked: totalAsked, runs: terminalized };
}

// Returns { fixed, indeterminate } rather than a bare boolean: this is
// explicitly a secondary, P2 signal (never the primary closed-cohort
// determination), so an unresolvable first_seen must not make the WHOLE
// run indeterminate the way a broken evidence chain does — it is reported
// as its own separate count instead (the same "report separately, never
// silently drop or silently count" shape this file already uses for
// asked/interventions), fail-closed only for THIS signal.
// first_seen design invariant, restated once here rather than patched per
// symptom (shepherd round 6): post-ready fix detection is explicitly a
// SECONDARY failure measure (specs/dev-flow-v2.md § Success metric), so
// (1) any signal this function cannot resolve — an API failure, an
// unresolvable commit visibility — must be ISOLATED to this one issue's
// own uncertainty bucket (post_ready_fix_indeterminate_count), never
// escape and take down the primary closed-cohort result or any other
// issue; and (2) once a qualifying fix IS confirmed for an issue, that
// issue-level boolean question is conclusively answered — a separate,
// still-unresolved commit cannot retroactively make it uncertain again.
function computePostReadyFix(repo, readyRun, cutoffEpoch) {
  const promotion = readyRun.state.promotion;
  if (!promotion) return { fixed: false, indeterminate: false };
  try {
    const commits = ghApiPaginated(`repos/${repo}/pulls/${readyRun.state.pr.number}/commits?per_page=100`);
    // Commit POSITION relative to promotion.head, not a self-reported
    // timestamp — challenge round 1, confirmed: a cherry-picked human fix
    // can carry an older timestamp than the promotion, and a rebase can
    // carry a newer one for a commit that predates it; only "does it come
    // after promotion.head in the PR's own commit sequence" answers the
    // actual question. A head that no longer appears (a force-push rewrote
    // it) has no sequence to measure against, so this reports no fix rather
    // than guessing — a known simplification for this P2 signal, not the
    // primary cohort determination.
    const headIndex = commits.findIndex((c) => c.sha === promotion.head);
    if (headIndex === -1) return { fixed: false, indeterminate: false };
    // The commits API is always live — fetching "now" and never checking
    // --as-of meant re-running the SAME historical cutoff could report a
    // DIFFERENT post_ready_fix_count as new commits landed later, violating
    // the closed immutable cohort requirement (the same window and cutoff
    // must always report the same share) — challenge round 3, confirmed.
    // Position still decides WHETHER a commit is a genuine post-promotion
    // fix (unaffected by rebases/cherry-picks); first_seen additionally
    // bounds WHICH of those were already visible as of the requested
    // cutoff — review round 4, confirmed (P1, twice-revised): committer/
    // author date is fully pusher-controlled and does not answer that,
    // and Commit.pushedDate (an earlier attempted fix) turned out to never
    // populate for this repo's commits at all.
    // Bot-authored commits (author.type === "Bot" — a GitHub App or Actions
    // identity, distinct from computeIssueVerdict's own initiated_by-based
    // human/Foreman distinction, which has no equivalent signal at the git
    // commit level) never count as a "post-ready HUMAN fix" — shepherd round
    // 1, Codex-confirmed (P2): every post-promotion commit counted
    // regardless of author, inflating a metric explicitly defined as human
    // fixes after readiness. Conservative on purpose: only a POSITIVELY
    // bot-identified commit is excluded; a human's git identity unlinked
    // from a GitHub account (author null/absent) is never false-excluded.
    const postPromotion = commits.slice(headIndex + 1).filter((c) => c.author?.type !== "Bot");
    let fixed = false;
    let anyUnresolved = false;
    for (const c of postPromotion) {
      const seen = firstSeen(repo, c.sha);
      if (seen === null) {
        anyUnresolved = true;
        continue;
      }
      if (Date.parse(seen) <= cutoffEpoch) fixed = true;
    }
    // shepherd round 6, Codex-confirmed (P2): a fixed commit and a
    // SEPARATE unresolved commit previously set both fixed and
    // indeterminate together, double-counting one issue in both output
    // buckets. Once any commit confirms the fix, the boolean is settled;
    // an unresolved OTHER commit reserves indeterminate for the case
    // nothing confirmed a fix AND something could not be ruled out.
    return { fixed, indeterminate: !fixed && anyUnresolved };
  } catch (err) {
    // shepherd round 6, Codex-confirmed (P1): a transient API, permission,
    // or rate-limit GhError from either request above previously escaped
    // this function entirely, aborting computeClosedCohortMetric — and so
    // the whole --repo invocation — over one issue's secondary signal.
    if (err instanceof GhError) return { fixed: false, indeterminate: true };
    throw err;
  }
}

// First kickoff = the earliest started_at among an issue's successfully
// harvested runs. An indeterminate run's started_at cannot be trusted the
// same way (its chain never passed verification), so it never EXCLUDES an
// issue from the window — only a verified "ok" run's timestamp can.
// shepherd round 2, Codex-confirmed (P2): only status:"ok" runs were ever
// considered, so an issue whose EARLIEST run turned out indeterminate
// (chain broken, deleted record, ...) reported kickoff:null — which the
// --since caller's `kickoff !== null` guard reads as "always inside the
// window", inflating indeterminate_count for issues that actually predate
// the window. kickoffCreatedAt (see findRunRecord/harvestOneRunRecord) is a
// genuine fallback whenever it survives an indeterminate result: it comes
// from the run's own trusted index/record identity, established before
// whatever LATER check failed — preferring the record's own created_at
// over the index's when both are available (shepherd round 3,
// Codex-confirmed: the record posts first, so its timestamp is always
// the truer, earlier kickoff moment).
function firstKickoffEpoch(issueRuns) {
  const started = issueRuns
    .map((r) => (r.status === "ok" ? r.state.started_at : r.kickoffCreatedAt))
    .filter((t) => t != null)
    .map((t) => Date.parse(t));
  return started.length > 0 ? Math.min(...started) : null;
}

// The fix issue identifies the defect across retries, passes and evidence
// formats. A later explicit attribution supersedes the earlier one.
function summarizeEscapes(coverage, since) {
  if (coverage?.unavailable) return { unavailable: coverage.unavailable, total: null, recurring_classes: null };
  const byIssue = new Map();
  for (const { issueNumber, entry } of coverage?.runs ?? []) {
    if (coverage.issues.has(issueNumber) || (since && Date.parse(entry.at) < Date.parse(since))) continue;
    const previous = byIssue.get(issueNumber);
    const delta = previous && Date.parse(entry.at) - Date.parse(previous.entry.at);
    if (!previous || delta > 0) {
      byIssue.set(issueNumber, { entry, conflict: false });
    } else if (delta === 0 && ESCAPE_FIELDS.some((key) => key !== "at" && entry[key] !== previous.entry[key])) {
      previous.conflict = true;
    }
  }
  const escapes = [];
  for (const [issue, { entry, conflict }] of byIssue) {
    if (conflict) coverage.issues.add(issue);
    else escapes.push(entry);
  }
  function counts(field, minimum = 1) {
    const totals = new Map();
    for (const entry of escapes) totals.set(entry[field], (totals.get(entry[field]) ?? 0) + 1);
    return Object.fromEntries([...totals].filter(([, n]) => n >= minimum).sort(([a], [b]) => a.localeCompare(b)));
  }
  const provisional = coverage?.partial || coverage?.unverified || coverage?.unscoped.size > 0;
  return {
    total: escapes.length, by_stage: counts("missed_stage"), by_finder: counts("finder"),
    recurring_classes: !coverage || provisional ? null : counts("class", 2),
    ...(provisional ? { provisional: true } : {}),
    ...(coverage?.partial ? { incomplete_inventory: true } : {}),
    ...(coverage?.unverified ? { unverified_retained: true } : {}),
    ...(coverage?.unscoped.size ? { unscoped_prs: [...coverage.unscoped].sort((a, b) => a - b) } : {}),
    incomplete_issues: [...(coverage?.issues ?? [])].sort((a, b) => a - b),
    ...(coverage?.prs.size ? { incomplete_prs: [...coverage.prs].sort((a, b) => a - b) } : {}),
    ...(!coverage ? { unavailable: "no-record-dir" } : {}),
  };
}

function computeClosedCohortMetric(repo, runsByIssue, { staleAfterDays, asOf, since }) {
  const asOfEpoch = asOf ? Date.parse(asOf) : Date.now();
  // Membership is fixed by first kickoff INSIDE the reporting window
  // (specs/dev-flow-v2.md § Success metric) — --as-of already bounds the
  // upper end at discovery time (a run-record created after the cutoff is
  // never even discovered); --since bounds the lower end here. Challenge
  // round 1, confirmed: without it the denominator was unbounded lifetime
  // data rather than a closed window.
  const sinceEpoch = since ? Date.parse(since) : -Infinity;
  let closedCount = 0;
  let successCount = 0;
  let askedTotal = 0;
  let answeredPromptsTotal = 0;
  let postReadyFixCount = 0;
  let postReadyFixIndeterminateCount = 0;
  let indeterminateCount = 0;
  const perIssue = [];
  for (const [issueNumber, issueRuns] of runsByIssue) {
    const kickoff = firstKickoffEpoch(issueRuns);
    if (kickoff !== null && kickoff < sinceEpoch) continue;
    const verdict = computeIssueVerdict(issueRuns, { staleAfterDays, asOfEpoch });
    if (verdict.indeterminate) {
      indeterminateCount++;
      perIssue.push({ issueNumber, closed: false, indeterminate: true, reasons: verdict.reasons });
      continue;
    }
    if (!verdict.closed) {
      perIssue.push({ issueNumber, closed: false });
      continue;
    }
    closedCount++;
    askedTotal += verdict.asked;
    const answeredPrompts = verdict.runs.reduce((n, run) => n + run.state.interventions.filter((entry) => entry.kind === "prompt").length, 0);
    answeredPromptsTotal += answeredPrompts;
    if (verdict.success) successCount++;
    // Post-ready fixes are a SECOND, independent failure measure
    // (specs/dev-flow-v2.md § Success metric) — evaluated for any issue
    // that reached ready-for-review at all, not only ones that also had
    // zero pre-ready interventions. Gating this on verdict.success (the
    // prior code) meant an issue with a pre-ready intervention that still
    // reached ready-for-review, then needed a post-ready fix too, was
    // never even checked — challenge round 2, confirmed.
    const readyRun = verdict.runs.find((r) => r.state.outcome === "ready-for-review");
    if (readyRun) {
      const { fixed, indeterminate } = computePostReadyFix(repo, readyRun, asOfEpoch);
      if (fixed) postReadyFixCount++;
      if (indeterminate) postReadyFixIndeterminateCount++;
    }
    perIssue.push({ issueNumber, closed: true, success: verdict.success, interventions: verdict.interventions, asked: verdict.asked, answered_prompts: answeredPrompts });
  }
  return {
    cohort_size: closedCount,
    unattended_success_count: successCount,
    unattended_success_rate: closedCount > 0 ? successCount / closedCount : null,
    asked_count: askedTotal,
    answered_prompts_count: answeredPromptsTotal,
    post_ready_fix_count: postReadyFixCount,
    post_ready_fix_indeterminate_count: postReadyFixIndeterminateCount,
    indeterminate_count: indeterminateCount,
    per_issue: perIssue,
  };
}

// ---------------------------------------------------------------------------
// Per-run trajectory rendering
// ---------------------------------------------------------------------------

// harmon-devkit#1001 review round 2 (P1), confirmed and fixed: the engine's
// provenance_status/fingerprint_status vocabulary is "verified", "corrected",
// or "unverified" (dev-flow-exit.mjs) — this file's own `?? "not-measured"`
// default (added alongside the rounds[] trajectory field in this lane's
// first commit) is a FOURTH value for a finding whose round could not be
// ancestry-retained. Both consumers below predate that fourth value and
// checked `!== "unverified"` as a proxy for "actually verified" — which
// silently misclassifies "not-measured" as verified (it IS, trivially,
// !== "unverified"), reporting a round whose provenance was never checked
// as confirmed. A positive check against the only two genuinely-measured
// values is correct for any future status too, not just this one.
function isVerifiedAttributionStatus(status) {
  return status === "verified" || status === "corrected";
}

function verifiedFindingMeasurements(rounds) {
  const counts = {};
  const countsByStage = {};
  const fingerprints = {};
  const unavailableRounds = [];
  for (const round of rounds) {
    const stageCounts = countsByStage[round.stage] ??= {};
    const passes = Array.isArray(round.payload.passes) ? round.payload.passes : [];
    const findingCount = passes.reduce((total, pass) => total + (((pass.payload && pass.payload.findings) || []).length), 0);
    if (findingCount > 0 && !Array.isArray(round.payload.findingAttributions)) {
      unavailableRounds.push({ stage: round.stage, round: round.round });
      continue;
    }
    if (findingCount === 0) continue;
    const attributionById = new Map(round.payload.findingAttributions.map((finding) => [finding.id, finding]));
    let unavailable = false;
    for (const pass of passes) {
      const findings = (pass.payload && pass.payload.findings) || [];
      for (const f of findings) {
        const attribution = attributionById.get(f.id);
        const cls = f.class || "unclassified";
        if (attribution && isVerifiedAttributionStatus(attribution.provenance_status)) {
          const key = `${cls}/${attribution.provenance}`;
          counts[key] = (counts[key] || 0) + 1;
          stageCounts[key] = (stageCounts[key] || 0) + 1;
        } else {
          unavailable = true;
        }
        if (attribution && isVerifiedAttributionStatus(attribution.fingerprint_status)) {
          fingerprints[attribution.fingerprint] = (fingerprints[attribution.fingerprint] || 0) + 1;
        } else {
          unavailable = true;
        }
      }
    }
    if (unavailable) unavailableRounds.push({ stage: round.stage, round: round.round });
  }
  return { counts, countsByStage, fingerprints, unavailableRounds };
}

// Legacy evidence predates the full adjudication schema. Normalize only the
// fields this projection consumes, for both JSON and table rendering.
function projectAdjudicationEntries(doc) {
  if (doc != null && (typeof doc !== "object" || Array.isArray(doc))) {
    throw new EvidenceError("adjudication document must be a plain object");
  }
  if (doc?.adjudications === undefined) return [];
  if (!Array.isArray(doc.adjudications)) throw new EvidenceError("adjudications must be an array");
  return doc.adjudications.map((entry) => {
    if (!entry || typeof entry !== "object" || Array.isArray(entry)) {
      throw new EvidenceError("adjudication entry must be a plain object");
    }
    for (const field of ["finding_id", "disposition", "adjudicated_priority"]) {
      if (typeof entry[field] !== "string") throw new EvidenceError(`adjudication ${field} must be a string`);
    }
    const reviewerPriority = entry.reviewer_priority === undefined ? null : entry.reviewer_priority;
    if (reviewerPriority !== null && typeof reviewerPriority !== "string") {
      throw new EvidenceError("adjudication reviewer_priority must be a string or null");
    }
    const override = entry.override === undefined ? null : entry.override;
    if (override !== null && (typeof override !== "object" || Array.isArray(override) || typeof override.reason !== "string")) {
      throw new EvidenceError("adjudication override must be an object with a string reason or null");
    }
    return {
      finding_id: entry.finding_id,
      reviewer_priority: reviewerPriority,
      adjudicated_priority: entry.adjudicated_priority,
      disposition: entry.disposition,
      override: override === null ? null : { reason: override.reason },
    };
  });
}

// Each integrator finding id carries
// its source finder, and one integrator pass can include several sources.
function integrationFinderCounts(passes) {
  const counts = {};
  for (const pass of passes) {
    const payload = pass.payload || {};
    for (const finding of payload.findings || []) {
      const finder = /^integration-r[1-9][0-9]*-([a-z0-9-]+)-[1-9][0-9]*$/.exec(finding.id)?.[1] || "unknown";
      counts[finder] = (Object.hasOwn(counts, finder) ? counts[finder] : 0) + 1;
    }
  }
  return counts;
}

// Finder identity belongs to the pass, never to a deferred finding id.
function findingsByStageFinder(rounds) {
  const counts = {};
  for (const round of rounds) {
    const stage = counts[round.stage] ??= {};
    for (const pass of round.payload.passes || []) {
      const finder = pass.payload?.finder || pass.payload?.slot || "unknown";
      stage[finder] = (Object.hasOwn(stage, finder) ? stage[finder] : 0) + (pass.payload?.findings || []).length;
    }
  }
  return counts;
}

function renderTrajectory(run) {
  // Chronological (by comment id — ascending id IS creation order on
  // GitHub, the same fact buildRunDirectory's own chronology already
  // relies on), never alphabetical by stage name — shepherd round 1,
  // Codex-confirmed (P2): a remediation loop re-entering an earlier stage
  // (e.g. review, then challenge again) rendered every challenge round
  // before every review round regardless of when each actually happened.
  const rounds = run.rounds
    .filter((r) => r.dest === "issue" && r.round !== null)
    .sort((a, b) => Math.min(...a.commentIds) - Math.min(...b.commentIds));
  const verifiedMeasurements = verifiedFindingMeasurements(rounds);
  return {
    run_id: run.runId,
    issue: run.issueNumber,
    escape: run.state.escape ?? null,
    initiated_by: run.state.initiated_by,
    started_at: run.state.started_at,
    outcome: run.state.outcome,
    pr: run.state.pr,
    promotion: run.state.promotion,
    takeover_history: run.state.takeover_history ?? [],
    recovered_promotion: run.state.takeover_history?.find((entry) => entry.kind === "promotion") ?? null,
    stage_transitions: run.state.stage_transitions,
    remediation_cap: run.remediationCap ?? null,
    remediation_pushes: (run.state.stage_transitions || [])
      .filter((entry) => entry.stage === "integration" && entry.remediation)
      .map((entry) => ({ entered_at: entry.entered_at, ...entry.remediation })),
    findings_by_stage_finder_source: run.finderCountsSource ?? "authenticated-posted-projection",
    findings_by_stage_finder: findingsByStageFinder(rounds.filter((entry) => entry.stage !== "integration")),
    retained_record_findings_by_stage_finder: run.retainedIntegrationFinderCounts === undefined
      ? null : { integration: run.retainedIntegrationFinderCounts },
    interventions: run.state.interventions.filter((entry) => !isAutomaticCapture(entry, run.state)),
    answered_prompts_by_stage: run.state.interventions.filter((entry) => entry.kind === "prompt").reduce((counts, entry) => {
      const stage = [...run.state.stage_transitions].reverse().find((transition) => Date.parse(transition.entered_at) <= Date.parse(entry.at))?.stage ?? "unknown";
      counts[stage] = (counts[stage] ?? 0) + 1;
      return counts;
    }, {}),
    settlements: run.state.settlements,
    splits: run.state.splits,
    rounds: rounds.map((r) => {
      const adjudications = projectAdjudicationEntries(r.payload.adjudication);
      return {
        stage: r.stage,
        round: r.round,
        pass_count: Array.isArray(r.payload.passes) ? r.payload.passes.length : 0,
        blocked_passes: Array.isArray(r.payload.blockedPasses) ? r.payload.blockedPasses.length : 0,
        adjudication_count: r.payload.adjudication ? 1 : 0,
        finding_count: Array.isArray(r.payload.passes)
          ? r.payload.passes.reduce((n, p) => n + ((p.payload && p.payload.findings && p.payload.findings.length) || 0), 0)
          : 0,
        has_adjudication: Boolean(r.payload.adjudication),
        ...(adjudications.length > 0 ? { adjudications } : {}),
        ...(Array.isArray(r.payload.findingAttributions) && r.payload.findingAttributions.length > 0
          ? { finding_attributions: r.payload.findingAttributions }
          : {}),
        ...(r.payload.incomplete ? { status: "capped" } : {}),
        provenance_measurement: Array.isArray(r.payload.findingAttributions)
          ? (r.payload.findingAttributions.every((finding) => isVerifiedAttributionStatus(finding.provenance_status)) ? "verified" : "unverified")
          : ((Array.isArray(r.payload.passes)
              ? r.payload.passes.reduce((n, p) => n + (((p.payload && p.payload.findings) || []).length), 0)
              : 0) === 0 ? "not-applicable" : "unavailable"),
      };
    }),
    findings_by_class_and_provenance: verifiedMeasurements.counts,
    findings_by_stage_class_and_provenance: verifiedMeasurements.countsByStage,
    findings_by_verified_fingerprint: verifiedMeasurements.fingerprints,
    provenance_unavailable_rounds: verifiedMeasurements.unavailableRounds,
    // Retained exactly as recorded. This projection reports evidence; it
    // does not re-run the exit engine's finder-slot semantics.
    slot_failures: run.slotFailures ?? [],
    slot_failures_unavailable: Boolean(run.slotFailuresUnavailable),
    future_adjudication_files: run.futureAdjudicationFiles || [],
    local_record_current_state: Boolean(run.localRecordCurrentState),
    trajectory_diagnostics: run.trajectoryDiagnostics || [],
    ...(Object.keys(run.authorizedCeilings ?? {}).length > 0 ? { authorized_ceiling: run.authorizedCeilings } : {}),
    // An integration metric exists only when the same authenticated issue
    // marker and immutable receipt chain that retained the pass above exists.
    // Keep the legacy/missing-record spelling for records without that proof;
    // an empty finding count is evidence only when it names a retained pass.
    integration_evidence: (run.authenticatedIntegrationPassCount ?? 0) > 0
      ? {
          measurement: "authenticated-receipt-backed",
          passes: run.authenticatedIntegrationPassCount,
          findings_by_finder: run.authenticatedIntegrationFinderCounts,
        }
      : "not-measured",
    // Renamed from the misleading untrusted_comments — shepherd round 2,
    // Codex-confirmed (P2): this field has only ever held TRUSTED-but-
    // unlisted orphans, never untrusted ones. forged_comments is the new,
    // genuinely-untrusted counterpart (ai/schemas/README.md: "a
    // forged-author comment: reported, ignored").
    orphan_comments: run.untrusted.map((u) => ({ id: u.comment.id, actor_id: u.actorId })),
    forged_comments: run.forged.map((f) => ({ id: f.comment.id, actor_id: f.actorId })),
    // A trusted actor's marker naming the wrong destination or a stage this
    // run never visited (local-record path only, harmon-devkit#1001 item
    // 7) — a structural anomaly in the marker, never a forged-author claim,
    // so it gets its own label rather than inflating forged_comments.
    // Absent for a source that never tags a reason (the GitHub-comment
    // harvest path) — defaults to empty, not a behavior change there.
    tampered_comments: (run.tampered || []).map((t) => ({ id: t.comment.id, actor_id: t.actorId, reason: t.reason })),
    unreceipted_pass_files: run.unreceiptedPassFiles || [],
    legacy_also_present: Boolean(run.legacyAlsoPresent),
    unverified_evidence_destinations: run.unverifiedEvidenceDestinations || [],
  };
}

function renderTrajectoryTable(trajectory, asOf = null) {
  const lines = [];
  lines.push(`run ${trajectory.run_id} (issue #${trajectory.issue}) — outcome: ${trajectory.outcome ?? "in-flight"}`);
  if (trajectory.recovered_promotion) {
    const recovery = trajectory.recovered_promotion;
    lines.push(`Takeover: promoted by orchestrator ${recovery.actor} (${recovery.slate}/${recovery.session}) at ${recovery.at}, head ${recovery.head}; original lane outcome: ${trajectory.outcome}; blocker: ${recovery.reason}`);
  }
  lines.push(`initiated_by=${trajectory.initiated_by} started_at=${trajectory.started_at}`);
  if (trajectory.escape) {
    const e = trajectory.escape;
    lines.push(`escaped defect from PR #${e.introducing_pr} · missed stage: ${e.missed_stage} · finder: ${e.finder} · class: ${e.class} · recorded at ${e.at}${asOf ? ` · selected through ${asOf}` : ""}`);
  }
  if (trajectory.pr) lines.push(`pr: #${trajectory.pr.number}`);
  lines.push("");
  lines.push("stage_transitions:");
  for (const t of trajectory.stage_transitions) lines.push(`  ${t.entered_at}  ${t.stage}${t.exit ? ` -> ${t.exit}` : ""}`);
  lines.push("");
  lines.push("rounds:");
  for (const r of trajectory.rounds) {
    lines.push(`  ${r.stage} r${r.round}: ${r.pass_count} pass(es), ${r.blocked_passes} blocked pass(es), ${r.adjudication_count} adjudication(s), ${r.finding_count} finding(s), provenance=${r.provenance_measurement}`);
    for (const entry of projectAdjudicationEntries(r)) {
      lines.push(`    ${JSON.stringify(entry.finding_id)}: reviewer=${entry.reviewer_priority === null ? "not-applicable" : JSON.stringify(entry.reviewer_priority)} adjudicated=${JSON.stringify(entry.adjudicated_priority)} disposition=${JSON.stringify(entry.disposition)}${entry.override ? ` override: ${JSON.stringify(entry.override.reason)}` : ""}`);
    }
  }
  lines.push(`remediation pushes: ${trajectory.remediation_pushes.length} / ${trajectory.remediation_cap === null ? "no cap recorded" : `cap ${trajectory.remediation_cap} (retained policy)`}`);
  lines.push("findings_by_stage_finder:");
  for (const [stage, counts] of Object.entries(trajectory.findings_by_stage_finder)) {
    lines.push(`  ${stage}:`);
    for (const [finder, count] of Object.entries(counts)) lines.push(`    ${finder}: ${count}`);
  }
  lines.push("retained-record findings by finder (not verified by GitHub):");
  if (trajectory.retained_record_findings_by_stage_finder === null) {
    lines.push("  not measured on this path: no retained run record was read");
  }
  for (const [stage, counts] of Object.entries(trajectory.retained_record_findings_by_stage_finder ?? {})) {
    for (const [finder, count] of Object.entries(counts)) lines.push(`  ${stage}/${finder}: ${count}`);
  }
  if (trajectory.integration_evidence === "not-measured") {
    lines.push("integration: not measured from local evidence");
  } else {
    lines.push(`integration: ${trajectory.integration_evidence.passes} authenticated receipt-backed pass(es)`);
    for (const [finder, count] of Object.entries(trajectory.integration_evidence.findings_by_finder)) {
      lines.push(`  ${finder}: ${count} finding(s)`);
    }
  }
  for (const [stage, ceiling] of Object.entries(trajectory.authorized_ceiling ?? {})) {
    lines.push(`${stage}: authorized ceiling ${ceiling}`);
  }
  if (Object.keys(trajectory.findings_by_class_and_provenance).length > 0) {
    lines.push("");
    lines.push("findings by class/provenance:");
    for (const [k, v] of Object.entries(trajectory.findings_by_class_and_provenance)) lines.push(`  ${k}: ${v}`);
  }
  lines.push("");
  lines.push("findings_by_stage_class_and_provenance:");
  for (const [stage, counts] of Object.entries(trajectory.findings_by_stage_class_and_provenance)) {
    lines.push(`  ${stage}:`);
    if (Object.keys(counts).length === 0) lines.push("    no verified findings");
    for (const [key, count] of Object.entries(counts)) lines.push(`    ${key}: ${count}`);
  }
  if (trajectory.provenance_unavailable_rounds.length > 0) lines.push(`provenance unavailable for: ${trajectory.provenance_unavailable_rounds.map((entry) => `${entry.stage} r${entry.round}`).join(", ")}`);
  if (trajectory.interventions.length > 0) {
    lines.push("");
    lines.push("interventions:");
    lines.push(`answered prompts by stage: ${JSON.stringify(trajectory.answered_prompts_by_stage)}`);
    for (const i of trajectory.interventions) lines.push(`  ${i.at}  ${i.kind}: ${i.note}${i.kind === "prompt" ? ` (${i.decision}: ${i.command}; answered by ${i.answered_by ?? "unspecified"})` : ""}`);
  }
  if (trajectory.unreceipted_pass_files.length > 0) {
    lines.push("");
    lines.push(`unreceipted pass files: ${trajectory.unreceipted_pass_files.join(", ")}`);
  }
  if (trajectory.slot_failures_unavailable) lines.push("slot_failures: unavailable under --as-of");
  else if (trajectory.slot_failures.length > 0) lines.push(`slot_failures: ${JSON.stringify(trajectory.slot_failures)}`);
  if (trajectory.future_adjudication_files.length > 0) lines.push(`future adjudications under --as-of: ${trajectory.future_adjudication_files.join(", ")}`);
  if (trajectory.local_record_current_state) lines.push("local record read at current state; not reconstructable to the cutoff");
  if (trajectory.trajectory_diagnostics.length > 0) lines.push(`trajectory diagnostics: ${JSON.stringify(trajectory.trajectory_diagnostics)}`);
  if (trajectory.legacy_also_present) lines.push("legacy-also-present: true");
  if (trajectory.unverified_evidence_destinations.length > 0) lines.push(`unverified evidence destinations: ${trajectory.unverified_evidence_destinations.join(", ")}`);
  if (trajectory.tampered_comments && trajectory.tampered_comments.length > 0) {
    lines.push(`tampered comments (trusted author, structural anomaly, not a forged author): ${JSON.stringify(trajectory.tampered_comments)}`);
  }
  return lines.join("\n");
}

// ---------------------------------------------------------------------------
// Replay: recompute every retained trajectory's exits under a candidate
// policy via dev-flow-exit.mjs (or --exit-script, for test injection —
// #663 branches from main before #636/dev-flow-exit.mjs has merged there;
// production always uses the sibling script at its stable relative path).
// ---------------------------------------------------------------------------

const DEFAULT_EXIT_SCRIPT = path.join(SUPPORT_DIR, "dev-flow-exit.mjs");

function invokeExitScript(exitScriptPath, { runDir, stage, policyPath, currentHead, repoRoot }) {
  // --repo-root lets dev-flow-exit.mjs resolve real ancestry via
  // `git merge-base --is-ancestor` for any pass whose reviewed_head
  // differs from currentHead — without it, every such pass is marked
  // unknown-ancestry and dropped, so multi-round predicates (consecutive
  // rounds, rising counts, repeat-after-fix) are recomputed from only the
  // latest round. review round 3, confirmed (P1): this production path
  // supplied neither --heads nor --repo-root at all. --heads would need a
  // real commit-parent map this file has no way to build (no git graph
  // traversal exists anywhere here) — --repo-root alone is sufficient,
  // since dev-flow-exit.mjs's own ancestry check does a direct git query
  // and never requires the heads-map to be present.
  // Caller-overridable (default process.cwd()) — shepherd round 1,
  // Codex-confirmed (P1): hardcoding process.cwd() silently produced wrong
  // ancestry whenever --repo names a repository other than the current
  // checkout (or a checkout missing the retained remote commits). Fetching
  // a mismatched repo's history automatically is out of scope (this tool
  // is otherwise gh-api-only, no other local-git network dependency); the
  // flag gives the caller an explicit, correct escape hatch instead of a
  // silent wrong answer.
  const result = spawnSync(
    process.execPath,
    [exitScriptPath, "--run", runDir, "--stage", stage, "--policy", policyPath, "--current-head", currentHead, "--repo-root", repoRoot, "--receipts-partial", "--json"],
    { encoding: "utf8", maxBuffer: MAX_SYNC_BUFFER_BYTES },
  );
  if (result.error) {
    return { error: `could not exec exit script: ${result.error.message}` };
  }
  try {
    return { verdict: JSON.parse(result.stdout) };
  } catch {
    return { error: (result.stderr || result.stdout || `exit script exited ${result.status} with no parseable output`).trim() };
  }
}

// Recorded exit for a stage is read off the run's own stage_transitions
// exit text (the last transition INTO this stage names its exit reason) —
// the human-readable record of what actually happened, independent of
// replay recomputing it fresh. run.schema.json's own exit examples
// ("converged", "capped: 1 adjudicated P1 remaining") show this is
// free-text, not the exit script's own outcome enum
// (continue|converged|diverging|capped) — recordedOutcome extracts just
// the leading enum word a human writer is expected to have started with,
// so the diff below compares like with like instead of two representations
// of the same fact that can never be string-equal.
function recordedExitFor(state, stage) {
  const transitions = state.stage_transitions.filter((t) => t.stage === stage);
  const last = transitions[transitions.length - 1];
  return last ? last.exit ?? null : null;
}

const OUTCOME_ENUM = ["continue", "converged", "diverging", "capped"];
// stage_transitions[].exit is documented, unconstrained free-form prose
// (run.schema.json has no format/pattern on it) — a human- or
// tool-written summary that may carry ANY trailing commentary after the
// machine-relevant leading word, not only the small set of separators
// (whitespace, colon) an earlier version of this split on. shepherd
// round 6, Codex-confirmed (P1): the committed valid fixture
// further-along.json already uses "converged, one deferred" — splitting
// on `[\s:]` alone keeps the comma, so "converged," never matches
// OUTCOME_ENUM and this returned null for a genuinely converged stage,
// reporting recorded=null vs a candidate policy's recomputed=converged
// as a false --replay policy difference. Matching the enum word at the
// START, followed by a word boundary, is correct for ANY trailing
// punctuation or prose — not a special case for one more separator
// character, the same class of fragile-parsing bug this file has
// hardened against elsewhere (recordedOutcome exists specifically
// because there is no machine-readable verdict FIELD to read instead;
// see this function's own callers).
const OUTCOME_TOKEN_RE = new RegExp(`^(${OUTCOME_ENUM.join("|")})\\b`);
function recordedOutcome(exitText) {
  if (!exitText) return null;
  const m = OUTCOME_TOKEN_RE.exec(exitText);
  return m ? m[1] : null;
}

// dev-flow-exit.mjs's --current-head must be "an independently captured
// value" of the head actually under evaluation. A promoted run has one
// (promotion.head), but a capped/escalated run — the trajectory replay
// most needs (specs/dev-flow-v2.md § Evidence) — never got promoted, so
// there is no promotion to read. Using an invented all-zero placeholder
// (the prior code) fails dev-flow-exit.mjs's own head-ancestry checks and
// misclassifies exactly the rounds replay exists to re-examine — challenge
// round 2, confirmed. The stage's own latest retained round already
// carries the real reviewed head on every pass envelope; use that.
function currentHeadForStage(run, stage) {
  // Always prefer THIS stage's own latest round — even for a promoted run.
  // Using promotion.head unconditionally for every stage (an earlier
  // version of this function) is wrong whenever review or integration
  // added commits after challenge's own final round: challenge's real
  // reviewed head is then an ANCESTOR of promotion.head, and replaying
  // challenge against the later head can misreport an unchanged policy as
  // invalidated or different — challenge round 3, confirmed. promotion.head
  // is only the right fallback when a stage genuinely has no retained
  // round of its own to read a head from.
  const stageRounds = run.rounds
    .filter((r) => r.stage === stage && r.dest === "issue" && r.round !== null)
    .sort((a, b) => b.round - a.round);
  for (const round of stageRounds) {
    const passes = Array.isArray(round.payload.passes) ? round.payload.passes : [];
    for (const pass of passes) {
      const head = pass.payload && pass.payload.reviewed_head;
      if (head) return head;
    }
  }
  if (run.state.promotion) return run.state.promotion.head;
  return "0".repeat(40);
}

// run.schema.json's run_id is `{type: "string", minLength: 1}` — no
// format/pattern restriction, so it may legitimately (per schema) contain
// path separators or ".." segments. shepherd round 1, Codex-confirmed
// (P1, severe): path.join(tmpRoot, run.runId) let a run_id like
// "../../somewhere" escape the mkdtempSync'd temp root entirely, after
// which buildRunDirectory's mkdirSync/writeFileSync calls create
// directories and overwrite fixed filenames (run.json, passes/*,
// adjudications/*) at that external location — this is the only place
// this otherwise read-only (gh-api-only) tool writes to the local
// filesystem at all.
//
// A resolve-and-check-prefix guard (round 1's first attempt) stops the
// escape but not collision: shepherd round 2, Codex-confirmed (P2) —
// distinct schema-valid ids like "a" and "a/." both normalize to the same
// joined path, and buildRunDirectory never clears a directory before
// writing into it, so a second run in the same --replay batch could
// silently inherit and be scored against the first run's files. Hashing
// the id into the directory name fixes both concerns in one step: a hex
// digest can never contain a path separator (containment) and collides
// only as often as SHA-256 does (uniqueness) — simpler than a
// resolve-and-check guard on the raw value.
function runReplayDir(base, runId) {
  return path.join(path.resolve(base), sha256(runId).slice(0, 16));
}

function replayOneRun(run, { policyPath, exitScriptPath, tmpRoot, repoRoot }) {
  const runDir = runReplayDir(tmpRoot, run.runId);
  buildRunDirectory(run.record.body, run.rounds, runDir);
  const diffs = [];
  // A stage that could not be recomputed at all (exec failure, or
  // dev-flow-exit.mjs's own outcome:"indeterminate") makes the WHOLE run's
  // replay result indeterminate, not merely one more diffs[] entry to
  // compare against a recorded exit — shepherd round 3, Codex-confirmed
  // (P1): round 2's fix pushed an error-shaped diffs[] entry for the
  // indeterminate case but never set indeterminate on the RETURNED
  // result, so cliReplay's own classification (results.filter(r =>
  // !r.indeterminate && r.diffs.length > 0)) still counted the run among
  // ordinary policy disagreements and reported zero indeterminate runs.
  // The pre-existing exec-failure branch had the exact same gap; both are
  // fixed together here rather than patching only the newer one.
  let indeterminateReason = null;
  for (const stage of ["challenge", "review"]) {
    // A stage is in scope for replay if it has round evidence OR a
    // recorded stage_transitions entry — shepherd round 5, Codex-confirmed
    // (P1): requiring round evidence ALONE skipped a stage resolved to cap
    // 0 (disabled), which has a valid "capped: disabled" stage_transitions
    // entry and legitimately zero round comments — even when the
    // CANDIDATE policy under replay would enable it (cap > 0), which
    // should recompute "continue" for that zero-round trajectory.
    // Skipping instead of comparing reported a false policy-equivalence:
    // no diff, when the candidate policy genuinely disagrees with what
    // was recorded. Round evidence alone (no stage_transitions entry) must
    // still qualify too — a stage_transitions entry is not guaranteed to
    // exist for every stage a real record's own tests exercise via round
    // evidence directly. recordedExitFor (below) already reads
    // stage_transitions directly and needs no round evidence either.
    const hasRounds = run.rounds.some((r) => r.stage === stage && r.dest === "issue" && r.round !== null);
    const wasVisited = hasRounds || run.state.stage_transitions.some((t) => t.stage === stage);
    if (!wasVisited) continue;
    const currentHead = currentHeadForStage(run, stage);
    const { verdict, error } = invokeExitScript(exitScriptPath, { runDir, stage, policyPath, currentHead, repoRoot });
    const recordedText = recordedExitFor(run.state, stage);
    const recorded = recordedOutcome(recordedText);
    if (error) {
      diffs.push({ stage, recorded: recordedText, recomputed: null, error });
      indeterminateReason = indeterminateReason || `${stage}: ${error}`;
      continue;
    }
    // dev-flow-exit.mjs deliberately emits outcome:"indeterminate" (exit
    // 2) when it cannot verify a reconstructed trajectory — shepherd
    // round 2, Codex-confirmed (P1): this was never distinguished from an
    // ordinary recomputed outcome, so an indeterminate verdict was
    // compared against the recorded exit like any other and reported as
    // a POLICY DISAGREEMENT, when the actual failure mode is "could not
    // verify at all", unrelated to the candidate policy under test.
    if (verdict.outcome === "indeterminate") {
      const reason = `exit script could not verify this trajectory: ${verdict.reason || "indeterminate"}`;
      diffs.push({ stage, recorded: recordedText, recomputed: null, error: reason });
      indeterminateReason = indeterminateReason || `${stage}: ${reason}`;
      continue;
    }
    if (verdict.outcome !== recorded) {
      diffs.push({ stage, recorded: recordedText, recomputed: verdict.outcome, reason: verdict.reason });
    }
  }
  if (indeterminateReason !== null) {
    return { runId: run.runId, issue: run.issueNumber, diffs, indeterminate: true, reason: indeterminateReason };
  }
  return { runId: run.runId, issue: run.issueNumber, diffs };
}

function replayAll(runs, { policyPath, exitScriptPath, repoRoot }) {
  const tmpRoot = mkdtempSync(path.join(tmpdir(), "dev-flow-stats-replay-"));
  try {
    return runs.map((run) => {
      if (run.status === "indeterminate") {
        return { runId: run.runId, issue: run.issueNumber, diffs: [], indeterminate: true, reason: run.reason };
      }
      // One run's own EvidenceError (e.g. an indeterminate exit-script
      // result) must not abort the whole batch — the same per-run
      // isolation this file applies everywhere else (harvestOneRunRecord,
      // findRunRecord's per-run_id grouping).
      try {
        return replayOneRun(run, { policyPath, exitScriptPath: exitScriptPath || DEFAULT_EXIT_SCRIPT, tmpRoot, repoRoot: repoRoot || process.cwd() });
      } catch (err) {
        if (err instanceof EvidenceError) {
          return { runId: run.runId, issue: run.issueNumber, diffs: [], indeterminate: true, reason: err.message };
        }
        throw err;
      }
    });
  } finally {
    rmSync(tmpRoot, { recursive: true, force: true });
  }
}

export {
  harvestRunsForIssue,
  discoverAllRuns,
  computeClosedCohortMetric,
  computeIssueVerdict,
  isStale,
  renderTrajectory,
  renderTrajectoryTable,
  replayAll,
  replayOneRun,
  DEFAULT_EXIT_SCRIPT,
  entryDigest,
  verifyChain,
  verifyRunRecordChains,
  reconstructAsOf,
  assembleListedEvidence,
  findOrphanEvidence,
  buildRunDirectory,
  CHAIN_FIELDS,
  GENESIS,
  ghApiPaginated,
  ghApiOne,
  fetchIssueList,
  fetchIssueComments,
  fetchPrComments,
  GhError,
  parseMarker,
  fencedPayloadText,
  sha256,
  payloadDigest,
  canonicalDigest,
  canonicalJson,
  commentActorId,
  isTrustedFor,
  markedComments,
  markerKey,
  resolveCanonical,
  findRunRecord,
  EvidenceError,
  assertAuthorizedCeilingProjection,
  RUN_STAGES,
  firstSeen,
  resolveRegistryTrustedActorIds,
  createRegistryTrustResolver,
  readRegistryAllowlist,
};

// ---------------------------------------------------------------------------
// CLI
// ---------------------------------------------------------------------------

// shepherd round 2, Codex-confirmed (P2): every --key was accepted and
// stored regardless of whether anything ever reads it, so a typo (--asof
// instead of --as-of) silently no-opped — the mistyped flag's own check
// (requiredArgValue et al.) never runs because nothing asks for
// args["asof"], and the command exits 0 with live data mislabeled as the
// requested historical cutoff. Especially hazardous for reproducibility:
// the output stays plausible, nothing signals the mistake.
const KNOWN_FLAGS = new Set([
  "as-of", "config", "exit-script", "json", "policy", "replay", "repo",
  "record-dir", "repo-root", "run", "since", "stale-after-days", "trusted-actor-id",
  "trusted-actors-file",
]);

function parseArgs(argv) {
  const args = { "trusted-actor-id": [] };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (!a.startsWith("--")) continue;
    const key = a.slice(2);
    if (!KNOWN_FLAGS.has(key)) {
      console.error(`dev-flow-stats: unrecognized option --${key}`);
      return null;
    }
    const next = argv[i + 1];
    const takesValue = next !== undefined && !next.startsWith("--");
    if (key === "trusted-actor-id") {
      if (!takesValue) {
        console.error("dev-flow-stats: --trusted-actor-id requires a value");
        return null;
      }
      args["trusted-actor-id"].push(next);
      i++;
      continue;
    }
    if (takesValue) {
      args[key] = next;
      i++;
    } else {
      args[key] = true;
    }
  }
  return args;
}

// The operator's configured selection of trusted orchestrators
// (ai/schemas/README.md "Trust root: the registry allowlist, pinned per
// write"). NOT the root of trust: that is agent-registry.json's
// `trusted_orchestrator_actor_ids` at the revision in effect for each
// write (#741; createRegistryTrustResolver above), and this set can only
// ever NARROW it — an id configured here but absent from the governing
// registry revision authenticates nothing. It exists so a harvest can be
// scoped to particular orchestrators (one human, or Foreman's account)
// without editing the registry, and so an operator states explicitly whose
// evidence a report is about. --trusted-actor-id is direct/repeatable;
// --trusted-actors-file names a JSON {"trusted_actor_ids": [...]} document
// (a config file, for a caller that keeps this list alongside other
// deployment config rather than passing it flag-by-flag). Both are
// unioned; at least one id from either source is required.
function requireTrustedActorIds(args) {
  const fromFlags = (args["trusted-actor-id"] || []).map(Number);
  let fromFile = [];
  if (args["trusted-actors-file"]) {
    let doc;
    try {
      doc = JSON.parse(readFileSync(args["trusted-actors-file"], "utf8"));
    } catch (err) {
      console.error(`dev-flow-stats: could not read/parse --trusted-actors-file: ${err.message}`);
      return null;
    }
    if (!Array.isArray(doc.trusted_actor_ids)) {
      console.error('dev-flow-stats: --trusted-actors-file must contain {"trusted_actor_ids": [...]}');
      return null;
    }
    // JSON values are already typed — shepherd round 6, Codex-confirmed
    // (P2): coercing every entry with Number() (originally added for
    // --trusted-actor-id's own CLI strings, always strings from argv)
    // also silently coerced a boolean/string/null/object entry from this
    // FILE, e.g. Number(true) === 1, converting a malformed
    // security-sensitive config entry into a real, trusted actor id
    // instead of rejecting it. File entries are validated by their OWN
    // declared type; only command-line strings are ever coerced.
    if (!doc.trusted_actor_ids.every((v) => typeof v === "number")) {
      console.error('dev-flow-stats: --trusted-actors-file "trusted_actor_ids" entries must be JSON numbers — a boolean, string, null, or object is never silently converted to an actor id');
      return null;
    }
    fromFile = doc.trusted_actor_ids;
  }
  const all = [...fromFlags, ...fromFile];
  if (all.length === 0) {
    console.error(
      "dev-flow-stats: at least one --trusted-actor-id or --trusted-actors-file entry is required — evidence authored by anyone else is never trusted (ai/schemas/README.md \"Trust: actor ID, never a payload claim\")",
    );
    return null;
  }
  if (all.some((n) => !Number.isInteger(n) || n < 1)) {
    console.error("dev-flow-stats: every trusted actor id must be a positive integer");
    return null;
  }
  return new Set(all);
}

function groupRunsByIssue(runs) {
  const byIssue = new Map();
  for (const run of runs) {
    const list = byIssue.get(run.issueNumber) || [];
    list.push(run);
    byIssue.set(run.issueNumber, list);
  }
  return byIssue;
}

const DEFAULT_STALE_AFTER_DAYS = 7;

// An invalid date string silently becomes NaN through Date.parse, which
// every cutoff/window comparison in this file treats as "excludes
// everything" rather than an error — the command would exit 0 with a
// plausible-looking, silently wrong empty metric instead of refusing bad
// input. Challenge round 2, confirmed (P2).
// parseArgs stores `true` (not a string) for a value-taking flag with no
// following value (e.g. `--as-of --json` or `--as-of` at the end of argv)
// — review round 2, confirmed (P2): callers were narrowing that case with
// `typeof x === "string" ? x : null`, which reads `true` exactly like
// "flag omitted" and silently falls back to the default instead of
// reporting a usage error, despite the CLI documenting these as
// value-required options.
function requiredArgValue(flagName, rawValue) {
  if (rawValue === undefined) return { ok: true, value: null };
  if (rawValue === true) {
    return { ok: false, error: `dev-flow-stats: --${flagName} requires a value` };
  }
  return { ok: true, value: rawValue };
}

// Same grammar as run.schema.json's own timestamp fields (UTC "Z" form
// only, no other offset spelling) — shepherd round 3, Codex-confirmed
// (P2): Date.parse() alone accepts values that are not the documented
// ISO-8601 form at all (a bare "0", a US-style "09/03/2026") and, worse,
// a timezone-less "2026-09-03T12:00:00" parses as LOCAL time — an
// environment-dependent cutoff for a tool whose whole point is
// reproducible historical scoping. Reject anything that doesn't match
// the grammar before ever calling Date.parse on it.
const ISO_TIMESTAMP_RE = /^([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})(?:\.[0-9]+)?Z$/;

// The regex above only proves DIGIT SHAPE, not calendar validity —
// shepherd round 4, Codex-confirmed (P2): Date.parse("2026-02-30T00:00:00Z")
// (calendar-invalid: February has no 30th) does not return NaN, it
// silently NORMALIZES to 2026-03-02T00:00:00.000Z, so the regex-only check
// let a mistyped cutoff silently scope a historical query to a different
// day than the one requested. A round-trip string comparison against
// toISOString() cannot detect this either without ALSO rejecting every
// ordinary caller that omits fractional seconds (toISOString() always
// emits exactly ".000", so "...T12:00:00Z" round-trips to
// "...T12:00:00.000Z" — a real, common, valid input that never string-
// matches its own round trip). Comparing each captured calendar component
// against the PARSED date's own UTC getters sidesteps both problems: it
// rejects an out-of-range date (JS Date arithmetic "fixes" it into a
// different one instead of failing) while still accepting any valid
// fractional-seconds spelling.
function isCalendarValid(match, epoch) {
  const d = new Date(epoch);
  return (
    d.getUTCFullYear() === Number(match[1]) &&
    d.getUTCMonth() + 1 === Number(match[2]) &&
    d.getUTCDate() === Number(match[3]) &&
    d.getUTCHours() === Number(match[4]) &&
    d.getUTCMinutes() === Number(match[5]) &&
    d.getUTCSeconds() === Number(match[6])
  );
}

function parseIsoDateArg(flagName, value) {
  if (value === null) return { ok: true, value: null };
  const match = ISO_TIMESTAMP_RE.exec(value);
  const epoch = match ? Date.parse(value) : NaN;
  if (!match || Number.isNaN(epoch) || !isCalendarValid(match, epoch)) {
    return { ok: false, error: `dev-flow-stats: --${flagName} is not a valid ISO-8601 timestamp: ${JSON.stringify(value)}` };
  }
  return { ok: true, value };
}

function cliMetrics(args) {
  const trustedActorIds = requireTrustedActorIds(args);
  if (!trustedActorIds) return 2;
  const asOfRequired = requiredArgValue("as-of", args["as-of"]);
  if (!asOfRequired.ok) {
    console.error(asOfRequired.error);
    return 2;
  }
  const asOfArg = parseIsoDateArg("as-of", asOfRequired.value);
  if (!asOfArg.ok) {
    console.error(asOfArg.error);
    return 2;
  }
  const sinceRequired = requiredArgValue("since", args.since);
  if (!sinceRequired.ok) {
    console.error(sinceRequired.error);
    return 2;
  }
  const sinceArg = parseIsoDateArg("since", sinceRequired.value);
  if (!sinceArg.ok) {
    console.error(sinceArg.error);
    return 2;
  }
  const asOf = asOfArg.value;
  const since = sinceArg.value;
  let staleAfterDays = DEFAULT_STALE_AFTER_DAYS;
  const staleRequired = requiredArgValue("stale-after-days", args["stale-after-days"]);
  if (!staleRequired.ok) {
    console.error(staleRequired.error);
    return 2;
  }
  if (staleRequired.value !== null) {
    staleAfterDays = Number(staleRequired.value);
    if (!Number.isFinite(staleAfterDays) || staleAfterDays <= 0) {
      console.error(`dev-flow-stats: --stale-after-days must be a positive number, got ${JSON.stringify(staleRequired.value)}`);
      return 2;
    }
  }

  // Freeze one observation instant before discovery starts, rather than
  // letting each issue's own gh api call implicitly use whatever GitHub
  // returns at ITS OWN moment (no --as-of means cutoffEpoch=Infinity per
  // issue — nothing filtered, so each issue sees "now" as of when its own
  // request happened) while computeClosedCohortMetric separately computes
  // Date.now() only after the full scan finishes — shepherd round 5,
  // Codex-confirmed (P2): a --repo scan spans real wall-clock time across
  // many issues, so evidence landing mid-scan could be visible to an
  // early-scanned issue's own request but excluded from the LATER "now"
  // computeClosedCohortMetric uses for staleness, or vice versa — the
  // cohort would then depend on scan order/timing rather than one
  // observation instant, the same reproducibility guarantee an EXPLICIT
  // --as-of already provides. An explicit --as-of is untouched; this only
  // fills in the otherwise-implicit default, once, before either call.
  const effectiveAsOf = asOf ?? new Date().toISOString();
  const paths = retainedPaths(args);
  if (!paths) return 2;
  const coverage = paths.recordDir ? {} : null;
  let metric;
  try {
    metric = discoverAllRuns(args.repo, { trustedActorIds, asOf: effectiveAsOf, since, ...paths }, coverage,
      (runs) => computeClosedCohortMetric(args.repo, groupRunsByIssue(runs), { staleAfterDays, asOf: effectiveAsOf, since }));
  } catch (err) {
    console.error(`dev-flow-stats: ${err.message}`);
    return err instanceof EvidenceError ? 3 : 2;
  }

  metric.escapes = summarizeEscapes(coverage, since);
  if (args.json) {
    console.log(JSON.stringify(metric, null, 2));
  } else {
    const pct = metric.unattended_success_rate === null ? "n/a" : `${(metric.unattended_success_rate * 100).toFixed(1)}%`;
    console.log(`unattended-success: ${metric.unattended_success_count}/${metric.cohort_size} (${pct})`);
    console.log(`answered-prompts: ${metric.answered_prompts_count} (reported separately; excluded from success metric)`);
    console.log(`asked: ${metric.asked_count}`);
    const formatCounts = (counts) => Object.entries(counts).map(([key, n]) => `${key}=${n}`).join(", ") || "none";
    if (coverage?.unavailable) {
      console.log("escape coverage unavailable: discovery failed, recurrence unavailable");
    } else {
      if (!coverage) console.log("escape coverage unavailable: supply --record-dir");
      else if (coverage.issues.size || coverage.prs.size) {
        console.log(`escape coverage incomplete: issues [${metric.escapes.incomplete_issues}], PRs [${metric.escapes.incomplete_prs ?? []}]`);
      }
      console.log(`recorded escapes: ${metric.escapes.total}`);
      console.log(`escapes by missed stage: ${formatCounts(metric.escapes.by_stage)}`);
      console.log(`escapes by finder: ${formatCounts(metric.escapes.by_finder)}`);
      if (metric.escapes.provisional) {
        const reasons = [];
        if (coverage.unverified) reasons.push("unverified retained attribution");
        if (coverage.partial) reasons.push("incomplete retained inventory");
        if (coverage.unscoped.size) reasons.push(`unscoped PRs [${metric.escapes.unscoped_prs}]`);
        console.log(`escape counts provisional, recurrence unavailable: ${reasons.join(", ")}`);
      } else console.log(`recurring escape classes: ${coverage ? formatCounts(metric.escapes.recurring_classes) : "unavailable"}`);
    }
    console.log(`post-ready human fixes: ${metric.post_ready_fix_count}`);
    // shepherd round 3, Codex-confirmed (P2): computeClosedCohortMetric
    // explicitly preserves post-ready-fix uncertainty as its own count
    // (a commit whose first_seen could not be resolved), but the
    // human-readable form printed only the confirmed count — a reader
    // saw "post-ready human fixes: 0" with no hint that some commits
    // could not be determined at all.
    if (metric.post_ready_fix_indeterminate_count > 0) console.log(`post-ready human fixes indeterminate (could not resolve commit visibility): ${metric.post_ready_fix_indeterminate_count}`);
    if (metric.indeterminate_count > 0) console.log(`indeterminate (broken/forged evidence, excluded above): ${metric.indeterminate_count}`);
    console.log("");
    console.log("issue  closed  success  interventions  asked  prompts");
    for (const row of metric.per_issue) {
      if (row.indeterminate) {
        console.log(`#${row.issueNumber}  INDETERMINATE — ${row.reasons.join("; ")}`);
        continue;
      }
      if (!row.closed) {
        console.log(`#${row.issueNumber}  no (not yet terminal / not stale)`);
        continue;
      }
      console.log(`#${row.issueNumber}  yes  ${row.success}  ${row.interventions}  ${row.asked}  ${row.answered_prompts}`);
    }
  }
  return 0;
}

// Integration Codex cycle 1 (P2), confirmed and fixed: an omitted
// --repo-root defaulted to process.cwd() — correct only when the caller
// happens to already be at the repository root. Launched from a
// subdirectory (e.g. a wrapper resolving its own toplevel but invoking this
// CLI without changing directory), that pointed the local-record path at
// "<subdirectory>/.devflow.toml", which does not exist, reporting the
// evidence indeterminate. Resolve the actual git toplevel instead; an
// explicit --repo-root still always wins, and process.cwd() remains the
// fallback for the (rare) case of running outside a git checkout entirely.
function defaultRepoRoot() {
  try {
    const result = spawnSync("git", ["rev-parse", "--show-toplevel"], { encoding: "utf8" });
    const trimmed = result.status === 0 && typeof result.stdout === "string" ? result.stdout.trim() : "";
    if (trimmed) return trimmed;
  } catch {
    // fall through to cwd
  }
  return process.cwd();
}

function retainedPaths(args) {
  for (const flag of ["record-dir", "repo-root", "exit-script"]) {
    if (args[flag] === undefined) continue;
    const arg = requiredArgValue(flag, args[flag]);
    if (!arg.ok) {
      console.error(arg.error);
      return null;
    }
    try {
      const info = statSync(arg.value);
      if (flag === "exit-script" ? info.isFile() : info.isDirectory()) continue;
    } catch {
      // Missing and unreadable paths are both usage errors.
    }
    console.error(`dev-flow-stats: --${flag} requires an existing ${flag === "exit-script" ? "file" : "directory"}: ${arg.value}`);
    return null;
  }
  return { recordDir: args["record-dir"] ?? null, repoRoot: args["repo-root"] ?? defaultRepoRoot(),
    exitScriptPath: args["exit-script"] ?? DEFAULT_EXIT_SCRIPT };
}

function cliRun(args) {
  const trustedActorIds = requireTrustedActorIds(args);
  if (!trustedActorIds) return 2;
  const asOfRequired = requiredArgValue("as-of", args["as-of"]);
  if (!asOfRequired.ok) {
    console.error(asOfRequired.error);
    return 2;
  }
  const asOfArg = parseIsoDateArg("as-of", asOfRequired.value);
  if (!asOfArg.ok) {
    console.error(asOfArg.error);
    return 2;
  }
  const asOf = asOfArg.value;
  const paths = retainedPaths(args);
  if (!paths) return 2;
  let runs;
  try {
    runs = discoverRunsForId(args.repo, args.run, { trustedActorIds, asOf, ...paths });
  } catch (err) {
    console.error(`dev-flow-stats: ${err.message}`);
    return err instanceof EvidenceError ? 3 : 2;
  }
  const run = runs.find((r) => r.runId === args.run);
  if (!run) {
    const issueNumber = issueNumberFromRunId(args.run);
    const searched = issueNumber === null
      ? `searched every issue's run record in ${args.repo}`
      : `searched issue #${issueNumber} in ${args.repo}`;
    if (args.json) console.log(JSON.stringify({ status: "run-not-found", run_id: args.run }));
    console.error(`dev-flow-stats: run "${args.run}" not found (${searched})`);
    return 1;
  }
  if (run.status === "indeterminate") {
    console.error(`dev-flow-stats: indeterminate: run "${args.run}" — ${run.reason}`);
    return 3;
  }
  if (run.status === "record-missing") {
    if (args.json) console.log(JSON.stringify({ status: "record-missing", run_id: run.runId, issue: run.issueNumber, run_dir: run.runDir }));
    console.error(`dev-flow-stats: record-missing: authenticated evidence names run "${args.run}", but ${run.runDir}/run.json does not exist`);
    return 1;
  }
  if (run.status === "evidence-only") {
    const report = { status: "evidence-only", run_id: run.runId, issue: run.issueNumber, pr_binding: null, marker_facts: run.markerFacts, untrusted_marker_facts: run.untrustedMarkerFacts || [], legacy_also_present: Boolean(run.legacyAlsoPresent) };
    console.log(args.json ? JSON.stringify(report, null, 2) : `run ${run.runId} (issue #${run.issueNumber}) — evidence-only\nmarkers: ${JSON.stringify(run.markerFacts)}${report.legacy_also_present ? "\nlegacy-also-present: true" : ""}`);
    return 0;
  }
  let trajectory;
  try {
    trajectory = renderTrajectory(run);
  } catch (err) {
    if (!(err instanceof EvidenceError)) throw err;
    console.error(`dev-flow-stats: indeterminate: run "${args.run}" — ${err.message}`);
    return 3;
  }
  console.log(args.json ? JSON.stringify(trajectory, null, 2) : renderTrajectoryTable(trajectory, asOf));
  return 0;
}

function cliReplay(args) {
  const trustedActorIds = requireTrustedActorIds(args);
  if (!trustedActorIds) return 2;
  const policyPath = args.policy || args.config;
  if (!policyPath) {
    console.error("dev-flow-stats: --replay requires --policy <file> (--config is accepted as an alias)");
    return 2;
  }
  if (!existsSync(policyPath)) {
    console.error(`dev-flow-stats: --policy path does not exist: ${policyPath}`);
    return 2;
  }
  const exitScriptPath = args["exit-script"] || DEFAULT_EXIT_SCRIPT;
  if (!existsSync(exitScriptPath)) {
    console.error(`dev-flow-stats: exit script does not exist: ${exitScriptPath}`);
    return 2;
  }
  // Defaults to the resolved git toplevel (integration Codex cycle 1) —
  // only needed when --repo names a repository other than the current
  // checkout, or a checkout missing the retained remote commits. See
  // invokeExitScript.
  const repoRoot = args["repo-root"] || defaultRepoRoot();
  if (typeof repoRoot !== "string" || !existsSync(repoRoot)) {
    console.error(`dev-flow-stats: --repo-root path does not exist: ${repoRoot}`);
    return 2;
  }

  let runs;
  try {
    runs = discoverAllRuns(args.repo, { trustedActorIds, asOf: null });
  } catch (err) {
    console.error(`dev-flow-stats: ${err.message}`);
    return err instanceof EvidenceError ? 3 : 2;
  }
  const results = replayAll(runs, { policyPath, exitScriptPath, repoRoot });
  const indeterminate = results.filter((r) => r.indeterminate);
  const withDiffs = results.filter((r) => !r.indeterminate && r.diffs.length > 0);

  if (args.json) {
    console.log(JSON.stringify(results, null, 2));
  } else {
    console.log(`replayed ${results.length} run(s), ${withDiffs.length} differ from their recorded exit, ${indeterminate.length} indeterminate`);
    for (const r of indeterminate) console.log(`run ${r.runId} (issue #${r.issue}): INDETERMINATE — ${r.reason}`);
    for (const r of withDiffs) {
      console.log(`run ${r.runId} (issue #${r.issue}):`);
      for (const d of r.diffs) {
        if (d.error) console.log(`  ${d.stage}: could not recompute — ${d.error}`);
        else console.log(`  ${d.stage}: recorded=${d.recorded} recomputed=${d.recomputed} (${d.reason})`);
      }
    }
  }
  return 0;
}

function main() {
  const args = parseArgs(process.argv.slice(2));
  if (!args) return 2;
  if (!args.repo || typeof args.repo !== "string") {
    console.error(
      "usage: dev-flow-stats.mjs --repo <owner/repo> --trusted-actor-id <id> [--record-dir <path>] [--since <iso8601>] [--as-of <iso8601>] [--json]\n" +
        "       dev-flow-stats.mjs --repo <owner/repo> --run <run_id> --trusted-actor-id <id> [--record-dir <path>] [--as-of <iso8601>] [--json]\n" +
        "       dev-flow-stats.mjs --repo <owner/repo> --replay --policy <file> --trusted-actor-id <id> [--exit-script <path>] [--json]",
    );
    return 2;
  }
  if (args.replay) return cliReplay(args);
  if (args.run) return cliRun(args);
  return cliMetrics(args);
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
