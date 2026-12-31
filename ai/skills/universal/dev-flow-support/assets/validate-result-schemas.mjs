#!/usr/bin/env node
// validate-result-schemas.mjs — schema-check one dev-flow-v2 result/record
// fixture, plus the receipt-validation checks a raw JSON Schema cannot
// express because they read a sibling field outside the instance a payload
// schema validates (envelope vs payload) or need context from other
// documents in the same run (prior passes, prior adjudications, the active
// run).
//
// Usage:
//   validate-result-schemas.mjs <kind> <file> [options]
//
//   kind: brief | envelope | implementer | challenger | reviewer | integrator | adjudication | run | plan | lane-status | stage-outcome
//   `brief` accepts rendered Markdown, extracts the fenced JSON fact block
//   between the schema-bound-envelope delimiters, derives `body` from every
//   byte outside that block, then validates brief.envelope.schema.json.
//   `envelope` dispatches on the instance's own `role` field (after the
//   envelope schema itself passes) and runs exactly the same payload +
//   receipt checks as invoking the role's own kind name directly — it is
//   not a payload-blind mode, just a way to validate a full result without
//   the caller having to already know its role.
//
//   --prev <file.json>            (lane-status only) validate the previous status
//                                 and require seq to increase by exactly 1.
//   --known-ids <file.json>       JSON array of finding ids already used
//                                 elsewhere in the run (challenger, reviewer,
//                                 and integrator) — rejects a collision (spec:
//                                 "a finding id is unique within the run by
//                                 construction").
//   --run-id <id>                 The active run's run_id. Must be given
//   --initiated-by <human|foreman>  together with --initiated-by — one
//                                 without the other is a usage error, not a
//                                 guaranteed-mismatch: rejects an envelope
//                                 whose `run` names a different run.
//   --pass <envelope.json>        (adjudication only, repeatable) the
//                                 envelope this document adjudicates: for
//                                 stage challenge, a REVIEWER envelope (a
//                                 pre-#635 trajectory) or a CHALLENGER one
//                                 (post-#635); stage review is REVIEWER-only
//                                 (that role never split); stage integration
//                                 is INTEGRATOR-only (the document's own
//                                 `stage` decides which set applies — read before
//                                 parsing the rest of argv, since --pass may
//                                 appear anywhere). Each file is itself
//                                 validated in full (envelope schema + its
//                                 role's payload + its own receipt checks,
//                                 no run context) before anything else
//                                 runs; an invalid --pass file fails
//                                 immediately, naming that file. With one or
//                                 more --pass, the document is cross-checked
//                                 against the UNION of their findings:
//                                 completeness, and that every pass agrees
//                                 with the others (and the document) on
//                                 run_id/initiated_by/stage/round/
//                                 reviewed_head — and, when --run-id/
//                                 --initiated-by are also given, that every
//                                 pass agrees with THAT active run too. For
//                                 stage challenge/review this also checks
//                                 reviewer_priority fidelity and that every
//                                 pass names a distinct finder; stage
//                                 integration skips both — an integrator
//                                 payload carries no finder and its
//                                 findings carry no reviewer-asserted
//                                 priority to compare against.
//   --known-adjudicated <file.json>  (adjudication only) JSON array of
//                                 finding ids already adjudicated in an
//                                 earlier round document of this run —
//                                 rejects a collision (a finding is
//                                 adjudicated in exactly one round document,
//                                 ever).
//   --adjudication <file.json>   (run only, repeatable) an adjudication
//                                 document. Each file is itself validated as
//                                 a full adjudication document before
//                                 anything else runs; an invalid file fails
//                                 immediately, naming that file. With one or
//                                 more --adjudication, every settlement's
//                                 finding_id must be adjudicated exactly
//                                 once across the supplied documents, with
//                                 disposition `defer`. Cross-checking an
//                                 --adjudication document against its
//                                 source pass(es) is out of scope for this
//                                 validator — it needs the run's full
//                                 trajectory, not just this one document —
//                                 and is left to the exit script (#636).
//   --no-adjudications           (run only) an explicit "confirmed zero":
//                                 there is genuinely no adjudication history
//                                 for this run yet (a fresh kickoff, or one
//                                 that never needed to adjudicate anything),
//                                 as opposed to --adjudication simply not
//                                 having been supplied. Runs the same
//                                 settlement checks --adjudication would,
//                                 against the empty set — any settlement at
//                                 all is then rejected, since nothing can
//                                 have adjudicated it. Satisfies --receipt's
//                                 requirement for `run` in place of a real
//                                 --adjudication file. Mutually exclusive
//                                 with --adjudication (a usage error).
//   --schemas-dir <dir>          Directory holding the *.schema.json family.
//                                 Overrides RESULT_SCHEMAS_DIR, which
//                                 overrides the default of `schemas/`
//                                 BESIDE THIS SCRIPT — the package's own
//                                 vendored copy, not a repository-root
//                                 `ai/schemas` (harmon-devkit#974; see
//                                 DEFAULT_SCHEMAS_DIR below). Resolved from
//                                 this script's own location, not the current
//                                 working directory — so the validator finds
//                                 its schemas the same way regardless of the
//                                 caller's cwd.
//   --receipt                    Require every context flag applicable to
//                                 this invocation's <kind> (envelope kinds:
//                                 --run-id/--initiated-by; challenger,
//                                 reviewer: also --known-ids; integrator:
//                                 also --known-ids and --integrator-record,
//                                 plus --codex-state/--codex-repo-dir only
//                                 when its cycle is non-null;
//                                 adjudication: --pass and
//                                 --known-adjudicated; run: --adjudication)
//                                 — a missing one is a
//                                 usage error (exit 2), not a silently
//                                 narrower check. Without --receipt, an
//                                 omitted flag simply skips the checks it
//                                 would have fed (named in the success
//                                 message's "context skipped" list) — the
//                                 orchestrator's real invocation always
//                                 uses --receipt; a bare invocation is for
//                                 one-off schema/fixture work where the run
//                                 context genuinely is not available.
//   --receipts <run.json>         (run only) Strict mode: load the run
//                                 record from this file and use its
//                                 `receipts` array as the trusted event
//                                 sequence. When supplied, every
//                                 --adjudication document must correspond
//                                 to entries in the receipt sequence — its
//                                 stage must appear as a transition receipt
//                                 — mirroring how dev-flow-exit.mjs
//                                 validates passes against
//                                 run.json.receipts. Without it, supplied
//                                 context documents are trusted as-is (the
//                                 default for authoring/fixture work where
//                                 the receipt sequence is not available).
//                                 Opt-in and independent of --receipt:
//                                 --receipt requires applicable context
//                                 FLAGS; --receipts binds the supplied
//                                 documents to the trusted event log.
//
// The success message always names any applicable context flag that was
// NOT given, e.g. "reviewer result OK (role=reviewer, status=completed,
// context skipped: --known-ids, --run-id)" — so a bare (non-"--receipt")
// invocation's reduced guarantee is visible, not silent.
//
// Exit 0 and a one-line summary when the fixture is valid; exit 1 and every
// violation (one per line) otherwise. A usage error (bad kind, missing
// file, a paired flag given alone, or a --receipt-required flag missing)
// exits 2.
import { adjudicationSources, hasExplicitGrouping, mismatchedGroup, representativeSource, isRunStage, isAllowedStageEdge } from './dev-flow-exit.mjs'
import { pathMatches } from './lib/fence-match.mjs'
import { SESSION_LIMITS } from './devflow-policy.mjs'
import { sourcedLimits, planGraph, issueKey, itemRepository, repository } from './run-record.mjs'
import { validateCapAuthorizations } from './lib/cap-authorizations.mjs'
import { DIRECTIVE_CONTENT_FIELDS, carriedFindings, directiveLabel, epochErrors, replayDirectives } from './lib/directives.mjs'
import fs from 'node:fs'
import path from 'node:path'
import process from 'node:process'
import { createHash } from 'node:crypto'
import { fileURLToPath } from 'node:url'
import { createSchemaValidator, canonicalJson } from './lib/json-schema-subset.mjs'
import { authenticateIntegratorReceipt, integratorReceiptObservationErrors } from './lib/integrator-receipt-auth.mjs'

// The package's OWN schema copy, resolved from this file's location — never a
// repository-root `ai/schemas`. A vendored consumer has no `ai/` tree, and the
// depth from an asset to a repository root differs between this source tree
// (`dev-flow-support/assets`) and a flattened consumer one
// (`.claude/skills/dev-flow-support/assets`), so a root-relative default is
// wrong in at least one of them (harmon-devkit#974, ruling 2). `ai/schemas/`
// stays the authoring source of truth; `assets/schemas/` is its byte-identical
// copy, asserted by `task test:schema-parity`.
const DEFAULT_SCHEMAS_DIR = path.resolve(path.dirname(fileURLToPath(import.meta.url)), 'schemas')
const KINDS = ['brief', 'envelope', 'implementer', 'challenger', 'reviewer', 'integrator', 'adjudication', 'run', 'plan', 'lane-status', 'stage-outcome']
const FINDING_ID = /^(challenge|review|integration)-r([1-9][0-9]*)-(.+)-([1-9][0-9]*)$/
const SHA_PATTERN = /^[0-9a-f]{40}$/
const BRIEF_BEGIN = '<!-- BEGIN SCHEMA-BOUND ENVELOPE FACTS -->'
const BRIEF_END = '<!-- END SCHEMA-BOUND ENVELOPE FACTS -->'
const DOUBLE_BRACE_PLACEHOLDER = /\{\{[A-Za-z0-9_-]+\}\}/
// A bare positive integer (same-repo follow-up) or an owner/repo#N qualified
// form (a cross-repository follow-up) -- the same qualification track-work's
// own convention already requires for a bare #<n> anywhere it could mean two
// different trackers (harmon-devkit#639 gauntlet challenge round 3: the
// bare-only pattern made a schema-valid settlement impossible for the
// cross-repo case the integrate skill's own text documents).
const ISSUE_NUMBER_PATTERN = /^(?:[1-9][0-9]*|[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+#[1-9][0-9]*)$/

function usage() {
  console.error(
    'usage: validate-result-schemas.mjs <brief|envelope|implementer|challenger|reviewer|integrator|adjudication|run|plan|lane-status|stage-outcome> <file> ' +
      '[--known-ids <file.json>] [--run-id <id> --initiated-by <human|foreman>] ' +
      '[--pass <file.json> ...] [--known-adjudicated <file.json>] [--adjudication <file.json> ...] ' +
      '[--prev <file.json>] [--no-adjudications] [--schemas-dir <dir>] [--receipt] [--receipts <run.json>] ' +
      '[--integrator-record <run.json> --codex-state <state.json> --codex-repo-dir <dir>]'
  )
}

// resolveSchemasDir ARGV — a --schemas-dir flag can appear anywhere in argv
// (parseArgs below processes flags in a single left-to-right pass, but
// --pass/--adjudication resolve and validate their context files, which need
// SCHEMAS_DIR, DURING that same pass — so the directory must be known before
// parseArgs starts, not discovered mid-parse). Scanned independently of
// position for that reason; precedence is flag > RESULT_SCHEMAS_DIR env > the
// script-relative default.
function resolveSchemasDir(argv) {
  const flagIndex = argv.indexOf('--schemas-dir')
  if (flagIndex !== -1) {
    const dir = argv[flagIndex + 1]
    if (!dir) {
      console.error('validate-result-schemas: --schemas-dir requires a directory argument')
      usage()
      process.exit(2)
    }
    return path.resolve(dir)
  }
  if (process.env.RESULT_SCHEMAS_DIR) return path.resolve(process.env.RESULT_SCHEMAS_DIR)
  return DEFAULT_SCHEMAS_DIR
}

const SCHEMAS_DIR = resolveSchemasDir(process.argv.slice(2))

function loadJson(file) {
  try {
    return JSON.parse(fs.readFileSync(file, 'utf8'))
  } catch (error) {
    console.error(`validate-result-schemas: cannot read valid JSON from ${file}: ${error.message}`)
    process.exit(1)
  }
}

function loadSchema(basename) {
  return loadJson(path.join(SCHEMAS_DIR, basename))
}

// loadBrief FILE — the Markdown wire format has one machine-readable JSON
// object and one deliberately opaque body. The body is everything outside
// the delimited block; it is attached only after parsing so the schema can
// validate the complete envelope without forcing Markdown through JSON
// escaping or content rules.
function loadBrief(file) {
  let source
  try {
    source = fs.readFileSync(file, 'utf8')
  } catch (error) {
    return { instance: null, errors: [`$brief: cannot read ${file}: ${error.message}`] }
  }

  const errors = []

  const begin = source.indexOf(BRIEF_BEGIN)
  if (begin === -1) {
    errors.push('$brief: expected an ordered schema-bound envelope delimiter pair')
    return { instance: null, errors }
  }

  const blockStart = begin + BRIEF_BEGIN.length
  const openingFence = /^\s*```json\s*\n/.exec(source.slice(blockStart))
  if (!openingFence) {
    errors.push('$brief: envelope block must contain exactly one fenced ```json object')
    return { instance: null, errors }
  }

  const jsonStart = blockStart + openingFence[0].length
  const closingFence = /\n```[\t ]*(?=\r?\n|$)/.exec(source.slice(jsonStart))
  if (!closingFence) {
    errors.push('$brief: envelope block must contain exactly one fenced ```json object')
    return { instance: null, errors }
  }

  const closingFenceEnd = jsonStart + closingFence.index + closingFence[0].length
  const end = source.indexOf(BRIEF_END, closingFenceEnd)
  if (end === -1) {
    errors.push('$brief: expected an ordered schema-bound envelope delimiter pair')
    return { instance: null, errors }
  }

  const block = source.slice(begin + BRIEF_BEGIN.length, end).trim()
  if (DOUBLE_BRACE_PLACEHOLDER.test(block)) {
    errors.push('$brief: unresolved double-brace placeholder remains in envelope block')
  }

  const match = /^```json\s*\n([\s\S]*)\n```$/.exec(block)
  if (!match) {
    errors.push('$brief: envelope block must contain exactly one fenced ```json object')
    return { instance: null, errors }
  }

  let instance
  try {
    instance = JSON.parse(match[1])
  } catch (error) {
    errors.push(`$brief: envelope block is not valid JSON: ${error.message}`)
    return { instance: null, errors }
  }
  if (instance === null || typeof instance !== 'object' || Array.isArray(instance)) {
    errors.push('$brief: envelope block must parse to a JSON object')
    return { instance: null, errors }
  }
  if (Object.hasOwn(instance, 'body')) {
    errors.push('$brief.body: must be supplied as Markdown outside the envelope block')
  }

  const body = source.slice(0, begin) + source.slice(end + BRIEF_END.length)
  if (body.trim() === '') {
    errors.push('$brief.body: body is absent; Markdown must exist outside the envelope block')
  } else {
    instance.body = body
  }
  return { instance, errors }
}

function checkBreadthCeilings(breadth, location, errors) {
  if (breadth?.max_in_flight !== undefined && breadth.max_in_flight < breadth.max_parallel_agents) {
    errors.push(`${location}.max_in_flight: must be >= max_parallel_agents`)
  }
}

function checkBriefFacts(instance, errors) {
  checkBreadthCeilings(instance.breadth, "$brief.breadth", errors)
  // Lane labels already live in the rendered title and canonical sentinels;
  // do not add a competing inferred identity to the envelope schema.
  const ownLanes = new Set()
  const prose = []
  let fence = null
  for (const line of instance.body.split(/\r?\n/)) {
    const marker = /^ {0,3}(`{3,}|~{3,})(.*)$/.exec(line)
    if (fence) {
      if (marker && marker[1][0] === fence[0] && marker[1].length >= fence.length && !marker[2].trim()) fence = null
    } else if (marker && (marker[1][0] !== '`' || !marker[2].includes('`'))) {
      fence = marker[1]
    } else {
      prose.push(line)
    }
  }
  const heading = prose.join('\n').match(/^# Lane brief — (.+?)(?: \([^\n]+\))?$/m)
  if (heading) ownLanes.add(heading[1])
  const suffix = `-${instance.sentinels.attempt_nonce}`
  const sentinelPrefixes = { ready: 'MERGE-READY-', handoff: 'DRAFT-PUBLISHED-', blocked: 'BLOCKED-' }
  for (const field of ['ready', 'handoff', 'blocked']) {
    const sentinel = instance.sentinels[field]
    const prefix = sentinelPrefixes[field]
    if (!sentinel.startsWith(prefix)) {
      errors.push(`$brief.sentinels.${field}: sentinel ${JSON.stringify(sentinel)} must use prefix ${prefix}`)
      continue
    }
    if (sentinel.endsWith(suffix)) ownLanes.add(sentinel.slice(prefix.length, -suffix.length))
  }
  ownLanes.delete('')
  if (ownLanes.size === 0) errors.push('$brief: cannot derive its own lane identity from the title or sentinels')
  const overlaps = Array.isArray(instance.live_lane_overlaps) ? instance.live_lane_overlaps : [instance.live_lane_overlaps]
  for (const entry of overlaps) {
    // Every entry must first parse as the builder's canonical lane tuple.
    // Free-form prose cannot bypass the identity comparison.
    const identity = /^lane `([^`\r\n]+)` \((?:([A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+))?#([1-9][0-9]*), branch `([^`\r\n]+)`(?:, wave [1-9][0-9]*)?\)(?: [^\r\n]+)?$/.exec(entry)
    if (!identity) {
      errors.push('$brief.live_lane_overlaps: non-canonical lane tuple')
      continue
    }
    const ownRepo = /^https:\/\/github\.com\/([^/]+\/[^/]+)\/issues\//.exec(instance.issue.url)?.[1]?.toLowerCase()
    const sameRepo = identity[2] === undefined || identity[2].toLowerCase() === ownRepo
    if (ownLanes.has(identity[1]) || (sameRepo && Number(identity[3]) === instance.issue.number) || identity[4] === instance.branch) {
      errors.push('$brief.live_lane_overlaps: names its own lane by label, branch or issue')
    }
  }
  if (instance.branch !== instance.claim_handoff.branch) {
    errors.push(
      `$brief.branch: ${JSON.stringify(instance.branch)} does not match claim_handoff.branch ${JSON.stringify(instance.claim_handoff.branch)}`
    )
  }

  const nonce = instance.sentinels.attempt_nonce
  const terminalFields = ['ready', 'handoff', 'blocked']
  for (const field of terminalFields) {
    if (!instance.sentinels[field].endsWith(`-${nonce}`)) {
      errors.push(`$brief.sentinels.${field}: sentinel ${JSON.stringify(instance.sentinels[field])} must end with -${nonce}`)
    }
  }
  const terminalValues = terminalFields.map((field) => instance.sentinels[field])
  if (new Set(terminalValues).size !== terminalValues.length) {
    errors.push('$brief.sentinels: ready, handoff, and blocked must be pairwise distinct')
  }

  if (!isRealInstant(instance.deadline)) {
    errors.push(`$brief.deadline: ${JSON.stringify(instance.deadline)} is not a real instant`)
    return
  }

  if (!fs.existsSync(instance.record_directory)) return
  const runFile = path.join(instance.record_directory, 'run.json')
  let run
  try {
    run = JSON.parse(fs.readFileSync(runFile, 'utf8'))
  } catch (error) {
    errors.push(`$brief.record_directory: cannot read a valid run.json from ${instance.record_directory}: ${error.message}`)
    return
  }
  if (!run || typeof run.started_at !== 'string' || !isRealInstant(run.started_at)) {
    errors.push(`$brief.record_directory: ${runFile} has no real started_at instant`)
    return
  }
  if (Date.parse(instance.deadline) < Date.parse(run.started_at)) {
    errors.push(`$brief.deadline: ${instance.deadline} is before run started_at ${run.started_at}`)
  }
}

// loadIdArray FILE FLAG — a JSON array of strings, or exit 1 naming exactly
// what is wrong. Never silently disable the check a malformed file was
// meant to feed: `Array.isArray` guards downstream would otherwise treat
// "not an array" the same as "no flag given at all".
function loadIdArray(file, flag) {
  const data = loadJson(file)
  if (!Array.isArray(data) || !data.every((entry) => typeof entry === 'string')) {
    console.error(`validate-result-schemas: ${flag} file ${file} must be a JSON array of strings`)
    process.exit(1)
  }
  return data
}

// loadAndValidateContext FILE FLAG VALIDATE — load FILE and run VALIDATE
// (one of validateEnvelopeInstance / validateAdjudicationInstance) over it;
// any error fails immediately, naming FILE, before the primary document is
// ever cross-checked against it.
function loadAndValidateContext(file, flag, validate) {
  const data = loadJson(file)
  const errors = validate(data)
  if (errors.length > 0) {
    console.error(`validate-result-schemas: ${flag} file ${file} is invalid:`)
    for (const error of errors) console.error(`  FAIL: ${error}`)
    process.exit(1)
  }
  return data
}

function parseArgs(argv) {
  const [kind, file, ...rest] = argv
  if (!kind || !file || !KINDS.includes(kind)) {
    usage()
    process.exit(2)
  }
  // --pass's own expected role(s). --pass is parsed (and its file validated)
  // as the loop below reaches it, which may be before OR after this
  // document's own `stage` would otherwise be known — so peek at it now,
  // from the primary file already in hand, rather than discovering it
  // mid-parse.
  // Stage `review` has always been reviewer-only; stage `integration` is
  // integrator-only. Stage `challenge` now admits EITHER role: `reviewer`
  // for a pre-#635 trajectory (the single pre-split role covered both
  // stages) or `challenger` going forward — peeking a fixed single expected
  // role here would reject every legitimate challenger --pass outright.
  let passAllowedRoles = ['reviewer']
  if (kind === 'adjudication') {
    const peek = loadJson(file)
    if (peek && peek.stage === 'integration') passAllowedRoles = ['integrator']
    else if (peek && peek.stage === 'challenge') passAllowedRoles = ['reviewer', 'challenger']
  }
  const options = {
    prev: null,
    knownIds: null,
    runId: null,
    initiatedBy: null,
    passes: [],
    knownAdjudicated: null,
    adjudications: [],
    receipt: false,
    noAdjudications: false,
    receiptsRecord: null,
    integratorRecord: null,
    integratorRecordFile: null,
    codexState: null,
    codexRepoDir: null
  }
  for (let i = 0; i < rest.length; i += 1) {
    switch (rest[i]) {
      case '--prev':
        if (kind !== 'lane-status' || !rest[i + 1]) {
          console.error('--prev requires a file and is only valid for lane-status')
          process.exit(2)
        }
        options.prev = rest[(i += 1)]
        break
      case '--known-ids':
        options.knownIds = loadIdArray(rest[(i += 1)], '--known-ids')
        break
      case '--run-id':
        options.runId = rest[(i += 1)]
        break
      case '--initiated-by':
        options.initiatedBy = rest[(i += 1)]
        break
      case '--pass': {
        const passFile = rest[(i += 1)]
        const data = loadAndValidateContext(passFile, '--pass', (candidate) => {
          // Dispatch as `envelope` (self-dispatch on candidate's own role)
          // rather than asserting one fixed expected role, then separately
          // confirm that role is one this stage may legitimately produce —
          // this is what lets a challenge-stage --pass be either a
          // pre-#635 reviewer pass or a challenger pass without the two
          // being conflated or one being silently rejected.
          if (
            candidate &&
            typeof candidate.role === 'string' &&
            !passAllowedRoles.includes(candidate.role)
          ) {
            return [
              `$result.role: expected ${passAllowedRoles.join(' or ')}, found ${JSON.stringify(candidate.role)}`
            ]
          }
          const errors = validateEnvelopeInstance(candidate, 'envelope', {
            knownIds: null,
            runId: null,
            initiatedBy: null
          })
          // A blocked confidence-role pass (reviewer OR challenger) contributes
          // no pass at all (the orchestrator retries it once, spec §
          // Configuration) — a status: blocked envelope is a perfectly valid
          // standalone result (it just means the finder produced nothing), but
          // it is never a legitimate --pass: checkReviewerBlockedStatus already
          // forces its findings empty for either role, so there is never real
          // content to cross-check an adjudication against, unconditionally. A
          // blocked INTEGRATOR is different: checkIntegratorBlockedStatus
          // permits verdict findings/pending/escalate while blocked (only clean
          // is forbidden), so a blocked integrator CAN carry real findings —
          // evidence gathered before being cut short — and is accepted as
          // --pass context precisely when it does; one with none is rejected
          // for the same "nothing to adjudicate" reason.
          const isConfidenceRole = candidate && (candidate.role === 'reviewer' || candidate.role === 'challenger')
          if (errors.length === 0 && candidate.status === 'blocked') {
            const hasFindings =
              candidate.payload &&
              Array.isArray(candidate.payload.findings) &&
              candidate.payload.findings.length > 0
            if (isConfidenceRole || !hasFindings) {
              errors.push('$result.status: a blocked pass contributes no findings and cannot be used as --pass context')
            }
          }
          return errors
        })
        options.passes.push({ file: passFile, data })
        break
      }
      case '--known-adjudicated':
        options.knownAdjudicated = loadIdArray(rest[(i += 1)], '--known-adjudicated')
        break
      case '--adjudication': {
        const adjudicationFile = rest[(i += 1)]
        const data = loadAndValidateContext(adjudicationFile, '--adjudication', (candidate) =>
          validateAdjudicationInstance(candidate)
        )
        options.adjudications.push({ file: adjudicationFile, data })
        break
      }
      case '--schemas-dir':
        // Already resolved into SCHEMAS_DIR by resolveSchemasDir() before
        // parsing began; consume its value here so it isn't mistaken for an
        // unknown option.
        i += 1
        break
      case '--receipt':
        options.receipt = true
        break
      case '--no-adjudications':
        options.noAdjudications = true
        break
      case '--receipts': {
        const receiptsFile = rest[(i += 1)]
        if (!receiptsFile) {
          console.error('validate-result-schemas: --receipts requires a file argument')
          usage()
          process.exit(2)
        }
        const record = loadJson(receiptsFile)
        if (record === null || typeof record !== 'object' || Array.isArray(record)) {
          console.error(`validate-result-schemas: --receipts file ${receiptsFile} must contain a JSON object`)
          process.exit(1)
        }
        if (record.receipts !== undefined && !Array.isArray(record.receipts)) {
          console.error(`validate-result-schemas: --receipts file ${receiptsFile} has a non-array receipts field`)
          process.exit(1)
        }
        options.receiptsRecord = record
        break
      }
      case '--integrator-record':
        options.integratorRecordFile = rest[(i += 1)]
        options.integratorRecord = loadJson(options.integratorRecordFile)
        break
      case '--codex-state':
        options.codexState = rest[(i += 1)]
        break
      case '--codex-repo-dir':
        options.codexRepoDir = rest[(i += 1)]
        break
      default:
        console.error(`validate-result-schemas: unknown option ${rest[i]}`)
        usage()
        process.exit(2)
    }
  }
  // --run-id and --initiated-by are one pair, not two independent flags: one
  // given without the other can never legitimately match (initiated_by is a
  // required enum, never null), so it is a usage error, not a guaranteed
  // rejection for the wrong reason.
  if ((options.runId === null) !== (options.initiatedBy === null)) {
    console.error('validate-result-schemas: --run-id and --initiated-by must be given together')
    usage()
    process.exit(2)
  }
  // --no-adjudications asserts "confirmed zero" (a real, checkable fact);
  // --adjudication supplies actual documents. The two are answers to the
  // same question and cannot both be given.
  if (options.noAdjudications && options.adjudications.length > 0) {
    console.error('validate-result-schemas: --no-adjudications and --adjudication are mutually exclusive')
    usage()
    process.exit(2)
  }
  return { kind, file, options }
}

function parseFindingId(id) {
  const match = FINDING_ID.exec(id)
  if (!match) return null
  const [, stage, round, finder, n] = match
  return { stage, round: Number(round), finder, n: Number(n) }
}

// CONTEXT_FLAGS — the context flags applicable to each <kind>, in the fixed
// order the success message and --receipt report them (alphabetical by
// flag name), each paired with how to tell whether it was actually given.
// Shared by the "context skipped" success-message suffix and --receipt's
// requiredness check, so the two can never disagree about what applies.
const RUN_ID_FLAG = { flag: '--run-id', given: (o) => o.runId !== null }
const CONTEXT_FLAGS = {
  implementer: [RUN_ID_FLAG],
  challenger: [{ flag: '--known-ids', given: (o) => o.knownIds !== null }, RUN_ID_FLAG],
  reviewer: [{ flag: '--known-ids', given: (o) => o.knownIds !== null }, RUN_ID_FLAG],
  integrator: [
    { flag: '--codex-repo-dir', given: (o) => o.codexRepoDir !== null },
    { flag: '--codex-state', given: (o) => o.codexState !== null },
    { flag: '--integrator-record', given: (o) => o.integratorRecord !== null },
    { flag: '--known-ids', given: (o) => o.knownIds !== null }, RUN_ID_FLAG
  ],
  adjudication: [
    { flag: '--known-adjudicated', given: (o) => o.knownAdjudicated !== null },
    { flag: '--pass', given: (o) => o.passes.length > 0 },
    RUN_ID_FLAG
  ],
  run: [{ flag: '--adjudication', given: (o) => o.adjudications.length > 0 || o.noAdjudications }]
}

// applicableContextSpecs KIND ROLE — ROLE is only consulted for kind
// 'envelope' (which dispatches on the instance's own role and so inherits
// that role's context flags); every other kind ignores it. An
// unrecognised role (a garbage or missing `role` on an envelope-kind
// instance) falls back to the universal envelope baseline (--run-id only)
// rather than guessing at extras it cannot confirm apply.
function applicableContextSpecs(kind, role, instance) {
  const effectiveRole = kind === 'envelope' ? role : kind
  const specs = CONTEXT_FLAGS[effectiveRole] ?? (kind === 'envelope' ? [RUN_ID_FLAG] : [])
  // A cap-zero/null-cycle integrator receipt has no checker state to
  // authenticate. It is still strict evidence: --integrator-record supplies
  // the retained policy that proves the waiver, alongside the ordinary run
  // and finding context. Requiring a made-up --codex-state would either
  // encourage a fabricated file or make legitimate cap-zero receipts
  // impossible to record.
  if (effectiveRole === 'integrator' && instance?.payload?.codex_cycle === null) {
    return specs.filter((spec) => spec.flag !== '--codex-repo-dir' && spec.flag !== '--codex-state')
  }
  return specs
}

function skippedContextFlags(kind, role, options, instance) {
  return applicableContextSpecs(kind, role, instance)
    .filter((spec) => !spec.given(options))
    .map((spec) => spec.flag)
}

// checkReceiptRequirements — with --receipt, every context flag applicable
// to this invocation must actually be given; a missing one is a usage
// error (exit 2), matching how --run-id given without --initiated-by is
// already treated as a usage error rather than a guaranteed rejection.
function checkReceiptRequirements(kind, role, options, instance) {
  if (!options.receipt) return
  const missing = skippedContextFlags(kind, role, options, instance)
  if (missing.length === 0) return
  for (const flag of missing) {
    console.error(`validate-result-schemas: --receipt requires ${flag} for kind ${kind}`)
  }
  usage()
  process.exit(2)
}

function validateAgainst(schema, instance, location) {
  const engine = createSchemaValidator(schema)
  try {
    engine.assertSupportedSchema(schema)
  } catch (error) {
    return [`${location}: invalid or unsupported schema: ${error.message}`]
  }
  return engine.validate(instance, schema, location)
}

// checkImplementerStatus — the completed/blocked conditional requirements
// from Foreman v1: cannot be a structural keyword because `status` lives on
// the envelope and the conditioned fields live in `payload` (a separate
// instance from the payload schema's point of view). See
// ai/schemas/README.md 'Composition'.
function checkImplementerStatus(envelope, errors) {
  const { status, payload } = envelope
  if (status === 'completed') {
    if (typeof payload.summary !== 'string' || payload.summary.trim() === '') {
      errors.push('$result.payload.summary: required (non-empty) when status is completed')
    }
    if (typeof payload.handoff !== 'string' || payload.handoff.trim() === '') {
      errors.push('$result.payload.handoff: required (non-empty) when status is completed')
    }
    if (!Array.isArray(payload.ac_test_map) || payload.ac_test_map.length === 0) {
      errors.push('$result.payload.ac_test_map: required (non-empty array) when status is completed')
    }
  } else if (status === 'blocked') {
    if (typeof payload.blocked_question !== 'string' || payload.blocked_question.trim() === '') {
      errors.push('$result.payload.blocked_question: required (non-empty) when status is blocked')
    }
  }
}

function checkActiveRun(envelope, options, errors) {
  if (options.runId === null) return
  const { run } = envelope
  if (run.run_id !== options.runId || run.initiated_by !== options.initiatedBy) {
    errors.push(
      `$result.run: run {run_id: ${JSON.stringify(run.run_id)}, initiated_by: ${JSON.stringify(
        run.initiated_by
      )}} is not the active run {run_id: ${JSON.stringify(options.runId)}, initiated_by: ${JSON.stringify(
        options.initiatedBy
      )}}`
    )
  }
}

// checkAdjudicationActiveRun — the envelope-shaped twin of checkActiveRun
// above, adapted for adjudication.schema.json's shape: the document has
// only `run_id` at its own top level (no wrapping envelope, and no
// `initiated_by` field to compare — adjudication.schema.json's own
// $comment explains why it is standalone, never wrapped in the envelope).
// Runs whenever --run-id/--initiated-by are given, exactly like the
// envelope version; --receipt now requires them for kind adjudication too
// (CONTEXT_FLAGS.adjudication), so this comparison is then unconditional.
function checkAdjudicationActiveRun(document, options, errors) {
  if (options.runId === null) return
  if (document.run_id !== options.runId) {
    errors.push(`$adjudication.run_id: ${document.run_id} is not the active run ${options.runId}`)
  }
}

// checkReviewerBlockedStatus — a blocked finder contributes no findings at
// all (spec § Configuration: the orchestrator retries it once), so
// envelope status: blocked means findings must be empty and every count
// zero — the same "blocked reviewer still validates against the same
// shape, just empty" design the schema and README already describe, made
// explicit as a receipt check. Cross-field (envelope status vs payload
// content), always runs for role reviewer — and, since result.challenger's
// pass core is field-for-field identical (findings + counts), reused
// unchanged for role challenger rather than duplicated as a twin function.
// attack_scenarios is challenger-only and gets its own status rule in
// checkChallengerAttackScenarios below, kept apart from this generic
// findings/counts check the same way that field is kept apart from the
// shared pass core in the schema itself.
function checkReviewerBlockedStatus(envelope, errors) {
  if (envelope.status !== 'blocked') return
  const { payload } = envelope
  if (Array.isArray(payload.findings) && payload.findings.length > 0) {
    errors.push('$result.payload.findings: must be empty when the envelope status is blocked')
  }
  if (payload.counts && typeof payload.counts === 'object') {
    for (const priority of ['P0', 'P1', 'P2', 'P3']) {
      if (payload.counts[priority] !== 0) {
        errors.push(`$result.payload.counts.${priority}: must be 0 when the envelope status is blocked`)
      }
    }
  }
}

// checkFindingIds — (b) no duplicate id within this pass, (c) no collision
// with ids already used elsewhere in the run (when --known-ids is given),
// (e) each id's stage/round/finder segments match this pass's own metadata,
// plus a counts-vs-tally cross-check. Generic over any payload shaped like
// the shared pass core (findings[] + stage/round/finder + counts), so it
// serves both role reviewer and role challenger without a role-specific
// branch.
function checkFindingIds(envelope, options, errors) {
  const { payload } = envelope
  if (!Array.isArray(payload.findings)) return
  const seen = new Set()
  const tally = { P0: 0, P1: 0, P2: 0, P3: 0 }
  for (const finding of payload.findings) {
    if (typeof finding.id !== 'string') continue
    if (seen.has(finding.id)) {
      errors.push(`$result.payload.findings: duplicate finding id ${finding.id} within this pass`)
    }
    seen.add(finding.id)
    if (Array.isArray(options.knownIds) && options.knownIds.includes(finding.id)) {
      errors.push(
        `$result.payload.findings: finding id ${finding.id} collides with a finding already in the run`
      )
    }
    const parsed = parseFindingId(finding.id)
    if (parsed) {
      if (parsed.stage !== payload.stage) {
        errors.push(
          `$result.payload.findings: finding id ${finding.id} names stage ${parsed.stage}, pass is ${payload.stage}`
        )
      }
      if (parsed.round !== payload.round) {
        errors.push(
          `$result.payload.findings: finding id ${finding.id} names round ${parsed.round}, pass is round ${payload.round}`
        )
      }
      if (parsed.finder !== payload.finder) {
        errors.push(
          `$result.payload.findings: finding id ${finding.id} names finder ${parsed.finder}, pass finder is ${payload.finder}`
        )
      }
    }
    if (Object.hasOwn(tally, finding.priority)) tally[finding.priority] += 1
  }
  if (payload.counts && typeof payload.counts === 'object') {
    for (const priority of ['P0', 'P1', 'P2', 'P3']) {
      if (payload.counts[priority] !== tally[priority]) {
        errors.push(
          `$result.payload.counts.${priority}: reports ${payload.counts[priority]}, findings actually contain ${tally[priority]}`
        )
      }
    }
  }
}

// checkChallengerAttackScenarios — role challenger only. Same-document checks
// (no external context needed, unlike checkFindingIds' --known-ids cross-run
// collision case): (a) attack_scenarios must be non-empty when the envelope
// is completed, and empty when blocked — the field exists specifically so a
// clean round still proves the design was actually attacked rather than
// merely inspected (ai/schemas/README.md); a completed pass reporting zero
// scenarios defeats that purpose exactly the way an empty findings[] would
// not (findings may legitimately be empty on their own). (b) no duplicate
// attack_scenarios[].id within this pass — the schema's own description
// promises "unique within this pass", which is otherwise nowhere enforced;
// (c) every entry whose outcome is surfaced-finding must name a finding_id
// that actually appears in THIS pass's own findings[] — a scenario cannot
// claim to have surfaced a finding this pass never returned. The schema's own
// if/then already forces finding_id null for outcome:held and a string for
// outcome:surfaced-finding; this adds the one thing a schema keyword cannot
// check, that the string names a real sibling finding.
function checkChallengerAttackScenarios(envelope, errors) {
  const { status, payload } = envelope
  if (!Array.isArray(payload.attack_scenarios)) return
  if (status === 'completed' && payload.attack_scenarios.length === 0) {
    errors.push(
      '$result.payload.attack_scenarios: must be non-empty when the envelope status is completed — a clean pass still records what it attempted'
    )
  }
  if (status === 'blocked' && payload.attack_scenarios.length > 0) {
    errors.push('$result.payload.attack_scenarios: must be empty when the envelope status is blocked')
  }
  const findingIds = new Set(
    Array.isArray(payload.findings)
      ? payload.findings.filter((f) => typeof f.id === 'string').map((f) => f.id)
      : []
  )
  const seenScenarioIds = new Set()
  for (const scenario of payload.attack_scenarios) {
    if (typeof scenario.id === 'string') {
      if (seenScenarioIds.has(scenario.id)) {
        errors.push(
          `$result.payload.attack_scenarios: duplicate scenario id ${scenario.id} within this pass`
        )
      }
      seenScenarioIds.add(scenario.id)
    }
    if (scenario.outcome === 'surfaced-finding' && typeof scenario.finding_id === 'string') {
      if (!findingIds.has(scenario.finding_id)) {
        errors.push(
          `$result.payload.attack_scenarios: scenario ${JSON.stringify(scenario.id)} names finding_id ${scenario.finding_id}, which is not in this pass's own findings`
        )
      }
    }
  }
}

// expectedReviewedCommit — which commit a cycle's accepted receipt must name.
//
// Normally the envelope head, because the receipt is the reviewer's own stamp
// that it read THIS commit. harmon-init#752 adds the one exception: a CARRIED
// cycle asked no reviewer anything. Its receipt is the original cycle's — a
// real review of a real commit — re-presented for a head whose change was
// proved byte-identical, so it names `carried.origin_head` and saying anything
// else would forge the stamp. The exception is granted only by a
// well-formed `carried` object naming a commit-shaped origin: a producer that
// simply wants a mismatch accepted has to assert the carry, which the gate
// then re-derives from the durable checker state rather than believes.
function expectedReviewedCommit(cycle, head) {
  const carried = cycle && cycle.carried
  if (
    carried &&
    typeof carried === 'object' &&
    typeof carried.origin_head === 'string' &&
    /^[0-9a-f]{40}$/.test(carried.origin_head)
  ) {
    return carried.origin_head
  }
  return head
}

// checkCarriedAttestation — a carried receipt must attest THIS envelope's head.
//
// Challenge round 3, finding `challenge-r3-codex-adversarial-3` (confirmed
// P2): the carve-out above changes which commit the receipt may name, and
// nothing checked which commit the carry claims to be ABOUT. Mutating
// `attests_head` to an unrelated SHA left the result validating cleanly, even
// though the schema describes it as the gated head. The readiness gate
// happened to catch it downstream, but this validator is published and read on
// its own — Foreman's Python consumer re-implements the same contract — so a
// cross-head receipt must be refused here, where the contract is stated.
function checkCarriedAttestation(location, cycle, head, errors) {
  const carried = cycle && cycle.carried
  if (!carried || typeof carried !== 'object') return
  if (typeof carried.attests_head !== 'string') return
  if (carried.attests_head !== head) {
    errors.push(
      `${location}.carried.attests_head: ${carried.attests_head} does not match envelope head ${head}`
    )
  }
}

// checkHeadAgreement — every head-shaped field in a payload must equal the
// envelope's head (specs/dev-flow-v2.md § Results, "Heads must agree").
function checkHeadAgreement(kind, envelope, errors) {
  const { head, payload } = envelope
  if (
    (kind === 'reviewer' || kind === 'challenger') &&
    typeof payload.reviewed_head === 'string' &&
    payload.reviewed_head !== head
  ) {
    errors.push(
      `$result.payload.reviewed_head: ${payload.reviewed_head} does not match envelope head ${head}`
    )
  }
  if (kind === 'integrator' && payload.codex_cycle && typeof payload.codex_cycle === 'object') {
    if (typeof payload.codex_cycle.head === 'string' && payload.codex_cycle.head !== head) {
      errors.push(
        `$result.payload.codex_cycle.head: ${payload.codex_cycle.head} does not match envelope head ${head}`
      )
    }
    checkCarriedAttestation('$result.payload.codex_cycle', payload.codex_cycle, head, errors)
    const accepted = payload.codex_cycle.accepted
    if (accepted && typeof accepted === 'object' && typeof accepted.reviewed_commit === 'string') {
      const expected = expectedReviewedCommit(payload.codex_cycle, head)
      if (accepted.reviewed_commit !== expected) {
        errors.push(
          `$result.payload.codex_cycle.accepted.reviewed_commit: ${accepted.reviewed_commit} does not match ${expected === head ? `envelope head ${head}` : `carried.origin_head ${expected}`}`
        )
      }
    }
  }
  // checkCodexMirrorCarry — the codex-cloud entry of finder_cycles[] describes
  // the SAME cycle as codex_cycle, so the two cannot disagree about whether a
  // reviewer read the gated head.
  //
  // Integration cycle 1, finding `integration-r1-codex-cloud-1` (confirmed
  // P2): each entry was validated on its own, so dropping `carried` from the
  // mirror and pointing its receipt at the envelope head still validated —
  // while the readiness gate skips that entry precisely because codex_cycle
  // covers it. The retained envelope then said both that no reviewer read the
  // gated head and that one did, and a generalized consumer reading
  // finder_cycles saw only the half that hides the carry.
  //
  // Scoped to `carried` rather than to whole-object equality on purpose. The
  // reviewer offered "match the canonical cycle, or remove the mirror", and
  // full equality is a WIDER contract change than this defect needs: the
  // existing corpus has an honest mirror that omits `trigger_comment_id`,
  // which the finder_cycles schema explicitly allows. Requiring the carry to
  // agree closes the hole exactly, and closes the receipt with it — a mirror
  // that keeps `carried` must then name `carried.origin_head`, which the
  // receipt check above already enforces.
  // Integration cycle 2, finding `integration-r2-claude-3` (confirmed P2): the
  // guard required `codex_cycle` to be truthy, so with a null one — a resolved
  // integration cap of 0 — a `codex-cloud` entry could still carry a `carried`
  // object that nothing corroborates: this check did not run, the gate skips
  // that entry, and its whole carried block sits inside the non-null branch.
  // The same hole in the same shape as the one this function was added to
  // close, and `?? null` already handles the absent case.
  if (kind === 'integrator' && Array.isArray(payload.finder_cycles)) {
    const cycleCarried = canonicalJson(payload.codex_cycle?.carried ?? null)
    for (const fc of payload.finder_cycles) {
      if (!fc || typeof fc !== 'object' || fc.finder !== 'codex-cloud') continue
      if (canonicalJson(fc.carried ?? null) !== cycleCarried) {
        errors.push(
          '$result.payload.finder_cycles[codex-cloud].carried: disagrees with codex_cycle.carried — the two describe the same cycle, so one of them is claiming a reviewer read the gated head while the other says none did'
        )
      }
    }
  }
  if (kind === 'integrator' && Array.isArray(payload.finder_cycles)) {
    for (const [i, fc] of payload.finder_cycles.entries()) {
      if (!fc || typeof fc !== 'object') continue
      if (typeof fc.head === 'string' && fc.head !== head) {
        errors.push(
          `$result.payload.finder_cycles[${i}].head: ${fc.head} does not match envelope head ${head}`
        )
      }
      checkCarriedAttestation(`$result.payload.finder_cycles[${i}]`, fc, head, errors)
      const fcAccepted = fc.accepted
      if (fcAccepted && typeof fcAccepted === 'object' && typeof fcAccepted.reviewed_commit === 'string') {
        const fcExpected = expectedReviewedCommit(fc, head)
        if (fcAccepted.reviewed_commit !== fcExpected) {
          errors.push(
            `$result.payload.finder_cycles[${i}].accepted.reviewed_commit: ${fcAccepted.reviewed_commit} does not match ${fcExpected === head ? `envelope head ${head}` : `carried.origin_head ${fcExpected}`}`
          )
        }
      }
    }
  }
}

// checkIntegratorSettledAtAgreement — payload.settled_at ("when this
// integrator pass was produced") and the envelope's own produced_at name
// the SAME event: the integrator's one production instant, stamped once
// on the envelope and once inside its own payload. Exact equality, not a
// tolerance window: both fields are written by the SAME orchestrator call
// that builds this one JSON document, not read from two independent
// clocks or external systems the way e.g. a GitHub check's own timestamp
// would be — so a real difference between them is a mistake in what
// produced the envelope, not measurement noise to tolerate.
function checkIntegratorSettledAtAgreement(envelope, errors) {
  const settledAt = envelope.payload.settled_at
  if (typeof settledAt === 'string' && typeof envelope.produced_at === 'string' && settledAt !== envelope.produced_at) {
    errors.push(`$result.payload.settled_at: ${settledAt} does not match envelope produced_at ${envelope.produced_at}`)
  }
}

// checkIntegratorBlockedStatus — envelope status: blocked means the
// integrator did not complete its evidence-gathering pass, so it cannot
// simultaneously claim payload.verdict: clean (blocked implies verdict is
// one of pending/escalate/findings — whatever it actually observed before
// being cut short, never a completed clean read). Cross-field (envelope
// status vs payload verdict), so this is the envelope-level receipt check,
// like checkImplementerStatus.
function checkIntegratorBlockedStatus(envelope, errors) {
  if (Object.hasOwn(envelope.payload, 'blocker') && envelope.status !== 'blocked') {
    errors.push('$result.payload.blocker: requires envelope status blocked')
  }
  if (envelope.status === 'blocked' && envelope.payload.verdict === 'clean') {
    errors.push('$result.payload.verdict: cannot be clean when the envelope status is blocked')
  }
}

// checkCodexCycleAcceptedScope — the schema's if/then requires `accepted`
// when exit_code is terminal (0/10); it does not forbid `accepted` for any
// OTHER exit code, since "required when" is the only shape if/then can
// express. `accepted` is evidence of a terminal result, so its presence
// alongside a non-terminal exit_code (11 pending, 12 retry, 13 escalate,
// 14 PR no longer open, 15 quota exhausted, 16 transient read, 19 stale
// asset checkout, 2 indeterminate) is contradictory and forbidden
// here, in the validator, the same way "required when" and "forbidden
// otherwise" are two separate assertions throughout this family.
function checkCodexCycleAcceptedScope(payload, errors) {
  const cycle = payload.codex_cycle
  if (!cycle || typeof cycle !== 'object') return
  if (![0, 10].includes(cycle.exit_code) && Object.hasOwn(cycle, 'accepted')) {
    errors.push(
      `$result.payload.codex_cycle.accepted: must be absent when exit_code is ${cycle.exit_code} (only 0/10 are terminal)`
    )
  }
}

function checkFinderCyclesAcceptedScope(payload, errors) {
  if (!Array.isArray(payload.finder_cycles)) return
  for (const [i, fc] of payload.finder_cycles.entries()) {
    if (!fc || typeof fc !== 'object') continue
    if (![0, 10].includes(fc.exit_code) && Object.hasOwn(fc, 'accepted')) {
      errors.push(
        `$result.payload.finder_cycles[${i}].accepted: must be absent when exit_code is ${fc.exit_code} (only 0/10 are terminal)`
      )
    }
  }
}

// EXIT_CODE_VERDICT_CONSTRAINTS — what codex_cycle.exit_code implies about
// payload.verdict, per the SAME exit-code contract
// result.integrator.schema.json's codex_cycle.exit_code description
// documents, which is itself integrate/assets/
// check-codex-cloud-review.sh's `check` subcommand: 0 clean, 10 findings,
// 11 pending, 12 retry, 13 escalate, 14 PR no longer open, 2
// indeterminate, plus 15 quota exhausted, 16 transient read, and 19 stale
// asset checkout (a blocker that requires updating the local checkout).
// checkIntegratorCleanVerdict separately requires exit_code
// 0 (with accepted present) when verdict IS clean — clean implies 0 — but
// 0 does NOT imply clean: ai/agents/integrator.md §7's own verdict rule
// says a substantive human finding or CI failure surfacing in the SAME
// pass as a Codex-clean cycle still makes the overall verdict `findings`
// (the routine mixed-source case), so 0 only excludes the two verdicts
// that are incoherent with a terminal, non-retriable exit code — pending
// (nothing left to wait for) and escalate (nothing here needs the
// remediation cap) — not `findings` (Codex cloud-review cycle on
// harmon-devkit#758, gauntlet round 5: an earlier `equals: 'clean'` here
// made 0 and a fresh same-pass finding jointly unsatisfiable, since
// checkIntegratorCleanVerdict also requires every listed finding to
// already carry a decline/file disposition the integrator itself never
// assigns). 13 (escalate) and 2 (indeterminate) share the SAME equals
// rule: AGENTS.md's integration stage escalates when both Codex-cycle
// attempts are incomplete, which is exactly what an indeterminate result
// IS — there is no meaningful difference between "explicitly escalate" and
// "couldn't tell, so escalate" for what the orchestrator does next. Each
// entry is either `equals` (verdict must be exactly this value) or
// `excludes` (a set verdict must not be any member of).
// 15 (quota exhausted, harmon-devkit#573) joins 13 and 2 on `escalate`: the
// finder answered that it will not review this head, so the orchestrator's
// next move is to stop and report the blocker — the same thing it does for a
// timed-out or unreadable cycle, and never a re-dispatch. 16 (transient read,
// harmon-devkit#508) joins 11 and 12 on `pending`: the read failed, which says
// nothing about the reviewer, so the remedy is to repeat the READ — a bounded
// wait and a fresh pass, exactly like a pending window. Pairing 16 with
// `escalate` would spend a human on a flaky GitHub call, and pairing it with
// `clean` or `findings` would assert a verdict over evidence nobody managed
// to read.
// Codex cloud-review cycle 3 on PR harmon-devkit#1125, finding 4067133478
// (confirmed P2): 11, 12 and 16 used to be `equals: 'pending'`, which
// contradicted ai/agents/integrator.md's own verdict rule — `pending` is for
// "still waiting on CI or the Codex window WITH NOTHING ELSE OUTSTANDING",
// and a CI failure or a human finding beside an unfinished Codex window is
// exactly something else outstanding. The truthful verdict there is
// `findings`, and the validator rejected it.
//
// They are a FLOOR of `pending` now, expressed the way exit 0 and 14 already
// express theirs: `clean` and `escalate` stay rejected — nothing is clean
// while a window is open or a read failed, and neither state needs the
// remediation cap — while `findings` is permitted.
//
// The condition that `findings` be backed by evidence needs no check here:
// the schema itself requires `findings` to have at least one item whenever
// the verdict is `findings` (result.integrator.schema.json allOf[0]), so a
// vacuous `findings` cannot validate in the first place. A pass with
// unanswered threads but no findings[] is `pending`, which the floor allows.
const EXIT_CODE_VERDICT_CONSTRAINTS = {
  0: { excludes: new Set(['pending', 'escalate']) },
  10: { equals: 'findings' },
  11: { excludes: new Set(['clean', 'escalate']) },
  12: { excludes: new Set(['clean', 'escalate']) },
  13: { equals: 'escalate' },
  14: { excludes: new Set(['clean', 'pending']) },
  15: { equals: 'escalate' },
  16: { excludes: new Set(['clean', 'escalate']) },
  19: { equals: 'escalate' },
  2: { equals: 'escalate' }
}

// VERDICT_RANK — the precedence ladder the aggregate verdict is resolved on.
// A payload can carry MORE THAN ONE cycle (codex_cycle plus one
// finder_cycles[] entry per configured PR-side finder), and they can disagree
// about what the pass means: a clean Codex cycle beside a finder that exited
// 15 is a real state, not a contradiction. The truthful verdict is the
// STRONGEST thing any cycle demands, so the ladder is
// clean < pending < findings < escalate.
const VERDICT_RANK = { clean: 0, pending: 1, findings: 2, escalate: 3 }
const VERDICT_BY_RANK = ['clean', 'pending', 'findings', 'escalate']

// cycleVerdictDemand — the WEAKEST verdict a single cycle will accept. An
// `equals` entry demands exactly its value; an `excludes` entry is permissive
// and demands only the weakest verdict it does not forbid (exit 0 demands
// `clean`, exit 14 demands `findings`, because 14 forbids both clean and
// pending).
function cycleVerdictDemand(exitCode) {
  const constraint = EXIT_CODE_VERDICT_CONSTRAINTS[exitCode]
  if (!constraint) return null
  if (constraint.equals) return constraint.equals
  return VERDICT_BY_RANK.find((verdict) => !constraint.excludes.has(verdict)) ?? null
}

// checkCodexCycleExitCodeVerdict — verdict and every cycle's exit_code are
// sibling fields of one payload instance, but the CONDITION each
// EXIT_CODE_VERDICT_CONSTRAINTS entry expresses is either "must equal
// exactly this value" for a specific exit_code (a fixed value a JSON
// Schema const could express) or "must not be ANY of these values" (a
// small enum-exclusion set) — and which exit_code selects which rule is
// itself data-dependent, which if/then's single conditional-per-node
// shape cannot encode as one schema-level rule the way
// checkIntegratorCleanVerdict's fixed verdict:clean condition can.
//
// harmon-devkit#1050, integration cycle 1 finding 4064588966 (confirmed P2):
// this used to read `payload.codex_cycle` and nothing else, so a pass whose
// Codex cycle was clean while a finder cycle exited 15 or 16 could not state
// the truth. Exit 0 excludes `pending` and `escalate`, so the honest
// `escalate` was rejected; the only verdicts that validated were the two that
// misdescribed the pass. The constraint is aggregated over codex_cycle AND
// every finder_cycles[] entry now, resolved by precedence:
//
//   * every cycle contributes its own demand (see cycleVerdictDemand);
//   * the REQUIRED verdict is the highest-ranked demand — the strongest cycle
//     wins, which is why a clean Codex beside a finder 15 must say `escalate`;
//   * a cycle may still forbid a value through `excludes`, but an explicit
//     `equals` demand from another cycle OVERRIDES that exclusion. That is the
//     whole of the fix: exit 0 forbids `pending` because a terminal Codex
//     cycle has nothing left to wait for, and a finder at 16 is precisely the
//     something-left-to-wait-for that makes `pending` true again.
//
// A verdict STRONGER than the requirement stays legal, as it was before: a
// Codex-clean cycle beside a fresh human finding in the same pass is the
// routine mixed-source `findings` case (ai/agents/integrator.md §7).
function checkCodexCycleExitCodeVerdict(payload, errors) {
  const cycles = []
  if (payload.codex_cycle && typeof payload.codex_cycle === 'object') {
    cycles.push({ label: 'codex_cycle', exitCode: payload.codex_cycle.exit_code })
  }
  if (Array.isArray(payload.finder_cycles)) {
    payload.finder_cycles.forEach((cycle, index) => {
      if (!cycle || typeof cycle !== 'object') return
      const slug = typeof cycle.finder === 'string' ? ` (${cycle.finder})` : ''
      cycles.push({ label: `finder_cycles[${index}]${slug}`, exitCode: cycle.exit_code })
    })
  }
  if (cycles.length === 0) return

  let required = null
  for (const cycle of cycles) {
    const constraint = EXIT_CODE_VERDICT_CONSTRAINTS[cycle.exitCode]
    if (!constraint) continue
    const demand = cycleVerdictDemand(cycle.exitCode)
    if (demand === null) continue
    if (required === null || VERDICT_RANK[demand] > VERDICT_RANK[required.verdict]) {
      required = { verdict: demand, cycle, exact: Boolean(constraint.equals) }
    }
  }
  if (required === null) return

  const actualRank = VERDICT_RANK[payload.verdict]
  if (actualRank === undefined) return
  // A cycle with an `equals` constraint pins the verdict exactly; a cycle with
  // an `excludes` constraint is permissive and only sets a floor. The
  // strongest demand of either kind is the one that governs, which is what
  // lets a finder at 15 override a clean Codex cycle without letting a
  // Codex-only 16 be reported as `escalate` (that pairing spends a human on a
  // flaky GitHub call, and the constraint table says so at 16).
  if (required.exact && payload.verdict !== required.verdict) {
    errors.push(
      `$result.payload.verdict: must be ${JSON.stringify(required.verdict)} when ${required.cycle.label}.exit_code is ${required.cycle.exitCode}, found ${JSON.stringify(payload.verdict)}`
    )
    return
  }
  if (!required.exact && actualRank < VERDICT_RANK[required.verdict]) {
    errors.push(
      `$result.payload.verdict: must be at least ${JSON.stringify(required.verdict)} when ${required.cycle.label}.exit_code is ${required.cycle.exitCode}, found ${JSON.stringify(payload.verdict)}`
    )
    return
  }
  for (const cycle of cycles) {
    const constraint = EXIT_CODE_VERDICT_CONSTRAINTS[cycle.exitCode]
    if (!constraint?.excludes) continue
    if (!constraint.excludes.has(payload.verdict)) continue
    // An exclusion only binds if the excluding cycle is itself as strong as
    // the governing requirement. This is the whole precedence rule: exit 0
    // forbids `pending` and `escalate` because a terminal Codex cycle has
    // nothing left to wait for and nothing needing the remediation cap — but
    // a finder at 16 or 15 in the same pass is exactly that something, and it
    // outranks a cycle whose own demand is only `clean`. Without this, the
    // truthful verdict for a clean Codex beside a spent finder is
    // unstateable, which is harmon-devkit#1050 integration cycle 1 finding
    // 4064588966.
    const demand = cycleVerdictDemand(cycle.exitCode)
    if (demand !== null && VERDICT_RANK[demand] < VERDICT_RANK[required.verdict]) continue
    // harmon-devkit#1897: an incomplete collection is also something left to
    // wait for. A clean cycle whose final snapshot did not bind (the review
    // activity moved, or a snapshot read failed) must not be reported clean,
    // and exit 0 would otherwise leave it no verdict at all.
    if (cycle.exitCode === 0 && payload.verdict === 'pending' && payload.collection?.complete === false) continue
    errors.push(
      `$result.payload.verdict: must not be ${JSON.stringify(payload.verdict)} when ${cycle.label}.exit_code is ${cycle.exitCode}`
    )
  }
}

// checkAppliedDispositionsUnique — applied_dispositions[].finding_id must
// be unique. Always runs for role integrator, independent of `verdict`:
// this is a structural defect in the array itself, not a clean-verdict
// rule, and rejecting it explicitly (rather than building a keep-last Map
// keyed by finding_id, which silently drops the earlier entry) is the
// point — a duplicate here means two different claims about the same
// finding's disposition, and neither one should be silently discarded.
function checkAppliedDispositionsUnique(payload, errors) {
  const seen = new Set()
  for (const entry of payload.applied_dispositions ?? []) {
    if (typeof entry.finding_id !== 'string') continue
    if (seen.has(entry.finding_id)) {
      errors.push(`$result.payload.applied_dispositions: duplicate finding_id ${entry.finding_id}`)
    }
    seen.add(entry.finding_id)
  }
}

// checkIntegratorFindingIds — findings[].id must be unique within the
// payload (no schema keyword expresses cross-array uniqueness on a
// sub-key, same reasoning as checkFindingIds' reviewer-side duplicate
// check) AND unique within the run (given prior-run context, --known-ids
// — same semantics as checkFindingIds' reviewer-side collision check: an
// integration finding id is unique within the run by construction exactly
// like a reviewer finding id); its <round> segment (the r<N>) must equal
// integration_round (result.integrator.schema.json's findings[]
// description) — the id's grammar names WHICH integrator pass surfaced
// the finding, so a mismatch is two fields disagreeing about the same
// fact. This is integration_round, never codex_cycle.cycle: cycle counts
// Codex cycles specifically and is null whenever no Codex cycle ran this
// pass, while integration_round counts the pass itself and is always
// present — see integration_round's own schema description for the full
// distinction between it, cycle, and attempt. Its finder segment must
// also be non-empty — the schema's own [a-z0-9-]+ pattern already
// guarantees this structurally, restated here because parseFindingId's
// shared (.+) group is looser than any one schema's own character class.
// Always runs for role integrator.
function checkIntegratorFindingIds(envelope, options, errors) {
  const { payload } = envelope
  if (!Array.isArray(payload.findings)) return
  const expectedRound = payload.integration_round
  const seen = new Set()
  for (const finding of payload.findings) {
    if (typeof finding.id !== 'string') continue
    if (seen.has(finding.id)) {
      errors.push(`$result.payload.findings: duplicate finding id ${finding.id} within this payload`)
    }
    seen.add(finding.id)
    if (Array.isArray(options.knownIds) && options.knownIds.includes(finding.id)) {
      errors.push(
        `$result.payload.findings: finding id ${finding.id} collides with a finding already in the run`
      )
    }
    const parsed = parseFindingId(finding.id)
    if (!parsed) continue
    if (parsed.round !== expectedRound) {
      errors.push(
        `$result.payload.findings: finding id ${finding.id} names round ${parsed.round}, integration_round is ${expectedRound}`
      )
    }
    if (parsed.finder.length === 0) {
      errors.push(`$result.payload.findings: finding id ${finding.id} has an empty finder segment`)
    }
  }
}

// checkAppliedDispositionsKnownFindingIds — optional (--known-ids
// supplied): every applied_dispositions[].finding_id must be either a
// finding this payload's OWN findings[] just raised, or one --known-ids
// already knows about (a finding from an earlier cycle this disposition
// is now resolving). Without --known-ids there is no way to distinguish
// "a legitimate reference to an older finding" from "a typo or garbage
// finding_id", so this stays unchecked entirely until the flag supplies
// that universe — the same reasoning --known-ids already uses for the
// collision check above.
function checkAppliedDispositionsKnownFindingIds(payload, knownIds, errors) {
  if (!Array.isArray(knownIds)) return
  const currentFindingIds = new Set(
    (payload.findings ?? []).filter((finding) => typeof finding.id === 'string').map((finding) => finding.id)
  )
  const known = new Set(knownIds)
  for (const entry of payload.applied_dispositions ?? []) {
    if (typeof entry.finding_id !== 'string') continue
    if (!currentFindingIds.has(entry.finding_id) && !known.has(entry.finding_id)) {
      errors.push(
        `$result.payload.applied_dispositions: finding_id ${entry.finding_id} is neither one of this payload's own findings nor in --known-ids`
      )
    }
  }
}

// checkAppliedDispositionsIntegrationRound — the part of the run's known
// finding universe that needs NO run context at all
// (harmon-devkit#685: "nested integrator passes' applied_dispositions ids
// are validated against the run's known finding universe").
// checkAppliedDispositionsKnownFindingIds above is the full check and is
// gated on --known-ids for a good reason: without the run's finding set
// there is no way to tell a legitimate reference to an older finding from
// a typo. One case needs no such set, though — an `integration-r<N>-...`
// id whose own round segment is LATER than this pass's own
// `integration_round`. `integration_round` is the run-wide ordinal of THIS
// integrator pass, so a finding from integration round N > this one has
// not happened yet: no run, with any --known-ids, can contain it. Rejecting
// it here means the impossible half of the check holds on the no-flag path
// too, rather than the whole invariant going unchecked whenever the caller
// omits --known-ids.
//
// Scoped to integration-stage ids only: a challenge/review finding id's
// round segment counts rounds of a DIFFERENT stage, unrelated to this
// pass's ordinal, and an integrator pass legitimately disposes of findings
// from any challenge/review round.
function checkAppliedDispositionsIntegrationRound(payload, errors) {
  const expectedRound = payload.integration_round
  if (typeof expectedRound !== 'number') return
  for (const entry of payload.applied_dispositions ?? []) {
    if (typeof entry.finding_id !== 'string') continue
    const parsed = parseFindingId(entry.finding_id)
    if (!parsed || parsed.stage !== 'integration') continue
    if (parsed.round > expectedRound) {
      errors.push(
        `$result.payload.applied_dispositions: finding_id ${entry.finding_id} names integration round ${parsed.round}, later than this pass's own integration_round ${expectedRound} — no run can already know that finding`
      )
    }
  }
}

// checkIntegratorCleanVerdict — a `clean` verdict is a claim about the
// WHOLE payload, not just its own field: at least one check must actually
// have run (AGENTS.md's readiness gate: an empty check list is
// indeterminate, not a pass) and every required check must pass, no
// thread may be left unanswered, the Codex cycle (if any) must itself be
// clean, and every finding raised must be accounted for by an applied
// disposition of `decline` or `file` specifically — `fix`/`restructure`/
// `delete` all change code (so the changed code has never itself been
// through a cycle) and `defer` explicitly carries the finding forward;
// none of the four leaves the head exactly as claimed. Same-document,
// always runs for role integrator — `verdict` and everything it
// constrains are all sibling fields of one payload instance.
function checkIntegratorCleanVerdict(payload, errors) {
  if (payload.verdict !== 'clean') return
  if (!Array.isArray(payload.checks) || payload.checks.length === 0) {
    errors.push('$result.payload.checks: must be non-empty when verdict is clean — an empty check list is indeterminate, not a pass')
  }
  // The Actions-only fallback marks every row required=false when the
  // required set is unknown. Only a classified rollup can excuse failures.
  const checks = payload.checks ?? []
  const advisoryBuckets = checks.some((check) => check.required)
    ? ['pass', 'skipping', 'fail', 'cancel']
    : ['pass', 'skipping']
  for (const check of checks) {
    if (check.required === true) {
      if (check.bucket !== 'pass') {
        errors.push(
          `$result.payload.checks: ${check.name} is required but has bucket ${JSON.stringify(check.bucket)}, incompatible with verdict clean`
        )
      }
    } else if (!advisoryBuckets.includes(check.bucket)) {
      errors.push(
        `$result.payload.checks: ${check.name} has bucket ${JSON.stringify(check.bucket)}, incompatible with verdict clean`
      )
    }
  }
  if (Array.isArray(payload.unanswered_thread_roots) && payload.unanswered_thread_roots.length > 0) {
    errors.push('$result.payload.unanswered_thread_roots: must be empty when verdict is clean')
  }
  const cycle = payload.codex_cycle
  if (cycle !== null && cycle !== undefined) {
    if (cycle.exit_code !== 0 || !cycle.accepted) {
      errors.push(
        '$result.payload.codex_cycle: must be null, or exit_code 0 with accepted present, when verdict is clean'
      )
    }
  }
  if (Array.isArray(payload.finder_cycles)) {
    for (const [i, fc] of payload.finder_cycles.entries()) {
      if (!fc || typeof fc !== 'object') continue
      if (fc.exit_code !== 0 || !fc.accepted) {
        errors.push(
          `$result.payload.finder_cycles[${i}] (${fc.finder ?? '?'}): must have exit_code 0 with accepted present when verdict is clean`
        )
      }
    }
  }
  const appliedTo = new Map(
    (payload.applied_dispositions ?? [])
      .filter((entry) => typeof entry.finding_id === 'string')
      .map((entry) => [entry.finding_id, entry.disposition])
  )
  // A clean verdict is a claim that the head needs no further review. Only
  // decline and file leave the head exactly as it is; fix/restructure/
  // delete all change code (so the changed code has never itself been
  // through a cycle), and defer explicitly carries the finding forward —
  // none of the four is compatible with "nothing outstanding."
  const currentFindingIds = new Set(
    (payload.findings ?? []).filter((finding) => typeof finding.id === 'string').map((finding) => finding.id)
  )
  for (const finding of payload.findings ?? []) {
    if (typeof finding.id !== 'string') continue
    const disposition = appliedTo.get(finding.id)
    if (disposition === undefined) {
      errors.push(
        `$result.payload.findings: finding ${finding.id} has no applied disposition, required when verdict is clean`
      )
    } else if (disposition !== 'decline' && disposition !== 'file') {
      errors.push(
        `$result.payload.applied_dispositions: finding ${finding.id}'s disposition ${disposition} is incompatible with verdict clean (only decline or file leave the head unchanged — fix/restructure/delete change code the next cycle would need to review, and defer carries the finding forward)`
      )
    }
  }
  // The loop above only reaches applied_dispositions entries for THIS
  // payload's own findings[]. An entry can also reference a finding
  // supplied via --known-ids (a prior cycle's finding this run is now
  // resolving) — checkAppliedDispositionsKnownFindingIds allows that
  // reference to exist, but never examines ITS disposition, so a clean
  // verdict could carry a known-id's defer forward unexamined. Every
  // applied_dispositions entry gets the same defer check here, regardless
  // of which universe its finding_id belongs to.
  for (const entry of payload.applied_dispositions ?? []) {
    if (
      entry.disposition === 'defer' &&
      typeof entry.finding_id === 'string' &&
      !currentFindingIds.has(entry.finding_id)
    ) {
      errors.push(
        `$result.payload.applied_dispositions: finding ${entry.finding_id}'s disposition defer is incompatible with verdict clean, even when supplied via --known-ids rather than raised by this payload — a clean verdict claims nothing is outstanding, and defer explicitly carries the finding forward`
      )
    }
  }
}

// COLLECTION_PREDICATES — harmon-devkit#1897. `collection.incomplete` names
// the predicates that did not hold, and each row is one the payload's own
// evidence decides: [name, what the evidence shows, how to say it]. The schema
// cannot compare `incomplete` with its sibling fields or with the envelope, so
// checkIntegratorCollection does. Evidence must always be named; a name
// without evidence is allowed, because a predicate can fail on a read the
// payload has no field for.
const collectionCycles = (payload) => [payload.codex_cycle, ...(Array.isArray(payload.finder_cycles) ? payload.finder_cycles : [])]
  .filter((cycle) => cycle && typeof cycle === 'object')
const COLLECTION_PREDICATES = [
  ['ci-pending', (payload) => (payload.checks ?? []).some((check) => check?.bucket === 'pending'), 'a check is pending'],
  ['review-pending', (payload) => collectionCycles(payload).some((cycle) => cycle.exit_code === 11 || cycle.exit_code === 12), 'a review cycle exited 11 or 12'],
  ['replies-owed', (payload) => (payload.unanswered_thread_roots ?? []).length > 0, 'unanswered_thread_roots is not empty'],
  ['read-failed', (payload, snapshot) => collectionCycles(payload).some((cycle) => cycle.exit_code === 16) ||
    snapshot.head === undefined || snapshot.activity === undefined, 'a review cycle exited 16 or a snapshot value is missing'],
  ['head-moved', (_payload, snapshot, head) => snapshot.head !== undefined && snapshot.head !== head, 'snapshot.head differs from the envelope head']
]

// checkIntegratorCollection — a finite collection must describe what it saw.
// `head-moved` is also checked in the other direction: it is the one
// predicate the snapshot alone decides, so naming it over an unmoved head is
// a contradiction rather than caution. `next_action` is validated against
// stage-outcome.schema.json's own next_action rather than a copy of it. The
// retry is bounded here and not only by the producer: a collection is retried
// once, so a retry is attempt 1 of COLLECTION_RETRY_ATTEMPTS and a result
// whose own trigger is collection-retry cannot ask for another. Four pins
// need the envelope or a sibling, so they live here: a blocked result always
// asks for `stop` and is never a complete collection; a findings result that
// is not blocked asks for `request-judgment`; and a pending result that names
// ci-pending, review-pending or read-failed asks for `wait`, whatever else
// moved, unless it is blocked. A failed read thereby follows the base
// exit-16 rule.
const COLLECTION_RETRY_ATTEMPTS = 2
function checkIntegratorCollection(envelope, errors) {
  const collection = envelope.payload.collection
  if (collection === undefined) return
  const shape = validateAgainst(loadSchema('stage-outcome.schema.json').properties.next_action,
    collection.next_action, '$result.payload.collection.next_action')
  if (shape.length > 0) {
    errors.push(...shape)
    return
  }
  const named = new Set(collection.incomplete)
  for (const [name, holds, evidence] of COLLECTION_PREDICATES) {
    if (holds(envelope.payload, collection.snapshot, envelope.head) && !named.has(name)) {
      errors.push(`$result.payload.collection.incomplete: must name ${name} when ${evidence}`)
    }
  }
  if (named.has('head-moved') && collection.snapshot.head === envelope.head) {
    errors.push('$result.payload.collection.incomplete: names head-moved, but snapshot.head equals the envelope head')
  }
  const action = collection.next_action
  const blocked = envelope.status === 'blocked'
  const kind = '$result.payload.collection.next_action.kind'
  if (blocked && action.kind !== 'stop') {
    errors.push(`${kind}: must be "stop" when the envelope status is blocked`)
  }
  if (blocked && collection.complete) {
    errors.push('$result.payload.collection.complete: must be false when the envelope status is blocked')
  }
  if (!blocked && envelope.payload.verdict === 'findings' && action.kind !== 'request-judgment') {
    errors.push(`${kind}: must be "request-judgment" for a findings verdict that is not blocked`)
  }
  if (!blocked && envelope.payload.verdict === 'pending' && action.kind !== 'wait' &&
      ['ci-pending', 'review-pending', 'read-failed'].some((name) => named.has(name))) {
    errors.push(`${kind}: must be "wait" when a pending result names ci-pending, review-pending or read-failed`)
  }
  if (action.kind === 'retry') {
    if (collection.trigger === 'collection-retry') {
      errors.push('$result.payload.collection.next_action.kind: a collection-retry result cannot request another retry')
    }
    if (action.attempt !== 1 || action.max_attempts !== COLLECTION_RETRY_ATTEMPTS) {
      errors.push(`$result.payload.collection.next_action: a retry is the one bounded retry (attempt 1 of max_attempts ${COLLECTION_RETRY_ATTEMPTS})`)
    }
  }
}

// A pending check is useful diagnostic data in an in-flight integrator
// report, but it cannot become an immutable pass receipt: a later reader
// would otherwise mistake an incomplete CI observation for settled evidence.
// Keep this at the receipt boundary so schema-only fixture and diagnostic
// validation can still represent the truthful pending state.
function checkIntegratorReceiptChecks(payload, options, errors) {
  if (!options.receipt) return
  errors.push(...integratorReceiptObservationErrors(payload))
}

function checkIntegratorReceiptAuthentication(envelope, options, errors) {
  // Bare validation remains useful for historical retained envelopes. Strict
  // receipt mode requires explicit live context (CONTEXT_FLAGS above).
  if (!options.receipt || !options.integratorRecord) return
  // Do not issue a live authentication query for a receipt that the local,
  // immutable-terminality rule has already refused.  Apart from avoiding an
  // irrelevant network read, this keeps the durable admission failure about
  // the incomplete round rather than about unavailable live checker context.
  if (integratorReceiptObservationErrors(envelope?.payload).length > 0) return
  const policyFile = path.join(path.dirname(options.integratorRecordFile), 'policy.json')
  let policy
  try { policy = JSON.parse(fs.readFileSync(policyFile, 'utf8')) } catch {
    errors.push(`$result.payload.codex_cycle: cannot read the recorded resolved policy ${policyFile}`)
    return
  }
  errors.push(...authenticateIntegratorReceipt(envelope, {
    record: options.integratorRecord,
    policy,
    stateFile: options.codexState,
    repoDir: options.codexRepoDir,
    recordDir: path.dirname(options.integratorRecordFile)
  }))
}

// validateEnvelopeInstance INSTANCE KIND OPTIONS — the full envelope +
// payload + receipt-validation pipeline, shared by the top-level `<kind>
// <file>` invocation and by --pass's own pre-validation of the reviewer
// envelope it names (kind: 'reviewer', OPTIONS carrying no run context).
function validateEnvelopeInstance(instance, kind, options) {
  const envelopeSchema = loadSchema('result.envelope.schema.json')
  const errors = validateAgainst(envelopeSchema, instance, '$result')

  // `envelope` dispatches on the instance's own role — it is NOT a
  // payload-blind mode. A caller who already knows the role (kind is one of
  // implementer/reviewer/integrator) gets the extra assertion that the
  // instance's role agrees with what they expected.
  if (errors.length === 0) {
    if (kind !== 'envelope' && instance.role !== kind) {
      errors.push(`$result.role: expected ${kind}, found ${JSON.stringify(instance.role)}`)
    } else {
      const role = instance.role
      const payloadSchema = loadSchema(`result.${role}.schema.json`)
      errors.push(...validateAgainst(payloadSchema, instance.payload, '$result.payload'))
      if (errors.length === 0) {
        checkActiveRun(instance, options, errors)
        if (role === 'implementer') checkImplementerStatus(instance, errors)
        if (role === 'reviewer' || role === 'challenger') {
          checkReviewerBlockedStatus(instance, errors)
          checkFindingIds(instance, options, errors)
        }
        if (role === 'challenger') checkChallengerAttackScenarios(instance, errors)
        if (role === 'integrator') {
          checkIntegratorBlockedStatus(instance, errors)
          checkCodexCycleAcceptedScope(instance.payload, errors)
          checkCodexCycleExitCodeVerdict(instance.payload, errors)
          checkFinderCyclesAcceptedScope(instance.payload, errors)
          checkAppliedDispositionsUnique(instance.payload, errors)
          checkAppliedDispositionsKnownFindingIds(instance.payload, options.knownIds, errors)
          checkAppliedDispositionsIntegrationRound(instance.payload, errors)
          checkIntegratorCleanVerdict(instance.payload, errors)
          checkIntegratorCollection(instance, errors)
          checkIntegratorReceiptChecks(instance.payload, options, errors)
          checkIntegratorReceiptAuthentication(instance, options, errors)
          checkIntegratorFindingIds(instance, options, errors)
          checkIntegratorSettledAtAgreement(instance, errors)
        }
        checkHeadAgreement(role, instance, errors)
      }
    }
  }
  checkTimestampRealness(instance, errors, '$result')
  return errors
}

function checkStageOutcomeRetryBounds(instance, errors) {
  if (instance?.outcome !== 'retryable' || instance.next_action?.kind !== 'retry') return
  const { attempt, max_attempts: maxAttempts } = instance.next_action
  if (Number.isInteger(attempt) && Number.isInteger(maxAttempts) && attempt >= maxAttempts) {
    errors.push('$stage-outcome.next_action.attempt: must be below max_attempts')
  }
}

// checkAdjudicationEntries — internal self-consistency, always run: no
// duplicate finding_id within the document; reviewer_priority's nullness
// matches its stage (non-null — one of P0-P3 — for challenge/review, since
// every reviewer finding carries one; null for integration, since an
// integrator finding carries no reviewer-asserted priority to copy — the
// schema only bounds the SHAPE of whichever it is, not which stage gets
// which, since `stage` is a sibling field the payload-only enum/type check
// cannot see). For challenge/review, override is present (with a reason)
// exactly when adjudicated_priority differs from reviewer_priority. For
// integration, override is unconditionally null — there is no reviewer
// priority for adjudicated_priority to differ FROM, so the
// differs-from-what comparison this rule is built on does not apply; an
// override here would claim a disagreement that cannot exist.
function checkAdjudicationEntries(document, errors) {
  if (!Array.isArray(document.adjudications)) return
  const seen = new Set()
  const isIntegration = document.stage === 'integration'
  for (const entry of document.adjudications) {
    if (entry.sources) {
      const representative = representativeSource(entry.sources)
      if (entry.finding_id !== representative.finding_id || entry.reviewer_priority !== representative.reviewer_priority) {
        errors.push(`$adjudication.adjudications: ${entry.finding_id} must identify the strongest source and copy its priority`)
      }
      if (new Set(entry.sources.map((source) => source.finder)).size !== entry.sources.length) {
        errors.push(`$adjudication.adjudications: ${entry.finding_id} repeats a source finder`)
      }
    }
    for (const { finding_id: id, finder } of adjudicationSources(entry)) {
      if (finder !== undefined && parseFindingId(id)?.finder !== finder) {
        errors.push(`$adjudication.adjudications: ${id} finder segment disagrees with source ${finder}`)
      }
      if (seen.has(id)) errors.push(`$adjudication.adjudications: duplicate finding_id ${id}`)
      seen.add(id)
    }
    // Every adjudication explains itself (the schema's own required-field
    // description for `reason`) and cites evidence — minLength:1 alone
    // accepts a whitespace-only string, leaving the durable orchestrator
    // verdict without a usable rationale despite passing the schema. Same
    // trimmed-non-empty rule already applied to override.reason below.
    if (typeof entry.reason !== 'string' || entry.reason.trim() === '') {
      errors.push(
        `$adjudication.adjudications[finding_id=${entry.finding_id}].reason: required (non-empty after trimming whitespace)`
      )
    }
    if (typeof entry.evidence !== 'string' || entry.evidence.trim() === '') {
      errors.push(
        `$adjudication.adjudications[finding_id=${entry.finding_id}].evidence: required (non-empty after trimming whitespace)`
      )
    }
    // reference's shape (type/value both present) is a schema keyword; a
    // VALUE that cannot actually identify the declared resource is not —
    // the same reasoning checkSettlementReferenceType already applies to
    // run.settlements[].reference, reused verbatim here (challenge r1) so
    // durable adjudication evidence cannot be structurally valid but
    // unusable ({type:"sha", value:"x"}, {type:"issue_number", value:"0"}).
    // Type-value shape alone does not bind the reference to the disposition
    // it is meant to evidence: {disposition:"file", reference:{type:"sha"}}
    // passed schema and value-format checks alike despite the SHA never
    // confirming a filed issue. The three dispositions a reference can
    // meaningfully evidence at adjudication time (schema description above:
    // "declined or filed directly") map exactly as checkSettlementReferenceType
    // already maps them for a resolved defer's eventual settlement — fix to
    // the commit that fixed it, decline to the comment explaining why, file
    // to the issue it was filed as (challenge r2), and split to the issue the
    // mechanism was filed as (#747). A reference on any OTHER
    // disposition is rejected outright rather than left unconstrained
    // (challenge r3): restructure and delete have no settlement analogue to
    // evidence with, and defer's own evidence belongs on its eventual
    // settlement instead — the schema description's own "never deferred"
    // promise, which was previously only documented, not enforced.
    // A `split` REQUIRES its reference rather than merely permitting one —
    // "filed by the agent that splits it, never left to memory" (#747). That
    // requirement now lives in adjudication.schema.json itself as an
    // if/then (challenge round 2), so a standard validator enforces it too
    // and this function never sees a split without one:
    // validateAdjudicationInstance runs the schema first and reaches these
    // semantic checks only when it produced no errors. What stays here is
    // the half a schema keyword cannot express — that the reference must be
    // an `issue_number`, and that its value is a usable issue reference.
    if (entry.reference && typeof entry.reference === 'object') {
      const { reference } = entry
      const expectedReferenceType = { fix: 'sha', file: 'issue_number', decline: 'comment_id', split: 'issue_number' }
      const expected = expectedReferenceType[entry.disposition]
      if (!expected) {
        errors.push(
          `$adjudication.adjudications[finding_id=${entry.finding_id}].reference: disposition ${entry.disposition} cannot carry a reference — only fix, decline, file, and split can be evidenced at adjudication time`
        )
      } else if (reference.type !== expected) {
        errors.push(
          `$adjudication.adjudications[finding_id=${entry.finding_id}].reference.type: disposition ${entry.disposition} requires type ${expected}, found ${JSON.stringify(reference.type)}`
        )
      } else if (reference.type === 'sha' && typeof reference.value === 'string' && !SHA_PATTERN.test(reference.value)) {
        errors.push(
          `$adjudication.adjudications[finding_id=${entry.finding_id}].reference.value: type sha requires a 40-hex value`
        )
      } else if (
        reference.type === 'issue_number' &&
        typeof reference.value === 'string' &&
        !ISSUE_NUMBER_PATTERN.test(reference.value)
      ) {
        errors.push(
          `$adjudication.adjudications[finding_id=${entry.finding_id}].reference.value: type issue_number requires a positive integer string or an owner/repo#<n> qualified string`
        )
      } else if (
        reference.type === 'comment_id' &&
        typeof reference.value === 'string' &&
        reference.value.trim() === ''
      ) {
        errors.push(
          `$adjudication.adjudications[finding_id=${entry.finding_id}].reference.value: type comment_id requires a non-empty value`
        )
      }
    }
    if (isIntegration) {
      if (entry.reviewer_priority !== null) {
        errors.push(
          `$adjudication.adjudications[finding_id=${entry.finding_id}].reviewer_priority: must be null for stage integration (no reviewer pass to copy a priority from)`
        )
      }
      if (entry.override !== null) {
        errors.push(
          `$adjudication.adjudications[finding_id=${entry.finding_id}].override: must be null for stage integration (there is no reviewer priority for adjudicated_priority to differ from)`
        )
      }
      // `split` is excluded structurally instead — adjudication.schema.json
      // carries a top-level if/then on the document's own `stage`, because
      // the exit computation produces no `split_candidate` for integration.
      // `defer` stays a SEMANTIC check: it already had one here and its own
      // distinct message in the renderer's cross-document validation, and
      // folding it into the schema enum would change that error surface for
      // no gain. Narrow only what needed narrowing.
      if (entry.disposition === 'defer') {
        errors.push(
          `$adjudication.adjudications[finding_id=${entry.finding_id}].disposition: defer is not allowed for stage integration (an integration finding needs a terminal answer: fix, restructure, delete, decline, or file)`
        )
      }
      // The checkpoint remedy is what the finding's disposition DOES, never a
      // label beside it (harmon-devkit#1272 challenge round 1):
      // a `fix` recorded with remedy `delete` would license a hardening push
      // after the tell. delete/restructure require that same disposition;
      // stop-and-file requires the finding to be filed or declined.
      const remedy = entry.checkpoint?.remedy
      const remedyDispositions = { delete: ['delete'], restructure: ['restructure'], 'stop-and-file': ['file', 'decline'] }
      if (remedyDispositions[remedy] && !remedyDispositions[remedy].includes(entry.disposition)) {
        errors.push(
          `$adjudication.adjudications[finding_id=${entry.finding_id}].checkpoint.remedy: remedy ${remedy} requires disposition ${remedyDispositions[remedy].join(' or ')}, found ${entry.disposition}`
        )
      }
      continue
    }
    // The scaffolding checkpoint is the INTEGRATION stage's record
    // (harmon-devkit#1272): the confidence stages carry their round-2
    // checkpoint on the pass's own provenance, and nothing reads a
    // checkpoint off a challenge/review entry, so one there is a field
    // that looks like evidence and gates nothing.
    if (entry.checkpoint !== undefined) {
      errors.push(
        `$adjudication.adjudications[finding_id=${entry.finding_id}].checkpoint: only stage integration records the scaffolding checkpoint`
      )
    }
    if (entry.reviewer_priority === null) {
      errors.push(
        `$adjudication.adjudications[finding_id=${entry.finding_id}].reviewer_priority: must not be null outside stage integration`
      )
      continue
    }
    if (entry.reviewer_priority === entry.adjudicated_priority) {
      if (entry.override !== null) {
        errors.push(
          `$adjudication.adjudications[finding_id=${entry.finding_id}].override: must be null when adjudicated_priority equals reviewer_priority`
        )
      }
    } else if (
      entry.override === null ||
      typeof entry.override !== 'object' ||
      typeof entry.override.reason !== 'string' ||
      entry.override.reason.trim() === ''
    ) {
      errors.push(
        `$adjudication.adjudications[finding_id=${entry.finding_id}].override: required (with a reason) when adjudicated_priority (${entry.adjudicated_priority}) differs from reviewer_priority (${entry.reviewer_priority})`
      )
    }
  }
}

// checkAdjudicationIdAttribution — self-contained (no --pass needed): a
// finding id's <stage>-r<round> segments are part of its own grammar, so
// they must equal the document's own stage/round without any external
// context at all.
function checkAdjudicationIdAttribution(document, errors) {
  for (const entry of document.adjudications.flatMap(adjudicationSources)) {
    if (typeof entry.finding_id !== 'string') continue
    const parsed = parseFindingId(entry.finding_id)
    if (!parsed) continue
    if (parsed.stage !== document.stage) {
      errors.push(
        `$adjudication.adjudications[finding_id=${entry.finding_id}]: names stage ${parsed.stage}, document is stage ${document.stage}`
      )
    }
    if (parsed.round !== document.round) {
      errors.push(
        `$adjudication.adjudications[finding_id=${entry.finding_id}]: names round ${parsed.round}, document is round ${document.round}`
      )
    }
  }
}

// checkAdjudicationUniqueAcrossRun — mirrors checkFindingIds' --known-ids
// collision check exactly, one document at a time: a finding is adjudicated
// in exactly one round document, ever, so any id already adjudicated by an
// earlier round (--known-adjudicated) is a collision here too.
function checkAdjudicationUniqueAcrossRun(document, options, errors) {
  if (!Array.isArray(options.knownAdjudicated)) return
  for (const entry of document.adjudications.flatMap(adjudicationSources)) {
    if (typeof entry.finding_id === 'string' && options.knownAdjudicated.includes(entry.finding_id)) {
      errors.push(
        `$adjudication.adjudications[finding_id=${entry.finding_id}]: already adjudicated in an earlier round document of this run`
      )
    }
  }
}

// checkAdjudicationAgainstPass — cross-checks an adjudication document
// against the pass(es) it adjudicates (--pass, repeatable — a logical
// challenge/review round is one pass per configured finder at the same
// reviewed_head, spec § Configuration; a logical integration round is
// exactly ONE integrator envelope, so more than one --pass for stage
// integration is rejected outright, naming the extra file, before
// anything else in this function runs). Every pass agrees with every
// other on its full run identity — run_id AND initiated_by, the pair that
// names a run (result.envelope.schema.json's `run` description) — and,
// for challenge/review, stage/round/reviewed_head too (mismatch names the
// offending pass file); when the caller also supplies
// --run-id/--initiated-by (OPTIONS, the active run), every pass is
// checked against that identity too, not only against each other. Every
// finding across the
// UNION of the passes has exactly one adjudication entry, no entry names
// an id absent from every pass; and, for challenge/review, each entry's
// reviewer_priority matches its finding's own priority, and every pass
// names a distinct finder. Stage integration skips both of those last
// two: an integrator payload carries no `finder` (there is exactly one
// integrator per attempt, never multiple finders producing multiple
// passes) and its findings carry no reviewer-asserted `priority` to
// compare against (ai/schemas/README.md). The head binding is NOT
// skipped, though: `document.reviewed_head` is still checked, just
// against the (single) pass's ENVELOPE `head` rather than a
// `payload.reviewed_head` field integrator payloads don't have. Without
// --pass, none of this runs — the document is still schema-valid and
// self-consistent on its own (checkAdjudicationEntries), just not
// cross-checked against anything external.
function checkAdjudicationAgainstPass(document, passes, options, errors) {
  if (passes.length === 0) return
  const isIntegration = document.stage === 'integration'
  // A challenge/review round is one pass PER FINDER (so more than one
  // --pass is normal); an integration round is exactly one integrator
  // envelope — there is only ever one integrator per attempt, so a
  // second --pass here is never legitimate, and the multi-pass agreement
  // checks below (which read fields like payload.stage/round/finder that
  // an integrator payload doesn't even have) do not apply to it either.
  if (isIntegration && passes.length > 1) {
    errors.push(
      `$adjudication: stage integration accepts at most one --pass (an integration round is exactly one integrator envelope) — found an extra one at ${passes[1].file}`
    )
    return
  }
  // Every --pass must belong to the SAME run identity: its own run_id AND
  // initiated_by, not just run_id — a run's identity is the pair (see
  // result.envelope.schema.json's `run` description). When the caller also
  // supplies --run-id/--initiated-by (the active run it considers this
  // adjudication to be checked against), every pass is checked against
  // THAT identity too, not only against each other.
  for (const { file, data } of passes) {
    if (options.runId !== null && (data.run.run_id !== options.runId || data.run.initiated_by !== options.initiatedBy)) {
      errors.push(
        `$adjudication: --pass ${file} has run {run_id: ${JSON.stringify(data.run.run_id)}, initiated_by: ${JSON.stringify(
          data.run.initiated_by
        )}} which is not the active run {run_id: ${JSON.stringify(options.runId)}, initiated_by: ${JSON.stringify(
          options.initiatedBy
        )}}`
      )
    }
  }
  const [reference, ...rest] = passes
  for (const other of rest) {
    if (other.data.run.run_id !== reference.data.run.run_id) {
      errors.push(
        `$adjudication: --pass ${other.file} has run_id ${other.data.run.run_id}, disagreeing with ${reference.file}'s ${reference.data.run.run_id}`
      )
    }
    if (other.data.run.initiated_by !== reference.data.run.initiated_by) {
      errors.push(
        `$adjudication: --pass ${other.file} has initiated_by ${other.data.run.initiated_by}, disagreeing with ${reference.file}'s ${reference.data.run.initiated_by}`
      )
    }
    if (other.data.payload.stage !== reference.data.payload.stage) {
      errors.push(
        `$adjudication: --pass ${other.file} has stage ${other.data.payload.stage}, disagreeing with ${reference.file}'s ${reference.data.payload.stage}`
      )
    }
    if (other.data.payload.round !== reference.data.payload.round) {
      errors.push(
        `$adjudication: --pass ${other.file} has round ${other.data.payload.round}, disagreeing with ${reference.file}'s ${reference.data.payload.round}`
      )
    }
    if (other.data.payload.reviewed_head !== reference.data.payload.reviewed_head) {
      errors.push(
        `$adjudication: --pass ${other.file} has reviewed_head ${other.data.payload.reviewed_head}, disagreeing with ${reference.file}'s ${reference.data.payload.reviewed_head}`
      )
    }
    // A confidence round aggregates passes from ONE stage role (challenge ->
    // challenger, review -> reviewer) — never a mix. This only bites for
    // stage challenge, where a --pass may now be EITHER role (a pre-#635
    // reviewer trajectory or a #635 challenger one, see passAllowedRoles
    // above): allowing that per-file is correct, but the passes making up
    // ONE round must still all agree with each other, or a round could
    // combine two different evidence contracts (result.challenger findings
    // alongside result.reviewer ones) into one adjudication.
    if (!isIntegration && other.data.role !== reference.data.role) {
      errors.push(
        `$adjudication: --pass ${other.file} has role ${other.data.role}, disagreeing with ${reference.file}'s ${reference.data.role} — a round aggregates passes from one role, never a mix`
      )
    }
  }

  // A challenge/review round is one pass per configured finder (spec §
  // Configuration); a retry REPLACES that finder's pass, it never joins a
  // second one at its side. Two --pass files naming the same finder are
  // therefore never a legitimate two-finder round — reject and name the
  // finder. Not applicable to integration: no `finder` field exists there.
  if (!isIntegration) {
    const finderSeenAt = new Map()
    for (const { file, data } of passes) {
      const finder = data.payload.finder
      if (finderSeenAt.has(finder)) {
        errors.push(
          `$adjudication: --pass ${file} repeats finder ${finder}, already supplied by ${finderSeenAt.get(finder)} — a round is one pass per finder`
        )
      } else {
        finderSeenAt.set(finder, file)
      }
    }
  }

  const passFindings = new Map()
  for (const { data } of passes) {
    for (const finding of data.payload.findings ?? []) {
      if (typeof finding.id === 'string') passFindings.set(finding.id, { ...finding, finder: data.payload.finder })
    }
  }
  const adjudicated = new Set()
  for (const entry of document.adjudications.flatMap(adjudicationSources)) {
    if (typeof entry.finding_id !== 'string') continue
    adjudicated.add(entry.finding_id)
    const finding = passFindings.get(entry.finding_id)
    if (!finding) {
      errors.push(
        `$adjudication.adjudications[finding_id=${entry.finding_id}]: names a finding id absent from every --pass`
      )
      continue
    }
    if (!isIntegration && entry.reviewer_priority !== finding.priority) {
      errors.push(
        `$adjudication.adjudications[finding_id=${entry.finding_id}].reviewer_priority: ${entry.reviewer_priority} does not match the pass finding's own priority ${finding.priority}`
      )
    }
  }
  for (const id of passFindings.keys()) {
    if (!adjudicated.has(id)) {
      errors.push(`$adjudication.adjudications: pass finding ${id} has no adjudication entry`)
    }
  }

  // New receipts must explain departures from the suggestions. Retained
  // plain decisions may predate grouping and have no match rationale.
  if (!isIntegration && (options.receipt || hasExplicitGrouping(document.adjudications))) {
    const mismatch = mismatchedGroup(document.adjudications, passFindings.values())
    if (mismatch) errors.push(`$adjudication.adjudications: sources of ${mismatch.finding_id} do not match the round's findings by location and substance. Supply match_reason on every decision that changes suggested membership, including separated singletons. Combine only distinct finders at the same path and line.`)
  }

  const { run: referenceRun, payload: referencePayload } = reference.data
  if (document.run_id !== referenceRun.run_id) {
    errors.push(`$adjudication.run_id: ${document.run_id} does not match the pass envelope's run.run_id ${referenceRun.run_id}`)
  }
  if (isIntegration) {
    // An integrator payload has no reviewed_head field of its own — the
    // equivalent fact lives on the ENVELOPE (reference.data.head), so the
    // head-binding check compares against that instead of referencePayload.
    if (document.reviewed_head !== reference.data.head) {
      errors.push(
        `$adjudication.reviewed_head: ${document.reviewed_head} does not match the pass envelope's head ${reference.data.head}`
      )
    }
    // Likewise, an integrator payload has no `round` field — the
    // equivalent fact is WHICH integrator pass this round is
    // (integration_round, the SAME field checkIntegratorFindingIds reads
    // off the pass's own finding ids — never codex_cycle.cycle, which is
    // null whenever no Codex cycle ran this pass and so cannot stand in
    // for the pass's own ordinal), so the document's `round` is checked
    // against integration_round.
    const expectedRound = reference.data.payload.integration_round
    if (document.round !== expectedRound) {
      errors.push(
        `$adjudication.round: ${document.round} does not match the pass envelope's integration_round ${expectedRound}`
      )
    }
    return
  }
  if (document.stage !== referencePayload.stage) {
    errors.push(`$adjudication.stage: ${document.stage} does not match the pass payload's stage ${referencePayload.stage}`)
  }
  if (document.round !== referencePayload.round) {
    errors.push(`$adjudication.round: ${document.round} does not match the pass payload's round ${referencePayload.round}`)
  }
  if (document.reviewed_head !== referencePayload.reviewed_head) {
    errors.push(
      `$adjudication.reviewed_head: ${document.reviewed_head} does not match the pass payload's reviewed_head ${referencePayload.reviewed_head}`
    )
  }
}

// validateAdjudicationInstance INSTANCE — schema + the always-on internal
// checks, shared by the top-level `adjudication <file>` invocation and by
// --adjudication's own pre-validation before it is used as run-kind
// context.
function validateAdjudicationInstance(instance) {
  const schema = loadSchema('adjudication.schema.json')
  const errors = validateAgainst(schema, instance, '$adjudication')
  if (errors.length === 0) {
    checkAdjudicationEntries(instance, errors)
    checkAdjudicationIdAttribution(instance, errors)
  }
  checkTimestampRealness(instance, errors, '$adjudication')
  return errors
}

function checkSettlements(document, errors) {
  if (!Array.isArray(document.settlements)) return
  const seen = new Set()
  for (const entry of document.settlements) {
    if (typeof entry.finding_id !== 'string') continue
    if (seen.has(entry.finding_id)) {
      errors.push(`$run.settlements: duplicate finding_id ${entry.finding_id} — one settlement per finding`)
    }
    seen.add(entry.finding_id)
  }
}

// checkSettlementReferenceType — a settlement's reference.type must match
// its disposition (fix -> sha, file -> issue_number, decline -> comment_id)
// and the value must be shaped for that type. Same-document: disposition
// and reference are sibling fields of one settlement entry.
function checkSettlementReferenceType(document, errors) {
  const expectedType = { fix: 'sha', file: 'issue_number', decline: 'comment_id' }
  for (const [index, entry] of (document.settlements ?? []).entries()) {
    const reference = entry.reference
    if (!reference || typeof reference !== 'object') continue
    const expected = expectedType[entry.disposition]
    if (expected && reference.type !== expected) {
      errors.push(
        `$run.settlements[${index}].reference.type: disposition ${entry.disposition} requires type ${expected}, found ${JSON.stringify(reference.type)}`
      )
      continue
    }
    if (reference.type === 'sha' && typeof reference.value === 'string' && !SHA_PATTERN.test(reference.value)) {
      errors.push(`$run.settlements[${index}].reference.value: type sha requires a 40-hex value`)
    } else if (
      reference.type === 'issue_number' &&
      typeof reference.value === 'string' &&
      !ISSUE_NUMBER_PATTERN.test(reference.value)
    ) {
      errors.push(`$run.settlements[${index}].reference.value: type issue_number requires a positive integer string or an owner/repo#<n> qualified string`)
    } else if (reference.type === 'comment_id' && typeof reference.value === 'string' && reference.value.trim() === '') {
      errors.push(`$run.settlements[${index}].reference.value: type comment_id requires a non-empty value`)
    }
  }
}

// checkStageTransitionsOrder — array-wide coherence the schema's minItems/
// per-entry required/enum keywords cannot express (no positional "first
// item" or "permitted-edge-between-siblings" keyword in this subset
// engine): the first entry is kickoff, and every later entry is reached
// from the one right before it by an edge ALLOWED_EDGES actually lists —
// never any other transition, including a repeat of the SAME entry twice
// in a row (no stage has an edge to itself). A stage on a legal remediation
// loop (e.g. challenge, reached again via verify after looping back through
// implement) CAN recur later in the array — this checks only the pairwise
// edge from each entry's immediate predecessor, never a once-per-array
// uniqueness rule. Every entry but the last also records how/why it ended.
// An entry whose own `stage` failed the schema's enum is skipped here
// (parseFindingId-style "shape violations are the schema's job, not this
// check's"). Whether verify's other two listed edges (verify -> review,
// verify -> security) are legitimate on a given run's FIRST pass depends
// on the resolved .devflow.toml challenge/review caps — config this
// single-document validator does not have — so that history-sensitivity
// is intentionally NOT checked here; it belongs to the exit script (#636).
function checkStageTransitionsOrder(document, errors) {
  const transitions = document.stage_transitions
  if (!Array.isArray(transitions) || transitions.length === 0) return
  if (transitions[0].stage !== 'kickoff') {
    errors.push(
      `$run.stage_transitions[0].stage: must be "kickoff" (the run's first transition), found ${JSON.stringify(transitions[0].stage)}`
    )
  }
  let previousStage = isRunStage(transitions[0].stage) ? transitions[0].stage : null
  let everVisitedIntegration = previousStage === 'integration'
  for (let index = 1; index < transitions.length; index += 1) {
    const transition = transitions[index]
    if (!isRunStage(transition.stage)) continue
    if (previousStage !== null) {
      const edgeListed = isAllowedStageEdge(previousStage, transition.stage)
      // implement -> integration is the diagram's REMEDIATION RETURN edge
      // ("remediation fix verified and pushed") — it presupposes a prior
      // trip to integration to remediate FROM. On the run's first pass
      // through implement, the only legal forward edge is to verify; a
      // first-visit implement -> integration would skip verify/challenge/
      // review/security entirely, which the diagram never permits.
      const isPrematureRemediationReturn =
        previousStage === 'implement' && transition.stage === 'integration' && !everVisitedIntegration
      if (!edgeListed || isPrematureRemediationReturn) {
        errors.push(
          `$run.stage_transitions[${index}].stage: ${transition.stage} is not a valid transition from ${previousStage} (docs/product/domain.md § Lifecycles)`
        )
      }
    }
    if (transition.stage === 'integration') everVisitedIntegration = true
    previousStage = transition.stage
  }
  // While the run is still going (outcome: null), the LAST entry is the
  // run's current stage and has nothing to record an exit for yet; every
  // earlier entry has already been left, so it must have one. Once outcome
  // is decided (non-null — the run has ended, one way or another), the run
  // is no longer "still in" any stage, so the last entry owes an exit too.
  const ended = document.outcome !== null && document.outcome !== undefined
  for (const [index, transition] of transitions.entries()) {
    if (index === transitions.length - 1 && !ended) continue
    if (typeof transition.exit !== 'string' || transition.exit.trim() === '') {
      errors.push(`$run.stage_transitions[${index}].exit: required (non-empty)`)
    }
  }
  // Reaching ready-for-review always means the run got through integration
  // (the readiness gate promotes a draft PR integrated out of that stage —
  // AGENTS.md's Dev Loop), so the last stage_transitions entry must BE
  // integration, not merely have progressed at all.
  if (document.outcome === 'ready-for-review') {
    const lastIndex = transitions.length - 1
    if (transitions[lastIndex].stage !== 'integration') {
      errors.push(
        `$run.stage_transitions[${lastIndex}].stage: must be "integration" when outcome is "ready-for-review", found ${JSON.stringify(transitions[lastIndex].stage)}`
      )
    }
  }
}

// checkLaneAssemblies — lane selection is authenticated lifecycle evidence,
// not an unvalidated sidecar. Only an implement transition can produce an
// assembled feature head, and a lane cannot be both selected and discarded.
// JSON Schema checks the field shapes; these cross-field and uniqueness rules
// need the semantic receipt layer.
function checkLaneAssemblies(document, errors) {
  for (const [index, transition] of (document.stage_transitions ?? []).entries()) {
    const assembly = transition.assembly
    if (assembly === undefined || assembly === null || typeof assembly !== 'object') continue
    if (transition.stage !== 'implement') {
      errors.push(`$run.stage_transitions[${index}].assembly: is permitted only on an implement transition`)
    }
    const integrated = Array.isArray(assembly.integrated_lanes) ? assembly.integrated_lanes : []
    const discarded = Array.isArray(assembly.discarded_lanes) ? assembly.discarded_lanes : []
    if (integrated.length + discarded.length === 0) {
      errors.push(`$run.stage_transitions[${index}].assembly: must account for at least one integrated or discarded lane`)
    }
    if (new Set(integrated).size !== integrated.length) {
      errors.push(`$run.stage_transitions[${index}].assembly.integrated_lanes: lane names must be unique`)
    }
    if (new Set(discarded).size !== discarded.length) {
      errors.push(`$run.stage_transitions[${index}].assembly.discarded_lanes: lane names must be unique`)
    }
    const overlap = integrated.find((lane) => discarded.includes(lane))
    if (overlap !== undefined) {
      errors.push(`$run.stage_transitions[${index}].assembly: lane ${JSON.stringify(overlap)} cannot be both integrated and discarded`)
    }
  }
}

// checkRemediationPushes — a remediation push is recorded on the integration
// transition that re-enters integration after it (harmon-devkit#1386): the
// first integration entry follows no remediation loop, so it never carries
// one, and no other stage does. Findings are unique so one push answers each
// finding once.
function checkRemediationPushes(document, errors) {
  let integrationSeen = false
  for (const [index, transition] of (document.stage_transitions ?? []).entries()) {
    const remediation = transition.remediation
    const reentry = transition.stage === 'integration' && integrationSeen
    if (transition.stage === 'integration') integrationSeen = true
    if (remediation === undefined || remediation === null || typeof remediation !== 'object') continue
    if (!reentry) {
      errors.push(`$run.stage_transitions[${index}].remediation: is permitted only on an integration transition that re-enters integration`)
    }
    const findings = Array.isArray(remediation.findings) ? remediation.findings : []
    if (new Set(findings).size !== findings.length) {
      errors.push(`$run.stage_transitions[${index}].remediation.findings: finding ids must be unique`)
    }
  }
}

// A finding remediated before the first required Codex cycle is evidence about
// the *old* head, not a finding against the later clean head.  It therefore
// cannot be smuggled into an integration adjudication and cleared by a generic
// "fixed" exception.  The recovery record lives on the integration re-entry
// that carries its remediation head and is independently chained: changing a
// retained comment id, priority, digest, or head invalidates the record before
// exit computation can treat the later cycle as clean.
function checkPreCycleRemediations(document, errors) {
  const entries = []
  let integrationSeen = false
  for (const [index, transition] of (document.stage_transitions ?? []).entries()) {
    const reentry = transition?.stage === 'integration' && integrationSeen
    if (transition?.stage === 'integration') integrationSeen = true
    const pre = transition?.remediation?.pre_cycle
    if (pre === undefined) continue
    if (!reentry) {
      errors.push(`$run.stage_transitions[${index}].remediation.pre_cycle: is permitted only on an integration re-entry`)
      continue
    }
    if ((transition.remediation?.findings ?? []).length !== 0) {
      errors.push(`$run.stage_transitions[${index}].remediation.pre_cycle: cannot share a remediation record with ordinary adjudicated finding ids`)
    }
    if (!/^[0-9a-f]{64}$/.test(pre?.admission_digest ?? '') || !Array.isArray(pre?.findings) || pre.findings.length === 0) {
      errors.push(`$run.stage_transitions[${index}].remediation.pre_cycle: requires an admission digest and one or more findings`)
      continue
    }
    for (const finding of pre.findings) {
      if (finding?.verification?.head !== transition.remediation?.head) errors.push(`$run.stage_transitions[${index}].remediation.pre_cycle.verification.head: must equal this remediation head`)
      if (finding?.source?.head === finding?.verification?.head) errors.push(`$run.stage_transitions[${index}].remediation.pre_cycle: source and verification heads must differ`)
      if (finding?.original_priority !== finding?.adjudicated_priority) errors.push(`$run.stage_transitions[${index}].remediation.pre_cycle: preserves the original P0/P1; adjudicated_priority cannot lower or change it`)
      if (!isChronologicallyBefore(finding?.source?.created_at, finding?.source?.updated_at) && finding?.source?.created_at !== finding?.source?.updated_at) errors.push(`$run.stage_transitions[${index}].remediation.pre_cycle: source.created_at must be no later than source.updated_at`)
      if (!isChronologicallyBefore(finding?.verification?.created_at, finding?.verification?.updated_at) && finding?.verification?.created_at !== finding?.verification?.updated_at) errors.push(`$run.stage_transitions[${index}].remediation.pre_cycle: verification.created_at must be no later than verification.updated_at`)
      if (!isChronologicallyBefore(finding?.source?.updated_at, finding?.verification?.updated_at) && finding?.source?.updated_at !== finding?.verification?.updated_at) errors.push(`$run.stage_transitions[${index}].remediation.pre_cycle: source.updated_at must be no later than verification.updated_at`)
      if (!isChronologicallyBefore(finding?.verification?.updated_at, transition?.entered_at) && finding?.verification?.updated_at !== transition?.entered_at) errors.push(`$run.stage_transitions[${index}].remediation.pre_cycle: verification.updated_at must be no later than the remediation re-entry`)
      entries.push({ index, pre: finding })
    }
  }
  const ids = entries.map(({ pre }) => pre.finding_id)
  if (new Set(ids).size !== ids.length) errors.push('$run.stage_transitions[].remediation.pre_cycle.finding_id: finding ids must be unique')
  let previous = 'genesis'
  for (const [seq, { index, pre }] of entries.entries()) {
    if (pre.seq !== seq) errors.push(`$run.stage_transitions[${index}].remediation.pre_cycle.seq: must be ${seq}`)
    if (pre.prev_digest !== previous) errors.push(`$run.stage_transitions[${index}].remediation.pre_cycle.prev_digest: does not continue the retained pre-cycle evidence chain`)
    const fields = {
      finding_id: pre.finding_id,
      original_priority: pre.original_priority,
      adjudicated_priority: pre.adjudicated_priority,
      source: pre.source,
      verification: pre.verification,
    }
    const expected = entryDigestForCheck(fields, previous)
    if (pre.digest !== expected) errors.push(`$run.stage_transitions[${index}].remediation.pre_cycle.digest: does not authenticate the retained evidence`)
    previous = pre.digest
  }
}

// isChronologicallyBefore A B — true iff timestamp A is strictly before B.
// Compares via Date, not raw string ordering: two otherwise-identical
// instants can be spelled with or without a fractional-seconds suffix
// (e.g. "...:00Z" vs "...:00.500Z"), and lexicographic string comparison
// gets that pair backwards ('.' sorts below 'Z'). A malformed value (also
// checkTimestampRealness's job, not this one's) parses to NaN, and every
// comparison against NaN is false — so a bad timestamp here simply never
// trips a chronology error, rather than tripping one for the wrong reason.
function isChronologicallyBefore(a, b) {
  return new Date(a).getTime() < new Date(b).getTime()
}

// checkRunChronology — same-document ordering the schema's per-field
// pattern keyword cannot express (it proves a value LOOKS like a
// timestamp, never that it falls in the right place relative to another
// field): started_at must be no later than the first stage_transitions
// entry's entered_at; entered_at must be non-decreasing across entries;
// promotion.promoted_at must be no earlier than the last entry's
// entered_at; every intervention's `at`, every settlement's
// `settled_at`, and every split's `split_at` must be no earlier than
// started_at, and no later than
// promotion.promoted_at when the run has been promoted; and a
// settlement's `settled_at` must additionally be no earlier than the
// run's first `integration` transition's entered_at (a deferred finding
// is settled during integration, never before the run has even reached
// it). Always runs — every value compared lives in this one
// run.schema.json document.
function checkRunChronology(document, errors) {
  const startedAt = document.started_at
  const transitions = Array.isArray(document.stage_transitions) ? document.stage_transitions : []
  if (
    typeof startedAt === 'string' &&
    transitions.length > 0 &&
    typeof transitions[0].entered_at === 'string' &&
    isChronologicallyBefore(transitions[0].entered_at, startedAt)
  ) {
    errors.push(
      `$run.stage_transitions[0].entered_at: ${transitions[0].entered_at} must not be before started_at ${startedAt}`
    )
  }
  let previousEnteredAt = null
  for (const [index, transition] of transitions.entries()) {
    if (typeof transition.entered_at !== 'string') continue
    if (previousEnteredAt !== null && isChronologicallyBefore(transition.entered_at, previousEnteredAt)) {
      errors.push(
        `$run.stage_transitions[${index}].entered_at: ${transition.entered_at} must not be before the previous entry's entered_at ${previousEnteredAt}`
      )
    }
    previousEnteredAt = transition.entered_at
  }
  const lastEnteredAt =
    transitions.length > 0 && typeof transitions[transitions.length - 1].entered_at === 'string'
      ? transitions[transitions.length - 1].entered_at
      : null
  if (
    document.promotion &&
    typeof document.promotion === 'object' &&
    typeof document.promotion.promoted_at === 'string' &&
    lastEnteredAt !== null &&
    isChronologicallyBefore(document.promotion.promoted_at, lastEnteredAt)
  ) {
    errors.push(
      `$run.promotion.promoted_at: ${document.promotion.promoted_at} must not be before the last stage_transitions entry's entered_at ${lastEnteredAt}`
    )
  }
  if (typeof startedAt === 'string') {
    for (const [index, intervention] of (document.interventions ?? []).entries()) {
      if (typeof intervention.at === 'string' && isChronologicallyBefore(intervention.at, startedAt)) {
        errors.push(`$run.interventions[${index}].at: ${intervention.at} must not be before started_at ${startedAt}`)
      }
    }
    for (const [index, settlement] of (document.settlements ?? []).entries()) {
      if (typeof settlement.settled_at === 'string' && isChronologicallyBefore(settlement.settled_at, startedAt)) {
        errors.push(
          `$run.settlements[${index}].settled_at: ${settlement.settled_at} must not be before started_at ${startedAt}`
        )
      }
    }
    for (const [index, split] of (document.splits ?? []).entries()) {
      if (typeof split.split_at === 'string' && isChronologicallyBefore(split.split_at, startedAt)) {
        errors.push(`$run.splits[${index}].split_at: ${split.split_at} must not be before started_at ${startedAt}`)
      }
    }
  }
  // An occurrence is [entered_at, next entered_at): the instant of a
  // transition belongs to the new stage. Repeated confidence stages each
  // contribute their own interval. The final occurrence closes when the
  // run ends: every non-null outcome in run.schema.json is terminal.
  const terminalTime = document.promotion
    ? Date.parse(document.promotion.promoted_at)
    : document.outcome !== null && document.outcome_transitions.length > 0
      ? document.outcome_transitions.reduce((latest, entry) => Math.max(latest, Date.parse(entry.at)), -Infinity)
      : null
  // The writer compares the last stored attribution on retry. Its physical
  // order must agree with the chain, even if a sorted copy would verify.
  const escapeEnd = document.outcome_transitions.reduce(
    (end, entry) => Math.min(end, Date.parse(entry.at)), terminalTime ?? Infinity,
  )
  let previousEscape = -Infinity
  for (const [index, entry] of (document.escaped_defects ?? []).entries()) {
    const at = Date.parse(entry.at)
    if (entry.seq !== index || at <= previousEscape || at < Date.parse(startedAt) || at > escapeEnd) {
      errors.push(`$run.escaped_defects[${index}]: attribution must follow chain order and increase strictly within the run lifetime`)
    }
    previousEscape = at
  }
  for (const [index, split] of (document.splits ?? []).entries()) {
    const splitTime = Date.parse(split.split_at)
    const inStage = transitions.some((transition, transitionIndex) =>
      transition.stage === split.stage && splitTime >= Date.parse(transition.entered_at) &&
      (transitionIndex === transitions.length - 1
        ? terminalTime === null || splitTime <= terminalTime
        : splitTime < Date.parse(transitions[transitionIndex + 1].entered_at))
    )
    if (!inStage) errors.push(`$run.splits[${index}].split_at: must fall within an occurrence of stage ${split.stage}`)
  }
  // Upper bound: a settlement resolves a finding BEFORE the run can be
  // promoted (the readiness gate requires every deferred finding settled
  // first — checkDeferredFindingsSettledBeforePromotion), so once promoted
  // no settlement should postdate that promotion. Every human intervention
  // is bounded the same way: promotion is the last thing an agent does in
  // this run's own span (AGENTS.md's Dev Loop — merge is a separate human
  // decision afterward), so nothing recorded as an intervention DURING the
  // run can postdate it either.
  if (document.promotion && typeof document.promotion === 'object' && typeof document.promotion.promoted_at === 'string') {
    const promotedAt = document.promotion.promoted_at
    for (const [index, intervention] of (document.interventions ?? []).entries()) {
      if (typeof intervention.at === 'string' && isChronologicallyBefore(promotedAt, intervention.at)) {
        errors.push(
          `$run.interventions[${index}].at: ${intervention.at} must not be after promotion.promoted_at ${promotedAt}`
        )
      }
    }
    for (const [index, settlement] of (document.settlements ?? []).entries()) {
      if (typeof settlement.settled_at === 'string' && isChronologicallyBefore(promotedAt, settlement.settled_at)) {
        errors.push(
          `$run.settlements[${index}].settled_at: ${settlement.settled_at} must not be after promotion.promoted_at ${promotedAt}`
        )
      }
    }
    // A split is a scope decision taken while the change is still under
    // review, so it is bounded exactly like an intervention: promotion is
    // the last thing this run's own span contains, and a mechanism split
    // out after the PR went ready was not split out of this run's change.
    for (const [index, split] of (document.splits ?? []).entries()) {
      if (typeof split.split_at === 'string' && isChronologicallyBefore(promotedAt, split.split_at)) {
        errors.push(
          `$run.splits[${index}].split_at: ${split.split_at} must not be after promotion.promoted_at ${promotedAt}`
        )
      }
    }
  }
  // Lower bound, more specific than started_at above: a deferred finding is
  // settled DURING integration (specs/dev-flow-v2.md — settlement narrows a
  // defer to fix/decline/file, which the readiness gate requires before
  // promotion, and the readiness gate is what integration converges
  // toward), so no settlement should predate the run's first arrival there.
  const firstIntegrationEntry = transitions.find((transition) => transition.stage === 'integration')
  if (firstIntegrationEntry && typeof firstIntegrationEntry.entered_at === 'string') {
    const firstIntegrationAt = firstIntegrationEntry.entered_at
    for (const [index, settlement] of (document.settlements ?? []).entries()) {
      if (typeof settlement.settled_at === 'string' && isChronologicallyBefore(settlement.settled_at, firstIntegrationAt)) {
        errors.push(
          `$run.settlements[${index}].settled_at: ${settlement.settled_at} must not be before the first integration transition's entered_at ${firstIntegrationAt}`
        )
      }
    }
  }
}

// checkRunPromotionOutcome — promotion is non-null if and only if outcome
// is "ready-for-review", in both directions: a promoted run that reports a
// different outcome, or a ready-for-review outcome with no promotion
// entry, are both inconsistent documents. Reaching ready-for-review always
// means a PR exists (the readiness gate promotes a draft PR — there is no
// promotion without one), so both of those states additionally require a
// non-null `pr`. `pr` itself can go non-null earlier than either — AGENTS.md's
// Dev Loop opens the draft PR and only then enters the `integration` stage
// (that is what the draft PR's existence kicks off: integration, Codex
// cloud review cycles) — so a non-null `pr`, on its own, always requires
// stage_transitions to already record having reached `integration`; it is
// never legitimate for the PR to exist ahead of the run's own record of
// entering the stage the PR's existence triggers.
function checkRunPromotionOutcome(document, errors) {
  const promoted = document.promotion !== null && document.promotion !== undefined
  const ready = document.outcome === 'ready-for-review'
  if (promoted && !ready) {
    errors.push(`$run.promotion: present but outcome is ${JSON.stringify(document.outcome)}, not "ready-for-review"`)
  }
  if (ready && !promoted) {
    errors.push('$run.promotion: must be non-null when outcome is "ready-for-review"')
  }
  if ((promoted || ready) && (document.pr === null || document.pr === undefined)) {
    errors.push('$run.pr: must be non-null when outcome is "ready-for-review" or promotion is present')
  }
  const hasPr = document.pr !== null && document.pr !== undefined
  const hasIntegrationEntry =
    Array.isArray(document.stage_transitions) && document.stage_transitions.some((transition) => transition.stage === 'integration')
  if (hasPr && !hasIntegrationEntry) {
    errors.push('$run.pr: must be null unless stage_transitions records having reached "integration"')
  }
  const hasAbandonedRulingNote = (document.interventions ?? []).some(
    (entry) => typeof entry?.note === 'string' && entry.note.trimStart().startsWith('abandoned-without-round-evidence '),
  )
  if (hasAbandonedRulingNote && document.outcome !== 'abandoned') {
    errors.push(`$run.interventions: abandoned-without-round-evidence ruling is permitted only when outcome is "abandoned" (got ${JSON.stringify(document.outcome)})`)
  }
}

// Recovery never changes the original terminal state or its success metric.
function checkTakeoverHistory(document, errors) {
  const entries = document.takeover_history ?? []
  if (!Array.isArray(entries) || entries.length === 0 || entries.some((entry) => entry === null || typeof entry !== 'object' || Array.isArray(entry))) return
  const terminal = document.outcome_transitions?.at(-1)
  const start = entries[0]
  if (!['escalated', 'capped'].includes(document.outcome) || !terminal || !document.pr) {
    errors.push('$run.takeover_history: requires an escalated or capped run with a bound PR')
  }
  for (const [index, entry] of entries.entries()) {
    if (entry.kind !== (index === 0 ? 'takeover' : 'promotion') || index > 1) {
      errors.push('$run.takeover_history: expected one takeover followed by at most one promotion')
    }
    if (canonicalJsonForDigest(entry.pr) !== canonicalJsonForDigest(document.pr) || entry.terminal_digest !== terminal?.digest) {
      errors.push('$run.takeover_history: must bind the original terminal outcome digest and same PR')
    }
    for (const field of ['slate', 'session', 'actor', 'reason']) {
      if (typeof entry[field] !== 'string' || entry[field].trim() === '' || entry[field] !== start[field]) {
        errors.push(`$run.takeover_history: ${field} must retain the taking-over orchestrator identity and reason`)
      }
    }
    if (!Number.isFinite(Date.parse(entry.at)) || Date.parse(entry.at) < Date.parse(index === 0 ? terminal?.at : entries[index - 1].at)) {
      errors.push('$run.takeover_history: timestamp must not precede terminal outcome or takeover')
    }
    if (index === 0 ? (entry.head !== undefined || entry.gate_fingerprint !== undefined)
      : (!/^[0-9a-f]{40}$/.test(entry.head ?? '') || typeof entry.gate_fingerprint !== 'string' || entry.gate_fingerprint.trim() === '')) {
      errors.push('$run.takeover_history: only promotion records an exact head and gate fingerprint, both required')
    }
  }
}

// checkRunChainIntegrity — verifies the append-only chain over the three
// chains run.schema.json requires (evidence_registrations[]/pr_bindings[]/
// outcome_transitions[] — round 4 of #663): each entry's own `digest` must
// equal sha256(canonical JSON of {this array's own content fields...,
// prev_digest}), and each entry's `prev_digest` must equal the PRECEDING
// entry's own `digest` (the literal string "genesis" for the first).
// run.schema.json's own per-item shape checks (pattern-match `digest`/
// `prev_digest` as 64-hex/genesis-or-64-hex strings) only prove the FIELDS
// look right, never that their VALUES are actually consistent with the
// content they claim to protect — shepherd round 5, Codex-confirmed (P1),
// reproduced directly: corrupting `pr_bindings[0].digest` to 64 zeroes in
// the valid further-along.json fixture still printed "run record OK" here,
// while retro/assets/dev-flow-stats.mjs's own reconstructAsOf() correctly
// rejected the identical document as a broken chain. Ports the same
// digest verification into the shared validator so any writer relying on
// it, not just the harvester, catches a corrupted chain before ever
// publishing the record — not a shared import from dev-flow-stats.mjs
// (a specific consumer of this schema, not a foundation this
// general-purpose validator should depend on) and not a reuse of this
// file's own canonicalJson (./lib/json-schema-subset.mjs — built for
// schema-validation equality checks, which does not special-case an
// undefined-valued object key or array element the way a content-hash
// canonicalizer must to hash identically whether an optional field is
// absent or present-but-undefined after a lookup); a small, purpose-built
// duplicate of dev-flow-stats.mjs's own canonicalJson/entryDigest instead.
const CHAIN_CONTENT_FIELDS = {
  escaped_defects: ['introducing_pr', 'missed_stage', 'finder', 'class', 'at'],
  evidence_registrations: ['id', 'author_actor_id', 'login', 'payload_digest', 'marker', 'registered_at'],
  pr_bindings: ['number', 'url', 'bound_at'],
  outcome_transitions: ['outcome', 'at'],
  takeover_history: ['kind', 'slate', 'session', 'actor', 'reason', 'pr', 'terminal_digest', 'at', 'head', 'gate_fingerprint'],
  directives: [...DIRECTIVE_CONTENT_FIELDS],
}

function canonicalJsonForDigest(value) {
  if (value === undefined) return undefined
  if (value === null || typeof value !== 'object') return JSON.stringify(value)
  if (Array.isArray(value)) {
    return `[${value.map((v) => (v === undefined ? 'null' : canonicalJsonForDigest(v))).join(',')}]`
  }
  const keys = Object.keys(value)
    .filter((k) => value[k] !== undefined)
    .sort()
  return `{${keys.map((k) => `${JSON.stringify(k)}:${canonicalJsonForDigest(value[k])}`).join(',')}}`
}

function entryDigestForCheck(contentFields, prevDigest) {
  const text = canonicalJsonForDigest({ ...contentFields, prev_digest: prevDigest })
  return createHash('sha256').update(text, 'utf8').digest('hex')
}

// checkPlanRevisionChain — plan recomputation appends one complete immutable
// plan snapshot. This mirrors run.json's
// chain convention: serialized zero-based contiguous seq, genesis first, and
// each digest authenticating the entry's content plus prev_digest.
function checkPlanRevisionChain(document, errors) {
  const entries = document.revisions
  if (!Array.isArray(entries)) return null
  if (
    !entries.every(
      (entry) =>
        entry &&
        typeof entry === 'object' &&
        typeof entry.seq === 'number' &&
        typeof entry.digest === 'string' &&
        entry.plan &&
        typeof entry.plan === 'object' &&
        typeof entry.prev_digest === 'string' &&
        typeof entry.at === 'string' &&
        typeof entry.reason === 'string'
    )
  ) {
    return null
  }

  const revisions = entries

  let prevDigest = 'genesis'
  let previousTime = null
  for (let index = 0; index < revisions.length; index += 1) {
    const entry = revisions[index]
    if (entry.seq !== index) {
      errors.push(`$plan.revisions: expected seq ${index}, got ${entry.seq} — chain not contiguous from 0`)
      return null
    }
    if (entry.prev_digest !== prevDigest) {
      errors.push(
        `$plan.revisions[${entry.seq}].prev_digest: ${JSON.stringify(entry.prev_digest)} does not match the preceding entry's own digest (${JSON.stringify(prevDigest)}) — chain broken`
      )
      return null
    }
    const expected = entryDigestForCheck(
      { seq: entry.seq, plan: entry.plan, at: entry.at, reason: entry.reason },
      prevDigest,
    )
    if (entry.digest !== expected) {
      errors.push(`$plan.revisions[${entry.seq}].digest: does not match its own content — tampered`)
      return null
    }
    const entryTime = Date.parse(entry.at)
    if (!Number.isFinite(entryTime)) {
      errors.push(`$plan.revisions[${entry.seq}].at: must parse as a finite instant`)
    } else if (previousTime !== null && entryTime < previousTime) {
      errors.push(`$plan.revisions[${entry.seq}].at: must not precede revision ${entry.seq - 1}`)
    }
    if (Number.isFinite(entryTime)) previousTime = entryTime
    prevDigest = entry.digest
  }
  return revisions
}

function duplicates(values) {
  const seen = new Set()
  return [...new Set(values.filter((value) => (seen.has(value) ? true : (seen.add(value), false))))]
}

// One predecessor relation: file merge ordering and issue prerequisites.
function planPredecessors(plan) {
  const predecessors = new Map((plan.issues ?? []).map((issue) => [issue.number, new Set(issue.blocked_by ?? [])]))
  for (const overlap of plan.overlaps ?? []) {
    const edge = overlap.merge_dependency
    if (edge) predecessors.get(edge.after)?.add(edge.before)
  }
  return predecessors
}

// checkPlanCoherence — the schema closes each record; these checks close the
// relationships between them so a structurally valid file is also a usable
// dispatch plan rather than several disagreeing lists.
function checkPlanCoherence(document, errors, previousPlan) {
  const issues = Array.isArray(document.issues) ? document.issues : []
  const overlaps = Array.isArray(document.overlaps) ? document.overlaps : []
  // A plan without waves dispatches from the ready set (blocked_by and
  // candidate_files); one with waves keeps the wave rules below.
  const waved = Array.isArray(document.waves)
  const waves = waved ? document.waves : []
  const lanes = Array.isArray(document.lanes) ? document.lanes : []

  for (const number of duplicates(issues.map((issue) => issue.number))) {
    errors.push(`$plan.issues: duplicate issue number ${number}`)
  }
  const issueByNumber = new Map(issues.map((issue) => [issue.number, issue]))
  const predecessorByIssue = planPredecessors(document)
  for (const [index, issue] of issues.entries()) {
    for (const path of duplicates(issue.candidate_files || [])) {
      errors.push(`$plan.issues[${index}].candidate_files: duplicate path ${JSON.stringify(path)}`)
    }
    for (const blocker of duplicates(issue.blocked_by || [])) {
      errors.push(`$plan.issues[${index}].blocked_by: duplicate issue ${blocker}`)
    }
    for (const blocker of issue.blocked_by || []) {
      if (!issueByNumber.has(blocker)) {
        errors.push(`$plan.issues[${index}].blocked_by: unknown issue ${blocker}`)
      } else if (blocker === issue.number) {
        errors.push(`$plan.issues[${index}].blocked_by: issue cannot block itself`)
      }
    }
  }

  const retained = document.retained_lanes ?? []
  const retainedIssues = new Set()
  const retainedNames = new Set(lanes.map((lane) => lane.lane))
  const retainedRuns = new Set(lanes.map((lane) => lane.run_id))
  const retainedBranches = new Set(lanes.map((lane) => lane.branch))
  for (const entry of retained) {
    const lane = entry.lane
    if (issueByNumber.get(lane.issue)?.verdict !== 'handed-off') errors.push('$plan.retained_lanes: retained lane requires a handed-off issue')
    if (!Number.isInteger(issueByNumber.get(lane.issue)?.pr)) errors.push('$plan.retained_lanes: retained lane requires a delivery PR')
    if (retainedIssues.has(lane.issue) || lanes.some((item) => item.issue === lane.issue)) errors.push('$plan.retained_lanes: duplicate issue')
    if (retainedNames.has(lane.lane) || retainedRuns.has(lane.run_id) || retainedBranches.has(lane.branch)) errors.push('$plan.retained_lanes: duplicate lane, run or branch')
    retainedIssues.add(lane.issue)
    retainedNames.add(lane.lane)
    retainedRuns.add(lane.run_id)
    retainedBranches.add(lane.branch)
    checkBreadthCeilings(entry.policy?.breadth, '$plan.retained_lanes.policy.breadth', errors)
  }

  const expectedIssues = issues.filter((issue) => !['done', 'handed-off'].includes(issue.verdict)).map((issue) => issue.number)
  const waveNumbers = waves.map((wave) => wave.number)
  for (const number of duplicates(waveNumbers)) errors.push(`$plan.waves: duplicate wave number ${number}`)
  const sortedWaveNumbers = [...new Set(waveNumbers)].sort((a, b) => a - b)
  sortedWaveNumbers.forEach((number, index) => {
    if (number !== index + 1) errors.push(`$plan.waves: expected contiguous wave ${index + 1}, got ${number}`)
  })
  const waveByIssue = new Map()
  for (const [index, wave] of waves.entries()) {
    for (const issueNumber of duplicates(wave.issues || [])) {
      errors.push(`$plan.waves[${index}].issues: duplicate issue ${issueNumber}`)
    }
    for (const issueNumber of wave.issues || []) {
      const issue = issueByNumber.get(issueNumber)
      if (!issue) errors.push(`$plan.waves[${index}].issues: unknown issue ${issueNumber}`)
      else if (issue.verdict === 'done') errors.push(`$plan.waves[${index}].issues: done issue ${issueNumber} must not be dispatched`)
      if (waveByIssue.has(issueNumber)) errors.push(`$plan.waves: issue ${issueNumber} appears in more than one wave`)
      waveByIssue.set(issueNumber, wave.number)
    }
  }
  for (const issueNumber of waved ? expectedIssues : []) {
    if (!waveByIssue.has(issueNumber)) errors.push(`$plan.waves: dispatchable issue ${issueNumber} is not assigned to a wave`)
  }
  for (const [index, lane] of [...lanes, ...retained.map((entry) => entry.lane)].entries()) {
    const field = index < lanes.length ? `lanes[${index}]` : `retained_lanes[${index - lanes.length}].lane`
    if (waved && lane.wave === undefined) errors.push(`$plan.${field}.wave: required when the plan declares waves`)
    if (!waved && lane.wave !== undefined) errors.push(`$plan.${field}.wave: the plan declares no waves`)
  }

  // Batches: each (repository, branch) once; members are known issues of the
  // batch's repository, and an issue belongs to at most one open (filling or
  // sealed) batch. Landed and retired batches are history.
  const batches = Array.isArray(document.batches) ? document.batches : []
  const batchKey = (repo, branch) => `${repo ?? ''}:${branch}`
  const batchByKey = new Map()
  const openBatchByIssue = new Map()
  for (const [index, batch] of batches.entries()) {
    const repo = itemRepository(document, batch)
    const key = batchKey(repo, batch.branch)
    if (batchByKey.has(key)) errors.push(`$plan.batches[${index}].branch: duplicate batch ${JSON.stringify(batch.branch)}`)
    batchByKey.set(key, batch)
    for (const number of duplicates(batch.issues || [])) errors.push(`$plan.batches[${index}].issues: duplicate issue ${number}`)
    for (const number of new Set(batch.issues || [])) {
      const member = issueKey(document, number, batch.repo)
      if (!issueByNumber.has(member)) errors.push(`$plan.batches[${index}].issues: unknown issue ${number} in the batch's repository`)
      if (!['filling', 'sealed'].includes(batch.state)) continue
      const other = openBatchByIssue.get(member)
      if (other !== undefined) errors.push(`$plan.batches[${index}].issues: issue ${number} is already in open batch ${JSON.stringify(other)}`)
      else openBatchByIssue.set(member, batch.branch)
    }
  }
  // A lane's base is the default branch or a batch the plan declares. A lane
  // branch is never a batch branch. An active lane (live, or retained holding
  // a Working slot) of an open batch's member starts from that batch; a filling
  // batch accepts new issues, a sealed one only fixes for its members, and
  // landed or retired ones nothing. An idle retained lane keeps the base it
  // recorded.
  const laneRecords = [
    ...lanes.map((lane, index) => ({ lane, field: `lanes[${index}]`, active: 'live' })),
    ...retained.map((entry, index) => ({ lane: entry.lane, field: `retained_lanes[${index}].lane`, active: entry.state === 'working' ? 'working' : null })),
  ]
  for (const { lane, field, active } of laneRecords) {
    const repo = itemRepository(document, lane)
    if (batchByKey.has(batchKey(repo, lane.branch))) {
      errors.push(`$plan.${field}.branch: ${JSON.stringify(lane.branch)} is a batch branch, not a lane branch`)
    }
    const memberOf = openBatchByIssue.get(lane.issue)
    if (active && memberOf !== undefined && (lane.base?.kind !== 'batch' || lane.base.branch !== memberOf)) {
      errors.push(`$plan.${field}.base: issue ${lane.issue} is a member of batch ${JSON.stringify(memberOf)} and must start from it`)
    }
    if (lane.base?.kind !== 'batch') continue
    const batch = batchByKey.get(batchKey(repo, lane.base.branch))
    if (!batch) {
      errors.push(`$plan.${field}.base: batch ${JSON.stringify(lane.base.branch)} is not declared in the lane's repository`)
      continue
    }
    if (!active) continue
    if (!['filling', 'sealed'].includes(batch.state)) {
      errors.push(`$plan.${field}.base: ${active} lane cannot start from ${batch.state} batch ${JSON.stringify(lane.base.branch)}`)
    } else if (batch.state === 'sealed' && !(batch.issues || []).some((number) => issueKey(document, number, batch.repo) === lane.issue)) {
      errors.push(`$plan.${field}.base: sealed batch ${JSON.stringify(lane.base.branch)} accepts no new issues; issue ${lane.issue} is not a member`)
    }
  }

  // In a plan without waves a lane is recorded at dispatch: each blocked_by
  // prerequisite of its issue is `done` (any closed issue); a handed-off prerequisite
  // with an unmerged PR is not enough. An overlap's merge dependency may be
  // recorded for a lane that is not yet provisioned, so `plan-revise.mjs
  // ready` applies it before provisioning instead. The plan schema's batch
  // shape (#2392) keeps its one exception, dormant while writers refuse batch
  // bases (#2275): a prerequisite in the lane's own open base batch, or in a
  // sealed batch while that base is filling.
  if (!waved) for (const [index, lane] of lanes.entries()) {
    const base = lane.base?.kind === 'batch' ? batchByKey.get(batchKey(itemRepository(document, lane), lane.base.branch)) : undefined
    for (const blocker of issueByNumber.get(lane.issue)?.blocked_by || []) {
      if (issueByNumber.get(blocker)?.verdict === 'done') continue
      const holder = batches.find((batch) => ['filling', 'sealed'].includes(batch.state) &&
        (batch.issues || []).some((number) => issueKey(document, number, batch.repo) === blocker))
      if (base && holder && (holder === base || (holder.state === 'sealed' && base.state === 'filling'))) continue
      errors.push(`$plan.lanes[${index}]: issue ${lane.issue} has a lane while its prerequisite ${blocker} is not done`)
    }
  }

  // An open (filling or sealed) batch branch coexists as a Git ref with the
  // lane branches and other open batch branches of its repository, so neither
  // name may be a path prefix of the other (batch/a and batch/a/b). Pairs with
  // no open batch, and so every plan without batches, are not checked.
  const refs = [
    ...batches.filter((batch) => ['filling', 'sealed'].includes(batch.state)).map((batch) => ({ item: batch, open: true })),
    ...laneRecords.map((record) => ({ item: record.lane, open: false })),
  ].filter(({ item }) => typeof item.branch === 'string')
    .map(({ item, open }) => ({ repo: itemRepository(document, item) ?? '', branch: item.branch, open }))
  for (const ref of refs) for (const other of refs) {
    if ((ref.open || other.open) && ref.repo === other.repo && other.branch.startsWith(`${ref.branch}/`)) {
      errors.push(`$plan: branch ${JSON.stringify(other.branch)} cannot coexist with branch ${JSON.stringify(ref.branch)} as a Git ref`)
    }
  }

  // Preference order may advance on handoff; code dependencies still need
  // merges. Unreleased future waves retain their existing planning semantics.
  for (const wave of waves.filter((entry) => entry.released === true)) {
    for (const earlier of waves.filter((entry) => entry.number < wave.number)) {
      if (earlier.number !== 1 && earlier.released !== true) {
        errors.push(`$plan.waves: released wave ${wave.number} skips unreleased wave ${earlier.number}`)
      }
      for (const number of earlier.issues || []) {
        const issue = issueByNumber.get(number)
        const pr = issue?.pr ?? document.merge_queue?.find((entry) => entry.issue === number)?.pr
        if (issue?.verdict !== 'done' && !(issue?.verdict === 'handed-off' && Number.isInteger(pr) && pr > 0)) {
          errors.push(`$plan.waves: released wave ${wave.number} requires predecessor ${number} done or handed-off with a bound PR`)
        }
      }
    }
    for (const number of wave.issues || []) for (const blocker of predecessorByIssue.get(number) || []) {
      if (issueByNumber.get(blocker)?.verdict !== 'done') {
        errors.push(`$plan.waves: released wave ${wave.number} requires merge prerequisite ${blocker} of issue ${number} done`)
      }
    }
  }

  const laneNames = lanes.map((lane) => lane.lane)
  if (document.lane_profiles !== undefined) {
    const profiles = document.lane_profiles
    const profileNames = profiles.map((entry) => entry.lane)
    for (const name of duplicates(profileNames)) errors.push(`$plan.lane_profiles: duplicate lane ${JSON.stringify(name)}`)
    for (const name of profileNames) {
      if (!laneNames.includes(name)) errors.push(`$plan.lane_profiles: unknown lane ${JSON.stringify(name)}`)
    }
    for (const name of laneNames) {
      if (!profileNames.includes(name)) errors.push(`$plan.lane_profiles: missing profile for lane ${JSON.stringify(name)}`)
    }
  }
  const laneBranches = lanes.map((lane) => lane.branch)
  const laneRuns = lanes.map((lane) => lane.run_id)
  for (const name of duplicates(laneNames)) errors.push(`$plan.lanes: duplicate lane ${JSON.stringify(name)}`)
  for (const branch of duplicates(laneBranches)) errors.push(`$plan.lanes: duplicate branch ${JSON.stringify(branch)}`)
  for (const runId of duplicates(laneRuns)) errors.push(`$plan.lanes: duplicate run_id ${JSON.stringify(runId)}`)
  const laneByIssue = new Map()
  for (const [index, lane] of lanes.entries()) {
    const issue = issueByNumber.get(lane.issue)
    if (!issue) errors.push(`$plan.lanes[${index}].issue: unknown issue ${lane.issue}`)
    else if (['done', 'handed-off'].includes(issue.verdict)) errors.push(`$plan.lanes[${index}].issue: ${issue.verdict} issue ${lane.issue} must not have a lane`)
    if (laneByIssue.has(lane.issue)) errors.push(`$plan.lanes: issue ${lane.issue} has more than one lane`)
    laneByIssue.set(lane.issue, lane)
    const plannedWave = waveByIssue.get(lane.issue)
    if (plannedWave !== undefined && lane.wave !== undefined && lane.wave !== plannedWave) {
      errors.push(`$plan.lanes[${index}].wave: ${lane.wave} does not match issue ${lane.issue}'s wave ${plannedWave}`)
    }
  }
  // A plan without waves records a lane only at dispatch, so a waiting issue
  // has none; a waved plan assigns every dispatchable issue a lane up front.
  for (const issueNumber of waved ? expectedIssues : []) {
    if (!laneByIssue.has(issueNumber)) errors.push(`$plan.lanes: dispatchable issue ${issueNumber} has no lane assignment`)
  }
  for (const [index, lane] of lanes.entries()) {
    for (const path of duplicates((lane.expansions || []).map((entry) => entry.path))) {
      errors.push(`$plan.lanes[${index}].expansions: duplicate path ${JSON.stringify(path)}`)
    }
  }

  checkBreadthCeilings(document.policy?.breadth, "$plan.policy.breadth", errors)
  const limits = [...sourcedLimits(document.policy).values()]
  if (limits.length) {
    if (limits.length !== SESSION_LIMITS.length) errors.push('$plan.policy: incomplete or duplicate sourced limits')
    const prefix = 'intake recorded = '
    const marker = document.policy.operator_pins.find(pin => pin.startsWith(prefix))
    let named = false
    if (marker) {
      try {
        const { breadth, run } = JSON.parse(marker.slice(prefix.length))
        named = breadth !== undefined || run !== undefined
      } catch { errors.push('$plan.policy: invalid intake marker') }
    }
    const profiles = [...(document.lane_profiles ?? []), ...retained.map(({ lane, policy }) => ({ lane: lane.lane, policy }))]
    for (const [id, field] of SESSION_LIMITS) {
      const expected = document.policy.breadth[field]
      const pin = limits.find((entry) => entry.id === id)
      if (!pin || !['operator', 'profile'].includes(pin.source) || !Number.isSafeInteger(pin.default) || pin.answer !== expected ||
          (pin.source === 'profile' && pin.default !== expected)) errors.push(`$plan.policy: ${field} ${expected} has invalid intake pin ${pin?.answer}`)
      if (id === 'agent-runs' && pin?.source === 'profile' && !named) continue
      for (const { lane, policy } of profiles) {
        const actual = policy.breadth[field]
        if (actual !== expected) errors.push(`$plan: lane ${lane} has ${field} ${actual}, slate requires ${expected}`)
      }
    }
  }
  for (const profile of document.lane_profiles || []) {
    checkBreadthCeilings(profile.policy?.breadth, "$plan.lane_profiles.policy.breadth", errors)
  }
  const policyCap = document.policy?.breadth?.max_parallel_agents
  const agentRunCap = document.policy?.breadth?.max_agent_runs
  const dispatcher = document.dispatcher
  if (dispatcher && typeof policyCap === 'number') {
    if (dispatcher.kind === 'interactive') {
      if (dispatcher.foreman_max_parallel !== null) {
        errors.push('$plan.dispatcher.foreman_max_parallel: must be null for the interactive dispatcher')
      }
      if (dispatcher.parallel_cap !== policyCap) {
        errors.push(`$plan.dispatcher.parallel_cap: interactive dispatcher must use policy max_parallel_agents ${policyCap}`)
      }
    } else if (dispatcher.kind === 'foreman') {
      if (typeof dispatcher.foreman_max_parallel !== 'number') {
        errors.push('$plan.dispatcher.foreman_max_parallel: required for the Foreman dispatcher')
      } else {
        const expected = Math.min(policyCap, dispatcher.foreman_max_parallel)
        if (dispatcher.parallel_cap !== expected) {
          errors.push(`$plan.dispatcher.parallel_cap: Foreman dispatcher must use min(policy, Foreman) = ${expected}`)
        }
      }
    }
    for (const wave of waves) {
      if ((wave.issues || []).length > dispatcher.parallel_cap) {
        errors.push(`$plan.waves: wave ${wave.number} has ${(wave.issues || []).length} issues, exceeding dispatcher cap ${dispatcher.parallel_cap}`)
      }
    }
  }
  // With sourced limits the monitor enforces agent runs per issue at reservation.
  if (!limits.length && typeof agentRunCap === 'number' && lanes.length > agentRunCap) {
    errors.push(`$plan.lanes: active lane count ${lanes.length} exceeds policy max_agent_runs ${agentRunCap}`)
  }
  for (const issue of issues) {
    const issueWave = waveByIssue.get(issue.number)
    for (const blocker of issue.blocked_by || []) {
      const blockerIssue = issueByNumber.get(blocker)
      const blockerWave = waveByIssue.get(blocker)
      if (issueWave !== undefined && blockerIssue?.verdict !== 'done' && (blockerWave === undefined || blockerWave >= issueWave)) {
        errors.push(`$plan.issues: blocker ${blocker} must be in an earlier wave than issue ${issue.number}`)
      }
    }
  }

  const activeIssues = issues.filter((issue) => issue.verdict !== 'done')
  const expectedOverlaps = new Map()
  for (let left = 0; left < activeIssues.length; left += 1) {
    for (let right = left + 1; right < activeIssues.length; right += 1) {
      const issueA = activeIssues[left]
      const issueB = activeIssues[right]
      if (itemRepository(document, issueA) !== itemRepository(document, issueB)) continue
      const rightPaths = new Set(issueB.candidate_files || [])
      const shared = [...new Set((issueA.candidate_files || []).filter((path) => rightPaths.has(path)))].sort()
      if (shared.length > 0) {
        const pair = [issueA.number, issueB.number].sort((a, b) => String(a).localeCompare(String(b), 'en', { numeric: true }))
        expectedOverlaps.set(pair.join(':'), shared)
      }
    }
  }
  const seenOverlapPairs = new Set()
  for (const [index, overlap] of overlaps.entries()) {
    const pair = [overlap.issue_a, overlap.issue_b].sort((a, b) => String(a).localeCompare(String(b), 'en', { numeric: true }))
    const key = pair.join(':')
    if (pair[0] !== overlap.issue_a || overlap.issue_a === overlap.issue_b) errors.push(`$plan.overlaps[${index}]: issue_a must be less than issue_b`)
    if (seenOverlapPairs.has(key)) errors.push(`$plan.overlaps: duplicate issue pair ${key}`)
    seenOverlapPairs.add(key)
    const expectedPaths = expectedOverlaps.get(key)
    const actualPaths = [...new Set(overlap.paths || [])].sort()
    if (!pair.every((number) => issueByNumber.has(number) && issueByNumber.get(number).verdict !== 'done')) {
      errors.push(`$plan.overlaps[${index}]: pair ${key} must name live issues`)
    }
    if ((expectedPaths ?? []).some((path) => !actualPaths.includes(path))) {
      errors.push(`$plan.overlaps[${index}].paths: must include the pair's complete candidate-file intersection`)
    }
    const pairLanes = pair.map((number) => lanes.find((lane) => lane.issue === number))
    for (const path of actualPaths.filter((entry) => !(expectedPaths ?? []).includes(entry))) {
      const covered = (lane) => [...(lane.fence || []).map((entry) => typeof entry === 'string' ? entry : entry.path), ...(lane.expansions || []).map((entry) => entry.path)]
        .some((pattern) => pattern && !pattern.includes('\\') && !(/\[[^/]*[*?]/.test(pattern)) && pathMatches(path, pattern))
      const prior = previousPlan?.overlaps?.find((entry) => entry.issue_a === overlap.issue_a && entry.issue_b === overlap.issue_b && entry.paths.includes(path) && entry.resolution === overlap.resolution && entry.merge_dependency.before === overlap.merge_dependency.before && entry.merge_dependency.after === overlap.merge_dependency.after)
      const missingLane = pairLanes.some((lane) => !lane)
      const validMissing = pairLanes.every((lane, i) => lane || issueByNumber.get(pair[i])?.verdict === 'handed-off')
      if (/[*?\\]/.test(path) || !validMissing || (missingLane ? !prior : !pairLanes.some(covered))) {
        errors.push(`$plan.overlaps[${index}].paths: ${path} must be covered by a lane or carried from a prior decision`)
      }
    }
    const dependency = overlap.merge_dependency
    if (dependency && !pair.includes(dependency.before)) {
      errors.push(`$plan.overlaps[${index}].merge_dependency.before: must name one issue in pair ${key}`)
    }
    if (dependency && !pair.includes(dependency.after)) {
      errors.push(`$plan.overlaps[${index}].merge_dependency.after: must name one issue in pair ${key}`)
    }
    if (dependency && dependency.before === dependency.after) {
      errors.push(`$plan.overlaps[${index}].merge_dependency: before and after must differ`)
    }
    if (dependency && (overlap.resolution === 'serialize' || overlap.resolution === 'split')) {
      const beforeWave = waveByIssue.get(dependency.before)
      const afterWave = waveByIssue.get(dependency.after)
      if (afterWave !== undefined && issueByNumber.get(dependency.before)?.verdict !== 'done' && (beforeWave === undefined || beforeWave >= afterWave)) {
        errors.push(`$plan.overlaps[${index}].merge_dependency: must use increasing waves`)
      }
    }
  }
  for (const key of expectedOverlaps.keys()) {
    if (!seenOverlapPairs.has(key)) errors.push(`$plan.overlaps: missing candidate-file overlap pair ${key}`)
  }

  const queue = Array.isArray(document.merge_queue) ? document.merge_queue : []
  for (const number of duplicates(queue.map((entry) => entry.issue))) {
    errors.push(`$plan.merge_queue: duplicate issue ${number}`)
  }
  for (const pr of duplicates(queue.map((entry) => (itemRepository(document, entry) === undefined ? entry.pr : `${itemRepository(document, entry)}#${entry.pr}`)))) {
    errors.push(`$plan.merge_queue: duplicate PR ${pr}`)
  }
  const queuePosition = new Map()
  queue.forEach((entry, index) => { if (!queuePosition.has(entry.issue)) queuePosition.set(entry.issue, index) })
  for (const [index, entry] of queue.entries()) {
    if (issueByNumber.get(entry.issue)?.verdict !== 'handed-off') {
      errors.push(`$plan.merge_queue[${index}].issue: issue ${entry.issue} must be a handed-off slate issue`)
    }
    const binding = issueByNumber.get(entry.issue)?.pr
    if (binding !== undefined && binding !== entry.pr) errors.push(`$plan.merge_queue[${index}].pr: must match issue PR binding`)
  }
  for (const issue of issues.filter((entry) => entry.verdict === 'handed-off' && !queuePosition.has(entry.number))) {
    const waiting = [...predecessorByIssue.get(issue.number)].some((before) =>
      issueByNumber.get(before)?.verdict !== 'done' && !queuePosition.has(before))
    if (!waiting) errors.push(`$plan.issues: handed-off issue ${issue.number} must be queued unless waiting for a live unqueued predecessor`)
    if (issue.pr === undefined) errors.push(`$plan.issues: waiting handed-off issue ${issue.number} requires a PR binding`)
  }
  const handoffBindings = issues.filter((issue) => issue.verdict === 'handed-off')
    .map((issue) => { const pr = issue.pr ?? queue.find((entry) => entry.issue === issue.number)?.pr; return pr === undefined ? undefined : (itemRepository(document, issue) === undefined ? pr : `${itemRepository(document, issue)}#${pr}`) }).filter((pr) => pr !== undefined)
  for (const pr of duplicates(handoffBindings)) {
    if (!duplicates(queue.map((entry) => (itemRepository(document, entry) === undefined ? entry.pr : `${itemRepository(document, entry)}#${entry.pr}`))).includes(pr)) errors.push(`$plan.issues: duplicate handoff PR ${pr}`)
  }
  for (const [after, predecessors] of predecessorByIssue) for (const before of predecessors) {
    if (queuePosition.has(after) && issueByNumber.get(before)?.verdict !== 'done' && !queuePosition.has(before)) {
      errors.push(`$plan.merge_queue: queued issue ${after} has live unqueued predecessor ${before}`)
    }
    if (queuePosition.has(before) && queuePosition.has(after) && queuePosition.get(before) >= queuePosition.get(after)) {
      errors.push(`$plan.merge_queue: merge dependency requires issue ${before} before ${after}`)
    }
  }

  const mergeSuccessors = new Map(issues.map((issue) => [issue.number, []]))
  const mergeInDegree = new Map(issues.map((issue) => [issue.number, 0]))
  for (const [after, predecessors] of predecessorByIssue) for (const before of predecessors) {
    if (!mergeSuccessors.has(before) || issueByNumber.get(before)?.verdict === 'done' || issueByNumber.get(after)?.verdict === 'done') continue
    mergeSuccessors.get(before).push(after)
    mergeInDegree.set(after, mergeInDegree.get(after) + 1)
  }
  const mergeReady = [...mergeInDegree].filter(([, degree]) => degree === 0).map(([issue]) => issue)
  let mergeVisited = 0
  while (mergeReady.length > 0) {
    const issue = mergeReady.pop()
    mergeVisited += 1
    for (const successor of mergeSuccessors.get(issue) || []) {
      const degree = mergeInDegree.get(successor) - 1
      mergeInDegree.set(successor, degree)
      if (degree === 0) mergeReady.push(successor)
    }
  }
  if (mergeVisited !== mergeInDegree.size) {
    errors.push('$plan.overlaps: merge-dependency graph must be acyclic')
  }

  // A wave-less plan has every live lane, and every retained lane holding a
  // Working slot, of a repository in flight together.
  const fenceOwners = waved ? lanes : [...lanes, ...retained.filter((entry) => entry.state === 'working').map((entry) => entry.lane)]
  const effectiveFenceByLane = new Map(
    fenceOwners.map((lane) => [
      lane.lane,
      [
        ...(lane.fence || []).map((item) => (typeof item === 'string' ? item : item?.path)).filter(Boolean),
        ...(lane.expansions || []).map((entry) => entry.path).filter(Boolean),
      ],
    ]),
  )
  // Waved plans own literal fence paths per wave.
  const literalFenceOwnersByWave = new Map()
  for (const lane of fenceOwners) {
    const scope = waved ? lane.wave : 'live'
    const literalFenceOwner = literalFenceOwnersByWave.get(`${itemRepository(document, lane) ?? ""}:${scope}`) || new Map()
    literalFenceOwnersByWave.set(`${itemRepository(document, lane) ?? ""}:${scope}`, literalFenceOwner)
    for (const path of effectiveFenceByLane.get(lane.lane) || []) {
      const owner = literalFenceOwner.get(path)
      if (owner) {
        errors.push(`$plan.lanes: byte-identical effective-fence path ${JSON.stringify(path)} must not belong to lanes ${JSON.stringify(owner)} and ${JSON.stringify(lane.lane)} ${waved ? `in wave ${lane.wave}` : 'among live and Working lanes'}`)
      } else {
        literalFenceOwner.set(path, lane.lane)
      }
    }
  }
}

function checkDispatchPlan(document, errors) {
  const wireRevisions = checkPlanRevisionChain(document, errors)
  if (!wireRevisions) return
  const revisions = []
  let conductor
  for (const revision of wireRevisions) {
    const plan = revision.plan
    try {
      const qualified = [...(plan.issues ?? []), ...(plan.lanes ?? []), ...(plan.overlaps ?? []), ...(plan.merge_queue ?? []), ...(plan.batches ?? [])].some((item) => item.repo !== undefined) ||
        (plan.waves ?? []).some((wave) => wave.issues.some((id) => typeof id === 'string'))
      if (qualified && plan.repo === undefined) throw new Error('repository-qualified plan requires conductor repo')
      if (plan.repo !== undefined) {
        repository(plan.repo)
        for (const issue of plan.issues ?? []) {
          const expected = `https://github.com/${itemRepository(plan, issue)}/issues/${issue.number}`
          if (issue.url.toLowerCase().replace(/\/$/, '') !== expected) throw new Error(`issue URL must match repository and number: ${expected}`)
        }
      }
      if (conductor !== undefined && plan.repo?.toLowerCase() !== conductor) throw new Error('conductor repo must remain immutable')
      if (conductor === undefined && plan.repo !== undefined) {
        conductor = repository(plan.repo)
        for (const prior of wireRevisions.slice(0, revision.seq)) for (const issue of prior.plan.issues ?? []) {
          if (issue.url.toLowerCase().replace(/\/$/, '') !== `https://github.com/${conductor}/issues/${issue.number}`) {
            throw new Error('binding conductor repo must preserve every legacy issue identity')
          }
        }
      }
      const baseRepos = new Set()
      for (const entry of plan.repository_bases ?? []) {
        const repo = repository(entry.repo)
        if (baseRepos.has(repo)) throw new Error('duplicate repository_bases repository')
        baseRepos.add(repo)
        if (!plan.repo || repo === repository(plan.repo) ||
            !plan.issues.some((issue) => itemRepository(plan, issue) === repo)) {
          throw new Error('repository_bases must name a foreign repository in the plan')
        }
      }
      for (const issue of plan.issues ?? []) {
        const repo = itemRepository(plan, issue)
        if (plan.repo !== undefined && repo !== repository(plan.repo) && !baseRepos.has(repo)) {
          throw new Error('foreign repository with issues requires a repository_bases entry')
        }
      }
      for (const lane of plan.lanes ?? []) {
        const recorded = plan.repository_bases?.find((entry) => repository(entry.repo) === itemRepository(plan, lane))?.base_sha
        if (recorded !== undefined && lane.base_sha !== recorded) {
          throw new Error('foreign lane base_sha must match repository_bases')
        }
        if (itemRepository(plan, lane) === (plan.repo === undefined ? undefined : repository(plan.repo)) &&
            lane.base_sha !== undefined && lane.base_sha !== plan.base_sha) {
          throw new Error('conductor lane base_sha must match plan base_sha')
        }
      }
      // Batch identities normalize here so a malformed one is reported, not thrown.
      for (const batch of plan.batches ?? []) {
        itemRepository(plan, batch)
        for (const number of batch.issues ?? []) issueKey(plan, number, batch.repo)
      }
      revisions.push({ ...revision, plan: planGraph(plan) })
    } catch (error) {
      errors.push(`$plan.revisions[${revision.seq}].plan: ${error.message}`)
      return
    }
  }
  const runBindings = new Map()
  const pinnedLaneProfiles = new Map()
  const pinnedRetainedProfiles = new Map()
  let laneProfilesRecorded = false
  let wavesRecorded = false
  // Tracks revisions[seq-1].at across the loop below (this whole document is
  // one plan's revision history, so "the preceding revision" is unambiguous)
  // and the first revision's canonical policy/dispatcher, so a newly
  // appended expansion or a later revision's policy/dispatcher can be
  // checked against them without re-deriving state already walked once.
  let previousRevisionTime = null
  let previousPlan = null
  let pinnedPolicyJson = null
  let pinnedDispatcherJson = null
  for (const revision of revisions) {
    const revisionTime = Date.parse(revision.at)
    const revisionErrors = []
    checkPlanCoherence(revision.plan, revisionErrors, previousPlan)
    errors.push(...revisionErrors.map((error) => error.replace('$plan', `$plan.revisions[${revision.seq}].plan`)))
    if (previousPlan && !revision.reason.startsWith('wave-release:')) {
      const done = new Set((revision.plan.issues || []).filter((issue) => issue.verdict === 'done').map((issue) => issue.number))
      const retired = (previousPlan.issues || []).some((issue) => issue.verdict !== 'done' && done.has(issue.number))
      // Release identity is the issue set, with completed issues removed on retirement.
      const sameMembership = (a, b) => a.issues.length === b.issues.length &&
        a.issues.every((number) => b.issues.includes(number))
      const priorWaves = retired
        ? (previousPlan.waves || []).map((wave) => ({ ...wave, issues: wave.issues.filter((number) => !done.has(number)) }))
          .filter((wave) => wave.issues.length)
        : previousPlan.waves || []
      for (const wave of revision.plan.waves || []) {
        const prior = priorWaves.find((entry) => sameMembership(entry, wave))
        if ((wave.released === true) !== (prior?.released === true)) {
          errors.push(`$plan.revisions[${revision.seq}].plan.waves: wave ${wave.number} released may change only with a wave-release: reason`)
        }
      }
      for (const prior of priorWaves) {
        if (prior.released === true && !(revision.plan.waves || []).some((wave) => sameMembership(prior, wave))) {
          errors.push(`$plan.revisions[${revision.seq}].plan.waves: wave ${prior.number} released may change only with a wave-release: reason`)
        }
      }
    }
    // Removing waves would lift an unreleased wave's gate without a
    // wave-release revision, so a plan that has waves keeps them.
    if (Array.isArray(revision.plan.waves)) wavesRecorded = true
    else if (wavesRecorded) {
      errors.push(`$plan.revisions[${revision.seq}].plan.waves: must remain present across revision history once recorded`)
    }
    previousPlan = revision.plan
    const policyJson = canonicalJsonForDigest(revision.plan.policy)
    const dispatcherJson = canonicalJsonForDigest(revision.plan.dispatcher)
    if (pinnedPolicyJson === null) {
      pinnedPolicyJson = policyJson
      pinnedDispatcherJson = dispatcherJson
    } else {
      if (policyJson !== pinnedPolicyJson) {
        errors.push(`$plan.revisions[${revision.seq}].plan.policy: must remain byte-identical to revision 0's policy across revision history`)
      }
      if (dispatcherJson !== pinnedDispatcherJson) {
        errors.push(`$plan.revisions[${revision.seq}].plan.dispatcher: must remain byte-identical to revision 0's dispatcher across revision history`)
      }
    }
    const adoptingLaneProfiles = !laneProfilesRecorded && revision.plan.lane_profiles !== undefined
    if (revision.plan.lane_profiles !== undefined) laneProfilesRecorded = true
    else if (laneProfilesRecorded) {
      errors.push(`$plan.revisions[${revision.seq}].plan.lane_profiles: must remain present across revision history once recorded`)
    }
    const profilesByLane = new Map([...(revision.plan.lane_profiles ?? []).map((entry) => [entry.lane, entry.policy]), ...(revision.plan.retained_lanes ?? []).map((entry) => [entry.lane.lane, entry.policy])])
    for (const lane of revision.plan.lanes || []) {
      if (!profilesByLane.has(lane.lane)) profilesByLane.set(lane.lane, revision.plan.policy)
    }
    for (const lane of [...(revision.plan.lanes || []), ...(revision.plan.retained_lanes ?? []).map((entry) => entry.lane)]) {
      if (!profilesByLane.has(lane.lane)) continue
      const profileJson = canonicalJsonForDigest(profilesByLane.get(lane.lane))
      const retained = (revision.plan.retained_lanes ?? []).some((entry) => entry.lane.lane === lane.lane)
      // A retained delivery keeps its policy when reactivation assigns a new run.
      // Normalized issue identities include the repository. A lane name can
      // be reused after retirement, so pin the delivery rather than its name.
      if (retained) {
        const delivery = canonicalJsonForDigest([lane.lane, lane.issue, lane.branch])
        const pinned = pinnedRetainedProfiles.get(delivery) ?? pinnedLaneProfiles.get(lane.run_id)
        if (pinned !== undefined && pinned !== profileJson) {
          errors.push(`$plan.revisions[${revision.seq}].plan.retained_lanes: profile for lane ${JSON.stringify(lane.lane)} must remain byte-identical across revision history`)
        } else if (pinned === undefined) {
          pinnedRetainedProfiles.set(delivery, profileJson)
        } else {
          pinnedRetainedProfiles.set(delivery, pinned)
        }
      }
      const recordedProfile = pinnedLaneProfiles.get(lane.run_id)
      // Legacy live lanes may adopt explicit profiles once; handoff is not adoption.
      if (adoptingLaneProfiles && (revision.plan.lanes || []).some((entry) => entry.run_id === lane.run_id)) {
        pinnedLaneProfiles.set(lane.run_id, profileJson)
      } else if (recordedProfile !== undefined && profileJson !== recordedProfile) {
        errors.push(`$plan.revisions[${revision.seq}].plan.lane_profiles: profile for run_id ${JSON.stringify(lane.run_id)} must remain byte-identical across revision history`)
      } else if (recordedProfile === undefined) {
        pinnedLaneProfiles.set(lane.run_id, profileJson)
      }
    }
    for (const [laneIndex, lane] of [...(revision.plan.lanes || []), ...(revision.plan.retained_lanes ?? []).map((entry) => entry.lane)].entries()) {
      const lanePath = laneIndex < (revision.plan.lanes || []).length
        ? `lanes[${laneIndex}]` : `retained_lanes[${laneIndex - (revision.plan.lanes || []).length}]`
      if (lane.run_id === '.' || lane.run_id === '..') {
        errors.push(`$plan.revisions[${revision.seq}].plan.${lanePath}.run_id: must not be ${JSON.stringify(lane.run_id)}`)
      }
      const binding = runBindings.get(lane.run_id)
      if (binding && (binding.issue !== lane.issue || binding.branch !== lane.branch)) {
        errors.push(`$plan.revisions[${revision.seq}].plan.${lanePath}.run_id: ${JSON.stringify(lane.run_id)} must remain bound to issue ${binding.issue} and branch ${JSON.stringify(binding.branch)} across revision history`)
      } else if (!binding) {
        runBindings.set(lane.run_id, {
          issue: lane.issue,
          branch: lane.branch,
          fence: lane.fence || [],
          expansions: lane.expansions || [],
          firstTime: revisionTime,
        })
      }
      const stableBinding = binding || runBindings.get(lane.run_id)
      if (binding && canonicalJsonForDigest(lane.fence || []) !== canonicalJsonForDigest(binding.fence)) {
        errors.push(`$plan.revisions[${revision.seq}].plan.${lanePath}.fence: must remain immutable for run_id ${JSON.stringify(lane.run_id)} across revision history`)
      }
      // Captured before the append-only-prefix check below may advance
      // binding.expansions to this revision's list, so it stays "how many
      // of this revision's expansions already existed as of the previous
      // revision" for the newly-appended lower bound further down.
      const priorExpansionsLength = binding ? binding.expansions.length : 0
      if (binding) {
        const expansions = lane.expansions || []
        const prefixIsUnchanged =
          expansions.length >= binding.expansions.length &&
          binding.expansions.every(
            (expansion, index) =>
              canonicalJsonForDigest(expansion) === canonicalJsonForDigest(expansions[index]),
          )
        if (!prefixIsUnchanged) {
          errors.push(`$plan.revisions[${revision.seq}].plan.${lanePath}.expansions: must append to the prior expansion list verbatim for run_id ${JSON.stringify(lane.run_id)}`)
        } else {
          binding.expansions = expansions
        }
      } else if ((lane.expansions || []).length > 0) {
        errors.push(`$plan.revisions[${revision.seq}].plan.${lanePath}.expansions: must be empty in run_id ${JSON.stringify(lane.run_id)}'s first revision`)
      }
      const currentExpansions = lane.expansions || []
      for (const [expansionIndex, expansion] of currentExpansions.entries()) {
        const expansionTime = Date.parse(expansion.at)
        if (!Number.isFinite(expansionTime)) {
          errors.push(`$plan.revisions[${revision.seq}].plan.${lanePath}.expansions[${expansionIndex}].at: must parse as a finite instant`)
          continue
        }
        if (
          Number.isFinite(stableBinding.firstTime) &&
          Number.isFinite(revisionTime) &&
          (expansionTime < stableBinding.firstTime || expansionTime > revisionTime)
        ) {
          errors.push(`$plan.revisions[${revision.seq}].plan.${lanePath}.expansions[${expansionIndex}].at: must fall between the first revision and its containing revision for run_id ${JSON.stringify(lane.run_id)}`)
        }
        // The check above bounds every expansion by the lane's very first
        // revision, which never advances — so a newly appended expansion can
        // still be backdated to just after that first revision, well before
        // the revision (or the previous expansion) it actually follows. Only
        // apply this stricter pair to indices this revision actually added;
        // an unchanged prefix already satisfied it when it was first added.
        if (expansionIndex >= priorExpansionsLength) {
          if (Number.isFinite(previousRevisionTime) && expansionTime < previousRevisionTime) {
            errors.push(`$plan.revisions[${revision.seq}].plan.${lanePath}.expansions[${expansionIndex}].at: newly appended expansion must not precede revision ${revision.seq - 1} for run_id ${JSON.stringify(lane.run_id)}`)
          }
          if (expansionIndex > 0) {
            const priorExpansionTime = Date.parse(currentExpansions[expansionIndex - 1].at)
            if (Number.isFinite(priorExpansionTime) && expansionTime < priorExpansionTime) {
              errors.push(`$plan.revisions[${revision.seq}].plan.${lanePath}.expansions[${expansionIndex}].at: newly appended expansion must not precede the previous expansion for run_id ${JSON.stringify(lane.run_id)}`)
            }
          }
        }
      }
    }
    previousRevisionTime = revisionTime
  }
}

// Returns { evidence_registrations, pr_bindings, outcome_transitions },
// each either the chain's own verified, deduped, seq-ordered entries or
// `null` when that chain had ANY error (missing/wrong-shaped fields, a
// fork, a contiguity gap, or a broken digest) — mirroring
// dev-flow-stats.mjs's own verifyRunRecordChains, whose caller
// (reconstructAsOf) only ever projects flat fields from chains it has
// already confirmed clean. checkRunFlatProjections below reads this
// return value rather than re-deriving trust from a chain this function
// already found broken.
function checkRunChainIntegrity(document, errors) {
  const verified = {}
  for (const [arrayName, contentKeys] of Object.entries(CHAIN_CONTENT_FIELDS)) {
    const rawEntries = document[arrayName]
    verified[arrayName] = null
    if (!Array.isArray(rawEntries)) continue
    // Schema-level checks already require seq/digest/prev_digest and their
    // shape on every entry; skip silently (this function is not
    // responsible for reporting that).
    if (!rawEntries.every((e) => typeof e === 'object' && e !== null && typeof e.seq === 'number' && typeof e.digest === 'string' && typeof e.prev_digest === 'string')) {
      continue
    }
    // A resumed writer's own retry re-appends an entry that already
    // landed — same seq, same content, same prev_digest, same digest —
    // which must collapse to one logical entry before the sequential
    // walk below, exactly as dev-flow-stats.mjs's own
    // normalizeExactDuplicates does; two entries sharing a seq but
    // disagreeing on canonical {content, prev_digest, digest} are a
    // genuine FORK and must fail closed rather than have either one
    // silently picked.
    const bySeq = new Map()
    for (const entry of rawEntries) {
      const list = bySeq.get(entry.seq) || []
      list.push(entry)
      bySeq.set(entry.seq, list)
    }
    let forked = false
    const deduped = []
    for (const [seq, group] of bySeq) {
      const canonicalOf = (e) => {
        const content = Object.fromEntries(contentKeys.map((key) => [key, e[key]]))
        return canonicalJsonForDigest({ content, prev_digest: e.prev_digest, digest: e.digest })
      }
      const firstKey = canonicalOf(group[0])
      if (!group.every((e) => canonicalOf(e) === firstKey)) {
        errors.push(`$run.${arrayName}: two entries at seq ${seq} share a predecessor but carry different content — forked chain`)
        forked = true
        break
      }
      deduped.push(group[0])
    }
    if (forked) continue
    deduped.sort((a, b) => a.seq - b.seq)
    let contiguous = true
    for (let i = 0; i < deduped.length; i++) {
      if (deduped[i].seq !== i) {
        errors.push(`$run.${arrayName}: expected seq ${i}, got ${deduped[i].seq} — chain not contiguous from 0`)
        contiguous = false
        break
      }
    }
    if (!contiguous) continue
    let prevDigest = 'genesis'
    let brokenDigest = false
    for (const entry of deduped) {
      if (entry.prev_digest !== prevDigest) {
        errors.push(
          `$run.${arrayName}[${entry.seq}].prev_digest: ${JSON.stringify(entry.prev_digest)} does not match the preceding entry's own digest (${JSON.stringify(prevDigest)}) — chain broken`,
        )
        brokenDigest = true
        break // one break invalidates every entry after it; no point compounding
      }
      const content = Object.fromEntries(contentKeys.map((key) => [key, entry[key]]))
      const expected = entryDigestForCheck(content, prevDigest)
      if (entry.digest !== expected) {
        errors.push(`$run.${arrayName}[${entry.seq}].digest: does not match its own content — tampered`)
        brokenDigest = true
        break
      }
      prevDigest = entry.digest
    }
    if (!brokenDigest) verified[arrayName] = deduped
  }
  return verified
}

// checkRunFlatProjections — evidence_comments/pr/outcome are each
// documented as "a derived projection" of their own chain (run.schema.
// json's own field descriptions), so a chain that verifies clean is not
// by itself proof the record is trustworthy: nothing before this point
// checked that the FLAT field actually equals what its chain derives.
// Fresh evidence beyond the earlier digest-chain finding (shepherd round
// 6, Codex-confirmed P1): outcome_transitions-harmless-retry.json (round
// 4's own fixture) still printed "run record OK" here even though its
// chain derives outcome "ready-for-review" while its flat `outcome` field
// is null — dev-flow-stats.mjs's own reconstructAsOf() rejects the
// identical document as an out-of-band edit. Mirrors
// dev-flow-stats.mjs's deriveProjections/verifyProjections exactly:
// evidence_comments[] is evidence_registrations[] with its chain-only
// fields (seq/digest/prev_digest/registered_at) stripped, in seq order;
// pr/outcome are each the LAST entry of their own chain (or null if
// empty). Only runs against a chain checkRunChainIntegrity already
// verified clean — a chain it found broken already has its own error,
// and deriving a projection from broken data would be checking
// consistency against a value nothing establishes as trustworthy.
function checkRunFlatProjections(document, verifiedChains, errors) {
  if (verifiedChains.evidence_registrations !== null) {
    const derived = verifiedChains.evidence_registrations.map((r) => ({
      id: r.id,
      author_actor_id: r.author_actor_id,
      login: r.login,
      digest: r.payload_digest,
      marker: r.marker,
    }))
    if (canonicalJsonForDigest(document.evidence_comments || []) !== canonicalJsonForDigest(derived)) {
      errors.push('$run.evidence_comments: does not match its evidence_registrations[] chain — out-of-band edit')
    }
  }
  if (verifiedChains.pr_bindings !== null) {
    const lastPr = verifiedChains.pr_bindings[verifiedChains.pr_bindings.length - 1]
    const derivedPr = lastPr ? { number: lastPr.number, url: lastPr.url } : null
    if (canonicalJsonForDigest(document.pr ?? null) !== canonicalJsonForDigest(derivedPr)) {
      errors.push('$run.pr: does not match its pr_bindings[] chain — out-of-band edit')
    }
  }
  if (verifiedChains.outcome_transitions !== null) {
    const lastOutcome = verifiedChains.outcome_transitions[verifiedChains.outcome_transitions.length - 1]
    const derivedOutcome = lastOutcome ? lastOutcome.outcome : null
    if (canonicalJsonForDigest(document.outcome ?? null) !== canonicalJsonForDigest(derivedOutcome)) {
      errors.push('$run.outcome: does not match its outcome_transitions[] chain — out-of-band edit')
    }
  }
}

// checkRunOutcomeTransitionsBound — a run reaches exactly one terminal
// outcome. run.schema.json bounds each ENTRY's own shape but nothing
// structural stops two chain- and digest-valid entries at different `seq`
// values (e.g. "capped" then "ready-for-review") from both validating —
// a downstream reader taking the LAST entry as authoritative (run.schema.
// json's own field description: "a derived projection: the last entry's
// outcome") would then launder a real failure into a success.
// retro/assets/dev-flow-stats.mjs's own harvester already rejects this (shepherd
// round 2 of #663, Codex-confirmed P1); this ports the same bound to the
// shared validator so any other writer or consumer catches the mistake
// before ever posting a broken record, not after. Counting distinct `seq`
// values (rather than raw array length) is deliberate: a resumed writer's
// own retry re-appending an already-landed entry shares that entry's seq
// and must not trip this — the same harmless-duplicate case
// normalizeExactDuplicates collapses on the harvester side.
function checkRunOutcomeTransitionsBound(document, errors) {
  const entries = document.outcome_transitions
  if (!Array.isArray(entries)) return
  const seqs = new Set(entries.map((entry) => entry.seq).filter((seq) => typeof seq === 'number'))
  if (seqs.size > 1) {
    errors.push(`$run.outcome_transitions has ${seqs.size} distinct terminal entries — a run reaches exactly one terminal outcome`)
  }
}

// checkEvidenceCommentsUniqueness — evidence_comments[].id is unique (it is
// the harvester's own lookup key), and each (marker.destination, marker.stage,
// marker.round, marker.sequence) tuple is unique (that tuple IS the
// deterministic marker the spec describes — two comments cannot legitimately
// share one). destination and round join stage/sequence in the key because
// they are what let a stage's per-round issue comment and that same stage's
// PR rollup comment coexist at sequence 1 without colliding: same stage,
// different destination/round.
function checkEvidenceCommentsUniqueness(document, errors) {
  const seenIds = new Set()
  const seenMarkers = new Set()
  for (const [index, comment] of (document.evidence_comments ?? []).entries()) {
    if (typeof comment.id === 'string') {
      if (seenIds.has(comment.id)) {
        errors.push(`$run.evidence_comments[${index}].id: duplicate comment id ${comment.id}`)
      }
      seenIds.add(comment.id)
    }
    const marker = comment.marker
    if (
      marker &&
      typeof marker.run_id === 'string' &&
      typeof marker.stage === 'string' &&
      (typeof marker.destination === 'string' || marker.destination === null) &&
      (typeof marker.round === 'number' || marker.round === null) &&
      typeof marker.sequence === 'number'
    ) {
      const key = JSON.stringify([marker.destination, marker.stage, marker.round, marker.sequence])
      if (seenMarkers.has(key)) {
        errors.push(
          `$run.evidence_comments[${index}].marker: duplicate marker (destination=${marker.destination}, stage=${marker.stage}, round=${marker.round}, sequence=${marker.sequence})`
        )
      }
      seenMarkers.add(key)
    }
  }
}

// checkEvidenceMarkerRunId — every evidence comment's marker names the SAME
// run it was posted for; a marker naming a foreign run_id could otherwise
// be adopted by the wrong run's harvester (spec § Evidence, "a deterministic
// marker — run_id, stage, sequence"). Context-free: both fields live in the
// one run.schema.json document, no external input needed.
function checkEvidenceMarkerRunId(document, errors) {
  if (!Array.isArray(document.evidence_comments)) return
  for (const [index, comment] of document.evidence_comments.entries()) {
    const marker = comment.marker
    if (marker && typeof marker.run_id === 'string' && marker.run_id !== document.run_id) {
      errors.push(
        `$run.evidence_comments[${index}].marker.run_id: ${marker.run_id} does not match the run's own run_id ${document.run_id}`
      )
    }
  }
}

// checkEvidenceMarkerStageVisited — an evidence comment's marker.stage
// names one of the run's own defined stages structurally (the schema's
// enum), but nothing schema-level proves this run's OWN history actually
// reached it — that fact lives in stage_transitions, a sibling array in
// the SAME document (unlike checkAdjudicationStagesVisited, which checks
// an EXTERNAL --adjudication document's stage against this run's history,
// this needs no context flag at all).
function checkEvidenceMarkerStageVisited(document, errors) {
  if (!Array.isArray(document.evidence_comments)) return
  const visitedStages = new Set((document.stage_transitions ?? []).map((transition) => transition.stage))
  for (const [index, comment] of document.evidence_comments.entries()) {
    const marker = comment.marker
    if (marker && typeof marker.stage === 'string' && !visitedStages.has(marker.stage)) {
      errors.push(
        `$run.evidence_comments[${index}].marker.stage: ${marker.stage} never appears in this run's stage_transitions`
      )
    }
  }
}

// checkEvidenceMarkerPrDestinationRequiresPr — a marker.destination of "pr"
// claims the per-stage rollup comment was posted to the draft PR, which the
// same run document says happens only "once the draft PR exists" (the
// marker.destination description above). A sibling field in the SAME
// document, `pr`, is exactly the run's own record of whether that PR
// exists yet (null until it does) — so a "pr"-destination marker alongside
// a null `pr` claims evidence at a destination the document's own other
// half says has not been created, context-free like
// checkEvidenceMarkerStageVisited above.
function checkEvidenceMarkerPrDestinationRequiresPr(document, errors) {
  if (!Array.isArray(document.evidence_comments)) return
  if (document.pr !== null && document.pr !== undefined) return
  for (const [index, comment] of document.evidence_comments.entries()) {
    const marker = comment.marker
    if (marker && marker.destination === 'pr') {
      errors.push(
        `$run.evidence_comments[${index}].marker.destination: "pr" requires a non-null $run.pr — this run has no PR yet`
      )
    }
  }
}

// checkEvidenceMarkerSequenceContiguity — spec § Evidence: sequence is
// "the Nth comment continuing this stage's evidence when GitHub's size
// limit forces a split" — which only makes sense counting from 1 with no
// gaps, WITHIN one (destination, stage, round) grouping, not across the
// whole array: a stage's per-round issue comment and that same stage's PR
// rollup comment are different groupings (different destination/round) and
// each starts its own split count at 1. checkEvidenceCommentsUniqueness
// already proves no two comments share a (destination, stage, round,
// sequence) tuple; this proves the sequence NUMBERS themselves, sorted
// within each grouping, are exactly 1..N — neither starting elsewhere nor
// skipping one.
function checkEvidenceMarkerSequenceContiguity(document, errors) {
  const sequencesByGroup = new Map()
  for (const comment of document.evidence_comments ?? []) {
    const marker = comment.marker
    if (
      !marker ||
      typeof marker.stage !== 'string' ||
      (typeof marker.destination !== 'string' && marker.destination !== null) ||
      (typeof marker.round !== 'number' && marker.round !== null) ||
      typeof marker.sequence !== 'number'
    ) {
      continue
    }
    const groupKey = JSON.stringify([marker.destination, marker.stage, marker.round])
    if (!sequencesByGroup.has(groupKey)) {
      sequencesByGroup.set(groupKey, { destination: marker.destination, stage: marker.stage, round: marker.round, sequences: [] })
    }
    sequencesByGroup.get(groupKey).sequences.push(marker.sequence)
  }
  for (const { destination, stage, round, sequences } of sequencesByGroup.values()) {
    const sorted = [...sequences].sort((a, b) => a - b)
    const contiguousFromOne = sorted.every((sequence, index) => sequence === index + 1)
    if (!contiguousFromOne) {
      errors.push(
        `$run.evidence_comments: marker (destination=${destination}, stage=${stage}, round=${round})'s sequences must start at 1 and be contiguous, found [${sorted.join(', ')}]`
      )
    }
  }
}

// checkAdjudicationRunIdMatchesRun — each --adjudication document's own
// run_id must equal the run record's run_id: a foreign run's adjudication
// document could otherwise settle a finding_id that only coincidentally
// collides with one from THIS run (finding ids are unique within a run,
// not globally). Named per offending file, same as the pass-agreement
// checks above.
function checkAdjudicationRunIdMatchesRun(document, adjudications, errors) {
  for (const { file, data } of adjudications) {
    if (data.run_id !== document.run_id) {
      errors.push(
        `$run: --adjudication ${file} has run_id ${data.run_id}, not this run's own run_id ${document.run_id}`
      )
    }
  }
}

// checkAdjudicationsUnionUnique — across the UNION of every supplied
// --adjudication document, a finding_id may be adjudicated at most once —
// independent of settlements. checkSettlementsAgainstAdjudications below
// only notices a cross-document collision when some settlement happens to
// reference the colliding finding_id; a finding double-adjudicated (two
// genuinely different round documents both claiming it, or literally the
// same document supplied twice) but never settled would otherwise pass
// unnoticed. Runs whenever one or more --adjudication files are supplied;
// with zero or one document, no cross-document collision is possible.
function checkAdjudicationsUnionUnique(adjudications, errors) {
  const seenAt = new Map()
  for (const { file, data } of adjudications) {
    for (const entry of data.adjudications.flatMap(adjudicationSources)) {
      if (typeof entry.finding_id !== 'string') continue
      if (seenAt.has(entry.finding_id)) {
        errors.push(
          `$run: finding ${entry.finding_id} is adjudicated more than once across the supplied --adjudication documents (${seenAt.get(entry.finding_id)}, ${file})`
        )
      } else {
        seenAt.set(entry.finding_id, file)
      }
    }
  }
}

// checkAdjudicationStagesVisited — a --adjudication document adjudicates a
// round of some stage (challenge/review/integration), but nothing proves
// the run ever actually WAS in that stage — that fact lives in a
// different document (run.schema.json's own stage_transitions). An
// adjudication naming a stage the run's own history never records
// entering is a document about a round this run could not have run.
// Runs alongside the other --adjudication-dependent checks, under the
// same --adjudication/--no-adjudications gating in main().
function checkAdjudicationStagesVisited(document, adjudications, errors) {
  const visitedStages = new Set((document.stage_transitions ?? []).map((transition) => transition.stage))
  for (const { file, data } of adjudications) {
    if (typeof data.stage === 'string' && !visitedStages.has(data.stage)) {
      errors.push(
        `$run: --adjudication ${file} has stage ${data.stage}, which never appears in this run's stage_transitions`
      )
    }
  }
}

// checkReceiptVariants — oneOf deliberately reports only its stable indexed
// summary, so validate the discriminated receipt branch as well. Besides a
// useful field-level diagnostic, this keeps the negative-fixture coverage
// audit capable of proving every variant requirement and enum constraint.
function checkReceiptVariants(document, runSchema, location, errors) {
  if (!Array.isArray(document.receipts)) return
  const branches = runSchema.properties.receipts.items.oneOf
  for (const [index, receipt] of document.receipts.entries()) {
    if (receipt === null || typeof receipt !== 'object' || Array.isArray(receipt)) continue
    const candidates = Object.hasOwn(receipt, 'kind')
      ? branches.filter((branch) => branch.properties.kind.const === receipt.kind)
      : branches
    for (const branch of candidates) {
      errors.push(...validateAgainst(branch, receipt, `${location}.receipts[${index}]`))
    }
  }
}

// checkEvidenceStagesVisited — receipts and slot failures are trusted stage
// evidence, so neither may name a confidence stage absent from the run's
// canonical stage history. Membership is deliberately the whole contract:
// occurrence ordering and timestamp binding remain the exit engine's job.
function checkEvidenceStagesVisited(document, receiptsRecord, receiptLocation, errors) {
  const visitedStages = new Set((document.stage_transitions ?? []).map((transition) => transition.stage))
  for (const [index, receipt] of (receiptsRecord.receipts ?? []).entries()) {
    if (
      receipt !== null &&
      typeof receipt === 'object' &&
      receipt.kind === 'transition' &&
      typeof receipt.stage === 'string' &&
      !visitedStages.has(receipt.stage)
    ) {
      errors.push(
        `${receiptLocation}.receipts[${index}].stage: stage ${receipt.stage} never appears in this run's stage_transitions`
      )
    }
  }
  if (receiptsRecord !== document) return
  for (const [index, failure] of (document.slot_failures ?? []).entries()) {
    if (typeof failure.stage === 'string' && !visitedStages.has(failure.stage)) {
      errors.push(
        `$run.slot_failures[${index}].stage: stage ${failure.stage} never appears in this run's stage_transitions`
      )
    }
  }
}

// checkSlotFailureKeys — a slot has at most one terminal failure record per
// logical round. Conflicting records cannot be resolved by array order because
// both reason and head feed the exit decision.
function checkSlotFailureKeys(document, errors) {
  const firstIndexByKey = new Map()
  for (const [index, failure] of (document.slot_failures ?? []).entries()) {
    const key = JSON.stringify([failure.stage, failure.round, failure.slot])
    const firstIndex = firstIndexByKey.get(key)
    if (firstIndex !== undefined) {
      errors.push(
        `$run.slot_failures[${index}]: duplicates slot_failures[${firstIndex}] key (${failure.stage}, ${failure.round}, ${failure.slot})`
      )
      continue
    }
    firstIndexByKey.set(key, index)
  }
}

// checkCapAuthorizationKeys — one maintainer authorization per (stage, round)
// over the resolved cap (harmon-devkit#1239). Two entries for the same round
// cannot both be the instruction that admitted it, so the record names one.
// Whether the round really lies above the cap is the exit engine's and the
// renderer's check (lib/cap-authorizations.mjs): this document carries no
// policy to compare against.
function checkCapAuthorizationKeys(document, errors) {
  try {
    validateCapAuthorizations(document)
  } catch (error) {
    errors.push(`$run.${error.message}`)
  }
}

// checkDirectives — the semantic half of run.directives[] (harmon-devkit#1008),
// always run: kind-dependent fields, the replay of every stage_transitions
// entry against the directives in force when it was entered (an ended stage
// is never re-entered without a newer directive naming it, a pending
// destination is never bypassed, nothing follows cancel-workflow), the epoch
// projection, and the two cross-field projections a directive owns: an
// extend-cap directive's cap_authorizations[] entry, and a cancelled run's
// only terminal outcome. lib/directives.mjs is the shared replay, so the
// writer refuses exactly what this check rejects.
function checkDirectives(document, errors) {
  const { errors: replayErrors, state } = replayDirectives(document)
  for (const error of replayErrors) errors.push(`$run.${error}`)
  if (replayErrors.length > 0) return
  // A destination binds until reached: ready-for-review — and so promote and
  // its --check rehearsal, which validate this candidate — never leaves one
  // unvisited.
  if (document.outcome === 'ready-for-review' && state.pending) {
    errors.push(`$run.outcome: promotion leaves ${directiveLabel(state.pending)} destination ${state.pending.to_stage} unvisited`)
  }
  // Epochs are recorded on every challenge/review entry the #1008 writer
  // appends, with or without a directive, so they are checked on every record.
  for (const error of epochErrors(document)) errors.push(`$run.${error}`)
  if (document.directives === undefined) return
  const authorizations = document.cap_authorizations ?? []
  const endedAt = document.outcome_transitions?.[0]?.at
  for (const [index, directive] of document.directives.entries()) {
    if (typeof endedAt === 'string' && isChronologicallyBefore(endedAt, directive.at)) {
      errors.push(`$run.directives[${index}].at: ${directive.at} follows the run's terminal outcome at ${endedAt}`)
    }
    if (directive.kind === 'cancel-workflow' && document.outcome !== null && document.outcome !== 'abandoned') {
      errors.push(`$run.outcome: ${document.outcome} — a run cancelled by directives[${index}] ends only as abandoned`)
    }
    if (directive.kind !== 'extend-cap') continue
    const projected = authorizations.find((entry) => entry.stage === directive.cap.stage && entry.round === directive.cap.round)
    if (!projected || projected.actor !== directive.actor || projected.instruction !== directive.instruction || projected.at !== directive.at) {
      errors.push(
        `$run.directives[${index}]: extend-cap ${directive.cap.stage} round ${directive.cap.round} has no identical cap_authorizations[] entry (same actor, instruction and at) — the cap predicate reads only that projection`
      )
    }
  }
}

// checkCarriedFindingsAgainstAdjudications — a carried finding is the same
// finding its round adjudicated, at the same priority: the directive carries
// it, it never re-scores it. Runs with --adjudication/--no-adjudications.
function checkCarriedFindingsAgainstAdjudications(document, adjudications, errors) {
  const byFindingId = new Map()
  for (const { data } of adjudications) {
    for (const entry of data.adjudications ?? []) {
      if (typeof entry.finding_id === 'string') byFindingId.set(entry.finding_id, entry)
    }
  }
  for (const carried of carriedFindings(document)) {
    const entry = byFindingId.get(carried.finding_id)
    // A finding carried with its reported priority came from a round that
    // could not be adjudicated; an adjudication of it contradicts the carry.
    if (carried.reported_priority !== undefined) {
      if (entry) {
        errors.push(`$run.directives[${carried.directive.seq}]: ${carried.finding_id} is carried as an unadjudicated partial-round finding, but a supplied --adjudication document adjudicates it`)
      }
      continue
    }
    if (!entry) {
      errors.push(`$run.directives[${carried.directive.seq}]: carried finding ${carried.finding_id} is not adjudicated in any supplied --adjudication document`)
    } else if (entry.adjudicated_priority !== carried.adjudicated_priority) {
      errors.push(
        `$run.directives[${carried.directive.seq}]: carried finding ${carried.finding_id} was adjudicated ${entry.adjudicated_priority}, not ${carried.adjudicated_priority} — a directive never rescales a finding`
      )
    }
  }
}

// checkReceiptsRecord — an independent --receipts file is a run-directory
// subset, not necessarily a complete persisted run record. Validate the two
// fields strict mode trusts with the canonical run schema definitions before
// using that file to authorize any adjudication stage.
function checkReceiptsRecord(document, receiptsRecord, runSchema, errors) {
  const contextSchema = {
    type: 'object',
    required: ['run_id', 'receipts'],
    properties: {
      run_id: runSchema.properties.run_id,
      receipts: runSchema.properties.receipts
    }
  }
  errors.push(...validateAgainst(contextSchema, receiptsRecord, '$receipts'))
  checkReceiptVariants(receiptsRecord, runSchema, '$receipts', errors)
  checkTimestampRealness(receiptsRecord, errors, '$receipts')
  checkEvidenceStagesVisited(document, receiptsRecord, '$receipts', errors)
  if (
    typeof receiptsRecord.run_id === 'string' &&
    receiptsRecord.run_id !== document.run_id
  ) {
    errors.push(
      `$run: --receipts record has run_id ${receiptsRecord.run_id}, not this run's own run_id ${document.run_id}`
    )
  }
}

// checkAdjudicationsAgainstReceipts — strict mode (--receipts): every supplied
// --adjudication document's stage must have a corresponding transition receipt
// in the run record's receipts array. This mirrors how dev-flow-exit.mjs
// validates passes against run.json.receipts: the receipt sequence is the
// trusted event log, and a document naming a stage with no transition receipt
// is a document about an event the log never recorded. Without --receipts,
// this check does not run and adjudications are trusted as-is.
function checkAdjudicationsAgainstReceipts(document, receiptsRecord, adjudications, errors) {
  const receipts = Array.isArray(receiptsRecord.receipts) ? receiptsRecord.receipts : []
  const transitionStages = new Set(
    receipts
      .filter((r) => r !== null && typeof r === 'object' && r.kind === 'transition')
      .map((r) => r.stage)
  )
  for (const { file, data } of adjudications) {
    if (typeof data.stage === 'string' && !transitionStages.has(data.stage)) {
      errors.push(
        `$run: --adjudication ${file} has stage ${data.stage}, which has no transition receipt in the --receipts record`
      )
    }
  }
}

// checkSettlementsAgainstAdjudications — every settlement's finding must be
// adjudicated exactly once across the union of the supplied --adjudication
// documents, with disposition defer (settlements only ever terminalize a
// deferred finding). The caller only reaches this with an ADJUDICATIONS
// array that is either non-empty (one or more --adjudication) or
// deliberately empty (--no-adjudications, a confirmed "zero documents") —
// there is no internal early-return on an empty array here, because for
// --no-adjudications an empty array must still reject every settlement
// (nothing can have adjudicated it), not silently pass. Without either
// flag, main() never calls this at all — settlements are still checked for
// internal duplicate finding_id (checkSettlements) but not against any
// adjudication.
function checkSettlementsAgainstAdjudications(document, adjudications, errors) {
  const byFindingId = new Map()
  for (const { file, data } of adjudications) {
    for (const entry of data.adjudications ?? []) {
      if (typeof entry.finding_id !== 'string') continue
      if (!byFindingId.has(entry.finding_id)) byFindingId.set(entry.finding_id, [])
      byFindingId.get(entry.finding_id).push({ disposition: entry.disposition, file })
    }
  }
  // A finding a directive carried out of an ended stage is deferred work too
  // (harmon-devkit#1008): its settlement terminalizes the carry, whatever
  // remedy its round chose, because no further round of that stage verifies it.
  const carried = new Set(carriedFindings(document).map((entry) => entry.finding_id))
  const carriedPartial = new Set(carriedFindings(document).filter((entry) => entry.reported_priority !== undefined).map((entry) => entry.finding_id))
  for (const [index, settlement] of (document.settlements ?? []).entries()) {
    const matches = byFindingId.get(settlement.finding_id) ?? []
    // A carried partial-round finding is settled though nothing adjudicated it.
    if (matches.length === 0 && carriedPartial.has(settlement.finding_id)) continue
    if (matches.length === 0) {
      errors.push(
        `$run.settlements[${index}]: finding ${settlement.finding_id} is not adjudicated in any supplied --adjudication document`
      )
      continue
    }
    if (matches.length > 1) {
      errors.push(
        `$run.settlements[${index}]: finding ${settlement.finding_id} is adjudicated more than once across the supplied --adjudication documents (${matches
          .map((match) => match.file)
          .join(', ')})`
      )
      continue
    }
    if (matches[0].disposition !== 'defer' && !carried.has(settlement.finding_id)) {
      errors.push(
        `$run.settlements[${index}]: finding ${settlement.finding_id} was adjudicated ${matches[0].disposition}, not defer, in ${matches[0].file}`
      )
    }
  }
}

// checkSplits — internal self-consistency of run.splits[], always run
// (no external context needed). Two rules, both about the record being
// usable as evidence rather than merely well-shaped:
//   - a finding is answered by at most ONE split. The same finding named by
//     two entries means two mechanisms both claim to have answered it, and
//     nothing in the record says which issue actually carries it.
//   - a mechanism is split out of a given stage at most once. Splitting the
//     same mechanism twice in one stage is either a duplicate append or a
//     second, differently-filed issue for the same code; both need a human,
//     not a silently-accepted record. The same mechanism CAN legitimately
//     appear under the two CONFIDENCE stages (challenge split it, review
//     found more of it) — and only those two, since `split` is not a valid
//     disposition at `integration` — so the key is the stage/mechanism pair,
//     not the mechanism alone.
function checkSplits(document, errors) {
  if (!Array.isArray(document.splits)) return
  const seenFindings = new Map()
  const seenMechanisms = new Set()
  for (const [index, entry] of document.splits.entries()) {
    // minLength alone accepts " ", which preserves the milestone exactly as
    // well as omitting it does (cloud review, confirmed). Same trimmed
    // non-empty rule already applied to adjudication reason/evidence.
    for (const field of ['mechanism', 'issue', 'milestone']) {
      if (typeof entry[field] === 'string' && entry[field].trim() === '') {
        errors.push(`$run.splits[${index}].${field}: required (non-empty after trimming whitespace)`)
      }
    }
    const mechanismKey = `${entry.stage}\u0000${entry.mechanism}`
    if (typeof entry.mechanism === 'string' && typeof entry.stage === 'string') {
      if (seenMechanisms.has(mechanismKey)) {
        errors.push(
          `$run.splits[${index}]: mechanism ${JSON.stringify(entry.mechanism)} is split out of stage ${entry.stage} more than once`
        )
      }
      seenMechanisms.add(mechanismKey)
    }
    for (const findingId of entry.finding_ids ?? []) {
      if (typeof findingId !== 'string') continue
      // A finding id's own <stage>-r<round> segments are part of its grammar
      // (checkAdjudicationIdAttribution already binds them to the adjudication
      // document's stage/round), so the split entry's own stage/round can be
      // checked against them with NO external context at all. Challenge round
      // 1, confirmed: without this, a `challenge` round-99 split whose
      // finding_ids are all `review-r2-*` validated, and the run-level entry
      // is meant to identify exactly which stage and round took the decision.
      const parsed = parseFindingId(findingId)
      if (parsed && (parsed.stage !== entry.stage || parsed.round !== entry.round)) {
        errors.push(
          `$run.splits[${index}]: finding ${findingId} belongs to ${parsed.stage} round ${parsed.round}, but this split records ${entry.stage} round ${entry.round}`
        )
      }
      if (seenFindings.has(findingId)) {
        errors.push(
          `$run.splits[${index}]: finding ${findingId} is already answered by splits[${seenFindings.get(findingId)}] — one split per finding`
        )
        continue
      }
      seenFindings.set(findingId, index)
    }
  }
}

// checkSplitsAgainstAdjudications — the run-level splits[] projection and
// the per-finding adjudication entries are two documents describing one
// decision, so neither proves the other on its own. Given --adjudication
// (or --no-adjudications, which asserts a confirmed-empty set and so
// rejects every split, exactly as checkSettlementsAgainstAdjudications
// rejects every settlement), every finding a split claims to answer must be
// adjudicated exactly once, with disposition `split`, and its adjudication's
// reference must name the SAME issue the split entry does — otherwise the
// run record and the round record disagree about where the work went, which
// is the "left to memory" failure with extra steps.
function checkSplitsAgainstAdjudications(document, adjudications, errors) {
  const byFindingId = new Map()
  for (const { file, data } of adjudications) {
    for (const entry of data.adjudications ?? []) {
      if (typeof entry.finding_id !== 'string') continue
      if (!byFindingId.has(entry.finding_id)) byFindingId.set(entry.finding_id, [])
      byFindingId.get(entry.finding_id).push({ disposition: entry.disposition, reference: entry.reference, file })
    }
  }
  for (const [index, split] of (document.splits ?? []).entries()) {
    for (const findingId of split.finding_ids ?? []) {
      const matches = byFindingId.get(findingId) ?? []
      if (matches.length === 0) {
        errors.push(
          `$run.splits[${index}]: finding ${findingId} is not adjudicated in any supplied --adjudication document`
        )
        continue
      }
      if (matches.length > 1) {
        errors.push(
          `$run.splits[${index}]: finding ${findingId} is adjudicated more than once across the supplied --adjudication documents (${matches
            .map((match) => match.file)
            .join(', ')})`
        )
        continue
      }
      if (matches[0].disposition !== 'split') {
        errors.push(
          `$run.splits[${index}]: finding ${findingId} was adjudicated ${matches[0].disposition}, not split, in ${matches[0].file}`
        )
        continue
      }
      const referencedIssue = matches[0].reference?.value
      if (typeof referencedIssue === 'string' && referencedIssue !== split.issue) {
        // Both `649` and `owner/repo#649` are legal for the same issue, and
        // this validator cannot know which repository a bare number means —
        // it holds no remote. So it does NOT silently equate the two (that
        // would also equate a bare local number with ANOTHER repo's #649).
        // What it can do is stop a pure notation difference from reading as
        // "the two records name different issues", which is what a reviewer
        // acts on. Cloud review on #852, confirmed.
        const issueNumber = (value) => /^(?:[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+)?#?([1-9][0-9]*)$/.exec(value)?.[1]
        const sameNumber = issueNumber(referencedIssue) && issueNumber(referencedIssue) === issueNumber(split.issue)
        errors.push(
          sameNumber
            ? `$run.splits[${index}]: finding ${findingId} names issue ${referencedIssue} in ${matches[0].file} but ${split.issue} here — the same issue number in two notations. Record both in one form, since a bare number and a qualified reference cannot be proven equal without knowing the repository.`
            : `$run.splits[${index}]: finding ${findingId} was filed as issue ${referencedIssue} in ${matches[0].file}, but this split names ${split.issue}`
        )
      }
    }
  }
}

// checkSplitAdjudicationsRecordedBeforePromotion — the converse of
// checkSplitsAgainstAdjudications, which only ever walks splits[] toward the
// adjudications. Challenge round 1, confirmed: an adjudication carrying
// `disposition: split` whose finding NO splits[] entry names validated
// silently, losing the run-level mechanism/milestone projection that the
// readiness gate and /retro read — precisely the half of the two-document
// contract (specs/dev-flow-v2.md "Neither proves the other") that had no
// enforcement. Gated on ready-for-review for the same reason
// checkDeferredFindingsSettledBeforePromotion is: a split adjudicated in the
// round currently being worked may legitimately not have reached run.splits
// yet, and only a promoted run must have every one of them recorded.
function checkSplitAdjudicationsRecordedBeforePromotion(document, adjudications, errors) {
  // Every TERMINAL outcome, not just ready-for-review (challenge round 2,
  // confirmed): the contract files the mechanism AT THE MOMENT of the split,
  // so a run that ends `capped`, `escalated`, or `abandoned` with a `split`
  // adjudication and no splits[] entry has lost the mechanism and milestone
  // from the durable projection just as completely as a promoted one. What
  // the non-terminal case buys is only that a split adjudicated in the round
  // being worked has not yet had to reach run.splits.
  if (adjudications.length === 0 || document.outcome === null || document.outcome === undefined) return
  const recorded = new Set()
  for (const split of document.splits ?? []) {
    for (const findingId of split.finding_ids ?? []) {
      if (typeof findingId === 'string') recorded.add(findingId)
    }
  }
  for (const { data } of adjudications) {
    for (const entry of data.adjudications ?? []) {
      if (entry.disposition !== 'split' || typeof entry.finding_id !== 'string') continue
      if (!recorded.has(entry.finding_id)) {
        errors.push(
          `$run.splits: finding ${entry.finding_id} was adjudicated split but no splits[] entry records it, required once the run reaches a terminal outcome`
        )
      }
    }
  }
}

// checkAdjudicationEvidenceMarkers — harmon-devkit#685: "every adjudicated
// round has a matching issue evidence marker (destination: issue, same
// stage/round); a `pr`-destination marker does not substitute". The spec is
// explicit that "each round's evidence is posted to the issue" with no
// exception (run.schema.json's own marker.destination description says so),
// and the `pr` destination is documented there as the per-stage ROLLUP
// comment that links "back to the per-round issue comments" — so the rollup
// is posted AFTER the comments it links to, and is never a substitute for
// them.
//
// Nothing enforced this: checkAdjudicationStagesVisited only proves the
// adjudicated STAGE was visited, and checkEvidenceMarker* only constrain
// markers that happen to exist. A run could adjudicate every round, settle
// every deferral, promote, and carry an entirely empty evidence_comments[]
// — leaving the harvester (retro/assets/dev-flow-stats.mjs) nothing to read back
// and authenticate for rounds that demonstrably happened.
//
// TWO rules, because they hold at different times. A run adjudicates a
// round and THEN publishes its evidence comment, so between those two
// writes a legitimate in-flight record has the adjudication and not yet the
// marker — an unconditional "marker or error" would fault the normal
// sequence rather than an attack:
//
//   - MISSING ENTIRELY is faulted once the run has ENDED — any non-null
//     outcome, not `ready-for-review` alone. The in-flight window this
//     relaxation exists for is exactly `outcome: null`; a `capped`,
//     `escalated`, or `abandoned` run is just as finished as a promoted
//     one, and its evidence is just as durable a thing to be missing.
//     A capped run that never opened a PR is the sharpest case: its issue
//     comments are the ONLY harvestable record it will ever have. Codex
//     cloud-review cycle 1 on PR #800, confirmed — the first version of
//     this check treated only `ready-for-review` as terminal.
//   - A `pr` MARKER WITHOUT ITS `issue` SIBLING is faulted at any time. The
//     ordering above is fixed by the schema's own description, so a rollup
//     that exists while the per-round comment it links back to does not is
//     an inconsistency at every point in a run, not a stage of one.
//
// Runs only alongside --adjudication/--no-adjudications, like every other
// cross-document check here: the adjudicated (stage, round) pairs are the
// input, and without them there is nothing to require a marker for. A
// marker carrying round: null is a per-stage rollup, not a per-round
// comment at all, so it never satisfies (and is never faulted by) this
// whatever its destination — only a marker naming the same round matters.
// An abandoned run may substitute a recorded maintainer ruling for missing
// per-round issue evidence (harmon-devkit#2517, criterion 1). This never
// applies to ready-for-review, capped, or escalated runs, and an abandoned
// run can never carry a promotion or takeover_history.
function hasAbandonedEvidenceRuling(document) {
  if (document.outcome !== 'abandoned') return false
  const runId = typeof document.run_id === 'string' ? document.run_id : ''
  if (!runId) return false
  const escapedRunId = runId.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')
  const pattern = new RegExp(
    `^abandoned-without-round-evidence v1 sha256=([0-9a-f]{64}) \\[ruling dev-flow-v2/runs/${escapedRunId}/rulings/\\1 sha256=\\1\\]$`,
  )
  return (document.interventions ?? []).some(
    (entry) => entry && entry.kind === 'other' && typeof entry.note === 'string' && pattern.test(entry.note),
  )
}

function checkAdjudicationEvidenceMarkers(document, adjudications, errors) {
  const issueMarkers = new Set()
  const prMarkers = new Set()
  for (const comment of document.evidence_comments ?? []) {
    const marker = comment.marker
    if (!marker || typeof marker.stage !== 'string' || typeof marker.round !== 'number') continue
    const key = `${marker.stage}/r${marker.round}`
    if (marker.destination === 'issue') issueMarkers.add(key)
    else if (marker.destination === 'pr') prMarkers.add(key)
  }
  const ended = document.outcome !== null && document.outcome !== undefined
  const abandonedWithRuling = hasAbandonedEvidenceRuling(document)
  const seen = new Set()
  for (const { file, data } of adjudications) {
    if (typeof data.stage !== 'string' || typeof data.round !== 'number') continue
    const key = `${data.stage}/r${data.round}`
    if (issueMarkers.has(key) || seen.has(key)) continue
    if (prMarkers.has(key)) {
      seen.add(key)
      errors.push(
        `$run.evidence_comments: --adjudication ${file} adjudicates ${data.stage} round ${data.round}, whose only evidence marker for it has destination "pr" — the per-round record belongs on the issue, and a pr comment never substitutes for it`
      )
      continue
    }
    if (!ended || abandonedWithRuling) continue
    seen.add(key)
    errors.push(
      `$run.evidence_comments: --adjudication ${file} adjudicates ${data.stage} round ${data.round}, but no evidence marker with destination "issue" records it — required once the run has ended (outcome ${JSON.stringify(document.outcome)})`
    )
  }
}

// checkDeferredFindingsSettledBeforePromotion — the converse of
// checkSettlementsAgainstAdjudications above (which forbids a settlement
// of anything but a deferred finding): a run cannot claim
// outcome: ready-for-review while a finding the supplied --adjudication
// documents deferred still has no settlement at all. "At most one
// settlement per finding" is already enforced (checkSettlements); this is
// the "at least one, once promoted" half, and only applies once promoted
// — a run still short of ready-for-review may legitimately have
// unsettled deferrals in flight.
function checkDeferredFindingsSettledBeforePromotion(document, adjudications, errors) {
  // Carried findings are checked below even with no adjudication documents
  // (--no-adjudications): a partial-round carry is never adjudicated at all.
  if (document.outcome !== 'ready-for-review') return
  const settledIds = new Set(
    (document.settlements ?? [])
      .map((entry) => entry.finding_id)
      .filter((id) => typeof id === 'string')
  )
  for (const { data } of adjudications) {
    for (const entry of data.adjudications ?? []) {
      if (entry.disposition === 'defer' && typeof entry.finding_id === 'string' && !settledIds.has(entry.finding_id)) {
        errors.push(
          `$run.settlements: deferred finding ${entry.finding_id} has no settlement, required when outcome is ready-for-review`
        )
      }
    }
  }
  // Carried by a directive (harmon-devkit#1008): the same obligation, named
  // with the directive that carried it, whatever remedy its round chose.
  for (const carried of carriedFindings(document)) {
    if (!settledIds.has(carried.finding_id)) {
      errors.push(
        `$run.settlements: finding ${carried.finding_id} carried by directives[${carried.directive.seq}] (${carried.directive.kind}) has no settlement, required when outcome is ready-for-review`
      )
    }
  }
}

// checkTimestampRealness — every *_at / at field must be a REAL instant, not
// merely regex-shaped: "2026-02-30T10:00:00Z" matches every schema's
// timestamp pattern but names a day that does not exist. JS's Date parser
// silently rolls an impossible date over into the next real one, so a
// round-trip through it — and back to the same Y-M-D h:m:s — is exactly the
// test. One generic walk over the whole instance (any object key equal to
// "at" or ending in "_at") rather than a per-schema keyword, since the
// subset engine's `pattern` keyword can only check shape, never calendar
// validity, and every schema in this family uses the same timestamp shape.
const TIMESTAMP_KEY = /(^at$|_at$)/
const TIMESTAMP_PARTS = /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.\d+)?Z$/

function isRealInstant(value) {
  const input = TIMESTAMP_PARTS.exec(value)
  if (!input) return true // shape violations are the schema pattern's job, not this check's
  const parsed = new Date(value)
  if (Number.isNaN(parsed.getTime())) return false
  const rendered = TIMESTAMP_PARTS.exec(parsed.toISOString())
  if (!rendered) return false
  // Compare Y-M-D h:m:s (index 1-6); fractional seconds are deliberately
  // excluded from the comparison, since normalising "no fraction" vs
  // ".000" vs any other valid fractional spelling of the same instant is
  // not what this check is proving.
  for (let i = 1; i <= 6; i += 1) {
    if (input[i] !== rendered[i]) return false
  }
  return true
}

function checkTimestampRealness(value, errors, location) {
  if (value === null || typeof value !== 'object') return
  if (Array.isArray(value)) {
    value.forEach((item, index) => checkTimestampRealness(item, errors, `${location}[${index}]`))
    return
  }
  for (const [key, child] of Object.entries(value)) {
    const childLocation = `${location}.${key}`
    if (TIMESTAMP_KEY.test(key) && typeof child === 'string' && !isRealInstant(child)) {
      errors.push(`${childLocation}: ${JSON.stringify(child)} is not a real instant`)
    }
    checkTimestampRealness(child, errors, childLocation)
  }
}

function main() {
  const { kind, file, options } = parseArgs(process.argv.slice(2))
  if (kind === 'brief') {
    const loaded = loadBrief(file)
    const errors = loaded.errors
    if (loaded.instance && errors.length === 0) {
      const schema = loadSchema('brief.envelope.schema.json')
      errors.push(...validateAgainst(schema, loaded.instance, '$brief'))
      if (errors.length === 0) checkBriefFacts(loaded.instance, errors)
      checkTimestampRealness(loaded.instance, errors, '$brief')
    }
    report(errors, 'brief envelope OK')
    return
  }
  const instance = loadJson(file)
  if (kind === 'lane-status') {
    const schema = loadSchema('lane-status.schema.json')
    const errors = validateAgainst(schema, instance, '$lane-status')
    checkTimestampRealness(instance, errors, '$lane-status')
    if (options.prev) {
      const previous = loadJson(options.prev)
      errors.push(...validateAgainst(schema, previous, '$previous'))
      checkTimestampRealness(previous, errors, '$previous')
      if (errors.length === 0 && instance.seq !== previous.seq + 1) {
        errors.push('$lane-status.seq: must increase by exactly 1 from previous seq')
      }
    }
    report(errors, 'lane status OK')
    return
  }
  if (kind === 'stage-outcome') {
    const schema = loadSchema('stage-outcome.schema.json')
    const errors = validateAgainst(schema, instance, '$stage-outcome')
    checkStageOutcomeRetryBounds(instance, errors)
    report(errors, 'stage outcome OK')
    return
  }
  const role = kind === 'envelope' ? instance.role : kind
  checkReceiptRequirements(kind, role, options, instance)

  if (kind === 'adjudication') {
    const errors = validateAdjudicationInstance(instance)
    if (errors.length === 0) {
      checkAdjudicationActiveRun(instance, options, errors)
      if (options.passes.length > 0) checkAdjudicationAgainstPass(instance, options.passes, options, errors)
      checkAdjudicationUniqueAcrossRun(instance, options, errors)
    }
    const skipped = skippedContextFlags(kind, role, options, instance)
    const suffix = skipped.length > 0 ? ` (context skipped: ${skipped.join(', ')})` : ''
    report(errors, `adjudication record OK${suffix}`)
    return
  }

  if (kind === 'run') {
    const schema = loadSchema('run.schema.json')
    const errors = validateAgainst(schema, instance, '$run')
    checkReceiptVariants(instance, schema, '$run', errors)
    if (errors.length === 0) {
      checkEvidenceStagesVisited(instance, instance, '$run', errors)
      checkSlotFailureKeys(instance, errors)
      checkCapAuthorizationKeys(instance, errors)
      if (options.receiptsRecord) {
        checkReceiptsRecord(instance, options.receiptsRecord, schema, errors)
      }
      checkSettlements(instance, errors)
      checkSplits(instance, errors)
      checkEvidenceMarkerRunId(instance, errors)
      checkEvidenceMarkerStageVisited(instance, errors)
      checkEvidenceMarkerPrDestinationRequiresPr(instance, errors)
      checkEvidenceMarkerSequenceContiguity(instance, errors)
      checkEvidenceCommentsUniqueness(instance, errors)
      checkTakeoverHistory(instance, errors)
      checkRunPromotionOutcome(instance, errors)
      checkRunOutcomeTransitionsBound(instance, errors)
      checkRunFlatProjections(instance, checkRunChainIntegrity(instance, errors), errors)
      checkSettlementReferenceType(instance, errors)
      checkStageTransitionsOrder(instance, errors)
      checkLaneAssemblies(instance, errors)
      checkRemediationPushes(instance, errors)
      checkPreCycleRemediations(instance, errors)
      checkRunChronology(instance, errors)
      checkDirectives(instance, errors)
      // --no-adjudications asserts "confirmed zero", which runs the SAME
      // checks as one-or-more --adjudication documents, just against the
      // empty set: checkSettlementsAgainstAdjudications then rejects every
      // existing settlement (none of them can be adjudicated by nothing),
      // exactly the "any settlement -> error" contract this flag promises.
      if (options.adjudications.length > 0 || options.noAdjudications) {
        if (options.receiptsRecord) {
          checkAdjudicationsAgainstReceipts(instance, options.receiptsRecord, options.adjudications, errors)
        }
        checkAdjudicationRunIdMatchesRun(instance, options.adjudications, errors)
        checkAdjudicationsUnionUnique(options.adjudications, errors)
        checkAdjudicationStagesVisited(instance, options.adjudications, errors)
        checkSettlementsAgainstAdjudications(instance, options.adjudications, errors)
        checkCarriedFindingsAgainstAdjudications(instance, options.adjudications, errors)
        checkSplitsAgainstAdjudications(instance, options.adjudications, errors)
        checkSplitAdjudicationsRecordedBeforePromotion(instance, options.adjudications, errors)
        checkDeferredFindingsSettledBeforePromotion(instance, options.adjudications, errors)
        checkAdjudicationEvidenceMarkers(instance, options.adjudications, errors)
      }
    }
    checkTimestampRealness(instance, errors, '$run')
    const skipped = skippedContextFlags(kind, role, options, instance)
    const suffix = skipped.length > 0 ? ` (context skipped: ${skipped.join(', ')})` : ''
    report(errors, `run record OK${suffix}`)
    return
  }

  if (kind === 'plan') {
    const schema = loadSchema('plan.schema.json')
    const errors = validateAgainst(schema, instance, '$plan')
    if (errors.length === 0) checkDispatchPlan(instance, errors)
    checkTimestampRealness(instance, errors, '$plan')
    report(errors, 'dispatch plan OK')
    return
  }

  const errors = validateEnvelopeInstance(instance, kind, options)
  const skipped = skippedContextFlags(kind, role, options, instance)
  const skippedPart = skipped.length > 0 ? `, context skipped: ${skipped.join(', ')}` : ''
  report(errors, `${kind} result OK (role=${instance.role ?? 'n/a'}, status=${instance.status ?? 'n/a'}${skippedPart})`)
}

function report(errors, okMessage) {
  if (errors.length > 0) {
    for (const error of errors) console.error(`FAIL: ${error}`)
    process.exit(1)
  }
  console.log(okMessage)
}

main()
