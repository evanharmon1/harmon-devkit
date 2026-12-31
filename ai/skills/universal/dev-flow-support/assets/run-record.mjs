#!/usr/bin/env node
// run-record.mjs — the one writer for a dev-flow v2 run record
// (`<git-common-dir>/dev-flow-v2/runs/<run-id>/run.json`), plus the slate
// lock both durable-state writers take (harmon-devkit#1296).
//
// Usage:
//   run-record.mjs transition   --slate ID --session ID --run-id ID --stage STAGE [--exit TEXT] [--at TS]
//                               [--from-stage STAGE --record-digest sha256:HEX --generation N]
//                               [--remediation-head SHA --remediation-findings ID,ID,...]
//                               [--pre-cycle-finding-id ID --pre-cycle-original-priority P0|P1
//                                --pre-cycle-adjudicated-priority P0|P1 --pre-cycle-source-head SHA
//                                --pre-cycle-source-comment-id ID --pre-cycle-source-actor-id ID
//                                --pre-cycle-source-created-at TS --pre-cycle-source-updated-at TS --pre-cycle-source-digest sha256:HEX
//                                --pre-cycle-verification-head SHA --pre-cycle-verification-reply-id ID
//                                --pre-cycle-verification-actor-id ID --pre-cycle-verification-created-at TS
//                                --pre-cycle-verification-updated-at TS --pre-cycle-verification-digest sha256:HEX
//                                [--pre-cycle-batch FILE]]
//                               [--finder-state SLUG=CANONICAL_PATH]...
//   run-record.mjs recover-remediation --slate ID --session ID --run-id ID --transition-index N
//                                     --remediation-head SHA --remediation-findings ID,ID,... [--at TS]
//   run-record.mjs directive    --slate ID --session ID --run-id ID
//                               --kind stop-stage|skip-stage|move-to-stage|extend-cap|cancel-workflow
//                               --actor ID --instruction TEXT --source TEXT --head SHA
//                               [--to-stage STAGE] [--end STAGE,...] [--cap-stage STAGE --cap-round N]
//                               [--carry FINDING_ID,...] [--at TS]
//   run-record.mjs directive-state --run-id ID        (read-only JSON; no lock)
//   run-record.mjs authorize-cap --slate ID --session ID --run-id ID --stage challenge|review|integration --round N --actor ID --instruction TEXT [--at TS]
//   run-record.mjs upward-override --slate ID --session ID --run-id ID --stage challenge|review --round N --actor ID --instruction TEXT [--at TS]
//                                 --policy FILE (--merge-base-policy FILE|--merge-base-policy-absent) [--repo-root DIR] [--exit-engine FILE]
//   run-record.mjs revoke-upward-override --slate ID --session ID --run-id ID --stage challenge|review --round N --grant-at TS --actor ID --instruction TEXT [--at TS]
//   run-record.mjs escaped-defect --slate ID --session ID --owner-token TOKEN --run-id ID
//                               --introducing-pr N --missed-stage STAGE --finder SLUG --class SLUG [--at TS]
//   run-record.mjs intervention --slate ID --session ID --run-id ID --kind asked|other|prompt --note TEXT [--ruling FILE] [--at TS]
//                               [--decision approved|denied --command TEXT [--answered-by orchestrator|human]]
//   run-record.mjs integration-review-capture --slate ID --session ID --run-id ID --state FILE
//                               --authority-kind reserve|attach|carry|settle [--parent-authority-digest SHA256] [--repo-dir DIR] [--at TS]
//   run-record.mjs settle-retained-review --slate ID --session ID --run-id ID --reason TEXT
//                               [--parent-authority-digest SHA256] [--at TS]
//   run-record.mjs bind-pr      --slate ID --session ID --run-id ID --number N --url URL [--at TS]
//   run-record.mjs promote [--check] --slate ID --session ID --run-id ID --head SHA --fingerprint TEXT --gate FILE [--exit TEXT] [--at TS]
//   run-record.mjs takeover --slate ID --session ID --owner-token TOKEN --run-id ID --actor TEXT --reason TEXT --number N --url URL [--at TS]
//   run-record.mjs takeover-promote [--check] --slate ID --session ID --owner-token TOKEN --run-id ID --number N --url URL --head SHA --fingerprint TEXT --gate FILE [--at TS]
//   run-record.mjs close        --slate ID --session ID --run-id ID [--outcome capped|escalated|abandoned --exit TEXT [--ruling FILE]] [--at TS]
//   run-record.mjs prune        [--dry-run] [--repo-root DIR]
//   run-record.mjs solo-init    --session ID --run-id run-<issue>-<name> --issue N --title TEXT --url URL
//                               --branch NAME --base SHA --policy FILE --actor-id N --strategy-source TEXT
//                               [--operator-pin TEXT]... [--registry-revision SHA] [--at TS]
//   run-record.mjs lane-init    --slate ID --session ID --lane ID --policy FILE [--at TS]
//   run-record.mjs receipt      --slate ID --session ID --run-id ID --pass FILE
//                               [--codex-state FILE --codex-repo-dir DIR]
//   run-record.mjs slot-failure --slate ID --session ID --run-id ID --stage challenge|review --round N --slot SLUG[,SLUG...] --head SHA
//   run-record.mjs adjudicate   --slate ID --session ID --run-id ID --file FILE
//   run-record.mjs ledger       --slate ID --session ID --run-id ID --stage challenge|review
//   run-record.mjs lock acquire --slate ID --session ID [--milestone N] [--issues N,owner/repo#N,...]
//   run-record.mjs lock release --slate ID --session ID [--force --reason TEXT]
//   run-record.mjs lock check   --slate ID --session ID --owner-token TOKEN
//                               Read-only: validates the existing lock owner without acquiring or changing it.
//   run-record.mjs lock status  --slate ID
//
// Writes accept --owner-token TOKEN. For acquisition, persistence and recovery,
// follow ../SKILL.md#owner-token-caller-contract.
//
// A run belongs to exactly one slate: its first helper write requires --run-id
// to be a lane in some revision of this slate's plan and records the slate in
// `runs/<run-id>/owner-slate`; every later write requires the same slate. Each
// write requires an explicitly acquired slate lock and its owner token
// (or the matching session for a legacy token-less lock). Under a per-file mutex,
// it builds the complete candidate beside run.json, validates it with
// `validate-result-schemas.mjs run --receipts <candidate>` plus every
// `adjudications/*.json` in the run directory (or `--no-adjudications` when
// there are none), renames it over run.json, and validates the canonical
// readback the same way. A refusal before the rename leaves run.json as it
// was; a readback failure after the rename leaves the new content in place
// and is reported as a blocker. The validator owns the
// lifecycle rules (allowed edges, chronology, chains, projections); this
// writer adds the one it cannot see: once the run has ended — promoted,
// capped, escalated or abandoned — every write but an archiving `close` is
// refused, so nothing is recorded after the run's terminal outcome (the
// validator does not bound `pr_bindings[].bound_at`).
//
// `--exit` records how the stage being left ended: `transition` requires it
// when that entry has no exit yet, and `promote` defaults it to
// `ready-for-review: promoted at <head>`. `close` records a
// non-promotion terminal outcome (if the run is still open) and then moves
// the run's orchestrator files from
// `slates/<slate>/orchestrator/<run-id>/` into `runs/<run-id>/orchestrator/`.
// After the validated terminal write and readback, `promote` and `close` ask
// dev-flow-monitor.sh to retire only this run's active pointer. A cleanup
// failure is reported without undoing or refusing the terminal outcome.
// `prune` is the recovery path for terminal pointers left behind by a failed
// retirement; it takes per-pointer monitor locks and can run as `--dry-run`.
//
// `--from-stage`/`--record-digest`/`--generation` bind a stage advance to the
// record its verdict was computed from (harmon-devkit#958). They are required
// for every transition that leaves `challenge` or `review` for a stage other
// than `implement`, and checked whenever supplied. While the run.json mutex is
// held the writer takes the active pointer's monitor lock (after the mutex, as
// lane-init's activation does) and holds it through publication, so no
// generation bump lands between the check and the rename (harmon-devkit#2437).
// Under both it requires the run's active pointer to name this run at that
// generation, the open last transition to be `--from-stage`, no outstanding
// upward override of that stage, and the sha256 of
// run.json's current bytes to equal `--record-digest` (the caller hashes the
// file it read, e.g. `sha256sum run.json`). Any write since that read — a
// concurrent advance, or an upward override — moves the digest
// and refuses before replacement. A retry of an advance that already landed
// (same stage, `--exit` and an explicitly supplied `--at`, applied to exactly
// that record) is a no-op; the same retry without `--at` is refused.
//
// `upward-override` records an attributable operator's upward override of a
// converged challenge or review stage: one extra pass, bound to the stage and
// to its next unadjudicated round within the recorded cap (above the cap,
// `authorize-cap` is the authority), never before the stage's first
// adjudicated round. It also appends a `kind: other` intervention. The
// override is outstanding until adjudicated or explicitly withdrawn with
// `revoke-upward-override --grant-at <grant.at>`. Withdrawal releases only
// that hold on advancement. Any pass that arrives still owes adjudication.
//
// `directive` persists an attributable human workflow instruction
// (harmon-devkit#1008) into the append-only, hash-chained `directives[]`
// BEFORE the transition it authorizes; lib/directives.mjs is the replay
// every reader shares. It requires `--head` to be the live branch head, binds
// the entry to the open stage_transitions index, ends only confidence stages
// (`--end`; stop-stage defaults to the open stage), and computes the findings
// it carries — every open P0/P1 of an ended stage's latest adjudicated round,
// plus any `--carry` — refusing while a receipted round of that stage is
// unadjudicated. extend-cap also appends the matching cap_authorizations[]
// entry in the same write. Replaying an identical instruction on the same open
// stage is a no-op. Afterwards `transition` refuses an ended stage (until a
// newer directive names it as `--to-stage`) and any stage that bypasses a
// pending destination, records each challenge/review entry's `epoch`,
// `receipt` and `upward-override` refuse an ended stage, and after
// cancel-workflow every write but `intervention` and `close --outcome
// abandoned` refuses.
//
// `--remediation-head`/`--remediation-findings` record an integration
// remediation push on the transition that re-enters integration after it
// (harmon-devkit#1386): the head the push put on the branch and the
// finding ids it answers (integration findings, or challenge/review findings
// deferred to integration). dev-flow-exit.mjs --stage integration
// classifies head moves from that record only.
//
// `--ruling FILE` appends ` [ruling <path> sha256=<hex>]` to the intervention
// note, referencing a no-clobber snapshot in `runs/<run-id>/rulings/<hex>`.
// The snapshot survives close's archive and later edits to the source file.
// run.schema.json closes intervention items, so the digest travels in the note.
//
// Exit codes: 0 written (or an idempotent no-op), 1 refused, 2 usage.
// The state root is resolved from the current directory's
// `git rev-parse --git-common-dir`. For prune and upward-override,
// `--repo-root DIR` selects DIR's common directory.

import { createHash, randomBytes } from 'node:crypto'
import { execFileSync, spawnSync } from 'node:child_process'
import { validateCapAuthorizations } from './lib/cap-authorizations.mjs'
import {
  DIRECTIVE_CONTENT_FIELDS,
  DIRECTIVE_KINDS,
  carriedFindings,
  confidenceStagesBefore,
  directiveLabel,
  directiveRouteRefusal,
  directiveShapeErrors,
  directiveState,
  directiveSummary,
  nextConfidenceRound,
  nextEpoch,
  offRouteDirective,
  offRouteReason,
  roundExhausted,
  openFindingsForStage,
  stageClosedBy,
  transitionRefusal,
} from './lib/directives.mjs'
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  realpathSync,
  renameSync,
  rmdirSync,
  rmSync,
  lstatSync,
  unlinkSync,
  writeFileSync,
  linkSync,
} from 'node:fs'
import { hostname, tmpdir } from 'node:os'
import { basename, dirname, isAbsolute, join, relative, resolve, sep } from 'node:path'
import { fileURLToPath } from 'node:url'
import { SESSION_LIMITS, canonicalTier, validateResolvedPolicy } from './devflow-policy.mjs'
import { LEDGER_DIFF, RECOVERY_PREFIX, adjudicationSources, assembleLogicalRounds, confidenceFinderPlan, ledgerDiffEnv, loadRunDir, recoveredRemediations, validatedIntegrationPasses } from './dev-flow-exit.mjs'
import { classifyIntegrationFinders } from './lib/integration-finder-requirements.mjs'
import { authenticateCheckerCycle, authenticateIntegratorReceipt, authenticatePreCycleRemediation, integratorReceiptObservationErrors } from './lib/integrator-receipt-auth.mjs'
import {
  AUTHORITY_NOTE_PREFIX,
  RETAINED_TERMINAL_SETTLEMENT,
  assertRemediationReviewSettled,
  authorityIdentity,
  authorityNote,
  consumedRequestTimes,
  hasAdmittedReceiptForCycle,
  isCleanTerminalCodexAttach,
  matchingReservesForAttach,
  releasedReviewReservation,
  retainedAuthorities,
  retainedCarryPredecessor,
  retainedCarryReplay,
  retainedCycleOrigin,
  retainedCycleOriginEntry,
  retainedReservation,
  retainedRetryReservation,
  sameAuthoritySnapshot,
  unreceiptedReviewReservations,
  validateAuthority,
} from './lib/integrator-review-authority.mjs'

import { projectRecordBestEffort } from './stage-labels.mjs'

import { checkerCycleHistory, terminalReviewHistory, settledCycleHistory, hasSettledCycleGap } from './lib/checker-cycle-history.mjs'

const ASSET_DIR = dirname(realpathSync(fileURLToPath(import.meta.url)))
const VALIDATOR = join(ASSET_DIR, 'validate-result-schemas.mjs')
const TIMESTAMP = /^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]+)?Z$/
const SAFE_ID = /^[A-Za-z0-9._-]+$/
const INTEGRATION_CHECKER = join(ASSET_DIR, '../../integrate/assets/check-codex-cloud-review.sh')

export class Refusal extends Error {}
export class UsageError extends Error {}

// ---------------------------------------------------------------------------
// Shared helpers (imported by plan-revise.mjs)
// ---------------------------------------------------------------------------

export function stateRoot(cwd = process.cwd(), execute = execFileSync) {
  let common
  try {
    common = execute('git', ['rev-parse', '--path-format=absolute', '--git-common-dir'], {
      cwd,
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'pipe'],
    }).trim()
  } catch (error) {
    if (error.code === 'ETIMEDOUT') throw error
    throw new Refusal('could not resolve the Git common directory from the current directory')
  }
  if (common === '') throw new Refusal('could not resolve the Git common directory from the current directory')
  return { common, root: join(common, 'dev-flow-v2') }
}

export function requireId(name, value) {
  if (typeof value !== 'string' || !SAFE_ID.test(value) || value === '.' || value === '..') {
    throw new UsageError(`--${name} is missing or unsafe (expected ${SAFE_ID})`)
  }
  return value
}

export function resolveAt(value) {
  if (value === undefined) return new Date().toISOString().replace(/\.[0-9]{3}Z$/, 'Z')
  if (!TIMESTAMP.test(value) || !Number.isFinite(Date.parse(value))) {
    throw new UsageError(`--at must be a UTC timestamp like 2026-10-11T12:00:00Z, got ${JSON.stringify(value)}`)
  }
  return value
}

export function isBefore(a, b) {
  return Date.parse(a) < Date.parse(b)
}

// Canonical JSON and chain digest — byte-for-byte the convention
// validate-result-schemas.mjs verifies (sorted keys, undefined dropped).
export function canonicalJson(value) {
  if (value === undefined) return undefined
  if (value === null || typeof value !== 'object') return JSON.stringify(value)
  if (Array.isArray(value)) return `[${value.map((v) => (v === undefined ? 'null' : canonicalJson(v))).join(',')}]`
  const keys = Object.keys(value)
    .filter((k) => value[k] !== undefined)
    .sort()
  return `{${keys.map((k) => `${JSON.stringify(k)}:${canonicalJson(value[k])}`).join(',')}}`
}

export function chainDigest(contentFields, prevDigest) {
  return createHash('sha256')
    .update(canonicalJson({ ...contentFields, prev_digest: prevDigest }), 'utf8')
    .digest('hex')
}

export function sha256File(file) {
  return createHash('sha256').update(readFileSync(file)).digest('hex')
}

function sleepMs(ms) {
  Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms)
}

function ownerAlive(owner) {
  if (!owner || owner.host !== hostname() || !Number.isInteger(owner.pid)) return true
  try {
    process.kill(owner.pid, 0)
    return true
  } catch (error) {
    return error.code === 'EPERM'
  }
}

// withMutex — a short-lived exclusive section around one read-modify-write.
// The mutex is `<target>.wlock`, created O_EXCL and stamped with pid/host. A
// mutex whose owner is a dead process on this host is broken under a
// `.break` directory guard that re-reads the stamp first, so two contenders
// cannot both break it and then both enter.
// Invariant: never enter best-effort network projection from a mutex callback.
// The adapter checks this depth before acquiring its own issue-projection lock.
let mutexDepth = 0
export function mutexHeld() { return mutexDepth !== 0 }
export function withMutex(target, fn, { timeoutMs = 15000 } = {}) {
  const lock = `${target}.wlock`
  const stamp = JSON.stringify({ pid: process.pid, host: hostname(), nonce: randomBytes(8).toString('hex') })
  const deadline = Date.now() + timeoutMs
  for (;;) {
    // The stamp is written whole and linked into place, so the mutex is either
    // absent or carries a complete, attributable owner.
    const temporary = `${lock}.tmp.${process.pid}.${randomBytes(4).toString('hex')}`
    writeFileSync(temporary, stamp)
    let acquired = false
    try {
      linkSync(temporary, lock)
      acquired = true
    } catch (error) {
      if (error.code !== 'EEXIST') throw error
    } finally {
      unlinkSync(temporary)
    }
    if (acquired) break
    // An unreadable stamp (vanished, or not a readable file) falls through to
    // the same deadline and back-off as a live owner, never a hot retry loop.
    let observed = null
    try {
      observed = readFileSync(lock, 'utf8')
    } catch {
      observed = null
    }
    let owner = null
    if (observed !== null) {
      try {
        owner = JSON.parse(observed)
      } catch {
        owner = null
      }
    }
    if (owner && !ownerAlive(owner)) {
      const guard = `${lock}.break`
      try {
        mkdirSync(guard)
        try {
          if (readFileSync(lock, 'utf8') === observed) unlinkSync(lock)
        } catch {
          // already gone — the next attempt decides
        } finally {
          rmdirSync(guard)
        }
        continue
      } catch {
        // another contender is breaking it
      }
    }
    if (Date.now() > deadline) {
      throw new Refusal(`timed out waiting for ${lock}; inspect it (and any ${lock}.break) before retrying`)
    }
    sleepMs(100)
  }
  try {
    mutexDepth++
    return fn()
  } finally {
    mutexDepth--
    try {
      if (readFileSync(lock, 'utf8') === stamp) unlinkSync(lock)
    } catch {
      // nothing to release
    }
  }
}

// The active pointer's lock (harmon-devkit#2437) is dev-flow-monitor.sh's own
// `acquire_lock`, mirrored here so either language waits on, and breaks, the
// other's: `<pointer>.lock` is linked from a claim file and stamped
// `pid|host|uid|nonce|lstart`, where lstart is `LC_ALL=C TZ=UTC ps -o lstart=`
// of the owner. Where the system has a start time that does not follow the
// wall clock, the nonce ends in `.t<start ticks>.<boot id>`; readers from
// before harmon-devkit#2563 ignore the nonce. The owner is:
//   - alive when the host or uid is foreign, or the stamp is malformed;
//   - dead when no process has that pid (ESRCH; a failed ps is inconclusive);
//   - decided by ticks and boot id alone when both the stamp and the running
//     process have them, because a clock step moves lstart for good. Ticks
//     compare only within one time namespace, which is assumed;
//   - otherwise decided by an exact lstart comparison. An older stamp on a
//     stepped clock can therefore still read as dead. Calling it alive instead
//     would hold a lock for ever once its pid is reused.
// Break after 20 consecutive dead observations under a `<lock>.break`
// directory guard. test-run-record.sh pins both directions against the monitor
// itself, so the two copies cannot drift silently.
const BOOT_IDENTITY = 't[0-9]+\\.[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}'
const STAMPED_IDENTITY = new RegExp(`\\.(${BOOT_IDENTITY})$`)

// A process's t<start ticks>.<boot id>, or '' where Linux's /proc cannot say.
// The command name in stat may itself hold spaces and parentheses.
function bootIdentity(pid) {
  try {
    const stat = readFileSync(`/proc/${pid}/stat`, 'utf8')
    const ticks = stat.slice(stat.lastIndexOf(')') + 1).trim().split(/\s+/)[19]
    const identity = `t${ticks}.${readFileSync('/proc/sys/kernel/random/boot_id', 'utf8').trim()}`
    return new RegExp(`^${BOOT_IDENTITY}$`).test(identity) ? identity : ''
  } catch {
    return ''
  }
}

function processStart(pid) {
  try {
    return execFileSync('ps', ['-o', 'lstart=', '-p', String(pid)], {
      encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'], env: { ...process.env, LC_ALL: 'C', TZ: 'UTC' },
    }).trim()
  } catch {
    return ''
  }
}

function readPointerLockOwner(lock) {
  try {
    return readFileSync(lock, 'utf8').replace(/\n+$/, '')
  } catch {
    return ''
  }
}

function pointerLockOwnerAlive(owner) {
  const [pid, host, uid, nonce, ...start] = owner.split('|')
  if (host !== hostname() || uid !== String(process.getuid()) || !/^[0-9]+$/.test(pid ?? '') || start.join('|') === '') return true
  const recorded = STAMPED_IDENTITY.exec(nonce)?.[1]
  const running = recorded ? bootIdentity(pid) : ''
  if (running !== '') return running === recorded
  const current = processStart(pid)
  if (current !== '') return current === start.join('|')
  try {
    process.kill(Number(pid), 0)
    return true
  } catch (error) {
    return error.code !== 'ESRCH'
  }
}

function breakStalePointerLock(lock, expected) {
  const guard = `${lock}.break`
  try {
    mkdirSync(guard)
  } catch {
    return
  }
  try {
    const current = readPointerLockOwner(lock)
    if (current !== expected || pointerLockOwnerAlive(current)) return
    const dead = `${lock}.dead.${process.pid}.${randomBytes(4).toString('hex')}`
    try {
      renameSync(lock, dead)
      unlinkSync(dead)
    } catch {
      // another contender moved it first
    }
  } finally {
    try { rmdirSync(guard) } catch { /* already gone */ }
  }
}

// Returns the release function; a lock still held after 600 polls refuses.
export function acquirePointerLock(pointer) {
  const lock = `${pointer}.lock`
  const start = processStart(process.pid)
  if (start === '') throw new Refusal('could not identify the pointer lock owner')
  const identity = bootIdentity(process.pid)
  const nonce = `n${process.pid}.${randomBytes(6).toString('hex')}${identity && `.${identity}`}`
  const owner = `${process.pid}|${hostname()}|${process.getuid()}|${nonce}|${start}`
  const claim = `${lock}.claim.${process.pid}.${randomBytes(4).toString('hex')}`
  writeFileSync(claim, `${owner}\n`)
  try {
    let attempts = 0
    let nonfile = 0
    let deadOwner = ''
    let deadObservations = 0
    for (;;) {
      try {
        linkSync(claim, lock)
        break
      } catch (error) {
        if (error.code !== 'EEXIST') throw error
      }
      if (++attempts >= 600) throw new Refusal(`pointer state remains locked; inspect ${lock} before retrying`)
      let regular
      try {
        regular = lstatSync(lock).isFile()
      } catch (error) {
        if (error.code !== 'ENOENT') throw error
        // Released between link and lookup. Count even this retry.
        nonfile = 0
      }
      if (!regular) {
        deadObservations = 0
        if (regular === false && ++nonfile >= 3) throw new Refusal(`pointer lock is not a file: ${lock}`)
        sleepMs(100)
        continue
      }
      nonfile = 0
      const observed = readPointerLockOwner(lock)
      if (observed !== '' && !pointerLockOwnerAlive(observed)) {
        deadObservations = observed === deadOwner ? deadObservations + 1 : 1
        deadOwner = observed
        if (deadObservations >= 20) {
          breakStalePointerLock(lock, observed)
          deadOwner = ''
          deadObservations = 0
          continue
        }
      } else {
        deadOwner = ''
        deadObservations = 0
      }
      sleepMs(100)
    }
  } finally {
    try { unlinkSync(claim) } catch { /* already gone */ }
  }
  return () => {
    if (readPointerLockOwner(lock) === owner) {
      try { unlinkSync(lock) } catch { /* nothing to release */ }
    }
  }
}

export function readJson(file, label) {
  let text
  try {
    text = readFileSync(file, 'utf8')
  } catch {
    throw new Refusal(`${label} not found: ${file}`)
  }
  try {
    return JSON.parse(text)
  } catch {
    throw new Refusal(`${label} is not valid JSON: ${file}`)
  }
}

// A run record is always validated in strict mode: its own receipts bind the
// stages, and every adjudication document beside it is supplied (or the
// confirmed-zero flag when there is none) — the review skill's recipe for
// every run.json replacement. The candidate sits beside run.json, so both
// share one run directory.
function contextArgs(kind, file) {
  if (kind !== 'run') return []
  const directory = join(dirname(file), 'adjudications')
  const documents = existsSync(directory)
    ? readdirSync(directory)
        .filter((name) => name.endsWith('.json'))
        .sort()
    : []
  const adjudications =
    documents.length === 0 ? ['--no-adjudications'] : documents.flatMap((name) => ['--adjudication', join(directory, name)])
  return ['--receipts', file, ...adjudications]
}

function runValidator(kind, file, execute = execFileSync) {
  try {
    execute(process.execPath, [VALIDATOR, kind, file, ...contextArgs(kind, file)], {
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'pipe'],
    })
    return null
  } catch (error) {
    if (error.code === 'ETIMEDOUT') throw error
    return `${error.stderr || ''}${error.stdout || ''}`.trim() || `validator exited ${error.status}`
  }
}

export function validateFile(kind, file, label, execute) {
  const failure = runValidator(kind, file, execute)
  if (failure !== null) throw new Refusal(`${label} failed \`${kind}\` validation:\n${failure}`)
}

// validatedCandidate writes a candidate beside its canonical record and proves
// it through the same strict validator used by every replacement. Its caller
// either renames it (a writer) or removes it (a read-only precheck).
function validatedCandidate(kind, canonical, document) {
  const candidate = `${canonical}.candidate.${process.pid}.${randomBytes(4).toString('hex')}`
  writeFileSync(candidate, `${JSON.stringify(document, null, 2)}\n`)
  const failure = runValidator(kind, candidate)
  if (failure !== null) {
    unlinkSync(candidate)
    throw new Refusal(`candidate refused by \`${kind}\` validation; ${canonical} is unchanged:\n${failure}`)
  }
  return candidate
}

// writeValidated — the candidate, validate, rename, readback sequence.
export function writeValidated(kind, canonical, document) {
  const candidate = validatedCandidate(kind, canonical, document)
  renameSync(candidate, canonical)
  const readback = runValidator(kind, canonical)
  if (readback !== null) {
    throw new Refusal(`BLOCKER: ${canonical} failed readback validation after rename:\n${readback}`)
  }
}

function validateCandidate(kind, canonical, document) {
  const candidate = validatedCandidate(kind, canonical, document)
  try {
    return null
  } finally {
    try {
      unlinkSync(candidate)
    } catch (error) {
      // Another validator may have removed a candidate concurrently. Every
      // other cleanup failure means the read-only precheck did not complete.
      if (error?.code !== 'ENOENT') throw error
    }
  }
}

// ---------------------------------------------------------------------------
// Slate lock
// ---------------------------------------------------------------------------
//
// One lock file per slate under `<root>/locks/<slate-id>.json`, recording the
// holding session and the slate's scope: its milestone (when milestone-backed)
// and its issue set. Acquisition runs under the locks directory's mutex and is
// refused while another session holds the same slate id, the same milestone,
// or any of the same issues — so the same work opened under a second slate id
// is refused too. A session re-acquiring its own lock is a no-op.

function lockPaths(root, slate) {
  const dir = join(root, 'locks')
  return { dir, file: join(dir, `${slate}.json`), registry: join(dir, 'registry') }
}

// readValidatedPlan — the slate's plan document after `validate-result-schemas.mjs
// plan` accepts it, or null when no plan exists. Lock scope and run ownership
// use this full read. The reservation scan reads a projection under the
// dispatch mutex.
function readValidatedPlan(root, slate, execute) {
  const file = join(root, 'slates', slate, 'plan.json')
  if (!existsSync(file)) return null
  validateFile('plan', file, `slate ${slate}'s ${file}`, execute)
  const document = readJson(file, 'plan')
  if (document.slate_id !== slate) {
    throw new Refusal(`${file} records slate_id ${JSON.stringify(document.slate_id)}, not ${slate}; a plan is bound to its slate directory`)
  }
  return document
}

// currentPlan — the slate's latest plan revision, or null when no plan exists.
export function currentPlan(root, slate, execute) {
  const document = readValidatedPlan(root, slate, execute)
  if (document === null) return null
  const file = join(root, 'slates', slate, 'plan.json')
  const plan = Array.isArray(document.revisions) ? document.revisions.at(-1)?.plan : null
  if (!Array.isArray(plan?.issues) || !Array.isArray(plan?.lanes)) throw new Refusal(`plan has no readable issues and lanes: ${file}`)
  return plan
}

// readRunOwner — the run's recorded owning slate, or null before its first
// helper write. The record is created whole (temp file, then link), so an
// empty or partial one is never written here and is refused as malformed.
function readRunOwner(root, runId) {
  const ownerFile = join(root, 'runs', runId, 'owner-slate')
  if (!existsSync(ownerFile)) return null
  const owner = readFileSync(ownerFile, 'utf8').trim()
  if (!SAFE_ID.test(owner) || owner === '.' || owner === '..') {
    throw new Refusal(`owner record ${ownerFile} is empty or malformed; inspect it before writing this run`)
  }
  return owner
}

// assertRunOwner — refuse a run another slate owns. Runs before the slate
// lock is taken, so a refused write leaves no lock behind.
export function assertRunOwner(root, slate, runId) {
  const owner = readRunOwner(root, runId)
  if (owner !== null && owner !== slate) throw new Refusal(`run ${runId} is owned by slate ${owner}, not ${slate}; refusing`)
  return owner
}

// The plan writer validates the full document at publication. The cross-slate
// scan binds just the latest snapshot and projects the lanes that reserve IDs.
function readPlanReservations(root, slate) {
  const file = join(root, 'slates', slate, 'plan.json')
  const refuse = (cause) => new Refusal(`cannot determine reservations for locked slate ${slate} (${file}): ${cause}`)
  let source
  try {
    source = readFileSync(file, 'utf8')
  } catch (error) {
    // A lock can be acquired before the genesis plan is published.
    if (error.code === 'ENOENT') return []
    throw refuse(`cannot read plan (${error.code ?? error.message})`)
  }
  let document
  try {
    document = JSON.parse(source)
  } catch {
    throw refuse('plan is not valid JSON')
  }
  if (document?.schema !== 1) throw refuse(`plan schema is ${JSON.stringify(document?.schema)}, expected 1`)
  if (document.slate_id !== slate) throw refuse(`plan records slate_id ${JSON.stringify(document.slate_id)}, not ${slate}`)
  const { revisions } = document
  if (!Array.isArray(revisions) || revisions.length === 0) throw refuse('plan has no latest revision')
  const { seq, plan, at, reason, prev_digest, digest } = revisions.at(-1) ?? {}
  if (!Array.isArray(plan?.lanes) || (plan.retained_lanes !== undefined && !Array.isArray(plan.retained_lanes))) {
    throw refuse('latest revision has invalid lanes or retained_lanes')
  }
  let expectedDigest
  try {
    expectedDigest = chainDigest({ seq, plan, at, reason }, prev_digest)
  } catch (error) {
    throw refuse(`cannot digest latest revision (${error.message})`)
  }
  if (digest !== expectedDigest) throw refuse('latest revision digest does not match its content')
  const lanes = [...plan.lanes, ...(plan.retained_lanes ?? []).map((retained) => retained?.lane)]
  return lanes.map((entry) => {
    const { run_id, lane } = entry ?? {}
    if (typeof lane !== 'string' || lane.length === 0) throw refuse('latest revision has a missing or invalid lane name')
    try {
      requireId('run-id', run_id)
    } catch {
      throw refuse(`lane ${lane} has an invalid run_id ${JSON.stringify(run_id)}`)
    }
    return { run_id, lane }
  })
}

// The caller holds the dispatch mutex through reservation publication.
export function assertRunIdsAvailable(root, slate, runIds) {
  if (runIds.size === 0) return
  for (const runId of runIds) {
    const owner = assertRunOwner(root, slate, requireId('run-id', runId))
    const directory = join(root, 'runs', runId)
    if (owner === null && existsSync(directory)) {
      throw new Refusal(`run ${runId} has an existing directory without an owner-slate record: ${directory}`)
    }
  }
  const slates = join(root, 'slates')
  if (!existsSync(slates)) return
  for (const entry of readdirSync(slates, { withFileTypes: true })) {
    if (!entry.isDirectory() || entry.name === slate) continue
    if (!existsSync(lockPaths(root, entry.name).file)) continue
    const owner = readPlanReservations(root, entry.name).find((lane) => runIds.has(lane.run_id))
    if (owner) {
      throw new Refusal(`run ${owner.run_id} is reserved by locked slate ${entry.name} (lane ${owner.lane})`)
    }
  }
}

// bindRunToSlate — a run's owning slate is recorded once, at its first helper
// write, in `runs/<run-id>/owner-slate`. That first write requires the run to
// be a lane in some revision of this slate's plan; every later write only
// requires the locked slate to equal the recorded owner, so a run retired from
// the current revision still writes and closes.
export function bindRunToSlate(root, slate, runId) {
  const ownerFile = join(root, 'runs', runId, 'owner-slate')
  assertRunCanBindToSlate(root, slate, runId)
  if (readRunOwner(root, runId) === null) {
    mkdirSync(dirname(ownerFile), { recursive: true })
    const temporary = `${ownerFile}.tmp.${process.pid}.${randomBytes(4).toString('hex')}`
    writeFileSync(temporary, `${slate}\n`)
    try {
      linkSync(temporary, ownerFile)
    } catch (error) {
      if (error.code !== 'EEXIST') throw error
    } finally {
      unlinkSync(temporary)
    }
  }
  assertRunOwner(root, slate, runId)
}

// assertRunCanBindToSlate is bindRunToSlate without its one durable write.
// Promotion's --check mode uses it after lock ownership has been proven: a
// prospective first binding must be in a validated plan, but checking it must
// never create owner-slate. The writer still calls bindRunToSlate before its
// real mutation, so a successful check cannot authorize a later write.
function assertRunCanBindToSlate(root, slate, runId) {
  if (readRunOwner(root, runId) !== null) {
    assertRunOwner(root, slate, runId)
    return
  }
  const revisions = readValidatedPlan(root, slate)?.revisions ?? []
  if (!Array.isArray(revisions) || !revisions.some((revision) => [...(revision?.plan?.lanes ?? []), ...(revision?.plan?.retained_lanes ?? []).map((entry) => entry.lane)].some((lane) => lane?.run_id === runId))) {
    throw new Refusal(`run ${runId} is not a lane in any revision of slate ${slate}'s plan; refusing to write it under this slate`)
  }
}

// The wire format keeps issue numbers numeric. Graph algorithms use conductor
// numbers or qualified foreign IDs; never join two repositories by number alone.
export function repository(value) {
  if (typeof value !== 'string' || !/^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/.test(value) ||
      value.split('/').some((part) => ['.', '..'].includes(part))) throw new Refusal(`invalid repository ${value}`)
  return value.toLowerCase()
}

export function originRepository(cwd = process.cwd(), execute) {
  const origin = git(['remote', 'get-url', 'origin'], cwd, execute)
  const match = /^(?:https:\/\/github\.com\/|git@github\.com:|ssh:\/\/git@github\.com\/)([^/]+\/[^/]+?)(?:\.git)?\/?$/.exec(origin)
  if (!match) throw new Refusal(`origin is not a supported GitHub repository: ${origin}`)
  return repository(match[1])
}

export function issueKey(plan, value, repo) {
  if (typeof value === 'string' && value.includes('#')) {
    const [owner, number] = value.split('#')
    if (!/^[1-9][0-9]*$/.test(number ?? '') || value.split('#').length !== 2) throw new Refusal(`invalid issue identity ${value}`)
    return issueKey(plan, Number(number), owner)
  }
  if (!Number.isSafeInteger(value) || value < 1) throw new Refusal(`invalid issue number ${value}`)
  const conductor = plan.repo === undefined ? undefined : repository(plan.repo)
  const target = repo === undefined ? conductor : repository(repo)
  return target === undefined || target === conductor ? value : `${target}#${value}`
}

export function itemKey(plan, item, field = 'number') {
  return issueKey(plan, item[field], item.repo)
}

export function itemRepository(plan, item) {
  return item.repo === undefined ? (plan.repo === undefined ? undefined : repository(plan.repo)) : repository(item.repo)
}

// A pure projection, also used by the validator after checking the wire schema
// and digest chain. Numeric fields become graph IDs only in this private copy.
export function planGraph(wire) {
  const plan = structuredClone(wire)
  if (plan.repo !== undefined) plan.repo = repository(plan.repo)
  const numericKey = (value, repo) => {
    if (!Number.isSafeInteger(value)) throw new Refusal('wire issue numbers must be integers; qualify them with repo')
    return issueKey(plan, value, repo)
  }
  for (const issue of plan.issues ?? []) {
    issue.number = numericKey(issue.number, issue.repo)
    if (issue.blocked_by !== undefined) issue.blocked_by = issue.blocked_by.map((n) => numericKey(n, issue.repo))
  }
  for (const lane of [...(plan.lanes ?? []), ...(plan.retained_lanes ?? []).map((entry) => entry.lane)]) lane.issue = numericKey(lane.issue, lane.repo)
  for (const wave of plan.waves ?? []) wave.issues = wave.issues.map((n) => issueKey(plan, n))
  for (const overlap of plan.overlaps ?? []) {
    overlap.issue_a = numericKey(overlap.issue_a, overlap.repo)
    overlap.issue_b = numericKey(overlap.issue_b, overlap.repo)
    if (overlap.merge_dependency) for (const side of ['before', 'after']) {
      overlap.merge_dependency[side] = numericKey(overlap.merge_dependency[side], overlap.repo)
    }
  }
  for (const entry of plan.merge_queue ?? []) entry.issue = numericKey(entry.issue, entry.repo)
  return plan
}

export function planWire(graph) {
  const plan = structuredClone(graph)
  const number = (id) => typeof id === 'string' ? Number(id.split('#')[1]) : id
  const restore = (item, field) => {
    if (typeof item[field] === 'string') item.repo = item[field].split('#')[0]
    item[field] = number(item[field])
  }
  for (const issue of plan.issues ?? []) {
    restore(issue, 'number')
    if (issue.blocked_by !== undefined) issue.blocked_by = issue.blocked_by.map(number)
  }
  for (const lane of [...(plan.lanes ?? []), ...(plan.retained_lanes ?? []).map((entry) => entry.lane)]) restore(lane, 'issue')
  for (const overlap of plan.overlaps ?? []) {
    restore(overlap, 'issue_a'); restore(overlap, 'issue_b')
    for (const side of ['before', 'after']) overlap.merge_dependency[side] = number(overlap.merge_dependency[side])
  }
  for (const entry of plan.merge_queue ?? []) restore(entry, 'issue')
  return plan
}

function normalizeScope({ milestone, issues }) {
  const set = [...new Set(issues ?? [])].sort((a, b) => String(a).localeCompare(String(b), 'en', { numeric: true }))
  return { milestone: milestone ?? null, issues: set }
}

function readLock(file) {
  const lock = readJson(file, 'slate lock')
  if (typeof lock.session !== 'string' || !Array.isArray(lock.issues) ||
      (Object.hasOwn(lock, 'owner_token_digest') && !/^[0-9a-f]{64}$/.test(lock.owner_token_digest ?? ''))) {
    throw new Refusal(`slate lock is malformed: ${file}`)
  }
  return lock
}

// A session is a display name; only the token proves ownership of a new lock.
// Token-less locks predate this contract and remain usable until released.
function assertLockOwner(held, session, ownerToken) {
  if (held.session !== session) {
    throw new Refusal(`slate ${held.slate_id} is locked by session ${held.session}; refusing`)
  }
  if (!Object.hasOwn(held, 'owner_token_digest')) {
    console.error('warning: legacy slate lock authorizes by session; use lock release then lock acquire to upgrade')
    return
  }
  if (typeof ownerToken !== 'string' || createHash('sha256').update(ownerToken).digest('hex') !== held.owner_token_digest) {
    throw new Refusal('slate lock owner token does not match; pass the token from the original lock acquire output with --owner-token; only if the token is truly lost, recover with operator-confirmed lock release --force --reason, then lock acquire')
  }
}

// acquireSlateLock — the lock's issue set is the plan's whenever a plan
// exists, re-derived on every acquisition; --issues is accepted only before
// there is a plan, or when it equals the plan's set. The milestone is
// recorded from --milestone (the plan schema carries none) and never changes
// once recorded. Every acquisition that records a new or changed scope is
// checked against every other session's lock.
function validateSlateLock({ root, slate, session, ownerToken = process.env.RUN_RECORD_OWNER_TOKEN, milestone, issues, create = false }, execute) {
  const { dir, file, registry } = lockPaths(root, slate)
  const plan = currentPlan(root, slate, execute)
  let conductor = plan?.repo
  if (conductor === undefined) {
    try {
      conductor = originRepository(undefined, execute)
    } catch (error) {
      if (error.code === 'ETIMEDOUT') throw error
      // Legacy local fixtures may have no origin.
    }
  }
  const identity = { repo: conductor }
  const lockKey = (value) => issueKey(identity, value)
  const planned = plan === null ? null : normalizeScope({ issues: plan.issues.map((issue) => itemKey(plan, issue)) }).issues
  const outside = (reserved) => (planned ?? []).filter((n) => !reserved.map(lockKey).includes(lockKey(n)))
  const held = existsSync(file) ? readLock(file) : null
  if (held === null && !create) {
    throw new Refusal(`slate ${slate} is unlocked; run lock acquire with --slate, --session and --issues first`)
  }
  if (held !== null) assertLockOwner(held, session, ownerToken)
  if (held !== null && milestone !== undefined && held.milestone !== null && held.milestone !== milestone) {
    throw new Refusal(`slate ${slate} is locked for milestone ${held.milestone}, not ${milestone}`)
  }
  // The reservation is taken before the plan is published (--issues), and
  // the canonical plan must stay inside it; a slate with no lock yet falls
  // back to the plan's own issue set.
  const scope = normalizeScope({
    milestone: held?.milestone ?? milestone,
    issues: (issues !== undefined ? issues : (held?.issues ?? planned))?.map(lockKey),
  })
  const unreserved = outside(scope.issues)
  if (unreserved.length > 0) {
    throw new Refusal(
      `slate ${slate}'s plan names issue(s) ${unreserved.join(', ')} outside the reserved scope (${scope.issues.join(',')}); reserve them with \`lock acquire --issues\` before publishing the plan`,
    )
  }
  if (scope.milestone === null && scope.issues.length === 0) {
    throw new Refusal(
      `slate ${slate} has no lock yet and no scope to record: pass --milestone and/or --issues, or write its plan.json first`,
    )
  }
  if (held !== null && canonicalJson(scope) === canonicalJson({ milestone: held.milestone ?? null, issues: held.issues })) {
    return { dir, file, registry, held, scope, changed: false }
  }
  for (const name of readdirSync(dir)) {
    if (!name.endsWith('.json') || name === `${slate}.json`) continue
    const other = readLock(join(dir, name))
    if (scope.milestone !== null && other.milestone === scope.milestone) {
      throw new Refusal(
        `milestone ${scope.milestone} is already locked by session ${other.session} under slate ${other.slate_id}; refusing`,
      )
    }
    const shared = scope.issues.filter((n) => other.issues.map(lockKey).includes(lockKey(n)))
    if (shared.length > 0) {
      throw new Refusal(
        `issue(s) ${shared.join(', ')} are already locked by session ${other.session} under slate ${other.slate_id}; refusing`,
      )
    }
  }
  return { dir, file, registry, held, scope, changed: true }
}

export function checkSlateLock(args, execute) {
  const { dir, registry } = lockPaths(args.root, args.slate)
  if (!existsSync(dir)) return validateSlateLock(args, execute)
  return withMutex(registry, () => validateSlateLock(args, execute))
}

export function acquireSlateLock({ root, slate, session, ownerToken = process.env.RUN_RECORD_OWNER_TOKEN, milestone, issues, create = false }) {
  const { dir, file, registry } = lockPaths(root, slate)
  mkdirSync(dir, { recursive: true })
  return withMutex(registry, () => {
    const { held, scope, changed } = validateSlateLock({ root, slate, session, ownerToken, milestone, issues, create })
    if (!changed) return held
    const mintedToken = held === null ? randomBytes(32).toString('hex') : null
    const lock = { schema: 1, slate_id: slate, session, ...scope, acquired_at: held?.acquired_at ?? resolveAt(undefined),
      ...(held === null ? { owner_token_digest: createHash('sha256').update(mintedToken).digest('hex') }
        : Object.hasOwn(held, 'owner_token_digest') ? { owner_token_digest: held.owner_token_digest } : {}),
    }
    const temporary = `${file}.tmp.${process.pid}`
    writeFileSync(temporary, `${JSON.stringify(lock, null, 2)}\n`)
    renameSync(temporary, file)
    // Only a fresh explicit acquisition may print the token. The transient
    // `created` flag never reaches the lock file or status output.
    return held === null ? { ...lock, created: true, mintedToken } : lock
  })
}

export function releaseSlateLock({ root, slate, session, ownerToken = process.env.RUN_RECORD_OWNER_TOKEN, force, reason }) {
  if (force && (typeof reason !== 'string' || reason.trim() === '')) {
    throw new UsageError('--force requires --reason')
  }
  const { dir, file, registry } = lockPaths(root, slate)
  if (!existsSync(dir)) return null
  return withMutex(registry, () => {
    if (!existsSync(file)) return null
    const held = readLock(file)
    if (!force) assertLockOwner(held, session, ownerToken)
    if (force) {
      // Retain the observed owner and the operator's attribution BEFORE
      // removing the reservation. If audit publication fails, keep the lock.
      // This records intent: a crash before unlink may leave the lock held.
      const audit = { action: 'force-release', at: resolveAt(undefined), session, reason, lock: held }
      const auditPath = join(dir, 'recoveries', slate, `${randomBytes(16).toString('hex')}.json`)
      publishExclusive(auditPath, `${JSON.stringify(audit, null, 2)}\n`, 'lock recovery')
    }
    unlinkSync(file)
    return held
  })
}

// ---------------------------------------------------------------------------
// Run-record writes
// ---------------------------------------------------------------------------

const OUTCOME_FIELDS = ['outcome', 'at']
const TAKEOVER_FIELDS = ['kind', 'slate', 'session', 'actor', 'reason', 'pr', 'terminal_digest', 'at', 'head', 'gate_fingerprint']
const ESCAPE_FIELDS = ['introducing_pr', 'missed_stage', 'finder', 'class', 'at']
const PR_FIELDS = ['number', 'url', 'bound_at']

function appendChain(entries, fields, content) {
  const prev = entries.length === 0 ? 'genesis' : entries.at(-1).digest
  const picked = Object.fromEntries(fields.map((field) => [field, content[field]]))
  return [...entries, { seq: entries.length, ...picked, prev_digest: prev, digest: chainDigest(picked, prev) }]
}

// guardTimestamp — every new entry: the run must still be open (any terminal
// outcome, promotion included, ends it) and the entry no earlier than
// started_at.
function guardTimestamp(record, at) {
  if (record.outcome !== null) {
    throw new Refusal(`run already ended with outcome ${record.outcome}; no entry is written after a run ends`)
  }
  if (typeof record.started_at === 'string' && isBefore(at, record.started_at)) {
    throw new Refusal(`${at} is before the run's started_at ${record.started_at}`)
  }
}

function closeLastExit(record, exit, { required }) {
  const transitions = record.stage_transitions
  const last = transitions.at(-1)
  if (typeof last.exit === 'string' && last.exit.trim() !== '') {
    if (exit !== undefined && exit !== last.exit) {
      throw new Refusal(`stage ${last.stage} already recorded exit ${JSON.stringify(last.exit)}; an exit is never rewritten`)
    }
    return
  }
  if (exit === undefined || exit.trim() === '') {
    if (required) throw new Refusal(`--exit is required: stage ${last.stage} has no recorded exit yet`)
    return
  }
  last.exit = exit
}

// ---------------------------------------------------------------------------
// Human workflow directives (harmon-devkit#1008). lib/directives.mjs is the
// one replay; every helper here turns its answer into a Refusal.
// ---------------------------------------------------------------------------

// The refusal when a round in the current epoch exhausted its finders.
function exhaustedRefusal(stage, round) {
  return `${stage} round ${round} exhausted a finder; no later ${stage} round is admitted until a directive reopens ${stage}`
}

function replayed(read) {
  try {
    return read()
  } catch (error) {
    if (error instanceof Refusal || error instanceof UsageError) throw error
    throw new Refusal(error.message)
  }
}

// A cancelled workflow accepts only the abandoning close and plain notes.
function refuseAfterCancel(record, command) {
  // `directive` applies the cancellation rule itself, after recognizing an
  // exact replay of an instruction already recorded (the cancellation's own).
  if (['close', 'intervention', 'directive'].includes(command)) return
  const { cancelled } = replayed(() => directiveState(record))
  if (cancelled) throw new Refusal(`the workflow was cancelled by ${directiveLabel(cancelled)}; only \`close --outcome abandoned\` remains`)
}

// The run-wide round count of a confidence stage so far: the highest round
// any receipted pass or recorded slot failure names.
function stageInvocations(record, stage) {
  const pattern = new RegExp(`^${stage}-r([1-9][0-9]*)-`)
  const rounds = receiptedPassNames(record).map((name) => pattern.exec(name)).filter(Boolean).map((match) => Number(match[1]))
  for (const failure of record.slot_failures ?? []) if (failure.stage === stage) rounds.push(failure.round)
  return Math.max(0, ...rounds)
}

function runAdjudications(runDir) {
  const directory = join(runDir, 'adjudications')
  if (!existsSync(directory)) return []
  return readdirSync(directory)
    .filter((name) => name.endsWith('.json'))
    .sort()
    .map((name) => readJson(join(directory, name), 'adjudication'))
}

function listFlag(args, flag) {
  if (args[flag] === undefined) return undefined
  const items = args[flag].split(',').map((item) => item.trim()).filter(Boolean)
  if (items.length === 0) throw new UsageError(`--${flag} needs one or more comma-separated values`)
  return items
}

// Slot coverage alone calls both cases exhausted. With a completed pass and
// a disclosed finder shortfall, the round still awaits adjudication.
function awaitsShortfallAdjudication(record, policy, stage, round) {
  return policy?.policy_schema_version === 3 && policy.run.breadth.on_shortfall.value === 'disclose' &&
    receiptedPassNames(record).some((name) => name.startsWith(`${stage}-r${round}-`)) &&
    !record.slot_failures.some((f) => f.stage === stage && f.round === round && f.reason !== 'finder_unavailable')
}

// pendingRound — the round of a confidence stage the run has entered that is
// still being collected (nextConfidenceRound's `pending`: started by a
// receipted pass or a recorded slot failure, neither adjudicated nor
// exhausted), with whether any pass of it is receipted; null when there is
// none, and for a stage never entered (it has no evidence to look up).
function pendingRound(record, runDir, stage, adjudicated) {
  if (!record.stage_transitions.some((transition) => transition.stage === stage)) return null
  const policy = existsSync(join(runDir, 'policy.json')) ? readJson(join(runDir, 'policy.json'), 'run policy projection') : null
  const slots = policy ? [...resolvedSlots(record, runDir, stage, policy)] : []
  const { pending, exhausted } = nextConfidenceRound(record, stage, adjudicated, slots)
  if (exhausted !== undefined) {
    return awaitsShortfallAdjudication(record, policy, stage, exhausted) ? { round: exhausted, receipted: true } : null
  }
  if (pending === undefined) return null
  return { round: pending, receipted: receiptedPassNames(record).some((name) => name.startsWith(`${stage}-r${pending}-`)) }
}

function pendingRoundText({ round, receipted }) {
  return receipted
    ? `round ${round} is receipted but neither adjudicated nor exhausted`
    : `round ${round} has a recorded slot failure but other slots are still outstanding, so it is neither adjudicated nor exhausted`
}

// unresolvedEvidence — what a directive leaving or reopening `stage` without
// ending it would orphan, or null: a round still being collected
// (pendingRound — receipted, or started only by a recorded slot failure), or
// a finding received in a never-adjudicated round (one a finder's exhaustion
// closed) that no directive has carried. Adjudicated rounds, carried
// findings and exhausted rounds that received none are resolved.
function unresolvedEvidence(record, runDir, stage) {
  const adjudicated = adjudicatedRounds(runDir, stage)
  const pending = pendingRound(record, runDir, stage, adjudicated)
  if (pending !== null) return pendingRoundText(pending)
  const carried = new Set(carriedFindings(record).map((entry) => entry.finding_id))
  const pattern = new RegExp(`^${stage}-r([1-9][0-9]*)-`)
  for (const name of receiptedPassNames(record)) {
    const match = pattern.exec(name)
    if (!match || adjudicated.includes(Number(match[1]))) continue
    const orphaned = (readJson(join(runDir, 'passes', `${name}.json`), 'receipted pass').payload?.findings ?? [])
      .map((finding) => finding.id).filter((id) => !carried.has(id))
    if (orphaned.length > 0) return `round ${match[1]} holds received finding(s) ${orphaned.join(', ')} that were never adjudicated and that no directive carries`
  }
  return null
}

// The findings a directive carries: every open finding of every stage it
// ends (computed, never chosen), plus any --carry the caller adds. Each keeps
// the priority its round adjudicated — or, in a round another finder's
// recorded exhaustion left unadjudicatable, the priority its finder reported.
// Any other receipted round of an ended stage that has no adjudication yet
// would lose its findings, so it refuses.
function carriedFor(record, runDir, ended, extra = []) {
  const adjudications = runAdjudications(runDir)
  const carried = new Map()
  for (const stage of ended) {
    // A round started only by a slot failure, its other slots outstanding,
    // has nothing to carry yet but can still be completed: ending the stage
    // now would strand it. A pending round with receipts keeps the refusal
    // below.
    const started = pendingRound(record, runDir, stage, adjudicatedRounds(runDir, stage))
    if (started !== null && !started.receipted) {
      throw new Refusal(`${stage} ${pendingRoundText(started)}; complete or exhaust it before a directive ends ${stage}`)
    }
    const adjudicated = new Set(adjudicatedRounds(runDir, stage))
    const pattern = new RegExp(`^${stage}-r([1-9][0-9]*)-`)
    const receipted = receiptedPassNames(record).filter((name) => pattern.test(name))
    const pendingRounds = [...new Set(receipted.map((name) => Number(pattern.exec(name)[1])))].filter((round) => !adjudicated.has(round))
    for (const entry of openFindingsForStage(adjudications, stage)) carried.set(entry.finding_id, entry)
    for (const round of pendingRounds) {
      // A round the record proves exhausted (lib/directives.mjs roundExhausted:
      // every configured slot covered once by a pass or a recorded failure, at
      // least one failed) can never be adjudicated (adjudicate refuses an
      // incomplete round). Its received findings are carried with the
      // priority their finder reported; nothing is adjudicated on their
      // behalf. Any other unadjudicated round is adjudicated first.
      const received = receipted.filter((name) => name.startsWith(`${stage}-r${round}-`))
      // Without the run's policy projection the configured slots are unknown,
      // so exhaustion cannot be proven and the ordinary refusal stands.
      const slots = existsSync(join(runDir, 'policy.json')) ? [...resolvedSlots(record, runDir, stage)] : []
      const exhausted = roundExhausted(record, stage, [...adjudicated], slots, round)
      if (!exhausted || started?.round === round) {
        throw new Refusal(`${stage} round ${round} is receipted but not adjudicated; adjudicate it before a directive ends ${stage}, so its findings are carried rather than lost`)
      }
      for (const name of received) {
        for (const finding of readJson(join(runDir, 'passes', `${name}.json`), 'receipted pass').payload?.findings ?? []) {
          carried.set(finding.id, { finding_id: finding.id, reported_priority: finding.priority })
        }
      }
    }
  }
  const index = new Map(adjudications.flatMap((doc) => (doc.adjudications ?? []).map((entry) => [entry.finding_id, entry])))
  for (const id of extra) {
    const entry = index.get(id)
    if (!entry) throw new Refusal(`--carry ${id} is not an adjudicated finding of this run`)
    if (!carried.has(id)) carried.set(id, { finding_id: id, adjudicated_priority: entry.adjudicated_priority })
  }
  return [...carried.values()]
}

// The explicitly requested carries, as recorded: sorted, distinct, and
// absent when none was requested (so older entries digest unchanged).
function requestedCarry(args) {
  const ids = [...new Set(listFlag(args, 'carry') ?? [])].sort()
  return ids.length > 0 ? ids : undefined
}

// priorDirective — THE replay check (harmon-devkit#1008). A command is
// recognized from the record alone: each candidate entry supplies its own
// source stage and transition index (and stop-stage's default --end), never
// the live stage the run has since moved to, and the instruction is compared
// through what was recorded of it — every field but the carry the writer
// derived, which later state could change; the explicitly requested carry is
// recorded (carry_requested), so a different --carry is a different command.
// An explicit --at matches only that exact moment, anywhere in history;
// without --at, only the most recent directive can be the one retried — a
// renewal is a new --at. Returns the matched entry.
function priorDirective(record, args, atExplicit) {
  const history = record.directives ?? []
  const identity = (entry) => canonicalJson(Object.fromEntries(DIRECTIVE_CONTENT_FIELDS
    .filter((field) => field !== 'carried_findings').map((field) => [field, entry[field]])))
  const requestedEnd = listFlag(args, 'end')
  for (const entry of atExplicit ? history : history.slice(-1)) {
    const command = {
      kind: args.kind, actor: args.actor, instruction: args.instruction, source: args.source,
      at: atExplicit ? args.at : entry.at, head: args.head, transition_index: entry.transition_index,
      from_stage: entry.from_stage, to_stage: args['to-stage'] ?? null,
      ended_stages: requestedEnd ?? (args.kind === 'stop-stage' ? [entry.from_stage] : []),
      cap: args.kind === 'extend-cap' ? { stage: args['cap-stage'], round: Number(args['cap-round']) } : null,
      carry_requested: requestedCarry(args),
    }
    if (identity(entry) === identity(command)) return entry
  }
  return null
}

function rulingSuffix(common, runId, file) {
  let absolute
  try {
    absolute = realpathSync(resolve(file))
  } catch {
    throw new Refusal(`ruling file not found: ${file}`)
  }
  // Hash and publish the same read, not two reads of a mutable source.
  const content = readFileSync(absolute)
  // A generic ruling is intentionally opaque evidence, but it must never
  // mint an artifact consumed as an authenticated admission. Admissions have
  // a dedicated publication path below, after the complete candidate and its
  // live GitHub attestations have been validated.
  try {
    if (JSON.parse(content)?.kind === 'pre-cycle-remediation-admission') {
      throw new Refusal('pre-cycle remediation admissions are recorded only by the authenticated transition writer')
    }
  } catch (error) {
    if (error instanceof Refusal) throw error
  }
  const digest = createHash('sha256').update(content).digest('hex')
  const snapshot = join(common, 'dev-flow-v2', 'runs', runId, 'rulings', digest)
  publishExclusive(snapshot, content, 'ruling')
  return ` [ruling ${relative(common, snapshot)} sha256=${digest}]`
}

const ABANDONED_RULING_PREFIX = 'abandoned-without-round-evidence '

// Prepare a maintainer ruling snapshot for `close --outcome abandoned --ruling`
// without publishing it yet. A refused close must leave no retained ruling.
function prepareAbandonedRuling(common, runId, file) {
  let absolute
  try {
    absolute = realpathSync(resolve(file))
  } catch {
    throw new Refusal(`ruling file not found: ${file}`)
  }
  if (!lstatSync(absolute).isFile()) {
    throw new Refusal(`ruling path is not a regular file: ${file}`)
  }
  const content = readFileSync(absolute)
  if (content.toString('utf8').trim().length === 0) {
    throw new Refusal('ruling file must not be empty')
  }
  try {
    if (JSON.parse(content)?.kind === 'pre-cycle-remediation-admission') {
      throw new Refusal('pre-cycle remediation admissions are recorded only by the authenticated transition writer')
    }
  } catch (error) {
    if (error instanceof Refusal) throw error
  }
  const digest = createHash('sha256').update(content).digest('hex')
  const snapshot = join(common, 'dev-flow-v2', 'runs', runId, 'rulings', digest)
  return {
    digest,
    note: `${ABANDONED_RULING_PREFIX}v1 sha256=${digest} [ruling ${relative(common, snapshot)} sha256=${digest}]`,
    publish() { publishExclusive(snapshot, content, 'ruling') },
  }
}

// Build an admission before its mutable projection is validated, but do not
// publish it yet. A refused transition must leave no retained ruling.
function preCycleAdmission(common, runId, admission) {
  const content = Buffer.from(`${JSON.stringify(admission, null, 2)}\n`, 'utf8')
  const digest = createHash('sha256').update(content).digest('hex')
  const snapshot = join(common, 'dev-flow-v2', 'runs', runId, 'rulings', digest)
  return {
    digest,
    note: `pre-cycle-remediation-admission v1 sha256=${digest} [ruling ${relative(common, snapshot)} sha256=${digest}]`,
    publish() { publishExclusive(snapshot, content, 'ruling') },
  }
}

// remediationRecord — the explicit remediation-push record (harmon-devkit#1386),
// written on the transition that re-enters integration after the push: the
// pushed head and the integration finding ids it answers (an empty list only
// for the local-merge fallback reconciliation). A server-side catch-up or a
// carry is not a push and records nothing. Both flags or neither.
function remediationRecord(record, stage, args) {
  const head = args['remediation-head']
  const findings = args['remediation-findings']
  if (head === undefined && findings === undefined) return null
  if (head === undefined || findings === undefined) {
    throw new UsageError('--remediation-head and --remediation-findings are given together')
  }
  if (stage !== 'integration' || !record.stage_transitions.some((t) => t.stage === 'integration')) {
    throw new Refusal('a remediation push is recorded only on a transition that re-enters integration')
  }
  if (!/^[0-9a-f]{40}$/.test(head)) throw new UsageError('--remediation-head must be a 40-hex SHA')
  const ids = findings.trim() === '' ? [] : findings.split(',').map((id) => id.trim())
  // Integration findings, or challenge/review findings deferred to integration.
  const bad = ids.find((id) => !/^(challenge|review|integration)-r[1-9][0-9]*-[a-z0-9-]+-[1-9][0-9]*$/.test(id))
  if (bad !== undefined) throw new UsageError(`--remediation-findings: ${JSON.stringify(bad)} is not a challenge, review or integration finding id`)
  return { head, findings: ids }
}

// A pre-cycle P0/P1 is not an integration adjudication: there was no
// integrator envelope or Codex cycle to adjudicate yet.  Retain the authentic
// reviewer thread and the remediation head on the re-entry that follows the
// fix instead.  The entry hashes its complete evidence against the previous
// pre-cycle entry so a later edit cannot turn an unresolved old-head finding
// into an apparent clean first cycle.
function preCycleRemediationRecord(record, stage, args, remediation, context) {
  const names = [
    'pre-cycle-finding-id', 'pre-cycle-original-priority', 'pre-cycle-adjudicated-priority',
    'pre-cycle-source-head', 'pre-cycle-source-comment-id', 'pre-cycle-source-actor-id',
    'pre-cycle-source-created-at', 'pre-cycle-source-updated-at', 'pre-cycle-source-digest', 'pre-cycle-verification-head',
    'pre-cycle-verification-reply-id', 'pre-cycle-verification-actor-id',
    'pre-cycle-verification-created-at', 'pre-cycle-verification-updated-at', 'pre-cycle-verification-digest',
  ]
  const supplied = names.filter((name) => args[name] !== undefined)
  if (supplied.length === 0) {
    if (args['pre-cycle-batch'] !== undefined) {
      throw new UsageError('--pre-cycle-batch requires the complete primary pre-cycle remediation evidence')
    }
    return null
  }
  if (supplied.length !== names.length) throw new UsageError(`pre-cycle remediation evidence requires every --${names.join(', --')} field`)
  if (stage !== 'integration' || remediation === null || !record.stage_transitions.some((transition) => transition.stage === 'integration')) {
    throw new Refusal('pre-cycle remediation evidence is recorded only on an integration re-entry with a remediation head')
  }
  if (remediation.findings.length !== 0) throw new Refusal('pre-cycle remediation evidence cannot share a remediation record with adjudicated finding ids')
  if ((record.receipts ?? []).some((receipt) => receipt?.kind === 'pass' && /^integration-r[1-9][0-9]*-integrator$/.test(receipt.file ?? ''))) {
    throw new Refusal('pre-cycle remediation evidence is available only before the first receipted integration cycle; never retrofit historical receipts')
  }
  // A receipt is settlement evidence, not admission evidence.  The immutable
  // reserve capture is the first point at which a review can actually have
  // been requested, so a recovery recorded after it is necessarily late.
  if (retainedAuthorities(record, { common: context.common, runId: record.run_id }).length > 0) {
    throw new Refusal('pre-cycle remediation evidence must be recorded before the first retained review reservation; never retrofit a requested cycle')
  }
  const integer = (name) => {
    const value = Number(args[name])
    if (!Number.isSafeInteger(value) || value < 1) throw new UsageError(`--${name} must be a positive integer`)
    return value
  }
  const timestamp = (name) => {
    const value = args[name]
    if (typeof value !== 'string' || !TIMESTAMP.test(value) || Number.isNaN(Date.parse(value))) throw new UsageError(`--${name} must be a UTC timestamp`)
    return value
  }
  const sha = (name) => {
    const value = args[name]
    if (typeof value !== 'string' || !/^[0-9a-f]{40}$/.test(value)) throw new UsageError(`--${name} must be a 40-hex SHA`)
    return value
  }
  const digest = (name) => {
    const value = args[name]
    if (typeof value !== 'string' || !/^sha256:[0-9a-f]{64}$/.test(value)) throw new UsageError(`--${name} must be sha256:<64 lowercase hex>`)
    return value
  }
  const original = args['pre-cycle-original-priority']
  const adjudicated = args['pre-cycle-adjudicated-priority']
  if (!['P0', 'P1'].includes(original) || !['P0', 'P1'].includes(adjudicated) || original !== adjudicated) {
    throw new Refusal('pre-cycle remediation preserves its original P0/P1 exactly; it cannot be lowered or re-scored')
  }
  const integrationEntries = record.stage_transitions.filter((transition) => transition?.stage === 'integration')
  const latestIntegrationEntry = integrationEntries.at(-1)
  const integrationEnteredAt = typeof latestIntegrationEntry?.entered_at === 'string'
    ? Date.parse(latestIntegrationEntry.entered_at)
    : Number.NaN
  if (Number.isNaN(integrationEnteredAt)) {
    throw new Refusal('pre-cycle remediation requires a readable entered_at on the applicable integration entry')
  }
  const chronologyValid = (srcCreated, srcUpdated, verCreated, verUpdated) =>
    integrationEnteredAt <= Date.parse(srcCreated) && integrationEnteredAt <= Date.parse(verCreated) &&
    Date.parse(srcCreated) <= Date.parse(srcUpdated) && Date.parse(verCreated) <= Date.parse(verUpdated) &&
    Date.parse(srcUpdated) <= Date.parse(verUpdated) && Date.parse(verUpdated) <= Date.parse(args.at)
  const sourceCreatedAt = timestamp('pre-cycle-source-created-at')
  const sourceUpdatedAt = timestamp('pre-cycle-source-updated-at')
  const verifiedAt = timestamp('pre-cycle-verification-created-at')
  const verifiedUpdatedAt = timestamp('pre-cycle-verification-updated-at')
  // Bounding source.created_at and verification.created_at to >= integrationEnteredAt
  // also bounds source.updated_at and verification.updated_at because
  // sourceCreatedAt <= sourceUpdatedAt and verifiedAt <= verifiedUpdatedAt are enforced below.
  if (!chronologyValid(sourceCreatedAt, sourceUpdatedAt, verifiedAt, verifiedUpdatedAt)) {
    throw new Refusal('pre-cycle source revision, verification, and remediation entry must be chronologically ordered and not precede the applicable integration entry')
  }
  const sourceHead = sha('pre-cycle-source-head')
  const verificationHead = sha('pre-cycle-verification-head')
  if (sourceHead === verificationHead || verificationHead !== remediation.head) {
    throw new Refusal('pre-cycle verification head must differ from the source head and equal --remediation-head')
  }
  const prior = record.stage_transitions
    .map((transition) => transition?.remediation?.pre_cycle)
    .flatMap((container) => {
      if (!container || typeof container !== 'object') return []
      // Current records retain a batch; tolerate the prior singular shape so
      // its immutable history still participates in duplicate/chain checks.
      return Array.isArray(container.findings) ? container.findings : [container]
    })
    .filter((entry) => entry && typeof entry === 'object')
  const findingId = args['pre-cycle-finding-id']
  if (typeof findingId !== 'string' || !/^pre-cycle-[a-z0-9][a-z0-9-]*-[1-9][0-9]*$/.test(findingId)) throw new UsageError('--pre-cycle-finding-id is invalid')
  if (prior.some((entry) => entry.finding_id === findingId)) throw new Refusal(`pre-cycle finding ${findingId} is already retained`)
  const prevDigest = prior.length === 0 ? 'genesis' : prior.at(-1).digest
  const entry = {
    seq: prior.length,
    finding_id: findingId,
    original_priority: original,
    adjudicated_priority: adjudicated,
    source: {
      comment_id: integer('pre-cycle-source-comment-id'),
      author_actor_id: integer('pre-cycle-source-actor-id'),
      created_at: sourceCreatedAt,
      updated_at: sourceUpdatedAt,
      head: sourceHead,
      body_digest: digest('pre-cycle-source-digest'),
    },
    verification: {
      head: verificationHead,
      reply_id: integer('pre-cycle-verification-reply-id'),
      author_actor_id: integer('pre-cycle-verification-actor-id'),
      created_at: verifiedAt,
      updated_at: verifiedUpdatedAt,
      body_digest: digest('pre-cycle-verification-digest'),
    },
    prev_digest: prevDigest,
  }
  entry.digest = chainDigest({
    finding_id: entry.finding_id,
    original_priority: entry.original_priority,
    adjudicated_priority: entry.adjudicated_priority,
    source: entry.source,
    verification: entry.verification,
  }, prevDigest)
  const findings = [entry]
  // Several independent findings can be fixed in the same remediation push.
  // The optional batch is content, not a second transition: every member is
  // authenticated below and shares this exact remediation head.
  if (args['pre-cycle-batch'] !== undefined) {
    let batch
    try { batch = JSON.parse(readFileSync(args['pre-cycle-batch'], 'utf8')) } catch { throw new UsageError('--pre-cycle-batch must name a JSON array of finding evidence') }
    if (!Array.isArray(batch) || batch.length === 0) throw new UsageError('--pre-cycle-batch must contain one or more finding evidence objects')
    for (const candidate of batch) {
      if (!candidate || typeof candidate !== 'object' || Array.isArray(candidate) ||
          typeof candidate.finding_id !== 'string' || !/^pre-cycle-[a-z0-9][a-z0-9-]*-[1-9][0-9]*$/.test(candidate.finding_id) ||
          !['P0', 'P1'].includes(candidate.original_priority) ||
          candidate.adjudicated_priority !== candidate.original_priority || !candidate.source || !candidate.verification ||
          candidate.verification.head !== verificationHead) throw new UsageError('--pre-cycle-batch has malformed finding evidence')
      const source = candidate.source
      const verification = candidate.verification
      const sane = (value) => typeof value === 'string' && TIMESTAMP.test(value) && !Number.isNaN(Date.parse(value))
      const id = (value) => Number.isSafeInteger(value) && value > 0
      const sha40 = (value) => typeof value === 'string' && /^[0-9a-f]{40}$/.test(value)
      const bodyDigest = (value) => typeof value === 'string' && /^sha256:[0-9a-f]{64}$/.test(value)
      if (!id(source.comment_id) || !id(source.author_actor_id) || !sane(source.created_at) || !sane(source.updated_at) || !sha40(source.head) || !bodyDigest(source.body_digest) ||
          !id(verification.reply_id) || !id(verification.author_actor_id) || !sane(verification.created_at) || !sane(verification.updated_at) || !bodyDigest(verification.body_digest) || source.head === verification.head) {
        throw new UsageError('--pre-cycle-batch has invalid finding evidence timestamps or identities')
      }
      if (!chronologyValid(source.created_at, source.updated_at, verification.created_at, verification.updated_at)) {
        throw new Refusal('--pre-cycle-batch source revision, verification, and remediation entry must be chronologically ordered and not precede the applicable integration entry')
      }
      if (prior.some((item) => item.finding_id === candidate.finding_id) || findings.some((item) => item.finding_id === candidate.finding_id)) throw new Refusal(`pre-cycle finding ${candidate.finding_id} is already retained`)
      const previous = findings.at(-1)
      const additional = { finding_id: candidate.finding_id, original_priority: candidate.original_priority,
        adjudicated_priority: candidate.adjudicated_priority, source: candidate.source, verification: candidate.verification,
        seq: prior.length + findings.length, prev_digest: previous.digest }
      additional.digest = chainDigest({ finding_id: additional.finding_id, original_priority: additional.original_priority,
        adjudicated_priority: additional.adjudicated_priority, source: additional.source, verification: additional.verification }, additional.prev_digest)
      findings.push(additional)
    }
  }
  return findings
}

// Stage advance compare-and-swap (harmon-devkit#958). Runs under the run.json
// mutex, against the record and digest read inside it. Returns true when the
// requested advance already landed on exactly the bound record (a retry).
const ADVANCE_FLAGS = ['from-stage', 'record-digest', 'generation']
const ADVANCE_FROM = new Set(['challenge', 'review'])

function serializedDigest(document) {
  return `sha256:${createHash('sha256').update(`${JSON.stringify(document, null, 2)}\n`).digest('hex')}`
}

// An upward override (harmon-devkit#2437) authorizes one extra pass of a
// confidence stage's round. Adjudication spends it, revocation withdraws it.
export function outstandingOverrides(record, runDir, stage) {
  const adjudicated = new Set(adjudicatedRounds(runDir, stage))
  return (record.upward_overrides ?? []).filter((entry) => entry.stage === stage && !entry.revocation && !adjudicated.has(entry.round))
}

// Only the governing engine's verification projection includes both the
// adjudicated verdict and the round that earned it. Refresh its inputs under
// the run mutex, without recursively taking the writer lock.
function requireConvergedRound(record, runDir, args, round, policy) {
  const { stage } = args
  try {
    const { head, repoRoot } = branchHead(runDir)
    refuseGrafts(repoRoot)
    SIDE_EFFECTS.ledger(record, args, { runDir })
    const engine = args['exit-engine'] ? realpathSync(args['exit-engine']) : join(ASSET_DIR, 'dev-flow-exit.mjs')
    const flags = ['--run', runDir, '--stage', stage, '--policy', resolve(args.policy), '--rigor', policy.rigor.level,
      '--current-head', head, '--repo-root', repoRoot, '--history', join(runDir, `history.${stage}.json`),
      '--heads', join(runDir, 'heads.json'), '--json', '--verification-only']
    if (args['merge-base-policy']) flags.push('--merge-base-policy', resolve(args['merge-base-policy']))
    else flags.push('--merge-base-policy-absent')
    const result = spawnSync(process.execPath, [engine, ...flags], {
      encoding: 'utf8', maxBuffer: 32 * 1024 * 1024, env: { ...process.env, GIT_NO_REPLACE_OBJECTS: '1' },
    })
    if (result.error) throw result.error
    if (![0, 20].includes(result.status)) throw new Refusal(result.stderr.trim() || `exit engine failed (exit ${result.status})`)
    const verdict = JSON.parse(result.stdout)
    const rejected = verdict.diagnostics?.find((item) => item.level === 'reject')
    if (rejected) throw new Refusal(rejected.reason)
    const last = verdict.rounds?.at(-1)
    if (last && (last.round !== round || last.reviewed_head !== head)) throw new Refusal(`expected round ${round} at the current head`)
    if (verdict.stage !== stage || verdict.outcome !== 'converged' || verdict.action !== 'advance') {
      throw new Refusal(`${verdict.outcome}/${verdict.reason}`)
    }
    const drift = ['challenge', 'review', 'integration', 'remediation', 'min_rounds'].filter((key) => verdict.resolved_rounds?.[key] !== policy.rounds[key])
    if (drift.length) throw new Refusal(`retained policy rounds differ from the exit engine's resolved rounds (${drift.join(', ')})`)
    if (!last || !verdict.rounds.every((r) => r.has_adjudication)) throw new Refusal('missing adjudication in the round history')
    if (branchHead(runDir).head !== head) throw new Refusal('branch moved during verification')
  } catch (error) {
    throw new Refusal(`an upward override requires a converged ${stage} round ${round}: ${error.message}`)
  }
}

// Both the initial advance and an exact retry derive the entry and receipt
// from the bound predecessor. A retry cannot supply its own failure cutoff.
function transitionEvidence(record, stage, at) {
  const epoch = replayed(() => nextEpoch(record, stage, stageInvocations(record, stage)))
  const entry = { stage, entered_at: at, ...(epoch ? { epoch } : {}) }
  const receipt = { kind: 'transition', stage, entered_at: at }
  // Passes are already ordered here. Only a round with no pass needs
  // the prefix of the append-only failure list visible at this entry.
  if (epoch && epoch.invocations > stageInvocations({ receipts: record.receipts }, stage)) {
    receipt.slot_failure_count = record.slot_failures.length
  }
  return { entry, receipt }
}

function checkAdvanceBinding(record, args, { root, recordDigest, atExplicit, holdPointerLock }) {
  const transitions = record.stage_transitions
  const last = transitions.at(-1)
  // No transition leaves a stage while an upward override of it is
  // outstanding, bound or not: an unbound fix dispatch to implement would
  // otherwise let the run walk on past the owed pass (harmon-devkit#2437).
  const [override] = outstandingOverrides(record, join(root, 'runs', record.run_id), last.stage)
  if (override) {
    throw new Refusal(`an upward override of ${last.stage} round ${override.round} (${override.actor}) is outstanding; adjudicate the round or revoke the override before leaving ${last.stage}`)
  }
  const supplied = ADVANCE_FLAGS.filter((name) => args[name] !== undefined)
  const required = ADVANCE_FROM.has(last.stage) && args.stage !== 'implement'
  if (supplied.length === 0 && !required) return false
  if (supplied.length !== ADVANCE_FLAGS.length) {
    throw new UsageError(`a stage advance needs --from-stage, --record-digest and --generation together (run is in ${last.stage})`)
  }
  const expected = args['record-digest']
  if (!/^sha256:[0-9a-f]{64}$/.test(expected)) throw new UsageError('--record-digest must be sha256:<64 lowercase hex>')
  if (!/^[1-9][0-9]*$/.test(args.generation)) throw new UsageError('--generation must be a positive integer')

  // Active-run generation: only the run the branch's pointer names, at the
  // generation the caller was dispatched under, may advance.
  const bindingFile = join(root, 'runs', record.run_id, 'branch.json')
  if (!existsSync(bindingFile)) throw new Refusal(`${bindingFile} is missing; a stage advance cannot prove the active generation`)
  const { branch } = readJson(bindingFile, 'run branch binding')
  if (typeof branch !== 'string' || branch === '') throw new Refusal(`${bindingFile} names no branch`)
  // Hold the monitor's pointer lock from this check through publication
  // (harmon-devkit#2437): a generation bump cannot land in between.
  holdPointerLock(activePointerPath(root, branch))
  const pointer = readJson(activePointerPath(root, branch), 'active run pointer')
  if (pointer?.run_id !== record.run_id) {
    throw new Refusal(`branch ${branch} is active for run ${JSON.stringify(pointer?.run_id)}, not ${record.run_id}; a superseded run cannot advance`)
  }
  if (pointer.generation !== Number(args.generation)) {
    throw new Refusal(`run ${record.run_id} is active at generation ${JSON.stringify(pointer.generation)}, not ${args.generation}; a stale generation cannot advance`)
  }

  // A retry of this exact advance: undoing it must reproduce the bound record.
  // Only an explicit --at identifies the retry; a defaulted one is the current
  // second, which a concurrent advance can share (harmon-devkit#2437).
  const receipt = record.receipts?.at(-1)
  const previous = transitions.at(-2)
  if (recordDigest !== expected && last.stage === args.stage && last.exit === undefined &&
      previous?.stage === args['from-stage'] && previous.exit === args.exit && args.exit !== undefined &&
      receipt?.kind === 'transition') {
    const before = structuredClone(record)
    before.stage_transitions.pop()
    delete before.stage_transitions.at(-1).exit
    before.receipts.pop()
    if (serializedDigest(before) === expected) {
      const landed = transitionEvidence(before, args.stage, last.entered_at)
      if (canonicalJson(landed) === canonicalJson({ entry: last, receipt })) {
        if (!atExplicit) throw new Refusal(`this advance already landed at ${last.entered_at}; a retry adopts it only with the explicit --at it was written with`)
        if (last.entered_at === args.at) return true
      }
    }
  }

  if (last.stage !== args['from-stage']) {
    throw new Refusal(`run is in stage ${last.stage}, not ${args['from-stage']}; the advance was computed from a record that has since moved`)
  }
  if (last.exit !== undefined) throw new Refusal(`stage ${last.stage} already recorded exit ${JSON.stringify(last.exit)}; only an open stage can advance`)
  if (recordDigest !== expected) {
    throw new Refusal(`run.json is ${recordDigest}, not ${expected}; it changed since the advance was computed — re-read it, recompute the exit and retry`)
  }
  return false
}

const MUTATORS = {
  transition(record, args, context) {
    if (record.outcome !== null) throw new Refusal(`run already ended with outcome ${record.outcome}`)
    const stage = args.stage
    if (typeof stage !== 'string' || stage === '') throw new UsageError('--stage is required')
    if (checkAdvanceBinding(record, args, context)) return null
    guardTimestamp(record, args.at)
    // A persisted human directive outranks the default flow (harmon-devkit#1008):
    // an ended stage is not re-entered and a pending destination is not bypassed.
    const directed = replayed(() => transitionRefusal(record, stage))
    if (directed) throw new Refusal(directed)
    const { entry, receipt } = transitionEvidence(record, stage, args.at)
    const remediation = remediationRecord(record, stage, args)
    if (!remediation && stage === 'integration' && record.stage_transitions.some((t) => t.stage === 'integration')) {
      const runDir = join(context.root, 'runs', record.run_id)
      const reviewed = terminalReviewHistory(record, runDir).flatMap((entry) => entry.cycles)
        .filter((cycle) => cycle.carried || [0, 10].includes(cycle.exit_code)).at(-1)
      // With review history the exit reader counts *every* bare return as
      // unrecorded. An unchanged head cannot stand in for a new fix push.
      if (reviewed) {
        const { head } = branchHead(runDir)
        const reason = head === reviewed.head ? 'head is unchanged since review' : `last reviewed head was ${reviewed.head}`
        throw new Refusal(`integration re-entry at ${head} (${reason}): record the pushed head with --remediation-head and --remediation-findings`)
      }
    }
    const preCycle = preCycleRemediationRecord(record, stage, args, remediation, context)
    let afterValidate = null
    if (preCycle) {
      for (const finding of preCycle) {
        const runDir = join(context.common, 'dev-flow-v2', 'runs', record.run_id)
        const errors = authenticatePreCycleRemediation(finding, { record, repoDir: branchHead(runDir).repoRoot })
        if (errors.length) throw new Refusal(errors.join('; '))
      }
    }
    if (stage === 'implement' && record.stage_transitions.at(-1).stage === 'integration') {
      requireRemediationReceipts(record, args, { common: context.common, root: join(context.common, 'dev-flow-v2') })
    }
    closeLastExit(record, args.exit, { required: true })
    if (preCycle) {
      // The copy in run.json is deliberately only a projection.  Preserve the
      // admission separately using the same no-clobber ruling mechanism that
      // protects review authority, so rehashing or deleting mutable record
      // fields cannot erase that a recovery was admitted.
      const admission = preCycleAdmission(context.common, record.run_id, {
        schema: 1,
        kind: 'pre-cycle-remediation-admission',
        run_id: record.run_id,
        transition_index: record.stage_transitions.length,
        remediation_head: remediation.head,
        findings: preCycle,
      })
      // Publish only after the complete mutable candidate validates. The
      // content-addressed destination makes a post-publication retry safe.
      afterValidate = () => admission.publish()
      record.interventions.push({ kind: 'other', at: args.at, note: admission.note })
      remediation.pre_cycle = { admission_digest: admission.digest, findings: preCycle }
    }
    // dev-flow-exit reads the active stage from the receipts sequence, so the
    // transition and its receipt land in the same candidate.
    record.stage_transitions.push({ ...entry, ...(remediation ? { remediation } : {}) })
    record.receipts = [...(record.receipts ?? []), receipt]
    return afterValidate ? { summary: `transition → ${stage}`, afterValidate } : `transition → ${stage}`
  },
  'authorize-cap'(record, args) {
    guardTimestamp(record, args.at)
    const entry = { stage: args.stage, round: Number(args.round), actor: args.actor, instruction: args.instruction, at: args.at }
    record.cap_authorizations = [...(record.cap_authorizations ?? []), entry]
    try {
      validateCapAuthorizations(record)
    } catch (error) {
      throw new Refusal(error.message)
    }
    return `cap authorization (${entry.stage} round ${entry.round})`
  },
  // directive — persist an attributable human workflow instruction BEFORE the
  // transition it authorizes (harmon-devkit#1008). Idempotent: replaying the
  // same instruction against the same open stage is a no-op, so a session
  // interrupted after this write can re-run it safely.
  directive(record, args, context) {
    if (!DIRECTIVE_KINDS.includes(args.kind)) throw new UsageError(`--kind must be one of ${DIRECTIVE_KINDS.join(', ')}`)
    for (const name of ['actor', 'instruction', 'source']) {
      if (typeof args[name] !== 'string' || !/\S/.test(args[name])) throw new UsageError(`--${name} is required`)
    }
    if (typeof args.head !== 'string' || !/^[0-9a-f]{40}$/.test(args.head)) throw new UsageError('--head must be the 40-hex branch head the instruction was given against')
    const capFlags = ['cap-stage', 'cap-round'].filter((name) => args[name] !== undefined)
    if (args.kind === 'extend-cap' ? capFlags.length !== 2 : capFlags.length !== 0) {
      throw new UsageError('--cap-stage and --cap-round are given together, for extend-cap only')
    }
    if (args.kind === 'extend-cap' && !/^[1-9][0-9]*$/.test(args['cap-round'])) throw new UsageError('--cap-round must be a positive integer')
    const runDir = join(context.root, 'runs', record.run_id)
    // Before anything is derived from the live stage or any state refusal
    // (ended run, cancellation, route, orphaned evidence, head): a session
    // interrupted after the write can always re-run its command.
    if (priorDirective(record, args, context.atExplicit)) return null
    const index = record.stage_transitions.length - 1
    const open = record.stage_transitions[index]
    const ended = listFlag(args, 'end') ?? (args.kind === 'stop-stage' ? [open.stage] : [])
    const content = {
      kind: args.kind, actor: args.actor, instruction: args.instruction, source: args.source, at: args.at, head: args.head,
      transition_index: index, from_stage: open.stage, to_stage: args['to-stage'] ?? null, ended_stages: ended,
      cap: args.kind === 'extend-cap' ? { stage: args['cap-stage'], round: Number(args['cap-round']) } : null,
      carried_findings: [],
      carry_requested: requestedCarry(args),
    }
    const shape = directiveShapeErrors(content, 'directive').filter((error) => !error.includes('carried_findings'))
    if (shape.length > 0) throw new UsageError(shape.join('; '))
    content.carried_findings = carriedFor(record, runDir, ended, listFlag(args, 'carry') ?? [])
    if (record.outcome !== null) throw new Refusal(`run already ended with outcome ${record.outcome}`)
    guardTimestamp(record, args.at)
    if (isBefore(args.at, open.entered_at)) throw new Refusal(`${args.at} is before the open stage ${open.stage} began (${open.entered_at})`)
    const state = replayed(() => directiveState(record))
    if (state.cancelled) throw new Refusal(`the workflow was cancelled by ${directiveLabel(state.cancelled)}; no directive follows it`)
    // An order the lifecycle cannot carry out is refused before anything is
    // persisted, naming the destinations that are reachable (harmon-devkit#1008).
    const unroutable = replayed(() => directiveRouteRefusal(record, content))
    if (unroutable) throw new Refusal(`${content.kind} ${unroutable}`)
    // No evidence is orphaned: a stage this directive leaves (the open one)
    // or reopens (an entered destination) without ending it must have no
    // unresolved evidence. A stage it ends has its evidence carried, or the
    // directive refused, by carriedFor. The default flow stays open.
    if (content.to_stage !== null) {
      const touched = [content.from_stage, content.to_stage].filter((stage) => CONFIDENCE_STAGES.has(stage) && !ended.includes(stage) &&
        (stage === content.from_stage || record.stage_transitions.some((transition) => transition.stage === stage)))
      for (const stage of touched) {
        const unresolved = unresolvedEvidence(record, runDir, stage)
        if (unresolved === null) continue
        throw new Refusal(stage === content.from_stage
          ? `${stage} ${unresolved}; a directive that redirects the run away from ${stage} would orphan it — end ${stage} explicitly (--end ${stage}) to carry its findings, or resolve the round through the default flow first`
          : `${stage} ${unresolved}; a directive that reopens ${stage} would orphan it — carry its findings first with a directive that ends ${stage}, or resolve the round`)
      }
    }
    // No open P0/P1 is lost: a directive whose destination lies past a
    // confidence stage is refused while that stage's latest adjudicated round
    // holds a P0/P1 whose remedy no round re-checked (openFindingsForStage)
    // and that is not resolved — carried by an earlier directive, carried by
    // this one's --end of the stage (carriedFor), or settled. --carry alone
    // never carries a stage's finding without ending it (directiveShapeErrors).
    // The fix path back through the stage passes nothing; a clean re-check
    // closes it.
    if (content.to_stage !== null) {
      const resolved = new Set([
        ...carriedFindings(record).map((entry) => entry.finding_id),
        ...content.carried_findings.map((entry) => entry.finding_id),
        ...(record.settlements ?? []).map((entry) => entry.finding_id),
      ])
      const adjudications = runAdjudications(runDir)
      for (const stage of confidenceStagesBefore(content.to_stage)) {
        const open = openFindingsForStage(adjudications, stage).filter((entry) => !resolved.has(entry.finding_id))
        if (open.length === 0) continue
        throw new Refusal(`${content.kind} to ${content.to_stage} passes ${stage} with open gating finding(s) ${open.map((entry) => entry.finding_id).join(', ')} that no round has re-checked and no directive carries — end ${stage} (--end ${stage}) so they are carried, or route the fix back through ${stage} for a clean re-check`)
      }
    }
    const carryErrors = directiveShapeErrors(content, 'directive')
    if (carryErrors.length > 0) throw new Refusal(carryErrors.join('; '))
    const { head } = branchHead(runDir)
    if (head !== args.head) {
      throw new Refusal(`--head ${args.head} is not the branch head ${head}; the instruction was given against another head — confirm it with the operator at ${head}`)
    }
    record.directives = appendChain(record.directives ?? [], DIRECTIVE_CONTENT_FIELDS, content)
    const label = directiveLabel(record.directives.at(-1))
    // An unfulfilled upward override of a stage this directive closes (ends,
    // or every stage on cancel-workflow) or routes the run away from would
    // hold the run in that stage forever: leaving it waits on the extra pass,
    // and such a stage admits no pass. The newer human instruction supersedes
    // the grant, so it is withdrawn in this same write, attributed to the
    // directive — by the admission rule every dispatch surface uses
    // (stageClosedBy, offRouteDirective), read on the record as it now
    // stands. A grant on the way to the destination stays. A pass already
    // receipted for it was adjudicated or carried above, which spent it.
    const superseded = [...new Set((record.upward_overrides ?? []).map((entry) => entry.stage))]
      .filter((stage) => replayed(() => stageClosedBy(record, stage) ?? offRouteDirective(record, stage)))
    for (const stage of superseded) {
      for (const grant of outstandingOverrides(record, runDir, stage)) {
        if (isBefore(content.at, grant.at)) throw new Refusal(`${label} at ${content.at} predates the upward override of ${stage} round ${grant.round} it would withdraw (${grant.at})`)
        grant.revocation = { actor: content.actor, instruction: `superseded by ${label}: ${content.instruction}`, at: content.at }
        record.interventions.push({ kind: 'other', at: content.at, note: `revoked upward override: ${stage} round ${grant.round} (${content.actor}): superseded by ${label}` })
      }
    }
    if (content.kind === 'extend-cap') {
      // The cap predicate reads cap_authorizations[] only; the projection
      // lands in the same validated write.
      record.cap_authorizations = [...(record.cap_authorizations ?? []),
        { stage: content.cap.stage, round: content.cap.round, actor: content.actor, instruction: content.instruction, at: content.at }]
      try {
        validateCapAuthorizations(record)
      } catch (error) {
        throw new Refusal(error.message)
      }
    }
    replayed(() => directiveState(record))
    return `${directiveLabel(record.directives.at(-1))}`
  },
  'revoke-upward-override'(record, args, context) {
    return MUTATORS['upward-override'](record, args, context, true)
  },
  'upward-override'(record, args, { root, atExplicit }, revoke = false) {
    const stage = args.stage
    if (!CONFIDENCE_STAGES.has(stage)) throw new UsageError('--stage must be challenge or review')
    if (!/^[1-9][0-9]*$/.test(args.round ?? '')) throw new UsageError('--round must be a positive integer')
    for (const name of ['actor', 'instruction']) {
      if (typeof args[name] !== 'string' || !/\S/.test(args[name])) throw new UsageError(`--${name} is required`)
    }
    const round = Number(args.round)
    const grants = (record.upward_overrides ?? []).filter((entry) => entry.stage === stage && entry.round === round)
    if (revoke) {
      if (!TIMESTAMP.test(args['grant-at'] ?? '')) throw new UsageError('--grant-at requires the original grant timestamp in UTC')
      if (grants.some((entry) => entry.at === args['grant-at'] && entry.revocation)) return null
    }
    // A replacement can be granted within the same second as its predecessor.
    if (!atExplicit) args.at = new Date().toISOString()
    guardTimestamp(record, args.at)
    const last = record.stage_transitions.at(-1)
    if (last.stage !== stage || last.exit !== undefined) throw new Refusal(`stage ${stage} is not the run's open stage (${last.stage})`)
    const runDir = join(root, 'runs', record.run_id)
    // An extra pass is more work in the stage: a stage a directive ended
    // takes none (harmon-devkit#1008). Withdrawing a grant is always allowed.
    const closedBy = revoke ? null : replayed(() => stageClosedBy(record, stage))
    if (closedBy) throw new Refusal(`${stage} was ended by ${directiveLabel(closedBy)}; an upward override needs a newer directive that reopens it`)
    const offRoute = revoke ? null : replayed(() => offRouteDirective(record, stage))
    if (offRoute) throw new Refusal(`${offRouteReason(offRoute, stage)}; an upward override needs a newer directive that routes the run back`)
    if (revoke) {
      const grant = outstandingOverrides(record, runDir, stage).find((entry) => entry.round === round && entry.at === args['grant-at'])
      if (!grant) throw new Refusal(`no outstanding upward override for ${stage} round ${round}`)
      if (isBefore(args.at, grant.at)) throw new Refusal('revocation cannot be before the override')
      if (receiptedPassNames(record).some((name) => name.startsWith(`${stage}-r${round}-`))) {
        throw new Refusal('the extra pass is already receipted; adjudicate it before advancing')
      }
      grant.revocation = { actor: args.actor, instruction: args.instruction, at: args.at }
      record.interventions.push({ kind: 'other', at: args.at, note: `revoked upward override: ${stage} round ${round} (${args.actor}): ${args.instruction}` })
      return `revoked upward override (${stage} round ${round})`
    }
    // Only a stage that has converged on an adjudicated round can be
    // overridden upward, so round 1 is never an extra pass.
    if (adjudicatedRounds(runDir, stage).length === 0) throw new Refusal(`${stage} has no adjudicated round; an upward override follows a converged round`)
    const { next, exhausted } = nextConfidenceRound(record, stage, adjudicatedRounds(runDir, stage), [...resolvedSlots(record, runDir, stage)])
    if (next === null) throw new Refusal(exhaustedRefusal(stage, exhausted))
    if (round !== next) throw new Refusal(`an upward override authorizes the next unadjudicated ${stage} round, ${next}`)
    const policy = readJson(join(runDir, 'policy.json'), 'run policy projection')
    const cap = policy?.rounds?.[stage]
    if (!Number.isInteger(cap)) throw new Refusal(`policy.json records no ${stage} cap`)
    if (round > cap) throw new Refusal(`${stage} round ${round} is above the cap of ${cap}; record a cap authorization (authorize-cap) instead`)
    if (grants.some((entry) => !entry.revocation)) {
      throw new Refusal(`${stage} round ${round} already has an upward override`)
    }
    if (grants.some((entry) => entry.at === args.at)) throw new Refusal('a replacement grant needs a distinct --at timestamp')
    requireConvergedRound(record, runDir, args, round - 1, policy)
    record.upward_overrides = [...(record.upward_overrides ?? []), { stage, round, actor: args.actor, instruction: args.instruction, at: args.at }]
    // The override is also a human touchpoint: the retro and dev-flow stats
    // count it from interventions, in the same candidate.
    record.interventions.push({ kind: 'other', at: args.at, note: `upward override: ${stage} round ${round} (${args.actor}): ${args.instruction}` })
    return `upward override (${stage} round ${round})`
  },
  'recover-remediation'(record, args, context) {
    if (record.outcome !== null) throw new Refusal('cannot recover a remediation on a closed run')
    guardTimestamp(record, args.at)
    if (!/^(0|[1-9][0-9]*)$/.test(args['transition-index'])) throw new UsageError('--transition-index must be a zero-based index')
    const index = Number(args['transition-index'])
    const remediation = remediationRecord(record, 'integration', args)
    if (!remediation) throw new UsageError('--remediation-head and --remediation-findings are required')
    const note = RECOVERY_PREFIX + JSON.stringify({ index, ...remediation })
    record.interventions.push({ kind: 'other', at: args.at, note })
    try {
      const run = loadRunDir(join(context.root, 'runs', record.run_id))
      recoveredRemediations(record, validatedIntegrationPasses(run))
    } catch (error) {
      throw new Refusal(error.message)
    }
    return `remediation recovery for stage_transitions[${index}]`
  },
  'escaped-defect'(record, args, { atExplicit }) {
    if (!atExplicit) args.at = new Date().toISOString()
    guardTimestamp(record, args.at)
    const entry = { introducing_pr: Number(args['introducing-pr']), missed_stage: args['missed-stage'], finder: args.finder, class: args.class }
    const history = record.escaped_defects ??= []
    const previous = history.at(-1)
    if (previous && Object.keys(entry).every((key) => entry[key] === previous[key])) return null
    if (previous && !isBefore(previous.at, args.at)) throw new Refusal('a correction requires a later timestamp')
    record.escaped_defects = appendChain(history, ESCAPE_FIELDS, { ...entry, at: args.at })
    return 'escaped defect attribution'
  },
  intervention(record, args, context) {
    if (!['asked', 'other', 'prompt'].includes(args.kind)) throw new UsageError('--kind must be asked, other or prompt')
    const prompt = {}
    if (args.kind === 'prompt') {
      if (!['approved', 'denied'].includes(args.decision)) throw new UsageError('--decision must be approved or denied')
      if (typeof args.command !== 'string' || args.command.trim() === '') throw new UsageError('--command is required')
      if (args['answered-by'] !== undefined && !['orchestrator', 'human'].includes(args['answered-by'])) throw new UsageError('--answered-by must be orchestrator or human')
      prompt.decision = args.decision
      prompt.command = args.command
      if (args['answered-by'] !== undefined) prompt.answered_by = args['answered-by']
    } else if (['decision', 'command', 'answered-by'].some((key) => args[key] !== undefined)) {
      throw new UsageError('prompt fields require --kind prompt')
    }
    if (typeof args.note !== 'string' || args.note.trim() === '') throw new UsageError('--note is required')
    if (args.note.trimStart().startsWith(RECOVERY_PREFIX)) throw new Refusal('use recover-remediation to record a remediation recovery')
    if (args.note.trimStart().startsWith(AUTHORITY_NOTE_PREFIX)) {
      throw new Refusal('integration review authority is recorded only by integration-review-capture or settle-retained-review')
    }
    if (args.note.trimStart().startsWith(ABANDONED_RULING_PREFIX)) {
      throw new Refusal('abandonment evidence ruling is recorded only by close --outcome abandoned --ruling')
    }
    guardTimestamp(record, args.at)
    const note = args.ruling === undefined ? args.note : `${args.note}${rulingSuffix(context.common, record.run_id, args.ruling)}`
    record.interventions.push({ kind: args.kind, at: args.at, note, ...prompt })
    return `intervention (${args.kind})`
  },
  'integration-review-capture'(record, args, context) {
    guardTimestamp(record, args.at)
    const authority = readJson(args.authority, 'integration review authority')
    if (authority?.kind !== args['authority-kind']) throw new Refusal('integration review authority kind does not match --authority-kind')
    const prior = retainedAuthorities(record, { common: context.common, runId: record.run_id })
    const identical = prior.filter((entry) => authorityIdentity(entry.authority) === authorityIdentity(authority))
    if (identical.length > 0) {
      if (identical.length === 1 && sameAuthoritySnapshot(identical[0].authority, authority)) return null
      throw new Refusal('integration review authority conflicts with a retained transition capture')
    }
    try { validateAuthority(authority, prior, record, { common: context.common, runId: record.run_id }) } catch (error) {
      throw new Refusal(`integration review authority is invalid: ${error.message}`)
    }
    const digest = sha256File(args.authority)
    const note = `${authorityNote(args['authority-kind'], digest)}${rulingSuffix(context.common, record.run_id, args.authority)}`
    const existing = record.interventions.find((entry) => entry.note === note)
    if (existing) return null
    record.interventions.push({ kind: 'other', at: args.at, note })
    return `integration review authority (${args['authority-kind']})`
  },
  'bind-pr'(record, args) {
    const number = Number(args.number)
    if (!Number.isInteger(number) || number < 1) throw new UsageError('--number must be a positive integer')
    if (typeof args.url !== 'string' || args.url === '') throw new UsageError('--url is required')
    if (record.pr && record.pr.number === number && record.pr.url === args.url) return null
    guardTimestamp(record, args.at)
    record.pr_bindings = appendChain(record.pr_bindings, PR_FIELDS, { number, url: args.url, bound_at: args.at })
    record.pr = { number, url: args.url }
    return `pr binding → #${number}`
  },
  promote(record, args) {
    if (record.outcome !== null) throw new Refusal(`run already ended with outcome ${record.outcome}`)
    if (typeof args.head !== 'string' || !/^[0-9a-f]{40}$/.test(args.head)) throw new UsageError('--head must be a 40-hex SHA')
    if (typeof args.fingerprint !== 'string' || args.fingerprint === '') throw new UsageError('--fingerprint is required')
    // Both mutation and --check require the same gate evidence. The promoted
    // mode is the full readiness re-check used to reconcile an existing promotion.
    if (typeof args.gate !== 'string' || args.gate === '') throw new Refusal('--gate readiness pass document is required')
    const gate = readJson(args.gate, 'readiness gate document')
    if (gate === null || typeof gate !== 'object' || Array.isArray(gate) ||
        gate.status !== 'pass' || !['ready', 'promoted'].includes(gate.condition) ||
        gate.head !== args.head || gate.fingerprint !== args.fingerprint) {
      throw new Refusal('readiness gate document must pass ready or promoted on the same head and fingerprint')
    }
    guardTimestamp(record, args.at)
    for (const binding of record.pr_bindings) {
      if (isBefore(args.at, binding.bound_at)) {
        throw new Refusal(`${args.at} is before PR binding #${binding.number} at ${binding.bound_at}; promotion cannot predate a recorded PR binding`)
      }
    }
    closeLastExit(record, args.exit ?? `ready-for-review: promoted at ${args.head}`, { required: true })
    record.outcome_transitions = appendChain(record.outcome_transitions, OUTCOME_FIELDS, {
      outcome: 'ready-for-review',
      at: args.at,
    })
    record.outcome = 'ready-for-review'
    record.promotion = { head: args.head, promoted_at: args.at, gate_fingerprint: args.fingerprint }
    return 'promotion'
  },
  close(record, args, context) {
    if (record.outcome !== null) {
      if (args.outcome !== undefined && args.outcome !== record.outcome) {
        throw new Refusal(`run already ended with outcome ${record.outcome}; refusing ${args.outcome}`)
      }
      if (args.ruling !== undefined) {
        if (record.outcome !== 'abandoned') {
          throw new Refusal(`run already ended with outcome ${record.outcome}; --ruling is accepted only for abandoned`)
        }
        const rulingPath = resolveArchivedAbandonedRuling(context.root, context.slate, record.run_id, args.ruling)
        const ruling = prepareAbandonedRuling(context.common, record.run_id, rulingPath)
        if (!(record.interventions ?? []).some((entry) => entry.kind === 'other' && entry.note === ruling.note)) {
          throw new Refusal('run already closed as abandoned without this ruling; history is never rewritten')
        }
      }
      return null
    }
    if (!['capped', 'escalated', 'abandoned'].includes(args.outcome)) {
      throw new UsageError('--outcome must be capped, escalated or abandoned for an open run (ready-for-review is `promote`)')
    }
    if (args.ruling !== undefined && args.outcome !== 'abandoned') {
      throw new UsageError('--ruling is accepted only with --outcome abandoned')
    }
    const { cancelled } = replayed(() => directiveState(record))
    if (cancelled && args.outcome !== 'abandoned') {
      throw new Refusal(`the workflow was cancelled by ${directiveLabel(cancelled)}; it ends only as abandoned, not ${args.outcome}`)
    }
    guardTimestamp(record, args.at)
    const enteredAt = record.stage_transitions.at(-1).entered_at
    if (isBefore(args.at, enteredAt)) {
      throw new Refusal(`${args.at} is before the active stage ${record.stage_transitions.at(-1).stage} began (${enteredAt}); a run cannot end before its last stage started`)
    }
    closeLastExit(record, args.exit, { required: true })
    let afterValidate = null
    if (args.ruling !== undefined) {
      const ruling = prepareAbandonedRuling(context.common, record.run_id, args.ruling)
      record.interventions.push({ kind: 'other', at: args.at, note: ruling.note })
      afterValidate = ruling.publish
    }
    record.outcome_transitions = appendChain(record.outcome_transitions, OUTCOME_FIELDS, { outcome: args.outcome, at: args.at })
    record.outcome = args.outcome
    return afterValidate ? { summary: `outcome → ${args.outcome}`, afterValidate } : `outcome → ${args.outcome}`
  },
}

function orchestratorArchivePaths(root, slate, runId) {
  return {
    source: join(root, 'slates', slate, 'orchestrator', runId),
    target: join(root, 'runs', runId, 'orchestrator'),
  }
}

function canonicalizeMissingPath(target) {
  let current = resolve(target)
  const suffix = []
  for (;;) {
    try {
      return join(realpathSync(current), ...suffix)
    } catch (error) {
      if (error.code !== 'ENOENT') return null
      const parent = dirname(current)
      if (parent === current) return join(current, ...suffix)
      suffix.unshift(basename(current))
      current = parent
    }
  }
}

// On a retry of `close --outcome abandoned --ruling`, a missing ruling path
// that belonged to this run's archived orchestrator directory resolves to its
// archived copy under `runs/<run-id>/orchestrator/`, unless a symbolic link
// occupies that archive source path (a real directory left behind by an
// interrupted archive still maps). Existing files and paths outside that
// archive source keep their original path unchanged.
function resolveArchivedAbandonedRuling(root, slate, runId, file) {
  const resolved = resolve(file)
  try {
    lstatSync(resolved)
    return file
  } catch (error) {
    if (error.code !== 'ENOENT') return file
  }
  const { source, target } = orchestratorArchivePaths(root, slate, runId)
  try {
    if (lstatSync(source).isSymbolicLink()) return file
  } catch (error) {
    if (error.code !== 'ENOENT') return file
  }
  const canonicalSource = canonicalizeMissingPath(source)
  const canonicalFile = canonicalizeMissingPath(resolved)
  if (canonicalSource === null || canonicalFile === null) return file
  const rel = relative(canonicalSource, canonicalFile)
  if (rel === '' || rel === '..' || rel.startsWith(`..${sep}`) || isAbsolute(rel)) return file
  const archived = join(target, rel)
  return existsSync(archived) ? archived : file
}

// archiveOrchestratorFiles — move `slates/<slate>/orchestrator/<run-id>/`
// into `runs/<run-id>/orchestrator/`, one attempt directory at a time, and
// refuse rather than overwrite an attempt already archived.
export function archiveOrchestratorFiles(root, slate, runId) {
  const { source, target } = orchestratorArchivePaths(root, slate, runId)
  if (!existsSync(source)) return []
  mkdirSync(target, { recursive: true })
  const entries = readdirSync(source)
  const clashes = entries.filter((name) => existsSync(join(target, name)))
  if (clashes.length > 0) {
    throw new Refusal(`archive target already holds ${clashes.map((name) => join(target, name)).join(', ')}; refusing to overwrite`)
  }
  for (const name of entries) renameSync(join(source, name), join(target, name))
  rmdirSync(source)
  return entries
}

function releasingAfter(held, fn) {
  try {
    return fn()
  } finally {
    for (const release of held.reverse()) release()
  }
}

function recordMutation(command, args, { check = false } = {}) {
  const { common, root } = stateRoot()
  const slate = requireId('slate', args.slate)
  const session = requireId('session', args.session)
  const runId = requireId('run-id', args['run-id'])
  const atExplicit = args.at !== undefined
  args.at = resolveAt(args.at)
  const canonical = join(root, 'runs', runId, 'run.json')
  assertRunOwner(root, slate, runId)
  if (check) {
    checkSlateLock({ root, slate, session, ownerToken: args['owner-token'], milestone: args.milestone, issues: args.issues })
    assertRunCanBindToSlate(root, slate, runId)
  } else {
    acquireSlateLock({ root, slate, session, ownerToken: args['owner-token'], milestone: args.milestone, issues: args.issues })
    if (command === 'escaped-defect') {
      // Attribution must never claim a planned lane before lane-init.
      if (readRegularRunOwner(root, runId) !== slate || !lstatSync(canonical, { throwIfNoEntry: false })?.isFile()) {
        throw new Refusal('escaped-defect requires an existing owned run')
      }
    } else bindRunToSlate(root, slate, runId)
  }
  if (command !== 'transition' && ADVANCE_FLAGS.some((name) => args[name] !== undefined)) {
    throw new UsageError('--from-stage, --record-digest and --generation apply only to transition')
  }
  // A lock a mutator takes (the active pointer's) is held through publication
  // and released before the run.json mutex, the reverse of the order taken.
  const held = []
  const holdPointerLock = (pointer) => { held.push(acquirePointerLock(pointer)) }
  const summary = withMutex(canonical, () => releasingAfter(held, () => {
    const record = readJson(canonical, 'run record')
    const recordDigest = `sha256:${sha256File(canonical)}`
    if (record.run_id !== runId) throw new Refusal(`${canonical} records run_id ${JSON.stringify(record.run_id)}, not ${runId}`)
    if (!Array.isArray(record.stage_transitions) || record.stage_transitions.length === 0) {
      throw new Refusal(`${canonical} has no stage_transitions`)
    }
    validateFile('run', canonical, `existing ${canonical}`)
    refuseAfterCancel(record, command)
    if (command === 'transition' && args.stage === 'implement') {
      const retained = currentPlan(root, slate)?.retained_lanes?.find((entry) => entry.lane.run_id === runId)
      if (retained && retained.state !== 'working') throw new Refusal('retained lane must pass reactivation admission before a fix round')
    }
    const lastEscape = record.escaped_defects?.at(-1)
    if (lastEscape && record.outcome === null && (command === 'close' || command === 'promote')) {
      if (!atExplicit) args.at = new Date().toISOString()
      if (isBefore(args.at, lastEscape.at)) throw new Refusal('a run cannot end before its last escape attribution')
    }
    const candidate = check ? structuredClone(record) : record
    const mutation = MUTATORS[command](candidate, args, { common, root, slate, recordDigest, atExplicit, holdPointerLock })
    if (mutation === null) return null
    const { summary: result, afterValidate = null } = typeof mutation === 'string'
      ? { summary: mutation }
      : mutation
    if (check) {
      validateCandidate('run', canonical, candidate)
    } else {
      // Keep deferred durable side effects behind a full dry validation of
      // the complete candidate. Ordinary mutations retain writeValidated's
      // single validation/replacement path.
      if (afterValidate) {
        validateCandidate('run', canonical, candidate)
        afterValidate()
      }
      writeValidated('run', canonical, candidate)
    }
    return result
  }))
  if (check) return `checked ${summary === null ? 'no change (already recorded)' : summary} (read-only)`
  if (summary !== null && ['transition', 'bind-pr', 'promote', 'close'].includes(command)) projectRecordBestEffort(dirname(canonical))
  const retirement = command === 'promote' || command === 'close' ? retireActivePointer(runId) : null
  if (command === 'close') {
    const moved = archiveOrchestratorFiles(root, slate, runId)
    const closed = summary === null ? 'run already closed' : `recorded ${summary}`
    return `${closed}; ${retirement}; archived ${moved.length} orchestrator attempt(s) into runs/${runId}/orchestrator/`
  }
  if (command === 'promote') return `recorded ${summary}; ${retirement}`
  return summary === null ? 'no change (already recorded)' : `recorded ${summary}`
}

// Recovery appends its own history; it never reopens the lane or changes its owner.
// Authorization is a current lock over the source lane's qualified issue. This
// permits a different slate/session only after the old reservation is released;
// no lock recovery or ownership transfer is implicit in this command.
function takeoverMutation(command, args) {
  const { root } = stateRoot()
  const slate = requireId('slate', args.slate)
  const session = requireId('session', args.session)
  const runId = requireId('run-id', args['run-id'])
  const explicitAt = args.at
  const at = resolveAt(explicitAt)
  const { registry } = lockPaths(root, slate)
  return withMutex(registry, () => {
    const lock = validateSlateLock({ root, slate, session, ownerToken: args['owner-token'] })
    const owner = readRunOwner(root, runId)
    if (owner === null) throw new Refusal('takeover requires an existing run owner')
    const revisions = readValidatedPlan(root, owner)?.revisions ?? []
    const keys = new Set()
    for (const { plan } of revisions) {
      for (const lane of [...plan.lanes, ...(plan.retained_lanes ?? []).map((entry) => entry.lane)]) {
        if (lane.run_id === runId) keys.add(issueKey({}, lane.issue, lane.repo ?? plan.repo ?? originRepository()))
      }
    }
    if (keys.size !== 1 || !lock.scope.issues.some((issue) => keys.has(issueKey({}, issue, currentPlan(root, slate)?.repo ?? originRepository())))) {
      throw new Refusal("takeover lock must reserve the source run's same qualified issue")
    }
    // Check other reservations even when the caller's scope has not changed.
    for (const name of readdirSync(lock.dir)) {
      if (!name.endsWith('.json') || name === `${slate}.json`) continue
      const other = readLock(join(lock.dir, name))
      const otherPlan = currentPlan(root, other.slate_id)
      if (other.issues.some((issue) => keys.has(issueKey({}, issue, otherPlan?.repo ?? originRepository())))) {
        throw new Refusal('source issue is still reserved by another slate; no takeover or lock recovery is performed')
      }
    }
    const canonical = join(root, 'runs', runId, 'run.json')
    return withMutex(canonical, () => {
      const record = readJson(canonical, 'run record')
      validateFile('run', canonical, 'existing run')
      if (record.run_id !== runId || !['escalated', 'capped'].includes(record.outcome)) {
        throw new Refusal('takeover requires the existing run outcome to be escalated or capped')
      }
      const pr = { number: Number(args.number), url: args.url }
      if (canonicalJson(pr) !== canonicalJson(record.pr) || record.pr === null) {
        throw new Refusal("takeover must name the run's bound PR number and URL")
      }
      const history = record.takeover_history ?? []
      const start = history[0]
      let content
      if (command === 'takeover') {
        if (![args.actor, args.reason].every((value) => typeof value === 'string' && value.trim() !== '')) {
          throw new UsageError('--actor and --reason (the lane terminal blocker) are required')
        }
        content = { kind: 'takeover', slate, session, actor: args.actor, reason: args.reason,
          pr, terminal_digest: record.outcome_transitions.at(-1).digest, at }
      } else {
        if (!start || start.slate !== slate || start.session !== session) {
          throw new Refusal('takeover promotion requires the recorded taking-over slate and session')
        }
        if (typeof args.gate !== 'string' || args.gate === '') throw new Refusal('--gate readiness pass document is required')
        const gate = readJson(args.gate, 'readiness gate document')
        if (!/^[0-9a-f]{40}$/.test(args.head ?? '') || typeof args.fingerprint !== 'string' || args.fingerprint.trim() === '' ||
            gate?.status !== 'pass' || !['ready', 'promoted'].includes(gate.condition) ||
            gate.head !== args.head || gate.fingerprint !== args.fingerprint) {
          throw new Refusal('takeover promotion requires a passing gate on the same head and fingerprint')
        }
        content = { ...Object.fromEntries(TAKEOVER_FIELDS.map((key) => [key, start[key]])),
          kind: 'promotion', at, head: args.head, gate_fingerprint: args.fingerprint }
      }
      const existing = history.find((entry) => entry.kind === content.kind)
      if (existing) {
        if (explicitAt === undefined) content.at = existing.at
        const picked = Object.fromEntries(TAKEOVER_FIELDS.map((key) => [key, existing[key]]))
        if (canonicalJson(picked) !== canonicalJson(content)) throw new Refusal('conflicting takeover retry; history is never rewritten')
        return 'no change (takeover already recorded)'
      }
      record.takeover_history = appendChain(history, TAKEOVER_FIELDS, content)
      if (args.check === true) validateCandidate('run', canonical, record)
      else writeValidated('run', canonical, record)
      return `${args.check === true ? 'checked' : 'recorded'} takeover ${content.kind}`
    })
  })
}

// Fixed supported locations: owner-record state, shared driver/broker state,
// and checkout-local state. Deduplicate common/local paths in a main checkout.
function remediationStatePaths({ runDir, commonDir, gitDir }, slug, repo, pr) {
  const directories = slug === 'codex-cloud' ? ['integrate-codex', 'integrate-codex-cloud'] : [`integrate-${slug}`]
  return [...new Set([
    join(runDir, `${slug}-review.json`),
    ...[commonDir, gitDir].flatMap((directory) => directories.map((name) => join(directory, name, repo, `${pr}.json`))),
  ])]
}

// Derive advisory integration finder slugs from the run's own validated policy
// projection; policies stamped with another run_id fail closed to gating.
function runAdvisoryFinders(runDir, record) {
  let raw
  try {
    raw = readFileSync(join(runDir, 'policy.json'), 'utf8')
  } catch (error) {
    return { finders: new Set(), reason: error?.code === 'ENOENT' ? 'missing' : 'invalid' }
  }
  let policy
  try {
    policy = JSON.parse(raw)
    if (!policy || typeof policy !== 'object' || Array.isArray(policy)) {
      return { finders: new Set(), reason: 'invalid' }
    }
    validateResolvedPolicy(policy)
  } catch {
    return { finders: new Set(), reason: 'invalid' }
  }
  if (Object.hasOwn(policy, 'run_id') && policy.run_id !== undefined) {
    if (typeof policy.run_id !== 'string' || !policy.run_id.trim()) {
      return { finders: new Set(), reason: 'invalid' }
    }
    if (policy.run_id !== record.run_id) {
      return { finders: new Set(), reason: 'foreign' }
    }
  }
  try {
    const selected = (record.finder_selection ?? [])
      .filter((entry) => entry?.stage === 'integration')
      .flatMap((entry) => entry?.effective ?? [])
      .map((entry) => (typeof entry === 'string' ? entry : entry?.finder))
    const candidates = [...new Set([...(policy.stages?.integration?.finders ?? []), ...selected])]
    if (candidates.length === 0) return { finders: new Set(), reason: null }
    const { classes } = classifyIntegrationFinders(record, policy, candidates)
    return {
      finders: new Set(candidates.filter((id) => classes[id] === 'advisory')),
      reason: null,
    }
  } catch {
    return { finders: new Set(), reason: 'invalid' }
  }
}

// Resolve the bound branch's worktree, including a cross-worktree conductor.
// Caller-named files assert a supported live location, never a scratch snapshot.
function requireRemediationReceipts(record, args, { common, root }) {
  const recover = (reason) => {
    throw new Refusal(`integration-remediation-unsettled: ${reason}; before remediation, bind-pr to the original PR if missing, restore its lane worktree/state, retain existing reserve authority; if it is missing, stop for owner recovery; otherwise capture terminal attach (or release an unused reservation), dispatch the integrator and run receipt. Never reset counters or fabricate a historical pass.`)
  }
  try {
    const runDir = join(root, 'runs', record.run_id)
    const binding = record.pr_bindings?.at(-1)
    let repo, pr
    try {
      const url = new URL(binding?.url)
      const match = /^\/([A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+)\/pull\/([1-9][0-9]*)$/.exec(url.pathname)
      if (!match || Number(match[2]) !== binding.number) throw new Error('invalid binding')
      repo = match[1]
      pr = binding.number
    } catch { recover('run has no valid bound PR; use bind-pr with its original number and URL') }
    const { branch, repoRoot } = branchHead(runDir)
    const worktrees = git(['worktree', 'list', '--porcelain', '-z'], repoRoot).split('\0\0')
      .map((entry) => entry.split('\0'))
      .filter((fields) => fields.includes(`branch refs/heads/${branch}`))
    if (worktrees.length !== 1) recover('bound branch has no unique live lane worktree')
    const lane = worktrees[0].find((field) => field.startsWith('worktree '))?.slice(9)
    if (!lane) recover('bound branch worktree cannot be resolved')
    const gitDir = git(['rev-parse', '--path-format=absolute', '--git-dir'], lane)
    const commonDir = stateRoot(lane).common
    const locations = { runDir, commonDir, gitDir }
    const entries = retainedAuthorities(record, { common, runId: record.run_id })
    const advisory = runAdvisoryFinders(runDir, record)
    const policyClause = advisory.reason
      ? `; every finder was treated as gating because the run policy is ${advisory.reason}`
      : ''
    const retainedFinders = new Set()
    const debts = unreceiptedReviewReservations(record, entries, { recordDir: runDir, advisoryFinders: advisory.finders })
    for (const entry of entries) {
      const state = entry.authority.snapshot
      if (state.repo !== repo || state.pr !== pr) recover('retained review authority belongs to another PR binding')
      retainedFinders.add(state.finder?.slug ?? 'codex-cloud')
    }
    const slugs = new Set(['codex-cloud', ...retainedFinders])
    for (const directory of new Set([commonDir, gitDir])) {
      for (const name of readdirSync(directory)) {
        if (name.startsWith('integrate-') && /^[a-z0-9]+(?:-[a-z0-9]+)*$/.test(name.slice(10))) {
          slugs.add(name === 'integrate-codex' ? 'codex-cloud' : name.slice(10))
        }
      }
    }
    for (const name of readdirSync(runDir)) {
      const match = /^([a-z0-9]+(?:-[a-z0-9]+)*)-review(?:\.spend)?\.json$/.exec(name)
      if (match) slugs.add(match[1])
    }
    const pathsFor = (slug) => remediationStatePaths(locations, slug, repo, pr)
    const asserted = new Set()
    for (const spec of args['finder-state'] ?? []) {
      const separator = spec.indexOf('=')
      const slug = spec.slice(0, separator), file = spec.slice(separator + 1)
      if (separator < 1 || !/^[a-z0-9]+(?:-[a-z0-9]+)*$/.test(slug) || asserted.has(slug)) {
        recover('--finder-state must be a unique SLUG=CANONICAL_PATH for each finder')
      }
      asserted.add(slug)
      slugs.add(slug)
      if (!pathsFor(slug).some((candidate) => resolve(file) === candidate ||
          (existsSync(candidate) && realpathSync(file) === realpathSync(candidate)))) {
        recover('--finder-state is not a supported canonical live state location')
      }
    }
    const optionalState = (file) => {
      let bytes
      try { bytes = readFileSync(file, 'utf8') } catch (error) {
        if (error.code === 'ENOENT') return null
        throw error // Unreadable is not authenticated absence.
      }
      const value = JSON.parse(bytes)
      if (!value || typeof value !== 'object' || Array.isArray(value)) recover(`invalid checker state or spend at ${file}`)
      return value
    }
    for (const slug of slugs) {
      const candidates = pathsFor(slug).map((file) => ({
        file, state: optionalState(file), spendMap: optionalState(file.replace(/\.json$/, '.spend.json')),
      }))
      const debt = debts.find((entry) => (entry.authority.snapshot.finder?.slug ?? 'codex-cloud') === slug &&
        !candidates.some(({ state }) => releasedReviewReservation(entry, state, entries)))
      if (debt) recover(`integration-receipt-required: retained reservation for ${slug} cycle ${debt.authority.snapshot.charged_cycles + debt.authority.snapshot.exempt_cycles} has no admitted terminal receipt or exact released-unused proof${policyClause}`)
      const hasSpend = candidates.some(({ spendMap }) => spendMap && Object.hasOwn(spendMap, record.run_id) &&
        (spendMap[record.run_id]?.charged !== 0 || spendMap[record.run_id]?.exempt !== 0))
      for (const { file, state, spendMap } of candidates) {
        const spend = spendMap?.[record.run_id]
        const hasRunSpend = spendMap && Object.hasOwn(spendMap, record.run_id)
        if (hasRunSpend && !['charged', 'exempt'].every((key) => Number.isInteger(spend?.[key]) && spend[key] >= 0)) {
          recover(`${slug} has invalid current-run spend counters at ${file}`)
        }
        if (hasRunSpend && !state &&
            (spend?.charged !== 0 || spend?.exempt !== 0)) recover(`${slug} has run spend without live reservation state`)
        if (!state) continue
        if (state.run_id !== record.run_id) {
          if (retainedFinders.has(slug) || hasSpend) recover(`${slug} state belongs to another run while this run retains authority or spend`)
          continue
        }
        if (state.repo !== repo || state.pr !== pr || (state.finder?.slug ?? 'codex-cloud') !== slug) {
          recover(`${slug} has no matching canonical live checker state`)
        }
        // A restored paid state cannot erase newer, unretained sidecar spend.
        // CI can reclassify charged/exempt cycles, so reconcile totals only.
        if (hasRunSpend && spend.charged + spend.exempt > state.charged_cycles + state.exempt_cycles) {
          recover(`${slug} current-run spend exceeds its matching live state's cumulative cycles`)
        }
        assertRemediationReviewSettled(record, state, entries, {
          recordDir: runDir,
          advisoryFinders: advisory.finders,
        })
        if (canonicalJson(readJson(file, 'live finder state')) !== canonicalJson(state)) {
          recover(`${slug} checker state changed during the remediation check; retry on its current frontier`)
        }
      }
    }
  } catch (error) {
    if (error instanceof Refusal && error.message.startsWith('integration-remediation-unsettled:')) throw error
    recover(error.message)
  }
}

// Capacity is a dispatch predicate, never a plan-coherence predicate. Historical
// lane assignments identify runs after handoff releases their Working slot.
// Lane initialization holds the dispatch mutex through its durable writes.
function github(kind, url, fields) {
  try {
    return JSON.parse(execFileSync('gh', [kind, 'view', url, '--json', fields], {
      encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'],
    }))
  } catch {
    throw new Refusal(`dispatch capacity is indeterminate: could not read ${kind} ${url}`)
  }
}

export function assertDispatchCapacity(root, candidatePlan, candidateLane, slate) {
  const retained = candidatePlan.retained_lanes ?? []
  const fix = retained.find((entry) => itemKey(candidatePlan, entry.lane, 'issue') === itemKey(candidatePlan, candidateLane, 'issue'))
  const issues = new Map()
  const runs = new Map()
  const add = (issue) => {
    if (!issue || typeof issue.url !== 'string') throw new Refusal('dispatch capacity: missing issue identity')
    // Canonical issue URL binds the host, repository and issue number.
    const url = issue.url.replace(/\/$/, '')
    if (!issues.has(url)) issues.set(url, { url, prs: new Set(), dispatched: false, preClaimAdmission: false })
    return issues.get(url)
  }
  const slates = join(root, 'slates')
  for (const entry of readdirSync(slates, { withFileTypes: true })) {
    if (entry.name !== slate || !entry.isDirectory() || !existsSync(join(slates, entry.name, 'plan.json'))) continue
    const plan = currentPlan(root, entry.name)
    const document = readJson(join(slates, entry.name, 'plan.json'), 'dispatch plan')
    for (const revision of document.revisions) {
      for (const lane of [...revision.plan.lanes, ...(revision.plan.retained_lanes ?? []).map((entry) => entry.lane)]) {
        const issue = revision.plan.issues.find((issue) => itemKey(revision.plan, issue) === itemKey(revision.plan, lane, 'issue'))
        if (!issue) throw new Refusal(`dispatch capacity: missing issue #${lane.issue} for historical run ${lane.run_id}`)
        const prior = runs.get(lane.run_id)
        if (prior && prior.url !== issue.url) throw new Refusal(`dispatch capacity: ambiguous run ${lane.run_id}`)
        runs.set(lane.run_id, issue)
      }
    }
    for (const issue of plan.issues) {
      const bindings = [issue.pr, ...(plan.merge_queue ?? []).filter((item) => itemKey(plan, item, 'issue') === itemKey(plan, issue)).map((item) => item.pr)]
      if (bindings.some((pr) => pr !== undefined)) {
        const item = add(issue)
        for (const pr of bindings) if (pr !== undefined) item.prs.add(item.url.replace(/\/issues\/[^/]+$/, `/pull/${pr}`))
      }
    }
  }
  const runRoot = join(root, 'runs')
  if (existsSync(runRoot)) for (const entry of readdirSync(runRoot, { withFileTypes: true })) {
    const file = join(runRoot, entry.name, 'run.json')
    if (!entry.isDirectory() || !existsSync(file)) continue
    if (!runs.has(entry.name)) continue
    validateFile('run', file, 'dispatch run')
    const run = readJson(file, 'dispatch run')
    if (run.run_id !== entry.name) throw new Refusal(`dispatch capacity: run identity differs from ${entry.name}`)
    const issue = runs.get(entry.name)
    if (!issue) throw new Refusal(`dispatch capacity: run ${entry.name} has no durable plan issue binding`)
    const item = add(issue)
    item.dispatched ||= run.outcome === null
    item.preClaimAdmission ||= run.outcome === null && run.dispatch_admission?.slate === slate &&
      !run.stage_transitions.some((transition) => transition.stage === 'claim')
    if (run.pr !== null && run.pr !== undefined) {
      if (typeof run.pr.url !== 'string') throw new Refusal(`dispatch capacity: invalid PR binding for ${entry.name}`)
      item.prs.add(run.pr.url)
    }
  }
  const candidate = add(candidatePlan.issues.find((issue) => itemKey(candidatePlan, issue) === itemKey(candidatePlan, candidateLane, 'issue')))
  const working = new Set([candidate.url])
  const inFlight = new Set([candidate.url])
  let candidateDeliveryOpen = false
  for (const item of issues.values()) {
    const state = github('issue', item.url, 'labels,state')
    if (!state || !['OPEN', 'CLOSED'].includes(state.state) || !Array.isArray(state.labels) ||
        state.labels.some((label) => !label || typeof label.name !== 'string')) {
      throw new Refusal(`dispatch capacity: invalid issue state for ${item.url}`)
    }
    if (item === candidate && state.state !== 'OPEN') throw new Refusal('dispatch candidate issue is closed')
    if (state.state === 'CLOSED') continue
    const retainedLane = retained.find((entry) => candidatePlan.issues.find((issue) => itemKey(candidatePlan, issue) === itemKey(candidatePlan, entry.lane, 'issue'))?.url.replace(/\/$/, '') === item.url)
    const claimed = state.labels.some((label) => label.name.startsWith('claim:'))
    if (claimed || item.preClaimAdmission) working.add(item.url)
    if (!retainedLane && item.dispatched && claimed) inFlight.add(item.url)
    for (const url of item.prs) {
      const pr = github('pr', url, 'state')
      if (!pr || !['OPEN', 'CLOSED', 'MERGED'].includes(pr.state)) throw new Refusal(`dispatch capacity: invalid PR state for ${url}`)
      if (pr.state === 'OPEN') {
        if (item === candidate) candidateDeliveryOpen = true
        inFlight.add(item.url)
        if (retainedLane?.state === 'working') working.add(item.url)
        if (!fix && retainedLane?.state === 'pending') throw new Refusal(`dispatch held: pending fix for ${item.url} takes the next Working slot`)
      }
    }
  }
  if (fix && !candidateDeliveryOpen) throw new Refusal('reactivation requires an open delivery PR')
  const breadth = (fix?.policy ?? candidatePlan.lane_profiles?.find((profile) => profile.lane === candidateLane.lane)?.policy ?? candidatePlan.policy).breadth
  const parallel = Math.min(breadth.max_parallel_agents, candidatePlan.dispatcher.parallel_cap)
  const flight = breadth.max_in_flight ?? breadth.max_parallel_agents
  const counts = `working ${working.size}, in-flight ${inFlight.size} (including candidate #${candidateLane.issue})`
  if (working.size > parallel) throw new Refusal(`dispatch exceeds max_parallel_agents ${parallel}: ${counts}`)
  if (inFlight.size > flight) throw new Refusal(`dispatch exceeds max_in_flight ${flight}: ${counts}`)
  return { working: working.size, in_flight: inFlight.size }
}

// The caller holds the plan mutex. Capacity is scoped to that slate, so its
// GitHub reads need only the plan mutex before taking the dispatch mutex.
export function withSlateDispatch(root, slate, laneName, action) {
  const plan = currentPlan(root, slate)
  if (!plan) throw new Refusal(`dispatch admission: missing owner plan for slate ${slate}`)
  const retained = plan.retained_lanes?.find((entry) => entry.lane.lane === laneName)
  if (retained && retained.state !== 'working') throw new Refusal('reactivate the retained lane before initializing its fresh run')
  const lane = plan.lanes.find((entry) => entry.lane === laneName) ?? retained?.lane
  if (!lane) throw new Refusal(`unknown lane ${laneName} in the last validated plan revision`)
  const counts = assertDispatchCapacity(root, plan, lane, slate)
  return withMutex(join(root, 'dispatch'), () => action(plan, lane, counts))
}

// Initialize a planned lane without inventing a slate or changing its scope.
// The provisioning composer validates its other inputs before calling this
// writer; direct callers receive the same run/ownership/lock protections.
export function laneInit(args) {
  const { root } = stateRoot()
  const slate = requireId('slate', args.slate)
  const session = requireId('session', args.session)
  const laneName = requireId('lane', args.lane)
  const at = resolveAt(args.at)
  return withSlateDispatch(root, slate, laneName, (plan, lane, counts) => {
    const runId = requireId('run-id', lane.run_id)
    const repoRoot = git(['rev-parse', '--show-toplevel'])
    const activationPredecessor = checkActivationAllowed(repoRoot, lane.branch, runId)
    const isRetained = plan.retained_lanes?.some((entry) => entry.lane.lane === laneName)
    let foreignBinding, retainedLease
    if (isRetained) {
      try {
        execFileSync('bash', [monitorPath(), 'check-assets', '--repo-root', repoRoot],
          { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] })
      } catch (error) {
        throw new Refusal(`asset preflight refused: ${`${error.stderr || ''}`.trim() || `exit ${error.status}`}`)
      }
      // Terminal pointers may already be retired. Resolve both bindings from
      // the last run of this delivery in the validated plan, never from cwd.
      const document = readValidatedPlan(root, slate)
      const previous = document.revisions.slice().reverse()
        .map(({ plan: prior }) => [...prior.lanes, ...(prior.retained_lanes ?? []).map((entry) => entry.lane)]
          .find((entry) => entry.lane === laneName && entry.run_id !== runId &&
            itemKey(prior, entry, 'issue') === itemKey(plan, lane, 'issue') && entry.branch === lane.branch))
        .find((entry) => entry !== undefined)
      if (!previous || (activationPredecessor.run_id !== null && activationPredecessor.run_id !== previous.run_id)) {
        throw new Refusal('retained lane has no matching predecessor')
      }
      const previousDir = join(root, 'runs', previous.run_id)
      if (!lstatSync(previousDir, { throwIfNoEntry: false })?.isDirectory() ||
          !lstatSync(join(previousDir, 'run.json'), { throwIfNoEntry: false })?.isFile()) {
        throw new Refusal('retained lane predecessor record is unavailable')
      }
      const leaseFile = join(previousDir, 'lane-lease.json')
      if (lstatSync(leaseFile, { throwIfNoEntry: false })) {
        const lease = readRegularJson(leaseFile, 'predecessor lane lease')
        const binding = readRegularJson(join(previousDir, 'branch.json'), 'predecessor branch binding')
        if (readRegularRunOwner(root, previous.run_id) !== slate || binding?.run_id !== previous.run_id ||
            binding.version !== 1 || binding.branch !== lane.branch || lease?.run_id !== previous.run_id ||
            !Number.isSafeInteger(lease.generation) || lease.generation < 1 ||
            (activationPredecessor.run_id !== null && activationPredecessor.generation !== lease.generation) ||
            typeof lease.id !== 'string' || !/^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/.test(lease.id)) {
          throw new Refusal('invalid predecessor lane lease for retained activation')
        }
        retainedLease = { run_id: runId, generation: activationPredecessor.generation + 1, id: lease.id }
      }
      const target = itemRepository(plan, lane)
      if (target !== undefined && target !== repository(plan.repo)) {
        const clone = runRepository(previousDir, repoRoot)
        const binding = readJson(join(previousDir, 'branch.json'), 'predecessor branch binding')
        if (binding.repo !== target || binding.branch !== lane.branch) throw new Refusal('foreign retained lane predecessor binding differs')
        foreignBinding = { repo: target, repo_root: clone }
      }
    }
    const baseSha = plan.base_sha
    const revision = isRetained
      ? git(['log', '-1', '--format=%H', baseSha, '--', ':(top)agent-registry.json'], repoRoot)
      : null
    if (isRetained && !/^[0-9a-f]{40}$/.test(revision)) {
      throw new Refusal(`the merge base ${baseSha} carries no agent-registry.json revision`)
    }
    const runDir = join(root, 'runs', runId)
    const canonical = join(runDir, 'run.json')
    if (existsSync(canonical)) throw new Refusal(`${canonical} already exists`)
    if (existsSync(runDir) && readdirSync(runDir).length > 0) {
      throw new Refusal(`${runDir} already contains state; inspect before initializing`)
    }
    assertRunOwner(root, slate, runId)
    const profile = plan.retained_lanes?.find((entry) => entry.lane.lane === laneName)?.policy ?? plan.lane_profiles?.find((entry) => entry.lane === laneName)?.policy ?? plan.policy
    const record = kickoffRecord(runId, at,
      `resolved: rigor ${profile.rigor} (${profile.rigor_source}), strategy ${profile.strategy} (${profile.strategy_source}); lane ${laneName} of slate ${slate}, session ${session}`)
    record.dispatch_admission = { slate, ...counts, at }
    const projection = lanePolicyProjection(plan, lane, args.policy)
    const selection = finderSelection(projection)
    if (selection.length > 0) record.finder_selection = selection
    // Validate the complete kickoff record before creating its durable directory.
    // This also rejects calendar-invalid timestamps resolveAt cannot detect.
    const temporary = mkdtempSync(join(tmpdir(), 'lane-init-'))
    try {
      writeValidated('run', join(temporary, 'run.json'), record)
    } finally {
      rmSync(temporary, { recursive: true, force: true })
    }
    acquireSlateLock({ root, slate, session, ownerToken: args['owner-token'] })
    mkdirSync(runDir, { recursive: true })
    return withMutex(canonical, () => {
      if (existsSync(canonical)) throw new Refusal(`${canonical} already exists`)
      try {
        writeValidated('run', canonical, record)
        bindRunToSlate(root, slate, runId)
        publishExclusive(join(runDir, 'policy.json'), `${JSON.stringify(projection, null, 2)}\n`, 'policy projection')
        if (!isRetained) return JSON.stringify({ run_id: runId, record_directory: runDir })
        if (retainedLease) publishExclusive(join(runDir, 'lane-lease.json'), JSON.stringify(retainedLease) + '\n', 'lane lease')
        if (foreignBinding) publishExclusive(join(runDir, 'branch.json'), `${JSON.stringify({ version: 1, run_id: runId, branch: lane.branch, ...foreignBinding }, null, 2)}\n`, 'foreign branch binding')
        const active = activePointerPath(root, lane.branch)
        let generation
        try {
          generation = Number(execFileSync('bash', [monitorPath(), 'activate', '--active-state', active,
            '--run-id', runId, '--branch', lane.branch,
            '--expected-predecessor', activationPredecessor.run_id ?? 'absent',
            '--expected-generation', String(activationPredecessor.generation),
            '--registry-revision', revision, '--writer', 'feature-owner', '--repo-root', repoRoot],
          { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }).trim())
        } catch (error) {
          throw new Refusal(`activation refused: ${`${error.stderr || ''}`.trim() || `exit ${error.status}`}`)
        }
        return JSON.stringify({ run_id: runId, record_directory: runDir, branch: lane.branch,
          generation, active_state_path: active })
      } catch (error) {
        if (isRetained) {
          // A subprocess failure may follow committed activation. Preserve its
          // files unless the pointer is confirmed absent or names another run.
          let removeRunFiles = false
          try {
            const pointer = JSON.parse(readFileSync(activePointerPath(root, lane.branch), 'utf8'))
            removeRunFiles = typeof pointer?.run_id === 'string' && pointer.run_id !== runId
          } catch (pointerError) {
            removeRunFiles = pointerError.code === 'ENOENT'
          }
          if (removeRunFiles) {
            for (const name of ['run.json', 'owner-slate', 'policy.json', 'branch.json', 'lane-lease.json']) rmSync(join(runDir, name), { force: true })
          }
        }
        throw error
      }
    })
  })
}

function kickoffRecord(runId, at, exit) {
  return {
    schema: 2, run_id: runId, initiated_by: 'human', started_at: at,
    stage_transitions: [{ stage: 'kickoff', entered_at: at, exit }],
    receipts: [], interventions: [], outcome: null, pr: null,
    evidence_comments: [], evidence_registrations: [], pr_bindings: [],
    outcome_transitions: [], settlements: [], promotion: null,
  }
}

// Preserve the resolver's complete projection for both kickoff writers. Fields
// such as stages, tier_order and gates govern later receipts and pushes.
function kickoffPolicyProjection(policy, plannedPolicy) {
  return { ...policy, rigor: { ...policy.rigor, source: policy.rigor.source ?? plannedPolicy.rigor_source } }
}

function finderSelection(policy) {
  return (Array.isArray(policy.finder_selection) ? policy.finder_selection : [])
    .map(({ stage, configured, requested, effective }) => ({ stage, configured, requested, effective }))
}

export function sourcedLimits(policy) {
  const limits = new Map()
  for (const pin of policy?.operator_pins ?? []) {
    const match = /^intake ([a-z-]+) = (.*)$/.exec(pin)
    if (!match || !SESSION_LIMITS.some(([id]) => id === match[1])) continue
    let data
    try { data = JSON.parse(match[2]) } catch { continue }
    if (data?.source !== undefined) limits.set(pin, { ...data, id: match[1] })
  }
  return limits
}

// The pins planPolicy derives from a resolution's gate-budget disclosures.
export const GATE_PIN = /^gate (?:full_gate_runs|max_concurrent_full_gates)=/
const gatePins = (policy) => (Array.isArray(policy?.disclosures) ? policy.disclosures : [])
  .filter((entry) => entry?.code === 'gate-budget-override')
  .map((entry) => `gate ${entry.setting}=${entry.value} (baseline ${entry.baseline}; source ${entry.source})`)

export function lanePolicyProjection(plan, lane, policyFile) {
  if (typeof policyFile !== 'string' || !policyFile) throw new UsageError('--policy is required (resolved-policy JSON)')
  const policy = readJson(policyFile, '--policy')
  try {
    validateResolvedPolicy(policy)
  } catch (error) {
    throw new Refusal(`--policy is not a complete resolved policy projection: ${error.message}`)
  }
  const profile = plan.retained_lanes?.find((entry) => entry.lane.lane === lane.lane)?.policy ?? plan.lane_profiles?.find((entry) => entry.lane === lane.lane)?.policy ?? plan.policy
  const projected = planPolicy(policy, { strategySource: profile.strategy_source, operatorPins: profile.operator_pins })
  // The plan may carry attributed prose ("explicit operator input ...") where
  // the resolver records "operator". Compare execution values, not that prose.
  projected.rigor_source = profile.rigor_source
  const expected = { ...profile, breadth: { ...profile.breadth,
    max_in_flight: profile.breadth.max_in_flight ?? profile.breadth.max_parallel_agents } }
  if (Object.hasOwn(expected.caps, 'full_gate_runs') && !Object.hasOwn(projected.caps, 'full_gate_runs')) {
    projected.caps = { ...projected.caps, full_gate_runs: policy.rounds.full_gate_runs ?? null }
  }
  if (expected.gates === undefined && projected.gates !== undefined && (projected.gates.max_concurrent_full_gates ?? null) === null) {
    delete projected.gates
  }
  if (canonicalJson(projected) !== canonicalJson(expected)) {
    throw new Refusal('--policy does not match the lane profile in the last validated plan revision')
  }
  // The projection above starts from the profile's own pins, so it cannot see a
  // gate disclosure that was taken out of the file after resolution. The file
  // itself has to state every gate pin the profile holds for its current
  // values (harmon-devkit#2541). A pin for a value the profile no longer has is
  // one an earlier resolution left behind.
  const current = [`gate full_gate_runs=${expected.caps.full_gate_runs} (`, `gate max_concurrent_full_gates=${expected.gates?.max_concurrent_full_gates} (`]
  const recorded = profile.operator_pins.filter((pin) => current.some((start) => pin.startsWith(start)))
  if (canonicalJson([...recorded].sort()) !== canonicalJson(gatePins(policy).sort())) {
    throw new Refusal('--policy does not state the gate disclosures of the lane profile in the last validated plan revision')
  }
  // The rendered policy-disclosure section reads disclosures[], so the lane's operator pins go
  // there. A gate-budget pin does not: the resolution states the current budget in it already,
  // and a pin kept from an earlier resolution would contradict that. A fresh run may start from
  // an earlier run's projection, which carries the pins already.
  const carried = (policy.disclosures ?? []).filter(({ kind }) => kind === 'operator pin').map(({ detail }) => detail)
  const limits = sourcedLimits(plan.policy)
  const pins = profile.operator_pins.filter((pin) => !GATE_PIN.test(pin) && !carried.includes(pin) && !limits.has(pin))
  const projection = kickoffPolicyProjection(policy, profile)
  if (!pins.length && !limits.size) return projection
  const disclosures = (policy.disclosures ?? []).filter(({ kind }) => !limits.size || kind !== 'session limit')
  for (const { id, answer, default: baseline, source } of limits.values()) {
    const own = id === 'agent-runs' && source === 'profile' ? profile.breadth.max_agent_runs : undefined
    disclosures.push({ kind: 'session limit', detail: `${id} ${own ?? answer} (default ${own ?? baseline}, source ${source})` })
  }
  return { ...projection, disclosures: [...disclosures, ...pins.map((detail) => ({ kind: 'operator pin', detail }))] }
}

// ---------------------------------------------------------------------------
// Solo runs: the inline confidence-stage path (harmon-devkit#1183, #973)
// ---------------------------------------------------------------------------
//
// An interactive session with no orchestrator still runs its confidence
// stages, and the #973 decision is that it records them in a REAL run, the
// same files the orchestrated path writes, never a second format. These four
// commands are the only writers that path needs beyond `transition`,
// `bind-pr`, `promote` and `close` above; each validates with the same
// validator and publishes through the same no-clobber or
// candidate/rename/readback steps.
//
//   solo-init  reserves a minimal single-lane run: a one-lane slate
//              `solo-<run-id>` (its own plan, lock and owner binding, so every
//              existing writer accepts the run unchanged), the resolved policy
//              projection as policy.json, a kickoff run.json, and the branch's
//              active pointer through orchestrate's dev-flow-monitor.sh.
//              Invariant: every refusable precondition (the registry revision,
//              the session's actor in its trusted set, the branch's pointer
//              naming no live run) is resolved before the first write, and a
//              step that still fails afterwards undoes everything this call
//              created. It supersedes only a pointer whose run has ended. A
//              terminal run's pointer is retired; a new run on the same branch
//              therefore starts at generation 1 again.
//   receipt    admits one challenger/reviewer pass (see admitPass), puts it at
//              passes/<stage>-r<round>-<slot>.json (no-clobber), and appends
//              its {kind:"pass"} receipt.
//   slot-failure records exhausted primaries after retries and fallbacks.
//              Without a receipt, supply all slots together in --slot.
//   adjudicate validates one round's adjudication document against that
//              round's receipted passes, publishes it (no-clobber) under
//              adjudications/, and re-validates run.json with it, removing it
//              again if the record no longer validates.
//   ledger     materializes the exit engine's evidence inputs for one stage
//              from the branch's own commits: history.<stage>.json (the change ledger,
//              one entry per file the fix between consecutive reviewed heads
//              touched) and heads.json (the branch's first-parent head map).

const SOLO_ROLES = ['orchestrator', 'implementer', 'challenger', 'reviewer', 'integrator']
const CONFIDENCE_STAGES = new Set(['challenge', 'review'])

export function soloSlate(runId) {
  return `solo-${runId}`
}

function git(args, cwd = process.cwd(), execute = execFileSync) {
  return execute('git', ['--no-replace-objects', ...args], {
    cwd,
    encoding: 'utf8',
    maxBuffer: 64 * 1024 * 1024,
    stdio: ['ignore', 'pipe', 'pipe'],
    env: { ...process.env, GIT_NO_REPLACE_OBJECTS: '1' },
  }).replace(/\n$/, '')
}

function monitorPath() {
  const monitor = resolve(ASSET_DIR, '..', '..', 'orchestrate', 'assets', 'dev-flow-monitor.sh')
  if (!existsSync(monitor)) {
    throw new Refusal(`${monitor} is missing; vendor the universal skill category as a unit`)
  }
  return monitor
}

function checkActivationAllowed(repoRoot, branch, runId) {
  const monitor = monitorPath()
  try {
    const snapshot = JSON.parse(execFileSync('bash', [monitor, 'check-activation', '--branch', branch, '--run-id', runId,
      '--repo-root', repoRoot], {
      cwd: repoRoot,
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'pipe'],
    }).trim())
    if (!snapshot || !Number.isSafeInteger(snapshot.generation) || snapshot.generation < 0 ||
        (snapshot.run_id !== null && !/^[A-Za-z0-9._-]+$/.test(snapshot.run_id)) ||
        (snapshot.run_id === null && snapshot.generation !== 0) ||
        (snapshot.run_id !== null && snapshot.generation < 1)) {
      throw new Refusal('activation preflight returned an invalid predecessor snapshot')
    }
    return snapshot
  } catch (error) {
    if (error instanceof Refusal) throw error
    const details = [error.stderr, error.stdout]
      .map((value) => (Buffer.isBuffer(value) ? value.toString('utf8') : `${value ?? ''}`))
      .filter(Boolean)
      .join('\n')
      .trim()
    throw new Refusal(`activation refused: ${details || `exit ${error.status ?? 'unknown'}`}`)
  }
}

function activePointerPath(root, branch) {
  return join(root, 'active', `${createHash('sha256').update(branch, 'utf8').digest('hex')}.json`)
}

function retireActivePointer(runId) {
  try {
    const repoRoot = git(['rev-parse', '--show-toplevel'])
    return execFileSync('bash', [monitorPath(), 'retire', '--run-id', runId, '--repo-root', repoRoot], {
      cwd: repoRoot,
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'pipe'],
    }).trim()
  } catch (error) {
    const details = [error.stderr, error.stdout]
      .map((value) => (Buffer.isBuffer(value) ? value.toString('utf8') : `${value ?? ''}`))
      .filter(Boolean)
      .join('\n')
      .trim()
    console.error(`warning: active pointer retirement for ${runId} did not complete${details ? `:\n${details}` : ` (exit ${error.status ?? 'unknown'})`}`)
    return 'active pointer retirement reported incomplete'
  }
}

function pruneActivePointers(args) {
  try {
    const repoRoot = resolve(args['repo-root'] ?? git(['rev-parse', '--show-toplevel']))
    const command = [monitorPath(), 'prune']
    if (args['dry-run'] === true) command.push('--dry-run')
    command.push('--repo-root', repoRoot)
    return execFileSync('bash', command, {
      cwd: repoRoot,
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'pipe'],
    }).trim()
  } catch (error) {
    const details = [error.stderr, error.stdout]
      .map((value) => (Buffer.isBuffer(value) ? value.toString('utf8') : `${value ?? ''}`))
      .filter(Boolean)
      .join('\n')
      .trim()
    throw new Refusal(`active pointer prune failed${details ? `:\n${details}` : ` (exit ${error.status ?? 'unknown'})`}`)
  }
}

// publishExclusive — write `content` to `target` only if it does not exist,
// through a dot-file beside it and link(2); an existing target is adopted
// when it holds exactly these bytes and refused otherwise. Returns whether
// this call created it.
function publishExclusive(target, content, label) {
  mkdirSync(dirname(target), { recursive: true })
  if (existsSync(target)) {
    if (!readFileSync(target).equals(Buffer.from(content))) {
      throw new Refusal(`${target} already exists with different content; a published ${label} is never overwritten`)
    }
    return false
  }
  const temporary = join(dirname(target), `.${label.replace(/[^a-z]/g, '')}.${process.pid}.${randomBytes(4).toString('hex')}`)
  writeFileSync(temporary, content)
  try {
    linkSync(temporary, target)
  } catch (error) {
    if (error.code !== 'EEXIST') throw error
    if (!readFileSync(target).equals(Buffer.from(content))) {
      throw new Refusal(`${target} was published concurrently with different content; refusing`)
    }
    return false
  } finally {
    unlinkSync(temporary)
  }
  return true
}

export function planPolicy(policy, { strategySource = policy?.strategy?.chosen_by ?? 'default_strategy', operatorPins = [] } = {}) {
  const fail = (what) => {
    throw new Refusal(`--policy is not a resolved policy projection (devflow-policy.mjs resolve): ${what}`)
  }
  const rounds = policy?.rounds
  const breadth = policy?.breadth
  if (typeof policy?.rigor?.level !== 'string') fail('no rigor.level')
  if (!rounds || !breadth) fail('no rounds or breadth')
  if (typeof policy?.strategy?.name !== 'string') fail('no strategy.name')
  const role_tiers = {}
  for (const role of SOLO_ROLES) {
    const tier = policy?.roles?.[role]?.tier
    if (typeof tier !== 'string') fail(`no roles.${role}.tier`)
    role_tiers[role] = tier
  }
  const caps = Object.fromEntries(['challenge', 'review', 'integration', 'remediation', 'min_rounds', 'wall_clock_min'].map((k) => [k, rounds[k]]))
  if (rounds.full_gate_runs !== undefined && rounds.full_gate_runs !== null) {
    caps.full_gate_runs = rounds.full_gate_runs
  }
  const gates = policy?.gates
    ? {
        round_code: policy.gates.round_code,
        round_docs: policy.gates.round_docs,
        secret_scan: policy.gates.secret_scan,
        max_concurrent_full_gates: policy.gates.max_concurrent_full_gates ?? null,
      }
    : undefined
  const gateOverridePins = gatePins(policy)
  const mergedPins = [...operatorPins]
  for (const pin of gateOverridePins) {
    if (!mergedPins.includes(pin)) mergedPins.push(pin)
  }
  return {
    rigor: policy.rigor.level,
    // The projection names its own source for an operator or label choice;
    // `chosen_by: null` is the reader's statement that the default applied.
    rigor_source: policy.rigor.source ?? policy.rigor.chosen_by ?? 'default_rigor',
    caps,
    ...(gates !== undefined ? { gates } : {}),
    breadth: { max_agent_runs: breadth.max_agent_runs, max_parallel_agents: breadth.max_parallel_agents,
      max_in_flight: breadth.max_in_flight ?? breadth.max_parallel_agents },
    strategy: policy.strategy.name,
    strategy_source: strategySource,
    role_tiers,
    operator_pins: mergedPins,
  }
}

// governingRegistryRevision — the agent-registry.json revision the merge base
// carries: --base must BE the merge base of the default branch and the
// branch's head, so a branch that edits the registry never governs its own
// trust set (AGENTS.md's merge-base rule).
function governingRegistryRevision(repoRoot, base, branch) {
  let ref
  try {
    ref = git(['symbolic-ref', 'refs/remotes/origin/HEAD'], repoRoot)
  } catch {
    throw new Refusal('could not resolve the default branch (refs/remotes/origin/HEAD is unset)')
  }
  let tip
  try {
    tip = git(['rev-parse', '--verify', '--quiet', `refs/heads/${branch}^{commit}`], repoRoot)
  } catch {
    throw new Refusal(`--branch ${branch} names no local branch (refs/heads/${branch}); a solo run is reserved for an existing branch`)
  }
  const mergeBase = git(['merge-base', ref, tip], repoRoot)
  if (mergeBase !== base) throw new Refusal(`--base ${base} is not the merge base ${mergeBase} of ${ref} and ${branch}`)
  const revision = git(['log', '-1', '--format=%H', base, '--', 'agent-registry.json'], repoRoot)
  if (!/^[0-9a-f]{40}$/.test(revision)) throw new Refusal(`the merge base ${base} carries no agent-registry.json revision`)
  return revision
}

// refuseGrafts — every proof here (merge bases, ancestry, diffs) reads the
// commit graph; replace refs are disabled per call, but no flag disables an
// info/grafts file, so its presence is a refusal before any of them runs.
function refuseGrafts(repoRoot = process.cwd(), execute) {
  const grafts = git(['rev-parse', '--path-format=absolute', '--git-path', 'info/grafts'], repoRoot, execute)
  if (existsSync(grafts)) throw new Refusal(`${grafts} exists; a grafted history cannot prove a reviewed head or a fix, refusing`)
}

// trustedAt — the actor ids agent-registry.json trusts at `revision`.
function trustedAt(repoRoot, revision) {
  let registry
  try {
    registry = JSON.parse(git(['show', `${revision}:agent-registry.json`], repoRoot))
  } catch {
    throw new Refusal(`could not read agent-registry.json at registry revision ${revision}`)
  }
  const ids = registry?.trusted_orchestrator_actor_ids
  if (!Array.isArray(ids)) throw new Refusal(`agent-registry.json at ${revision} declares no trusted_orchestrator_actor_ids`)
  return ids
}

function soloInit(args) {
  const { common, root } = stateRoot()
  const session = requireId('session', args.session)
  const runId = requireId('run-id', args['run-id'])
  const issue = Number(args.issue)
  if (!Number.isSafeInteger(issue) || issue < 1) throw new UsageError('--issue must be a positive integer')
  if (!new RegExp(`^run-${issue}-[A-Za-z0-9._-]+$`).test(runId)) {
    throw new UsageError(`--run-id must be the canonical run-${issue}-<name> identity for issue ${issue}`)
  }
  for (const flag of ['title', 'url', 'branch', 'policy', 'strategy-source']) {
    if (typeof args[flag] !== 'string' || args[flag].trim() === '') throw new UsageError(`--${flag} is required`)
  }
  const actor = Number(args['actor-id'])
  if (!/^[1-9][0-9]*$/.test(args['actor-id'] ?? '') || !Number.isSafeInteger(actor)) {
    throw new UsageError('--actor-id must be the posting GitHub account id (gh api user --jq .id)')
  }
  const branch = args.branch
  if (!/^[0-9a-f]{40}$/.test(args.base ?? '')) throw new UsageError('--base must be a 40-hex SHA')
  if (args['registry-revision'] !== undefined && !/^[0-9a-f]{40}$/.test(args['registry-revision'])) {
    throw new UsageError('--registry-revision must be a 40-hex SHA')
  }
  const at = resolveAt(args.at)
  const repoRoot = git(['rev-parse', '--show-toplevel'])
  refuseGrafts(repoRoot)
  const policy = readJson(args.policy, '--policy')
  const plannedPolicy = planPolicy(policy, { strategySource: args['strategy-source'], operatorPins: args['operator-pin'] ?? [] })
  const selection = finderSelection(policy)
  const slate = soloSlate(runId)
  const runDir = join(root, 'runs', runId)

  const revision = governingRegistryRevision(repoRoot, args.base, branch)
  if (args['registry-revision'] !== undefined && args['registry-revision'] !== revision) {
    throw new Refusal(`--registry-revision ${args['registry-revision']} differs from the merge base's governing revision ${revision}`)
  }
  if (!trustedAt(repoRoot, revision).includes(actor)) {
    throw new Refusal(`actor ${actor} is not in agent-registry.json's trusted_orchestrator_actor_ids at ${revision}; its evidence markers would not authenticate, so no solo run is reserved`)
  }
  // A pre-acquired slate lock creates the state root. Diagnose a missing
  // reservation without creating the root just to take the plan mutex.
  if (!existsSync(root)) checkSlateLock({ root, slate, session, ownerToken: args['owner-token'], issues: [issue] })
  const planDirectory = join(root, 'slates', slate)
  const planFile = join(planDirectory, 'plan.json')
  const created = mkdirSync(planDirectory, { recursive: true })
  try {
    return withMutex(planFile, () => initializeSoloRun({
      common, root, session, runId, issue, branch, at, repoRoot, policy, plannedPolicy, selection, slate, runDir, revision, planFile,
    }, args))
  } catch (error) {
    if (created !== undefined) {
      for (let directory = planDirectory; directory !== dirname(created); directory = dirname(directory)) {
        try { rmdirSync(directory) } catch { break }
      }
    }
    throw error
  }
}

function initializeSoloRun({
  common, root, session, runId, issue, branch, at, repoRoot, policy, plannedPolicy, selection, slate, runDir, revision, planFile,
}, args) {
  // An ended run is never re-armed: its record is final.
  const existing = join(runDir, 'run.json')
  if (existsSync(existing)) {
    const { outcome } = readJson(existing, 'run record')
    if (outcome !== null) throw new Refusal(`run ${runId} has ended (outcome ${outcome}); reserve a fresh run id`)
  }
  const activationPredecessor = checkActivationAllowed(repoRoot, branch, runId)
  const active = activePointerPath(root, branch)
  const current = activationPredecessor.run_id === null ? null : activationPredecessor
  if (current !== null && current.run_id !== runId) {
    const other = join(root, 'runs', current.run_id, 'run.json')
    const ended = existsSync(other) && readJson(other, 'active run record').outcome !== null
    if (!ended) {
      throw new Refusal(`branch ${branch} already has live active run ${current.run_id} (generation ${current.generation}); a solo run never supersedes a run that has not ended`)
    }
  }
  const binding = join(runDir, 'branch.json')
  const bindingExisted = existsSync(binding)
  if (bindingExisted && readJson(binding, 'run branch binding').branch !== branch) {
    throw new Refusal(`run ${runId} is already bound to branch ${readJson(binding, 'run branch binding').branch}, not ${branch}`)
  }
  // Writes. Each records how to undo itself, so a later failure leaves
  // nothing this call created behind (a re-arm adopts what already existed).
  const undo = []
  try {
    withMutex(join(root, 'dispatch'), () => {
      assertRunIdsAvailable(root, slate, new Set([runId]))
      acquireSlateLock({ root, slate, session, ownerToken: args['owner-token'], issues: [issue] })
      if (existsSync(planFile)) {
        const plan = currentPlan(root, slate)
        if (!plan.lanes.some((lane) => lane.run_id === runId && lane.issue === issue && lane.branch === branch)) {
          throw new Refusal(`${planFile} exists but does not plan run ${runId} for issue ${issue} on ${branch}`)
        }
      } else {
        const reason = `solo run reserved by interactive session ${session} (inline confidence stages, harmon-devkit#1183)`
        const content = {
          seq: 0,
          at,
          reason,
          plan: {
            base_sha: args.base,
            policy: plannedPolicy,
            dispatcher: { kind: 'interactive', parallel_cap: plannedPolicy.breadth.max_parallel_agents, foreman_max_parallel: null },
            issues: [{ number: issue, title: args.title, url: args.url, verdict: 'valid', candidate_files: ['**'], blocked_by: [] }],
            overlaps: [],
            waves: [{ number: 1, issues: [issue] }],
            lanes: [{ lane: 'solo', issue, wave: 1, branch, run_id: runId, fence: ['**'], expansions: [] }],
          },
        }
        writeValidated('plan', planFile, {
          schema: 1,
          slate_id: slate,
          revisions: [{ ...content, prev_digest: 'genesis', digest: chainDigest(content, 'genesis') }],
        })
        undo.push(() => rmSync(planFile, { force: true }))
      }
      const ownerFile = join(runDir, 'owner-slate')
      const ownerExisted = existsSync(ownerFile)
      bindRunToSlate(root, slate, runId)
      if (!ownerExisted) undo.push(() => rmSync(ownerFile, { force: true }))
    })

    // policy.json is the projection itself; the one field the renderer needs
    // and a default resolution leaves unset is the rigor source it discloses.
    const projection = kickoffPolicyProjection(policy, plannedPolicy)
    const policyFile = join(runDir, 'policy.json')
    if (publishExclusive(policyFile, `${JSON.stringify(projection, null, 2)}\n`, 'policy projection')) {
      undo.push(() => rmSync(policyFile, { force: true }))
    }
    const canonical = join(runDir, 'run.json')
    withMutex(canonical, () => {
      if (existsSync(canonical)) {
        const record = readJson(canonical, 'run record')
        if (record.run_id !== runId) throw new Refusal(`${canonical} records run_id ${JSON.stringify(record.run_id)}, not ${runId}`)
        if (record.outcome !== null) throw new Refusal(`run ${runId} has ended (outcome ${record.outcome}); reserve a fresh run id`)
        validateFile('run', canonical, `existing ${canonical}`)
        return
      }
      writeValidated('run', canonical, {
        schema: 2,
        run_id: runId,
        initiated_by: 'human',
        started_at: at,
        stage_transitions: [
          {
            stage: 'kickoff',
            entered_at: at,
            exit: `resolved: rigor ${plannedPolicy.rigor} (${plannedPolicy.rigor_source}), strategy ${plannedPolicy.strategy} (${plannedPolicy.strategy_source}); solo run for session ${session}`,
          },
        ],
        receipts: [],
        // The resolved per-run finder selection, persisted where the exit
        // engine restores it from (#810), so an added finder's slot counts.
        ...(selection.length > 0 ? { finder_selection: selection } : {}),
        interventions: [],
        outcome: null,
        pr: null,
        evidence_comments: [],
        evidence_registrations: [],
        pr_bindings: [],
        outcome_transitions: [],
        settlements: [],
        promotion: null,
      })
      undo.push(() => rmSync(canonical, { force: true }))
    })

    let generation = current?.generation ?? 0
    if (current?.run_id !== runId) {
      undo.push(() => {
        if (!bindingExisted) rmSync(binding, { force: true })
      })
      try {
        generation = Number(
          execFileSync('bash', [monitorPath(), 'activate', '--active-state', active, '--run-id', runId, '--branch', branch,
            '--expected-predecessor', current?.run_id ?? 'absent', '--expected-generation', String(generation),
            '--registry-revision', revision, '--writer', 'feature-owner',
            '--repo-root', repoRoot], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }).trim(),
        )
      } catch (error) {
        throw new Refusal(`activation refused: ${`${error.stderr || ''}`.trim() || `exit ${error.status}`}`)
      }
    }
    return JSON.stringify({
      run_id: runId,
      slate_id: slate,
      session,
      branch,
      generation,
      active_state_path: active,
      record_directory: runDir,
      policy_projection: join(runDir, 'policy.json'),
      common_dir: common,
    })
  } catch (error) {
    for (const step of undo.reverse()) {
      try {
        step()
      } catch {
        // best effort: the refusal below names the original cause
      }
    }
    if (undo.length > 0) {
      try {
        rmdirSync(runDir)
      } catch {
        // not empty, or never created
      }
    }
    throw error
  }
}

function runValidatorWith(argv) {
  try {
    execFileSync(process.execPath, [VALIDATOR, ...argv], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] })
    return null
  } catch (error) {
    return `${error.stderr || ''}${error.stdout || ''}`.trim() || `validator exited ${error.status}`
  }
}

function withJsonTemp(runDir, value, fn) {
  const file = join(runDir, `.context.${process.pid}.${randomBytes(4).toString('hex')}.json`)
  writeFileSync(file, JSON.stringify(value))
  try {
    return fn(file)
  } finally {
    unlinkSync(file)
  }
}

function withBytesTemp(runDir, bytes, fn) {
  const file = join(runDir, `.input.${process.pid}.${randomBytes(4).toString('hex')}.json`)
  writeFileSync(file, bytes)
  try {
    return fn(file)
  } finally {
    unlinkSync(file)
  }
}

function passReceipts(record) {
  return (record.receipts ?? []).filter((receipt) => receipt.kind === 'pass')
}

function receiptedPassNames(record) {
  return passReceipts(record).map((receipt) => receipt.file)
}

// The envelope runners check the same round admission evidence as receipt.
export { adjudicatedRounds, resolvedSlots, stageInvocations }

export function receiptDigest(bytes) {
  return 'sha256:' + createHash('sha256').update(bytes).digest('hex')
}

// Parse or snapshot exactly the bytes checked against the receipt. Older
// receipts without a digest still name their canonical pass.
function receiptedPassBytes(runDir, { file, digest }) {
  if (!SAFE_ID.test(file)) throw new Refusal(`invalid pass receipt name: ${file}`)
  const source = join(runDir, 'passes', `${file}.json`)
  let bytes
  try {
    bytes = readFileSync(source)
  } catch {
    throw new Refusal(`receipted pass not found: ${source}`)
  }
  if (digest !== undefined && digest !== receiptDigest(bytes)) throw new Refusal(`pass digest mismatch for ${file}`)
  return bytes
}

function receiptedPayload(runDir, receipt) {
  const bytes = receiptedPassBytes(runDir, receipt)
  try {
    return JSON.parse(bytes.toString('utf8')).payload
  } catch {
    throw new Refusal(`receipted pass is not valid JSON: ${receipt.file}`)
  }
}

// Freeze only this round. Coverage and the adjudication validator must see
// the same bytes that matched the receipt, even if a canonical file changes.
function withRoundPasses(record, runDir, name, validate) {
  const receipts = passReceipts(record).filter(r => r.file.startsWith(`${name}-`))
  if (!receipts.length) throw new Refusal(`round ${name} has no receipted pass to adjudicate`)
  const scratch = mkdtempSync(join(tmpdir(), 'adjudicate-'))
  try {
    const passes = receipts.map(receipt => {
      const bytes = receiptedPassBytes(runDir, receipt)
      const snapshot = join(scratch, `${receipt.file}.json`)
      publishExclusive(snapshot, bytes, 'pass')
      return snapshot
    })
    return validate(passes)
  } finally {
    rmSync(scratch, { recursive: true, force: true })
  }
}

function adjudicatedRounds(runDir, stage) {
  const directory = join(runDir, 'adjudications')
  if (!existsSync(directory)) return []
  return readdirSync(directory)
    .map((name) => new RegExp(`^${stage}-r([1-9][0-9]*)\\.json$`).exec(name))
    .filter(Boolean)
    .map((match) => Number(match[1]))
}

function resolveBoundClone(binding, target, conductorRoot, execute) {
  if (target === undefined) {
    if (binding.repo !== undefined || binding.repo_root !== undefined) throw new Refusal('foreign clone binding has no matching planned repository')
    return realpathSync(conductorRoot)
  }
  if (binding.repo !== target || typeof binding.repo_root !== 'string') throw new Refusal('foreign lane needs its provisioned repository binding')
  if (!existsSync(binding.repo_root)) throw new Refusal(`foreign lane clone does not exist: ${binding.repo_root}`)
  const repoRoot = realpathSync(binding.repo_root)
  if (git(['rev-parse', '--show-toplevel'], repoRoot, execute) !== repoRoot || originRepository(repoRoot, execute) !== target) {
    throw new Refusal('run clone origin does not match the planned lane repository')
  }
  refuseGrafts(repoRoot, execute)
  return repoRoot
}

function readRegularJson(file, label) {
  try {
    if (!lstatSync(file).isFile()) throw new Refusal(`${label} is not a regular file: ${file}`)
  } catch (error) {
    if (error instanceof Refusal) throw error
    if (error.code === 'ENOENT') throw new Refusal(`${label} not found: ${file}`)
    throw new Refusal(`cannot inspect ${label}: ${file}`)
  }
  return readJson(file, label)
}

function readRegularRunOwner(root, runId) {
  const ownerFile = join(root, 'runs', runId, 'owner-slate')
  try {
    if (!lstatSync(ownerFile).isFile()) {
      throw new Refusal(`owner record ${ownerFile} is not a regular file; inspect it before writing this run`)
    }
  } catch (error) {
    if (error instanceof Refusal) throw error
    if (error.code === 'ENOENT') return null
    throw new Refusal(`cannot inspect owner record ${ownerFile}`)
  }
  return readRunOwner(root, runId)
}

function parseIssueUrl(url) {
  if (typeof url !== 'string') return null
  const match = /^https?:\/\/[^/\s]+\/([A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+)\/issues\/([1-9][0-9]*)\/?$/i.exec(url)
  if (!match) return null
  const issue = Number(match[2])
  if (!Number.isSafeInteger(issue)) return null
  return { repo: repository(match[1]), issue }
}

// Run state stays in the conductor. Provisioning records the independently
// verified clone for a foreign lane; never discover a branch by caller cwd.
export function runRepository(runDir, conductorRoot = process.cwd(), execute) {
  const root = resolve(runDir, '../..')
  if (stateRoot(conductorRoot, execute).root !== root) throw new Refusal('run record is not in the conductor repository')
  const binding = readJson(join(runDir, 'branch.json'), 'run branch binding')
  const owner = join(runDir, 'owner-slate')
  let target
  if (existsSync(owner)) {
    const slate = requireId('slate', readFileSync(owner, 'utf8').trim())
    const document = readValidatedPlan(root, slate, execute)
    const runId = readJson(join(runDir, 'run.json'), 'run record').run_id
    // Handoff retires the live lane, not the open run's repository binding.
    const assignment = document?.revisions.slice().reverse().map(({ plan }) => ({
      plan, lane: [...plan.lanes, ...(plan.retained_lanes ?? []).map((entry) => entry.lane)].find((entry) => entry.run_id === runId),
    })).find(({ lane }) => lane !== undefined)
    if (assignment) {
      const { plan, lane } = assignment
      const repo = itemRepository(plan, lane)
      const conductor = plan.repo === undefined ? undefined : repository(plan.repo)
      if (repo !== undefined && repo !== conductor) {
        if (lane.branch !== binding.branch) throw new Refusal('run branch differs from its planned lane')
        target = repo
      }
    }
  }
  return resolveBoundClone(binding, target, conductorRoot, execute)
}

// resolveEvidenceDestination — authoritative destination binding for issue
// evidence publication and handoff (harmon-devkit#1405). Canonical
// `run-<issue>-<name>` IDs preserve solo compatibility when no plan exists,
// but never silently fall back when an owning validated plan conflicts.
// Noncanonical run IDs require a real owner-slate and latest validated plan
// with exactly one matching current or retained lane, cross-checking
// repository, issue, branch, and run without scanning stale revisions.
export function resolveEvidenceDestination({
  runDir,
  conductorRoot = process.cwd(),
  runId,
  branch,
  repo,
  issue,
  slate,
  execute,
} = {}) {
  const id = requireId('run-id', runId)
  if (typeof runDir !== 'string' || runDir.length === 0) {
    throw new Refusal('run directory is required to resolve evidence destination')
  }
  if (typeof branch !== 'string' || branch.length === 0) {
    throw new Refusal('branch is required to resolve evidence destination')
  }
  const requestedRepo = repository(repo)
  let requestedIssue
  if (issue !== undefined) {
    const rawIssue = typeof issue === 'number' ? String(issue) : issue
    if (typeof rawIssue !== 'string' || !/^[1-9][0-9]*$/.test(rawIssue) || !Number.isSafeInteger(Number(rawIssue))) {
      throw new Refusal(`invalid destination issue ${JSON.stringify(issue)}`)
    }
    requestedIssue = Number(rawIssue)
  }
  if (slate !== undefined) requireId('slate', slate)

  const { root } = stateRoot(conductorRoot, execute)
  const expectedRunDir = join(root, 'runs', id)
  if (!existsSync(runDir) || !existsSync(expectedRunDir) || realpathSync(runDir) !== realpathSync(expectedRunDir)) {
    throw new Refusal(`run directory is not canonical for run ${id}: ${runDir}`)
  }

  const runPath = join(runDir, 'run.json')
  const record = readRegularJson(runPath, 'run record')
  if (record.run_id !== id) {
    throw new Refusal(`run record ${runPath} records run_id ${JSON.stringify(record.run_id)}, not ${id}`)
  }

  const bindingFile = join(runDir, 'branch.json')
  const binding = readRegularJson(bindingFile, 'run branch binding')
  if (binding?.version !== 1 || binding.run_id !== id || typeof binding.branch !== 'string' || binding.branch.length === 0) {
    throw new Refusal(`run branch binding is malformed for ${id}: ${bindingFile}`)
  }
  if (binding.branch !== branch) {
    throw new Refusal(`branch ${branch} does not match run branch binding ${binding.branch}`)
  }

  const canonicalMatch = /^run-([1-9][0-9]*)-/.exec(id)
  if (canonicalMatch && !Number.isSafeInteger(Number(canonicalMatch[1]))) {
    throw new Refusal(`canonical run identity ${id} carries an out-of-range issue number`)
  }
  const canonicalIssue = canonicalMatch ? Number(canonicalMatch[1]) : null
  if (canonicalIssue !== null && requestedIssue !== undefined && requestedIssue !== canonicalIssue) {
    throw new Refusal(`issue does not match canonical run identity (${id} expects issue ${canonicalIssue}, got ${requestedIssue})`)
  }

  const owner = readRegularRunOwner(root, id)
  if (slate !== undefined && owner !== null && owner !== slate) {
    throw new Refusal(`run ${id} is owned by slate ${owner}, not ${slate}`)
  }

  const plan = owner === null ? null : currentPlan(root, owner, execute)
  let matchedLane = null
  if (plan !== null) {
    const allLanes = [
      ...plan.lanes,
      ...(plan.retained_lanes ?? []).map((entry) => entry?.lane),
    ]
    const matches = allLanes.filter((entry) => entry?.run_id === id)
    if (matches.length > 1) {
      throw new Refusal(`run ${id} matches multiple lanes in latest validated plan for slate ${owner}`)
    }
    if (matches.length === 1) matchedLane = matches[0]
  }

  if (canonicalIssue === null) {
    if (owner === null) {
      throw new Refusal(`noncanonical run ${id} has no owner-slate record; cannot resolve evidence destination`)
    }
    if (plan === null) {
      throw new Refusal(`noncanonical run ${id} has no validated plan for owning slate ${owner}`)
    }
    if (matchedLane === null) {
      throw new Refusal(`noncanonical run ${id} has no matching current or retained lane in latest validated plan for slate ${owner}`)
    }
  }

  if (matchedLane !== null) {
    if (!Number.isSafeInteger(matchedLane.issue) || matchedLane.issue < 1) {
      throw new Refusal(`planned lane for run ${id} has invalid issue ${JSON.stringify(matchedLane.issue)}`)
    }
    if (typeof matchedLane.branch !== 'string' || matchedLane.branch !== binding.branch) {
      throw new Refusal(`planned lane branch ${JSON.stringify(matchedLane.branch)} conflicts with run branch binding ${JSON.stringify(binding.branch)}`)
    }
    if (canonicalIssue !== null && matchedLane.issue !== canonicalIssue) {
      throw new Refusal(`canonical run identity ${id} (issue ${canonicalIssue}) conflicts with planned lane issue ${matchedLane.issue}`)
    }
    if (requestedIssue !== undefined && matchedLane.issue !== requestedIssue) {
      throw new Refusal(`issue does not match planned lane binding (${id} expects issue ${matchedLane.issue}, got ${requestedIssue})`)
    }

    const plannedRepo = itemRepository(plan, matchedLane)
    const conductorPlanRepo = plan.repo === undefined ? undefined : repository(plan.repo)
    const foreignTarget = plannedRepo !== undefined && plannedRepo !== conductorPlanRepo ? plannedRepo : undefined
    const laneRoot = resolveBoundClone(binding, foreignTarget, conductorRoot, execute)
    const originRepo = originRepository(laneRoot, execute)
    if (plannedRepo !== undefined && plannedRepo !== originRepo) {
      throw new Refusal(`repository does not match planned lane repository (${plannedRepo} vs origin ${originRepo})`)
    }
    const boundRepo = plannedRepo ?? originRepo
    if (requestedRepo !== boundRepo) {
      throw new Refusal(`repository does not match bound run repository (${boundRepo}, got ${requestedRepo})`)
    }

    const issueMatches = plan.issues.filter((entry) => entry.number === matchedLane.issue && itemRepository(plan, entry) === plannedRepo)
    if (issueMatches.length !== 1) {
      throw new Refusal(`planned lane for run ${id} has no unique matching issue entry in latest validated plan`)
    }
    const parsedUrl = parseIssueUrl(issueMatches[0].url)
    if (parsedUrl !== null && (parsedUrl.repo !== boundRepo || parsedUrl.issue !== matchedLane.issue)) {
      throw new Refusal(`planned issue URL ${issueMatches[0].url} conflicts with bound destination ${boundRepo}#${matchedLane.issue}`)
    }

    return {
      repo: boundRepo,
      issue: matchedLane.issue,
      branch: binding.branch,
      laneRoot,
      owner,
      source: canonicalIssue !== null ? 'canonical+plan' : 'plan',
    }
  }

  // Canonical run without a current/retained lane in a validated plan (solo or legacy fixture).
  const laneRoot = runRepository(runDir, conductorRoot, execute)
  const boundRepo = originRepository(laneRoot, execute)
  if (requestedRepo !== boundRepo) {
    throw new Refusal(`repository does not match bound run repository (${boundRepo}, got ${requestedRepo})`)
  }
  return {
    repo: boundRepo,
    issue: canonicalIssue,
    branch: binding.branch,
    laneRoot,
    owner,
    source: 'canonical',
  }
}

// Shared refs resolve the lane head even when the lane worktree is elsewhere.
// A new P2 `file` adjudication names its follow-up issue (harmon-devkit#2432):
// the refusal message, or null. adjudicate and record-pass.sh's preflight
// share it; both skip a byte-identical replay of an already-published round.
export function unreferencedP2Filing(document) {
  const unreferenced = (Array.isArray(document?.adjudications) ? document.adjudications : []).filter(
    (entry) => entry?.disposition === 'file' && entry.adjudicated_priority === 'P2' && entry.reference?.type !== 'issue_number',
  )
  if (unreferenced.length === 0) return null
  return `a P2 adjudicated file must name its follow-up issue (reference type issue_number): ${unreferenced.map((entry) => entry.finding_id).join(', ')}`
}

export function branchHead(runDir, conductorRoot = process.cwd(), execute) {
  const binding = join(runDir, 'branch.json')
  if (!existsSync(binding)) throw new Refusal(`${binding} is missing; the run is bound to no branch`)
  const { branch } = readJson(binding, 'run branch binding')
  const repoRoot = runRepository(runDir, conductorRoot, execute)
  try {
    return { branch, repoRoot, head: git(['rev-parse', '--verify', '--quiet', `refs/heads/${branch}^{commit}`], repoRoot, execute) }
  } catch (error) {
    if (error.code === 'ETIMEDOUT') throw error
    throw new Refusal(`branch ${branch} does not resolve to a commit in its bound clone`)
  }
}

// resolvedSlots — the stage's finder slots: the run's policy projection's
// configured finders plus any the run's finder_selection added.
function resolvedSlots(record, runDir, stage, policy = readJson(join(runDir, 'policy.json'), 'run policy projection')) {
  if (policy.policy_schema_version === 3 && CONFIDENCE_STAGES.has(stage)) {
    try {
      return new Set(confidenceFinderPlan(policy, stage).finders)
    } catch (error) {
      throw new Refusal(error.message)
    }
  }
  const selected = (record.finder_selection ?? []).filter((entry) => entry.stage === stage).flatMap((entry) => entry.effective ?? [])
  return new Set([...(policy?.stages?.[stage]?.finders ?? []), ...selected])
}

// Check the same producer before disclosing history and before recording a
// pass. Only the writer reports the detailed reason, which can quote input.
export function producerRefusal(resolution, slots, { stage, slot, finder, producer }) {
  const role = stage === 'challenge' ? 'challenger' : 'reviewer'
  // A producer may report the bottom rung in either spelling (`micro`, or its
  // deprecated alias `local`); rank it in the spelling the run's ladder declares.
  const order = Array.isArray(resolution?.tier_order) ? resolution.tier_order : null
  const resolvedTier = resolution?.roles?.[role]?.tier
  // An agent finder (harmon-devkit#2298) is admitted, at every tier, only as the
  // producer this run's own policy resolved for it: harness, model and tier, in
  // its own slot as a primary or in a primary's as a fallback.
  const own = [resolution?.finder_models?.[stage]].flat().find((entry) => entry?.finder === finder)
  if (own?.kind === 'agent') {
    const { harness, model, tier } = producer ?? {}
    const primaries = resolution.policy_schema_version === 3 ? [...slots] : resolution.stages?.[stage]?.finders
    const ownSlot = own.slot === 'primary' ? slot === own.finder : own.slot === 'fallback' && primaries?.includes(slot)
    if (!ownSlot || order === null || own.model === null || harness !== own.harness || model !== own.cli_model || canonicalTier(tier, order) !== canonicalTier(own.tier, order)) {
      return `${harness}, ${model} at tier ${tier} in slot ${slot} is not the producer this run's policy resolved for agent finder ${own.finder}`
    }
  } else if (order !== null && typeof resolvedTier === 'string' && order.includes(resolvedTier)) {
    // A CLI can substitute a different model. When it runs the resolved
    // model, both the reported tier and the model's tier must meet the floor.
    const tiers = [producer?.tier]
    if (own?.kind === 'cli' && own.harness === producer?.harness && typeof own.tier === 'string' &&
        (own.cli_model === producer?.model || own.model === producer?.model)) {
      tiers.push(own.tier)
    }
    for (const tier of tiers) {
      if (order.indexOf(canonicalTier(tier, order)) < order.indexOf(resolvedTier)) {
        return `its producer tier ${JSON.stringify(tier)} is below the run's resolved ${role} tier ${resolvedTier}`
      }
    }
  }
  return null
}

// admitPass — the receipt invariant: a pass is evidence only when it is a
// completed pass for a configured slot of the active stage, for that stage's
// next unadjudicated round, of the branch head under review — the same head
// every pass already receipted for that round reviewed — produced inside the
// stage's span. Anything else would take a slot the exit engine never counts
// (and an immutable slot cannot be retried) or wedge the run.
function admitPass(record, envelope, runDir) {
  const { stage, round, reviewed_head: reviewed } = envelope.payload ?? {}
  const slot = envelope.payload?.slot ?? envelope.payload?.finder
  const refuse = (reason) => {
    throw new Refusal(`pass ${stage}-r${round}-${slot} is not admissible: ${reason}`)
  }
  if (envelope.role !== 'challenger' && envelope.role !== 'reviewer') refuse('it is not a challenger or reviewer result envelope')
  if (!CONFIDENCE_STAGES.has(stage) || !Number.isSafeInteger(round) || round < 1 || typeof slot !== 'string') {
    refuse('it names no confidence stage, positive round and slot')
  }
  if (envelope.status !== 'completed') refuse(`its status is ${JSON.stringify(envelope.status)}, not "completed"`)
  const role = stage === 'challenge' ? 'challenger' : 'reviewer'
  if (envelope.role !== role) refuse(`stage ${stage} is filled only by a ${role} envelope, not ${envelope.role}`)
  const resolution = readJson(join(runDir, 'policy.json'), 'run policy projection')
  const slots = resolvedSlots(record, runDir, stage, resolution)
  const reason = producerRefusal(resolution, slots, { stage, slot, finder: envelope.payload.finder, producer: envelope.producer })
  if (reason) refuse(reason)
  const active = record.stage_transitions.at(-1)
  if (active.stage !== stage) refuse(`the run's active stage is ${active.stage}`)
  if (!slots.has(slot)) refuse(`slot ${slot} is not a configured ${stage} finder (${[...slots].join(', ') || 'none'})`)
  // The shape the exit engine counts. Whether a substitute is a configured
  // fallback depends on the governing policy, which record-pass.sh checks.
  const { finder, substitutes_for: substituted } = envelope.payload
  if (substituted ? substituted !== slot || finder === slot : finder !== slot) {
    refuse(`finder ${finder}${substituted ? ` substituting for ${substituted}` : ''} does not fill slot ${slot}; only the slot's own finder does, or another one that names the slot in substitutes_for`)
  }
  const { next, exhausted } = nextConfidenceRound(record, stage, adjudicatedRounds(runDir, stage), [...slots])
  if (next !== null && round !== next) refuse(`the next unadjudicated ${stage} round is ${next}`)
  const failures = (record.slot_failures ?? []).filter((f) => f.stage === stage && f.round === round)
  const failedSlot = failures.some((f) => f.slot === slot)
  // A terminal round takes precedence over its individual slot failures.
  // Only a late receipt for a disclosed shortfall gets the slot refusal.
  if (next === null && !(round === exhausted && failedSlot && awaitsShortfallAdjudication(record, resolution, stage, round))) {
    refuse(exhaustedRefusal(stage, exhausted))
  }
  if (failedSlot) refuse('the slot is already recorded as failed')
  if (failures.some((f) => f.head && f.head !== reviewed)) refuse('a slot failure names a different head')
  // A round's head is fixed from its first receipt to its adjudication; a
  // round whose head moved is invalidated and re-run, never mixed
  // (harmon-devkit#1445 owns that invalidation).
  const others = passReceipts(record)
    .filter(({ file }) => file.startsWith(`${stage}-r${round}-`))
    .map((receipt) => receiptedPayload(runDir, receipt))
  const fixed = others.map((payload) => payload?.reviewed_head).find((value) => value !== reviewed)
  if (fixed !== undefined) refuse(`${stage} round ${round} is fixed at head ${fixed} by its receipted passes; a moved round is invalidated and re-run (harmon-devkit#1445), never mixed`)
  // The exit engine counts one finder for one slot of a round.
  if (others.some((payload) => payload?.finder === finder)) refuse(`finder ${finder} already fills another slot of ${stage} round ${round}`)
  const { branch, head } = branchHead(runDir)
  if (envelope.head !== head || reviewed !== head) refuse(`it reviewed ${reviewed}, not ${branch}'s head ${head}`)
  if (typeof envelope.produced_at !== 'string' || !TIMESTAMP.test(envelope.produced_at) ||
      isBefore(envelope.produced_at, active.entered_at) || Date.now() < Date.parse(envelope.produced_at)) {
    refuse(`produced_at ${JSON.stringify(envelope.produced_at)} is outside the stage's span (${active.entered_at} to now)`)
  }
  return `${stage}-r${round}-${slot}`
}

// Check each finder's history independently, counting the Codex mirror once.
export function assertFinderOrdinals(record, envelope, runDir) {
  const cycles = [...(envelope.payload?.finder_cycles ?? [])]
  if (envelope.payload?.codex_cycle && !cycles.some((cycle) => cycle.finder === 'codex-cloud')) {
    cycles.push({ finder: 'codex-cloud', ...envelope.payload.codex_cycle })
  }
  if (cycles.length === 0) return
  const history = terminalReviewHistory(record, runDir)
  const spent = settledCycleHistory(record, runDir)
  for (const cycle of cycles) {
    const previous = history.flatMap((item) => item.cycles
      .filter((entry) => entry.finder === cycle.finder).map((entry) => entry.cycle))
    // Older receipts may carry Codex solely in finder_cycles; the shared
    // history projection predates that representation.
    if (cycle.finder === 'codex-cloud') {
      for (const receipt of record.receipts ?? []) {
        if (receipt.kind !== 'pass' || !/^integration-r[1-9][0-9]*-integrator$/.test(receipt.file ?? '')) continue
        const pass = readJson(join(runDir, 'passes', `${receipt.file}.json`), 'integration pass')
        if (pass?.run?.run_id !== record.run_id || pass.role !== 'integrator' || pass.status !== 'completed') continue
        for (const item of pass.payload?.finder_cycles ?? []) {
          if (item.finder === 'codex-cloud') previous.push(item.cycle)
        }
      }
    }
    const ordinal = Math.max(0, ...previous)
    if (cycle.cycle !== ordinal && cycle.cycle !== ordinal + 1 &&
        !hasSettledCycleGap(spent, cycle.finder, ordinal, cycle.cycle, envelope.payload?.settled_at)) {
      const prefix = cycle.finder === 'codex-cloud' ? '' : `${cycle.finder} `
      throw new Refusal(`integration-history-incomplete: ${prefix}cycle ${cycle.cycle} follows receipted cycle ${ordinal}; capture and receipt each terminal integrator pass before moving its head. Restore original authenticated evidence through the owner recovery procedure; never fabricate a historical pass or renumber counters.`)
    }
  }
}

// admitIntegratorPass — integration has one durable coordinator result per
// pass, rather than one finder slot per confidence round.  Keep it on the
// same immutable receipt path as confidence evidence: it must describe the
// active integration stage, the next unadjudicated integration round, and
// the branch head at the instant the result was captured.  The literal slot
// name is intentional: it is the stable producer coordinate used by the
// integration exit reader and by evidence publication, not a caller choice.
function admitIntegratorPass(record, envelope, runDir, args, { adoptOrphan = false } = {}) {
  const stage = 'integration'
  const round = envelope.payload?.integration_round
  const slot = 'integrator'
  const refuse = (reason) => {
    throw new Refusal(`pass ${stage}-r${round}-${slot} is not admissible: ${reason}`)
  }
  if (envelope.role !== 'integrator') refuse(`it is a ${JSON.stringify(envelope.role)} result, not an integrator result`)
  if (!Number.isSafeInteger(round) || round < 1) refuse('it names no positive integration_round')
  if (envelope.status !== 'completed') refuse(`its status is ${JSON.stringify(envelope.status)}, not "completed"`)
  const observationErrors = integratorReceiptObservationErrors(envelope.payload)
  if (observationErrors.length) refuse(observationErrors.join('; '))
  const resolution = readJson(join(runDir, 'policy.json'), 'run policy projection')
  try {
    validateResolvedPolicy(resolution)
  } catch (error) {
    refuse(`the run's resolved policy is incomplete or invalid: ${error.message}`)
  }
  const order = Array.isArray(resolution?.tier_order) ? resolution.tier_order : null
  const resolvedTier = resolution?.roles?.integrator?.tier
  if (!(order.indexOf(canonicalTier(envelope.producer?.tier, order)) >= order.indexOf(resolvedTier))) {
    refuse(`its producer tier ${JSON.stringify(envelope.producer?.tier)} is below the run's resolved integrator tier ${resolvedTier}`)
  }
  const active = record.stage_transitions.at(-1)
  if (active.stage !== stage) refuse(`the run's active stage is ${active.stage}`)
  // Recovery is deliberately narrower than ordinary sequencing: only an
  // already-published byte-identical r1 beside its r1 adjudication can lack
  // the pass receipt after a crash. Every other admission predicate below
  // still applies, including current stage/head/tier/time and live auth.
  const next = adoptOrphan ? 1 : Math.max(0, ...adjudicatedRounds(runDir, stage)) + 1
  if (round !== next) refuse(`the next unadjudicated integration round is ${next}`)
  const { branch, head } = branchHead(runDir)
  if (envelope.head !== head) refuse(`it reviewed ${envelope.head}, not ${branch}'s head ${head}`)
  if (typeof envelope.produced_at !== 'string' || !TIMESTAMP.test(envelope.produced_at) ||
      isBefore(envelope.produced_at, active.entered_at) || Date.now() < Date.parse(envelope.produced_at)) {
    refuse(`produced_at ${JSON.stringify(envelope.produced_at)} is outside the stage's span (${active.entered_at} to now)`)
  }
  assertFinderOrdinals(record, envelope, runDir)
  const authErrors = authenticateIntegratorReceipt(envelope, {
    record,
    policy: resolution,
    stateFile: args['codex-state'],
    repoDir: args['codex-repo-dir'],
    recordDir: runDir
  })
  if (authErrors.length) refuse(authErrors.join('; '))
  return `${stage}-r${round}-${slot}`
}

// collectionState — what an integrator pass observed, without when it looked,
// which pass ordinal it was given, or which wakeup asked (harmon-devkit#1897).
// Everything else stays in: the head, each review cycle, the checks, the
// findings by their source, and the collection snapshot with its review-
// activity fingerprint. A difference anywhere therefore records a real pass.
function collectionState(envelope) {
  const { settled_at: _settledAt, integration_round: _round, findings, collection, ...observed } = envelope.payload
  const { trigger: _trigger, ...snapshot } = collection
  return canonicalJson({
    status: envelope.status,
    head: envelope.head,
    ...observed,
    findings: Array.isArray(findings) ? findings.map((finding) => ({ source: finding?.source_id, body: finding?.body })) : findings,
    collection: snapshot,
  })
}

// duplicateWakeup — the receipt owns de-duplication. A result that carries a
// collection record and observed exactly what the latest receipted integrator
// pass of this integration entry observed is a second wakeup over unchanged
// state, not a second pass: returns that retained pass's name. The caller asks
// only about a result it has already admitted. A result from a producer that
// records no collection is never a duplicate, and a pass receipted before the
// stage was re-entered is not compared.
function duplicateWakeup(record, envelope, runDir) {
  const active = record.stage_transitions.at(-1)
  if (active.stage !== 'integration' || !envelope.payload?.collection) return null
  const latest = receiptedPassNames(record).filter((file) => /^integration-r[1-9][0-9]*-integrator$/.test(file)).at(-1)
  if (latest === undefined) return null
  const retained = readJson(join(runDir, 'passes', `${latest}.json`), 'receipted pass')
  if (!retained.payload?.collection || isBefore(retained.produced_at, active.entered_at)) return null
  return collectionState(retained) === collectionState(envelope) ? latest : null
}

// ledgerEntries — the change ledger for one fix: how the commits between two
// reviewed heads changed each file (new-side added lines, old-side deleted
// lines, and the rename source), in the shape dev-flow-exit.mjs verifies
// provenance and fingerprints against.
// Paths come only from `--name-status -z` (raw bytes, NUL-separated, never
// quoted or prefixed), and each file's hunk headers from a diff limited to
// that pathspec, so no presentation header is ever parsed for a path.
export function ledgerEntries(round, from, to, repoRoot) {
  const diff = (args) => git([...LEDGER_DIFF, '-M', ...args], repoRoot, (file, argv, options) =>
    execFileSync(file, argv, { ...options, env: { ...options.env, ...ledgerDiffEnv(from) } }))
  const fields = diff(['--name-status', '-z', from, to]).split('\0').filter((field) => field !== '')
  const entries = []
  for (let index = 0; index < fields.length; ) {
    const status = fields[index]
    const renamed = /^[RC]/.test(status)
    const source = fields[index + 1]
    const path = renamed ? fields[index + 2] : source
    index += renamed ? 3 : 2
    // A deleted file has no new-side path; it can carry no later finding.
    if (status === 'D') continue
    const entry = { round, path, added_lines: [], deleted_lines: [], renamed_from: status.startsWith('R') ? source : null }
    const pathspec = (value) => `:(literal)${value}`
    const hunks = diff(['--unified=0', '--src-prefix=a/', '--dst-prefix=b/', from, to, '--',
      ...(renamed ? [pathspec(source)] : []), pathspec(path)])
    for (const line of hunks.split('\n').filter((text) => text.startsWith('@@ '))) {
      const hunk = /^@@ -([0-9]+)(?:,([0-9]+))? \+([0-9]+)(?:,([0-9]+))? @@/.exec(line)
      if (!hunk) throw new Refusal(`unparseable hunk header ${JSON.stringify(line)} between ${from} and ${to}`)
      const [oldStart, oldCount, newStart, newCount] = [hunk[1], hunk[2] ?? '1', hunk[3], hunk[4] ?? '1'].map(Number)
      for (let i = 0; i < oldCount; i += 1) entry.deleted_lines.push(oldStart + i)
      for (let i = 0; i < newCount; i += 1) entry.added_lines.push(newStart + i)
    }
    entries.push(entry)
  }
  return entries
}

const SIDE_EFFECTS = {
  'checker-cycle-receipt'(record, args, { runDir }) {
    const at = resolveAt(args.at)
    guardTimestamp(record, at)
    if (Date.parse(at) > Date.now()) throw new Refusal('checker receipt cannot be dated in the future')
    if (record.stage_transitions.at(-1)?.stage !== 'integration') throw new Refusal('checker receipt requires active integration')
    if (isBefore(at, record.stage_transitions.at(-1).entered_at)) throw new Refusal('checker receipt predates integration')
    if (receiptedPassNames(record).some((name) => /^integration-r/.test(name)) ||
        (existsSync(join(runDir, 'passes')) ? readdirSync(join(runDir, 'passes')) : []).some((name) => /^integration-r/.test(name)) ||
        (existsSync(join(runDir, 'adjudications')) ? readdirSync(join(runDir, 'adjudications')) : []).some((name) => /^integration-r/.test(name))) {
      throw new Refusal('checker receipt is available only before dispatched integration')
    }
    let existing
    try { existing = checkerCycleHistory(record, runDir) }
    catch (error) { throw new Refusal(`checker history is invalid: ${error.message}`) }
    const { head } = branchHead(runDir)
    let receipt
    try {
      receipt = authenticateCheckerCycle({ record,
        policy: readJson(join(runDir, 'policy.json'), 'resolved policy'),
        stateFile: args.state, repoDir: args['repo-dir'], recordDir: runDir,
        at: existing[0]?.captured_at ?? at })
    } catch (error) { throw new Refusal(`checker receipt authentication failed: ${error.message}`) }
    if (receipt.head !== head || branchHead(runDir).head !== head) throw new Refusal('checker receipt head moved; historical backfill is forbidden')
    const bytes = Buffer.from(`${JSON.stringify(receipt, null, 2)}\n`)
    const digest = createHash('sha256').update(bytes).digest('hex')
    if (existing.length) {
      if (record.checker_cycle_receipts[0].digest !== digest) throw new Refusal('checker receipt conflicts with immutable admitted evidence')
      return null
    }
    const directory = join(runDir, 'checker-cycles')
    mkdirSync(directory, { recursive: true })
    const file = join(directory, `${digest}.json`)
    if (existsSync(file)) {
      if (!readFileSync(file).equals(bytes)) throw new Refusal('checker receipt conflicts with retained bytes')
    } else writeFileSync(file, bytes, { flag: 'wx', mode: 0o600 })
    record.checker_cycle_receipts = [{ digest, at }]
    checkerCycleHistory(record, runDir)
    return { write: true, summary: 'authenticated checker-only cycle 1' }
  },
  // The owner records terminal unavailability after the retry and fallback
  // attempts. A pending finder or an invalid result is never a failed slot.
  'slot-failure'(record, args, { runDir }) {
    const { stage, head } = args
    const failed = listFlag(args, 'slot')
    const round = Number(args.round)
    if (!CONFIDENCE_STAGES.has(stage) || !Number.isSafeInteger(round) || round < 1 || !failed || !head) {
      throw new UsageError('slot-failure requires --stage challenge|review, --round, --slot and --head')
    }
    if (new Set(failed).size !== failed.length) throw new Refusal('duplicate slot in failure list')
    guardTimestamp(record, resolveAt(undefined))
    const failures = (record.slot_failures ?? []).filter((f) => f.stage === stage && f.round === round)
    if (failed.every((slot) => failures.some((f) => f.slot === slot && f.head === head && f.reason === 'finder_unavailable'))) return null
    if (record.stage_transitions.at(-1).stage !== stage || replayed(() => stageClosedBy(record, stage) || offRouteDirective(record, stage))) {
      throw new Refusal(`${stage} is not open for finder work`)
    }
    const slots = resolvedSlots(record, runDir, stage)
    const { next } = nextConfidenceRound(record, stage, adjudicatedRounds(runDir, stage), [...slots])
    const prefix = `${stage}-r${round}-`
    const passes = receiptedPassNames(record).filter((name) => name.startsWith(prefix))
    for (const slot of failed) {
      if (!slots.has(slot)) throw new Refusal(`slot ${slot} is not a configured ${stage} finder`)
      if (round !== next || failures.some((f) => f.slot === slot)) throw new Refusal('slot is not pending in the next unadjudicated round')
      if (passes.includes(prefix + slot)) throw new Refusal(`slot ${slot} already has a receipted pass`)
    }
    // Until a receipt fixes the head, a partial failure would pin a pending
    // round to a branch tip that can move before the first pass arrives.
    if (!passes.length && failed.length !== slots.size) {
      throw new Refusal('without a receipted pass, record all configured slots as unavailable together or wait for a pass')
    }
    if (branchHead(runDir).head !== head || failures.some((f) => f.head && f.head !== head) ||
        passes.some((name) => readJson(join(runDir, 'passes', `${name}.json`), 'receipted pass').head !== head)) {
      throw new Refusal('slot failure must name the current head shared by the round')
    }
    record.slot_failures ??= []
    for (const slot of failed) record.slot_failures.push({ stage, round, slot, head, reason: 'finder_unavailable' })
    return { write: true, summary: `finder unavailable for ${failed.map((slot) => prefix + slot).join(', ')}` }
  },
  receipt(record, args, { runDir, canonical: runPath }) {
    if (typeof args.pass !== 'string' || args.pass === '') throw new UsageError('--pass is required')
    guardTimestamp(record, resolveAt(undefined))
    let bytes
    try {
      bytes = readFileSync(args.pass)
    } catch {
      throw new Refusal(`pass not found: ${args.pass}`)
    }
    let envelope
    try {
      envelope = JSON.parse(bytes.toString('utf8'))
    } catch {
      throw new Refusal(`pass is not valid JSON: ${args.pass}`)
    }
    const integrator = envelope?.role === 'integrator'
    const slot = integrator ? 'integrator' : envelope?.payload?.slot ?? envelope?.payload?.finder
    const stage = integrator ? 'integration' : envelope?.payload?.stage
    const round = integrator ? envelope?.payload?.integration_round : envelope?.payload?.round
    const name = `${stage}-r${round}-${slot}`
    // The name becomes a path: validate it before any path is built.
    if (typeof slot !== 'string' || !SAFE_ID.test(slot) || !SAFE_ID.test(name)) {
      throw new Refusal(`pass ${JSON.stringify(name)} is not admissible: its stage, round and slot do not form a safe file name`)
    }
    const canonical = join(runDir, 'passes', `${name}.json`)
    const receipted = (record.receipts ?? []).find(r => r.kind === 'pass' && r.file === name)
    const digest = integrator ? undefined : receiptDigest(bytes)
    // A replay of a legacy receipt stays a no-op. Never attest old bytes
    // retroactively, or accept a replacement just because it is canonical.
    if (receipted && (receipted.digest === undefined || receipted.digest === digest) &&
        existsSync(canonical) && readFileSync(canonical).equals(bytes)) return null
    // No new evidence enters a stage a directive ended, or a cancelled run
    // (harmon-devkit#1008): the directive was recorded only after every
    // receipted round of that stage was adjudicated, so nothing is lost.
    const closedBy = replayed(() => stageClosedBy(record, stage))
    if (closedBy) throw new Refusal(`pass ${name} is not admissible: ${stage} was ended by ${directiveLabel(closedBy)}`)
    // A new confidence round off the route is refused; an integration
    // receipt records evidence of an existing cycle, which the return to
    // implement needs (requireRemediationReceipts), so it is never blocked.
    const offRoute = CONFIDENCE_STAGES.has(stage) ? replayed(() => offRouteDirective(record, stage)) : null
    if (offRoute) throw new Refusal(`pass ${name} is not admissible: ${offRouteReason(offRoute, stage)}`)
    // Only an integrator result that records its collection can be a duplicate
    // wakeup; every other changed replay keeps the immutable-pass refusal.
    const collected = integrator && Boolean(envelope.payload?.collection)
    const immutable = () => new Refusal(`pass ${name} is already receipted with different content; a receipted pass is immutable`)
    if (receipted && !collected) throw immutable()
    const orphan = integrator && existsSync(canonical) && readFileSync(canonical).equals(bytes)
    if (integrator) {
      // A crash may have published immutable bytes before its receipt write.
      // Adopt only the exact existing integration-r1 bytes, after the same
      // fresh admission checks; never rewrite an orphan or skip a later round.
      const adoptOrphan = orphan && round === 1 && adjudicatedRounds(runDir, 'integration').includes(1)
      admitIntegratorPass(record, envelope, runDir, args, { adoptOrphan })
    }
    else admitPass(record, envelope, runDir)
    // Admission comes first, so only an admissible pass can be a duplicate: a
    // result for a head the branch has left, a wrong ordinal or a producer
    // below the tier floor is refused as it always was, never answered as one.
    const retained = collected ? duplicateWakeup(record, envelope, runDir) : null
    if (retained !== null) {
      // A duplicate is still a result: it must validate before it is reported,
      // and it publishes nothing and changes no receipt.
      const invalid = withBytesTemp(runDir, bytes, (snapshot) =>
        runValidatorWith(['envelope', snapshot, '--run-id', record.run_id, '--initiated-by', record.initiated_by]))
      if (invalid !== null) throw new Refusal(`pass ${args.pass} failed validation; nothing was published:\n${invalid}`)
      return { write: false, summary: `duplicate wakeup: the head, review cycle and review activity are unchanged since ${retained}, so no second pass was receipted` }
    }
    if (receipted) throw immutable()
    const knownIds = passReceipts(record).flatMap((receipt) =>
      (receiptedPayload(runDir, receipt)?.findings ?? []).map((finding) => finding.id))
    const failure = withBytesTemp(runDir, bytes, (snapshot) => withJsonTemp(runDir, knownIds, (known) =>
      runValidatorWith(['envelope', snapshot, '--run-id', record.run_id, '--initiated-by', record.initiated_by, '--known-ids', known, '--receipt',
        ...(integrator ? ['--integrator-record', runPath, '--codex-state', args['codex-state'] ?? '', '--codex-repo-dir', args['codex-repo-dir'] ?? ''] : [])])),
    )
    if (failure !== null) throw new Refusal(`pass ${args.pass} failed receipt validation; nothing was published:\n${failure}`)
    if (!orphan) publishExclusive(canonical, bytes, 'pass')
    record.receipts = [...(record.receipts ?? []), { kind: 'pass', file: name, ...(integrator ? {} : { digest }) }]
    return { write: true, summary: `pass receipt ${name}` }
  },
  adjudicate(record, args, { runDir, canonical: runPath }) {
    if (typeof args.file !== 'string' || args.file === '') throw new UsageError('--file is required')
    guardTimestamp(record, resolveAt(undefined))
    let bytes
    try {
      bytes = readFileSync(args.file)
    } catch {
      throw new Refusal(`adjudication not found: ${args.file}`)
    }
    let document
    try {
      document = JSON.parse(bytes.toString('utf8'))
    } catch {
      throw new Refusal(`adjudication is not valid JSON: ${args.file}`)
    }
    if (document?.run_id !== record.run_id) throw new Refusal(`adjudication names run ${JSON.stringify(document?.run_id)}, not ${record.run_id}`)
    const { stage, round } = document
    if ((!CONFIDENCE_STAGES.has(stage) && stage !== 'integration') || !Number.isSafeInteger(round) || round < 1) {
      throw new Refusal('adjudication names no confidence stage or integration stage and positive round')
    }
    const name = `${stage}-r${round}`
    const target = join(runDir, 'adjudications', `${name}.json`)
    if (existsSync(target)) {
      if (!readFileSync(target).equals(bytes)) throw new Refusal(`${target} already exists with different content; a round is adjudicated once`)
      return null
    }
    // A P2 filed at adjudication time names the follow-up issue it was filed
    // as, so the filing can be found (harmon-devkit#2432). Enforced here, at
    // write time, rather than in the schema: retained records written before
    // this rule stay valid, and the replay above still accepts them.
    const unreferenced = unreferencedP2Filing(document)
    if (unreferenced !== null) throw new Refusal(unreferenced)
    const active = record.stage_transitions.at(-1).stage
    if (stage !== active) throw new Refusal(`adjudication is for stage ${stage}, but the run's active stage is ${active}`)
    const failure = withRoundPasses(record, runDir, name, (passes) => {
      const policy = stage === 'integration' ? null : readJson(join(runDir, 'policy.json'), 'run policy projection')
      if (policy?.policy_schema_version === 3) {
        // Use the exit engine's exact coverage rules before publishing immutable
        // decisions. Only a disclosed, evidenced shortfall can replace a receipt.
        const slot_failures = (record.slot_failures ?? []).filter((f) => f.stage === stage && f.round === round)
        const receipts = passes.map((file) => {
          const envelope = readJson(file, 'receipted pass')
          return { envelope, payload: envelope.payload }
        })
        try {
          const [assembled] = assembleLogicalRounds(stage, receipts, [], confidenceFinderPlan(policy, stage), { slot_failures })
          if (assembled?.status !== 'complete') throw new Refusal(assembled?.status ?? 'no completed pass')
        } catch (error) {
          throw new Refusal(`round ${name} is incomplete: ${error.message}`)
        }
      } else {
        const requiredSlots = stage === 'integration' ? ['integrator'] : [...resolvedSlots(record, runDir, stage, policy)]
        const missing = requiredSlots.filter((slot) => !receiptedPassNames(record).includes(`${name}-${slot}`))
        if (missing.length > 0) throw new Refusal(`round ${name} is incomplete: no receipted pass for slot(s) ${missing.join(', ')}`)
      }
      const directory = join(runDir, 'adjudications')
      const known = existsSync(directory)
        ? readdirSync(directory)
            .filter((file) => file.endsWith('.json') && file !== `${name}.json`)
            .flatMap((file) => (readJson(join(directory, file), 'adjudication').adjudications ?? []).flatMap(adjudicationSources).map((entry) => entry.finding_id))
        : []
      return withBytesTemp(runDir, bytes, (snapshot) => withJsonTemp(runDir, known, (knownFile) =>
        runValidatorWith(['adjudication', snapshot, ...passes.flatMap((pass) => ['--pass', pass]),
          '--run-id', record.run_id, '--initiated-by', record.initiated_by, '--known-adjudicated', knownFile, '--receipt'])),
      )
    })
    if (failure !== null) throw new Refusal(`adjudication ${args.file} failed receipt validation; nothing was published:\n${failure}`)
    publishExclusive(target, bytes, 'adjudication')
    const readback = runValidator('run', runPath)
    if (readback !== null) {
      unlinkSync(target)
      throw new Refusal(`run.json does not validate with ${name}; the adjudication was withdrawn:\n${readback}`)
    }
    return { write: false, summary: `adjudication ${name}` }
  },
  ledger(record, args, { runDir }) {
    const stage = args.stage
    if (!CONFIDENCE_STAGES.has(stage)) throw new UsageError('--stage must be challenge or review')
    guardTimestamp(record, resolveAt(undefined))
    const active = record.stage_transitions.at(-1).stage
    if (stage !== active) throw new Refusal(`ledger is for stage ${stage}, but the run's active stage is ${active}`)
    const heads = new Map()
    for (const file of receiptedPassNames(record).filter((name) => name.startsWith(`${stage}-r`))) {
      const pass = readJson(join(runDir, 'passes', `${file}.json`), 'receipted pass')
      const round = pass.payload.round
      if (heads.has(round) && heads.get(round) !== pass.payload.reviewed_head) {
        throw new Refusal(`${stage} round ${round}'s passes reviewed different heads`)
      }
      heads.set(round, pass.payload.reviewed_head)
    }
    const { branch, head, repoRoot } = branchHead(runDir)
    const rounds = [...heads.keys()].sort((a, b) => a - b)
    const ancestor = (a, b) => {
      try {
        git(['merge-base', '--is-ancestor', a, b], repoRoot)
        return true
      } catch (error) {
        if (error.status === 1) return false
        throw new Refusal(`could not establish ancestry of ${a} and ${b}`)
      }
    }
    const history = []
    for (const [index, round] of rounds.entries()) {
      if (!ancestor(heads.get(round), head)) {
        throw new Refusal(`${stage} round ${round}'s reviewed head ${heads.get(round)} is not on ${branch}; the branch was rewritten`)
      }
      const next = rounds[index + 1]
      if (next !== undefined) history.push(...ledgerEntries(round, heads.get(round), heads.get(next), repoRoot))
    }
    // First-parent head map from the branch head back to its merge base with
    // the default branch, which is the explicit root.
    let defaultRef
    try {
      defaultRef = git(['symbolic-ref', 'refs/remotes/origin/HEAD'], repoRoot)
    } catch {
      throw new Refusal('could not resolve the default branch (refs/remotes/origin/HEAD is unset)')
    }
    const mergeBase = git(['merge-base', defaultRef, head], repoRoot)
    const map = { [mergeBase]: { parent: null } }
    const walk = git(['rev-list', '--first-parent', '--parents', `${mergeBase}..${head}`], repoRoot)
    for (const line of walk.split('\n').filter(Boolean)) {
      const [commit, parent] = line.split(' ')
      map[commit] = { parent: parent ?? null }
    }
    // The ledger is per stage (its entries carry only round and path, so one
    // file across stages would mix challenge and review rounds); the head map
    // is stage-independent and shared.
    for (const [file, value] of [[`history.${stage}.json`, history], ['heads.json', map]]) {
      const target = join(runDir, file)
      const temporary = `${target}.tmp.${process.pid}.${randomBytes(4).toString('hex')}`
      writeFileSync(temporary, `${JSON.stringify(value, null, 2)}\n`)
      renameSync(temporary, target)
    }
    return { write: false, summary: `${stage} ledger (${history.length} entr${history.length === 1 ? 'y' : 'ies'} over ${rounds.length} round(s)) and head map` }
  },
}

function sideEffectWrite(command, args) {
  const { root } = stateRoot()
  const slate = requireId('slate', args.slate)
  const session = requireId('session', args.session)
  const runId = requireId('run-id', args['run-id'])
  refuseGrafts()
  assertRunOwner(root, slate, runId)
  acquireSlateLock({ root, slate, session, ownerToken: args['owner-token'] })
  bindRunToSlate(root, slate, runId)
  const runDir = join(root, 'runs', runId)
  const canonical = join(runDir, 'run.json')
  const summary = withMutex(canonical, () => {
    const record = readJson(canonical, 'run record')
    if (record.run_id !== runId) throw new Refusal(`${canonical} records run_id ${JSON.stringify(record.run_id)}, not ${runId}`)
    validateFile('run', canonical, `existing ${canonical}`)
    const result = SIDE_EFFECTS[command](record, args, { runDir, canonical })
    if (result === null) return null
    if (result.write) writeValidated('run', canonical, record)
    return result.summary
  })
  return summary === null ? 'no change (already recorded)' : `recorded ${summary}`
}

function readCaptureState(file) {
  const state = readJson(file, '--state')
  if (!state || typeof state !== 'object') throw new Refusal('--state is not a checker-state object')
  return state
}

function ghJson(args) {
  try {
    return JSON.parse(execFileSync('gh', args, { encoding: 'utf8', timeout: 10_000, stdio: ['ignore', 'pipe', 'pipe'] }))
  } catch (error) {
    throw new Refusal(`cannot observe integration review authority: ${(error.stderr || error.message).trim()}`)
  }
}

// reserved_at is the owner host's clock; a request's created_at is GitHub's.
// Allow the checker's BASE_EVENT_SKEW_SEC so a fast host still recognizes its
// own post-reservation request, but never reach back to a request an earlier
// cycle already attached.
const REQUEST_CLOCK_SKEW_MS = 300_000

function postReservationRequest(at, reservation, consumed) {
  const time = typeof at === 'string' && TIMESTAMP.test(at) ? Date.parse(at) : NaN
  return Number.isFinite(time) && time >= Date.parse(reservation.reserved_at) - REQUEST_CLOCK_SKEW_MS &&
    consumed.every((prior) => time > prior)
}

function requestedReviewerEvidence(reservation, consumed) {
  const reviewerId = Number(reservation?.finder?.actor_id)
  if (!Number.isSafeInteger(reviewerId) || reviewerId < 1) {
    throw new Refusal('requested-reviewer authority has no retained reviewer actor ID')
  }
  if (!TIMESTAMP.test(reservation?.reserved_at ?? '')) {
    throw new Refusal('requested-reviewer authority has no retained reservation timestamp')
  }
  const owner = ghJson(['api', 'user'])
  if (!Number.isSafeInteger(owner?.id) || owner.id < 1) {
    throw new Refusal('requested-reviewer authority could not authenticate the requesting owner')
  }
  // Project each page before it reaches Node: one irrelevant timeline body can
  // otherwise exceed spawnSync's buffer.  We retain every page's event shape
  // needed to authenticate the owner request and accumulate only matches, so
  // duplicate requests on distinct pages remain ambiguous.
  const matches = []
  for (let page = 1; ; page += 1) {
    const events = ghJson(['api', `repos/${reservation.repo}/issues/${reservation.pr}/timeline?per_page=100&page=${page}`,
      '-H', 'Accept: application/vnd.github+json',
      '--jq', '[.[] | {event, actor:{id:.actor.id}, review_requester:{id:.review_requester.id}, requested_reviewer:{id:.requested_reviewer.id}, created_at}]'])
    if (!Array.isArray(events) || !events.every((event) => event && typeof event === 'object')) {
      throw new Refusal('requested-reviewer authority timeline is not a complete event array')
    }
    for (const event of events) {
      if (event.event === 'review_requested' && event.actor?.id === owner?.id &&
          event.review_requester?.id === owner?.id && Number(event.requested_reviewer?.id) === reviewerId &&
          postReservationRequest(event.created_at, reservation, consumed)) matches.push(event)
    }
    if (events.length < 100) break
  }
  if (matches.length !== 1) {
    throw new Refusal(`requested-reviewer authority needs exactly one owner request after reservation (found ${matches.length})`)
  }
  return matches[0]
}

// Observe the transition outside run.json's mutex. The caller owns the slate
// token and captures reserve/carry immediately, but captures attach only after
// the checker has reached its terminal or retry observation; the retained
// ruling, not this mutable source file, is later receipt authority.
function rederiveRetryReservation(source, record, context, parentDigest) {
  // An idempotent owner replay keeps the reservation capture the owner already
  // retained.  Re-running reserve would create a new timestamp and turn a
  // prior request into a different freshness boundary.
  let origin
  try { origin = retainedCycleOrigin(record, source, { common: context.common, runId: record.run_id }, parentDigest) } catch (error) {
    throw new Refusal(`retry reservation has no immutable first-request controls: ${error.message}`)
  }
  // A retained attempt-2 reservation is reusable only after resolving the
  // selected immutable first request.  Public PR/head/cycle coordinates are
  // shared by independently configured finders, so adopting before this
  // selection can return another finder's retry and later fail its controls.
  try {
    const retained = retainedRetryReservation(record, source, { common: context.common, runId: record.run_id }, parentDigest)
    if (retained) return retained
  } catch (error) { throw new Refusal(`retry reservation has no unique retained replay: ${error.message}`) }
  const scratch = mkdtempSync(join(tmpdir(), 'integration-retry-'))
  try {
    const scratchState = join(scratch, 'state.json')
    writeFileSync(scratchState, `${JSON.stringify(origin)}\n`, { mode: 0o600 })
    const args = [INTEGRATION_CHECKER, 'reserve', '--state', scratchState,
      '--repo', origin.repo, '--pr', String(origin.pr), '--head', origin.head,
      '--attempt', '2', '--timeout-min', String(origin.timeout_min)]
    if (origin.run_id) args.push('--run-id', origin.run_id)
    if (typeof origin.finder?.slug === 'string' && origin.finder.slug !== '') args.push('--finder', origin.finder.slug)
    if (origin.review_trigger) args.push('--review-trigger', origin.review_trigger)
    if (origin.integration_exempt_cap != null) args.push('--integration-exempt-cap', String(origin.integration_exempt_cap))
    execFileSync('bash', args, { encoding: 'utf8', timeout: 30_000, stdio: ['ignore', 'pipe', 'pipe'] })
    const retry = JSON.parse(readFileSync(scratchState, 'utf8'))
    // The canonical checker reconstructs a fresh reservation. Preserve the
    // selected immutable first request, never a mutable source timestamp.
    if (origin?.finder?.trigger_mechanism === 'requested-reviewer') {
      if (!TIMESTAMP.test(origin.first_requested_at ?? '')) {
        throw new Refusal('retry reservation has no authenticated first requested-reviewer timestamp')
      }
      retry.first_requested_at = origin.first_requested_at
    }
    // Older captures have no live random identity. Keep their existing
    // canonical retry path; they cannot authorize an exact-id settlement.
    if (source.reservation_id == null) return retry
    // Re-derive controls, but retain the live reservation's random identity
    // and original clock boundary. A scratch reserve is not the paid request.
    const controls = ['repo', 'pr', 'head', 'run_id', 'attempt', 'timeout_min',
      'first_trigger_comment_id', 'charged_cycles', 'exempt_cycles', 'finder']
    if (source.phase !== 'reserved' || source.trigger_comment_id != null ||
        !/^[0-9a-f]{32}$/.test(source.reservation_id ?? '') || !TIMESTAMP.test(source.reserved_at ?? '') ||
        !(Date.parse(source.reserved_at) >= Date.parse(origin.requested_at)) || Date.parse(source.reserved_at) > Date.now() ||
        controls.some((key) => canonicalJson(source[key] ?? null) !== canonicalJson(retry[key] ?? null))) {
      throw new Refusal('retry reservation live identity or controls differ from its canonical retained origin')
    }
    retry.reservation_id = source.reservation_id
    retry.reserved_at = source.reserved_at
    return retry
  } catch (error) {
    throw new Refusal(`retry reservation did not complete the canonical retained-origin transition: ${(error.stderr || error.stdout || error.message).trim()}`)
  } finally { rmSync(scratch, { recursive: true, force: true }) }
}

function rederiveCarry(source, repoDir, record, context, parentDigest) {
  if (typeof repoDir !== 'string' || repoDir === '') throw new Refusal('carry authority requires --repo-dir for canonical carry re-derivation')
  const target = source?.carry?.attests_head
  if (typeof target !== 'string' || target === '') throw new Refusal('carry authority has no claimed attested head')
  let predecessor
  try {
    // A selector always identifies the immutable predecessor.  On an exact
    // replay, the existing carry proves it retained that predecessor; otherwise
    // canonical re-derivation selects the predecessor itself.  In particular,
    // a carried child cannot be used as its own parent.
    const replay = retainedCarryReplay(record, source,
      { common: context.common, runId: record.run_id }, parentDigest)
    predecessor = replay ?? retainedCarryPredecessor(record, source,
      { common: context.common, runId: record.run_id }, parentDigest)
  } catch (error) {
    throw new Refusal(`carry authority has no immutable predecessor controls: ${error.message}`)
  }
  const scratch = mkdtempSync(join(tmpdir(), 'integration-carry-'))
  try {
    const scratchState = join(scratch, 'state.json')
    writeFileSync(scratchState, `${JSON.stringify(predecessor)}\n`, { mode: 0o600 })
    const carryArgs = [INTEGRATION_CHECKER, 'carry', '--state', scratchState, '--head', target, '--repo-dir', repoDir]
    if (predecessor.run_id) carryArgs.push('--run-id', predecessor.run_id)
    execFileSync('bash', carryArgs, { encoding: 'utf8', timeout: 30_000, stdio: ['ignore', 'pipe', 'pipe'] })
    let exit = 0, output = ''
    try {
      output = execFileSync('bash', [INTEGRATION_CHECKER, 'check', '--state', scratchState,
        '--actor-id', '199175422', '--repo-dir', repoDir, '--read-only'], {
        encoding: 'utf8', timeout: 30_000, stdio: ['ignore', 'pipe', 'pipe'],
      })
    } catch (error) {
      exit = error.status
      output = `${error.stdout ?? ''}`
      if (exit !== 10) throw new Refusal(`carry authority canonical proof did not re-derive: ${(error.stderr || output || error.message).trim()}`)
    }
    try { JSON.parse(output.trim()) } catch {
      throw new Refusal('carry authority canonical proof returned no machine-readable observation')
    }
    // Exit 10 preserves a live finding for ordinary receipt/adjudication; it
    // proves a carry transition but never becomes a clean verdict here.
    const derived = JSON.parse(readFileSync(scratchState, 'utf8'))
    // carried_at records the original transition, not this later proof check.
    // Re-prove every semantic field from immutable predecessor controls, then
    // retain the checker's original canonical object verbatim.
    if (source.carry?.carried_at !== undefined) {
      if (!TIMESTAMP.test(source.carry.carried_at) || Date.parse(source.carry.carried_at) > Date.now()) {
        throw new Refusal('carry authority has an invalid original carried_at')
      }
      const expected = { ...derived.carry, carried_at: source.carry.carried_at }
      if (JSON.stringify(Object.entries(expected).sort()) !== JSON.stringify(Object.entries(source.carry).sort())) {
        throw new Refusal('carry authority source differs from the canonical carry proof')
      }
      derived.carry = structuredClone(source.carry)
    }
    return derived
  } catch (error) {
    if (error instanceof Refusal) throw error
    throw new Refusal(`carry authority did not complete the canonical retained-origin transition: ${(error.stderr || error.stdout || error.message).trim()}`)
  } finally { rmSync(scratch, { recursive: true, force: true }) }
}

function observeAuthority(kind, source, repoDir, record, context, parentDigest) {
  if (kind === 'settle') {
    const entries = retainedAuthorities(record, context)
    const reserve = entries.find((entry) => entry.digest === parentDigest && entry.kind === 'reserve')
    if (!reserve) throw new Refusal('settlement requires an exact retained reserve parent')
    const state = reserve.authority.snapshot
    const pr = ghJson(['pr', 'view', String(state.pr), '--repo', state.repo, '--json', 'state,isDraft,headRefOid'])
    if (pr?.state !== 'OPEN' || pr.isDraft !== true || !/^[0-9a-f]{40}$/.test(pr.headRefOid ?? '') || pr.headRefOid === state.head) {
      throw new Refusal('settlement capture requires an open draft whose head moved from the reservation')
    }
    const spent = Array.isArray(source.spent_reservations) ? source.spent_reservations.filter((item) => item.head === source.head &&
      item.attempt === source.attempt && item.reserved_at === source.reserved_at) : null
    // Retain just this settlement, not integrator-supplied historical entries.
    return { ...source, settlement_head: pr.headRefOid, spent_reservations: spent }
  }
  if (kind === 'reserve' && Number(source.attempt) === 2) source = rederiveRetryReservation(source, record, context, parentDigest)
  if (kind === 'attach') {
    let reservation
    let verifiedTrigger
    let verifiedRequest
    let consumed
    try {
      reservation = retainedReservation(record, source, { common: context.common, runId: record.run_id }, parentDigest)
      consumed = consumedRequestTimes(retainedAuthorities(record, { common: context.common, runId: record.run_id }), reservation)
    } catch (error) {
      throw new Refusal(`attached trigger has no immutable reservation controls: ${error.message}`)
    }
    // The retained reservation, rather than the mutable checker file, binds
    // this transition to its original PR and head before reconstruction.
    const pr = ghJson(['pr', 'view', String(reservation.pr), '--repo', reservation.repo, '--json', 'state,isDraft,headRefOid'])
    if (pr?.state !== 'OPEN' || pr?.isDraft !== true || pr?.headRefOid !== reservation.head) {
      throw new Refusal('integration review authority must observe an open draft on the retained reservation head')
    }
    const scratch = mkdtempSync(join(tmpdir(), 'integration-attach-'))
    let attached
    try {
      const scratchState = join(scratch, 'state.json')
      writeFileSync(scratchState, `${JSON.stringify(reservation)}\n`, { mode: 0o600 })
      const requestedReviewer = reservation?.finder?.trigger_mechanism === 'requested-reviewer'
      const attachArgs = [INTEGRATION_CHECKER, 'attach', '--state', scratchState]
      if (requestedReviewer) {
        verifiedRequest = requestedReviewerEvidence(reservation, consumed)
        attachArgs.push('--requested-at', verifiedRequest.created_at)
      } else {
        attachArgs.push('--trigger-id', String(source.trigger_comment_id))
      }
      attached = JSON.parse(execFileSync('bash', attachArgs, { encoding: 'utf8', timeout: 30_000, stdio: ['ignore', 'pipe', 'pipe'] }))
      if (!requestedReviewer) {
        const trigger = ghJson(['api', `repos/${reservation.repo}/issues/comments/${attached.trigger_comment_id}`])
        const actor = ghJson(['api', 'user'])
        const body = reservation?.finder?.trigger_body ?? '@codex review'
        if (Number(trigger?.id) !== Number(attached.trigger_comment_id) || trigger?.user?.id !== actor?.id ||
          typeof trigger?.body !== 'string' || trigger.body.trim() !== body ||
          typeof trigger?.issue_url !== 'string' || !trigger.issue_url.endsWith(`/issues/${reservation.pr}`) ||
          !postReservationRequest(trigger?.created_at, reservation, consumed)) {
          throw new Refusal('attached trigger is not the exact post-reservation owner request')
        }
        verifiedTrigger = trigger
      }
      const checkArgs = [INTEGRATION_CHECKER, 'check', '--state', scratchState,
        '--actor-id', '199175422']
      if (reservation.run_id) checkArgs.push('--run-id', reservation.run_id)
      let checkExit = 0
      try {
        execFileSync('bash', checkArgs, {
          encoding: 'utf8', timeout: 30_000, stdio: ['ignore', 'pipe', 'pipe'],
        })
      } catch (error) {
        checkExit = error.status
        if (![10, 12, 13, 15].includes(checkExit)) {
          throw new Refusal(`attached trigger did not reach a terminal canonical observation: ${(error.stderr || error.stdout || error.message).trim()}`)
        }
      }
      attached = readJson(scratchState, 'canonical attached checker state')
      if (requestedReviewer) {
        attached.first_requested_at ??= verifiedRequest.created_at
        if (attached.requested_at !== verifiedRequest.created_at ||
            (Number(attached.attempt) === 1 && attached.first_requested_at !== verifiedRequest.created_at)) {
          throw new Refusal('requested-reviewer attachment did not retain the authenticated request timestamp')
        }
      }
      if (!attached || (checkExit === 0 && attached.last_reviewed_verdict !== 'clean') ||
          (checkExit === 10 && attached.last_reviewed_verdict !== 'findings') ||
          ([0, 10].includes(checkExit) && attached.last_reviewed_head !== reservation.head)) {
        throw new Refusal('attached trigger did not retain the canonical terminal review observation')
      }
    } catch (error) {
      throw new Refusal(`attached trigger did not complete the canonical retained-reservation transition: ${(error.stderr || error.stdout || error.message).trim()}`)
    } finally { rmSync(scratch, { recursive: true, force: true }) }
    // Retain the canonical transition itself.  Merging into source would let
    // source-only keys (for example injected carry provenance) survive.
    const finalPr = ghJson(['pr', 'view', String(reservation.pr), '--repo', reservation.repo, '--json', 'state,isDraft,headRefOid'])
    if (finalPr?.state !== 'OPEN' || finalPr?.isDraft !== true || finalPr?.headRefOid !== reservation.head) {
      throw new Refusal('integration review authority head moved while the terminal attachment was being captured')
    }
    if (Number(attached.attempt) === 2) {
      const timeoutMin = Number(reservation.timeout_min ?? 15)
      if (!Number.isSafeInteger(timeoutMin) || timeoutMin < 10) throw new Refusal('retry authority has no valid full-window control')
      if (reservation?.finder?.trigger_mechanism === 'requested-reviewer') {
        const waited = Date.parse(verifiedRequest?.created_at) - Date.parse(reservation.first_requested_at)
        if (!TIMESTAMP.test(reservation.first_requested_at ?? '') || !Number.isFinite(waited) || waited < timeoutMin * 60_000) {
          throw new Refusal('retry authority did not observe two owner review requests separated by the full review window')
        }
      } else {
        const firstId = Number(reservation.first_trigger_comment_id)
        if (!Number.isSafeInteger(firstId) || firstId < 1) throw new Refusal('retry authority has no valid first-request control')
        const first = ghJson(['api', `repos/${reservation.repo}/issues/comments/${firstId}`])
        const waited = Date.parse(verifiedTrigger?.created_at) - Date.parse(first?.created_at)
        if (first?.id !== firstId || !Number.isFinite(waited) || waited < timeoutMin * 60_000) {
          throw new Refusal('retry authority did not observe two owner requests separated by the full review window')
        }
      }
    }
    return attached
  }
  if (kind === 'carry') source = rederiveCarry(source, repoDir, record, context, parentDigest)
  const expectedHead = source?.carry?.attests_head ?? source?.head
  const pr = ghJson(['pr', 'view', String(source?.pr), '--repo', source?.repo ?? '', '--json', 'state,isDraft,headRefOid'])
  if (pr?.state !== 'OPEN' || pr?.isDraft !== true || pr?.headRefOid !== expectedHead) {
    throw new Refusal('integration review authority must observe an open draft on the captured head')
  }
  return source
}

function captureIntegrationReviewAuthority(args) {
  const { common, root } = stateRoot()
  const slate = requireId('slate', args.slate)
  const session = requireId('session', args.session)
  const runId = requireId('run-id', args['run-id'])
  const kind = args['authority-kind']
  if (!['reserve', 'attach', 'carry', 'settle'].includes(kind)) throw new UsageError('--authority-kind must be reserve, attach, carry or settle')
  let parentDigest = args['parent-authority-digest']
  if (parentDigest !== undefined && !/^[0-9a-f]{64}$/.test(parentDigest)) {
    throw new UsageError('--parent-authority-digest must be a 64-hex retained ruling digest')
  }
  if (typeof args.state !== 'string' || args.state === '') throw new UsageError('--state is required')
  args.at = resolveAt(args.at)
  refuseGrafts()
  assertRunOwner(root, slate, runId)
  acquireSlateLock({ root, slate, session, ownerToken: args['owner-token'] })
  bindRunToSlate(root, slate, runId)
  const runDir = join(root, 'runs', runId)
  const canonical = join(runDir, 'run.json')
  const source = readCaptureState(args.state)
  if (kind === 'reserve' && parentDigest !== undefined && Number(source.attempt) !== 2) {
    throw new UsageError('--parent-authority-digest applies to reserve only for retry attempt 2')
  }
  const priorRecord = readJson(canonical, 'run record')
  const priorAuthorities = retainedAuthorities(priorRecord, { common, runId })
  if (kind === 'settle') {
    const matches = priorAuthorities.filter((entry) => entry.kind === 'reserve' &&
      entry.authority.snapshot.reservation_id === source.reservation_id &&
      entry.authority.snapshot.run_id === source.run_id)
    if (matches.length !== 1 || (parentDigest !== undefined && parentDigest !== matches[0].digest)) {
      throw new Refusal('settlement requires one exact retained reservation identity')
    }
    parentDigest = matches[0].digest
  }
  if (kind === 'reserve' && Number(source.attempt) === 2) {
    try {
      // Persist the canonical selected parent even when this first retry did
      // not need a selector. A later replay may need one after another finder
      // shares the public cycle coordinates.
      parentDigest ??= retainedCycleOriginEntry(priorRecord, source, { common, runId }, parentDigest).digest
    } catch (error) {
      throw new Refusal(`retry reservation has no immutable first-request controls: ${error.message}`)
    }
  }
  const previousAuthorityDigest = priorAuthorities.at(-1)?.digest ?? null
  // A caller may replay the current retained carry without repeating a
  // selector. Only the same frontier lookup that authorizes a no-selector
  // replay may supply its stored parent binding; never search historical
  // carries, which would turn a stale replay into an implicitly selected one.
  if (kind === 'carry' && parentDigest === undefined) {
    const replaySnapshot = retainedCarryReplay(priorRecord, source, { common, runId })
    const exactReplay = replaySnapshot === null ? [] : priorAuthorities.filter((entry) =>
      entry.kind === 'carry' && sameAuthoritySnapshot(entry.authority, { kind, snapshot: replaySnapshot }))
    if (exactReplay.length === 1) parentDigest = exactReplay[0].authority.parent_authority_digest
  }
  let state = observeAuthority(kind, structuredClone(source), args['repo-dir'], priorRecord,
    { common, runId }, parentDigest)
  // Replaying an attachment proves the current request and live observation
  // again, but never turns a later CI split or terminal result into a second
  // immutable capture for the same request. Receipt authentication consumes
  // that fresh observation and remains responsible for its verdict.
  if (kind === 'attach') {
    const replay = retainedAuthorities(priorRecord, { common, runId })
      .filter((entry) => authorityIdentity(entry.authority) === authorityIdentity({ kind, snapshot: state, parent_authority_digest: parentDigest }))
    if (replay.length === 1) {
      state = replay[0].authority.snapshot
    }
  }
  const temporary = join(mkdtempSync(join(tmpdir(), 'integration-authority-')), 'authority.json')
  try {
    const authority = { schema: 1, kind, captured_at: args.at, previous_authority_digest: previousAuthorityDigest, snapshot: state }
    if (parentDigest !== undefined) authority.parent_authority_digest = parentDigest
    writeFileSync(temporary, `${JSON.stringify(authority, null, 2)}\n`, { mode: 0o600 })
    args.authority = temporary
    const summary = withMutex(canonical, () => {
      const record = readJson(canonical, 'run record')
      validateFile('run', canonical, `existing ${canonical}`)
      const result = MUTATORS['integration-review-capture'](record, args, { common })
      if (result === null) return null
      writeValidated('run', canonical, record)
      return result
    })
    return summary === null ? 'no change (already recorded)' : `recorded ${summary}`
  } finally {
    rmSync(dirname(temporary), { recursive: true, force: true })
  }
}

function assertLiveUnhandedOffIntegrationRun(record, root, slate, runId, branch, at) {
  if (record.run_id !== runId) throw new Refusal(`run record records run_id ${JSON.stringify(record.run_id)}, not ${runId}`)
  if (record.outcome !== null || record.promotion !== null) {
    throw new Refusal(`retained terminal review recovery requires a live, unpromoted run (outcome=${JSON.stringify(record.outcome)})`)
  }
  guardTimestamp(record, at)
  const lastStage = Array.isArray(record.stage_transitions) ? record.stage_transitions.at(-1) : null
  if (lastStage?.stage !== 'integration' || (typeof lastStage.exit === 'string' && lastStage.exit.trim() !== '')) {
    throw new Refusal('retained terminal review recovery requires an active integration stage')
  }
  const latestPlan = currentPlan(root, slate)
  if (latestPlan === null) {
    throw new Refusal(`retained terminal review recovery requires a current validated plan for slate ${slate}`)
  }
  const liveLane = (latestPlan.lanes ?? []).find((entry) => entry?.run_id === runId)
  const retainedLane = (latestPlan.retained_lanes ?? []).find((entry) => entry.lane?.run_id === runId)
  if (retainedLane && retainedLane.state !== 'working') {
    throw new Refusal(`retained terminal review recovery requires a live working lane (lane is ${retainedLane.state})`)
  }
  const currentLane = liveLane ?? retainedLane?.lane ?? null
  if (!currentLane) {
    throw new Refusal(`retained terminal review recovery requires run ${runId} to be a current live lane in slate ${slate}'s latest plan`)
  }
  if (currentLane.branch !== branch) {
    throw new Refusal(`current plan lane ${currentLane.lane} binds branch ${JSON.stringify(currentLane.branch)}, not ${branch}`)
  }
  const laneIssueKey = itemKey(latestPlan, currentLane, 'issue')
  const issue = (latestPlan.issues ?? []).find((entry) => itemKey(latestPlan, entry, 'number') === laneIssueKey)
  if (!issue) {
    throw new Refusal(`current plan has no issue entry for lane ${currentLane.lane}`)
  }
  if (issue.verdict === 'handed-off' || issue.verdict === 'done') {
    throw new Refusal(`retained terminal review recovery requires an unhanded-off lane (issue verdict is ${issue.verdict})`)
  }
  if ((latestPlan.merge_queue ?? []).some((entry) => itemKey(latestPlan, entry, 'issue') === laneIssueKey)) {
    throw new Refusal('retained terminal review recovery requires an unhanded-off lane (issue is already in merge_queue)')
  }
  const pointerPath = activePointerPath(root, branch)
  if (!existsSync(pointerPath)) {
    throw new Refusal(`branch ${branch} has no active run pointer; retained terminal review recovery requires a live active pointer`)
  }
  const pointer = readJson(pointerPath, 'active run pointer')
  if (pointer?.version !== 1 || pointer?.run_id !== runId || pointer?.branch !== branch ||
      !Number.isSafeInteger(pointer?.generation) || pointer.generation < 1) {
    throw new Refusal(`branch ${branch} active pointer is invalid or stale for run ${runId}`)
  }
}

function assertRetainedPrBinding(record, snapshot) {
  const binding = record?.pr_bindings?.at(-1)
  if (!record?.pr || !binding) {
    throw new Refusal('retained terminal review recovery requires an active PR binding on the run record')
  }
  let boundPath = ''
  try {
    boundPath = new URL(binding.url).pathname.replace(/^\/+|\/+$/g, '').toLowerCase()
  } catch {
    throw new Refusal('run record PR binding URL is invalid')
  }
  if (Number(record.pr.number) !== Number(binding.number) || record.pr.url !== binding.url ||
      Number(binding.number) !== Number(snapshot.pr) ||
      boundPath !== `${snapshot.repo}/pull/${snapshot.pr}`.toLowerCase()) {
    throw new Refusal(`retained terminal attachment (${snapshot.repo}#${snapshot.pr}) does not match the run's PR binding`)
  }
}

// Sanctioned owner recovery for a live, unhanded-off integration run whose
// clean, terminal Codex review was retained (reserve + terminal attach) before
// the PR head moved without an admitted integrator receipt. Accounts for that
// exact cycle as spent history only — no receipt backfill, no counter reset,
// no carry eligibility, and no current-head readiness credit.
function settleRetainedReview(args) {
  const { common, root } = stateRoot()
  const slate = requireId('slate', args.slate)
  const session = requireId('session', args.session)
  const runId = requireId('run-id', args['run-id'])
  const reason = typeof args.reason === 'string' ? args.reason.trim() : ''
  if (reason === '') throw new UsageError('--reason is required')
  const parentDigest = args['parent-authority-digest']
  if (parentDigest !== undefined && !/^[0-9a-f]{64}$/.test(parentDigest)) {
    throw new UsageError('--parent-authority-digest must be a 64-hex retained ruling digest')
  }
  const at = resolveAt(args.at)
  refuseGrafts()
  assertRunOwner(root, slate, runId)
  acquireSlateLock({ root, slate, session, ownerToken: args['owner-token'] })
  bindRunToSlate(root, slate, runId)
  const runDir = join(root, 'runs', runId)
  const canonical = join(runDir, 'run.json')
  const priorRecord = readJson(canonical, 'run record')
  validateFile('run', canonical, `existing ${canonical}`)
  const { branch, head: localHead } = branchHead(runDir)
  assertLiveUnhandedOffIntegrationRun(priorRecord, root, slate, runId, branch, at)
  const priorAuthorities = retainedAuthorities(priorRecord, { common, runId })
  const codexAuthorities = priorAuthorities.filter((entry) => (entry.authority.snapshot?.finder?.slug ?? 'codex-cloud') === 'codex-cloud')
  if (codexAuthorities.length === 0) {
    throw new Refusal('no retained Codex review authority exists for this run')
  }
  const frontier = codexAuthorities.at(-1)
  if (parentDigest !== undefined && frontier.digest !== parentDigest) {
    throw new Refusal(`--parent-authority-digest ${parentDigest} does not match the current Codex retained frontier ${frontier.digest}`)
  }
  if (frontier.kind === 'settle') {
    throw new Refusal('retained Codex review frontier is already settled')
  }
  if (frontier.kind === 'reserve') {
    throw new Refusal('retained Codex frontier is an unattached reservation; use settle-reservation and integration-review-capture --authority-kind settle instead')
  }
  if (frontier.kind === 'carry') {
    throw new Refusal('retained Codex frontier is a carry authority; only an unreceipted clean terminal attach can be settled')
  }
  if (frontier.kind !== 'attach') {
    throw new Refusal(`retained Codex frontier kind ${JSON.stringify(frontier.kind)} cannot be settled`)
  }
  const retained = frontier.authority.snapshot
  if (retained.last_reviewed_verdict === 'findings') {
    throw new Refusal('retained terminal review recorded findings; only clean terminal Codex cycles can be settled')
  }
  if (Number(retained.attempt) !== 1) {
    throw new Refusal(`retained terminal review recovery applies only to single-attempt (attempt 1) clean Codex cycles (observed attempt ${retained.attempt})`)
  }
  if (!isCleanTerminalCodexAttach(retained)) {
    throw new Refusal('retained frontier is not a clean, terminal single-attempt Codex review-comment attachment')
  }
  if (retained.run_id !== runId) {
    throw new Refusal(`retained attachment run_id ${JSON.stringify(retained.run_id)} does not match ${runId}`)
  }
  assertRetainedPrBinding(priorRecord, retained)
  const reserves = matchingReservesForAttach(priorAuthorities, retained)
  if (reserves.length === 0) {
    throw new Refusal('retained terminal attachment has no matching immutable reserve authority')
  }
  if (reserves.length > 1) {
    throw new Refusal('retained terminal attachment matches multiple reserve authorities (ambiguous)')
  }
  if (hasAdmittedReceiptForCycle(priorRecord, retained, { common, runId })) {
    throw new Refusal('retained terminal review cycle already has an admitted receipt')
  }
  const cycleOrdinal = Number(retained.charged_cycles) + Number(retained.exempt_cycles)
  if (codexAuthorities.some((entry) => entry.kind === 'settle' &&
      Number(entry.authority.snapshot.charged_cycles) + Number(entry.authority.snapshot.exempt_cycles) === cycleOrdinal)) {
    throw new Refusal(`Codex cycle ${cycleOrdinal} is already settled`)
  }
  if (localHead === retained.head) {
    throw new Refusal(`local branch ${branch} is still at retained reviewed head ${retained.head}; receipt the cycle instead of settling it`)
  }
  const pr = ghJson(['pr', 'view', String(retained.pr), '--repo', retained.repo, '--json', 'state,isDraft,headRefOid,headRefName'])
  if (pr?.state !== 'OPEN' || pr?.isDraft !== true) {
    throw new Refusal(`PR #${retained.pr} in ${retained.repo} must be an open draft (observed state=${JSON.stringify(pr?.state)}, isDraft=${JSON.stringify(pr?.isDraft)})`)
  }
  if (pr?.headRefName !== branch) {
    throw new Refusal(`PR #${retained.pr} head branch ${JSON.stringify(pr?.headRefName)} does not match bound branch ${branch}`)
  }
  if (!/^[0-9a-f]{40}$/.test(pr?.headRefOid ?? '')) {
    throw new Refusal(`live PR #${retained.pr} returned no valid 40-hex headRefOid`)
  }
  if (pr.headRefOid === retained.head) {
    throw new Refusal(`PR #${retained.pr} is still on retained reviewed head ${retained.head}; receipt the cycle instead of settling it`)
  }
  if (localHead !== pr.headRefOid) {
    throw new Refusal(`local branch ${branch} (${localHead}) does not match live PR #${retained.pr} head (${pr.headRefOid}); fetch and fast-forward before settling`)
  }
  const spentEntry = {
    head: retained.head,
    attempt: retained.attempt,
    reserved_at: retained.reserved_at,
    trigger_comment_id: retained.trigger_comment_id,
    ...(retained.reservation_id != null ? { reservation_id: retained.reservation_id } : {}),
    run_id: retained.run_id,
    settled_at: at,
    reason,
  }
  const snapshot = {
    ...structuredClone(retained),
    phase: 'spent',
    settlement_kind: RETAINED_TERMINAL_SETTLEMENT,
    settlement_head: pr.headRefOid,
    spent_reservations: [spentEntry],
  }
  const authority = {
    schema: 1,
    kind: 'settle',
    captured_at: at,
    previous_authority_digest: priorAuthorities.at(-1)?.digest ?? null,
    parent_authority_digest: frontier.digest,
    snapshot,
  }
  return withMutex(canonical, () => releasingAfter([acquirePointerLock(activePointerPath(root, branch))], () => {
    const record = readJson(canonical, 'run record')
    validateFile('run', canonical, `existing ${canonical}`)
    const currentBranch = branchHead(runDir)
    if (currentBranch.branch !== branch || currentBranch.head !== pr.headRefOid) {
      throw new Refusal(`local branch ${branch} moved during recovery (${currentBranch.head}); retry once synchronized`)
    }
    assertLiveUnhandedOffIntegrationRun(record, root, slate, runId, branch, at)
    assertRetainedPrBinding(record, retained)
    const currentPrior = retainedAuthorities(record, { common, runId })
    if ((currentPrior.at(-1)?.digest ?? null) !== authority.previous_authority_digest) {
      throw new Refusal('retained review authority changed while live PR binding was being verified; inspect the run and retry')
    }
    try {
      validateAuthority(authority, currentPrior, record, { common, runId })
    } catch (error) {
      throw new Refusal(`retained terminal review settlement is invalid: ${error.message}`)
    }
    const content = Buffer.from(`${JSON.stringify(authority, null, 2)}\n`, 'utf8')
    const digest = createHash('sha256').update(content).digest('hex')
    const snapshotPath = join(common, 'dev-flow-v2', 'runs', runId, 'rulings', digest)
    const note = `${authorityNote('settle', digest)} [ruling ${relative(common, snapshotPath)} sha256=${digest}]`
    record.interventions.push({ kind: 'other', at, note })
    validateCandidate('run', canonical, record)
    publishExclusive(snapshotPath, content, 'ruling')
    writeValidated('run', canonical, record)
    retainedAuthorities(readJson(canonical, 'run record'), { common, runId })
    return `recorded retained terminal review settlement (cycle ${cycleOrdinal} at ${retained.head} -> ${pr.headRefOid})`
  }))
}

// ---------------------------------------------------------------------------
// CLI
// ---------------------------------------------------------------------------

const VALUE_FLAGS = new Set([
  'slate', 'session', 'owner-token', 'run-id', 'stage', 'exit', 'at', 'kind', 'note', 'ruling', 'number', 'url',
  'decision', 'command', 'answered-by',
  'head', 'fingerprint', 'gate', 'outcome', 'milestone', 'issues', 'reason',
  'remediation-head', 'remediation-findings', 'transition-index', 'finder-state', 'from-stage', 'record-digest', 'generation',
  'pre-cycle-finding-id', 'pre-cycle-original-priority', 'pre-cycle-adjudicated-priority',
  'pre-cycle-source-head', 'pre-cycle-source-comment-id', 'pre-cycle-source-actor-id',
  'pre-cycle-source-created-at', 'pre-cycle-source-updated-at', 'pre-cycle-source-digest', 'pre-cycle-verification-head',
  'pre-cycle-verification-reply-id', 'pre-cycle-verification-actor-id',
  'pre-cycle-verification-created-at', 'pre-cycle-verification-updated-at', 'pre-cycle-verification-digest', 'pre-cycle-batch',
  'issue', 'title', 'branch', 'base', 'policy', 'registry-revision', 'pass', 'file', 'slot',
  'actor-id', 'strategy-source', 'operator-pin', 'round', 'actor', 'instruction', 'lane', 'codex-state', 'codex-repo-dir', 'state', 'authority-kind', 'authority', 'parent-authority-digest', 'repo-dir',
  'source', 'to-stage', 'end', 'carry', 'cap-stage', 'cap-round',
])

// directive-state — read-only: the replayed directive view of one run, the
// JSON every later turn reads before choosing a transition (harmon-devkit#1008).
// Takes no lock and writes nothing; an inconsistent record refuses.
function directiveStateCommand(args) {
  const { root } = stateRoot()
  const runId = requireId('run-id', args['run-id'])
  const record = readJson(join(root, 'runs', runId, 'run.json'), 'run record')
  if (record.run_id !== runId) throw new Refusal(`run.json records run_id ${JSON.stringify(record.run_id)}, not ${runId}`)
  const open = record.stage_transitions?.at(-1)
  return JSON.stringify({ run_id: runId, open_stage: open?.stage ?? null, outcome: record.outcome, ...replayed(() => directiveSummary(record)) }, null, 2)
}
const BOOLEAN_FLAGS = new Set(['force'])

export function parseFlags(argv, valueFlags = VALUE_FLAGS, booleanFlags = BOOLEAN_FLAGS, repeatable = new Set()) {
  const args = {}
  for (let index = 0; index < argv.length; index += 1) {
    const token = argv[index]
    if (!token.startsWith('--')) throw new UsageError(`unexpected argument ${JSON.stringify(token)}`)
    const name = token.slice(2)
    if (booleanFlags.has(name)) {
      args[name] = true
      continue
    }
    if (!valueFlags.has(name)) throw new UsageError(`unknown flag ${token}`)
    const value = argv[index + 1]
    if (value === undefined) throw new UsageError(`${token} needs a value`)
    index += 1
    if (repeatable.has(name)) {
      args[name] = [...(args[name] ?? []), value]
    } else {
      if (Object.hasOwn(args, name)) throw new UsageError(`${token} given twice`)
      args[name] = value
    }
  }
  return args
}

export function parseScopeFlags(args) {
  if (args.milestone !== undefined) {
    const milestone = Number(args.milestone)
    if (!Number.isInteger(milestone) || milestone < 1) throw new UsageError('--milestone must be a positive integer')
    args.milestone = milestone
  }
  if (args.issues !== undefined) {
    const issues = args.issues.split(',').map((value) => value.includes('#') ? issueKey({}, value.trim()) : Number(value.trim()))
    if (issues.length === 0 || !issues.every((n) => typeof n === 'string' || (Number.isSafeInteger(n) && n >= 1))) {
      throw new UsageError('--issues must be a comma-separated list of issue numbers')
    }
    args.issues = issues
  }
  return args
}

function lockCommand(sub, args) {
  const { root } = stateRoot()
  const slate = requireId('slate', args.slate)
  if (sub === 'status') {
    const { file } = lockPaths(root, slate)
    if (!existsSync(file)) return `slate ${slate} is unlocked`
    return JSON.stringify(readLock(file))
  }
  const session = requireId('session', args.session)
  if (sub === 'check') {
    const { file } = lockPaths(root, slate)
    if (!existsSync(file)) throw new Refusal(`slate ${slate} is unlocked`)
    assertLockOwner(readLock(file), session, args['owner-token'])
    return 'slate lock owner verified (read-only)'
  }
  if (sub === 'acquire') {
    const lock = acquireSlateLock({ root, slate, session, ownerToken: args['owner-token'], milestone: args.milestone, issues: args.issues, create: true })
    return lock.created === true ? lock.mintedToken : null
  }
  if (sub === 'release') {
    const held = releaseSlateLock({ root, slate, session, ownerToken: args['owner-token'], force: args.force === true, reason: args.reason })
    if (held === null) return `slate ${slate} was not locked`
    return args.force === true && held.session !== session
      ? `slate ${slate} lock held by session ${held.session} force-released: ${args.reason}`
      : `slate ${slate} released`
  }
  throw new UsageError(`unknown lock subcommand ${JSON.stringify(sub)}`)
}

export function runCli(main) {
  try {
    const message = main(process.argv.slice(2))
    if (message) console.log(message)
  } catch (error) {
    if (error instanceof UsageError) {
      console.error(`usage: ${error.message}`)
      process.exit(2)
    }
    if (error instanceof Refusal) {
      console.error(`refused: ${error.message}`)
      process.exit(1)
    }
    throw error
  }
}

function main(argv) {
  const [command, ...rest] = argv
  if (command === 'prune') {
    return pruneActivePointers(parseFlags(rest, new Set(['repo-root']), new Set(['dry-run'])))
  }
  if (command === 'lock') {
    const [sub, ...flags] = rest
    return lockCommand(sub, parseScopeFlags(parseFlags(flags)))
  }
  if (command === 'escaped-defect') {
    const flags = new Set(['slate', 'session', 'owner-token', 'run-id', 'introducing-pr', 'missed-stage', 'finder', 'class', 'at'])
    const args = parseFlags(rest, flags, new Set())
    const pr = args['introducing-pr']
    if (!/^[1-9][0-9]*$/.test(pr) || !Number.isSafeInteger(Number(pr))) {
      throw new UsageError('--introducing-pr must be a positive safe integer')
    }
    const schema = readJson(join(ASSET_DIR, 'schemas', 'run.schema.json'), 'run schema')
    const fields = schema.properties.escaped_defects.items.properties
    if (!fields.missed_stage.enum.includes(args['missed-stage'])) throw new UsageError('--missed-stage requires a known stage')
    for (const flag of ['finder', 'class']) {
      if (!new RegExp(fields[flag].pattern).test(args[flag] ?? '')) throw new UsageError(`--${flag} requires a slug`)
    }
    if (args.at !== undefined) {
      const at = resolveAt(args.at)
      if (!new RegExp(fields.at.pattern).test(at)) throw new UsageError('--at supports at most millisecond precision')
      if (new Date(at).toISOString().slice(0, 19) !== at.slice(0, 19)) throw new UsageError('--at must be a valid calendar timestamp')
      if (Date.parse(at) > Date.now()) throw new UsageError('--at must not be in the future')
    }
    return recordMutation(command, args)
  }
  if (command === 'solo-init') return soloInit(parseFlags(rest, VALUE_FLAGS, BOOLEAN_FLAGS, new Set(['operator-pin'])))
  if (command === 'lane-init') {
    const args = parseFlags(rest)
    const { root } = stateRoot()
    const slate = requireId('slate', args.slate)
    const planFile = join(root, 'slates', slate, 'plan.json')
    if (!existsSync(planFile)) throw new Refusal(`dispatch admission: missing owner plan for slate ${slate}`)
    return withMutex(planFile, () => laneInit(args))
  }
  if (command === 'directive-state') return directiveStateCommand(parseFlags(rest, new Set(['run-id']), new Set()))
  if (command === 'integration-review-capture') return captureIntegrationReviewAuthority(parseFlags(rest))
  if (command === 'settle-retained-review') {
    return settleRetainedReview(parseFlags(rest, new Set(['slate', 'session', 'owner-token', 'run-id', 'reason', 'parent-authority-digest', 'at']), new Set()))
  }
  if (command === 'revoke-upward-override') {
    return recordMutation(command, parseScopeFlags(parseFlags(rest, new Set([...VALUE_FLAGS, 'grant-at']))))
  }
  if (command === 'upward-override') {
    // Accept --rigor for existing callers. Only the run's retained rigor governs.
    const args = parseScopeFlags(parseFlags(rest, new Set([...VALUE_FLAGS, 'repo-root', 'exit-engine', 'rigor', 'merge-base-policy']),
      new Set(['merge-base-policy-absent'])))
    if (!args.policy) throw new UsageError('--policy is required')
    if ((args['merge-base-policy'] !== undefined) === Boolean(args['merge-base-policy-absent'])) {
      throw new UsageError('supply exactly one of --merge-base-policy or --merge-base-policy-absent')
    }
    if (args['merge-base-policy'] === '') throw new UsageError('--merge-base-policy requires a non-empty file path')
    if (args['repo-root']) process.chdir(args['repo-root'])
    return recordMutation(command, args)
  }
  if (command === 'takeover' || command === 'takeover-promote') {
    return takeoverMutation(command, parseFlags(rest, VALUE_FLAGS, new Set(['check'])))
  }
  if (command === 'promote') {
    const args = parseScopeFlags(parseFlags(rest, VALUE_FLAGS, new Set(['check'])))
    return recordMutation(command, args, { check: args.check === true })
  }
  if (Object.hasOwn(SIDE_EFFECTS, command ?? '')) return sideEffectWrite(command, parseFlags(rest))
  if (!Object.hasOwn(MUTATORS, command ?? '')) {
    throw new UsageError('run-record.mjs escaped-defect|transition|directive|directive-state|recover-remediation|authorize-cap|upward-override|revoke-upward-override|intervention|integration-review-capture|settle-retained-review|bind-pr|promote|close|prune [--dry-run] [--repo-root DIR]|solo-init|lane-init|receipt|slot-failure|adjudicate|ledger|lock … (see the header)')
  }
  return recordMutation(command, parseScopeFlags(parseFlags(rest, VALUE_FLAGS, BOOLEAN_FLAGS, new Set(['finder-state']))))
}

if (process.argv[1] && existsSync(process.argv[1]) && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url))) runCli(main)
