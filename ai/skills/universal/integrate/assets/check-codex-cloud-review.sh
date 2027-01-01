#!/usr/bin/env bash
# Persist and classify current-head Codex cloud-review evidence.
#
# This helper never writes to GitHub. The caller owns the explicit
# `@codex review` comment between `reserve` and `attach`.
# Run owners may compose this protocol with sibling drive-codex-cycle.sh,
# which captures authority around the broker trigger and terminal check.
# Its --state is under the target clone's common Git directory; this checker
# continues to accept an explicit state path for legacy checkout-local callers.
#
# Exit codes from `check` and the shared freshness preflight:
#   0  clean
#   10 findings
#   11 pending
#   12 retry (attempt 1 timed out)
#   13 escalate (attempt 2 timed out)
#   14 PR no longer open — GitHub answered and the PR is MERGED or CLOSED;
#      terminal for the whole shepherd stage, never a wait-and-retry
#   15 quota exhausted — the reviewer answered that it will NOT review this
#      head: the finder replied to the trigger that its code-review usage
#      limit is spent (harmon-devkit#573). Terminal non-result, never clean
#      and never findings. Stop and report the blocker, naming the reset time
#      where the reply carried one. Both `reserve --attempt 2` AND a fresh
#      `--attempt 1` on the same head are refused — the one bounded
#      re-trigger must not be spent on a reviewer that already said no, and
#      there is deliberately no second same-head reservation route. So this
#      head is not reviewable through this helper again: push a new commit,
#      or have an operator remove this state file. A safe recovery route is
#      carried in #1115.
#   16 transient read — an evidence READ failed (harmon-devkit#508). Distinct
#      from 12/13, which mean the reviewer's window elapsed with no verdict:
#      nothing here says anything about the reviewer, so the caller retries
#      the READ rather than the reviewer cycle, and a gate maps it to
#      indeterminate-with-reason rather than to a not-clean failure. During
#      `check`, transient base-SHA freshness and terminal base-proof read
#      failures also exit 16; malformed base-proof payloads are indeterminate
#      (2), and failures under other subcommands exit 2.
#   17 not carried — `carry` only (harmon-init#752). The previously reviewed
#      clean verdict could not be shown to attest this head, so a fresh cycle
#      is required: reserve and trigger exactly as before. A normal negative
#      answer, never an error, and every fail-closed path in `carry` lands
#      here with its reason rather than on 2.
#   19 stale checkout — the checkout HEAD is an ancestor of the PR base and
#      the base contains a newer vendored integrate/dev-flow-support asset.
#      Run from a current checkout. For `reserve`, no reservation was made
#      and no trigger may be posted. Other subcommands refuse before reading
#      command-specific evidence or changing persisted state.
#   2  indeterminate — malformed, changed head, usage error, or a
#      current-head verdict whose shape cannot be classified
#
# 15, 16 and 17 are ADDITIONS: 0/10/11/12/13/14/2 keep their exact meanings, so
# a caller pinned to the older contract still reads every code it knew — and 17
# is reachable only from a subcommand that contract has never called. 18 below
# is different: `reserve`, which that contract does call, can now return it
# where a lag used to be exit 2, which is safe for any caller that treats a
# non-zero `reserve` as "post no trigger" (every documented recipe does).
# 19 is the shared freshness preflight's definite stale-ancestor refusal;
# a transient base-SHA read during `check` exits 16, while other indeterminate
# freshness remains exit 2; no state or trigger is written.
#
# `reserve` adds one code of its own (harmon-devkit#1189):
#   18 head lagging — after waiting CODEX_RESERVE_HEAD_WAIT_SEC (default 30,
#      at most 120, polling every CODEX_RESERVE_HEAD_POLL_SEC, default 2)
#      GitHub still reports a PREDECESSOR of the requested head. Nothing was
#      reserved and no trigger may be posted: re-run `reserve` once, and if it
#      exits 18 again, report a blocker. A head that differs any other way —
#      rewritten or superseded, or ancestry that cannot be read — stays exit
#      2, "PR head changed before reservation: … head rewritten or
#      superseded": never retry it against the same head.
#
# `settle` records the disposition of a finding that lives OUTSIDE an
# inline thread — a top-level conversation comment or a review body — because
# those two surfaces carry no reply linkage, so the in-thread adjudication path
# can never reach them and `check` would report `findings` for them forever.
# Its domain is everything `check` blocks on (`verdict_class == "findings"`),
# not only badged bodies: a body misread as a finding must stay answerable, or
# the misread strands the head instead of costing one recorded disposition.
#
# `reserve` creates the state a cycle runs on; `reap` is the other half of that
# lifecycle. Nothing else removes a state file — a shepherded PR is still open
# when its session stops, so a cycle can never reap its own state, and without
# a sweep the directory grows by one file per PR forever. `reap` exits 0 for a
# completed sweep whatever it found — kept and skipped entries are results, not
# failures, so a caller can run it unconditionally — and 2 only when it cannot
# complete a sweep at all (usage error, unusable root).

set -euo pipefail

# One interval bounds delayed trigger writes and local/server clock skew.
RELEASE_MARGIN_SEC=600

usage() {
    cat >&2 <<'EOF'
Usage:
  check-codex-cloud-review.sh release --state FILE --note REASON
  check-codex-cloud-review.sh settle-reservation --state FILE --note REASON
  check-codex-cloud-review.sh reserve --state FILE --repo OWNER/REPO --pr N --head SHA --attempt 1|2 [--finder SLUG]
                                     [--previous-head SHA] [--run-id ID]
                                     [--integration-cap N] [--integration-exempt-cap N] [--record DIR]
                                     [--review-trigger after-ci|with-push|after-ci-first] [--remediation N]
  check-codex-cloud-review.sh trigger-timing --review-trigger after-ci|with-push|after-ci-first --remediation N
  check-codex-cloud-review.sh attach --state FILE --trigger-id N [--reservation-id ID]
  check-codex-cloud-review.sh attach --state FILE --requested-at ISO8601
  check-codex-cloud-review.sh carry --state FILE --head SHA [--run-id ID] [--record DIR] [--repo-dir DIR]
  check-codex-cloud-review.sh check --state FILE [--actor-id N] [--actor-login LOGIN] [--timeout-min N] [--now ISO8601]
                                   [--run-id ID] [--repo-dir DIR] [--read-only]
  check-codex-cloud-review.sh ci-split --state FILE --run-id ID
  check-codex-cloud-review.sh settle --state FILE --actor-id N --surface comment|review --id N --disposition declined|filed --note TEXT [--covers N] [--now ISO8601]
  check-codex-cloud-review.sh show --state FILE
  check-codex-cloud-review.sh reap --root DIR [--budget-sec N]

When --finder is given on reserve, actor identity and verdict classification
are driven by the finder's profile in the trusted registry (C1-C3).

`reserve` classifies each new cycle as charged or exempt against the two
ceilings (harmon-init#1326) and keeps the running totals in state as
`charged_cycles` / `exempt_cycles`. A cycle is exempt only when the previously
reviewed head is an ancestor of this one AND the new commits changed no file
the PR has under review — a base merge that re-reads identical code.
Everything else, including anything that cannot be established, is charged.

The previously reviewed head is taken from PERSISTED STATE, never from a
caller: a caller free to name any SHA could otherwise skip past a fix commit
and manufacture an exemption. `--previous-head` is therefore optional and
purely confirmatory — supply it to have the reservation refuse rather than
proceed if your idea of the last reviewed head disagrees with the record.

--record DIR supplies run.json cap_authorizations, bound to --run-id, and
the resolved policy.json for Codex. Contiguous integration authorizations
never raise an explicit Codex budget or the exempt ceiling, or enable cap 0.

--integration-cap and --integration-exempt-cap make `reserve` REFUSE a cycle
that would exceed the ceiling it belongs to. A ceiling checked only by the
readiness gate is checked after the review has already run, since the trigger
is posted immediately after the reservation; this is the last point at which
the spend can still be prevented. Omit them and the reservation proceeds, with
the gate as the only backstop.

--run-id scopes the totals to one run. The state file outlives the run that
wrote it, so a second run against the same PR would otherwise inherit the
first run's spend; naming a different run starts the totals again.

--review-trigger records the resolved [stage.integration].review_trigger on
the cycle (harmon-devkit#1376), and attempt 2 refuses a value its attempt 1
was not reserved under. It decides WHEN a review is requested: under
`with-push` and `after-ci-first` a review can be requested before CI on its
head concludes. `reserve` reads no CI; it records the declared exempt ceiling
and the cycle's EFFECTIVE order — the `trigger-timing` order for the trigger
and --remediation (remediation pushes so far) — so `check` can settle the
charge (harmon-devkit#1406). An after-ci-first cycle reserved without
--remediation records `after-ci`; attempt 2 may only restate the order.

`check --run-id` settles that charge each time it reaches a terminal result
(clean or findings) for a cycle whose effective order was `with-push` and
that `reserve` charged: when the newest run of some workflow of this PR on the
cycle head concluded `failure` and no newest run is pending, the cycle moves
from `charged_cycles` to `exempt_cycles` (if the recorded exempt ceiling has
room), and when that no longer holds — a flaky failure re-run to green — it
moves back. Only this PR's runs count: a pull_request run naming exactly this
PR (or, naming none, on its head branch AND head repository), and any other
event's run on its head branch AND head repository. A run naming this PR among
others keeps the head charged; anything unreadable, pending, cancelled or
otherwise not `failure` charges. An after-ci order, a carried cycle and a
base-merge exemption are never touched, and an unscoped `check` settles
nothing.

`check --read-only` writes nothing at all — the readiness gate's recheck. It
records no reviewed marker, adopts no timeout, records no quota answer and
settles no charge. `ci-split` prints `{recorded, settled, detail}`: the split
the state records and the split the latest CI evidence implies, read-only, so
the gate can refuse a state whose charge is not settled.

`trigger-timing` answers WHEN this cycle's review is requested, for the
recorded value and the number of remediation (integration-stage fix) pushes
made so far: `after-ci` waits for CI green on every head, `with-push` requests
with every push, and `after-ci-first` waits on the PR's first head (no
remediation push yet) and requests with the push after that. It reads and
writes nothing and prints `{review_trigger, remediation, order}` where order
is `after-ci` or `with-push`.

`release --state FILE --note REASON` recovers a reserved cycle whose trigger
was never attempted by the broker. It requires a recorded false POST-intent
marker, a reservation at least 10 minutes old by the local clock and a live,
complete comment read proving no matching trigger exists at or after
reserved_at minus 10 minutes, by any author. RELEASE_MARGIN_SEC=600 governs
both the minimum age and fixed skew margin. A failed broker POST has recorded
intent and cannot be refunded by release. Attached triggers and indeterminate reads refuse. An outside POST
that remains invisible beyond the margin is not excluded by this evidence.
It records the old head, reserved_at and reason in superseded_reservations,
refunds the charge taken by an untriggered first attempt in both the counters
and the run-spend sidecar, and marks the reservation released. Releasing an
unused retry refunds nothing: attempt 1 already ran. A following reserve
begins at attempt 1 and charges normally. If the final sidecar rename fails,
preserve the released state: the next successful reserve for the same run reads
its counters and rewrites the sidecar. A replacement reserve's retained
authority must identify the released predecessor, but unlike the release debt
check it does not require the replacement timestamp to follow the release.
Never delete state to recover a refused release.

`settle-reservation --state FILE --note REASON` handles an untriggered Codex
reservation with recorded POST intent when the open PR head has moved. It
records the old head as spent without refunding the charge or posting a trigger;
it is not evidence of a completed review. An unreadable or unchanged head
refuses settlement. The spent head remains refused while its state file exists.

`carry` (harmon-init#752) answers one question before a cycle is reserved:
does the previously reviewed clean verdict still attest THIS head? It does
when the head advanced by a base merge that left the reviewed change
byte-identical — the case a fresh cycle re-attests the same bytes at the cost
of a full reviewer window. Identity is a digest of the PR's own three-dot diff
TEXT, computed twice from IMMUTABLE commit SHAs: once for the reviewed head
against the base recorded for its verdict, once for the new head against the
base GitHub reports now. Equal ids carry the verdict; anything else, including
anything that cannot be established, requires a fresh cycle. It reads local git
only — no reconstruction of what a reviewer saw from the API — and writes no
GitHub state. (It is deliberately NOT `git patch-id`, which ignores hunk
offsets and collides on a relocated identical edit; see `change_identity`.)

A carry does not move the cycle. The state's head, trigger, request time and
settlements all stay exactly where they were; the record simply adds that this
cycle's verdict ALSO attests a later head. Everything downstream therefore
keeps working on the cycle it always worked on: `settle` still binds to the
commit a reviewer read, and `check` still runs the one evidence scan it always
ran — against that same cycle — so a finding landing on the reviewed head
after the carry blocks exactly as it would have without one. What the carry
removes is the second REVIEW, never the second look. Before reading evidence
`check` validates only the carry record's SHAPE; it re-derives the identity in
`emit`, immediately before any verdict, so no interval exists between the proof
and the answer it licenses.

  exit 0   carried: state now attests this head, no cycle was spent, and
           `check` will re-derive the same proof rather than trust the record.
  exit 17  not carried: reserve and trigger a cycle exactly as before. This is
           a normal negative answer, not an error, and every fail-closed path
           that leaves the PR open lands here with its reason.
  exit 14  the PR is MERGED or CLOSED: the stage is over. Stop — do not
           reserve, trigger, or poll.
  exit 2   usage error or unreadable state.

--repo-dir names the checkout `carry` (and a later `check` re-verifying it)
computes identities in; it defaults to the working directory. The identity is
taken between named commits and never against the index or the working tree,
so an unstaged edit cannot influence it.

`check` exits 0 clean, 10 findings, 11 pending, 12 retry, 13 escalate,
14 PR no longer open, 15 quota exhausted, 16 transient read,
19 stale asset checkout, 2 indeterminate. Exit 19 is a blocker from the
shared freshness check: update the checkout to the PR base or newer (fetch
and fast-forward) before driving the cycle. Exit 15 is terminal for the HEAD, not just the cycle: no
same-head reservation is accepted afterwards, so recovery is a new commit or
an operator removing the state file (see #1115). Exit 14 means GitHub answered and
the PR is MERGED or CLOSED: terminal for the whole shepherd stage — stop,
never wait, re-run, or re-trigger. A PR fetch that FAILS is exit 16, a
transient READ failure — retry the read, not the reviewer cycle; only a
non-open answer is 14. Exit 15 means the finder answered that its review
quota is spent. It is terminal for the HEAD, not just the cycle: `reserve
--attempt 2` is refused, and so is a fresh `--attempt 1` on the same head, so
nothing re-reviews that commit through this helper. Recover by pushing a new
commit, or have an operator remove the cycle state file
(`git rev-parse --git-path integrate-codex/<owner>/<repo>/<n>.json`).
A safe recovery route is carried in #1115.
`reserve` and `attach` refuse a non-open PR outright,
exit 2 with a reason naming the reported state.

`reserve` waits up to CODEX_RESERVE_HEAD_WAIT_SEC seconds (default 30, at most
120 — a larger value is exit 2) for the PR head GitHub reports to reach --head,
because GitHub lags a push by a few seconds; it re-reads every
CODEX_RESERVE_HEAD_POLL_SEC seconds (default 2; 0 is accepted for tests only
and busy-polls; a poll never sleeps past the remaining wait; both values are
at most three digits, a longer one is exit 2 before any lock). Each GitHub read
during the wait, and the ancestry read after it, is bounded by the remaining
wait (at least 5 seconds), so the lock is held for about the wait plus one
short read. Still behind after that — GitHub reports a predecessor of
--head — is exit 18: nothing was reserved; re-run reserve once, and if it
exits 18 again, report a blocker. Any other difference (the head rewritten or
superseded, or unreadable ancestry) is exit 2: never retry it against the same
head. On ANY non-zero exit from reserve, do not post the trigger. `attach`
re-checks the head strictly and never waits.

State locks are never reclaimed automatically. On lock-held, inspect the
reported PID and age; removing a lock directory is an explicit human recovery
action performed outside this helper. On lock-inaccessible, inspect the
reported path and error class; resolve directory access permissions manually.
Neither path routes around a lock.
EOF
    exit 2
}

die() {
    printf 'codex-cloud-review: %s\n' "$*" >&2
    exit 2
}

need() {
    command -v "$1" >/dev/null 2>&1 || die "$1 is required"
}

need gh
need jq

timeout_bin=
if command -v timeout >/dev/null 2>&1; then
    timeout_bin=timeout
elif command -v gtimeout >/dev/null 2>&1; then
    timeout_bin=gtimeout
else
    die "GNU timeout is required (coreutils; gtimeout on macOS)"
fi

command_name="${1:-}"
[ -n "$command_name" ] || usage
shift

state_file=
root_dir=
repo=
pr=
head=
attempt=
trigger_id=
reservation_id_arg=
reservation_id_set=0
actor_id=
actor_login='chatgpt-codex-connector[bot]'
timeout_min=15
timeout_min_set=0
timeout_min_adopted=0
# Per-call cap on run_gh, set only inside `reserve`'s head wait.
gh_call_timeout_cap=
now=
surface=
target_id=
disposition=
note=
covers=
lock_dir=
reap_entries=
reap_lock=
reap_budget_sec=60
reap_deadline_epoch=
finder_slug=
previous_head=
run_id=
record_dir=
# harmon-init#752: the checkout `carry` computes patch identities in. Every
# identity is taken between two named commits, so this directory supplies the
# object database and nothing else — the index and the working tree are never
# read.
repo_dir=.
integration_cap=
integration_exempt_cap=
review_trigger=
remediation=
# harmon-devkit#1406: `check --read-only` (the readiness gate's recheck) and
# `ci-split` write nothing — no timeout adoption, no quota record, no reviewed
# marker, no CI settlement.
read_only=0
requested_at_arg=
# harmon-devkit#573: the finder's usage-limit reply, once `check` has seen it.
# Empty until the comment surface has actually been fetched and scanned, which
# is what keeps the pre-evidence failure paths behaving exactly as before.
quota_comment_id=
quota_detected_at=
quota_reset_at=
# harmon-devkit#655: whether the current attempt's trigger still carries the
# finder's pending reaction (👀). Empty/0 until the reaction surface has been
# fetched, for the same reason.
pending_reaction_live=0
# harmon-devkit#573: the reset time a usage-limit reply may carry. Since
# challenge round 2 deleted the reset-time carve-out, NO CONTROL FLOW READS
# THIS — it is context for the human reading the blocker and nothing else, and
# it must stay that way: the head accepts no further reservation whatever the
# reset time says, so branching on it again would rebuild exactly the
# carve-out that round 2 removed (findings `challenge-r2-codex-adversarial-5`
# and `-6`). It is still extracted and persisted because "the quota resets at
# X" is genuinely useful to whoever decides when a fresh push is worth making.
# The recovery route itself is carried in #1115.
# harmon-devkit#655: the hard ceiling a live pending reaction may extend the
# attempt window to, measured from the trigger. A reviewer that is visibly
# working is not absent, but it cannot hold a PR open forever either.
eyes_ceiling_min=30

while [ "$#" -gt 0 ]; do
    case "$1" in
    --state | --root | --repo | --pr | --head | --attempt | --trigger-id | --reservation-id | --actor-id | --actor-login | --timeout-min | --budget-sec | --now | --surface | --id | --disposition | --note | --covers | --finder | --requested-at | --previous-head | --run-id | --record | --integration-cap | --integration-exempt-cap | --review-trigger | --remediation | --repo-dir)
        [ "$#" -ge 2 ] || usage
        case "$1" in
        --state) state_file=$2 ;;
        --root) root_dir=$2 ;;
        --repo) repo=$2 ;;
        --pr) pr=$2 ;;
        --head) head=$2 ;;
        --attempt) attempt=$2 ;;
        --trigger-id) trigger_id=$2 ;;
        --reservation-id)
            reservation_id_arg=$2
            reservation_id_set=1
            ;;
        --actor-id) actor_id=$2 ;;
        --actor-login) actor_login=$2 ;;
        --finder) finder_slug=$2 ;;
        --previous-head) previous_head=$2 ;;
        --run-id) run_id=$2 ;;
        --repo-dir) repo_dir=$2 ;;
        --record) record_dir=$2 ;;
        --integration-cap) integration_cap=$2 ;;
        --integration-exempt-cap) integration_exempt_cap=$2 ;;
        --review-trigger) review_trigger=$2 ;;
        --remediation) remediation=$2 ;;
        --requested-at) requested_at_arg=$2 ;;
        --timeout-min)
            timeout_min=$2
            timeout_min_set=1
            ;;
        --budget-sec) reap_budget_sec=$2 ;;
        --now) now=$2 ;;
        --surface) surface=$2 ;;
        --id) target_id=$2 ;;
        --disposition) disposition=$2 ;;
        --covers) covers=$2 ;;
        --note) note=$2 ;;
        esac
        shift 2
        ;;
    --read-only)
        read_only=1
        shift
        ;;
    *) usage ;;
    esac
done
[ "$read_only" = 0 ] || [ "$command_name" = check ] ||
    die "--read-only applies only to check (ci-split is always read-only)"

# `reap` sweeps a directory rather than operating on one state file, so the
# required argument differs by subcommand. An unknown command falls through to
# the `*)` arm of the dispatch below, which is `usage` anyway.
case "$command_name" in
reap) [ -n "$root_dir" ] || usage ;;
trigger-timing) ;;
*) [ -n "$state_file" ] || usage ;;
esac
valid_repo() {
    grep -Eq '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' <<<"$1"
}

valid_uint() {
    grep -Eq '^[1-9][0-9]*$' <<<"$1"
}

# A cycle counter is legitimately 0 before anything is spent, so it needs the
# zero-permitting form rather than valid_uint's positive one.
valid_uint_or_zero() {
    grep -Eq '^(0|[1-9][0-9]*)$' <<<"$1"
}

valid_sha() {
    grep -Eq '^[0-9a-fA-F]{40}$' <<<"$1"
}

valid_slug() {
    grep -Eq '^[a-z0-9]([a-z0-9-]*[a-z0-9])?$' <<<"$1"
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=asset-freshness.sh
. "$SCRIPT_DIR/asset-freshness.sh"
# shellcheck source=gh-write-broker.sh
. "$SCRIPT_DIR/gh-write-broker.sh"

checker_write_state() {
    write_state "$1" "$2" || die "cannot write state file: $1"
}

visible_trigger_floor() {
    local floor_repo=$1 floor_pr=$2 carried_floor=$3 comments
    comments=$(run_gh api --paginate --slurp "repos/$floor_repo/issues/$floor_pr/comments?per_page=100") ||
        die "cannot read existing triggers"
    reservation_trigger_candidates '1970-01-01T00:00:00Z' <<<"$comments" |
        jq -er --argjson carried "$carried_floor" \
            '[.[].id] + [($carried // 0)] | max' ||
        die "cannot classify existing triggers"
}

valid_time() {
    grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$' <<<"$1"
}

# Challenge round 1, item A (2026-09-20, confirmed P1): `--now` is validated
# HERE, once, before any command runs — not inside the functions that consume
# it. Those validations happen only after the first GitHub read, and one of
# them (`clock_epoch`, for the harmon-devkit#737 fetch budget) is called from
# inside a command substitution, where `die` kills the subshell rather than the
# script: `current_epoch=$(clock_epoch) || return 1` then made `run_gh` fail,
# `provider_head` fail, and the caller report **exit 16** (a transient read).
# A permanent usage error therefore rendered as the one exit class with no
# escalation path — the gate repeats the read and the integrator poll loop
# treats it like `11`, so a malformed flag would be retried forever instead of
# being reported.
#
# `injected_now_epoch` is resolved once here too, so no consumer needs to shell
# out per call and no arithmetic path can fail mid-read. A parse failure at
# this point is a startup `die` (exit 2), which is what a bad argument deserves.
injected_now_epoch=
if [ -n "$now" ]; then
    valid_time "$now" || die "--now must be an ISO-8601 UTC second"
    injected_now_epoch=$(jq -nr --arg value "$now" '$value | fromdateiso8601') ||
        die "--now is not a resolvable instant: $now"
fi

# harmon-devkit#223: the timeout governing an attempt cycle used to live only
# in whatever `--timeout-min` a caller happened to pass, so `check
# --timeout-min 10` could return `retry` after ten minutes while the
# documented attempt-2 `reserve` — which takes no timeout of its own — was
# still enforcing the 15-minute default window for another five. The fix
# distinguishes ABSENCE (no command has ever chosen a timeout for this cycle)
# from a PERSISTED CHOICE (one has), and only the latter is authoritative:
#
#   - persisted is a number: that value governs. An explicit --timeout-min
#     that disagrees is a usage error (a second vote), not a silent switch.
#   - persisted is absent/null and --timeout-min was NOT passed: fall back to
#     the unmodified 15-minute default, unpersisted — still no choice made.
#   - persisted is absent/null and --timeout-min WAS passed: ADOPT it. This
#     is the documented convention itself — `reserve` (no flag) followed by
#     `check --timeout-min 10` must keep working, so the first explicit value
#     any command supplies for an otherwise-undecided cycle becomes that
#     cycle's timeout from here on. The caller persists the adoption
#     (`timeout_min_adopted=1` signals it must write `.timeout_min` back)
#     rather than this function, because writing state requires the caller's
#     already-held lock and read state file.
#
# Adopting is safe to do retroactively (not just before any `check` has run)
# because nothing about a `check` verdict is durable: every command
# re-derives `elapsed` from `requested_at` and `timeout_min` fresh, on its own
# invocation, against the real clock. There is no cached "attempt 1 timed
# out" decision anywhere in state for a later adoption to contradict — only
# `requested_at` (fixed at attachment) and `timeout_min` (this cycle's
# budget) are persisted, and adoption keeps those two mutually consistent for
# every command that reads them afterward. The one case that DOES get a
# second vote is two conflicting EXPLICIT flags — that is not absence
# resolving, it is genuine disagreement about the cycle's timeout, so it
# stays a `die`.
#
# `$1` is the raw `.timeout_min` from the state file: empty both for state
# written before this field existed (no key at all) and for a cycle that has
# never had an explicit choice adopted into it (the key is present as JSON
# `null`) — `jq -r '.timeout_min // empty'` collapses both to the empty
# string, and this function treats them identically, which is the point:
# neither has made a durable choice yet.
resolve_timeout_min() {
    persisted=$1
    timeout_min_adopted=0
    if [ -n "$persisted" ]; then
        valid_uint "$persisted" ||
            die "state has an invalid timeout_min: $persisted"
        # harmon-devkit#223: canonicalize both sides to base-10 before
        # comparing or persisting. `valid_uint`'s `[1-9][0-9]*` pattern
        # already forbids a leading zero on the EXPLICIT flag, and jq already
        # normalizes one out of a value it reads back from JSON, so neither
        # side can carry one into this function today — but a string
        # equality test comparing "10" against a differently-spelled-but-equal
        # value would falsely conflict if that ever changed (a looser regex,
        # a different jq, a hand-edited state file), and forcing `$((10#x))`
        # is cheap insurance against relying on that staying true. `10#` (not
        # a bare `-eq`) matters here specifically because bash arithmetic
        # treats an actual leading zero as OCTAL — `[ 010 -eq 8 ]` is true —
        # so an unguarded `-eq` would silently compare the wrong canonical
        # number instead of failing safe.
        persisted=$((10#$persisted))
        if [ "$timeout_min_set" = 1 ]; then
            explicit=$((10#$timeout_min))
            [ "$explicit" -eq "$persisted" ] ||
                die "--timeout-min $timeout_min conflicts with the ${persisted}-minute timeout already persisted for this attempt cycle"
        fi
        timeout_min=$persisted
    elif [ "$timeout_min_set" = 1 ]; then
        # $timeout_min already holds the explicit flag's value from arg
        # parsing; canonicalize it for the same reason as above before the
        # caller persists it.
        timeout_min=$((10#$timeout_min))
        timeout_min_adopted=1
    else
        timeout_min=15
    fi
}

# Persists an adoption `resolve_timeout_min` flagged via `timeout_min_adopted`.
# Must run inside the caller's existing state lock, after `resolve_timeout_min`
# and before any command relying on `timeout_min` returns — an adoption that
# is never written back would silently revert to "undecided" on the next
# invocation, reopening the inconsistent-windows bug this whole change exists
# to close.
persist_adopted_timeout() {
    [ "$read_only" = 0 ] || return 0
    [ "$timeout_min_adopted" = 1 ] || return 0
    payload=$(jq --argjson timeout_min "$timeout_min" \
        '.version = 2 | .timeout_min = $timeout_min' "$state_file")
    checker_write_state "$state_file" "$payload"
}

now_utc() {
    if [ -n "$now" ]; then
        valid_time "$now" || die "--now must be an ISO-8601 UTC second"
        printf '%s' "$now"
    else
        date -u '+%Y-%m-%dT%H:%M:%SZ'
    fi
}

# harmon-devkit#737 defect 2: the per-call fetch budget is computed against
# the cycle's reservation, and it used the real wall clock for "now" while
# every other time comparison in this helper honours `--now`. After a long
# adjudication between `attach` and `check`, wall clock had already passed
# the window, so `run_gh` clamped every request to one second and a review
# that was unchanged and fully answered read as absent — `retry`/`pending`
# for evidence that was sitting right there. The lane's workaround was to
# reserve attempt 2 purely to buy a fresh budget, which posted a redundant
# trigger.
#
# One clock for the whole invocation is the fix: when `--now` is supplied it
# is authoritative for the budget exactly as it already is for `bounded_wait`
# and `require_latest_window_elapsed`, so an injected clock makes the budget
# reproducible instead of decaying in real time. Without `--now` this is the
# unchanged `date -u '+%s'`.
# Called from inside a command substitution, so it must never `die`: item A
# above resolved and validated the injected clock at startup precisely so this
# function is a pure echo with no failure mode of its own.
clock_epoch() {
    if [ -n "$injected_now_epoch" ]; then
        printf '%s' "$injected_now_epoch"
    else
        date -u '+%s'
    fi
}

# A disposition is recorded against the exact text it answered, so an edited
# finding stops being settled. The body is hashed in its JSON-ENCODED form:
# command substitution strips trailing newlines, and the encoded string keeps
# them (and every other whitespace edit) inside the value being hashed. The
# edit timestamp rides along where the surface exposes one — reviews expose
# only `submitted_at`, so for them the body hash is the whole of the evidence.
# `cksum` rather than a digest tool: it is POSIX, ships everywhere this helper
# already runs, and this is change detection between two co-operating reads of
# the same API, not a defence against a forged body.
content_fingerprint() {
    body_json=$1
    edited_at=$2
    body_sum=$(printf '%s' "$body_json" | cksum | tr ' ' '-') ||
        die "cannot fingerprint a review body"
    printf '%s|%s' "$edited_at" "$body_sum"
}

# Fetch the PR and print its head SHA, distinguishing three outcomes the
# callers must never conflate (harmon-devkit#389: piping the fetch into
# `jq 'select(.state == "OPEN")'` made "the PR merged mid-cycle" exit
# identically to "the fetch failed", so `check` routed an externally
# merged PR to `bounded_wait` and polled out the rest of its window on a
# dead PR):
#   0 — the PR is OPEN; its headRefOid is on stdout.
#   3 — GitHub answered and the PR is NOT open; the reported state
#       (MERGED/CLOSED) is on stdout. Terminal, never a wait-and-retry.
#   1 — the fetch failed or returned an unusable payload. Transient; `check`
#       routes this to `transient_read_failure` (exit 16, harmon-devkit#508),
#       `reserve`/`attach` still `die`. What it must never become is a
#       window-elapsed retry: the read said nothing about the reviewer.
# Always called via command substitution, so stdout carries the head (rc 0)
# or the non-open state (rc 3) and nothing leaks into the caller's scope.
provider_head() {
    provider_payload=$(run_gh pr view "$1" --repo "$2" \
        --json headRefOid,state) || return 1
    provider_state=$(printf '%s' "$provider_payload" |
        jq -er 'select(type == "object") | .state |
            select(type == "string" and . != "")') || return 1
    if [ "$provider_state" != "OPEN" ]; then
        printf '%s' "$provider_state"
        return 3
    fi
    printf '%s' "$provider_payload" |
        jq -er '.headRefOid | select(type == "string" and . != "")' ||
        return 1
}

run_gh() {
    call_timeout=60
    window_anchor=${state_requested:-${state_reserved:-}}
    # The review window bounds only an in-window attachment. Evidence reads
    # and recovery (including release and late attach) always retain the normal
    # per-call budget; elapsed reviewer time is not a network deadline.
    if [ "$command_name" = attach ] && [ -n "$window_anchor" ] && valid_time "$window_anchor"; then
        anchor_epoch=$(jq -nr --arg value "$window_anchor" '$value | fromdateiso8601') || return 1
        current_epoch=$(clock_epoch) || return 1
        remaining=$((anchor_epoch + timeout_min * 60 - current_epoch))
        if [ "$remaining" -gt 0 ] && [ "$remaining" -lt "$call_timeout" ]; then
            call_timeout=$remaining
        fi
    elif [ -n "${reap_deadline_epoch:-}" ]; then
        # A sweep has no reservation to budget against, so without this every
        # call would get the flat 60s and a sequential sweep of N entries could
        # spend N minutes before the work that matters begins.
        remaining=$((reap_deadline_epoch - $(date -u '+%s')))
        if [ "$remaining" -le 0 ]; then
            call_timeout=1
        elif [ "$remaining" -lt "$call_timeout" ]; then
            call_timeout=$remaining
        fi
    fi
    # `reserve`'s head wait holds the state lock, so its reads are bounded by
    # the wait rather than the flat per-call budget (harmon-devkit#1212,
    # Codex thread 4117865230): an unset cap leaves every other call as is.
    if [ -n "${gh_call_timeout_cap:-}" ] &&
        [ "$gh_call_timeout_cap" -lt "$call_timeout" ]; then
        call_timeout=$gh_call_timeout_cap
    fi
    bounded_gh_call "$timeout_bin" "$call_timeout" gh "$@"
}

# Sets the per-call cap for the next `reserve` head-wait read: the wait left,
# never below RESERVE_HEAD_READ_FLOOR_SEC.
reserve_clamp_read() {
    gh_call_timeout_cap=$((head_wait_sec - (SECONDS - head_wait_started)))
    [ "$gh_call_timeout_cap" -ge "$RESERVE_HEAD_READ_FLOOR_SEC" ] ||
        gh_call_timeout_cap=$RESERVE_HEAD_READ_FLOOR_SEC
}

# harmon-init#752 — the change identity a carried verdict rests on.
#
# The PR's reviewed artifact is its three-dot diff (`base...head`), which is
# exactly what GitHub renders and what the cloud reviewer reads. Two heads
# whose three-dot diffs are the same text ARE the same change, so a verdict
# about one is a verdict about the other. That is the whole carry-forward
# argument, and it is why the mechanism is local git rather than an API
# reconstruction of what the reviewer saw: both inputs are immutable commit
# SHAs, and git answers from the object database.
#
# The identity is a digest of the CANONICAL DIFF TEXT, not `git patch-id`.
#
# Challenge round 1, finding `challenge-r1-codex-adversarial-1` (confirmed P1,
# REPRODUCED): `git patch-id` deliberately ignores hunk offsets, so it collides
# on a hunk RELOCATED between two regions whose context lines are identical —
# which is exactly what a conflict resolution can do to a reviewed edit. A
# fixture with two byte-identical stanzas produces two different trees and one
# patch id:
#
#     first-anchor  id: 0ebecfe39dfcd94a8b1e857f41c8bdd9d6d08cf3
#     second-anchor id: 0ebecfe39dfcd94a8b1e857f41c8bdd9d6d08cf3   trees equal? NO
#
# `--verbatim` does not help: it governs whitespace, not offsets. Nor does
# `--full-index`, which the earlier design leaned on — the two `index` lines
# above differ and the id is the same, so patch-id is not hashing them. The
# fix is not a better patch-id flag; it is to stop discarding information. The
# diff text already IS the canonical statement of the change, `@@` headers
# included, so hashing it verbatim is both simpler and strictly stronger.
#
# What the flags buy, none of them incidental:
#
#   `--unified=3`, `--no-renames`, `-c diff.algorithm=myers`,
#   `-c diff.indentHeuristic=true`, `-c diff.noprefix=false`,
#   `-c diff.mnemonicPrefix=false`, `-c diff.relative=false`,
#   `-c core.quotePath=true`, `-c diff.srcPrefix=a/`, `-c diff.dstPrefix=b/`,
#   `-c diff.interHunkContext=0`, `-c diff.suppressBlankEmpty=false`,
#   `-O/dev/null` — the knobs that make the same two trees render as different
#   text, pinned because this value is recorded once and re-derived later,
#   possibly in another checkout. Unpinned, drift produces a REFUSAL rather
#   than a false carry, but a refusal costs the cycle the mechanism exists to
#   save and misreports an unchanged change as moved.
#
#   Integration cycle 3 (claude), finding `integration-r3-claude-1` (confirmed
#   P2, REPRODUCED): this comment called the list exhaustive and it was not.
#   `diff.srcPrefix`/`diff.dstPrefix` survive `diff.noprefix=false`,
#   `diff.interHunkContext` fuses hunks and rewrites the `@@` headers,
#   `diff.suppressBlankEmpty` has no flag at all, and `diff.orderFile` reorders
#   the files (overridden by `-O/dev/null`; an EMPTY `diff.orderFile` makes git
#   fail outright). Each changed the hashed text on git 2.55; each is restored
#   by its pin; and all five pins are byte-identical to default output, so no
#   existing change id moves and `algorithm` keeps its `v1`.
#
#   `GIT_ATTR_SOURCE=<empty tree>`, `-c core.attributesFile=/dev/null` —
#   integration cycle 5 (claude), finding `integration-r5-claude-1`: that list
#   was closed over CONFIG KEYS, and attributes are the other input to
#   rendering. They are read from the WORKING TREE, not the commits diffed, so
#   the identity of two immutable SHAs depended on what was checked out.
#   Sourcing attributes from the empty tree removes both that and any
#   branch-shipped `.gitattributes`; `info/attributes` is refused above. On a
#   clean config this is byte-identical to default output. A git older than
#   2.40 ignores the variable: drift there costs a refusal, never a false carry.
#   That is the whole claim — closed over the config keys and attribute sources
#   git documents, not over every future one.
#
#   The `sed` that strips everything after a hunk header's closing `@@` —
#   integration cycle 5 (codex-cloud, attempt 2), finding
#   `integration-r5-codex-cloud-1` (confirmed P2, REPRODUCED): the text after
#   `@@ -a,b +c,d @@` is funcname CONTEXT, chosen by a driver's
#   `diff.<driver>.xfuncname`. Sourcing attributes from the empty tree removes
#   every named driver, but a file with none still uses git's built-in
#   default, and `diff.default.xfuncname` in config still rewrote its headers
#   (reproduced: `@@ … @@ body1` vs `@@ … @@ FUNC main`). No flag disables it,
#   so the representation drops it. Nothing about the change is lost: the
#   offsets, the context lines, and every changed line are kept, and funcname
#   is display text derived from the pre-image. Only a hunk header can start
#   `@@ -` — content lines carry a ` `/`+`/`-` prefix and binary-patch lines
#   a length letter. This moves the bytes `v1` hashes for any hunk with
#   funcname text; no release has shipped `v1`, so its definition is fixed
#   here rather than versioned.
#
#   `--no-ext-diff`, `--no-textconv` — a branch can ship `.gitattributes` and
#   the repository can carry config that routes a file through an external
#   diff driver or a textconv filter. Either would let branch-controlled code
#   decide what the "change" looks like, which is a trust boundary this must
#   not cross. Both are disabled.
#
#   `--binary`, `--full-index` — a binary edit must be visible rather than
#   collapsing to the constant text "Binary files ... differ".
#
#   `--ignore-submodules=none` — a submodule pointer move is a change to the
#   reviewed tree, and the default can hide it.
#
#   `--submodule=short` — integration cycle 3, finding
#   `integration-r3-codex-cloud-3` (confirmed P2, REPRODUCED): `diff.submodule`
#   is a display preference `--full-index` does not override. Under `log` a
#   pointer move renders as `Submodule sub 1111111...2222222`, seven hex digits
#   of each side, so two DIFFERENT pointer moves sharing those prefixes hashed
#   identically and a changed submodule inherited the earlier clean verdict.
#   `short` is the one format that prints both full gitlink IDs.
#
#   `--no-replace-objects` — challenge round 1, finding
#   `challenge-r1-codex-adversarial-5` (confirmed P2): `refs/replace` entries
#   are applied transparently by `cat-file`, `merge-base`, and `diff`, so a
#   checkout carrying one can make an immutable SHA resolve to a synthetic
#   commit — and both the carry and the later re-derivation would reproduce the
#   same synthetic proof. The immutability the whole argument rests on is a
#   property of the object database, so the one feature that overrides it is
#   turned off for every command in this path, and the deprecated grafts file
#   is refused outright since no flag disables it.
#
# Sets change_identity_value on success; change_identity_error and a non-zero
# return otherwise. Every failure is a refusal to prove identity, never a
# claim that the change differs — callers charge a fresh cycle on both.
change_identity() {
    ci_base=$1
    ci_head=$2
    change_identity_value=
    change_identity_error=
    if ! command -v git >/dev/null 2>&1; then
        change_identity_error="git is required to establish a change identity"
        return 1
    fi
    if ! git -C "$repo_dir" rev-parse --git-dir >/dev/null 2>&1; then
        change_identity_error="--repo-dir $repo_dir is not a git checkout, so no change identity can be established"
        return 1
    fi
    # `--no-replace-objects` covers `refs/replace`. Grafts are the older,
    # deprecated form of the same override and no command-line flag disables
    # them, so their presence is a refusal rather than something to work
    # around.
    #
    # Integration cycle 1, finding `integration-r1-codex-cloud-2` (confirmed
    # P2): the path was built from `--git-dir`, which in a LINKED WORKTREE is
    # `.git/worktrees/<name>` — while grafts live in the COMMON directory and
    # git honours them from there. Every agent worktree in this repo is a
    # linked one, so the check was looking in the one place the file never is.
    #
    # Integration cycle 2, finding `integration-r2-claude-1` (confirmed P1,
    # REPRODUCED): the FIX for that was itself inoperative. `--git-path`
    # prints a path relative to the git process's cwd, and in a plain
    # repository that is `.git/info/grafts` — while the `[ -e ]` that follows
    # is evaluated by the SHELL, whose cwd is not `$repo_dir`. Measured with a
    # planted graft and a foreign cwd: MISSED. The linked-worktree fixture
    # passed only because that case happens to return an absolute path — it
    # passed for a reason that does not generalize, exactly like the fixture it
    # replaced. `--path-format=absolute` makes the answer independent of who is
    # asking.
    #
    # Same clause, second half: a `rev-parse` that FAILS used to clear the
    # variable and skip the check, which is a fail-OPEN inside a function whose
    # contract is that every failure is a refusal. It refuses now.
    if ! ci_grafts=$(git -C "$repo_dir" rev-parse --path-format=absolute \
        --git-path info/grafts 2>/dev/null) || [ -z "$ci_grafts" ]; then
        change_identity_error="cannot resolve where $repo_dir keeps info/grafts, so it cannot be shown that commit history is not overridden"
        return 1
    fi
    if [ -e "$ci_grafts" ]; then
        change_identity_error="$ci_grafts exists, so commit history in this checkout is overridden and no SHA is authoritative"
        return 1
    fi
    # Integration cycle 5 (claude), finding `integration-r5-claude-1`
    # (confirmed P2, REPRODUCED): git ATTRIBUTES change how the same two trees
    # render (`-diff` turns a text hunk into a binary patch; a `diff=` driver's
    # xfuncname rewrites the `@@` context). The per-directory `.gitattributes`
    # and `core.attributesFile` are neutralized in the command below. This one
    # is not: `$GIT_DIR/info/attributes` is local, unversioned, and outranks
    # every other source — the same shape as `info/grafts` above, so it gets the
    # same answer.
    if ! ci_attributes=$(git -C "$repo_dir" rev-parse --path-format=absolute \
        --git-path info/attributes 2>/dev/null) || [ -z "$ci_attributes" ]; then
        change_identity_error="cannot resolve where $repo_dir keeps info/attributes, so it cannot be shown that diff rendering is not overridden"
        return 1
    fi
    if [ -s "$ci_attributes" ]; then
        change_identity_error="$ci_attributes is not empty, so this checkout overrides how diffs render and the change identity would depend on it"
        return 1
    fi
    ci_empty_tree=$(git -C "$repo_dir" hash-object -t tree /dev/null) || {
        change_identity_error="cannot compute the empty tree for $repo_dir's object format"
        return 1
    }
    for ci_object in "$ci_base" "$ci_head"; do
        if ! git -C "$repo_dir" --no-replace-objects cat-file -e "${ci_object}^{commit}" 2>/dev/null; then
            change_identity_error="commit $ci_object is not in the object database at $repo_dir; fetch it, or run from the checkout the PR was pushed from"
            return 1
        fi
    done
    ci_output=$(GIT_ATTR_SOURCE=$ci_empty_tree git -C "$repo_dir" --no-replace-objects \
        -c core.attributesFile=/dev/null \
        -c core.quotePath=true \
        -c diff.noprefix=false \
        -c diff.mnemonicPrefix=false \
        -c diff.relative=false \
        -c diff.algorithm=myers \
        -c diff.indentHeuristic=true \
        -c diff.srcPrefix=a/ \
        -c diff.dstPrefix=b/ \
        -c diff.interHunkContext=0 \
        -c diff.suppressBlankEmpty=false \
        diff --no-color --no-ext-diff --no-textconv --no-renames --binary \
        --full-index --unified=3 --ignore-submodules=none --submodule=short \
        -O/dev/null "${ci_base}...${ci_head}" |
        LC_ALL=C sed -E 's/^(@@ -[0-9]+(,[0-9]+)? \+[0-9]+(,[0-9]+)? @@).*$/\1/' |
        git -C "$repo_dir" hash-object -t blob --stdin) ||
        {
            change_identity_error="cannot compute a change identity for ${ci_base}...${ci_head}"
            return 1
        }
    # An EMPTY diff hashes to the empty blob rather than to nothing, so unlike
    # `git patch-id` it does not produce an empty string that two empty patches
    # would compare equal on. It is still refused: a PR whose diff has become
    # empty is abandoned, not reviewed clean (AGENTS.md, "one endpoint is worth
    # knowing"), and carrying a verdict onto no change at all attests nothing.
    if [ "$ci_output" = "$(printf '' | git -C "$repo_dir" hash-object -t blob --stdin)" ]; then
        change_identity_error="the diff ${ci_base}...${ci_head} is empty, so it has no change to identify"
        return 1
    fi
    if ! valid_sha "$ci_output"; then
        change_identity_error="git returned an unusable identity for ${ci_base}...${ci_head}"
        return 1
    fi
    change_identity_value=$ci_output
    return 0
}

asset_freshness_check() {
    local freshness_status=0
    local freshness_context=${3:-}
    if check_vendored_asset_freshness "$1" "$2" "$SCRIPT_DIR" "$timeout_bin"; then
        return 0
    else
        freshness_status=$?
    fi
    case "$freshness_status" in
    19)
        printf 'codex-cloud-review: %s\n' "$asset_freshness_detail" >&2
        exit 19
        ;;
    16)
        if [ "$freshness_context" = check ]; then
            transient_read_failure "$asset_freshness_detail"
        fi
        die "$asset_freshness_detail"
        ;;
    *) die "$asset_freshness_detail" ;;
    esac
}

# Every field `settle` writes is validated here, not just the pair that
# identifies the target. A settlement is the record that a human adjudicated a
# finding, so an entry missing its disposition or its note is not a weaker
# record — it is no record at all, and honouring one would let `check` report
# clean with nothing behind it. Corrupted or hand-reconstructed state must
# reach the malformed-state refusal instead.
#
# harmon-init#752 added the `carry` record — a statement that this cycle's
# verdict also attests a LATER head, proved by change identity. It adds no
# phase and moves no head: the cycle is the same cycle, so `settle`, the
# evidence scan, and the receipt all keep working on exactly the fields they
# already used. The record's shape is validated here with everything else
# `check` would otherwise have to trust, because a claim missing any field the
# proof is re-derived from is malformed state rather than a weaker proof. It
# stays version 2 because the fields are additive — a reader that has never
# heard of them sees a state file it can still parse.
#
# Version 2 added `settled`. A version-1 file is read as if it were empty and
# is REWRITTEN as version 2 by the next command that writes it, so an in-flight
# cycle survives the upgrade. A version this helper has never heard of is
# refused outright rather than read optimistically: an unknown field could carry
# exactly the evidence a newer writer expects this one to honour.
read_state() {
    [ -f "$state_file" ] || die "state file does not exist: $state_file"
    state_version=$(jq -r 'select(type == "object") | .version | tostring' \
        "$state_file" 2>/dev/null) || die "malformed state file: $state_file"
    case "$state_version" in
    1 | 2) ;;
    *) die "state file is version $state_version, which this helper does not understand: $state_file" ;;
    esac
    jq -e '
      type == "object" and
      (.version == 1 or .version == 2) and
      (.settled == null or ((.settled | type == "array") and
        (.settled | all(type == "object" and
          ((.surface == "comment") or (.surface == "review")) and
          (.id | type == "number") and
          ((.disposition == "declined") or (.disposition == "filed")) and
          (.note | type == "string") and ((.note | length) > 0) and
          (.content_fingerprint | type == "string") and
          ((.content_fingerprint | length) > 0) and
          (.attempt == null or .attempt == 1 or .attempt == 2) and
          (.settled_at | type == "string"))))) and
      (.repo | type == "string") and
      (.pr | type == "number") and
      (.head | type == "string") and
      (.attempt == 1 or .attempt == 2) and
      (.phase == "reserved" or .phase == "attached" or .phase == "released" or .phase == "spent") and
      (.reservation_id == null or (.reservation_id | type == "string" and test("^[0-9a-f]{32}$"))) and
      (.spent_reservations == null or ((.spent_reservations | type == "array") and
        (.spent_reservations | all(type == "object" and (.head | type == "string") and
          (.attempt == 1 or .attempt == 2))))) and
      (.last_reviewed_verdict == null or .last_reviewed_verdict == "clean" or
        .last_reviewed_verdict == "findings") and
      (.carry == null or ((.carry | type == "object") and
        (.carry.attests_head | type == "string") and
        (.carry.from_head | type == "string") and
        (.carry.base_sha | type == "string") and
        (.carry.change_id | type == "string") and
        (.carry.algorithm == "git-diff-digest/three-dot/v1") and
        (.carry.generation | type == "number" and . >= 1 and floor == .) and
        (.carry.carried_at | type == "string"))) and
      (.requires_full_window == null or
        (.requires_full_window | type == "boolean")) and
      (.previous_trigger_comment_id == null or
        (.previous_trigger_comment_id | type == "number" and . > 0)) and
      (.first_trigger_comment_id == null or
        (.first_trigger_comment_id | type == "number" and . > 0)) and
      (.timeout_min == null or (.timeout_min | type == "number")) and
      (.quota_exhausted_at == null or (.quota_exhausted_at | type == "string")) and
      (.quota_reset_at == null or (.quota_reset_at | type == "string")) and
      (.quota_comment_id == null or
        (.quota_comment_id | type == "number" and . > 0)) and
      (.boundary_source == null or
        (.boundary_source == "check-suite" or .boundary_source == "commit-date" or
         .boundary_source == "unavailable")) and
      (.commit_date_boundary == null or (.commit_date_boundary | type == "string")) and
      (.check_suite_boundary == null or (.check_suite_boundary | type == "string")) and
      (.review_trigger == null or .review_trigger == "after-ci" or
        .review_trigger == "with-push" or .review_trigger == "after-ci-first") and
      (.review_order == null or .review_order == "after-ci" or .review_order == "with-push") and
      (.integration_exempt_cap == null or
        (.integration_exempt_cap | type == "number" and . >= 0 and floor == .)) and
      (.ci_exempt == null or ((.ci_exempt | type == "object") and
        (.ci_exempt.reserved_reason | type == "string") and
        (.ci_exempt.failed_runs | type == "array")))
    ' "$state_file" >/dev/null || die "malformed state file: $state_file"
}

untriggered_codex_reservation() {
    jq -e '.phase == "reserved" and .trigger_comment_id == null and
        (.finder == null or ((.finder.trigger_mechanism // "review-comment") == "review-comment"
          and (.finder.trigger_body // "@codex review") == "@codex review"))' "$state_file" >/dev/null
}

acquire_state_lock() {
    parent=$(dirname "$state_file")
    parent_err=$(mkdir -p "$parent" 2>&1 || true)
    lock_dir="${state_file}.lock"
    if ! mkdir_err=$(mkdir "$lock_dir" 2>&1); then
        diag=$(state_lock_diagnosis "$lock_dir" "$mkdir_err" "$parent_err")
        die "$diag"
    fi
    printf '%s\n' "$$" >"$lock_dir/pid" || {
        rmdir "$lock_dir" 2>/dev/null || true
        die "cannot record the state-lock holder PID"
    }
    trap 'rm -f "$lock_dir/pid"; rmdir "$lock_dir" 2>/dev/null || true' EXIT
}

release_state_lock() {
    rm -f "$lock_dir/pid"
    rmdir "$lock_dir" 2>/dev/null || true
    lock_dir=
    trap - EXIT
}

# One ndjson line per swept candidate. Empty repo/pr/state become JSON null:
# a candidate this sweep declined to identify has no PR to report, and saying
# so is not the same as reporting it as PR 0 of the empty repository.
reap_record() {
    jq -cn \
        --arg path "$1" \
        --arg repo "$2" \
        --arg pr "$3" \
        --arg state "$4" \
        --arg action "$5" \
        --arg detail "$6" \
        '{
          path:$path,
          repo:(if $repo == "" then null else $repo end),
          pr:(if $pr == "" then null else (try ($pr | tonumber) catch null) end),
          state:(if $state == "" then null else $state end),
          action:$action,
          detail:$detail
        }' >>"$reap_entries"
}

# harmon-devkit#1173: how far before the trigger the base-event window opens.
# `requested_at` can be the local host's clock rather than GitHub's (see
# mark_terminally_reviewed), so the window is widened by this margin: a host
# clock up to five minutes fast still sees every base event GitHub stamped
# inside the review window, and a wider window can only fail closed.
BASE_EVENT_SKEW_SEC=300

# Print the canonical start of the base-event window for the cycle recorded in
# the state file: the earlier of `requested_at` and `reserved_at` (whichever
# are canonical times; `requested_at` is required), minus BASE_EVENT_SKEW_SEC.
# Non-zero, printing nothing, when there is no usable anchor.
base_events_window_start() {
    local requested reserved
    requested=$(jq -r '.requested_at // empty' "$1" 2>/dev/null) || return 1
    valid_time "$requested" || return 1
    reserved=$(jq -r '.reserved_at // empty' "$1" 2>/dev/null) || reserved=
    valid_time "$reserved" || reserved=
    jq -nr --arg r "$requested" --arg s "$reserved" --argjson skew "$BASE_EVENT_SKEW_SEC" '
        [$r, ($s | select(. != ""))] | map(fromdateiso8601) | min
        | . - $skew | todate' 2>/dev/null
}

# `$5`, when given, is a JSON OBJECT of extra fields merged into the result —
# additive only, so every existing key keeps its shape and a caller pinned to
# the older output reads exactly what it did before. harmon-devkit#737 uses it
# to enumerate every unanswered inline thread alongside the `findings` verdict,
# because one accepted review id cannot name findings that came from two.
# Codex cloud cycle 3, P1 (confirmed): classification used the last RESERVED
# head as "the last reviewed head". A cycle that never produced a verdict —
# pending, transient, quota-blocked, escalated — still left its head there, so
# the next reservation could exempt the first request that would actually
# produce a review. This PR demonstrated it: two cycles escalated with only a
# 👀, and their heads would have counted as reviewed.
#
# The marker is written HERE rather than at each terminal emit, because there
# are six of those and this change has already shipped that mistake four times:
# a fact recorded in one place cannot be forgotten at a call site.
#
# harmon-init#752: the marker also records WHICH verdict landed. The exemption
# classifier only ever needed "this head was reviewed", but a carried-forward
# verdict is a claim that a specific CLEAN result still attests a later head,
# so `clean` has to be distinguishable from `findings` here — nothing else on
# the state file distinguishes them.
mark_terminally_reviewed() {
    [ "$read_only" = 0 ] || return 0
    mark_terminal_detail=
    reviewed_verdict=${1:-}
    [ -n "${state_file:-}" ] && [ -f "$state_file" ] || return 0
    [ -n "${state_head:-}" ] || return 0
    # harmon-init#752: once a cycle has carried, re-corroborating the reviewed
    # base against the LIVE base — which the base merge has moved — resolves it
    # to unset and strands every later carry and every later exemption.
    #
    # Integration cycle 2, finding `integration-r2-claude-2` (confirmed P2),
    # with the round-2 scaffolding checkpoint applied since this guard exists
    # only because an earlier round added `.carry`. Disposition: IN SCOPE, but
    # RESTRUCTURED — the guard was written as "skip the whole marker", which
    # also suppressed the VERDICT CLASS, and that is the field `carry` gates
    # on. A late `findings` on a carried cycle therefore left
    # `last_reviewed_verdict` reading `clean`, and a further carry cited a
    # clean verdict that had been contradicted — the exact fail-open the
    # comment below it claims cannot arise.
    #
    # The guard now protects the one field that needs base corroboration and
    # nothing else. The verdict class is a fact about THIS cycle's evidence and
    # needs no base to be true, so it is always recorded.
    carry_present=$(jq -r '.carry // empty' "$state_file" 2>/dev/null) || carry_present=
    # Two reviewers pushed this from opposite sides and both were right.
    #
    # Codex (cycle 4): the base sampled at RESERVATION can be minutes stale by
    # the time a verdict lands — if it advanced while polling, the review saw a
    # newer base than state recorded.
    # Greptile: the base sampled when the verdict is RECORDED can be newer than
    # the one the review actually covered, because the base can advance between
    # the reviewer posting and this poll observing it.
    #
    # Neither sampling point is the base the review saw; GitHub gives us no
    # field that is. So do not pick one — CORROBORATE. If the base is unchanged
    # between reservation and verdict, that is the base reviewed, and it is
    # recorded. If it moved, what the review covered is genuinely unknown, and
    # per the governing invariant the proof is left UNSET so the next cycle
    # charges rather than trusting either sample.
    # Integration cycle 3 (claude), nit (accepted): a carrying cycle discards
    # this sample below, so it does not spend the API read on one.
    reviewed_base_sha=
    if [ -z "$carry_present" ]; then
        reviewed_pr_payload=$(run_gh api "repos/${state_repo:-}/pulls/${state_pr:-}" 2>/dev/null) || {
            mark_terminal_detail="cannot read the PR base while recording the terminal review result"
            return 16
        }
        reviewed_base_sha=$(jq -er '
            if (.base.sha | type) == "string" then .base.sha
            else error("missing PR base SHA") end
        ' <<<"$reviewed_pr_payload" 2>/dev/null) || {
            mark_terminal_detail="the PR base payload is malformed while recording the terminal review result"
            return 2
        }
        valid_sha "$reviewed_base_sha" || {
            mark_terminal_detail="the PR base payload has no valid SHA while recording the terminal review result"
            return 2
        }
        reserved_base_sha=$(jq -r '.base_sha // empty' "$state_file" 2>/dev/null) || reserved_base_sha=
        [ -n "$reviewed_base_sha" ] && [ "$reviewed_base_sha" = "$reserved_base_sha" ] ||
            reviewed_base_sha=
        # harmon-devkit#1173: two equal samples only prove the base was the
        # same at both ENDS of the window. A retarget A→B→A inside it — or a
        # base force-pushed away and back — reads the same SHA twice while the
        # reviewer read a different diff, and that SHA would become the proof
        # carry (harmon-init#752) and the exemption (harmon-init#1326) trust.
        # The issue timeline is the one record of what happened BETWEEN the
        # samples, so any base event at or after the window's start leaves the
        # proof unset. A change that settled well before the trigger is what
        # the reviewer read, and the samples already cover it.
        #
        # The anchor MIXES CLOCKS and is built to be conservative about it:
        # `requested_at` is GitHub's time for a comment trigger but the local
        # host's for a requested-reviewer finder (the broker stamps it with
        # `date -u`), and `reserved_at` is always the local host's. So the
        # window opens at the EARLIER of the two, minus BASE_EVENT_SKEW_SEC —
        # a fast host clock then only widens it, and a wider window counts
        # more events, which can only leave the proof unset (fail closed).
        #
        # Every base event must carry a canonical `YYYY-MM-DDTHH:MM:SSZ`
        # `created_at`: only that form compares correctly as a string, so any
        # other shape proves nothing and leaves the proof unset. Base events
        # are the two `base_ref_*` kinds GitHub documents, any other event it
        # may add under that prefix, and the automatic base changes it makes
        # when a base branch is merged away. An event at or after the window
        # start, an untimed event, or a missing anchor leaves the proof unset.
        # A failed GitHub read is exit 16 and a malformed page is indeterminate
        # exit 2; neither may be recorded as a terminal clean/findings result.
        # A valid PR read that disagrees with the reservation sample is a real
        # base move, so it only clears the carry proof.
        base_proof_unset_reason=
        if [ -n "$reviewed_base_sha" ]; then
            base_events_anchor=$(base_events_window_start "$state_file") ||
                base_events_anchor=
            valid_time "$base_events_anchor" ||
                base_proof_unset_reason="no readable trigger or reservation time to anchor the base-event window"
        fi
        if [ -n "$reviewed_base_sha" ] && [ -z "$base_proof_unset_reason" ]; then
            base_events_tmp=$(mktemp -d -t codex-base-events-XXXXXX) || base_events_tmp=
            if [ -z "$base_events_tmp" ]; then
                base_proof_unset_reason="could not create a scratch directory for the timeline read"
            else
                timeline_fetch_status=0
                fetch_pages "repos/${state_repo:-}/issues/${state_pr:-}/timeline?per_page=100" \
                    "$base_events_tmp/timeline.json" 2>/dev/null || timeline_fetch_status=$?
                case "$timeline_fetch_status" in
                1)
                    rm -rf "$base_events_tmp"
                    mark_terminal_detail="cannot read the PR timeline while recording the terminal review result"
                    return 16
                    ;;
                2)
                    rm -rf "$base_events_tmp"
                    mark_terminal_detail="the PR timeline payload is malformed while recording the terminal review result"
                    return 2
                    ;;
                esac
                timeline_proof_status=0
                jq -e --arg since "$base_events_anchor" '
                    all(.[];
                      (type == "object") and
                      (((.event | type) == "string"
                        and (.event | startswith("base_ref_")
                             or . == "automatic_base_change_succeeded"
                             or . == "automatic_base_change_failed")
                       | not)
                       or ((.created_at | type) == "string"
                           and (.created_at
                                | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$"))
                           and .created_at < $since)))
                  ' "$base_events_tmp/timeline.json" >/dev/null 2>&1 || timeline_proof_status=$?
                case "$timeline_proof_status" in
                0) ;;
                1)
                    base_proof_unset_reason="the PR timeline shows a base change at or after $base_events_anchor or carries one without a canonical time"
                    ;;
                *)
                    rm -rf "$base_events_tmp"
                    mark_terminal_detail="the PR timeline payload could not be classified while recording the terminal review result"
                    return 2
                    ;;
                esac
            fi
            [ -z "$base_events_tmp" ] || rm -rf "$base_events_tmp"
        fi
        # Codex integration cycle 2 on #1212: a retarget landing after the
        # timeline snapshot but before the proof is persisted is in neither the
        # timeline nor the earlier sample. Re-read the live base now and keep
        # the proof only if it still corroborates.
        if [ -n "$reviewed_base_sha" ] && [ -z "$base_proof_unset_reason" ]; then
            base_resample_payload=$(run_gh api "repos/${state_repo:-}/pulls/${state_pr:-}" 2>/dev/null) || {
                mark_terminal_detail="cannot re-read the PR base after the timeline read while recording the terminal review result"
                return 16
            }
            base_resample=$(jq -er '
                if (.base.sha | type) == "string" then .base.sha
                else error("missing PR base SHA") end
            ' <<<"$base_resample_payload" 2>/dev/null) || {
                mark_terminal_detail="the re-read PR base payload is malformed while recording the terminal review result"
                return 2
            }
            valid_sha "$base_resample" || {
                mark_terminal_detail="the re-read PR base payload has no valid SHA while recording the terminal review result"
                return 2
            }
            [ "$base_resample" = "$reviewed_base_sha" ] ||
                base_proof_unset_reason="the PR base moved after the timeline read"
        fi
        if [ -n "$reviewed_base_sha" ] && [ -n "$base_proof_unset_reason" ]; then
            printf 'codex-cloud-review: %s\n' \
                "reviewed base left unset (the next cycle charges): $base_proof_unset_reason" >&2
            reviewed_base_sha=
        fi
    fi
    jq --arg h "$state_head" --arg b "$reviewed_base_sha" \
        --arg v "$reviewed_verdict" --arg carrying "$carry_present" \
        '.last_reviewed_head = $h
        | .last_reviewed_base_sha =
            (if $carrying != "" then .last_reviewed_base_sha
             elif $b == "" then null else $b end)
        | .last_reviewed_verdict = (if $v == "" then null else $v end)' "$state_file" \
        >"${state_file}.reviewed" 2>/dev/null &&
        mv "${state_file}.reviewed" "$state_file" ||
        rm -f "${state_file}.reviewed"
}

# harmon-init#752 — does this cycle still attest the head the PR is at?
#
# Challenge round 3, finding `challenge-r3-codex-adversarial-1` (confirmed P1):
# the first version derived this once, up front, and then let a minutes-long
# evidence scan run before emitting a verdict. Every liveness check in that
# window compares the HEAD alone, so a PR retargeted to a different base — or a
# base branch force-pushed — changes the three-dot diff under an unchanged head
# and the verdict is about a diff that no longer exists. The identity is a
# function of (base, head), and both have to still hold at the moment the
# verdict is made.
#
# So it runs exactly once, immediately before the verdict, at the point that
# dominates every clean and findings exit. A pending exit reports no verdict,
# so it neither needs nor gets the proof. (Integration cycle 5 (claude),
# finding `integration-r5-claude-3`: this sentence said "clean/findings/pending"
# after `emit`'s hook became `clean | findings)` — the last of three sites.) Comparing the two fresh
# identities to EACH OTHER is not enough on its own either: that would confirm
# the change is self-consistent right now while saying nothing about whether it
# is still the change the carry was proved over, so a state file edited to name
# a different head would pass. Both fresh values are also compared against the
# recorded one.
#
# Returns 0 when there is nothing to verify (this cycle carries nothing) or the
# claim holds. Emits and exits otherwise — every failure is indeterminate,
# never a weaker verdict.
verify_carried_attestation() {
    [ -n "${carry_attests:-}" ] || return 0
    vca_payload=$(run_gh api "repos/$state_repo/pulls/$state_pr") || {
        transient_read_failure "cannot read the PR base to re-derive what this cycle attests"
    }
    vca_live_head=$(jq -r '.head.sha // empty' <<<"$vca_payload" 2>/dev/null) || vca_live_head=
    vca_live_base=$(jq -r '.base.sha // empty' <<<"$vca_payload" 2>/dev/null) || vca_live_base=
    if ! valid_sha "$vca_live_base" || ! valid_sha "$vca_live_head"; then
        emit indeterminate "the PR payload names no stable base and head, so what this cycle attests cannot be re-derived"
        exit 2
    fi
    if [ "$vca_live_head" != "$carry_attests" ]; then
        emit head-changed "this cycle attests $carry_attests but the PR is at $vca_live_head"
        exit 2
    fi
    if ! command -v git >/dev/null 2>&1; then
        emit indeterminate "git is required to re-derive what this cycle attests"
        exit 2
    fi
    # Review round 2, finding `review-r2-codex-verification-1` (confirmed P2):
    # this proved only that the REVIEWED head is an ancestor, while `carry`
    # anchors every hop to the head it last attested as well. State that is
    # repaired, restored from a backup, or otherwise altered could therefore
    # pass `check` on a rewrite that `carry` itself refuses — the two sides of
    # the same rule disagreeing. Both anchors, both places.
    vca_anchors=$state_head
    vca_from=$(jq -r '.carry.from_head // empty' "$state_file" 2>/dev/null) || vca_from=
    [ -z "$vca_from" ] || [ "$vca_from" = "$state_head" ] ||
        vca_anchors="$vca_anchors $vca_from"
    for vca_anchor in $vca_anchors; do
        if ! git -C "$repo_dir" --no-replace-objects merge-base --is-ancestor \
            "$vca_anchor" "$carry_attests" 2>/dev/null; then
            emit indeterminate "$vca_anchor is no longer an ancestor of $carry_attests (history was rewritten, or the commits are not in $repo_dir) — this cycle no longer attests it"
            exit 2
        fi
    done
    if ! change_identity "$carry_origin_base" "$state_head"; then
        emit indeterminate "cannot re-derive the reviewed change's identity: $change_identity_error"
        exit 2
    fi
    vca_origin_identity=$change_identity_value
    if ! change_identity "$vca_live_base" "$carry_attests"; then
        emit indeterminate "cannot re-derive the attested head's change identity: $change_identity_error"
        exit 2
    fi
    if [ "$vca_origin_identity" != "$change_identity_value" ] ||
        [ "$change_identity_value" != "$carry_recorded_identity" ]; then
        emit indeterminate "this cycle no longer attests $carry_attests: the reviewed change is now $vca_origin_identity, that head's is $change_identity_value, and the carry recorded $carry_recorded_identity — reserve a fresh cycle"
        exit 2
    fi
    # Review round 2, finding `review-r2-codex-verification-2` (confirmed P2):
    # the (base, head) pair was read once and then hashed, so a retarget during
    # the hashing itself would have been published as a verdict about the pair
    # that no longer holds. Rounds 3 and 4 chased this interval by moving the
    # check later each time, which is a regress with no end — so END it here
    # instead: re-read the pair AFTER the hashing and require both unchanged.
    # Nothing is derived after this point, only compared, so there is no later
    # interval for a further round to find.
    vca_final=$(run_gh api "repos/$state_repo/pulls/$state_pr") || {
        transient_read_failure "cannot re-confirm the PR head and base after hashing"
    }
    if [ "$(jq -r '.head.sha // empty' <<<"$vca_final" 2>/dev/null)" != "$carry_attests" ] ||
        [ "$(jq -r '.base.sha // empty' <<<"$vca_final" 2>/dev/null)" != "$vca_live_base" ]; then
        emit indeterminate "the PR head or base moved while this cycle's attestation was being re-derived — the verdict would describe a change that is no longer the PR's; re-check rather than trusting it"
        exit 2
    fi
    return 0
}

emit() {
    result=$1
    detail=$2
    surface=${3:-}
    accepted_id=${4:-}
    extra=${5:-}
    case "$result" in
    clean | findings)
        # harmon-init#752, challenge round 4, finding
        # `challenge-r4-codex-adversarial-1` (confirmed P1): the attestation was
        # verified at a fixed point in `check`, and rounds 3 and 4 each showed
        # that point was not late enough — a retarget or base force-push during
        # any later read (the PR-author fetch, a commit-prefix resolution)
        # changes the three-dot diff under an unchanged head, and head-only
        # liveness cannot see it. Moving the call one step later each round is a
        # game with no end state, so it lives HERE instead: a verdict cannot be
        # emitted without it, by construction, and there is no interval left to
        # attack.
        #
        # No recursion is possible. `verify_carried_attestation` reports only
        # `indeterminate`, `head-changed` and `transient-read`, none of which
        # match this case, so its own emits pass straight through.
        verify_carried_attestation
        mark_status=0
        mark_terminally_reviewed "$result" || mark_status=$?
        case "$mark_status" in
        0) ;;
        16) transient_read_failure "$mark_terminal_detail" ;;
        2)
            emit indeterminate "$mark_terminal_detail"
            exit 2
            ;;
        *) die "could not record the terminal review result (exit $mark_status)" ;;
        esac
        settle_ci_charge
        ;;
    esac
    # harmon-init#752: `head` stays the CYCLE's head — the commit a reviewer
    # read and the one every receipt names — and a cycle that also attests a
    # later head says so alongside it rather than by overwriting it. A caller
    # that has never heard of carrying reads exactly the fields it always did.
    carry_disclosure=null
    if [ -n "${state_file:-}" ] && [ -f "$state_file" ]; then
        carry_disclosure=$(jq -c '.carry // null' "$state_file" 2>/dev/null) || carry_disclosure=null
    fi
    jq -cn \
        --arg status "$result" \
        --arg detail "$detail" \
        --arg head "${state_head:-}" \
        --argjson carried "${carry_disclosure:-null}" \
        --argjson attempt "${state_attempt:-0}" \
        --arg surface "$surface" \
        --arg accepted_id "$accepted_id" \
        --argjson extra "${extra:-null}" \
        '{status:$status,detail:$detail,head:$head,attempt:$attempt}
         + (if ($carried | type) == "object" then {carried:$carried} else {} end)
         + (if $surface != "" and $accepted_id != "" then
              {accepted:{surface:$surface,id:$accepted_id,reviewed_commit:$head}}
            else {} end)
         + (if ($extra | type) == "object" then $extra else {} end)'
}

# harmon-devkit#508: an evidence READ that failed says nothing about the
# reviewer. Routing it through `bounded_wait` conflated the two, and because
# `bounded_wait` compares against `requested_at` — always long past for a gate
# re-checking a settled cycle — one flaky GitHub read turned an
# adjudicated-clean cycle into a hard retry. This is its own terminal-shaped
# answer with its own exit code, and the caller's remedy is to repeat the
# READ, not to re-trigger a reviewer that was never absent.
#
# Deliberately NOT bounded by the attempt window: the window measures how long
# the reviewer has had, and this result is not about the reviewer at all.
transient_read_failure() {
    emit transient-read "$1"
    exit 16
}

# Records the usage-limit answer on the cycle's own state before reporting it,
# so `reserve --attempt 2` can refuse the one bounded re-trigger rather than
# spending it on a reviewer that has already said no. Runs under the caller's
# existing state lock, like `persist_adopted_timeout`.
persist_quota_evidence() {
    [ "$read_only" = 0 ] || return 0
    payload=$(jq \
        --argjson comment_id "$quota_comment_id" \
        --arg detected "$quota_detected_at" \
        --arg reset "$quota_reset_at" \
        '.version = 2 |
         .quota_comment_id = $comment_id |
         .quota_exhausted_at = $detected |
         .quota_reset_at = (if $reset == "" then null else $reset end)' \
        "$state_file") || die "cannot record the usage-limit answer"
    checker_write_state "$state_file" "$payload"
}

# Reports the usage-limit answer and stops. Codex cloud-review cycle 2 on PR
# harmon-devkit#1125, finding 4065974923 (confirmed P2): this used to live
# ONLY inside `bounded_wait`, on the reasoning that absence of other evidence
# is the only state a quota reply can be observed in. That is false. The reply
# carries no `Reviewed commit` line, no verdict sentence and no badge, so it is
# invisible to every classifier — but the classifiers themselves are not
# invisible to it: a stale thumbs-up on the trigger, a clean review from an
# earlier attempt, or a recorded disposition all exit 0 long before any path
# reaches `bounded_wait`. The head was then certified clean by evidence that
# predates the reviewer saying it would not review.
#
# So the answer is reported where it is READ, and this function is what both
# sites call. It is terminal by construction: a usage limit is an answer, not
# silence, and nothing later in the cycle can make it not one.
quota_exhausted_terminal() {
    persist_quota_evidence
    quota_detail="$1; the finder replied that its code-review usage limit is exhausted (comment $quota_comment_id)"
    if [ -n "$quota_reset_at" ]; then
        quota_detail="$quota_detail; limit resets at $quota_reset_at"
    else
        quota_detail="$quota_detail; the reply named no reset time"
    fi
    # Challenge round 3, finding `challenge-r3-codex-adversarial-11`
    # (confirmed P2): after the reset-time carve-out was deleted in round 2,
    # every operator-facing string still implied the reset time was actionable
    # and none named the route that actually exists. Name it.
    quota_detail="$quota_detail; this head cannot be re-reviewed here — push a new commit or have an operator remove this state file (recovery route carried in #1115)"
    emit quota-exhausted "$quota_detail"
    exit 15
}

bounded_wait() {
    detail=$1
    if [ -z "$now" ]; then
        now=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
    fi
    valid_time "$now" || die "--now must be an ISO-8601 UTC second"
    # harmon-devkit#573: the finder answering "I will not review this" is an
    # ANSWER, not silence, so it must never be reported as waiting. Every path
    # that would otherwise wait runs through here, which is exactly why the
    # check lives here rather than at one call site: the quota reply is
    # invisible to every classifier above (it carries no `Reviewed commit`
    # line, no verdict sentence and no badge), so absence of other evidence is
    # the only state it can ever be observed in. It is checked FIRST because
    # it is terminal — a live 👀 alongside an exhausted quota is still a
    # reviewer that is not going to answer.
    #
    # `$quota_comment_id` is empty on every pre-evidence failure path, so those
    # keep their previous behaviour (and #508 has already moved read failures
    # off this function entirely).
    if [ -n "$quota_comment_id" ]; then
        # Defence in depth only: the scan that sets `$quota_comment_id` now
        # reports the answer terminally at the point it reads it (see
        # `quota_exhausted_terminal`), so any path that still arrives here
        # with one set has skipped that site and should not be allowed to
        # wait on a reviewer that has already refused.
        quota_exhausted_terminal "$detail"
    fi
    requested_epoch=$(jq -nr \
        --arg value "$state_requested" '$value | fromdateiso8601') ||
        die "cannot parse request time"
    now_epoch=$(jq -nr --arg value "$now" '$value | fromdateiso8601') ||
        die "cannot parse current time"
    [ "$now_epoch" -ge "$requested_epoch" ] ||
        die "--now predates the review request"
    elapsed=$((now_epoch - requested_epoch))
    timeout_seconds=$((timeout_min * 60))
    if [ "$elapsed" -lt "$timeout_seconds" ]; then
        emit pending "$detail"
        exit 11
    fi
    # harmon-devkit#655: the window must be bounded by evidence that the
    # reviewer is NOT working, never by wall clock alone. The finder signals
    # acceptance of a trigger with its pending reaction and replaces it with a
    # terminal result, so while that reaction is still on THIS attempt's
    # trigger the review is in progress and elapsing the window only forces a
    # redundant re-trigger — which the two-attempt contract then counts against
    # the head, turning a slow-but-live review into an escalation for a
    # reviewer that was never absent (observed on ponderousdev/omator#447).
    #
    # The extension is bounded by a hard ceiling from the trigger, because a
    # reaction that never resolves must not hold a PR open indefinitely: past
    # the ceiling this falls through to the unchanged retry/escalate below,
    # and so does a reaction that has VANISHED without a result (the caller
    # never set `pending_reaction_live`, so nothing extends).
    #
    # `max(ceiling, timeout)` so a caller that deliberately configured a
    # LONGER window than the ceiling is never cut short by it: the extension
    # may only ever add time.
    if [ "$pending_reaction_live" = "1" ]; then
        # Challenge round 5, finding `challenge-r5-codex-adversarial-8`
        # (confirmed P3): a `max(ceiling, timeout)` clamp used to sit here,
        # described by its own comment as stopping the ceiling from shortening
        # a longer configured window. It was dead code. Reaching this point
        # already requires `elapsed >= timeout_seconds`, so when the timeout
        # exceeds the ceiling the comparison below is false with or without
        # the clamp — it never changed an outcome. The property it claimed to
        # protect still holds; only the misleading code is gone.
        ceiling_seconds=$((eyes_ceiling_min * 60))
        if [ "$elapsed" -lt "$ceiling_seconds" ]; then
            emit pending "$detail; the finder's pending reaction is still live on this attempt's trigger, so the window is extended to ${eyes_ceiling_min} minutes from the trigger"
            exit 11
        fi
    fi
    if [ "$state_attempt" = "1" ]; then
        emit retry "$detail; attempt 1 window elapsed"
        exit 12
    fi
    emit escalate "$detail; both attempt windows elapsed"
    exit 13
}

require_latest_window_elapsed() {
    requires_full_window=$(jq -r '.requires_full_window // false' "$state_file")
    [ "$state_attempt" = "1" ] && [ "$requires_full_window" != "true" ] && return
    if [ -z "$now" ]; then
        now=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
    fi
    valid_time "$now" || die "--now must be an ISO-8601 UTC second"
    requested_epoch=$(jq -nr \
        --arg value "$state_requested" '$value | fromdateiso8601') ||
        die "cannot parse request time"
    now_epoch=$(jq -nr --arg value "$now" '$value | fromdateiso8601') ||
        die "cannot parse current time"
    [ "$now_epoch" -ge "$requested_epoch" ] ||
        die "--now predates the review request"
    elapsed=$((now_epoch - requested_epoch))
    timeout_seconds=$((timeout_min * 60))
    if [ "$elapsed" -lt "$timeout_seconds" ]; then
        emit pending "latest attempt window has not elapsed"
        exit 11
    fi
}

flatten_pages() {
    source_file=$1
    destination_file=$2
    jq -e '[.[] | if type == "array" then .[] else error("page is not an array") end]' \
        "$source_file" >"$destination_file"
}

fetch_pages() {
    endpoint=$1
    destination=$2
    raw="${destination}.pages"
    if ! run_gh api --paginate --slurp "$endpoint" >"$raw"; then
        return 1
    fi
    flatten_pages "$raw" "$destination" 2>/dev/null || return 2
}

fetch_evidence() {
    endpoint=$1
    destination=$2
    label=$3
    fetch_status=0
    fetch_pages "$endpoint" "$destination" || fetch_status=$?
    case "$fetch_status" in
    0) return ;;
    1) transient_read_failure "cannot fetch paginated $label" ;;
    *)
        emit indeterminate "paginated $label data is malformed"
        exit 2
        ;;
    esac
}

codex_verdict_defs=$(
    cat <<'JQDEFS'
          def clean_sentence:
            "codex review: didn't find any major issues.";
          def body_text: (.body // "");
          def receipt_marker: "<!-- codex-review-receipt:v1 -->";
          # first // "", never [0]: jq's "" | split("\n") is [], so an
          # empty body would pipe null into gsub and crash the whole program
          # with jq's own exit 5 — outside the documented code set
          # (harmon-devkit#392, hit live on harmon-init#766).
          # Only an exact leading v1 receipt line may wrap the clean verdict.
          # Keep the original body for severity and head-binding checks.
          def clean_body:
            body_text as $body |
            ($body | split("\n") |
              map(gsub("^[[:space:]]+|[[:space:]]+$"; "")) |
              until(length == 0 or .[0] != ""; .[1:])) as $lines |
            if $lines[0] == receipt_marker then
              ($lines[1:] | until(length == 0 or .[0] != ""; .[1:]) | join("\n"))
            else $body end;
          def first_line:
            (clean_body | split("\n") | first // "" |
              gsub("^[[:space:]]+|[[:space:]]+$"; "") | ascii_downcase);
          def has_severity_marker:
            (body_text | ascii_downcase | test("\\bp[0-9]+\\b"));
          # Integration remediation 1 (2026-09-14, Codex cloud review on
          # a5bc99a, confirmed finding 4010207997): a bare type ==
          # "number" check on a provider-supplied id admits 0, a negative
          # number, and a fraction like 1.5 — none of them a real GitHub
          # object id, all of them silently usable as the accepted evidence's
          # accepted.id once inside newest_result_record/
          # comment_candidates. Mirrors valid_uint's bash-level shape
          # (positive, integral) inside jq. Deliberately not % 1 == 0 as
          # the fractional-part test: jq's % truncates BOTH operands to
          # integers before dividing (1.5 % 1 is 0, not 0.5), so it
          # would silently accept 1.5 as "integral" — comparing against
          # floor does not have that trap. > 0 rejects zero and negative
          # values the same way valid_uint's [1-9][0-9]* anchor does.
          def is_positive_integer:
            (type == "number") and (. == (. | floor)) and (. > 0);
          # Factored out of rest_is_boilerplate so the carrier defs below can
          # reuse the exact same removal and the exact same metadata pattern
          # instead of restating them. Same regexes, same flags, same order —
          # rest_is_boilerplate behaves identically to before the split.
          # Challenge round 3, finding challenge-r3-codex-adversarial-1
          # (confirmed P1, provenance ORIGINAL — this predates every round of
          # this change): the removal used to start at <details, so with one
          # benign collapsed section anywhere above the About block the match
          # ran from THAT tag through the About block's closing tag and deleted
          # every line in between — including a concern. It defeated the
          # clean-path safety net, is_carrier_only, and the round-2
          # whole-body self-report test, all three of which read the stripped
          # body.
          #
          # Anchored on the About SUMMARY instead, with [^<]* between the
          # tags so the match cannot span an intervening <details at all.
          # Same intent the original comment states — "removal is anchored on
          # the block's SUMMARY, not on <details alone" — now actually
          # enforced by the pattern.
          def strip_about_block:
            gsub("<details[^<]*<summary>[^<]*about codex[^<]*</summary>.*?</details>";
                 ""; "im");
          def is_reviewed_commit_line:
            test(
              "^\\*\\*reviewed commit:\\*\\*[[:space:]]*\u0060[0-9a-f]{7,40}\u0060[[:space:]]*$"
            );
          def rest_is_boilerplate:
            (clean_body | split("\n") | .[1:] | join("\n") |
              strip_about_block |
              ascii_downcase | split("\n") |
              map(gsub("^[[:space:]]+|[[:space:]]+$"; "")) |
              map(select(. != "")) |
              all(is_reviewed_commit_line));
          # The verdict line must OPEN with the clean sentence; whatever
          # Codex appends after it is stripped and plays no part in the
          # decision.
          #
          # Three earlier revisions tried to prove the trailing clause was
          # praise — by rejecting caveat shapes, then by requiring a praise
          # word, then by requiring every word to be recognised. Each looked
          # airtight and each was fail-OPEN within minutes of review
          # ("Tests fail on Windows.", "Nice work, tests crash on Windows.",
          # ":warning:", "Work on it."). The clause is free text that Codex
          # writes differently every time; it is not a channel that can be
          # parsed reliably, and the allowlist that preceded those attempts
          # could not converge either — seven distinct clauses, three inside
          # twenty-five minutes, and it deadlocked the PR that was fixing it.
          #
          # So the tail is not load-bearing. What decides the verdict is the
          # part of Codex's output that does NOT vary:
          #
          #   1. the verdict sentence itself, matched exactly;
          #   2. the absence of any severity badge ANYWHERE in the body —
          #      every finding Codex has ever posted here carried one,
          #      including the observed P3;
          #   3. every remaining line being Codex's own metadata.
          #
          # Inline comments on the current head are classified as findings
          # separately, before this runs.
          #
          # The residual, stated plainly: a concern that is unbadged, absent
          # from the inline comments, and appended to a sentence that says the
          # opposite would pass. That has never been observed — it requires
          # Codex to contradict itself mid-line — and this gate promotes a
          # draft to ready-for-review rather than merging, so a human still
          # reads the PR. That is a better trade than a parser that has been
          # wrong three times.
          # Used only by the review-settlement gate in check, but defined
          # here so they share body_text, the About-block removal, and the
          # Reviewed-commit pattern with verdict_class instead of growing a
          # parallel set of regexes that could drift apart. A findings review's
          # body is a CARRIER: a heading, one fixed sentence, and Codex's own
          # metadata, with the findings themselves in the inline comments.
          # Anything else in it is prose nobody has answered.
          #
          # These defs work off carrier_lines, NOT first_line, because a
          # real findings-review body begins with a BLANK LINE:
          # "\n### 💡 Codex Review\n\n…" is what #355 and #273 actually posted.
          # first_line is therefore empty for every genuine findings review,
          # and a heading test built on it can never match one — the gate would
          # be permanently inert, re-blocking every PR and reproducing the #275
          # deadlock from the fail-closed side.
          #
          # Carrier parsing skips one exact leading receipt-marker line.
          # Any other line containing "<!--" makes the body non-carrier.
          # clean_body trims lines and skips leading blanks. The settled path
          # matches the raw first line so unexpected markup still blocks.
          #
          # The heading match is loose about what sits between the hashes and
          # the words — "### Codex Review" and "### 💡 Codex Review" have both
          # been observed — and strict about the words themselves.
          #
          # The sentence is pinned as the literal observed on
          # evanharmon1/harmon-devkit#355. Pinning cuts the other way from the
          # verdict-line clause deliberately: this is the SETTLED path, so a
          # reworded sentence fails to match, the review is not settled, and
          # the check re-blocks. Drift in Codex's format costs a false block,
          # never a false green.
          def carrier_sentence:
            "here are some automated review suggestions for this pull request.";
          def drop_leading_blanks:
            if (length > 0) and (.[0] == "") then .[1:] | drop_leading_blanks
            else . end;
          def carrier_lines:
            (body_text | split("\n") |
              if .[0] == receipt_marker then .[1:] else . end |
              # Reject extra comments even inside removable About boilerplate.
              if any(.[]; contains("<!--")) then [] else . end |
              map(ascii_downcase) |
              map(gsub("^[[:space:]]+|[[:space:]]+$"; "")) |
              drop_leading_blanks);
          def carrier_heading:
            ((carrier_lines | first) // "" |
              test("^#{1,6}[^a-z0-9]*codex review$"));
          def is_carrier_only:
            carrier_heading and
            (carrier_lines | .[1:] | join("\n") |
              strip_about_block | split("\n") |
              map(gsub("^[[:space:]]+|[[:space:]]+$"; "")) |
              map(select(. != "")) |
              all(is_reviewed_commit_line or (. == carrier_sentence)));
          # harmon-devkit#675: when a session replies "Fixed in <sha>" to an
          # inline finding, the connector sometimes reads the thread as an
          # instruction, runs a fix task of its own, and posts a report on what
          # IT did — as a thread follow-up, and (observed on harmon-devkit#710,
          # comment 5504087486) as a top-level comment that opens
          # "### Summary" and happens to contain "Reviewed commit <sha>".
          #
          # That top-level shape is the damaging one here: the Reviewed-commit
          # phrase makes it candidate verdict evidence, verdict_class calls it
          # findings because it does not open with the clean sentence, and
          # settle then refuses it precisely because it carries no badge — so
          # the cycle could never report clean for that head through this
          # checker whatever the real review said. It is neither: the bot is
          # describing work, not reporting a finding, so it is INFORMATIONAL
          # and contributes to no aggregate.
          #
          # The test is deliberately content-NEGATIVE on the part that decides
          # severity — no badge anywhere in the body, the same whole-body scan
          # everything else here uses — and structural on the part that
          # identifies the shape: a Summary heading, or the bot naming a
          # commit it made on a branch of its own. It reads no prose for
          # intent, so it does not reopen the failure family documented above
          # verdict_class.
          #
          # Both failure directions are safe. An unrecognised self-report shape
          # keeps today's behaviour exactly (findings, blocking) — that is a
          # false block, which is the direction this file always chooses. And
          # nothing badged can reach this class at all, so a real finding
          # stated in a self-report-shaped body still blocks.
          def trimmed_lines:
            (body_text | ascii_downcase | split("\n") |
              map(gsub("^[[:space:]]+|[[:space:]]+$"; "")));
          def has_summary_heading:
            (trimmed_lines |
              any(.[]; test("^#{1,6}[[:space:]]*summary[[:space:]]*$")));
          # Challenge round 1, finding challenge-r1-codex-adversarial-1
          # (2026-09-20, confirmed P1): a Summary HEADING IS NOT EVIDENCE OF
          # ANYTHING. The first version of this predicate was
          # (no badge) and (has_summary_heading or claims_own_commit), so the
          # heading alone sufficed — and because informational is excluded
          # from all three blocking scans, an unbadged prose concern written
          # under that heading became invisible where it had previously been
          # findings/exit 10. AGENTS.md § Severity gating is explicit that a
          # finding "not badged at all, is adjudicated as at least a P2", so an
          # unbadged concern IS a finding; the original safety note here
          # ("nothing badged can reach this class") only ever covered the
          # badged half of the problem.
          #
          # Two conditions now, and both are POSITIVE evidence that the bot is
          # describing its own work rather than reporting on the code:
          #
          #   1. a recognized self-work marker — the bot naming a commit it
          #      made, a PR it could not open, or a review it performed that
          #      needed no change. These are the verbatim shapes observed on
          #      harmon-devkit#665 (follow-up 3886149775) and harmon-devkit#710
          #      (top-level 5504087486).
          #   2. no finding footer. "Useful? React with 👍 / 👎." is the
          #      machine-emitted line Codex appends to a finding, and it is the
          #      same class of stable signal as the badge — not prose whose
          #      meaning has to be read.
          #
          # This is an allowlist of observed phrasings, which the long comment
          # above verdict_class warns against for the CLEAN path — and the
          # distinction is the failure direction. There, a non-match deadlocked
          # genuinely clean PRs. Here a non-match is findings: the body
          # blocks and a human adjudicates it. Drift costs a false block, never
          # a false green, which is the trade this file takes everywhere.
          def self_work_marker:
            (body_text | ascii_downcase |
              (test("committed .*on \u0060[^\u0060]+\u0060 as \u0060[0-9a-f]{7,40}\u0060") or
               test("a pull request could not be created") or
               test("reviewed commit \u0060[0-9a-f]{7,40}\u0060 and found no additional")));
          def has_finding_footer:
            (body_text | ascii_downcase | test("useful\\? react with"));
          # Challenge round 2, findings challenge-r2-codex-adversarial-1 and
          # -3 (confirmed P1, disposition RESTRUCTURE). Round 1 asked only
          # whether a self-work marker appeared ANYWHERE, so a body could
          # describe the bot's own work in one line and state an unanswered
          # concern in the next and still classify informational — the
          # concern then vanished from every blocking scan. The marker list
          # was simultaneously too tight: a self-report phrased outside the
          # three observed strings exited 10 with no way to answer it.
          #
          # The invariant, not the phrasing: **informational means the body
          # states nothing but the bot's own work.** So the test is now
          # whole-body and structural — every non-blank line outside the
          # About block must be a heading, a bold-only label (**Testing**,
          # which both observed reports use), or a list item. A free-standing
          # prose paragraph is exactly what a concern looks like and exactly
          # what a work report does not contain.
          #
          # The marker is kept as the positive half, because structure alone
          # would admit any bulleted list. Both halves are required.
          #
          # Residual, stated rather than papered over: a concern written AS a
          # bullet inside an otherwise-genuine report still classifies
          # informational. That is why this predicate is only half the
          # restructure — settle now accepts everything check blocks on,
          # so misreading in the other direction costs one recorded
          # disposition instead of a stranded head, and the classifier is free
          # to fail closed.
          # is_reviewed_commit_line rides along because it is Codex's OWN
          # whole-line metadata — the same line rest_is_boilerplate accepts
          # in a clean verdict — not prose a concern could hide in. Every other
          # shape here is structural: a heading, a bold-only label, a list
          # item.
          def self_report_line:
            (test("^#{1,6}[[:space:]]") or
             test("^\\*\\*[^*]+\\*\\*[[:space:][:punct:]]*$") or
             test("^[*+-][[:space:]]") or
             test("^[0-9]+\\.[[:space:]]") or
             is_reviewed_commit_line);
          def states_only_own_work:
            (body_text | ascii_downcase | strip_about_block | split("\n") |
              map(gsub("^[[:space:]]+|[[:space:]]+$"; "")) |
              map(select(. != "")) |
              all(self_report_line));
          def is_self_report:
            (has_severity_marker | not) and
            (has_finding_footer | not) and
            has_summary_heading and
            self_work_marker and
            states_only_own_work;
          # harmon-devkit#718's rolling "Codex Review Summary" table was
          # accepted here as a verdict surface in round 1 and SPLIT OUT in
          # challenge round 3 (findings challenge-r3-codex-adversarial-2,
          # -3, -4, -5; carried in #1117). Reading a verdict out of that
          # table meant deriving a head from parsed markdown, and three
          # consecutive rounds reproduced a false-clean or stuck-head path
          # through it: the Completed-row arm, the header/column resolution,
          # the latest-row-per-commit keying, and the comment-level freshness
          # stamp are all gone, with settle's summary binding.
          #
          # What replaces it is a REJECTION FORM rather than a parser: a
          # badged comment from the pinned actor, newer than the trigger, that
          # this checker cannot bind to a head BLOCKS until it is settled by
          # comment id (see the unbound-badged scan in check). The trigger
          # already scopes the cycle to one PR and head, so nothing has to be
          # derived from the body at all — which is what deletes the whole
          # unbindable class instead of hardening it a fourth time.
          # Restructured, not re-decided: a body that DOES open with the clean
          # sentence classifies exactly as before (badge -> findings, trailing
          # prose -> unrecognized, otherwise clean), and a body that does not
          # is still findings unless it is the unbadged self-report shape
          # above. The clean-template branch is checked first so a self-report
          # heading can never reclassify a genuine clean verdict.
          def verdict_class:
            if (first_line | startswith(clean_sentence)) then
              (if has_severity_marker then "findings"
               elif (rest_is_boilerplate | not) then "unrecognized"
               else "clean" end)
            elif is_self_report then "informational"
            else "findings" end;
JQDEFS
)

# harmon-init#1326: classify a cycle as CHARGED or EXEMPT against the
# integration cap.
#
# The cap exists to bound how many times a reviewer is asked to look at work
# that changed. A cycle whose head differs from the last reviewed head ONLY by
# a base merge that touched nothing under review re-reads identical code by
# construction — it cannot find anything the previous cycle did not — so
# charging it measures the base branch's traffic rather than the change's
# difficulty.
#
# The test is deliberately narrow, and it is a set intersection rather than a
# judgement about merge commits:
#
#   exempt  <=>  previous_head is an ANCESTOR of head (the base was merged in,
#                nothing was rewritten), AND no file the PR has under review
#                appears among the files the new commits changed.
#
# "Under review" is computed from the CURRENT head, which is what makes the
# rule self-correcting rather than a loophole:
#   - a conflict resolution edits a file under review        -> intersects -> CHARGED
#   - the author slips a real fix into the merge push        -> that file is
#     under review at the new head                           -> intersects -> CHARGED
#   - a clean merge of base commits touching other files     -> disjoint    -> EXEMPT
#
# THE INVARIANT: exempt only on positive proof. Every other outcome charges.
#
# Challenge rounds 1-3 each found a different way to be wrong about this, and
# they all shared one shape — some input the classifier could not fully
# establish, treated as if it had been. So the rule is stated once here and
# every branch below obeys it: an uncertain compare, a truncated file list, a
# state file that does not belong to this run, an unreadable patch, an
# unexpected status — each charges. Under-exempting costs one cycle, which is
# exactly the status quo this change improves on and never worse than it.
# Over-exempting spends budget the reviewer never sanctioned, and no error in
# that direction is recoverable once the cycle is gone.
classify_cycle_charge() {
    classify_prev=$1
    classify_head=$2
    classify_repo=$3
    classify_pr=$4

    if [ "$classify_prev" = "$classify_head" ]; then
        charge_class=charged
        charge_reason="head is unchanged from the last reviewed head"
        return 0
    fi

    moved_payload=$(run_gh api "repos/$classify_repo/compare/$classify_prev...$classify_head") || {
        charge_class=charged
        charge_reason="cannot compare $classify_prev...$classify_head; charging"
        return 0
    }
    # The compare API caps `files` at 300 with no truncation flag of its own,
    # so a list at the cap may be incomplete and cannot prove that nothing
    # under review moved. Per the invariant, that charges.
    # A response without a usable `files` array tells us nothing about which
    # files moved, and `// []` would turn that silence into an empty
    # intersection — an exemption granted by absence of evidence, which is the
    # one thing the invariant forbids.
    if [ "$(jq -r '.files | type' <<<"$moved_payload" 2>/dev/null)" != "array" ]; then
        charge_class=charged
        charge_reason="the compare response carried no usable file array; charging"
        return 0
    fi
    if [ "$(jq -r '(.files // []) | length' <<<"$moved_payload")" -ge 300 ]; then
        charge_class=charged
        charge_reason="the compare file list is at the API's 300-file cap and may be truncated; charging"
        return 0
    fi
    moved_status=$(jq -r '.status // "unknown"' <<<"$moved_payload")
    # "ahead" is the only status meaning the previously reviewed head is an
    # ancestor of this one. "diverged" means history was rewritten under the
    # cycle; "behind"/"identical" mean the head did not move forward. None is
    # a base merge, and each charges.
    if [ "$moved_status" != "ahead" ]; then
        charge_class=charged
        charge_reason="compare status is $moved_status, not a fast-forward base merge"
        return 0
    fi

    # Parse locally rather than with `gh --jq`: the value is needed as a ref
    # string either way, and one fewer flag on the read-only wrapper keeps its
    # surface exactly as narrow as it documents.
    classify_pr_payload=$(run_gh api "repos/$classify_repo/pulls/$classify_pr") ||
        classify_pr_payload=
    base_ref=$(jq -r '.base.ref // empty' <<<"$classify_pr_payload" 2>/dev/null) || base_ref=
    if [ -z "$base_ref" ] || [ "$base_ref" = "null" ]; then
        charge_class=charged
        charge_reason="cannot read the PR base ref; charging"
        return 0
    fi

    # Codex cloud cycle 3, P1 (confirmed): the PRIOR patch has to be compared
    # against the base it was actually reviewed against. Computing both
    # snapshots from the LIVE base hides the case this union exists to catch:
    # if the reviewed head changed file F, and the base then independently
    # lands the same final contents for F, then F drops out of both live-base
    # comparisons AND out of the net moved list — an empty intersection, and an
    # exemption, although a reviewed file left the patch. Per the invariant, a
    # historical base that cannot be established charges rather than guesses.
    classify_prev_base=$(jq -r '.last_reviewed_base_sha // empty' "$state_file" 2>/dev/null) ||
        classify_prev_base=
    if ! valid_sha "$classify_prev_base"; then
        charge_class=charged
        charge_reason="the base the previous cycle reviewed against is not recorded or not a commit SHA; charging"
        return 0
    fi

    # Challenge round 1, P1 (confirmed): "under review" cannot be read from the
    # CURRENT patch alone. A base merge that makes a reviewed file identical to
    # base — or a conflict resolution that drops the branch's edit — removes
    # that file from the current patch while it still shows up among the moved
    # files. Intersecting against only the current set then finds nothing and
    # exempts a cycle in which reviewed code really did change, or was lost.
    #
    # So compare against the union of the patch as it stood at the PREVIOUS
    # reviewed head and as it stands now. A file that leaves the patch is still
    # under review for this decision, which is the direction that matters: it
    # is exactly the case where the merge silently rewrote the change.
    # A ref may legally contain a slash (`release/2.x`), which would otherwise
    # be read as extra path segments and 404 the compare.
    # Codex, P1 (confirmed): comparing the current patch against a branch NAME
    # leaves it mutable — the name resolves when the request is made, not when
    # the payload was read. If the base advances between the two, and the new
    # base independently lands the same contents as a real fix to reviewed file
    # F, then F appears in the moved comparison but drops out of this one, and
    # a changed-code cycle is falsely exempted. Pin it to the SHA the payload
    # named, or charge.
    classify_head_base=$(jq -r '.base.sha // empty' <<<"$classify_pr_payload" 2>/dev/null) ||
        classify_head_base=
    if ! valid_sha "$classify_head_base"; then
        charge_class=charged
        charge_reason="the PR payload names no stable base commit for the current patch; charging"
        return 0
    fi
    prev_patch=$(run_gh api "repos/$classify_repo/compare/$classify_prev_base...$classify_prev") || {
        charge_class=charged
        charge_reason="cannot read the reviewed patch at $classify_prev; charging"
        return 0
    }
    head_patch=$(run_gh api "repos/$classify_repo/compare/$classify_head_base...$classify_head") || {
        charge_class=charged
        charge_reason="cannot read the reviewed patch at $classify_head; charging"
        return 0
    }

    for classify_payload in "$prev_patch" "$head_patch"; do
        [ "$(jq -r '.files | type' <<<"$classify_payload" 2>/dev/null)" = "array" ] || {
            charge_class=charged
            charge_reason="a reviewed-patch response carried no usable file array; charging"
            return 0
        }
    done
    for truncation_check in "$prev_patch" "$head_patch"; do
        [ "$(jq -r '(.files // []) | length' <<<"$truncation_check")" -lt 300 ] || {
            charge_class=charged
            charge_reason="a reviewed-patch file list is at the API's 300-file cap and may be truncated; charging"
            return 0
        }
    done

    # Self-found while driving this PR's own cycle 2: passing three full API
    # payloads as `--argjson` arguments exceeds ARG_MAX on any sizeable PR
    # ("Argument list too long"), the intersection then always fails, and the
    # classifier can never grant an exemption — silently inert on exactly the
    # PRs big enough to want one. The invariant held (it charged), which is why
    # this was a lost exemption rather than a wrong one; the payloads now go
    # through files instead of the argument vector.
    classify_tmp=$(mktemp -d -t codex-classify-XXXXXX) || {
        charge_class=charged
        charge_reason="cannot create a scratch directory for classification; charging"
        return 0
    }
    printf '%s' "$moved_payload" >"$classify_tmp/moved.json"
    printf '%s' "$prev_patch" >"$classify_tmp/prev.json"
    printf '%s' "$head_patch" >"$classify_tmp/head.json"
    overlap=$(jq -r -n \
        --slurpfile moved "$classify_tmp/moved.json" \
        --slurpfile prev "$classify_tmp/prev.json" \
        --slurpfile head "$classify_tmp/head.json" '
          ($moved[0]) as $moved | ($prev[0]) as $prev | ($head[0]) as $head |
          # Challenge round 2, P1 (confirmed): a rename is reported under the
          # NEW name plus `previous_filename`. Matching only `filename` lets a
          # merge that renames a reviewed file miss on both sides at once —
          # the moved entry names the new path, the reviewed patch the old —
          # and a file under review changes while the intersection stays
          # empty. Both names count, on both sides.
          def names: (.files // []) | map(.filename, .previous_filename) | map(select(. != null));
          ($moved | names | unique) as $changed
          | ($prev | names | unique) as $prev_files
          | ($head | names | unique) as $head_files
          | ($prev_files + $head_files | unique) as $under_review
          # Codex, P1 (confirmed): restoring F to the previous patch does not
          # restore it to the MOVED set. When the base independently lands the
          # same final contents for a reviewed file, merging that base makes F
          # leave the PR patch while the two head trees still agree on F — so
          # the net previous...head comparison omits it entirely and the
          # intersection comes back empty. A file entering or leaving the
          # reviewed patch changed under review whether or not the trees
          # differ, so the symmetric difference of the two patch file sets is
          # charged alongside the intersection.
          | (($prev_files - $head_files) + ($head_files - $prev_files)) as $patch_shift
          | (($changed - ($changed - $under_review)) + $patch_shift | unique)
          | join(", ")
        ') ||
        {
            rm -rf "$classify_tmp"
            charge_class=charged
            charge_reason="cannot intersect the moved files with the reviewed patch; charging"
            return 0
        }
    rm -rf "$classify_tmp"

    if [ -n "$overlap" ]; then
        charge_class=charged
        charge_reason="the merge changed file(s) under review: $overlap"
    else
        charge_class=exempt
        charge_reason="base merge touched no file under review"
    fi
    return 0
}

# harmon-devkit#1406: did CI on this cycle's head FAIL? Sets ci_verdict to
# `failed` or `not-failed` (anything that cannot be read is not-failed), with
# ci_detail and, for a failure, ci_failed_runs (a JSON array of run labels).
#
# Every workflow run GitHub lists for the head SHA reports its LATEST attempt,
# so a run re-run to green reads green. Only this PR's runs count. For a
# pull_request / pull_request_target run that is one whose pull_requests[]
# names exactly this PR in this repository, or — only when that list is empty,
# as it is for a fork PR's runs — one on the PR's head branch AND head
# repository; a PR run naming another PR is theirs even on the same branch,
# and one naming this PR AMONG others (two PRs sharing a head SHA) cannot be
# attributed, so its presence alone keeps the head not-failed. For every other
# event (push, workflow_dispatch, …) pull_requests[] is a best-effort
# association and is ignored: only the head branch AND head repository count,
# so a fork PR's same-named branch in the base repository is not evidence
# (thread 4260347198, 4260347206). A run counts only when its own head_sha is
# the cycle head, whatever the query asked for (review-r1-codex-verification-1).
# A head failed only when the newest run of some workflow and event concluded
# `failure` and no newest run is still pending (an obsolete run superseded by a
# newer one of its workflow and event decides nothing either way);
# cancelled, timed_out, skipped, neutral, stale, action_required and the rest
# never prove a failure, and a listing that is unreadable or incomplete proves
# nothing.
ci_head_verdict() {
    ci_verdict=not-failed
    ci_failed_runs='[]'
    ci_pr_payload=$(run_gh api "repos/$state_repo/pulls/$state_pr") || {
        ci_detail="the PR could not be read"
        return 0
    }
    ci_tmp=$(mktemp -d -t codex-ci-XXXXXX) || {
        ci_detail="cannot create a scratch directory for the CI read"
        return 0
    }
    printf '%s' "$ci_pr_payload" >"$ci_tmp/pr.json"
    if ! run_gh api --paginate --slurp \
        "repos/$state_repo/actions/runs?head_sha=$state_head&per_page=100" >"$ci_tmp/runs.json"; then
        rm -rf "$ci_tmp"
        ci_detail="the workflow runs for $state_head could not be read"
        return 0
    fi
    ci_result=$(jq -c -n --slurpfile pages "$ci_tmp/runs.json" --slurpfile pr "$ci_tmp/pr.json" \
        --arg repo "$state_repo" --argjson number "$state_pr" --arg head "$state_head" '
        ($pages[0]) as $p | ($pr[0]) as $pr | ($repo | ascii_downcase) as $repo_lc
        | ($head | ascii_downcase) as $head_lc
        | if ($p | type) != "array" or ($p | length) == 0 or
             ($p | any(type != "object" or (.workflow_runs | type) != "array"))
          then {verdict:"not-failed", detail:"the workflow-run listing is not a readable page set"}
          else [$p[].workflow_runs[]] as $all
          | if ($all | length) != $p[0].total_count or ($all | any(type != "object"))
            then {verdict:"not-failed", detail:"the workflow-run listing is incomplete"}
            else ($pr.head.ref // "") as $branch
            | ((($pr.head.repo // {}).full_name // "") | ascii_downcase) as $head_repo
            | def this_pr: .number == $number and
                (((.base.repo // {}).url // "") | ascii_downcase | endswith("/repos/" + $repo_lc));
              def on_branch: $branch != "" and $head_repo != "" and .head_branch == $branch and
                ((((.head_repository // {}).full_name // "") | ascii_downcase) == $head_repo);
              def pr_event: .event == "pull_request" or .event == "pull_request_target";
              [$all[] | select(((.head_sha // "") | ascii_downcase) == $head_lc)] as $on_head
            | [$on_head[] | select(pr_event and ((.pull_requests // []) | length) > 1
                and (.pull_requests | any(this_pr)))] as $ambiguous
            | [$on_head[] | select(
                if pr_event and ((.pull_requests // []) | length) > 0 then
                  ((.pull_requests | length) == 1 and (.pull_requests[0] | this_pr))
                else on_branch end)]
              as $mine
            # integration-r1-codex-cloud-3: pending and failure are both read
            # from the NEWEST run of each workflow and event, so an obsolete
            # queued run superseded by a newer one no longer masks its result.
            | [$mine | group_by([.workflow_id, .event])[] | max_by(.id)] as $newest
            | ([$newest[] | select(.status != "completed")] | length) as $pending
            | [$newest[] | select(.conclusion == "failure")
                | "\(.name // "workflow") #\(.id)"] as $failed
            | if ($ambiguous | length) > 0 then
                {verdict:"not-failed", detail:"\($ambiguous | length) run(s) name this PR among others and cannot be attributed"}
              elif $pending > 0 then
                {verdict:"not-failed", detail:"\($pending) run(s) of this PR are still pending"}
              elif ($failed | length) == 0 then
                {verdict:"not-failed", detail:"no latest run of this PR concluded failure"}
              else {verdict:"failed", detail:"concluded failure: \($failed | join(", "))",
                    failed_runs:$failed} end
            end
          end') || ci_result='{"verdict":"not-failed","detail":"the CI evidence could not be parsed"}'
    rm -rf "$ci_tmp"
    ci_verdict=$(jq -r '.verdict' <<<"$ci_result")
    ci_detail=$(jq -r '.detail' <<<"$ci_result")
    ci_failed_runs=$(jq -c '.failed_runs // []' <<<"$ci_result")
}

# harmon-devkit#1406: settle a cycle's charge from CI evidence when `check`
# reaches its terminal result. A review requested WITH the push (the cycle's
# recorded effective order is `with-push`) can be spent on a head whose CI then
# fails; that cycle spends the exempt ceiling instead of `integration`. It runs
# at every terminal `check`, not once, so the answer always comes from the
# latest evidence: a failure later re-run to green moves the cycle back to
# charged. Unchanged evidence writes nothing but a repair of a stale run-spend
# sidecar entry.
#
# Scoped to the run that owns the state (`check --run-id`, which already
# refuses foreign or unowned state), and only to a with-push cycle `reserve`
# charged: an after-ci order (after-ci-first's first head included, and any
# state recording no order), a carried cycle, a base-merge exemption, and an
# exempt ceiling that is undeclared, 0 or spent all leave the charge where
# `reserve` put it. The two counters move together, in the state first and then
# in the run-spend sidecar, so their sum (the cycle ordinal) never changes; a
# write that fails stops the verdict (exit 2) rather than reporting a charge
# that is not there.
#
# Read-only (`check --read-only`, `ci-split`): computes ci_split_charged /
# ci_split_exempt — the split the latest evidence implies — and writes nothing.
settle_ci_charge() {
    case "${command_name:-}" in check | ci-split) ;; *) return 0 ;; esac
    [ -n "${run_id:-}" ] || return 0
    [ -n "${state_file:-}" ] && [ -f "$state_file" ] || return 0
    scc_state=$(jq -c '.' "$state_file") ||
        die "cannot read the cycle state to settle its charge"
    scc_charged=$(jq -r '.charged_cycles // empty' <<<"$scc_state")
    scc_exempt=$(jq -r '.exempt_cycles // empty' <<<"$scc_state")
    ci_split_charged=$scc_charged
    ci_split_exempt=$scc_exempt
    [ "$(jq -r '.run_id // empty' <<<"$scc_state")" = "$run_id" ] || return 0
    [ "$(jq -r '.carry == null' <<<"$scc_state")" = true ] || return 0
    scc_now=$(jq -r 'if .ci_exempt != null then "exempt" else "charged" end' <<<"$scc_state")
    scc_order=$(jq -r '.review_order // "after-ci"' <<<"$scc_state")
    # A CI exemption can always be moved back; only a with-push cycle reserve
    # charged can gain one.
    [ "$scc_now" = exempt ] ||
        { [ "$scc_order" = with-push ] && [ "$(jq -r '.charge // "charged"' <<<"$scc_state")" = charged ]; } ||
        return 0
    valid_uint_or_zero "$scc_charged" && valid_uint_or_zero "$scc_exempt" ||
        die "persisted cycle counters are not non-negative integers (charged=$scc_charged exempt=$scc_exempt)"
    scc_cap=$(jq -r '.integration_exempt_cap // empty' <<<"$scc_state")

    ci_head_verdict
    scc_want=charged
    if [ "$ci_verdict" = failed ] && [ "$scc_order" = with-push ]; then
        if [ "$scc_now" = exempt ] ||
            { [ -n "$scc_cap" ] && [ "$((scc_exempt + 1))" -le "$scc_cap" ]; }; then
            scc_want=exempt
        fi
    fi

    if [ "$scc_want" = exempt ] && [ "$scc_now" = charged ]; then
        [ "$scc_charged" -ge 1 ] ||
            die "this cycle is recorded charged but charged_cycles is 0; repair the state rather than settling against it"
        scc_charged=$((scc_charged - 1))
        scc_exempt=$((scc_exempt + 1))
        scc_reason="CI on $state_head $ci_detail, with no run pending: this review was spent on a head CI rejected, so it spends integration_exempt"
        scc_update='.ci_exempt = {reserved_reason:(.charge_reason // ""), failed_runs:$runs}
            | .charge = "exempt" | .charge_reason = $reason'
    elif [ "$scc_want" = charged ] && [ "$scc_now" = exempt ]; then
        [ "$scc_exempt" -ge 1 ] ||
            die "this cycle is recorded CI-exempt but exempt_cycles is 0; repair the state rather than settling against it"
        scc_charged=$((scc_charged + 1))
        scc_exempt=$((scc_exempt - 1))
        scc_reason=$(jq -r '.ci_exempt.reserved_reason' <<<"$scc_state")
        scc_update='.charge = "charged" | .charge_reason = $reason | .ci_exempt = null'
    else
        scc_update=
    fi
    ci_split_charged=$scc_charged
    ci_split_exempt=$scc_exempt
    [ "$read_only" = 0 ] && [ "$command_name" = check ] || return 0

    scc_spend="${state_file%.json}.spend.json"
    if [ -z "$scc_update" ]; then
        # Thread 4260347217: a settlement interrupted between the state write and
        # the sidecar write leaves the state right and the sidecar stale, and
        # unchanged evidence would never revisit it. The state is already
        # written, so repairing the sidecar entry keeps the state-first order.
        scc_recorded=$(jq -c --arg r "$run_id" '.[$r] // null' "$scc_spend" 2>/dev/null) ||
            scc_recorded=unreadable
        [ "$scc_recorded" != "{\"charged\":$scc_charged,\"exempt\":$scc_exempt}" ] || return 0
        { [ -f "$scc_spend" ] || printf '{}' >"$scc_spend"; } &&
            jq --arg r "$run_id" --argjson c "$scc_charged" --argjson e "$scc_exempt" \
                '.[$r] = {charged: $c, exempt: $e}' "$scc_spend" >"${scc_spend}.next" 2>/dev/null &&
            mv "${scc_spend}.next" "$scc_spend" ||
            {
                rm -f "${scc_spend}.next"
                die "cannot repair the run-spend sidecar $scc_spend to match the cycle state"
            }
        printf 'codex-cloud-review: %s\n' \
            "repaired the run-spend sidecar to match the cycle state ($scc_charged charged / $scc_exempt exempt)" >&2
        return 0
    fi

    # Same layout `mark_terminally_reviewed` writes, so the next terminal
    # `check` rewrites identical bytes — the readiness gate compares them.
    scc_next=$(jq --arg reason "$scc_reason" --argjson runs "$ci_failed_runs" \
        --argjson c "$scc_charged" --argjson e "$scc_exempt" \
        "$scc_update | .charged_cycles = \$c | .exempt_cycles = \$e" <<<"$scc_state") ||
        die "cannot compose the settled charge"

    # State first, then the run-spend sidecar — `reserve`'s order, for its
    # reason: a failure leaves "state settled, sidecar not yet", which the next
    # reservation reads back from the state, never "sidecar settled, state not",
    # which nothing corrects. A sidecar write that fails restores the state.
    scc_state_snapshot=$(cat "$state_file") ||
        die "cannot snapshot the cycle state to settle its charge"
    printf '%s\n' "$scc_next" >"${state_file}.ci-next" 2>/dev/null &&
        chmod 600 "${state_file}.ci-next" && mv "${state_file}.ci-next" "$state_file" ||
        {
            rm -f "${state_file}.ci-next"
            die "cannot write the settled charge; the cycle's charge is left as it was"
        }
    { [ -f "$scc_spend" ] || printf '{}' >"$scc_spend"; } &&
        jq --arg r "$run_id" --argjson c "$scc_charged" --argjson e "$scc_exempt" \
            '.[$r] = {charged: $c, exempt: $e}' "$scc_spend" >"${scc_spend}.next" 2>/dev/null &&
        mv "${scc_spend}.next" "$scc_spend" ||
        {
            rm -f "${scc_spend}.next"
            printf '%s\n' "$scc_state_snapshot" >"$state_file" 2>/dev/null || true
            die "cannot record the settled charge in $scc_spend; the cycle's charge is left as it was"
        }
    printf 'codex-cloud-review: %s\n' \
        "cycle on $state_head settled $scc_want from CI evidence ($ci_detail)" >&2
}

# harmon-devkit#1376: the three [stage.integration].review_trigger values.
valid_review_trigger() {
    case "$1" in after-ci | with-push | after-ci-first) return 0 ;; *) return 1 ;; esac
}

# The order a cycle's review is requested in: `after-ci` or `with-push`, for a
# valid trigger ($1) and remediation-push count ($2). `after-ci-first` waits on
# the PR's first head and requests with every push after it.
effective_order() {
    case "$1" in
    after-ci) printf after-ci ;;
    with-push) printf with-push ;;
    after-ci-first) if [ "$2" = 0 ]; then printf after-ci; else printf with-push; fi ;;
    esac
}

# Retry, carry and exemption classification must see the same spent history.
# Discovery is only for settlement checks, never for granting cap extensions.
settlement_record_dir() {
    local lookup_run_id common
    if [ -n "$record_dir" ]; then
        printf '%s' "$record_dir"
        return 0
    fi
    lookup_run_id=${run_id:-$(jq -r '.run_id // empty' "$state_file")}
    if [[ "$lookup_run_id" =~ ^[A-Za-z0-9._-]+$ ]] && [ "$lookup_run_id" != "." ] && [ "$lookup_run_id" != ".." ]; then
        common=$(git -C "${repo_dir:-.}" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || common=
        if [ -n "$common" ] && [ -f "$common/dev-flow-v2/runs/$lookup_run_id/run.json" ]; then
            printf '%s' "$common/dev-flow-v2/runs/$lookup_run_id"
        fi
    fi
}

case "$command_name" in
trigger-timing)
    # harmon-devkit#1376: a pure answer, so the ordering each value implies is
    # decided in one tested place instead of by every caller's reading.
    [ -n "$review_trigger" ] && [ -n "$remediation" ] || usage
    valid_review_trigger "$review_trigger" ||
        die "--review-trigger must be one of after-ci, with-push, after-ci-first"
    valid_uint_or_zero "$remediation" || die "--remediation must be a non-negative integer"
    trigger_order=$(effective_order "$review_trigger" "$remediation")
    jq -cn --arg trigger "$review_trigger" --argjson remediation "$remediation" \
        --arg order "$trigger_order" \
        '{review_trigger:$trigger, remediation:$remediation, order:$order}'
    ;;

reserve)
    [ -n "$repo" ] && [ -n "$pr" ] && [ -n "$head" ] && [ -n "$attempt" ] ||
        usage
    valid_repo "$repo" || die "invalid repository: $repo"
    valid_uint "$pr" || die "invalid PR number: $pr"
    valid_sha "$head" || die "head must be a full 40-hex commit"
    valid_uint "$timeout_min" || die "timeout must be a positive integer"
    case "$attempt" in 1 | 2) ;; *) die "attempt must be 1 or 2" ;; esac
    if { [ -n "$run_id" ] || [ -n "$record_dir" ]; } && [ "$attempt" = 1 ]; then
        [ "$timeout_min_set" = 1 ] ||
            die "owner reserve with --run-id or --record requires explicit --timeout-min of at least 10 minutes; no reservation was written"
        [ "$timeout_min" -ge 10 ] ||
            die "owner reserve with --run-id or --record requires --timeout-min of at least 10; no reservation was written"
    fi
    # harmon-devkit#1406: the exempt ceiling is persisted for `check`, so a
    # value that is not a count must never reach the state.
    for reserve_cap in "$integration_cap" "$integration_exempt_cap"; do
        [ -z "$reserve_cap" ] || valid_uint_or_zero "$reserve_cap" ||
            die "--integration-cap and --integration-exempt-cap must be non-negative integers"
    done
    [ -z "$remediation" ] || valid_uint_or_zero "$remediation" ||
        die "--remediation must be a non-negative integer"
    [ -z "$review_trigger" ] || valid_review_trigger "$review_trigger" ||
        die "--review-trigger must be one of after-ci, with-push, after-ci-first"
    asset_freshness_check "$pr" "$repo"
    # harmon-devkit#1189: right after a push GitHub routinely reports the
    # previous head for a few seconds, so a reservation taken immediately
    # refused a benign race — and a caller that masked that refusal posted the
    # trigger anyway and stranded it when `attach` failed. Waiting a bounded
    # time turns the race into a pass. The bound is overridable so tests run
    # fast; the wait holds the state lock deliberately, since nothing else may
    # reserve this PR while its head is still being confirmed.
    RESERVE_HEAD_WAIT_MAX_SEC=120
    # The shortest budget a read inside the wait gets, so a read started with
    # a second of wait left can still complete rather than always timing out.
    RESERVE_HEAD_READ_FLOOR_SEC=5
    head_wait_sec=${CODEX_RESERVE_HEAD_WAIT_SEC:-30}
    head_poll_sec=${CODEX_RESERVE_HEAD_POLL_SEC:-2}
    # Bounded by digit count BEFORE any numeric test (Codex thread
    # 4117865234): a value past bash's integer range makes `[ -gt ]` error
    # instead of compare, and the poll value then reached `sleep` unchecked.
    grep -Eq '^(0|[1-9][0-9]{0,2})$' <<<"$head_wait_sec" ||
        die "CODEX_RESERVE_HEAD_WAIT_SEC must be a non-negative integer of at most three digits"
    # The wait holds the state lock, so its bound is capped: an operator
    # override may shorten or lengthen it, never make it unbounded.
    [ "$head_wait_sec" -le "$RESERVE_HEAD_WAIT_MAX_SEC" ] ||
        die "CODEX_RESERVE_HEAD_WAIT_SEC must be at most $RESERVE_HEAD_WAIT_MAX_SEC"
    grep -Eq '^(0|[1-9][0-9]{0,2})$' <<<"$head_poll_sec" ||
        die "CODEX_RESERVE_HEAD_POLL_SEC must be a non-negative integer of at most three digits"
    acquire_state_lock

    head_wait_started=$SECONDS
    while :; do
        reserve_clamp_read
        provider_status=0
        live_head=$(provider_head "$pr" "$repo") || provider_status=$?
        if [ "$provider_status" -eq 3 ]; then
            die "PR is ${live_head:-not open} — a closed or merged PR has no review cycle to reserve"
        elif [ "$provider_status" -ne 0 ]; then
            die "cannot confirm the open PR head"
        fi
        [ "$live_head" != "$head" ] || break
        head_wait_elapsed=$((SECONDS - head_wait_started))
        [ "$head_wait_elapsed" -lt "$head_wait_sec" ] || break
        # The poll interval is uncapped, so never sleep past the remaining
        # wait: the wait bound is what bounds how long the lock is held.
        head_wait_sleep=$((head_wait_sec - head_wait_elapsed))
        [ "$head_poll_sec" -ge "$head_wait_sleep" ] || head_wait_sleep=$head_poll_sec
        sleep "$head_wait_sleep"
    done
    if [ "$live_head" != "$head" ]; then
        # Still different after the bound, which is one of two answers that
        # need opposite responses: GitHub is still behind (the head it reports
        # is a predecessor of the requested one — re-run `reserve`), or the PR
        # moved past the requested head (rewritten or superseded — no retry
        # against this head can succeed).
        # Only a positive ancestry answer earns the retryable exit 18; an
        # unreadable one is the non-retryable refusal, because re-running
        # `reserve` against a head that was superseded can never succeed.
        head_lag_status=
        reserve_clamp_read
        if valid_sha "$live_head"; then
            head_lag_status=$(run_gh api "repos/$repo/compare/${live_head}...${head}" 2>/dev/null |
                jq -r '.status // empty' 2>/dev/null) || head_lag_status=
        fi
        if [ "$head_lag_status" = ahead ]; then
            printf 'codex-cloud-review: %s\n' "PR head lagging: after ${head_wait_sec}s GitHub still reports $live_head, a predecessor of $head; nothing was reserved and no trigger may be posted — re-run reserve once, and if it exits 18 again, report a blocker" >&2
            exit 18
        fi
        if [ -n "$head_lag_status" ]; then
            die "PR head changed before reservation: GitHub reports ${live_head}, which is not a predecessor of $head — head rewritten or superseded; do not post the trigger, and do not retry reserve for this head"
        fi
        die "PR head changed before reservation: GitHub reports ${live_head}, and its ancestry to $head could not be read, so a lag is not proven — do not post the trigger, and do not retry reserve for this head"
    fi
    gh_call_timeout_cap=

    superseded_reservations='[]'
    spent_reservations='[]'
    trigger_floor=null
    previous_head_trigger_comment_id=null
    replaced_trigger_comment_id=
    carried_first_trigger_comment_id=
    if [ -f "$state_file" ]; then
        read_state
        old_repo=$(jq -r '.repo' "$state_file")
        old_pr=$(jq -r '.pr' "$state_file")
        old_head=$(jq -r '.head' "$state_file")
        old_attempt=$(jq -r '.attempt' "$state_file")
        old_phase=$(jq -r '.phase' "$state_file")
        previous_head_trigger_comment_id=$(jq -r '.previous_head_trigger_comment_id // null' "$state_file")
        if [ "$old_head" != "$head" ]; then
            previous_head_trigger_comment_id=$(jq -r '.trigger_comment_id // .previous_trigger_comment_id // .previous_head_trigger_comment_id // null' "$state_file")
        fi
        if [ "$previous_head_trigger_comment_id" != null ]; then
            valid_uint "$previous_head_trigger_comment_id" || die "invalid previous-head trigger anchor"
        fi
        superseded_reservations=$(jq -c '.superseded_reservations // []' "$state_file")
        spent_reservations=$(jq -c '.spent_reservations // []' "$state_file")
        if jq -e '.trigger_floor != null' "$state_file" >/dev/null; then
            trigger_floor=$(jq -er '.trigger_floor | select(type == "number" and . >= 0 and floor == .)' "$state_file") ||
                die "reservation has an invalid trigger floor"
        elif [ "$old_phase" = spent ]; then
            die "settled reservation has no valid trigger floor"
        fi
        [ "$old_repo" = "$repo" ] && [ "$old_pr" = "$pr" ] ||
            die "state belongs to a different PR"
        jq -e --arg h "$head" 'all(.spent_reservations[]?; .head != $h)' "$state_file" >/dev/null ||
            die "a reservation with an uncertain POST was already spent on this head"
        # Review round 3, P1 (confirmed): `check` refuses to resume state owned
        # by another run and tells the caller to reserve fresh — but every
        # guard below is written for state belonging to THIS run, so the same
        # head would then be refused as a duplicate trigger and an unresolved
        # reservation. The caller had no move left. State from a different run
        # is this run's history of nothing at all, so treat it as absent: a
        # fresh attempt-1 reservation, with the totals restarting (they are
        # already reset by the run-scope branch further down).
        foreign_run_state=0
        if [ -n "$run_id" ]; then
            old_run_id=$(jq -r '.run_id // empty' "$state_file")
            # Unowned state is not this run's either. State written before run
            # scoping existed records no owner, and treating that as "mine"
            # rejects a legitimate same-head fresh reservation as a duplicate
            # while letting its counters be inherited on a different head. A
            # scoped call handles a missing owner exactly like a different
            # one; the unresolved-reservation guard above is unaffected and
            # still blocks a write-ahead record whoever owns it.
            if [ "$old_run_id" != "$run_id" ]; then
                foreign_run_state=1
            fi
        fi
        # Duplicate round-3 pass, P1 (confirmed): foreign ATTACHED state is
        # replaceable, foreign RESERVED state is not. `reserved` is the
        # write-ahead record taken before the trigger is posted, so another
        # run sitting in it may already have a live `@codex review` out.
        # Overwriting that record loses the only reconciliation for it, and
        # the other run can then attach its trigger to this run's state —
        # duplicate or misattributed cycles. The run-scope bypass below must
        # therefore not extend to it: an unresolved reservation stays blocked
        # whoever owns it, which is what the reserve-before-write contract
        # requires.
        prior_receipt_mode=
        if [ "$foreign_run_state" = "0" ] && [ -n "$record_dir" ] && [ "$attempt" = 1 ] &&
            jq -e '.last_reviewed_head == .head and (.last_reviewed_verdict == "clean" or .last_reviewed_verdict == "findings")' "$state_file" >/dev/null; then
            prior_receipt_mode=$(node "$SCRIPT_DIR/../../dev-flow-support/assets/lib/integrator-review-authority.mjs" \
                require-receipt "$record_dir" "$state_file") ||
                die "prior terminal review must be receipted before reserving another cycle"
        fi
        if [ "$foreign_run_state" = "0" ] && [ "$old_head" = "$head" ] && [ "$attempt" = 2 ]; then
            retry_record_dir=$(settlement_record_dir)
            if [ -n "$retry_record_dir" ]; then
                reserve_elig_err=
                if ! reserve_elig_err=$(node "$SCRIPT_DIR/../../dev-flow-support/assets/lib/integrator-review-authority.mjs" \
                    require-reserve-eligible "$retry_record_dir" "$state_file" 2>&1); then
                    if [[ "$reserve_elig_err" == *integration-settled-review-no-carry:* ]]; then
                        die "this review cycle was settled as spent history; reserve attempt 1 on the moved head"
                    fi
                    die "cannot verify settled review state against $retry_record_dir: $reserve_elig_err"
                fi
            fi
        fi
        if [ "$old_phase" = "reserved" ]; then
            die "an unresolved reservation must be reconciled before replacing its head"
        fi
        if [ "$foreign_run_state" = "1" ]; then
            [ "$attempt" = "1" ] ||
                die "a reservation replacing another run's state must begin at attempt 1"
        fi
        # Challenge round 2, findings `challenge-r2-codex-adversarial-5`
        # and `-6` (2026-09-20, both confirmed P2, disposition DELETE):
        # round 1's item-B carve-out — a fresh attempt-1 reservation once a
        # recorded reset time had passed — is gone, and its round-1
        # disposition is reversed by the orchestrator on the round-2 record.
        # It opened on any past timestamp scraped from the body (so a reply
        # naming an old date re-triggered a reviewer that had just refused,
        # the exact waste harmon-devkit#573 measured), it could never open in
        # the observed case (no observed reply carries a reset time), and it
        # could not open even when one did, because the extractor accepted
        # minute resolution while `valid_time` requires seconds. It also gave
        # a guard whose whole value is having exactly one same-head
        # reservation route a second one.
        #
        # The underlying concern is real and is NOT dropped: giving a
        # quota-exhausted head a safe recovery route is carried in #1115. Until
        # then the documented behaviour stands — report the blocker, and let a
        # push or an operator clear the state.
        if [ "$foreign_run_state" = "1" ]; then
            :
        elif [ "$old_phase" = "spent" ]; then
            [ "$attempt" = "1" ] || die "a replacement reservation must begin at attempt 1"
        elif [ "$old_phase" = "released" ]; then
            [ "$attempt" = "1" ] || die "a released reservation must restart at attempt 1"
            if [ "$old_head" = "$head" ]; then
                # Release removes an unposted attempt, never this head's
                # trigger history (including a first trigger since deleted).
                replaced_trigger_comment_id=$(jq -r '.previous_trigger_comment_id // empty' "$state_file")
                carried_first_trigger_comment_id=$(jq -r \
                    '.first_trigger_comment_id // .previous_trigger_comment_id // empty' "$state_file")
            fi
        elif [ "$old_head" = "$head" ]; then
            [ "$old_attempt" = "1" ] && [ "$attempt" = "2" ] &&
                [ "$old_phase" = "attached" ] ||
                die "refusing an uncontrolled duplicate trigger for this head"
            # harmon-devkit#1014 ruling 2: this reservation is about to
            # overwrite an attached attempt-1 state that itself carried a
            # trigger comment — that trigger is real same-head history, not
            # nothing, so the fresh reserved payload below must carry it
            # forward as `previous_trigger_comment_id` rather than the
            # attempt-1 shape's hardcoded `null`. `attach` (above) still owns
            # recomputing this field from live GitHub evidence once a new
            # trigger is attached; this is only the value in between.
            replaced_trigger_comment_id=$(jq -r '.trigger_comment_id // empty' "$state_file")
            # Review round 4, finding `review-r4-codex-verification-1`
            # (confirmed P1, REPRODUCED): round 3 carried `reserved_at`
            # forward here so the unbound-badge scan could bound on it. That
            # made every attempt-2 `attach` read run under the one-second
            # clamp, because `attach` sets no `requested_at` and `run_gh`
            # therefore anchors its per-call budget on the reservation, which
            # attempt 2 always finds elapsed. Five reads, two of them
            # pagination sweeps, one second each: the re-trigger could not be
            # attached at all, and the head stuck at `phase="reserved"`.
            #
            # The carry is GONE and `reserved_at` is stamped fresh per attempt
            # again, because the scan no longer needs a clock at all — see the
            # unbound-badge scan for the id-ordered invariant that replaced it.
            # What DOES survive a re-reservation is the head FIRST TRIGGER id
            # below, which is an id rather than a deadline and so cannot
            # starve a fetch budget.
            #
            # Review round 5, finding `review-r5-codex-verification-2`
            # (confirmed P2): this read the new field alone while `check`
            # degrades a pre-field state with `// .trigger_comment_id`. So a
            # state written before the field existed lost its anchor across the
            # re-reservation, `attach` then filled the null with the SECOND
            # trigger, and a badge answering the first one dropped below the
            # boundary. Same fallback as `check`, for the same one upgrade
            # case: the old state is `attached` here by the guard above, so its
            # `trigger_comment_id` is the only first-trigger evidence there is.
            carried_first_trigger_comment_id=$(jq -r \
                '.first_trigger_comment_id // .trigger_comment_id // empty' \
                "$state_file")
        else
            [ "$attempt" = "1" ] ||
                die "a new head must begin at attempt 1"
        fi
        if [ -z "$finder_slug" ]; then
            trigger_floor=$(visible_trigger_floor "$repo" "$pr" "$trigger_floor") || exit 2
        fi
    elif [ "$attempt" != "1" ]; then
        die "attempt 2 requires an attached attempt-1 state"
    fi

    # The base this cycle is reviewed against, recorded now so a LATER cycle can
    # compare the prior patch against the base it actually had rather than the
    # live one (see classify_cycle_charge's historical-base note).
    reserve_base_sha=$(run_gh api "repos/$repo/pulls/$pr" 2>/dev/null |
        jq -r '.base.sha // empty' 2>/dev/null) || reserve_base_sha=
    valid_sha "$reserve_base_sha" || reserve_base_sha=

    reserved_at=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
    # Settlements PERSIST as head-level statements for the record, but they
    # never CERTIFY a later attempt. Attempt 2 of the same head keeps them so
    # the cycle does not re-block on a finding a human already disposed of, and
    # so the record of what was decided survives the reservation; a different
    # head invalidates them and this payload starts empty.
    #
    # What persistence does not buy is a verdict. The `disposed_applied` exit
    # still requires a disposed result NEWER than the latest trigger
    # (`> $requested` there), because re-triggering asks for a new review and
    # an older settlement says nothing about what that review found — the case
    # `an earlier settled finding cannot make a re-trigger clean without new
    # evidence` pins exactly that. Challenge round 3's finding
    # `challenge-r3-codex-adversarial-10` proposed removing the filter and was
    # adjudicated DECLINED as a false positive against this invariant: the
    # change is a fail-open, and it makes that pinned case fail.
    carried_settled='[]'
    if [ -f "$state_file" ] && [ "$(jq -r '.head' "$state_file")" = "$head" ]; then
        carried_settled=$(jq -c '.settled // []' "$state_file")
    fi

    # harmon-init#1326: the two cycle counters this stage spends. They persist
    # across heads in this same state file, because the ceilings they answer to
    # bound the STAGE, not a single cycle.
    # Codex cloud cycle 3, P1 (confirmed): the documented quota-recovery path
    # removes the cycle state, and these totals used to live only there — so an
    # operator following the documented procedure silently forgot the run's
    # spend, could then exceed the ceiling, and afterwards produced counters
    # that disagree with the run-wide cycle ordinal and block readiness. (I did
    # exactly this twice while driving this PR.) The totals bound a RUN, so they
    # persist in a run-keyed sidecar that outlives any one cycle's state.
    spend_file="${state_file%.json}.spend.json"
    carried_charged=0
    carried_exempt=0

    # Claude cloud reviewer, P1 (confirmed): recovery used to be gated on the state
    # file being ABSENT. But `reserve` supports a second path where the state
    # exists and simply is not this run's — the foreign/unowned branch — and
    # that path reset both counters to 0 without ever consulting the sidecar.
    # Run A reserves on PR P; run B replaces the state; run A returns and gets
    # a fresh full integration cap. Invisible to the gate's cross-check too,
    # because after the reset the state and the reported split agree with each
    # other.
    #
    # The question is not "does a state file exist" but "does it carry THIS
    # run's counters". An unscoped call (no --run-id) keeps the old behaviour
    # and reads whatever the state holds.
    state_carries_my_counters=0
    if [ -f "$state_file" ]; then
        state_run_id=$(jq -r '.run_id // empty' "$state_file")
        if [ -z "$run_id" ] || [ "$run_id" = "$state_run_id" ]; then
            state_carries_my_counters=1
        fi
    fi

    if [ "$state_carries_my_counters" = "1" ]; then
        carried_charged=$(jq -r '.charged_cycles // 0' "$state_file")
        carried_exempt=$(jq -r '.exempt_cycles // 0' "$state_file")
        # Read back as arithmetic against a ceiling, so a hand-edited or
        # truncated state must not quietly become a budget.
        valid_uint_or_zero "$carried_charged" && valid_uint_or_zero "$carried_exempt" ||
            die "persisted cycle counters are not non-negative integers (charged=$carried_charged exempt=$carried_exempt)"
    elif [ -n "$run_id" ] && [ -f "$spend_file" ]; then
        # ABSENT is fine: no record means nothing spent. PRESENT BUT UNUSABLE
        # is not — that is unknown spend, and unknown spend is never room to
        # spend more.
        jq -e . "$spend_file" >/dev/null 2>&1 ||
            die "the run-spend sidecar $spend_file is unreadable; the run's spend cannot be established — repair or remove it deliberately rather than reserving against unknown spend"
        if jq -e --arg r "$run_id" 'has($r)' "$spend_file" >/dev/null 2>&1; then
            recovered_charged=$(jq -r --arg r "$run_id" '.[$r].charged // empty' "$spend_file" 2>/dev/null) || recovered_charged=
            recovered_exempt=$(jq -r --arg r "$run_id" '.[$r].exempt // empty' "$spend_file" 2>/dev/null) || recovered_exempt=
            valid_uint_or_zero "$recovered_charged" && valid_uint_or_zero "$recovered_exempt" ||
                die "the run-spend sidecar records an unusable entry for run $run_id (charged=$recovered_charged exempt=$recovered_exempt); repair it rather than reserving against unknown spend"
            carried_charged=$recovered_charged
            carried_exempt=$recovered_exempt
        fi
    fi
    charge_class=charged
    charge_reason="no persisted prior reviewed head; charging"
    payload_ci_exempt=null
    # harmon-devkit#1406, thread 4260347189: the EFFECTIVE order this cycle is
    # requested in, which is what decides whether CI can make it exempt —
    # `after-ci-first` on the PR's first head is an after-ci cycle. Without
    # --remediation an after-ci-first order is unknown, and unknown is after-ci.
    review_order=after-ci
    if [ -n "$review_trigger" ] && { [ "$review_trigger" != after-ci-first ] || [ -n "$remediation" ]; }; then
        review_order=$(effective_order "$review_trigger" "${remediation:-0}")
    fi
    if [ "$attempt" = "1" ]; then
        # Attempt 1 of a head is a NEW cycle, and the only thing that spends a
        # ceiling. Classify it, then charge whichever counter it belongs to.
        # Challenge round 1, P1 (confirmed): the previous reviewed head is
        # DERIVED from persisted state, never taken on a caller's word. The
        # state already records it, and a caller free to name any SHA can
        # manufacture an exemption: given reviewed head A, a fix commit B and
        # a base merge C, passing B classifies only B...C and exempts a cycle
        # in which A...C changed reviewed code. `--previous-head` may now only
        # RESTATE what state already says, so a caller that disagrees with the
        # record is refused rather than believed.
        classify_prev_head=
        if [ -f "$state_file" ]; then
            # Only a head that actually received a terminal verdict is a
            # "previously reviewed head"; absent that, there is nothing proven
            # to compare against and the cycle charges.
            classify_prev_head=$(jq -r '.last_reviewed_head // empty' "$state_file")
            [ "$classify_prev_head" != "$head" ] || classify_prev_head=
        fi
        if [ -n "$previous_head" ]; then
            valid_sha "$previous_head" ||
                die "--previous-head must be a full 40-hex commit"
            [ -n "$classify_prev_head" ] ||
                die "--previous-head was supplied but no persisted prior head exists to confirm it against"
            [ "$previous_head" = "$classify_prev_head" ] ||
                die "--previous-head $previous_head disagrees with the persisted last-reviewed head $classify_prev_head"
        fi
        # Per the invariant: an exemption rests on the persisted record of what
        # the last cycle reviewed, so that record must belong to THIS run. When
        # the caller names a run and state carries a different one — or none at
        # all — the prior head is not this run's history and cannot license an
        # exemption, whatever it says.
        if [ -n "$run_id" ] && [ "$(jq -r '.run_id // empty' "$state_file" 2>/dev/null)" != "$run_id" ]; then
            classify_prev_head=
            charge_reason="the persisted state belongs to a different run; charging"
        fi
        if [ "${prior_receipt_mode:-}" = "settled" ]; then
            classify_prev_head=
            charge_reason="prior terminal review was settled as spent history; charging"
        elif [ -n "$classify_prev_head" ] && [ -z "$record_dir" ]; then
            reserve_record_dir=$(settlement_record_dir)
            if [ -n "$reserve_record_dir" ]; then
                reserve_elig_err=
                if ! reserve_elig_err=$(node "$SCRIPT_DIR/../../dev-flow-support/assets/lib/integrator-review-authority.mjs" \
                    require-reserve-eligible "$reserve_record_dir" "$state_file" 2>&1); then
                    if [[ "$reserve_elig_err" == *integration-settled-review-no-carry:* ]]; then
                        classify_prev_head=
                        charge_reason="prior terminal review was settled as spent history; charging"
                    else
                        die "cannot verify settled review state against $reserve_record_dir: $reserve_elig_err"
                    fi
                fi
            fi
        fi
        if [ -n "$classify_prev_head" ]; then
            classify_cycle_charge "$classify_prev_head" "$head" "$repo" "$pr"
        fi
        # Review round 1, P1 (confirmed): a cap is a CEILING, and a ceiling
        # enforced only by the readiness gate is enforced after the money is
        # spent — the prescribed sequence posts the trigger immediately after
        # this reservation, so the review has already run by the time the gate
        # objects. Refuse the reservation instead, at the one point where the
        # spend is still preventable.
        # The resolver produces exactly two shapes — equal to the charged cap, or
        # 0 on a historical decode — so any other pair describes a policy that
        # cannot exist. Refusing it here, before a trigger is posted, is the
        # point: a caller passing `--integration-cap 4 --integration-exempt-cap
        # 99` could otherwise have cycles 5..99 approved as exempt.
        if [ -n "$integration_exempt_cap" ] && [ -n "$integration_cap" ]; then
            [ "$integration_exempt_cap" = "0" ] ||
                [ "$integration_exempt_cap" = "$integration_cap" ] ||
                die "--integration-exempt-cap ($integration_exempt_cap) must be 0 or equal to --integration-cap ($integration_cap); no resolved policy produces any other pair"
        fi
        # An exempt ceiling of 0 is not "no exempt budget left", it is a policy
        # with no exemption at all — what every historical (legacy/v1) decode
        # resolves to, because those shapes spend one shared total. Refusing
        # there would cap a migration run earlier than its own merge-base
        # policy allowed. Charge the cycle to the budget that does exist
        # instead; the exemption simply does not apply under that policy.
        # An exempt ceiling of 0 is a policy with no exemption (every historical
        # decode). An UNDECLARED ceiling is an unknown one — and by the
        # governing invariant unknown charges. Both collapse to the same
        # outcome, which also makes a caller pinned before this flag existed
        # degrade to today's behaviour rather than into a run the gate will
        # refuse to promote (Claude cloud reviewer, P2, confirmed).
        if [ "$charge_class" = "exempt" ] &&
            { [ -z "$integration_exempt_cap" ] || [ "$integration_exempt_cap" = "0" ]; }; then
            charge_class=charged
            if [ -z "$integration_exempt_cap" ]; then
                charge_reason="$charge_reason (charged: no exempt ceiling was declared)"
            else
                charge_reason="$charge_reason (charged: this policy has no exempt ceiling)"
            fi
        fi
        if [ "$charge_class" = "exempt" ]; then
            [ -z "$integration_exempt_cap" ] ||
                [ "$((carried_exempt + 1))" -le "$integration_exempt_cap" ] ||
                die "this cycle is exempt but the exempt ceiling ($integration_exempt_cap) is already spent; no cycle remains to reserve"
        fi
    else
        # Attempt 2 re-triggers the SAME cycle after an incomplete first
        # attempt. Re-classifying would be wrong twice over: the head has not
        # moved, and charging again would make a flaky reviewer cost budget
        # that the change never asked for. Carry attempt 1's verdict.
        charge_class=$(jq -r '.charge // "charged"' "$state_file")
        charge_reason=$(jq -r '.charge_reason // ""' "$state_file")
        # The same cycle keeps the trigger it was reserved under. State written
        # before the field existed records none, and that cycle ran today's
        # serial order, so it reads as `after-ci` — otherwise a retry that
        # passes `--review-trigger after-ci` against it would be refused.
        recorded_review_trigger=$(jq -r '.review_trigger // "after-ci"' "$state_file")
        [ -z "$review_trigger" ] || [ "$review_trigger" = "$recorded_review_trigger" ] ||
            die "--review-trigger $review_trigger disagrees with the trigger attempt 1 was reserved under ($recorded_review_trigger)"
        review_trigger=$recorded_review_trigger
        # The same cycle keeps its effective order; a retry may only restate
        # it. State written before the field existed records none and adopts.
        if [ "$(jq -r 'has("review_order")' "$state_file")" = true ]; then
            recorded_review_order=$(jq -r '.review_order // "after-ci"' "$state_file")
            [ -z "$remediation" ] ||
                [ "$(effective_order "$review_trigger" "$remediation")" = "$recorded_review_order" ] ||
                die "--remediation $remediation gives a $review_trigger cycle the order $(effective_order "$review_trigger" "$remediation"), but attempt 1 was reserved under $recorded_review_order"
            review_order=$recorded_review_order
        elif [ -n "$remediation" ]; then
            review_order=$(effective_order "$review_trigger" "$remediation")
        else
            review_order=after-ci
        fi
        # harmon-devkit#1406: the same cycle keeps the exempt ceiling it was
        # reserved under and any CI settlement `check` already made on it, so
        # `check` can still move it back if that settlement stops holding.
        payload_ci_exempt=$(jq -c '.ci_exempt // null' "$state_file")
        # challenge-r2-codex-adversarial-1: a retry may only RESTATE that
        # ceiling, as it may only restate the trigger — a different one would
        # let `check` settle this cycle against a ceiling it was never reserved
        # under. Recorded "none" is a value too. Only state written before the
        # field existed (no key at all) adopts the flag, as for the trigger.
        if [ "$(jq -r 'has("integration_exempt_cap")' "$state_file")" = true ]; then
            recorded_exempt_cap=$(jq -r '.integration_exempt_cap // empty' "$state_file")
            [ -z "$integration_exempt_cap" ] || [ "$integration_exempt_cap" = "$recorded_exempt_cap" ] ||
                die "--integration-exempt-cap $integration_exempt_cap disagrees with the exempt ceiling attempt 1 was reserved under (${recorded_exempt_cap:-none})"
            integration_exempt_cap=$recorded_exempt_cap
        fi
    fi
    # One accounting function serves reserve, the exit engine, renderer and gate.
    # Only attempt 1 adds spend; retries retain the same cumulative snapshot.
    accounting_module="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../dev-flow-support/assets/lib" && pwd -P)/cap-authorizations.mjs"
    accounting_args=(--cycle "$(jq -cn --argjson c "$carried_charged" --argjson e "$carried_exempt" '{cycle:($c+$e),charged:$c,exempt:$e}')")
    [ -z "$integration_cap" ] || accounting_args+=(--cap "$integration_cap")
    [ -z "$record_dir" ] || accounting_args+=(--run "$record_dir/run.json" --run-id "$run_id")
    [ "$attempt" != "1" ] || accounting_args+=(--next "$charge_class")
    cycle_accounting="$(node "$accounting_module" "${accounting_args[@]}")" ||
        die "cannot read integration cycle accounting or authorization record"
    [ "$(jq -r '.admitted' <<<"$cycle_accounting")" = true ] ||
        die "the integration cap ($integration_cap) is already spent; no authorized charged cycle remains to reserve"
    carried_charged=$(jq -r '.charged' <<<"$cycle_accounting")
    carried_exempt=$(jq -r '.exempt' <<<"$cycle_accounting")
    # The stage grant applies only to the stage cap. Compare the classified
    # total, so an exemption or retry at the finder limit costs nothing and
    # a failed comparison that charged the cycle cannot slip past the limit.
    if [ -n "$record_dir" ] && [ "${finder_slug:-codex-cloud}" = codex-cloud ]; then
        jq -se --argjson charged "$carried_charged" '
          if length != 1 or (.[0].stages.integration | type) != "object"
          then error("expected one resolved integration policy") else .[0].stages.integration.finder end |
          if . == null then [] elif type == "array" then map(select(.id == "codex-cloud"))
          else error("invalid integration finder policy") end |
          if length > 1 then error("duplicate codex-cloud policy") else .[0].budget end |
          . == null or (type == "number" and . > 0 and . == floor and $charged <= .)
        ' "$record_dir/policy.json" >/dev/null ||
            die "cannot admit $carried_charged charged cycles under the resolved codex-cloud finder budget"
    fi
    if [ "$attempt" = "2" ]; then
        # harmon-devkit#573: the one bounded re-trigger exists for a reviewer
        # that did not answer. A reviewer that answered "my code-review usage
        # limit is exhausted" DID answer, so spending attempt 2 on it buys a
        # second window on a known-blocked reviewer and then escalates for the
        # wrong reason — the ~30 minutes the original issue measured. `check`
        # recorded that answer on this state when it reported exit 15; refuse
        # here rather than re-deriving it from GitHub, so the refusal is as
        # deterministic as the reservation it guards.
        recorded_quota_at=$(jq -r '.quota_exhausted_at // empty' "$state_file")
        if [ -n "$recorded_quota_at" ]; then
            recorded_quota_reset=$(jq -r '.quota_reset_at // empty' "$state_file")
            quota_refusal="attempt 1 ended with the finder reporting an exhausted code-review usage limit at $recorded_quota_at"
            if [ -n "$recorded_quota_reset" ]; then
                quota_refusal="$quota_refusal (resets at $recorded_quota_reset)"
            fi
            die "$quota_refusal — re-triggering cannot produce a review; report the blocker, and recover by pushing a new commit or removing this state file (route carried in #1115)"
        fi
        previous_requested_at=$(jq -r '.requested_at' "$state_file")
        valid_time "$previous_requested_at" ||
            die "attempt 1 state has an invalid request time"
        previous_requested_epoch=$(jq -nr \
            --arg value "$previous_requested_at" '$value | fromdateiso8601') ||
            die "cannot parse attempt 1 request time"
        # harmon-devkit#223: attempt 2 has no --timeout-min of its own in the
        # documented flow, and even when one is passed it must not silently
        # open a second window — a timeout already persisted on the attempt-1
        # state is authoritative, and an explicit flag may only restate it
        # (resolve_timeout_min dies on a mismatch). If attempt 1 never had a
        # timeout chosen for it, this reserve's own flag (or the 15-minute
        # default, if none) decides the cycle's timeout from here.
        persisted_timeout_min=$(jq -r '.timeout_min // empty' "$state_file")
        resolve_timeout_min "$persisted_timeout_min"
        # harmon-devkit#223: persist an adoption BEFORE the window check can
        # `die` and exit this process. An early attempt-2 that supplies the
        # cycle's first explicit --timeout-min still decided that timeout —
        # refusing the reservation for arriving too soon must not also
        # discard the choice, or a later flagless retry falls back to the
        # 15-minute default and gets refused again for the wrong reason.
        persist_adopted_timeout
        current_epoch=$(date -u '+%s')
        [ "$current_epoch" -ge \
            "$((previous_requested_epoch + timeout_min * 60))" ] ||
            die "attempt 1 window has not elapsed"
    fi
    # harmon-devkit#223: attempt 1 of a fresh cycle persists a CHOICE only
    # when one was actually made (`--timeout-min` passed) — writing the
    # runtime default here would make it indistinguishable from a real
    # choice, and a later `check --timeout-min 10` on an unmodified default
    # would then read as a conflict instead of the adoption the documented
    # `reserve` (no flag) -> `check --timeout-min N` convention depends on.
    # Attempt 2 always has a concrete decided value by this point (either
    # read back from attempt 1 above, or just adopted/defaulted into
    # `timeout_min` by resolve_timeout_min) and locks it in explicitly, since
    # there is no attempt 3 left to adopt anything later.
    if [ "$attempt" = "1" ] && [ "$timeout_min_set" != 1 ]; then
        payload_timeout_min=null
    else
        payload_timeout_min=$timeout_min
    fi

    # Per-finder profile resolution (#804 C1-C3): when --finder is set,
    # resolve the trusted registry at the PR's merge-base commit and extract
    # the finder's profile. The caller names only a slug; the actor identity,
    # trigger shape, and terminal signals all come from the registry.
    finder_payload=null
    if [ -n "$finder_slug" ]; then
        valid_slug "$finder_slug" || die "invalid finder slug: $finder_slug"
        # shellcheck source=trusted-registry.sh
        . "$SCRIPT_DIR/trusted-registry.sh"
        finder_tmpdir=$(mktemp -d -t codex-finder-XXXXXX)
        resolve_trusted_registry "$repo" "$pr" "$finder_tmpdir/registry.json" ||
            die "cannot resolve trusted registry for $repo#$pr"
        resolve_finder_profile "$finder_tmpdir/registry.json" "$finder_slug" \
            "$finder_tmpdir/profile.json" ||
            die "cannot resolve finder profile for slug '$finder_slug'"
        finder_payload=$(jq -c '{
            slug: .slug,
            actor_id: (.trusted_actor_id | tostring),
            actor_login: .trusted_actor_login,
            trigger_mechanism: .collection.trigger.mechanism,
            trigger_body: .collection.trigger.body,
            reviewer_login: .collection.trigger.reviewer_login,
            surfaces: .collection.terminal_signals.surfaces,
            head_binding: .collection.terminal_signals.head_binding,
            verdict_mode: .collection.terminal_signals.verdict_mode,
            clean_verdict: .collection.terminal_signals.clean_verdict,
            actionable_pattern: .collection.terminal_signals.actionable_pattern,
            severity_marker: .collection.terminal_signals.severity_marker,
            metadata_line: .collection.terminal_signals.metadata_line,
            about_summary: .collection.terminal_signals.about_summary,
            heading: .collection.terminal_signals.heading,
            carrier_sentence: .collection.terminal_signals.carrier_sentence,
            success_reaction: .collection.terminal_signals.success_reaction,
            pending_reaction: .collection.terminal_signals.pending_reaction
          }' "$finder_tmpdir/profile.json")
        rm -rf "$finder_tmpdir"
    fi

    # The head first trigger id survives a re-reservation, unlike the
    # reservation timestamp above: it is what the unbound-badge scan orders
    # against, and rebasing it on attempt 2 would hide every badge the
    # connector posted while attempt 1 was timing out (which is
    # `review-r3-codex-verification-1`, in its clock-free form).
    if [ -n "$carried_first_trigger_comment_id" ]; then
        valid_uint "$carried_first_trigger_comment_id" ||
            die "attempt 1 state has an invalid first trigger id to carry forward"
        payload_first_trigger_comment_id=$carried_first_trigger_comment_id
    else
        payload_first_trigger_comment_id=null
    fi
    if [ -n "$replaced_trigger_comment_id" ]; then
        valid_uint "$replaced_trigger_comment_id" ||
            die "attempt 1 state has an invalid trigger id to carry forward"
        payload_previous_trigger_comment_id=$replaced_trigger_comment_id
    else
        payload_previous_trigger_comment_id=null
    fi

    # Greptile, P1 (confirmed): the sidecar used to be written here, BEFORE the
    # reservation state. A failed `write_state` then left spend recorded for a
    # reservation that does not exist — and a retry, finding no state, charged
    # the run a second time, consuming a ceiling with no review behind it.
    #
    # These two records cannot be made atomic with each other, so the sidecar is
    # written after the state and ROLLED BACK if either step fails. The failure
    # direction is then "reservation exists, spend not yet recorded", which the
    # next reservation corrects from the state itself — rather than "spend
    # recorded, reservation missing", which nothing corrects.
    spend_snapshot=
    if [ -n "$run_id" ] && [ -f "$spend_file" ]; then
        spend_snapshot=$(cat "$spend_file" 2>/dev/null) || spend_snapshot=
    fi
    restore_spend() {
        [ -n "$run_id" ] || return 0
        if [ -n "$spend_snapshot" ]; then
            printf '%s' "$spend_snapshot" >"$spend_file" 2>/dev/null || true
        else
            rm -f "$spend_file"
        fi
    }

    reservation_id=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n') || die "cannot generate reservation id"
    [[ "$reservation_id" =~ ^[0-9a-f]{32}$ ]] || die "cannot generate reservation id"
    payload=$(jq -cn \
        --arg repo "$repo" \
        --argjson pr "$pr" \
        --arg head "$head" \
        --arg reservation_id "$reservation_id" \
        --argjson attempt "$attempt" \
        --arg reserved_at "$reserved_at" \
        --argjson timeout_min "$payload_timeout_min" \
        --argjson settled "$carried_settled" \
        --argjson superseded_reservations "$superseded_reservations" \
        --argjson spent_reservations "$spent_reservations" \
        --argjson trigger_floor "$trigger_floor" \
        --argjson finder "$finder_payload" \
        --argjson previous_head_trigger_comment_id "$previous_head_trigger_comment_id" \
        --argjson previous_trigger_comment_id "$payload_previous_trigger_comment_id" \
        --arg charge "$charge_class" \
        --arg charge_reason "$charge_reason" \
        --argjson charged_cycles "$carried_charged" \
        --argjson exempt_cycles "$carried_exempt" \
        --arg run_id "$run_id" \
        --arg base_sha "$reserve_base_sha" \
        --argjson first_trigger_comment_id "$payload_first_trigger_comment_id" \
        --arg review_trigger "$review_trigger" \
        --arg exempt_cap "$integration_exempt_cap" \
        --argjson ci_exempt "$payload_ci_exempt" \
        --arg review_order "$review_order" \
        '{
          version:2,repo:$repo,pr:$pr,head:$head,attempt:$attempt,reservation_id:$reservation_id,
          phase:"reserved",reserved_at:$reserved_at, post_intent:false,
          trigger_comment_id:null,requested_at:null,
          previous_head_trigger_comment_id:$previous_head_trigger_comment_id,
          previous_trigger_comment_id:$previous_trigger_comment_id,
          first_trigger_comment_id:$first_trigger_comment_id,
          requires_full_window:false,
          timeout_min:$timeout_min,
          settled:$settled,
          superseded_reservations:$superseded_reservations,
          spent_reservations:$spent_reservations,
          trigger_floor:$trigger_floor,
          finder:$finder,
          charge:$charge,
          charge_reason:$charge_reason,
          charged_cycles:$charged_cycles,
          exempt_cycles:$exempt_cycles,
          run_id:(if $run_id == "" then null else $run_id end),
          base_sha:(if $base_sha == "" then null else $base_sha end),
          review_trigger:(if $review_trigger == "" then null else $review_trigger end),
          review_order:$review_order,
          integration_exempt_cap:(if $exempt_cap == "" then null else ($exempt_cap | tonumber) end),
          ci_exempt:$ci_exempt
        }')
    write_state "$state_file" "$payload" || {
        restore_spend
        die "cannot write the reservation state $state_file; the run's spend is left as it was"
    }
    if [ -n "$run_id" ]; then
        [ -f "$spend_file" ] || printf '{}' >"$spend_file"
        jq --arg r "$run_id" --argjson c "$carried_charged" --argjson e "$carried_exempt" \
            '.[$r] = {charged: $c, exempt: $e}' "$spend_file" >"${spend_file}.next" 2>/dev/null &&
            mv "${spend_file}.next" "$spend_file" ||
            {
                rm -f "${spend_file}.next"
                restore_spend
                die "cannot record this run's spend in $spend_file; the reservation stands but its spend is not durable — re-run the reservation"
            }
    fi
    release_state_lock
    printf '%s\n' "$payload"
    ;;

settle-reservation)
    [ -n "$note" ] || die "settle-reservation requires --note with a recovery reason"
    acquire_state_lock
    read_state
    untriggered_codex_reservation || die "only an untriggered Codex reservation can be settled"
    jq -e '.post_intent == true' "$state_file" >/dev/null ||
        die "only a reserved cycle with a recorded POST intent can be settled"
    state_repo=$(jq -r '.repo' "$state_file")
    state_pr=$(jq -r '.pr' "$state_file")
    state_head=$(jq -r '.head' "$state_file")
    valid_repo "$state_repo" && valid_uint "$state_pr" && valid_sha "$state_head" || die "invalid reservation identity"
    asset_freshness_check "$state_pr" "$state_repo"
    provider_status=0
    live_head=$(provider_head "$state_pr" "$state_repo") || provider_status=$?
    [ "$provider_status" -eq 0 ] && valid_sha "$live_head" || die "cannot confirm an open PR head"
    [ "$live_head" != "$state_head" ] || die "the reserved head is still current"
    # A floor excludes visible old triggers only; a delayed old POST or delayed
    # comment visibility can still put an old trigger above this floor.
    carried_floor=$(jq -er 'if .trigger_floor == null then "null" else .trigger_floor | select(type == "number" and . >= 0 and floor == .) end' "$state_file") ||
        die "reservation has an invalid trigger floor"
    trigger_floor=$(visible_trigger_floor "$state_repo" "$state_pr" "$carried_floor") || exit 2
    payload=$(jq --arg reason "$note" --arg at "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" --argjson floor "$trigger_floor" '
        .spent_reservations = ((.spent_reservations // []) +
          [{head:.head, attempt:.attempt, reserved_at:.reserved_at, settled_at:$at, reason:$reason}]) |
        .phase = "spent" | .trigger_floor = $floor
    ' "$state_file") || die "cannot prepare spent reservation"
    checker_write_state "$state_file" "$payload"
    release_state_lock
    printf '%s\n' "$payload"
    ;;

release)
    [ -n "$note" ] || die "release requires --note with a recovery reason"
    acquire_state_lock
    read_state
    untriggered_codex_reservation || die "only an untriggered Codex reservation can be released"
    jq -e 'has("post_intent") and .post_intent == false' "$state_file" >/dev/null ||
        die "reservation has a POST intent or lacks a reliable marker; it cannot be refunded"
    state_repo=$(jq -r '.repo' "$state_file")
    state_pr=$(jq -r '.pr' "$state_file")
    release_reserved_at=$(jq -r '.reserved_at' "$state_file")
    valid_repo "$state_repo" && valid_uint "$state_pr" && valid_time "$release_reserved_at" ||
        die "reservation identity or time is invalid"
    release_reserved_epoch=$(jq -nr --arg at "$release_reserved_at" '$at | fromdateiso8601') ||
        die "reservation time cannot be parsed"
    release_now_epoch=$(clock_epoch) || die "cannot read the local clock"
    [ "$release_now_epoch" -ge "$((release_reserved_epoch + RELEASE_MARGIN_SEC))" ] ||
        die "wait 10 minutes after the reservation before releasing"
    release_scan_since=$(jq -nr --argjson at "$release_reserved_epoch" \
        --argjson margin "$RELEASE_MARGIN_SEC" '$at - $margin | todateiso8601') ||
        die "cannot compute the release scan boundary"
    # Use the broker's classifier, with no author filter: a trigger posted by
    # another actor is also evidence that the reservation cannot be released.
    asset_freshness_check "$state_pr" "$state_repo"
    # shellcheck source=gh-write-broker.sh
    . "$SCRIPT_DIR/gh-write-broker.sh"
    release_comments=$(run_gh api --paginate --slurp \
        "repos/$state_repo/issues/$state_pr/comments?per_page=100") ||
        die "cannot read live triggers; reservation remains reserved"
    release_candidates=$(reservation_trigger_candidates "$release_scan_since" <<<"$release_comments") ||
        die "cannot classify live triggers; reservation remains reserved"
    [ "$(jq 'length' <<<"$release_candidates")" = 0 ] ||
        die "a matching trigger exists; reconcile its attachment instead of releasing"
    # Only a first attempt took a charge. Releasing an unused retry must not
    # refund the review that actually ran on attempt 1. Prepare and validate
    # the sidecar copy first, write state, then rename the sidecar; a later
    # successful reserve repairs the sidecar from the authoritative released state.
    release_run=$(jq -r '.run_id // empty' "$state_file")
    release_spend="${state_file%.json}.spend.json"
    payload=$(jq --arg reason "$note" --arg at "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" '
        if .attempt == 1 then
          if .charge == "exempt" and .exempt_cycles > 0 then .exempt_cycles -= 1
          elif (.charge // "charged") == "charged" and .charged_cycles > 0 then .charged_cycles -= 1
          else error("reservation charge cannot be restored") end
        else . end |
        .superseded_reservations = ((.superseded_reservations // []) +
          [{head:.head,reserved_at:.reserved_at,reason:$reason,released_at:$at}]) |
        .phase = "released"
    ' "$state_file")
    if [ -n "$release_run" ]; then
        release_spend_input='{}'
        if [ -f "$release_spend" ]; then
            release_spend_input=$(cat "$release_spend") || die "cannot read spend sidecar; reservation unchanged"
        fi
        jq -e 'type == "object"' <<<"$release_spend_input" >/dev/null ||
            die "invalid spend sidecar; reservation unchanged"
        jq --arg r "$release_run" --argjson c "$(jq '.charged_cycles' <<<"$payload")" \
            --argjson e "$(jq '.exempt_cycles' <<<"$payload")" \
            '.[$r] = {charged:$c, exempt:$e}' <<<"$release_spend_input" >"${release_spend}.next" &&
            jq -e --arg r "$release_run" --argjson c "$(jq '.charged_cycles' <<<"$payload")" \
                --argjson e "$(jq '.exempt_cycles' <<<"$payload")" \
                '.[$r] == {charged:$c, exempt:$e}' "${release_spend}.next" >/dev/null ||
            die "cannot prepare spend sidecar; reservation unchanged"
    fi
    checker_write_state "$state_file" "$payload"
    if [ -n "$release_run" ]; then
        mv "${release_spend}.next" "$release_spend" ||
            die "reservation released but spend sidecar repair failed; preserve released state and reconcile before removing it"
    fi
    release_state_lock
    printf '%s\n' "$payload"
    ;;

attach)
    # For review-comment finders (or legacy codex): --trigger-id is required.
    # For requested-reviewer finders: --requested-at replaces --trigger-id.
    if [ -n "$trigger_id" ]; then
        valid_uint "$trigger_id" || die "invalid trigger comment ID"
    elif [ -n "$requested_at_arg" ]; then
        valid_time "$requested_at_arg" || die "invalid --requested-at timestamp"
    else
        usage
    fi
    valid_uint "$timeout_min" || die "timeout must be a positive integer"
    acquire_state_lock
    read_state
    if [ "$reservation_id_set" = 1 ]; then
        [ -n "$reservation_id_arg" ] && jq -e --arg id "$reservation_id_arg" '.reservation_id == $id' "$state_file" >/dev/null ||
            die "reservation changed before trigger attachment"
    fi
    asset_freshness_check "$(jq -r '.pr' "$state_file")" "$(jq -r '.repo' "$state_file")"
    # harmon-devkit#223: every `run_gh` call below (the head re-check and the
    # trigger-comment fetch) is budgeted off `$timeout_min` via the
    # `state_reserved` arithmetic in `run_gh` itself — it is not just the
    # commands that reference the flag by name. A persisted non-default
    # timeout has to reach that arithmetic here exactly as it does in
    # `check`, or attach's own GitHub calls run on the wrong window.
    persisted_timeout_min=$(jq -r '.timeout_min // empty' "$state_file")
    resolve_timeout_min "$persisted_timeout_min"
    persist_adopted_timeout
    state_repo=$(jq -r '.repo' "$state_file")
    state_pr=$(jq -r '.pr' "$state_file")
    state_head=$(jq -r '.head' "$state_file")
    state_attempt=$(jq -r '.attempt' "$state_file")
    state_reserved=$(jq -r '.reserved_at' "$state_file")
    valid_time "$state_reserved" || die "state has an invalid reservation time"
    # The liveness re-check runs before the attached fast path below: a
    # resumed attach must refuse a since-closed/merged PR (or a moved head)
    # rather than answer success from local state alone.
    provider_status=0
    live_head=$(provider_head "$state_pr" "$state_repo") || provider_status=$?
    if [ "$provider_status" -eq 3 ]; then
        die "PR is ${live_head:-not open} — a closed or merged PR has no trigger to attach"
    elif [ "$provider_status" -ne 0 ]; then
        die "cannot re-confirm the open PR head"
    fi
    [ "$live_head" = "$state_head" ] ||
        die "PR head changed before trigger attachment"
    phase=$(jq -r '.phase' "$state_file")
    [ "$phase" = reserved ] || [ "$phase" = attached ] ||
        die "reservation was released; reserve a fresh cycle before attaching"

    if [ -n "$requested_at_arg" ]; then
        # Requested-reviewer finders: no trigger comment to verify; the
        # caller recorded when the reviewer was requested.
        finder_mechanism=$(jq -r '.finder.trigger_mechanism // "review-comment"' "$state_file")
        [ "$finder_mechanism" = "requested-reviewer" ] ||
            die "--requested-at is only valid for requested-reviewer finders"
        if [ "$phase" = "attached" ]; then
            cat "$state_file"
            exit 0
        fi
        payload=$(jq \
            --arg requested_at "$requested_at_arg" '
              .version = 2 |
              .phase = "attached" |
              .trigger_comment_id = null |
              .requested_at = $requested_at
            ' "$state_file")
        checker_write_state "$state_file" "$payload"
        release_state_lock
        printf '%s\n' "$payload"
        exit 0
    fi

    if [ "$phase" = "attached" ]; then
        existing_id=$(jq -r '.trigger_comment_id' "$state_file")
        [ "$existing_id" = "$trigger_id" ] ||
            die "state is already attached to a different trigger"
        cat "$state_file"
        exit 0
    fi

    # Review-comment finders: verify the trigger comment matches the
    # finder's trigger body (or the hardcoded "@codex review" for legacy).
    expected_trigger_body=$(jq -r '.finder.trigger_body // "@codex review"' "$state_file")
    comment=$(run_gh api "repos/$state_repo/issues/comments/$trigger_id") ||
        die "cannot fetch exact trigger comment $trigger_id"
    printf '%s' "$comment" | jq -e \
        --argjson id "$trigger_id" \
        --arg suffix "/issues/$state_pr" \
        --arg expected "$expected_trigger_body" '
          (.id == $id) and
          ((.body // "") | gsub("^[[:space:]]+|[[:space:]]+$"; "") == $expected) and
          ((.issue_url // "") | endswith($suffix)) and
          (.created_at | type == "string")
        ' >/dev/null || die "comment $trigger_id is not this PR's exact review trigger"
    requested_at=$(printf '%s' "$comment" | jq -er '.created_at')
    valid_time "$requested_at" || die "trigger has a malformed creation time"

    requires_full_window=false
    previous_trigger_comment_id=null

    # A reconstructed reservation can be newer than the trigger attached to
    # it even though an earlier trigger already exists for this head. Detect
    # that history from one issue-comment read.
    #
    # The lower boundary for "same-head history" needs a timestamp GitHub
    # itself assigned, not one the committer wrote. Trigger comments carry no
    # head field, so harmon-devkit#1014's original version fell back to the
    # current commit's author/committer dates as a "conservative" boundary —
    # but those are client-controlled: a commit dated at or after a real
    # prior trigger hides that trigger from reconstruction entirely.
    #
    # The head's earliest check-suite `created_at` is server time,
    # un-spoofable by the committer — but challenge round 1 (2026-09-14,
    # confirmed harmon-devkit#1014 finding challenge-r1-codex-adversarial-1)
    # found that PREFERRING a check-run's `started_at` outright whenever any
    # check run exists — replacing the commit-date boundary rather than
    # combining the two — reopens the exact regression class this boundary
    # exists to close, via ordinary CI timing rather than a spoofed date.
    # Fixed with `min(commit-date boundary, earliest check-run started_at)`.
    #
    # Integration remediation 1 (2026-09-14, Codex cloud review on `a5bc99a`,
    # confirmed finding `4010207979`) found a COMBINED case that `min()` over
    # check-run `started_at` still does not close: when the commit dates are
    # ALSO future-dated (spoofed later than reality) AND a trusted trigger is
    # posted before CI has started its first RUN, `min()` still picks the
    # check-run boundary (since it is earlier than the inflated commit
    # dates) — but that boundary is itself later than the genuine trigger,
    # because a check RUN's `started_at` carries real CI-queue/startup
    # latency on top of when GitHub actually received the push. A check
    # SUITE (the envelope check runs belong to) is created essentially the
    # instant GitHub processes the push, before any run inside it has had a
    # chance to start — a tighter, still-unspoofable proxy for "when this
    # commit became the head" than any individual run's start time. Using
    # the earliest check-suite `created_at` instead of the earliest
    # check-run `started_at` closes this combined gap while keeping the same
    # `min()` structure (still defeats a plain commit-date spoof) and the
    # same fallback (commit dates alone, when no check suite exists at all).
    # `commit_date_boundary`/`check_suite_boundary` name both compared inputs
    # in state (the latter `null` when no check suite exists), and
    # `boundary_source` names only which one actually won the comparison — a
    # later reader can audit the comparison itself rather than trust a
    # single opaque label.
    #
    # KNOWN RESIDUAL (harmon-devkit#1030, Codex cycle 2 on `30b613c`,
    # confirmed finding `4010671547`, adjudicated P2 — a residual of the
    # timestamp approach itself, not a defect in this change): when the
    # commit dates are ALSO future-dated AND the trusted trigger is posted
    # before the first check SUITE exists (not merely before the first
    # run), every available lower bound — commit dates and check-suite
    # creation alike — postdates the trigger, so it is filtered out and
    # `requires_full_window` stays false. No further timestamp refinement
    # closes this: the trigger genuinely precedes every server-side signal
    # available at reconstruction time. #1030 tracks the structural fix —
    # on a reservation with no prior local state for the head, treat any
    # other trusted `@codex review` comment on the PR, posted after the
    # previous head's last accepted result (or, absent such a record, any
    # at all), as a prior trigger regardless of its timestamp ordering
    # against commit or check-suite creation.
    head_payload=$(run_gh api "repos/$state_repo/commits/$state_head") ||
        die "cannot fetch the current head commit for trigger reconstruction"
    printf '%s' "$head_payload" | jq -e --arg head "$state_head" \
        '.sha == $head' >/dev/null ||
        die "GitHub returned the wrong head commit during trigger reconstruction"
    head_authored_at=$(printf '%s' "$head_payload" |
        jq -er '.commit.author.date | select(type == "string")') ||
        die "current head commit has no usable author timestamp"
    valid_time "$head_authored_at" ||
        die "current head commit has a malformed author timestamp"
    head_committed_at=$(printf '%s' "$head_payload" |
        jq -er '.commit.committer.date | select(type == "string")') ||
        die "current head commit has no usable committer timestamp"
    valid_time "$head_committed_at" ||
        die "current head commit has a malformed committer timestamp"
    commit_date_boundary=$head_committed_at
    if [ "$head_authored_at" \< "$commit_date_boundary" ]; then
        commit_date_boundary=$head_authored_at
    fi
    check_suite_boundary=
    check_suite_boundary_reason=
    check_suite_error=$(mktemp "${state_file}.suites-error.XXXXXX")
    if check_suite_pages=$(run_gh api --paginate --slurp \
        "repos/$state_repo/commits/$state_head/check-suites?per_page=100" 2>"$check_suite_error"); then
        rm -f "$check_suite_error"
        check_suite_boundary=$(printf '%s' "$check_suite_pages" | jq -er '
            if type != "array" or length == 0 or
              any(.[]; type != "object" or (.check_suites | type != "array"))
            then error("invalid check-suite pages") else . end |
            [.[] | .check_suites[] | .created_at |
              if type == "string" and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$")
              then . else error("invalid check-suite creation time") end] |
            sort | first // ""
        ') || die "cannot classify check-suite creation times"
    else
        check_suite_boundary_reason=$(sed -nE 's/^gh: .*\(HTTP (403|404)\).*$/HTTP \1/p' "$check_suite_error")
        rm -f "$check_suite_error"
        case "$check_suite_boundary_reason" in
        "HTTP 403" | "HTTP 404") requires_full_window=true ;;
        *) die "cannot fetch check suites for trigger reconstruction" ;;
        esac
    fi
    head_trigger_boundary=$commit_date_boundary
    boundary_source=commit-date
    if [ -n "$check_suite_boundary" ] &&
        [ "$check_suite_boundary" \< "$head_trigger_boundary" ]; then
        head_trigger_boundary=$check_suite_boundary
        boundary_source=check-suite
    fi
    if [ -n "$check_suite_boundary_reason" ]; then
        # No trusted server boundary: use the previous head's trigger id below,
        # never potentially future-dated commit timestamps alone.
        head_trigger_boundary=
        boundary_source=unavailable
    fi
    issue_comments=$(run_gh api --paginate --slurp \
        "repos/$state_repo/issues/$state_pr/comments?per_page=100") ||
        die "cannot fetch PR comments for trigger reconstruction"
    # A candidate created in the SAME SECOND as the attached trigger cannot be
    # excluded by a strict `<` on `created_at` alone (harmon-devkit#1014
    # ruling 3, Codex cycle-1 finding `4007296525`): GitHub timestamps these
    # to whole seconds, so a genuinely prior trigger posted in the same
    # second as the one just attached would otherwise be discarded. Comment
    # ids are monotonically assigned within the same resource type, so a
    # same-second candidate whose id precedes the attached trigger's id is
    # still provably prior; this is a same-surface (comment-vs-comment) id
    # comparison, unlike the cross-surface case in `check` below, which never
    # tie-breaks by id.
    prior_trigger_candidates=$(printf '%s' "$issue_comments" | jq -c \
        --argjson attached "$trigger_id" \
        --arg expected "$expected_trigger_body" \
        --arg after "$head_trigger_boundary" \
        --arg before "$requested_at" '
          [flatten[] | select(
            ((.id? | type) == "number") and .id != $attached and
            ((.user.id? | type) == "number") and
            (((.body // "") |
              gsub("^[[:space:]]+|[[:space:]]+$"; "")) == $expected) and
            ((.created_at? | type) == "string") and
            (.created_at >= $after) and
            ((.created_at < $before) or
             ((.created_at == $before) and (.id < $attached)))
          )]
        ') || die "cannot classify prior review triggers"

    same_head_retry_anchor=
    if [ "$boundary_source" = unavailable ]; then
        previous_head_anchor=$(jq -r '.previous_head_trigger_comment_id // empty' "$state_file")
        if valid_uint "$previous_head_anchor" && [ "$previous_head_anchor" -lt "$trigger_id" ]; then
            prior_trigger_candidates=$(jq -c --argjson anchor "$previous_head_anchor" 'map(select(.id > $anchor))' <<<"$prior_trigger_candidates")
        elif [ "$state_attempt" = 2 ]; then
            # A second attempt has an authenticated, same-head predecessor in
            # its own state: reserve only reaches this shape by replacing an
            # attached attempt 1 on the same head, and carries both ids.  A
            # reconstruction has neither fact, so it must still prove the
            # earlier comments are after a previous-head anchor rather than
            # treating arbitrary PR history as current-head evidence.
            same_head_retry_anchor=$(jq -r '.first_trigger_comment_id // empty' "$state_file")
            same_head_retry_previous=$(jq -r '.previous_trigger_comment_id // empty' "$state_file")
            valid_uint "$same_head_retry_anchor" &&
                valid_uint "$same_head_retry_previous" &&
                [ "$state_attempt" = 2 ] &&
                [ "$same_head_retry_anchor" -le "$same_head_retry_previous" ] &&
                [ "$same_head_retry_previous" -lt "$trigger_id" ] ||
                die "check-suite boundary unavailable and earlier triggers lack a previous-head anchor; restore verified previous-head state or grant Checks: read before retrying attach"
            # Comment ids are monotonic on the PR.  The carried first trigger
            # is therefore a lower bound for the same-head retry, provided
            # the live comment below authenticates that exact id.  Keeping the
            # anchor itself lets the trust check reject a hand-edited state
            # that points at an untrusted or missing comment.
            prior_trigger_candidates=$(jq -c --argjson anchor "$same_head_retry_anchor" 'map(select(.id >= $anchor))' <<<"$prior_trigger_candidates")
        elif [ "$(jq 'length' <<<"$prior_trigger_candidates")" -gt 0 ]; then
            die "check-suite boundary unavailable and earlier triggers lack a previous-head anchor; restore verified previous-head state or grant Checks: read before retrying attach"
        fi
    fi

    # With no reconstruction evidence the only same-head trigger in view is the
    # one being attached, so it IS the minimum. The branch below lowers this
    # whenever it can authenticate an earlier one.
    first_trigger_candidate=$trigger_id
    if [ "$requested_at" \< "$state_reserved" ] ||
        [ -n "$same_head_retry_anchor" ] ||
        [ "$(printf '%s' "$prior_trigger_candidates" | jq 'length')" -gt 0 ]; then
        # A trigger that predates this local reservation is state-recovery
        # evidence, not a newly posted first attempt. A distinct same-head
        # trigger is reconstruction evidence even when this attached trigger
        # is newer than the reservation. Authenticate either inference only
        # against the merge-base registry's orchestrator actor set.
        # shellcheck source=trusted-registry.sh
        . "$SCRIPT_DIR/trusted-registry.sh"
        trigger_registry_dir=$(mktemp -d -t codex-trigger-registry-XXXXXX)
        resolve_trusted_registry "$state_repo" "$state_pr" \
            "$trigger_registry_dir/registry.json" ||
            {
                rm -rf "$trigger_registry_dir"
                die "cannot authenticate a pre-existing trigger against the trusted actor set"
            }

        if [ -n "$same_head_retry_anchor" ]; then
            jq -e --argjson anchor "$same_head_retry_anchor" \
                --argjson candidates "$prior_trigger_candidates" \
                --slurpfile registry "$trigger_registry_dir/registry.json" '
                  ($registry[0].trusted_orchestrator_actor_ids // []) as $trusted |
                  any($candidates[];
                    .id == $anchor and (.user.id as $id | $trusted | index($id) != null))
                ' <<<"$prior_trigger_candidates" >/dev/null ||
                {
                    rm -rf "$trigger_registry_dir"
                    die "check-suite boundary unavailable and persisted same-head trigger is not a live trusted review request"
                }
        fi

        if [ "$requested_at" \< "$state_reserved" ]; then
            trigger_author_id=$(printf '%s' "$comment" |
                jq -er '.user.id | select(type == "number" and . > 0)') ||
                {
                    rm -rf "$trigger_registry_dir"
                    die "pre-existing trigger has no usable author identity"
                }
            jq -e --argjson id "$trigger_author_id" '
              (.trusted_orchestrator_actor_ids // []) | index($id) != null
            ' "$trigger_registry_dir/registry.json" >/dev/null || {
                rm -rf "$trigger_registry_dir"
                die "pre-existing trigger author is not in the trusted actor set"
            }
            requires_full_window=true
        fi

        previous_trigger_comment_id=$(jq -nr \
            --argjson candidates "$prior_trigger_candidates" \
            --slurpfile registry "$trigger_registry_dir/registry.json" '
              ($registry[0].trusted_orchestrator_actor_ids // []) as $trusted |
              [$candidates[] | select(.user.id as $id | $trusted | index($id))] |
              sort_by(.created_at, .id) | last // null | .id // null
            ')
        # Review round 5, finding `review-r5-codex-verification-1` (confirmed
        # P1, and a REPRODUCED false clean): the line above deliberately takes
        # the NEWEST prior trigger, because that is what
        # `previous_trigger_comment_id` means. The unbound-badge boundary needs
        # the opposite — the EARLIEST — and it used to be filled with the
        # trigger in hand instead, so a reconstruction over two same-head
        # triggers anchored on the second and silently dropped every badge that
        # answered the first. Reproduced as `rc=0 clean` over a live
        # undisposed P0, with no `unbound_badged` key emitted at all.
        #
        # Same already-fetched, already-authenticated candidate set, no extra
        # GitHub call: the minimum id among every same-head trigger this attach
        # can see, including the one being attached. The boundary therefore
        # only ever moves DOWN, which is the fail direction this scan commits
        # to a few hundred lines below.
        first_trigger_candidate=$(jq -nr \
            --argjson candidates "$prior_trigger_candidates" \
            --argjson attached "$trigger_id" \
            --slurpfile registry "$trigger_registry_dir/registry.json" '
              ($registry[0].trusted_orchestrator_actor_ids // []) as $trusted |
              ([$candidates[] |
                 select(.user.id as $id | $trusted | index($id)) | .id] +
               [$attached]) |
              map(select(type == "number" and . > 0)) | min // $attached
            ')
        valid_uint "$first_trigger_candidate" ||
            die "cannot determine the head first trigger id from the fetched same-head triggers"
        rm -rf "$trigger_registry_dir"
        [ "$previous_trigger_comment_id" = null ] || requires_full_window=true
    fi

    payload=$(jq \
        --argjson id "$trigger_id" \
        --arg requested_at "$requested_at" \
        --argjson previous_trigger_comment_id "$previous_trigger_comment_id" \
        --argjson first_trigger "$first_trigger_candidate" \
        --argjson requires_full_window "$requires_full_window" \
        --arg boundary_source "$boundary_source" \
        --arg commit_date_boundary "$commit_date_boundary" \
        --arg check_suite_boundary_reason "$check_suite_boundary_reason" \
        --arg check_suite_boundary "$check_suite_boundary" '
          .version = 2 |
          .phase = "attached" |
          .trigger_comment_id = $id |
          .requested_at = $requested_at |
          .previous_trigger_comment_id = $previous_trigger_comment_id |
          # SET ONCE PER HEAD, then never rebased. This is the whole of the
          # unbound-badge scan ordering now: no timestamps, no window, just
          # "was this comment posted after the first thing we asked for on
          # this head". A second attempt keeps attempt 1 id (carried through
          # `reserve`), and a RECONSTRUCTION keeps whatever it was rebuilt
          # around, because `//=` only fills a null. Rebasing it on a later
          # attempt is exactly the defect `review-r3-codex-verification-1`
          # reproduced, and anchoring it on a clock is the seam five
          # consecutive rounds attacked.
          # MONOTONE DECREASING, set once and then only ever lowered. A
          # second attempt keeps attempt 1 id (carried through `reserve`), and
          # a reconstruction that authenticates an EARLIER same-head trigger
          # lowers it to that one — `review-r5-codex-verification-1`. It can
          # never rise, so no later attach can hide a badge an earlier trigger
          # had already drawn.
          .first_trigger_comment_id =
            ([(.first_trigger_comment_id // empty), $first_trigger] |
              map(select(type == "number" and . > 0)) | min) |
          .requires_full_window = $requires_full_window |
          .boundary_source = $boundary_source |
          .commit_date_boundary = $commit_date_boundary |
          .check_suite_boundary_reason = (if $check_suite_boundary_reason == ""
            then null else $check_suite_boundary_reason end) |
          .check_suite_boundary = (if $check_suite_boundary == ""
            then null else $check_suite_boundary end)
        ' "$state_file")
    checker_write_state "$state_file" "$payload"
    release_state_lock
    printf '%s\n' "$payload"
    ;;

carry)
    # harmon-init#752. See the usage block for the argument the mechanism rests
    # on; what follows is the order the refusals are made in, which is itself
    # part of the contract: every precondition that can be answered from local
    # state is answered before GitHub is called, so a run that cannot possibly
    # carry does not spend a read finding that out.
    #
    # Challenge round 2, scaffolding checkpoint (findings
    # `challenge-r2-codex-adversarial-1` P1, `-2` and `-3` P2 — every one of
    # them reported as existing "only because round 1 added it"): round 1 made a
    # carry MOVE the state to the new head and keep a snapshot of the old cycle
    # to re-check recursively. The obligation was right — a carried verdict must
    # be re-checked against live evidence, not re-read — but the mechanism grew
    # its own failure surface: a disposable copy the documented `settle` path
    # could not reach, a second liveness read racing the first, and a receipt
    # the gate could only spot-check.
    #
    # All three are DELETED rather than hardened. The cycle state does not move.
    # A carry records that this cycle's verdict also attests a LATER head, and
    # nothing else changes: the head, the trigger, the request time, and the
    # settlements stay exactly where `settle` and `check` already look for them.
    # Re-checking the cycle is then not a thing this code does at all — it is
    # what `check` already was, because it is still the same cycle.
    [ -n "$head" ] || usage
    valid_sha "$head" || die "head must be a full 40-hex commit"
    acquire_state_lock
    read_state

    state_repo=$(jq -r '.repo' "$state_file")
    state_pr=$(jq -r '.pr' "$state_file")
    carry_cycle_head=$(jq -r '.head' "$state_file")
    state_head=$carry_cycle_head
    state_attempt=$(jq -r '.attempt' "$state_file")

    # A carried verdict is a claim about what THIS run has already paid for.
    # State owned by another run — or by no run at all, which a scoped caller
    # cannot tell apart from a foreign one — is not this run's history, so it
    # licenses nothing. Exactly the rule `reserve` applies to the exemption
    # classifier, for exactly the same reason.
    if [ -n "$run_id" ]; then
        carry_state_run_id=$(jq -r '.run_id // empty' "$state_file")
        if [ "$carry_state_run_id" != "$run_id" ]; then
            emit not-carried "this cycle state belongs to run ${carry_state_run_id:-no run}, not $run_id — a verdict another run obtained cannot be carried into this one"
            exit 17
        fi
    fi

    # Self-found while re-reading the state machine: `carry` checked the
    # VERDICT record and never the phase, so it would happily attest a later
    # head from a cycle still in flight. `reserved` is the write-ahead record
    # taken before a trigger is posted, and an `attached` head with no verdict
    # is a live cycle; neither has produced anything to carry.
    carry_verdict=$(jq -r '.last_reviewed_verdict // empty' "$state_file")
    carry_reviewed_head=$(jq -r '.last_reviewed_head // empty' "$state_file")
    carry_phase=$(jq -r '.phase' "$state_file")
    # Review round 1, finding `review-r1-codex-verification-1` (confirmed P2):
    # the verdict marker alone was the test, on the reasoning that `reserve`
    # writes a fresh payload and so cannot leave `last_reviewed_head` behind.
    # That holds for state this helper produces, and the condition was checking
    # a CONSEQUENCE rather than the thing the comment claims — so hand-repaired
    # or legacy state carrying both a `reserved` phase and a stale clean marker
    # would have been carried past a live reservation. Both facts are cheap to
    # assert and neither implies the other.
    if [ "$carry_phase" != "attached" ] || [ "$carry_reviewed_head" != "$carry_cycle_head" ]; then
        emit not-carried "this cycle is still in flight for $carry_cycle_head (phase $carry_phase) and has reached no verdict — there is nothing to carry"
        exit 17
    fi
    # `findings` is a terminal verdict too, and it is recorded on the same
    # marker — which is why the verdict class had to become part of the record.
    # Only a clean one is carryable: carrying "there are findings" forward
    # would attest nothing the gate can pass on, and carrying it as though it
    # were clean is the fail-open this whole mechanism must not have.
    if [ "$carry_verdict" != "clean" ]; then
        emit not-carried "no clean verdict is recorded for $carry_cycle_head (last recorded verdict: ${carry_verdict:-none}) — there is nothing to carry"
        exit 17
    fi
    # Challenge round 4, finding `challenge-r4-codex-adversarial-2` (confirmed
    # P1): a cycle can be recorded clean and LATER receive a usage-limit reply,
    # which exit 15 persists here while leaving the clean verdict in place.
    # Carrying such a cycle skips the fresh trigger and then replays exit 15
    # from it, so the documented recovery — push a new commit — cannot recover:
    # the new commit gets carried instead of reserved, and the run is stuck at a
    # terminal it can never clear. Exit 15 means this head is finished; a carry
    # must not extend it to another one.
    carry_quota_at=$(jq -r '.quota_exhausted_at // empty' "$state_file")
    if [ -n "$carry_quota_at" ]; then
        emit not-carried "the cycle for $carry_cycle_head ended with the finder reporting an exhausted usage limit at $carry_quota_at — that terminal cannot be carried to another head; reserve a fresh cycle"
        exit 17
    fi
    # Without the base the verdict was read against there is no reviewed change
    # to take an identity of. That base is recorded only when the reservation
    # and the verdict agreed on it (see mark_terminally_reviewed); when they
    # disagreed it is deliberately left unset, and unset is the invariant's
    # answer, not a gap to fill with the live base.
    carry_origin_base=$(jq -r '.last_reviewed_base_sha // empty' "$state_file")
    if ! valid_sha "$carry_origin_base"; then
        emit not-carried "the base the clean verdict was read against is not recorded — the reviewed change has no identity to compare against"
        exit 17
    fi
    if [ "$carry_cycle_head" = "$head" ]; then
        emit not-carried "this head IS the head the clean verdict named; no carry is needed or possible"
        exit 17
    fi

    # A retained terminal review settled as spent history never authorizes a
    # carry, even when the diff on the moved head is byte-identical. Require a
    # fresh cycle on the moved head instead.
    carry_record_dir=$(settlement_record_dir)
    if [ -n "$carry_record_dir" ]; then
        carry_elig_err=
        if ! carry_elig_err=$(node "$SCRIPT_DIR/../../dev-flow-support/assets/lib/integrator-review-authority.mjs" \
            require-carry-eligible "$carry_record_dir" "$state_file" 2>&1); then
            if [[ "$carry_elig_err" == *integration-settled-review-no-carry:* ]]; then
                emit not-carried "the cycle for $carry_cycle_head was settled as spent history and cannot be carried to another head; reserve a fresh cycle"
                exit 17
            fi
            die "cannot verify carry eligibility against $carry_record_dir: $carry_elig_err"
        fi
    fi

    carry_previous_attests=$(jq -r '.carry.attests_head // empty' "$state_file")
    carry_generation=$(jq -r '.carry.generation // 0' "$state_file")

    asset_freshness_check "$state_pr" "$state_repo"
    provider_status=0
    live_head=$(provider_head "$state_pr" "$state_repo") || provider_status=$?
    if [ "$provider_status" -eq 3 ]; then
        # Integration cycle 2, nit (accepted): 14 is this helper's documented
        # code for "GitHub answered and the PR is MERGED or CLOSED", and `carry`
        # was reporting it through `die` — exit 2, non-JSON — in a file that
        # otherwise documents its exit codes to the letter.
        # Integration cycle 3 (claude), finding `integration-r3-claude-2`: the
        # caller was told to treat anything but 0 and 17 as "reserve one",
        # which would call `reserve`, die with exit 2, and report a closed PR
        # as indeterminate. 14 is now documented at every site that lists
        # `carry`'s exits, as terminal.
        emit pr-not-open \
            "PR is ${live_head:-no longer open} — the stage is over; stop, do not re-trigger or keep polling"
        exit 14
    elif [ "$provider_status" -ne 0 ]; then
        emit not-carried "cannot confirm the open PR head; not carrying"
        exit 17
    fi
    if [ "$live_head" != "$head" ]; then
        emit not-carried "the PR head is $live_head, not the $head this carry was asked about"
        exit 17
    fi
    carry_pr_payload=$(run_gh api "repos/$state_repo/pulls/$state_pr") || carry_pr_payload=
    carry_base=$(jq -r '.base.sha // empty' <<<"$carry_pr_payload" 2>/dev/null) || carry_base=
    if ! valid_sha "$carry_base"; then
        emit not-carried "the PR payload names no stable base commit for this head; not carrying"
        exit 17
    fi

    # Ancestry, not just difference. A rebase or a force-push produces a head
    # that can legitimately carry the same change identity while being a
    # different line of history — new commits, new authorship, a base the
    # reviewer never saw underneath. The carve-out this implements is a base
    # CATCH-UP, so EVERY hop must be one.
    #
    # Challenge round 3, finding `challenge-r3-codex-adversarial-2` (confirmed
    # P1): checking only that the REVIEWED head is an ancestor lets a chain
    # launder a rewrite. Having carried O to H1, a force-push to an H2 that
    # still descends from O passes — H1 is not in H2's history at all — and the
    # record then states `from_head: H1`, provenance that is false and which
    # the gate now promotes byte for byte. Each generation is anchored to the
    # head it last attested as well as to the reviewed one.
    carry_anchors=$carry_cycle_head
    [ -z "$carry_previous_attests" ] ||
        carry_anchors="$carry_anchors $carry_previous_attests"
    if ! command -v git >/dev/null 2>&1; then
        emit not-carried "git is required to establish that $head is a catch-up rather than a rewrite"
        exit 17
    fi
    for carry_anchor in $carry_anchors; do
        if ! git -C "$repo_dir" --no-replace-objects merge-base --is-ancestor \
            "$carry_anchor" "$head" 2>/dev/null; then
            emit not-carried "$carry_anchor is not an ancestor of $head (history was rewritten, or the commits are not in $repo_dir) — a fresh cycle is required"
            exit 17
        fi
    done

    if ! change_identity "$carry_origin_base" "$carry_cycle_head"; then
        emit not-carried "cannot establish the reviewed change's identity: $change_identity_error"
        exit 17
    fi
    carry_origin_identity=$change_identity_value
    if ! change_identity "$carry_base" "$head"; then
        emit not-carried "cannot establish this head's change identity: $change_identity_error"
        exit 17
    fi
    carry_head_identity=$change_identity_value
    if [ "$carry_origin_identity" != "$carry_head_identity" ]; then
        emit not-carried "the change moved: the reviewed change is $carry_origin_identity and this head's is $carry_head_identity — a fresh cycle is required"
        exit 17
    fi

    # Self-found: re-running `carry` for a head it already attests used to
    # re-carry it, inflating `generation` and setting `from_head` to that head
    # itself — so a resumed session doing the obvious thing corrupted its own
    # provenance chain. Re-proving and saying so is the right answer to a
    # repeated question; rewriting the record is not.
    #
    # Integration cycle 5 (claude), finding `integration-r5-claude-4` (P3):
    # this path re-proved the two FRESH identities against each other and never
    # against the RECORDED one, the rule `verify_carried_attestation` states and
    # `check` enforces. Under any rendering drift it answered "the proof still
    # holds" while re-presenting a record whose change_id differed. Now it asks
    # the same question every other consumer asks.
    if [ "$carry_previous_attests" = "$head" ] &&
        [ "$(jq -r '.carry.change_id // empty' "$state_file")" != "$carry_head_identity" ]; then
        emit not-carried "this cycle's carry record for $head names change identity $(jq -r '.carry.change_id // empty' "$state_file"), but the change now derives $carry_head_identity — the record no longer describes this head; a fresh cycle is required"
        exit 17
    fi
    if [ "$carry_previous_attests" = "$head" ]; then
        release_state_lock
        emit carried \
            "this cycle already attests $head, and the proof still holds (change identity $carry_head_identity)" \
            "" "" "$(jq -c '{carried: .carry}' "$state_file")"
        exit 0
    fi

    carried_at=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
    carry_generation=$((carry_generation + 1))
    carry_payload=$(jq \
        --arg attests "$head" \
        --arg carried_at "$carried_at" \
        --arg from_head "${carry_previous_attests:-$carry_cycle_head}" \
        --arg base_sha "$carry_base" \
        --arg identity "$carry_head_identity" \
        --argjson generation "$carry_generation" '
          .version = 2 |
          .carry = {
            attests_head: $attests,
            from_head: $from_head,
            base_sha: $base_sha,
            change_id: $identity,
            algorithm: "git-diff-digest/three-dot/v1",
            generation: $generation,
            carried_at: $carried_at
          }
        ' "$state_file")
    checker_write_state "$state_file" "$carry_payload"
    release_state_lock
    emit carried \
        "the reviewed change is unchanged (change identity $carry_head_identity); the clean verdict for $carry_cycle_head attests $head with no cycle spent" \
        "" "" "$(jq -c '{carried: .carry}' <<<"$carry_payload")"
    exit 0
    ;;

ci-split)
    # harmon-devkit#1406, threads 4260347229/-240/-252: the split the latest CI
    # evidence implies for this cycle, beside the split the state records. It
    # reads and writes nothing else, so the readiness gate can ask it after its
    # final checks read without settling anything itself.
    [ -n "$state_file" ] && [ -n "$run_id" ] || usage
    read_only=1
    read_state
    state_repo=$(jq -r '.repo' "$state_file")
    state_pr=$(jq -r '.pr' "$state_file")
    state_head=$(jq -r '.head' "$state_file")
    [ "$(jq -r '.run_id // empty' "$state_file")" = "$run_id" ] ||
        die "this cycle state does not belong to run $run_id"
    asset_freshness_check "$state_pr" "$state_repo"
    recorded_split=$(jq -c '{charged:.charged_cycles, exempt:.exempt_cycles}' "$state_file")
    settle_ci_charge
    valid_uint_or_zero "${ci_split_charged:-}" && valid_uint_or_zero "${ci_split_exempt:-}" ||
        die "this cycle state records no usable charged/exempt counters"
    jq -cn --argjson recorded "$recorded_split" --argjson c "$ci_split_charged" \
        --argjson e "$ci_split_exempt" --arg detail "${ci_detail:-the charge is not CI-settled}" \
        '{recorded:$recorded, settled:{charged:$c, exempt:$e}, detail:$detail}'
    ;;

show)
    read_state
    cat "$state_file"
    ;;

reap)
    # A checkout that has never shepherded has no state directory. That is a
    # sweep of an empty set, not an error — the caller runs this
    # unconditionally, so "nothing here" must not be a failure.
    if [ ! -e "$root_dir" ]; then
        jq -cn --arg root "$root_dir" '{
          status:"swept",root:$root,
          scanned:0,reaped:0,kept:0,skipped:0,entries:[]
        }'
        exit 0
    fi
    [ -d "$root_dir" ] || die "state root is not a directory: $root_dir"
    valid_uint "$reap_budget_sec" || die "budget must be a positive integer"
    # Reaping is best-effort cleanup that runs ahead of the work that matters,
    # so it gets a whole-sweep deadline rather than only a per-call one.
    # Sequential entries each carrying their own timeout is how a slow or
    # unreachable GitHub turns a stale backlog into minutes of delay before the
    # current PR is even reserved. Past the deadline the remaining entries are
    # KEPT unexamined — the same answer as any other unreadable state, and the
    # next sweep will try again.
    reap_deadline_epoch=$(($(date -u '+%s') + reap_budget_sec))

    reap_workdir=$(mktemp -d -t codex-cloud-review-reap-XXXXXX) ||
        die "cannot create a temporary sweep directory"
    trap 'rm -rf "$reap_workdir"; rmdir "$reap_lock" 2>/dev/null || true' EXIT
    reap_entries="$reap_workdir/entries.ndjson"
    : >"$reap_entries"

    # Only the layout `reserve` writes — <root>/<owner>/<repo>/<pr>.json — is
    # a candidate. Depth is pinned rather than recursed, and non-`.json`
    # siblings are excluded, so `write_state`'s `.tmp.XXXXXX` leftovers and a
    # leaked `.lock` directory are passed over instead of deleted. This sweep
    # removes state it can positively identify as its own; it is not a
    # general-purpose cleaner for whatever sits under the path it was handed.
    # NUL-delimited: a newline in a path would otherwise split one candidate
    # into two, and a half-path that no longer resolves is a confusing way to
    # discover an unreadable directory. A find that could not complete is a
    # sweep that did not happen, so it fails rather than under-reporting.
    # `*.spend.json` is a run-keyed spend record, not a cycle state, so it is
    # excluded here rather than enumerated and rejected: as a candidate it
    # failed the schema check on every sweep, logging a permanent false
    # "not a recognizable state file" entry and spending sweep budget
    # (Claude cloud reviewer, P2, confirmed).
    find "$root_dir" -mindepth 3 -maxdepth 3 -type f -name '*.json' \
        ! -name '*.spend.json' -print0 \
        >"$reap_workdir/candidates" ||
        die "cannot enumerate state under $root_dir"

    while IFS= read -r -d '' candidate; do
        [ -n "$candidate" ] || continue
        # Derived from the path itself rather than by stripping $root_dir, so
        # a trailing slash in the argument cannot skew the components.
        candidate_parent=${candidate%/*}
        candidate_grandparent=${candidate_parent%/*}
        path_repo="${candidate_grandparent##*/}/${candidate_parent##*/}"
        path_pr=${candidate##*/}
        path_pr=${path_pr%.json}

        state_repo=$(jq -er '
              select(
                type == "object" and (.version == 1 or .version == 2) and
                (.repo | type == "string") and (.pr | type == "number")
              ) | .repo
            ' "$candidate" 2>/dev/null) || {
            reap_record "$candidate" "" "" "" skipped \
                "not a recognizable state file"
            continue
        }
        state_pr=$(jq -er '.pr | tostring' "$candidate" 2>/dev/null) || {
            reap_record "$candidate" "" "" "" skipped \
                "not a recognizable state file"
            continue
        }

        # The same shape `reserve` enforces before it writes. The schema check
        # above proves `.repo` is a string and `.pr` a number, not that either
        # names a repository — and these two become arguments to `gh`.
        if ! valid_repo "$state_repo" || ! valid_uint "$state_pr"; then
            reap_record "$candidate" "$state_repo" "" "" skipped \
                "state does not name a well-formed repository and PR"
            continue
        fi

        # The file says which PR it belongs to and so does its path. Requiring
        # them to agree means a state file that was moved, hand-edited, or
        # dropped in from elsewhere is left alone rather than driving a delete
        # against whatever PR its contents happen to name.
        if [ "$state_repo" != "$path_repo" ] || [ "$state_pr" != "$path_pr" ]; then
            reap_record "$candidate" "$state_repo" "$state_pr" "" skipped \
                "state contents disagree with the path they are stored under"
            continue
        fi

        if [ "$(date -u '+%s')" -ge "$reap_deadline_epoch" ]; then
            reap_record "$candidate" "$state_repo" "$state_pr" "" kept \
                "sweep budget exhausted before this entry was checked"
            continue
        fi

        # Snapshot the state BEFORE the query, so the delete below can prove
        # nothing rewrote it while GitHub was being asked.
        state_snapshot=$(cat "$candidate" 2>/dev/null) || {
            reap_record "$candidate" "$state_repo" "$state_pr" "" skipped \
                "state vanished before it could be examined"
            continue
        }

        # Query FIRST, unlocked. The lock below is the same one
        # `reserve`/`attach`/`check` take, and `acquire_state_lock` is a bare
        # `mkdir` that dies on contention with no retry — so holding it across
        # a network call would abort a live cycle for a DIFFERENT PR that
        # merely shares this git directory, sending a correct session to
        # maintainer reconciliation on exit 2. An open PR's lock is therefore
        # never taken at all: reaping has no business claiming state it has
        # already decided to keep.
        pr_state=
        if pr_payload=$(run_gh pr view "$state_pr" --repo "$state_repo" \
            --json state 2>/dev/null); then
            pr_state=$(printf '%s' "$pr_payload" |
                jq -r 'select(type == "object") | .state // empty' 2>/dev/null) ||
                pr_state=
        fi

        case "$pr_state" in
        CLOSED | MERGED)
            # Only a candidate proven dead is worth locking, and only for the
            # unlink itself.
            reap_lock="${candidate}.lock"
            if ! reap_err=$(mkdir "$reap_lock" 2>&1); then
                reap_lock=
                action=skipped
                detail=$(state_lock_diagnosis "${candidate}.lock" "$reap_err")
            elif [ "$(cat "$candidate" 2>/dev/null)" != "$state_snapshot" ]; then
                # Rewritten (or removed) while we were asking GitHub — the
                # answer we hold describes a file that no longer exists.
                rmdir "$reap_lock" 2>/dev/null || true
                reap_lock=
                action=skipped
                detail="state changed while its PR was being checked"
            elif rm -f "$candidate"; then
                # The run-spend sidecar belongs to this state's PR and is only
                # ever meaningful while that PR is open. It is removed together
                # with a POSITIVELY identified closed-PR state — never on its
                # own, since on its own it carries no PR identity to check.
                rm -f "${candidate%.json}.spend.json"
                rmdir "$reap_lock" 2>/dev/null || true
                reap_lock=
                action=reaped
                detail="PR is $pr_state"
            else
                rmdir "$reap_lock" 2>/dev/null || true
                reap_lock=
                action=kept
                detail="PR is $pr_state but the state file could not be removed"
            fi
            ;;
        OPEN)
            action=kept
            detail="PR is still open"
            ;;
        '')
            # Unreadable is not closed. A rate limit, an expired token, a
            # network blip, or a repository that has become inaccessible all
            # land here, and deleting on any of them would discard live state
            # for a PR still in flight. Keeping costs one stale file until the
            # next sweep; deleting costs a cycle that cannot be resumed.
            action=kept
            detail="PR state is unreadable"
            ;;
        *)
            action=kept
            detail="unrecognized PR state: $pr_state"
            ;;
        esac

        # No release here on purpose: the CLOSED/MERGED arm is the only one
        # that ever takes the lock, and it releases on every path out. The
        # EXIT trap still covers an abort mid-arm.

        # The emptied <owner>/ and <owner>/<repo>/ directories are deliberately
        # LEFT BEHIND. Pruning them read as tidiness and was a race:
        # `acquire_state_lock` does `mkdir -p "$parent"` and then
        # `mkdir "$lock_dir"` non-atomically, so an rmdir landing between the
        # two makes the second call fail ENOENT — reporting lock-inaccessible
        # with missing-parent, naming a lock that does not exist, for a
        # reservation of a different PR that was entitled to proceed. An empty
        # directory costs an inode inside the git directory, is invisible to
        # `git status`, is never pushed, and is reused verbatim by the next
        # `reserve`. Best-effort cleanup must not be able to abort a concurrent
        # reservation, so the cosmetic half of it is simply not done.

        reap_record "$candidate" "$state_repo" "$state_pr" "$pr_state" \
            "$action" "$detail"
    done <"$reap_workdir/candidates"

    jq -s -c --arg root "$root_dir" '{
      status:"swept",
      root:$root,
      scanned:length,
      reaped:([.[] | select(.action == "reaped")] | length),
      kept:([.[] | select(.action == "kept")] | length),
      skipped:([.[] | select(.action == "skipped")] | length),
      entries:.
    }' "$reap_entries"
    ;;

check)
    valid_uint "$timeout_min" || die "timeout must be a positive integer"
    acquire_state_lock
    read_state

    state_repo=$(jq -r '.repo' "$state_file")
    state_pr=$(jq -r '.pr' "$state_file")
    state_head=$(jq -r '.head' "$state_file")
    state_attempt=$(jq -r '.attempt' "$state_file")
    state_phase=$(jq -r '.phase' "$state_file")
    # Review round 2, P1 (confirmed): a new run that starts on the SAME head as
    # a prior one finds that run's `attached` state and resumes it, skipping
    # `reserve` — and with it the run-scope reset that lives there. The prior
    # run's spend is then silently attributed to this one, and its cycle
    # ordinal disagrees with the inherited totals. `reserve` cannot catch this
    # because it is never called; the resume path has to, so the guard lives
    # here where the resume actually happens.
    [ "$state_phase" = "attached" ] || {
        if [ "$state_phase" = "spent" ]; then
            emit indeterminate "head was spent by a settled reservation"
            exit 2
        fi
        emit indeterminate "review request was reserved but its exact trigger is not attached"
        exit 2
    }
    # Review round 5, P1 (confirmed): a caller that names a run is asking for
    # EXACT ownership, so unowned state must not pass as this run's. State
    # written before run scoping existed carries no owner, and treating that
    # as "mine" is the same mistake as treating a foreign owner as mine — it
    # just fails silently instead of loudly. A scoped call gets a scoped
    # answer; an unscoped call (no --run-id) keeps the old behavior.
    if [ -n "$run_id" ]; then
        state_run_id=$(jq -r '.run_id // empty' "$state_file")
        if [ -z "$state_run_id" ]; then
            emit indeterminate "this cycle state records no owning run, so it cannot be confirmed as run $run_id's — reserve a fresh cycle"
            exit 2
        fi
        if [ "$state_run_id" != "$run_id" ]; then
            emit indeterminate "this cycle state belongs to run $state_run_id, not $run_id — reserve a fresh cycle rather than resuming another run's spend"
            exit 2
        fi
    fi

    # Per-finder parameters (#804): when state carries a finder profile,
    # actor identity and classification are driven by it.
    finder_verdict_mode=$(jq -r '.finder.verdict_mode // "clean-sentence"' "$state_file")
    finder_has_surface() {
        jq -e --arg s "$1" '(.finder.surfaces // ["reaction","comment","review","inline"]) | index($s) != null' "$state_file" >/dev/null 2>&1
    }
    finder_trigger_mechanism=$(jq -r '.finder.trigger_mechanism // "review-comment"' "$state_file")
    finder_success_reaction=$(jq -r '.finder.success_reaction // "+1"' "$state_file")
    finder_pending_reaction=$(jq -r '.finder.pending_reaction // "eyes"' "$state_file")
    finder_actionable_pattern=$(jq -r '.finder.actionable_pattern // ""' "$state_file")
    finder_head_binding=$(jq -r '.finder.head_binding // "reviewed-commit-line"' "$state_file")
    finder_metadata_line=$(jq -r '.finder.metadata_line // ""' "$state_file")
    state_finder_actor_id=$(jq -r '.finder.actor_id // empty' "$state_file")
    state_finder_actor_login=$(jq -r '.finder.actor_login // empty' "$state_file")
    if [ -n "$state_finder_actor_id" ]; then
        actor_id=$state_finder_actor_id
        actor_login=${state_finder_actor_login:-$actor_login}
    fi
    [ -n "$actor_id" ] || die "no actor identity: supply --actor-id or use --finder on reserve"
    valid_uint "$actor_id" || die "invalid actor ID"

    state_trigger=$(jq -r '.trigger_comment_id // empty' "$state_file")
    state_reserved=$(jq -r '.reserved_at' "$state_file")
    state_requested=$(jq -r '.requested_at' "$state_file")
    # The head FIRST trigger id, the unbound-badge scan whole ordering. A state
    # written before this field existed has none, and there is no way to
    # recover which trigger came first from a resumed state, so it degrades to
    # the trigger in hand.
    #
    # Review round 5, finding `review-r5-codex-verification-4` (confirmed P3):
    # the previous version of this comment also claimed every state this
    # version writes carries the field, and that is FALSE for a
    # requested-reviewer finder — `attach --requested-at` records when the
    # reviewer was requested and there is no trigger comment to record, so
    # BOTH fields are null and this read came back empty. The boundary then
    # degraded to `0`, which would make every unbound badge block forever
    # rather than "degrade to the trigger in hand". It was inert only because
    # the one requested-reviewer finder in the registry does not declare the
    # `comment` surface, so the scan is never reached — one registry edit from
    # live. The degradation is explicit at the scan itself now rather than
    # resting on that coincidence.
    state_first_trigger=$(jq -r \
        '.first_trigger_comment_id // .trigger_comment_id // empty' "$state_file")
    # trigger_comment_id is null for requested-reviewer finders
    if [ "$finder_trigger_mechanism" = "review-comment" ]; then
        valid_uint "$state_trigger" || die "state has an invalid trigger ID"
    fi
    valid_time "$state_reserved" || die "state has an invalid reservation time"
    valid_time "$state_requested" || die "state has an invalid request time"
    # harmon-devkit#223: the window `bounded_wait` and `run_gh`'s per-call
    # budget measure against `state_reserved` must be the one this cycle was
    # actually reserved under, not whatever `--timeout-min` this particular
    # invocation happened to pass — otherwise a shorter flag here and the
    # unmodified 15-minute default in attempt-2 `reserve` disagree about when
    # the window closes.
    persisted_timeout_min=$(jq -r '.timeout_min // empty' "$state_file")
    resolve_timeout_min "$persisted_timeout_min"
    asset_freshness_check "$state_pr" "$state_repo" check
    persist_adopted_timeout

    provider_status=0
    first_head=$(provider_head "$state_pr" "$state_repo") || provider_status=$?
    if [ "$provider_status" -eq 3 ]; then
        # Not a transient failure: GitHub answered and the PR is dead. The
        # whole stage is over, so this must not consume the bounded window —
        # routing it to bounded_wait is exactly the harmon-devkit#389 bug.
        emit pr-not-open \
            "PR is ${first_head:-no longer open} — the stage is over; stop, do not re-trigger or keep polling"
        exit 14
    elif [ "$provider_status" -ne 0 ]; then
        transient_read_failure "cannot fetch the current open PR head"
    fi
    # harmon-init#752. A cycle can attest a LATER head than its own: `carry`
    # proved that head's change is byte-identical to the one this cycle
    # reviewed. Two consequences, and they are the whole of it.
    #
    # First, two different heads are in play, and conflating them is how this
    # breaks:
    #
    #   $state_head          — the head of the CYCLE. Every EVIDENCE binding
    #                          keys off it: a `Reviewed commit:` line, a
    #                          settled comment's prefix, the receipt this cycle
    #                          emits. It is the head a reviewer actually read.
    #   $expected_live_head  — the head the PR is expected to be AT. Every
    #                          LIVENESS check keys off it. With no carry the
    #                          two are the same value and every check below
    #                          behaves exactly as it did before this existed.
    #
    # The distinction is named once, here, because there are three liveness
    # sites and the first draft of this patched one of them.
    #
    # Second, what is checked HERE is the RECORD'S SHAPE — a claim missing any
    # field the proof is re-derived from is malformed state, and there is no
    # point reading evidence under it. The IDENTITY itself is re-derived
    # elsewhere: in `emit`, immediately before any verdict, because rounds 3
    # and 4 each showed that a fixed point earlier than that leaves an interval
    # in which a retarget can land. See `verify_carried_attestation`.
    #
    # Integration cycle 2, finding `integration-r2-claude-4` (confirmed P3):
    # this comment still said the identity was re-derived here "before any
    # evidence is read", which round 4 made false and which contradicts the
    # comment on the post-hash re-read. These are where the trust argument is
    # written down, so two of them telling a reader opposite things about where
    # the boundary sits is a real defect, not a typo.
    #
    # Everything after this point is the ORDINARY cycle check: challenge round
    # 2 deleted the recursive re-check round 1 added, because re-checking the
    # cycle is not something this code needs to do when the cycle was never
    # copied in the first place.
    expected_live_head=$state_head
    carry_attests=$(jq -r '.carry.attests_head // empty' "$state_file")
    if [ -n "$carry_attests" ]; then
        carry_recorded_identity=$(jq -r '.carry.change_id // empty' "$state_file")
        carry_origin_base=$(jq -r '.last_reviewed_base_sha // empty' "$state_file")
        # Integration cycle 4, finding `integration-r4-codex-cloud-1`
        # (confirmed P1): this demanded a CLEAN recorded verdict. A late finding
        # records `findings`, so every later `check` then exited 2 here before
        # it could see a settlement, and the carried cycle could never
        # converge. The clean requirement belongs where a carry is CREATED
        # (`carry` refuses any other verdict); here the evidence scan below is
        # the authority, so a recorded verdict of either class is admissible.
        carry_recorded_verdict=$(jq -r '.last_reviewed_verdict // empty' "$state_file")
        if ! valid_sha "$carry_attests" || ! valid_sha "$carry_recorded_identity" ||
            ! valid_sha "$carry_origin_base"; then
            emit indeterminate "this cycle claims to attest a later head but its carry record is incomplete: it must name that head, the identity it proved, and the verdict and base it rests on"
            exit 2
        fi
        case "$carry_recorded_verdict" in
        clean | findings) ;;
        *)
            emit indeterminate "this cycle claims to attest a later head but records no verdict it was carried from"
            exit 2
            ;;
        esac
        expected_live_head=$carry_attests
    fi
    if [ "$first_head" != "$expected_live_head" ]; then
        emit head-changed "recorded evidence belongs to an older PR head"
        exit 2
    fi

    workdir=$(mktemp -d -t codex-cloud-review-XXXXXX)
    trap 'rm -rf "$workdir"; rm -f "$lock_dir/pid"; rmdir "$lock_dir" 2>/dev/null || true' EXIT

    actor=$(run_gh api "users/$actor_login") || {
        transient_read_failure "cannot authenticate the configured finder actor"
    }
    printf '%s' "$actor" | jq -e \
        --argjson id "$actor_id" \
        --arg login "$actor_login" '
          (.id == $id) and (.login == $login) and (.type == "Bot")
        ' >/dev/null ||
        {
            emit indeterminate "configured finder login does not resolve to the pinned Bot actor ID"
            exit 2
        }

    # Trigger verification: review-comment finders re-fetch and verify the
    # trigger comment; requested-reviewer finders skip this (no trigger
    # comment exists).
    if [ "$finder_trigger_mechanism" = "review-comment" ] && [ -n "$state_trigger" ]; then
        expected_trigger_body=$(jq -r '.finder.trigger_body // "@codex review"' "$state_file")
        trigger=$(run_gh api "repos/$state_repo/issues/comments/$state_trigger") || {
            transient_read_failure "cannot re-fetch the exact trigger comment"
        }
        printf '%s' "$trigger" | jq -e \
            --argjson id "$state_trigger" \
            --arg created "$state_requested" \
            --arg suffix "/issues/$state_pr" \
            --arg expected "$expected_trigger_body" '
              (.id == $id) and (.created_at == $created) and
              ((.body // "") | gsub("^[[:space:]]+|[[:space:]]+$"; "") == $expected) and
              ((.issue_url // "") | endswith($suffix))
            ' >/dev/null ||
            {
                emit indeterminate "exact trigger metadata changed or is malformed"
                exit 2
            }
    fi

    # Fetch only the surfaces this finder uses.
    printf '%s\n' '[]' >"$workdir/reactions.json"
    if finder_has_surface reaction && [ "$finder_trigger_mechanism" = "review-comment" ] && [ -n "$state_trigger" ]; then
        fetch_evidence \
            "repos/$state_repo/issues/comments/$state_trigger/reactions?per_page=100" \
            "$workdir/reactions.json" \
            "exact-trigger reactions"
    fi
    printf '%s\n' '[]' >"$workdir/comments.json"
    if finder_has_surface comment; then
        fetch_evidence \
            "repos/$state_repo/issues/$state_pr/comments?per_page=100" \
            "$workdir/comments.json" "PR conversation comments"
    fi
    printf '%s\n' '[]' >"$workdir/reviews.json"
    if finder_has_surface review; then
        fetch_evidence \
            "repos/$state_repo/pulls/$state_pr/reviews?per_page=100" \
            "$workdir/reviews.json" "PR reviews"
    fi
    printf '%s\n' '[]' >"$workdir/inline.json"
    if finder_has_surface inline; then
        fetch_evidence \
            "repos/$state_repo/pulls/$state_pr/comments?per_page=100" \
            "$workdir/inline.json" "inline comments"
    fi

    provider_status=0
    second_head=$(provider_head "$state_pr" "$state_repo") || provider_status=$?
    if [ "$provider_status" -eq 3 ]; then
        emit pr-not-open \
            "PR was closed or merged (${second_head:-state unknown}) while evidence was being fetched — the stage is over"
        exit 14
    elif [ "$provider_status" -ne 0 ]; then
        transient_read_failure "cannot re-fetch the PR head before verdict"
    fi
    [ "$second_head" = "$expected_live_head" ] || {
        emit head-changed "PR head changed while evidence was being fetched"
        exit 2
    }

    for evidence in reactions comments reviews inline; do
        case "$evidence" in
        reactions) finder_has_surface reaction || continue ;;
        comments) finder_has_surface comment || continue ;;
        reviews) finder_has_surface review || continue ;;
        inline) finder_has_surface inline || continue ;;
        esac
        jq -e \
            --argjson id "$actor_id" \
            --arg login "$actor_login" '
              all(.[];
                ((.user.id? == $id) | not) or (.user.login? == $login)
              ) and
              all(.[];
                ((.user.login? == $login) | not) or (.user.id? == $id)
              )
            ' "$workdir/$evidence.json" >/dev/null ||
            {
                emit indeterminate "finder-looking activity has an unexpected immutable actor identity"
                exit 2
            }
    done

    while IFS=$'\t' read -r review_id review_time; do
        [ -n "$review_id" ] || review_id=unknown
        valid_time "$review_time" || {
            emit indeterminate "current-head review $review_id carries a malformed submitted_at timestamp"
            exit 2
        }
    done < <(jq -r \
        --argjson id "$actor_id" \
        --arg head "$state_head" '
          .[] | select(.user.id? == $id and .commit_id? == $head) |
          [(.id? // "" | tostring), (.submitted_at? // "")] | @tsv
        ' "$workdir/reviews.json")

    # harmon-devkit#573: the usage-limit reply. When the connector's
    # code-review quota is spent it answers the trigger with a top-level
    # comment — observed verbatim on evanharmon1/harmon-init#1020, comment
    # 5380551548: "You have reached your Codex usage limits for code reviews.
    # You can see your limits in the [Codex usage dashboard](…)". It carries no
    # verdict sentence, no `Reviewed commit` line and no badge, so every
    # classifier below is blind to it and the cycle sat `pending` for the whole
    # window, then spent attempt 2 on the same answer before escalating: ~30
    # minutes to learn something the bot said in five seconds, and a blocker
    # report that could not name the reset time.
    #
    # Matched on the one phrase the message is built around, case-insensitively,
    # and only from the pinned actor after this attempt's own trigger. The match
    # is deliberately narrow: a reworded message simply is not recognised, which
    # restores exactly today's behaviour (wait out the window) rather than
    # inventing a terminal answer — the same fail-closed direction the rest of
    # this file takes.
    #
    # `bounded_wait` acts on this, not the code here, because absence of other
    # evidence is the only state a quota reply can ever be observed in, and
    # every waiting path funnels through there.
    if finder_has_surface comment; then
        # `challenge-r5-codex-adversarial-4`, second site: a usage-limit reply
        # posted in the triggers own second was missed by the strict bound, so
        # the cycle waited out its window and reported 12 instead of the
        # terminal 15 the reply had already given it. Inclusive bound plus the
        # monotonic comment-id tiebreak.
        #
        # The unbound-badge scan above DROPPED that tiebreak in review round 2
        # and this site deliberately keeps it, because the two scans fail in
        # opposite directions. Admitting one extra badge costs one recorded
        # disposition. Admitting one extra usage-limit reply costs the cycle
        # outright: a quota answer is TERMINAL, so a stale refusal read as
        # this attempt answer would end every later cycle on this head with a
        # blocker nobody can settle. Here the id tiebreak is the only thing
        # that can order a same-second reply against the trigger, and unlike
        # the badge scan there is no second wire shape it cannot separate — a
        # usage-limit reply is never edited into existence.
        quota_record=$(jq -r \
            --argjson id "$actor_id" \
            --arg requested "$state_requested" \
            --argjson trigger "${state_trigger:-0}" '
              [.[] | select(
                .user.id? == $id and
                (((.created_at? // "") > $requested) or
                 (((.created_at? // "") == $requested) and
                  ((.id? | type) == "number") and (.id > $trigger))) and
                ((.body // "") | ascii_downcase |
                  test("reached your codex usage limit"))
              ) | select((.id? | type) == "number" and .id > 0)] |
              sort_by(.created_at, .id) | last // null |
              if . == null then ""
              else
                [(.id | tostring), (.created_at // ""),
                 # A reset time where the reply carries one. No observed
                 # instance does, so this stays empty rather than guessing;
                 # the detail then says so explicitly instead of implying a
                 # time nobody was told.
                 ((((.body // "") | [match(
                      "[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}(:[0-9]{2})?Z";
                      "i"
                    ).string] | first) // ""))] | join(",")
              end
            ' "$workdir/comments.json") ||
            {
                emit indeterminate "conversation comments could not be scanned for a usage-limit reply"
                exit 2
            }
        if [ -n "$quota_record" ]; then
            IFS=, read -r quota_comment_id quota_detected_at quota_reset_at \
                <<<"$quota_record"
            valid_time "$quota_detected_at" || {
                emit indeterminate "the finder's usage-limit reply carries a malformed creation time"
                exit 2
            }
            # Terminal HERE, not at the far end of the pass. Everything below
            # this point is evidence evaluation, and several of its branches
            # exit 0 — a thumbs-up on the trigger, a clean review, a recorded
            # disposition. Each of those would certify a head the reviewer has
            # just refused to review, which is the false clean finding
            # 4065974923 reported.
            quota_exhausted_terminal "the finder answered this attempt with a usage-limit reply"
        fi
    fi

    # harmon-devkit#655: is the finder's pending reaction still on THIS
    # attempt's trigger? `reactions.json` is fetched for the exact trigger
    # comment and nothing else, so presence here is exactly the "current
    # attempt's trigger" the issue asks about — and a reaction that has since
    # been removed is simply absent from the fetch, which is how the
    # vanished-without-result case keeps its existing retry behaviour.
    #
    # Read here rather than in `bounded_wait` so the extension can never be
    # decided from an unfetched surface: a finder with no reaction surface, or
    # a read that failed earlier (now exit 16), leaves this at 0.
    if finder_has_surface reaction; then
        pending_reaction_live=$(jq -r \
            --argjson id "$actor_id" \
            --arg pending "$finder_pending_reaction" '
              if any(.[]; .user.id? == $id and .content? == $pending)
              then "1" else "0" end
            ' "$workdir/reactions.json") ||
            {
                emit indeterminate "exact-trigger reactions could not be scanned for the pending signal"
                exit 2
            }
    fi

    # Success reactions must carry usable evidence metadata just like review
    # and comment results. Only the exact latest trigger is consulted.
    while IFS= read -r reaction_time; do
        valid_time "$reaction_time" || {
            emit indeterminate "trigger success reaction carries a malformed timestamp"
            exit 2
        }
    done < <(jq -r \
        --argjson id "$actor_id" \
        --arg success "$finder_success_reaction" '
          .[] | select(.user.id? == $id and .content? == $success) |
          (.created_at? // "")
        ' "$workdir/reactions.json")

    # Settled dispositions are re-verified against the evidence just fetched,
    # never trusted from the state file alone. An entry is honoured only while
    # the target still reads exactly as it did when the disposition was
    # written; an edited finding is a different finding, and its stale entry is
    # ignored (not deleted — the operator settles it again, and the record of
    # what was decided about the earlier text stays put). A target that has
    # since vanished from the evidence settles nothing, which costs nothing:
    # there is no finding left to suppress.
    disposed_comments='[]'
    disposed_reviews='[]'
    settled_list="$workdir/settled.tsv"
    jq -r '
          (.settled // [])[] |
          select((.id | type) == "number") |
          [(.surface // ""), (.id | tostring), (.content_fingerprint // ""),
           (.disposition // "")] |
          @tsv
        ' "$state_file" >"$settled_list"
    applied_dispositions=""
    while IFS='	' read -r settled_surface settled_id settled_fingerprint \
        settled_disposition; do
        [ -n "$settled_surface" ] || continue
        case "$settled_surface" in
        comment) settled_evidence="$workdir/comments.json" ;;
        review) settled_evidence="$workdir/reviews.json" ;;
        *) continue ;;
        esac
        settled_target=$(jq -c \
            --argjson id "$settled_id" '
              [.[] | select(.id? == $id)] | first // empty
            ' "$settled_evidence")
        [ -n "$settled_target" ] || continue
        settled_body=$(printf '%s' "$settled_target" |
            jq -r '(.body // "") | @json')
        settled_edited=$(printf '%s' "$settled_target" |
            jq -r '.updated_at // .submitted_at // ""')
        [ "$(content_fingerprint "$settled_body" "$settled_edited")" = \
            "$settled_fingerprint" ] || continue
        case "$applied_dispositions" in
        *"$settled_disposition"*) ;;
        "") applied_dispositions=$settled_disposition ;;
        *) applied_dispositions="$applied_dispositions and $settled_disposition" ;;
        esac
        case "$settled_surface" in
        comment)
            disposed_comments=$(printf '%s' "$disposed_comments" |
                jq -c --argjson id "$settled_id" '. + [$id] | unique')
            ;;
        review)
            disposed_reviews=$(printf '%s' "$disposed_reviews" |
                jq -c --argjson id "$settled_id" '. + [$id] | unique')
            ;;
        esac
    done <"$settled_list"

    # Current-head inline findings are PARTITIONED, not counted
    # (evanharmon1/harmon-devkit#275). Counting them made the two-attempt
    # contract unfinishable for any head carrying a declined P2: the settled
    # finding re-blocked every later check until a new commit moved the head,
    # which is the opposite of what the shepherd stage asks for — a finding is
    # settled by fixing it OR by declining it with reasoning in its thread.
    #
    # A bot inline comment on this head is ADJUDICATED when its own thread
    # carries a trusted reply posted after it. The replies come from the SAME
    # `pulls/<n>/comments` listing already fetched, because a reply to a review
    # comment IS an inline comment — it is the same resource with
    # `in_reply_to_id` set to the comment it answers. There is no second
    # endpoint to fetch and no GraphQL thread walk needed.
    #
    # Trust is `author_association` in {OWNER, MEMBER, COLLABORATOR} OR the
    # reply's immutable numeric user ID equalling the PR author's. The
    # association alone is not enough: a shepherd driving a fork PR replies as
    # the PR author with association CONTRIBUTOR, and refusing that would make
    # the contract unfinishable again for exactly the sessions this helper
    # exists to serve. The bot may never adjudicate itself.
    #
    # What a reply SAYS is deliberately not examined, and that is a knowingly
    # accepted residual: a content-free trusted reply — "looking into it" —
    # adjudicates the finding just as a reasoned decline does. Requiring an
    # explicit disposition would mean parsing reply prose for intent, which is
    # the exact failure family documented at length above `verdict_class`, and
    # issue #275's acceptance criterion is reply-from-a-trusted-actor, not
    # reply-content. It also matches what SKILL.md §2 already says about the
    # main thread check: it measures whether a thread has been answered, never
    # who thought about it. The cost is bounded because this gate promotes a
    # draft to ready-for-review rather than merging, so a human still reads the
    # disposition that now stands on the PR.
    #
    # Malformed or missing fields on a would-be trusted reply — no numeric user
    # ID, no association, an unparseable timestamp — make that reply untrusted,
    # so the comment stays UNADJUDICATED and the check reports `findings`. That
    # is the opposite of `verdict_class`, where unparseable means indeterminate,
    # and deliberately so: an unreadable verdict says nothing about whether the
    # PR is clean, but an unreadable reply is simply not proof that a human
    # answered the finding. Fail-closed here points at `findings`.
    #
    # The edited-since-reply rule compares the bot comment's `updated_at`
    # against the LATEST trusted reply's `created_at`. Codex edits a finding in
    # place when it revises it, and a reply that predates the edit answered
    # different text — so an edited comment whose replies are all older is
    # unresolved again. `updated_at` absent means never edited and falls back to
    # `created_at`; present but unparseable fails closed, like every other
    # malformed field here.
    #
    # That comparison is STRICT. GitHub timestamps are second-precision, so a
    # reply stamped the same second as an edit cannot prove it came after the
    # edit — and a tie resolved in the reply's favour would silently adjudicate
    # text the replier may never have seen. The never-edited case is unaffected:
    # `updated_at` then equals `created_at`, and a trusted reply is already
    # required to be strictly later than that.
    #
    # The partition also records which REVIEW each finding belongs to, via the
    # inline comment's `pull_request_review_id`. A review is settled only by its
    # OWN findings — see the correlation comment above the review gate below.
    # A current-head bot inline comment carrying no numeric
    # `pull_request_review_id` cannot be attributed to anything, so it settles
    # nothing at all: the whole settled set collapses to empty rather than
    # letting an unattributable finding be counted against some other review.
    #
    # Review round 2, finding `review-r2-codex-verification-1` (confirmed P1):
    # this count and the partition below were TWO DOMAINS FOR ONE QUESTION.
    # Challenge round 5 (`challenge-r5-codex-adversarial-5`) taught the
    # partition to exempt a self-fix summary and left this count unfiltered,
    # so a head whose only actor inline comment was a self-report counted 1
    # here and produced an EMPTY bot set there: nothing was unadjudicated, so
    # `adjudicated_findings` was set, and the attribution assertion below —
    # which requires at least one attributed review — could never be satisfied.
    # The cycle exited 2 and handed a benign, informational state to a human,
    # while the same head with ZERO actor inline comments reached the ordinary
    # pending path. Reproduced as exactly that asymmetry (2 versus 11).
    #
    # In the merge base the two domains AGREED, because neither filtered. The
    # divergence was created by narrowing one of two coupled sites, which is
    # why the fix is one predicate rather than a second filter: the count now
    # asks the same `is_self_report` question every other consumer asks.
    inline_head_findings=$(jq \
        --argjson id "$actor_id" \
        --arg head "$state_head" \
        "$codex_verdict_defs"'
          [.[] | select(
            .user.id? == $id and
            (.original_commit_id? == $head)
          ) | select(is_self_report | not)] | length
        ' "$workdir/inline.json")

    adjudicated_findings=0
    settled_reviews='[]'
    attributed_reviews='[]'
    unattributed_findings=0
    if [ "$inline_head_findings" -gt 0 ]; then
        # Fetched lazily and only once: the PR author identity is needed solely
        # to judge replies, so a head with no inline findings — the ordinary
        # case — spends no call on it. `gh pr view`'s author `id` is a GraphQL
        # node ID and could never compare against the REST `user.id` on a
        # comment, hence the REST pull object rather than the payload
        # `provider_head` already reads.
        #
        # This call lands AFTER the evidence snapshot and after the head check
        # that closes it, so it is also the last chance to notice a push that
        # arrived in between — and the payload already carries `head.sha`, so
        # noticing costs nothing. Without it, the window in which the snapshot
        # is believed would be longer than the window it was verified over,
        # which is exactly the failure the second head check exists to prevent.
        #
        # Accepted residual, unchanged by any of this: a NEW finding arriving on
        # the SAME head after the evidence was fetched is invisible to any
        # single-snapshot design. Only the next check sees it, which is why the
        # caller re-reads the four surfaces immediately before accepting a
        # result.
        pr_payload=$(run_gh api "repos/$state_repo/pulls/$state_pr") || {
            transient_read_failure "cannot fetch the pull request author identity"
        }
        pr_author_id=$(printf '%s' "$pr_payload" |
            jq -er 'select(.user.id | type == "number") | .user.id') ||
            {
                emit indeterminate "pull request payload carries no usable author identity"
                exit 2
            }
        pr_head=$(printf '%s' "$pr_payload" |
            jq -er 'select(.head.sha | type == "string") | .head.sha') ||
            {
                emit indeterminate "pull request payload carries no usable head commit"
                exit 2
            }
        valid_sha "$pr_head" || {
            emit indeterminate "pull request payload reports a malformed head commit"
            exit 2
        }
        [ "$pr_head" = "$expected_live_head" ] || {
            emit head-changed "PR head changed while findings were being adjudicated"
            exit 2
        }

        # The shared verdict defs are loaded here because the round-5 `-5`
        # exemption below needs `is_self_report`, which lives in them. This is
        # the same definition the top-level classifier and `readiness-gate.sh`
        # use, which is the point: one predicate, three consumers.
        inline_partition=$(jq -c \
            --argjson id "$actor_id" \
            --argjson author "$pr_author_id" \
            --arg head "$state_head" \
            "$codex_verdict_defs"'
              def ts($value):
                if ($value | type) == "string" and
                   ($value | test(
                     "^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$"
                   ))
                then $value else null end;
              def edited_at:
                if (.updated_at // null) == null then ts(.created_at)
                else ts(.updated_at) end;
              . as $all |
              [$all[] | select(
                .user.id? == $id and (.original_commit_id? == $head)
              )] as $bot_all |
              # Challenge round 5, finding `challenge-r5-codex-adversarial-5`
              # (confirmed P1, a CONTRACT BREAK against the governing file):
              # AGENTS.md says a self-fix summary — an unbadged report from
              # this bot describing a fix IT made, **in a thread** or as a
              # top-level comment — is informational and owed no second reply.
              # The top-level half was implemented in `verdict_class`, and
              # `readiness-gate.sh` implements the thread half, but THIS
              # partition selected every bot comment on the head with no
              # exemption at all. So the bot own unbadged summary, posted
              # after a session replied "Fixed in <sha>", held the cycle open
              # and was named as the accepted finding evidence.
              #
              # It survived five rounds because every #675 fixture in this
              # suite is top-level; the inline half of that sentence had no
              # case, which is exactly how the two implementations diverged
              # unnoticed. Same predicate as the other two consumers, so all
              # three now answer the same question the same way.
              [$bot_all[] | select(is_self_report | not)] as $bot |
              [$bot[] |
                . as $comment |
                ts($comment.created_at) as $posted |
                ($comment | edited_at) as $edited |
                # Challenge round 3, finding `challenge-r3-codex-adversarial-8`
                # (confirmed P2): GitHub sets `in_reply_to_id` to the THREAD
                # ROOT on every reply, not to the comment being answered, so
                # matching `in_reply_to_id == $comment.id` only ever
                # adjudicated a bot comment that was itself the root. A bot
                # comment posted INTO an existing thread could never be
                # answered — no reply names it — while `readiness-gate.sh` and
                # `ai/agents/integrator.md` both group by root and reported the
                # thread answered. Three implementations, two answers, and
                # `settle` refuses inline targets, so the head could not be
                # cleared. Grouping by root here makes all three agree.
                ($comment.in_reply_to_id // $comment.id) as $root |
                [$all[] | select(
                  (($root | type) == "number") and
                  ((.in_reply_to_id // .id) == $root) and
                  ((.id? // null) != $comment.id) and
                  ((.user.id? | type) == "number") and
                  (.user.id != $id) and
                  ((((.author_association? // "") |
                      (. == "OWNER" or . == "MEMBER" or . == "COLLABORATOR"))) or
                    (.user.id == $author)) and
                  ($posted != null) and
                  (ts(.created_at) != null) and
                  (ts(.created_at) > $posted)
                ) | ts(.created_at)] as $replies |
                {
                  comment: (
                    if ($comment.id? | type) == "number"
                    then $comment.id else null end
                  ),
                  # Challenge round 5, finding `challenge-r5-codex-adversarial-6`
                  # (confirmed P2): `unanswered[]` emitted the per-comment id
                  # while `ai/agents/integrator.md` tells the agent to feed it
                  # into `unanswered_thread_roots`, and the schema defines
                  # those as THREAD ids. A bot comment posted into an existing
                  # thread is not its own root, so the agent was handed a value
                  # the field does not accept. The root is what the reply
                  # endpoint takes too, so it is the useful id either way.
                  root: $root,
                  path: (
                    if ($comment.path? | type) == "string"
                    then $comment.path else null end
                  ),
                  review: (
                    if ($comment.pull_request_review_id? | type) == "number"
                    then $comment.pull_request_review_id else null end
                  ),
                  adjudicated: (
                    ($replies | length) > 0 and $edited != null and
                    (($replies | max) > $edited)
                  )
                }
              ] as $classified |
              {
                unadjudicated:
                  ([$classified[] | select(.adjudicated | not)] | length),
                # harmon-devkit#737 defect 1: every unanswered bot thread on
                # this head, from EVERY review that posted one. The partition
                # was already head-scoped rather than review-scoped, so the
                # count was right; what a caller got back was one accepted
                # review id, which cannot name findings that came from two
                # reviews 18 minutes apart (observed on harmon-devkit#720, where
                # the 14 inline findings of the second review went unanswered
                # until the readiness gate caught them after every integration
                # round was spent). Enumerating them is what lets the caller
                # answer all of them in the round that surfaced them.
                unanswered:
                  ([$classified[] | select(.adjudicated | not) |
                    {thread_root: .root, comment_id: .comment,
                     review_id: .review, path: .path}]),
                unattributed:
                  ([$classified[] | select(.review == null)] | length),
                attributed:
                  ([$classified[] | select(.review != null) | .review] | unique),
                settled: (
                  if ([$classified[] | select(.review == null)] | length) > 0
                  then []
                  else
                    [$classified[] | .review] | unique |
                    map(select(. as $review |
                      [$classified[] | select(.review == $review)] |
                      all(.adjudicated)))
                  end
                )
              }
            ' "$workdir/inline.json")
        inline_unadjudicated=$(printf '%s' "$inline_partition" |
            jq -er '.unadjudicated | select(type == "number")') ||
            {
                emit indeterminate "current-head inline findings could not be partitioned"
                exit 2
            }
        settled_reviews=$(printf '%s' "$inline_partition" |
            jq -ce '.settled | select(type == "array")') ||
            {
                emit indeterminate "current-head inline findings could not be partitioned"
                exit 2
            }
        unattributed_findings=$(printf '%s' "$inline_partition" |
            jq -er '.unattributed | select(type == "number")') ||
            {
                emit indeterminate "current-head inline findings could not be partitioned"
                exit 2
            }
        attributed_reviews=$(printf '%s' "$inline_partition" |
            jq -ce '.attributed | select(type == "array")') ||
            {
                emit indeterminate "current-head inline findings could not be partitioned"
                exit 2
            }
        if [ "$inline_unadjudicated" -gt 0 ]; then
            inline_findings_review_id=$(printf '%s' "$inline_partition" | jq -r '
              (.settled // []) as $s |
              [(.attributed // [])[] |
               select(. as $r | $s | index($r) | not)] |
              first // null | tostring | if . == "null" then "" else . end
            ')
            if [ -z "$inline_findings_review_id" ]; then
                inline_findings_review_id=$(jq -r \
                    --argjson id "$actor_id" \
                    --arg head "$state_head" '
                      [.[] | select(
                        .user.id? == $id and .commit_id? == $head and
                        ((.id? | type) == "number")
                      ) | .id | tostring] | last // ""
                    ' "$workdir/reviews.json")
            fi
            inline_unanswered_extra=$(printf '%s' "$inline_partition" |
                jq -c '{unanswered: (.unanswered // [])}') ||
                {
                    emit indeterminate "unanswered current-head inline threads could not be enumerated"
                    exit 2
                }
            # Challenge round 3, finding `challenge-r3-codex-adversarial-7`
            # (confirmed P2): `emit` omits `accepted` when the id is empty,
            # but BOTH schemas require `accepted` on exit 10, so an exit 10
            # with no citable review produced a result the validator rejects —
            # the caller could not report the finding at all.
            #
            # A review is not the only thing that can be cited, and the
            # finding is real either way: an inline comment with no fetchable
            # review behind it (no review by the actor on this head, or one
            # this check never saw) is still an unanswered finding, and the
            # COMMENT is perfectly good accepted evidence for it. Cite that
            # rather than downgrading a real finding to indeterminate.
            inline_findings_surface=review
            inline_findings_id=$inline_findings_review_id
            if [ -z "$inline_findings_id" ]; then
                inline_findings_surface=comment
                inline_findings_id=$(printf '%s' "$inline_partition" | jq -r '
                  [(.unanswered // [])[] |
                   select((.comment_id | type) == "number") | .comment_id] |
                  first // "" | tostring
                ')
            fi
            [ -n "$inline_findings_id" ] || {
                emit indeterminate "current-head inline findings are unanswered but carry no citable comment or review id"
                exit 2
            }
            emit findings "current-head inline review findings are unanswered by a trusted in-thread reply" \
                "$inline_findings_surface" "$inline_findings_id" "$inline_unanswered_extra"
            exit 10
        fi
        adjudicated_findings=1
    fi

    # Pick the newest accepted current-head result after the latest trigger.
    # This is ordering, not attempt attribution: earlier attempts and pending
    # acknowledgements have no bearing on the decision. An empty review is an
    # ordering result only when current-head inline findings attribute to its
    # exact ID; an unattributed shell remains pending evidence below.
    #
    # Each candidate is tagged with its `surface` (review/comment/reaction).
    # Ids from different GitHub resource types are not chronologically
    # comparable — a review id and a comment id are drawn from unrelated
    # sequences — so when the newest timestamp is shared by candidates from
    # more than one surface, that tie is unresolvable here and `tie:true`
    # says so (harmon-devkit#1014 ruling 4, Codex cycle-1 finding
    # `4007296539`); a same-surface tie is still broken by id, same as
    # before. The bash `tie` check below acts on this only once every
    # non-codex finder mode has already exited, so this flag never changes
    # CodeRabbit/Copilot behavior.
    #
    # Integration remediation 1 (2026-09-14, Codex cloud review on `a5bc99a`,
    # confirmed finding `4010207991`) found two compounding problems with the
    # tie exit as it stood: (1) a `settle`d review/comment is never excluded
    # from tie consideration, so once a human disposes of the finding behind
    # a cross-surface tie, the exact same tie recurs on every later check —
    # an immutable indeterminate result the settlement can never clear,
    # reopening the #275 deadlock class this file works hard everywhere else
    # to avoid; (2) a tie where one side carries an actual badged finding
    # exited indeterminate before the review/comment classifiers below ever
    # got a chance to surface it as `findings`, discarding a concrete result
    # in favor of a shrug.
    #
    # Fixed by tagging each candidate `disposed` (its id is in
    # `disposed_reviews`/`disposed_comments`) rather than dropping it from
    # the array outright: a disposed candidate is answered, not a live
    # contender for "which surface is newest," but it must still be able to
    # BE `newest_result` on its own — the pre-existing `disposed_applied`
    # terminal-clean exit further below depends on a solo disposed finding
    # (nothing else posted on this head) still resolving to its own
    # time/id, exactly as before this fix. So disposed candidates are
    # excluded only from the *diversity* check that decides whether a tie is
    # genuinely live (`$top_live`), never from the candidate pool itself:
    # when nothing live ties with it, a disposed candidate (or several
    # disposed candidates sharing one surface) still resolves normally,
    # same-surface id-tiebreak included; when it ties with something live
    # from a different surface, only the live side counts toward "is this
    # ambiguous," and an `actionable` (severity-badged) live candidate is
    # preferred over declaring an unresolvable tie — findings dominate an
    # ambiguous ordering the same way they already dominate everywhere else
    # in this file. This flag does not itself have to name the single
    # correct finding — not declaring `tie:true` is enough for control to
    # reach the independent `review_result`/`comment_result` classifiers
    # below, which detect and cite the real finding on their own regardless
    # of what `newest_result` pointed at. A live tie with no actionable side
    # is still genuinely unresolvable and still exits indeterminate exactly
    # as before.
    newest_result_record=$(jq -nr \
        --argjson id "$actor_id" \
        --arg head "$state_head" \
        --arg requested "$state_requested" \
        --arg success "$finder_success_reaction" \
        --argjson attributed "$attributed_reviews" \
        --argjson disposed_reviews "$disposed_reviews" \
        --argjson disposed_comments "$disposed_comments" \
        --slurpfile reviews "$workdir/reviews.json" \
        --slurpfile comments "$workdir/comments.json" \
        --slurpfile reactions "$workdir/reactions.json" \
        "$codex_verdict_defs"'
          ([
            $reviews[0][] | select(
              .user.id? == $id and .commit_id? == $head and
              (((.body? // "") != "") or
               (((.id? | type) == "number") and
                (.id as $rid | $attributed | index($rid) != null))) and
              ((.submitted_at? // "") > $requested) and
              ((.id? | type) == "number")
            ) | {time: .submitted_at, id: .id, surface: "review",
                 actionable: has_severity_marker,
                 disposed: ((.id as $rid | $disposed_reviews | index($rid)) != null)}
          ] + [
            $comments[0][] | select(.user.id? == $id) |
            # harmon-devkit#675: an unbadged self-report body is not evidence
            # about the review at all, so it must not be able to win "newest
            # result" and hold a genuinely clean cycle at pending.
            select(verdict_class != "informational") |
            ((.body // "") |
              try match(
                "Reviewed commit[^0-9a-fA-F]+([0-9a-fA-F]{7,40})";
                "i"
              ).captures[0].string catch "") as $prefix |
            select($prefix != "") |
            select(($head | ascii_downcase) | startswith($prefix | ascii_downcase)) |
            select((.created_at? // "") > $requested) |
            select(.id? | is_positive_integer) |
            {time: .created_at, id: .id, surface: "comment",
             actionable: has_severity_marker,
             disposed: ((.id as $cid | $disposed_comments | index($cid)) != null)}
          ] + [
            $reactions[0][] | select(
              .user.id? == $id and .content? == $success and
              ((.created_at? // "") >= $requested) and
              ((.id? | type) == "number")
            ) | {time: .created_at, id: .id, surface: "reaction",
                 actionable: false, disposed: false}
          ]) as $candidates |
          (if ($candidates | length) == 0 then {time:"",id:"",tie:false}
           else
             ($candidates | max_by(.time) | .time) as $max_time |
             ($candidates | map(select(.time == $max_time))) as $top |
             ($top | map(select(.disposed | not))) as $top_live |
             if ($top_live | length) == 0 then
               ($top | sort_by(.surface, .id) | last) as $winner |
               {time: $winner.time, id: $winner.id, tie:false}
             elif ($top_live | map(.surface) | unique | length) > 1 then
               ($top_live | map(select(.actionable))) as $actionable_top |
               if ($actionable_top | length) > 0 then
                 ($actionable_top | sort_by(.surface, .id) | last) as $winner |
                 {time: $winner.time, id: $winner.id, tie: false}
               else
                 {time: $max_time, id:"", tie:true}
               end
             else
               ($top_live[0].surface) as $live_surface |
               ($top | map(select(.surface == $live_surface)) | sort_by(.id) | last) as $winner |
               {time: $winner.time, id: $winner.id, tie:false}
             end
           end) |
          [.time, (.id | tostring), (.tie | tostring)] | join(",")
        ')
    # `@tsv` (and any IFS made only of tab/space/newline) collapses a run of
    # empty fields on read: bash read treats those three characters as IFS
    # whitespace and strips/merges them regardless of how many are
    # consecutive, which would silently reshuffle a row with an empty middle
    # field (id:"" on the tie branch above) into the wrong variables. A comma
    # is not in that class and cannot appear in any of these three fields (an
    # ISO-8601 second, a bare integer, or true/false), so read below splits on
    # it literally and every empty field stays exactly where it is.
    IFS=, read -r newest_result_time newest_result_id newest_result_tie \
        <<<"$newest_result_record"

    # --- Per-finder verdict classification (#804) ---
    # Non-codex verdict modes exit here. The codex clean-sentence classification
    # (the massive block below) only runs for clean-sentence mode.
    if [ "$finder_verdict_mode" = "actionable-count" ]; then
        # CodeRabbit: parse review bodies for "actionable comments posted: N".
        # N=0 means clean; N>0 means findings; no match means pending.
        actionable_review_id=""
        actionable_review_time=""
        actionable_count=-1
        while IFS='	' read -r rid rtime rbody_count; do
            [ -n "$rid" ] || continue
            actionable_count=$rbody_count
            actionable_review_id=$rid
            actionable_review_time=$rtime
        done < <(jq -r \
            --argjson id "$actor_id" \
            --arg head "$state_head" \
            --arg pattern "$finder_actionable_pattern" '
              [.[] | select(
                .user.id? == $id and
                (.commit_id? == $head) and
                ((.body // "") != "")
              ) | {
                id: (if (.id? | type) == "number" then (.id | tostring) else "" end),
                time: (.submitted_at // ""),
                count: ((.body // "") | (try (match($pattern; "i").captures[0].string | tonumber) catch -1))
              }] | sort_by(.time) | .[] |
              [.id, .time, (.count | tostring)] | @tsv
            ' "$workdir/reviews.json" 2>/dev/null)

        if [ "$adjudicated_findings" = "1" ] && [ -n "$actionable_review_id" ]; then
            [ "$actionable_review_time" \> "$state_requested" ] ||
                bounded_wait "adjudicated findings have no accepted review result after the latest trigger"
            require_latest_window_elapsed
            emit clean "current-head findings are all adjudicated by trusted in-thread replies" \
                review "$actionable_review_id"
            exit 0
        fi

        if [ "$actionable_count" -gt 0 ]; then
            emit findings "actionable review comments reported by finder" \
                review "$actionable_review_id"
            exit 10
        elif [ "$actionable_count" -eq 0 ]; then
            [ -n "$actionable_review_id" ] &&
                [ "$actionable_review_time" \> "$state_requested" ] ||
                bounded_wait "clean evidence was not created after the latest trigger"
            require_latest_window_elapsed
            emit clean "finder reported zero actionable comments" \
                review "$actionable_review_id"
            exit 0
        fi
        bounded_wait "no terminal current-head evidence from actionable-count finder yet"
    fi

    if [ "$finder_verdict_mode" = "inline-comment-count" ]; then
        # Copilot: verdict is purely inline-comment-driven. If we got here,
        # any unadjudicated inline findings already exited at 10 above.
        # Check for a submitted review (evidence the finder ran).
        copilot_review_id=$(jq -r \
            --argjson id "$actor_id" \
            --arg head "$state_head" \
            --arg after "$state_requested" '
              [.[] | select(
                .user.id? == $id and
                (.commit_id? == $head) and
                ((.submitted_at // "") > $after) and
                ((.id? | type) == "number")
              ) | .id | tostring] | last // ""
            ' "$workdir/reviews.json")

        if [ -n "$copilot_review_id" ]; then
            if [ "$adjudicated_findings" = "1" ] || [ "$inline_head_findings" -eq 0 ]; then
                require_latest_window_elapsed
                emit clean "requested-reviewer finder submitted a review with no unadjudicated findings" \
                    review "$copilot_review_id"
                exit 0
            fi
        fi

        # harmon-devkit#1927: a finder that answers a clean run with one
        # top-level summary comment (Greptile) and no review. Under head
        # binding `commit-link` that comment is the completion signal when it
        # is the pinned actor's, carries the profile's marker line
        # (`metadata_line`), was created or last edited after this attempt's
        # trigger (the finder edits one comment in place on a retrigger), and
        # names the cycle head through its declared carrier: exactly one line
        # carries `carrier_sentence`, and the commit-page link after it is
        # this repository's commit page for the full head SHA, and the only
        # commit-page link after the carrier (round 3). Other links in
        # the body bind nothing, so prose that quotes a commit cannot certify
        # a head the finder never reviewed (challenge rounds 1 and 2). A
        # never-edited comment created in the trigger's own second is ordered
        # by comment id, as the usage-limit scan is; an edited one has no such
        # proof. Findings still come only from the current-head inline
        # comments handled above, so a summary never clears an unanswered one.
        finder_carrier=$(jq -r '.finder.carrier_sentence // ""' "$state_file")
        if [ "$finder_head_binding" = "commit-link" ] && finder_has_surface comment &&
            [ -n "$finder_metadata_line" ] && [ -n "$finder_carrier" ]; then
            summary_comment_id=$(jq -r \
                --argjson id "$actor_id" \
                --arg head "$state_head" \
                --arg after "$state_requested" \
                --argjson trigger "${state_trigger:-0}" \
                --arg repo "$state_repo" \
                --arg marker "$finder_metadata_line" \
                --arg carrier "$finder_carrier" '
                  def iso: type == "string" and
                    test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$");
                  ($carrier | ascii_downcase) as $c |
                  ("https://github.com/" + ($repo | ascii_downcase) +
                   "/commit/" + $head) as $want |
                  [.[] | select(
                    .user.id? == $id and
                    ((.id? | type) == "number") and .id > 0 and
                    (.created_at? | iso)
                  ) |
                  ([.created_at, .updated_at?] | map(select(iso)) | max) as $touched |
                  select(($touched > $after) or
                    ($touched == $after and .created_at == $touched and
                     $trigger > 0 and .id > $trigger)) |
                  [(.body // "") | split("\n")[] | sub("\r$"; "")] as $lines |
                  select(any($lines[]; test($marker))) |
                  [$lines[] | ascii_downcase | select(contains($c))] as $carried |
                  select(($carried | length) == 1) |
                  [$carried[0] | split($c) | .[1:] | join($c) |
                    scan("\\]\\(([^)[:space:]]*)\\)") | .[0] |
                    select(test("^https://github[.]com/[^/]+/[^/]+/commit/"))] as $urls |
                  select($urls == [$want]) |
                  {id, touched: $touched}] |
                  sort_by(.touched, .id) | last | (.id // "") | tostring
                ' "$workdir/comments.json") ||
                {
                    emit indeterminate "conversation comments could not be scanned for the finder's summary comment"
                    exit 2
                }
            if [ -n "$summary_comment_id" ]; then
                if [ "$adjudicated_findings" = "1" ] || [ "$inline_head_findings" -eq 0 ]; then
                    require_latest_window_elapsed
                    emit clean "finder's summary comment links the current head and no current-head inline finding is unadjudicated" \
                        comment "$summary_comment_id"
                    exit 0
                fi
            fi
        fi
        bounded_wait "no terminal current-head evidence from inline-comment-count finder yet"
    fi

    # Both non-codex finder modes above always exit internally (a terminal
    # `emit`/`exit` on every branch, `bounded_wait` on falling through), so
    # everything from here down runs only for the clean-sentence/codex path
    # this issue scopes to.
    #
    # harmon-devkit#1014 ruling 4: act on the cross-surface tie flagged above.
    if [ "$newest_result_tie" = "true" ]; then
        emit indeterminate "the newest current-head result is tied across surfaces at $newest_result_time and cannot be ordered"
        exit 2
    fi

    # harmon-devkit#1014 ruling 6 (Codex cycle-1 finding `4007296552`): a
    # `Reviewed commit` top-level comment from the actor, naming this exact
    # head, is candidate verdict evidence. The numeric-id filter both
    # `newest_result_record` above and `comment_candidates` below apply
    # exists so `.id` can be used as a tiebreak and as `accepted.id` — it is
    # not a statement that a comment without one doesn't count. Silently
    # dropping one let the checker fall back to older or absent evidence
    # while real, unclassifiable evidence about this head sat right there;
    # fail closed instead.
    #
    # Integration remediation 2 (2026-09-15, Codex cloud review on `30b613c`,
    # confirmed finding `4010671551`) found this scan itself used a looser
    # `type == "number"` check than the `is_positive_integer` predicate the
    # candidate filters use, so a fractional or non-positive id (JSON type
    # still "number") slid past THIS scan while being silently excluded from
    # candidacy elsewhere — an older, unrelated clean result could then be
    # accepted instead of failing closed on the newer, unclassifiable
    # comment. Matching the predicate here closes that gap.
    # Informational self-reports (harmon-devkit#675) are deliberately NOT in
    # this scan: the whole point of that class is that such a body is not
    # evidence about the review, so an unusable id on one loses nothing there
    # is to lose.
    malformed_top_level=$(jq -r \
        --argjson id "$actor_id" \
        --arg head "$state_head" \
        "$codex_verdict_defs"'
          [.[] | select(.user.id? == $id) |
            select(verdict_class != "informational") |
            select(
              ((.body // "") |
                try match(
                  "Reviewed commit[^0-9a-fA-F]+([0-9a-fA-F]{7,40})";
                  "i"
                ).captures[0].string catch "") as $prefix |
              ($prefix != "") and
              (($head | ascii_downcase) | startswith($prefix | ascii_downcase))
            ) |
            select((.id? | is_positive_integer) | not)
          ] | length
        ' "$workdir/comments.json") ||
        {
            emit indeterminate "current-head conversation comments could not be scanned for malformed ids"
            exit 2
        }
    if [ "$malformed_top_level" -gt 0 ]; then
        emit indeterminate "a Reviewed-commit top-level comment from the finder has no usable numeric id"
        exit 2
    fi

    # THE REJECTION FORM (challenge round 3, findings
    # `challenge-r3-codex-adversarial-2` and `-3`, both P1, disposition SPLIT;
    # the summary-table verdict surface it replaces is carried in #1117).
    #
    # Rounds 1 to 3 each tried to bind a badged comment to a head by PARSING
    # its body, and each attempt reproduced a way to lose the badge: the
    # Completed-row arm, then the header-driven columns, then a guard that
    # asked whether the table named *any* commit when the question was whether
    # it named *this* one — and whose `indeterminate` exit was unsettleable by
    # construction, because it fired exactly when the binding it needed was
    # unavailable.
    #
    # Nothing here derives a head any more. The reservation already pins one
    # repo, one PR and one head, and the trigger already scopes the cycle, so a
    # badged comment from the pinned actor posted after that trigger is either
    # bound by its own `Reviewed commit` line — handled by the ordinary
    # candidate path below, with its GitHub-verified prefix resolve — or it is
    # not bound at all, and then it BLOCKS until a human settles it by comment
    # id. `settle` accepts exactly that shape (see its own comment), so the
    # block is always answerable: no parse, no unbindable class, and no way for
    # a badge to be silently dropped.
    #
    # Fail direction: a badged comment about some OTHER head that names no
    # commit also blocks here. That is one recorded disposition, which is the
    # cheap side of this trade — the expensive side is the false clean this
    # whole family of bugs produced.
    # Challenge round 4, findings `challenge-r4-codex-adversarial-1` and `-2`
    # (both confirmed P1). Two independent ways this scan dropped a live badge:
    #
    #   -1  It ended `sort_by(...) | last`, so only the NEWEST unbound badge
    #       was ever considered and the disposed check tested only that one.
    #       Settling the newest made every OLDER undisposed badge invisible —
    #       reproduced as exit 0 with a live unsettled P0. Every undisposed
    #       badge blocks now, and the OLDEST is cited so repeated settling
    #       walks the list instead of clearing it in one go.
    #
    #   -2  The rejection form narrowed the stamp to `.created_at`, while the
    #       guard it replaced used `(.updated_at // .created_at)`. A badge
    #       ADDED BY AN EDIT after the trigger then vanished. One stamp policy
    #       had been applied to three sites whose safety directions are
    #       opposite: the CLEAN path wants the conservative `created_at` (that
    #       is round 3's own `-4`), and this BLOCKING path wants the generous
    #       one. Generous here, conservative there — they are different
    #       questions, not one setting.
    #
    # Disposed ids are filtered inside the query so "is anything still
    # unanswered" is one decision rather than a check against a single id.
    # Challenge round 5, finding `challenge-r5-codex-adversarial-4` (confirmed
    # P1, and a reproduced FALSE CLEAN over a live P0): this bound was strict
    # while the clean-by-reaction path it races is inclusive
    # (`.created_at? >= $requested`, pinned by the suite case
    # `exact-trigger current-request +1 is clean`). So a badge stamped in the
    # TRIGGERS OWN SECOND was dropped while a reaction in that same second
    # certified the cycle clean — one second was the whole difference, and the
    # result carried no `unbound_badged` key at all, so the caller was never
    # told the finding existed.
    #
    # Conservative direction on a blocking scan: admitting one extra badge
    # costs a recorded disposition, dropping one costs the invariant this
    # whole form exists to hold.
    #
    # MAINTAINER RULING, review round 4 (findings `review-r4-codex-verification-1`
    # and `-2`, both confirmed P1): this scan has NO CLOCK. The invariant is
    #
    #   every undisposed badged comment from the pinned actor that names no
    #   reviewed commit and whose COMMENT ID exceeds the head FIRST TRIGGER
    #   ID blocks, and is answered by comment id.
    #
    # Comment ids are monotonic within one resource type, and the first
    # trigger id is written once per head at `attach` and never rebased, so
    # there is nothing left to get wrong about seconds, edits, windows,
    # reservations or reconstructions.
    #
    # MOOTED BY THIS RULING, and this is the point of it. Five consecutive
    # rounds across two stages each closed one leak in one timestamp seam and
    # each left another:
    #
    #   `challenge-r5-codex-adversarial-4`  strict bound dropped a badge in the
    #                                       trigger own second; made it
    #                                       inclusive, added an id tiebreak
    #   `review-r1-codex-verification-1`     the stamp and the tiebreak read
    #                                       different clocks; split the stamp
    #                                       by edit provenance
    #   `review-r2-codex-verification-2`     an edit inside the trigger second
    #                                       is indistinguishable from no edit;
    #                                       deleted the split, kept `>=`
    #   `review-r3-codex-verification-1`     `attach` rebases the request time,
    #                                       so a re-trigger hid a badge; moved
    #                                       the anchor to the reservation
    #   `review-r4-codex-verification-1`     that anchor starved `attach` own
    #                                       fetch budget to one second
    #   `review-r4-codex-verification-2`     and a reconstructed reservation can
    #                                       postdate its trigger, hiding badges
    #                                       again
    #
    # Every one of those was a correct fix to a real defect, and the family
    # never converged, because a timestamp cannot answer "which request does
    # this belong to" — ids can.
    #
    # DOCUMENTED BOUNDARY, accepted on the ruling rather than papered over: a
    # comment that PRE-EXISTS the first trigger and is later EDITED to add a
    # badge is NOT covered. Its id is below the boundary and no id ordering
    # can see the edit. That reverses `review-r1-codex-verification-1`, whose
    # suite case is retired with the tiebreak it pinned. The trade is
    # deliberate: that shape needs the reviewer to edit an older comment
    # instead of posting, while the clock-based alternatives demonstrably
    # produced a fresh false clean every round. The same boundary is stated in
    # `docs/glossary.md` and `docs/guides/codex-review.md`.
    # `review-r5-codex-verification-4`: refuse rather than substitute a
    # boundary. This scan orders comment ids against a comment id, so a state
    # that has none — a requested-reviewer finder that nonetheless declares the
    # `comment` surface — has no boundary to order against, and both available
    # defaults are wrong: 0 blocks every badge the PR has ever carried, and
    # "infinity" blocks none. Unknown is its own answer here as everywhere else
    # in this file.
    valid_uint "$state_first_trigger" || {
        emit indeterminate "this cycle records no trigger comment id, so a badged conversation comment cannot be ordered against the review that asked for it — a finder that reads the comment surface must attach a trigger comment"
        exit 2
    }
    unbound_badged_scan=$(jq -c \
        --argjson id "$actor_id" \
        --argjson first_trigger "$state_first_trigger" \
        --argjson disposed "$disposed_comments" \
        "$codex_verdict_defs"'
          # The domain is bound ONCE and then answered exhaustively, which is
          # `review-r4-codex-verification-3` and `-4`: the previous form
          # computed its two keys from different filter sets, so a badge with
          # a malformed id fell into NEITHER and was silently dropped
          # (fail-open), while a head-bound, pre-trigger or already-disposed
          # comment could land in the unusable key and block a head forever
          # with no settle route (fail-closed). Same domain, three answers,
          # and the shell checks they add up.
          [.[] | select(.user.id? == $id) |
            select(has_severity_marker) |
            select(((.body // "") |
              test("Reviewed commit[^0-9a-fA-F]+[0-9a-fA-F]{7,40}"; "i")) | not) |
            # `. as $comment` first: jq evaluates `index(f)` with `.` bound to
            # the ARRAY being searched, so a bare `index(.id)` resolves `.id`
            # against `$disposed` and dies "Cannot index array with string id"
            # the moment anything IS disposed. Found by the round-4 fixture
            # `challenge-r4-codex-adversarial-1` at its settle step.
            . as $comment |
            select(($disposed | index($comment.id)) == null)
          ] as $domain |
          {
            domain: ($domain | length),
            # Not orderable and not settleable: a badge whose id is not a
            # positive integer cannot be compared with the trigger id nor
            # named in a `settle` call, so it is reported rather than dropped.
            unusable: [$domain[] | select((.id? | is_positive_integer) | not) | .id],
            # Deliberately excluded, and counted so the partition is provable:
            # a badge at or below the first trigger id predates this head
            # review. This is the documented boundary above.
            prior: [$domain[] |
              select(.id? | is_positive_integer) |
              select(.id <= $first_trigger) | .id] | length,
            ids: ([$domain[] |
              select(.id? | is_positive_integer) |
              select(.id > $first_trigger) | .id] | sort)
          }
        ' "$workdir/comments.json") ||
        {
            emit indeterminate "conversation comments could not be scanned for unbound badged findings"
            exit 2
        }
    # The partition is checked, not asserted. If these ever stop adding up a
    # badge has gone missing, which is the one thing this form promises cannot
    # happen — so say so instead of reporting a verdict built on it.
    #
    # Gemini finding 4066758522 on PR harmon-devkit#1125 (adjudicated P3):
    # this read `jq -er`, and `-e` exits 1 when the last output is `false`.
    # So the one outcome the check exists to detect took the generic
    # "could not be partitioned" path and the specific message below could
    # never be reached. With `-r` the two branches split the way they were
    # meant to: a `false` result gets its own sentence below, and this generic
    # arm keeps the case where jq cannot run at all (unparseable scan output,
    # rc 5). Note what `false` covers, since it is more than a mismatched sum:
    # jq treats a missing key as null and `0 + null` as 0, so a scan payload
    # that lost a key also lands on the specific message — which is true of
    # it, because a key that is gone did not account for anything.
    #
    # Worth stating plainly, because a green suite is not evidence either
    # branch has fired: `false` is unreachable from the scan as it stands.
    # Every domain member is a positive integer or not, and if it is, its id
    # is either at-or-below the boundary or above it — the three keys are
    # exhaustive and disjoint by construction. This is defence against a
    # future edit to that query, not a live path, and no fixture can drive it
    # without a production hook that exists only for the test.
    unbound_partition_ok=$(printf '%s' "$unbound_badged_scan" | jq -r '
      (.domain == ((.unusable | length) + .prior + (.ids | length)))
    ') || {
        emit indeterminate "unbound badged findings could not be partitioned"
        exit 2
    }
    [ "$unbound_partition_ok" = "true" ] || {
        emit indeterminate "the unbound badged scan did not account for every badged comment it read — refusing to report a verdict built on an incomplete scan"
        exit 2
    }
    unbound_unusable_ids=$(printf '%s' "$unbound_badged_scan" |
        jq -c '{unbound_unusable: .unusable}') ||
        {
            emit indeterminate "unbound badged findings could not be checked for usable ids"
            exit 2
        }
    unbound_unusable=$(printf '%s' "$unbound_badged_scan" |
        jq -er '.unusable | length') ||
        {
            emit indeterminate "unbound badged findings could not be counted"
            exit 2
        }
    [ "$unbound_unusable" -eq 0 ] || {
        # `review-r4-codex-verification-5`: the ids are computed here and were
        # then thrown away, so the operator was told to re-read "the comment"
        # without being told which. The sibling branch below passes its ids
        # through `emit`s extra slot; so does this one.
        emit indeterminate "a badged conversation comment from the reviewer carries no usable comment id, so it can be neither ordered against this cycle nor settled — re-read the comments named here rather than treating the head as reviewed" \
            "" "" "$unbound_unusable_ids"
        exit 2
    }
    unbound_badged_ids=$(printf '%s' "$unbound_badged_scan" | jq -c '.ids') || {
        emit indeterminate "unbound badged findings could not be enumerated"
        exit 2
    }
    unbound_badged_count=$(printf '%s' "$unbound_badged_ids" |
        jq -er 'length') ||
        {
            emit indeterminate "unbound badged findings could not be counted"
            exit 2
        }
    if [ "$unbound_badged_count" -gt 0 ]; then
        unbound_badged_oldest=$(printf '%s' "$unbound_badged_ids" |
            jq -er 'first | tostring')
        unbound_badged_extra=$(jq -cn \
            --argjson ids "$unbound_badged_ids" '{unbound_badged: $ids}')
        # Challenge round 4, finding `challenge-r4-codex-adversarial-8` (P3):
        # the earlier wording said the comment "cannot be bound to a head"
        # while `accepted.reviewed_commit` sat beside it carrying this cycle's
        # head. Both are true of different things and the phrasing hid that:
        # the COMMENT names no commit, and the CYCLE is pinned to this head by
        # its reservation — which is exactly why settling by comment id is
        # sound. The schema requires `accepted`, so the field stays; the
        # sentence now says which one is which.
        emit findings "$unbound_badged_count badged finding(s) from the finder name no reviewed commit of their own; this cycle is pinned to its reserved head, so settle each by comment id" \
            comment "$unbound_badged_oldest" "$unbound_badged_extra"
        exit 10
    fi

    # Classifying a current-head result is three-way, not binary, because
    # "I cannot tell" is a real answer and reporting it as `findings` is a lie
    # that costs a clean PR its gate.
    #
    # The two Codex formats are structurally disjoint. A clean verdict is a
    # top-level comment whose first line is "Codex Review: Didn't find any
    # major issues." plus a praise clause. Findings are a review body opening
    # "### Codex Review", and the findings themselves are INLINE comments
    # carrying a severity badge — which are rejected before this point. So the
    # prefix is the real signal, and the trailing clause is decoration.
    #
    # Equality on the whole line was the original bug: Codex always appends
    # praise, so it never matched and no PR could satisfy the gate. Screening
    # the tail for "no colon, no digit" replaced it and was not a boundary
    # either — it admitted "… issues. However a race remains". Narrowing to a
    # short exclamation then rejected the real reply "… issues. Chef's kiss."
    # Each rule traded one failure direction for the other because it was
    # trying to read intent out of free text.
    #
    #   * does not open with the verdict sentence   -> findings
    #   * carries a severity marker anywhere        -> findings
    #   * a later line is not Codex's own metadata  -> INDETERMINATE
    #   * otherwise                                 -> clean
    #
    # The trailing clause is NOT one of those tests, and there is no list of
    # praise strings here to extend. Two families of rule were tried in that
    # position and both shipped broken. An allowlist of observed praise could
    # not converge — eight distinct clauses, three of them inside twenty-five
    # minutes — and it deadlocked the PR that was extending it, because that
    # PR's own clause was unlisted. The shape test that replaced it was
    # revised three times and was fail-OPEN each time within minutes of
    # review ("Tests fail on Windows.", "Nice work, tests crash on Windows.",
    # ":warning:", "Work on it."). Length separates nothing in either
    # direction: the longest observed praise, "already looking forward to the
    # next diff.", is 41 characters, and the caveat "But a race remains." is
    # 19.
    #
    # So the decision rests only on the parts of Codex's output that do not
    # vary. The full reasoning, and the residual this knowingly accepts, are
    # in the comment above `verdict_class`. Do not add a fourth attempt at
    # parsing the clause here — the residual is tracked as
    # evanharmon1/harmon-devkit#285.
    #
    # The verdict LINE is not the whole story either: a concern parked further
    # down the body carries no badge, so constraining only the first line let
    # "…issues. Keep it up!\n\nHowever a race remains." read as clean.
    # Everything after the verdict line must therefore be Codex's own metadata
    # — the "Reviewed commit" line and its collapsed About block — and any
    # other prose makes the result indeterminate.
    #
    # The About block is REMOVED rather than truncated at. Cutting the body at
    # the first "<details" validated only the text before it, so a concern
    # appended after the closing tag was invisible. An unterminated block does
    # not match the removal and its contents then fail the check, which is the
    # right direction.
    #
    # Removal is anchored on the block's SUMMARY, not on "<details" alone.
    # Discarding any collapsed block would let a concern hide inside one. The
    # summary is a stable identifier; the block's body is Codex's prose and is
    # deliberately not asserted on, because a reworded boilerplate would then
    # fail the gate on every PR. Residual, accepted knowingly: unbadged text
    # inside the genuine About block passes. A BADGED finding does not —
    # has_severity_marker scans the whole body, block included.
    #
    # And the metadata line is matched WHOLE. `startswith` on the label
    # accepted "**Reviewed commit:** `sha` However a race remains.", which is
    # the same trailing-text hole as the verdict line had, one line lower.
    # A Codex findings review is a body opening "### Codex Review" whose actual
    # findings ARE the inline comments partitioned above — `verdict_class` calls
    # that body `findings` because it does not open with the clean sentence. So
    # once a review's own findings are adjudicated, re-blocking on the review
    # that carried them would make the relaxation pointless: the same settled
    # findings, counted a second time from the other side.
    #
    # The correlation is PER REVIEW, via the `pull_request_review_id` each
    # inline comment carries. Same-head aggregation is not enough, and the
    # two-attempt contract makes the counterexample routine rather than exotic:
    # two findings reviews on one head, the first with adjudicated inline
    # comments and the second stating its finding in the review body alone. A
    # global "something was adjudicated" flag suppresses BOTH, and the check
    # reports adjudicated-clean over an unanswered finding.
    #
    # So a findings-classified current-head review is settled only when it has
    # at least one current-head bot inline comment attributed to it AND every
    # such comment is adjudicated. A findings review with nothing attributed to
    # it is never in the settled set, which subsumes the earlier rule about a
    # findings review with no inline comments at all. A settled review
    # contributes neither `findings` nor `clean` to the aggregate below — it is
    # answered, not a verdict — so an `unrecognized` sibling is still seen.
    #
    # One more condition, and it is not optional: a review whose BODY carries a
    # severity badge is never settled by its inline comments, however well
    # adjudicated those are. Codex states some findings in the review body
    # itself, and attribution cannot reach them — there is no inline comment to
    # reply to — so reclassifying the whole review on the strength of its
    # attributed comments would discard the badged one in silence.
    #
    # That test is `has_severity_marker`, the same whole-body scan
    # `verdict_class` uses, and it is deliberately content-NEGATIVE: it asks
    # whether a stable, machine-emitted badge is ABSENT, never what the prose
    # means. It therefore does not reopen the free-text failure family
    # documented above `verdict_class` — nothing here reads a clause, ranks a
    # phrasing, or maintains a corpus of observed wording.
    #
    # The badge test alone is not enough, for the reason the residual above
    # `verdict_class` records: an UNBADGED concern carries no marker. So a
    # settled review's body must additionally be CARRIER-ONLY — optional leading
    # receipt marker, heading, pinned boilerplate sentence, whole-line
    # Reviewed-commit metadata, the About block, and nothing else non-blank
    # (`is_carrier_only`). Between the two tests the settled path has no
    # free-text surface at all: a badge makes
    # it `findings`, and any other prose makes it not-settled, which is also
    # `findings`.
    #
    # Both failure directions therefore RE-BLOCK. If Codex rewords its
    # boilerplate or restyles its heading, settlement stops matching and the
    # check gates a PR it could have released; it never releases one it should
    # have gated. That is the opposite trade from the verdict line, where
    # pinning the tail deadlocked real PRs — there the strict reading was
    # fail-closed toward *blocking clean work*, here it is fail-closed toward
    # blocking work that still has an open finding.
    # `body_text != ""` drops EMPTY-BODY reviews from verdict classification,
    # and only from verdict classification. GitHub auto-creates a body-less
    # COMMENTED review
    # shell to carry inline comments (reply shells, and Codex's own shell
    # posted before its inline findings land), and an empty body is no
    # evidence in either direction: it has no verdict to be clean and no
    # free-text surface where an unanswered concern could hide — anything it
    # carries is inline comments, which the inline gate above already
    # classifies on their own. Once those comments attribute to its exact
    # review ID, the review timestamp orders their adjudicated result; an
    # unattributed shell remains no result at all. Classifying the shell itself
    # would read it as
    # `findings` (no clean opening sentence) and hard-block a cycle whose
    # real review has not arrived yet. `fetched_reviews` below deliberately
    # still includes shells: inline comments attribute to them by review ID,
    # and dropping the ID would make those comments read as naming a review
    # nobody fetched.
    # A DANGLING shell — an empty-body current-head review by the actor with
    # no inline comment attributed to it — is a review still in flight:
    # Codex posts the shell first and its verdict or findings only after, so
    # clean evidence OLDER than the newest dangling shell may be about to be
    # contradicted and is not accepted, while evidence NEWER than the shell
    # stands (that is the normal shell -> verdict order, so an abandoned
    # shell ages out instead of deadlocking the cycle). Every clean exit
    # below compares its own evidence timestamp against this barrier;
    # GitHub's ISO-8601 UTC strings compare correctly as strings.
    shell_barrier=$(jq -r \
        --argjson id "$actor_id" \
        --arg head "$state_head" \
        --arg requested "$state_requested" \
        --argjson attributed "$attributed_reviews" '
          [.[] | select(
            .user.id? == $id and
            (.commit_id? == $head) and
            ((.submitted_at? // "") > $requested) and
            ((.body // "") == "") and
            ((.id? | type) == "number")
          ) |
          select(.id as $rid | ($attributed | index($rid)) | not) |
          .submitted_at? | select(type == "string")] | max // ""
        ' "$workdir/reviews.json")

    # Did any recorded disposition actually apply on this head? A disposed
    # finding contributes neither `findings` nor `clean` to the aggregates, so
    # without this the settle path could only ever reach a terminal state by
    # borrowing an unrelated clean verdict or reaction — and on its own it fell
    # through to the bounded wait and escalated, which is the deadlock `settle`
    # exists to end.
    disposed_applied=0
    disposed_review_hits=$(jq -r \
        --argjson id "$actor_id" \
        --arg head "$state_head" \
        --argjson disposed "$disposed_reviews" \
        "$codex_verdict_defs"'
          [.[] | select(
            .user.id? == $id and
            (.commit_id? == $head) and
            (body_text != "")
          ) | . as $review |
          select(verdict_class == "findings") |
          select((($review.id? | type) == "number") and
                 (($disposed | index($review.id)) != null))
          ] | length
        ' "$workdir/reviews.json") || die "cannot evaluate recorded dispositions"
    [ "$disposed_review_hits" -eq 0 ] || disposed_applied=1
    review_result_record=$(jq -r \
        --argjson id "$actor_id" \
        --arg head "$state_head" \
        --arg requested "$state_requested" \
        --argjson settled "$settled_reviews" \
        --argjson disposed "$disposed_reviews" \
        "$codex_verdict_defs"'
          [.[] | select(
            .user.id? == $id and
            (.commit_id? == $head) and
            (body_text != "")
          ) |
          . as $review | verdict_class as $class |
          if ($review.submitted_at > $requested) or $class == "findings" then
           if $class == "findings" then
            # A recorded disposition settles the review BODY on its own,
            # badge and prose included — that is what was disposed of. It
            # says nothing about the inline comments hanging off that same
            # review, which keep their own reply-based path above.
            (if (($review.id? | type) == "number") and
                ($disposed | index($review.id))
             then {class:"settled",time:$review.submitted_at,id:$review.id}
             elif (($review.id? | type) == "number") and
                ($settled | index($review.id)) and
                ((has_severity_marker) | not) and
                is_carrier_only
             then {class:"settled",time:$review.submitted_at,id:$review.id}
             else {class:"findings",time:$review.submitted_at,id:$review.id} end)
           else {class:$class,time:$review.submitted_at,id:$review.id} end
          else {class:"none",time:$review.submitted_at,id:$review.id} end
          ] as $classified |
          if any($classified[]; .class == "findings") then
            ([$classified[] | select(.class == "findings")] |
             sort_by(.time, .id) | last)
          else ([$classified[] |
                  select(.class == "unrecognized" or .class == "clean")] |
                sort_by(.time, .id) | last // {class:"none",time:"",id:""}) end |
          [.class, .time, (.id | tostring)] | @tsv
        ' "$workdir/reviews.json")
    IFS=$'\t' read -r review_result review_result_time review_result_id <<<"$review_result_record"
    # The reviews this check actually saw for the current head, by ID. The
    # adjudicated-clean fallback below reconciles the two endpoints against
    # each other with it: an inline comment naming a review nobody fetched is
    # incomplete evidence, not a settled finding.
    fetched_reviews=$(jq -c \
        --argjson id "$actor_id" \
        --arg head "$state_head" '
          [.[] | select(
            .user.id? == $id and
            (.commit_id? == $head) and
            ((.id? | type) == "number")
          ) | .id] | unique
        ' "$workdir/reviews.json")
    findings_review_id=""
    if [ "$review_result" = "findings" ]; then
        findings_review_id=$(jq -r \
            --argjson id "$actor_id" \
            --arg head "$state_head" \
            --argjson disposed "$disposed_reviews" \
            --argjson settled "$settled_reviews" \
            "$codex_verdict_defs"'
              [.[] | select(
                .user.id? == $id and
                (.commit_id? == $head) and
                (body_text != "")
              ) | . as $review | verdict_class as $class |
              select($class == "findings") |
              select(
                (($review.id? | type) != "number") or
                (($disposed | index($review.id)) == null)
              ) |
              select(
                (($review.id? | type) != "number") or
                (($settled | index($review.id)) == null) or
                has_severity_marker or (is_carrier_only | not)
              ) |
              .id | tostring] | first // ""
            ' "$workdir/reviews.json")
        emit findings "current-head review requires adjudication" \
            review "$findings_review_id"
        exit 10
    fi
    comment_candidates="$workdir/comment-candidates.tsv"
    jq -r \
        --argjson id "$actor_id" \
        "$codex_verdict_defs"'
          .[] | select(.user.id? == $id) |
          # An unbadged self-report (harmon-devkit#675) is informational
          # rather than a finding, and contributes to no aggregate.
          select(verdict_class != "informational") |
          ((.body // "") |
            try match(
              "Reviewed commit[^0-9a-fA-F]+([0-9a-fA-F]{7,40})";
              "i"
            ).captures[0].string catch "") as $prefix |
          select($prefix != "") |
          select(.id? | is_positive_integer) |
          [
            $prefix,
            verdict_class,
            (.id | tostring),
            (.created_at // "")
          ] | @tsv
        ' "$workdir/comments.json" >"$comment_candidates"

    comment_result=none
    comment_result_time=""
    comment_result_id=""
    clean_comment_time=""
    clean_comment_id=""
    findings_comment_id=""
    while IFS='	' read -r prefix classification comment_id comment_created; do
        [ -n "$prefix" ] || continue
        valid_time "$comment_created" || {
            emit indeterminate "bot review comment carries a malformed creation time"
            exit 2
        }
        if [ "$classification" != "findings" ] &&
            ! [ "$comment_created" \> "$state_requested" ]; then
            continue
        fi
        grep -Eq '^[0-9a-fA-F]{7,40}$' <<<"$prefix" || {
            emit indeterminate "bot review comment contains a malformed commit prefix"
            exit 2
        }
        prefix_lower=$(printf '%s' "$prefix" | tr '[:upper:]' '[:lower:]')
        head_lower=$(printf '%s' "$state_head" | tr '[:upper:]' '[:lower:]')
        case "$head_lower" in "$prefix_lower"*) ;; *) continue ;; esac
        # A disposed finding contributes neither `findings` nor `clean`: it is
        # answered, not a verdict. Skipping it here rather than after the
        # resolve is deliberate — `settle` already resolved this exact prefix
        # against this exact head, and the head cannot have moved since (both
        # head checks above pin it), so the call would re-prove a fact the
        # disposition already carries.
        if [ "$classification" = "findings" ] && valid_uint "$comment_id" &&
            printf '%s' "$disposed_comments" |
            jq -e --argjson id "$comment_id" 'index($id) != null' >/dev/null; then
            disposed_applied=1
            continue
        fi
        resolved_payload=$(run_gh api "repos/$state_repo/commits/$prefix") ||
            transient_read_failure "cannot resolve a reviewed commit prefix through GitHub"
        resolved=$(printf '%s' "$resolved_payload" | jq -er '.sha') || {
            emit indeterminate "GitHub returned malformed commit-prefix data"
            exit 2
        }
        valid_sha "$resolved" || {
            emit indeterminate "GitHub returned an invalid resolved commit"
            exit 2
        }
        [ "$resolved" = "$state_head" ] || {
            emit indeterminate "reviewed commit prefix does not resolve to the current head"
            exit 2
        }
        if [ "$classification" = "findings" ]; then
            comment_result=findings
            [ -n "$findings_comment_id" ] || findings_comment_id=$comment_id
        elif [ "$comment_result" != "findings" ] && {
            [ "$comment_created" \> "$comment_result_time" ] || {
                [ "$comment_created" = "$comment_result_time" ] &&
                    [ "$comment_id" -gt "${comment_result_id:-0}" ]
            }
        }; then
            # Findings dominate. Non-finding classifications use provider
            # order, matching review bodies: a newer valid clean result may
            # supersede an older unrecognized one, but never vice versa.
            comment_result=$classification
            comment_result_time=$comment_created
            comment_result_id=$comment_id
        fi
        if [ "$classification" = "clean" ] && {
            [ "$comment_created" \> "$clean_comment_time" ] || {
                [ "$comment_created" = "$clean_comment_time" ] &&
                    [ "$comment_id" -gt "${clean_comment_id:-0}" ]
            }
        }; then
            clean_comment_time=$comment_created
            clean_comment_id=$comment_id
        fi
    done <"$comment_candidates"

    if [ "$comment_result" = "findings" ]; then
        emit findings "current-head conversation finding requires adjudication" \
            comment "$findings_comment_id"
        exit 10
    fi
    if [ "$comment_result" = "unrecognized" ] &&
        [ "$comment_result_time" = "$newest_result_time" ] &&
        [ "$comment_result_id" = "$newest_result_id" ]; then
        emit indeterminate "current-head result opens with the clean verdict but carries prose beyond Codex's own metadata"
        exit 2
    fi
    if [ "$review_result" = "unrecognized" ] &&
        [ "$review_result_time" = "$newest_result_time" ] &&
        [ "$review_result_id" = "$newest_result_id" ]; then
        emit indeterminate "current-head review opens with the clean verdict but carries prose beyond Codex's own metadata"
        exit 2
    fi

    # A positive reaction on this exact latest trigger is the one immediate
    # re-trigger terminal: its causal binding is unambiguous, so it need not
    # wait out the window. Findings have already exited above.
    like_evidence=$(jq -c \
        --argjson id "$actor_id" \
        --arg requested "$state_requested" '
          [.[] | select(
            .user.id? == $id and .content? == "+1" and
            (.created_at? >= $requested) and
            ((.created_at? | type) == "string") and
            ((.id? | type) == "number")
          )] | sort_by(.created_at, .id) | last // null
        ' "$workdir/reactions.json")
    like_time=$(printf '%s' "$like_evidence" | jq -r '.created_at? // ""')
    like_id=$(printf '%s' "$like_evidence" | jq -r '.id? // "" | tostring')
    if [ -n "$like_id" ]; then
        if [ -n "$shell_barrier" ] && ! [ "$like_time" \> "$shell_barrier" ]; then
            emit pending "a newer empty review shell is still in flight for this head"
            exit 11
        fi
        emit clean "authenticated bot reacted positively on the exact latest trigger" \
            reaction "$like_id"
        exit 0
    fi

    # harmon-devkit#1014 ruling 5 (Codex cycle-1 finding `4007296546`):
    # `review_result` above is computed only from reviews with a non-empty
    # body — `verdict_class` needs body text — so an EMPTY-body review whose
    # inline findings are fully adjudicated never appears in it at all, even
    # though `newest_result_record` above already orders such a review ahead
    # of an older non-empty one (see its own "ordering, not attempt
    # attribution" comment). When that happens, `review_result` can read
    # "clean" from the older review while `newest_result` correctly points at
    # the newer, adjudicated one; forcing the clean branch below to match
    # `newest_result` against the OLDER review's evidence then bounded-waits
    # forever, because the older review can never become the newest one it
    # already lost to. The same shape applies to a NON-empty review too: a
    # findings review whose inline findings are fully adjudicated is
    # reclassified to "settled" (not "clean") by `review_result_record`
    # above, so it likewise falls out of `review_result` while still being
    # able to win `newest_result` on the strength of its non-empty body.
    # Detect either case directly — `newest_result` names a review that is a
    # member of `$settled_reviews`, the inline-reply-adjudication set — and
    # skip the clean branch so control reaches the existing
    # `adjudicated_findings` branch below instead. This is a pure exclusion:
    # it can only prevent entering the clean branch, never cause it to fire
    # when it wouldn't have otherwise.
    newest_is_settled_review=false
    if [ "$adjudicated_findings" = "1" ]; then
        newest_is_settled_review=$(jq -r \
            --arg time "$newest_result_time" \
            --arg id "$newest_result_id" \
            --argjson settled "$settled_reviews" '
              ([.[] | select(
                ((.id? | type) == "number") and ((.id | tostring) == $id) and
                ((.submitted_at? // "") == $time) and
                (.id as $rid | ($settled | index($rid)) != null)
              )] | length) > 0
            ' "$workdir/reviews.json")
    fi
    if { [ "$review_result" = "clean" ] || [ "$comment_result" = "clean" ]; } &&
        [ "$newest_is_settled_review" != "true" ]; then
        # The newest clean evidence must be NEWER than the dangling-shell
        # barrier above: an older clean result cannot vouch for a head whose
        # next review is already in flight.
        #
        # Strictly newer, deliberately. GitHub timestamps these resources to
        # whole seconds, so a shell and the verdict can tie, and a tie is
        # undecidable — the verdict may belong to the shell's review or
        # predate a review that is now in flight. `>` reads a tie as pending:
        # fail closed.
        clean_review_time=""
        clean_review_id=""
        if [ "$review_result" = "clean" ]; then
            # One query for both the timestamp and the review id it belongs
            # to (harmon-devkit#639 gauntlet challenge round 4, orchestrator-
            # authorized: expose which review result.integrator's schema-
            # required accepted.{surface,id} should report) — sort_by/last
            # rather than two separate `max` queries, so the id can never
            # drift from the timestamp that selected it.
            clean_review_evidence=$(jq -c \
                --argjson id "$actor_id" \
                --arg head "$state_head" \
                --arg requested "$state_requested" \
                "$codex_verdict_defs"'
                  [.[] | select(
                    .user.id? == $id and
                    (.commit_id? == $head) and
                    ((.submitted_at? // "") > $requested) and
                    (body_text != "")
                  ) | select(verdict_class == "clean") |
                  select((.submitted_at? | type) == "string" and (.id? | type) == "number")] |
                  sort_by(.submitted_at, .id) | last // null
                ' "$workdir/reviews.json")
            clean_review_time=$(printf '%s' "$clean_review_evidence" | jq -r '.submitted_at? // ""')
            clean_review_id=$(printf '%s' "$clean_review_evidence" | jq -r '.id? // "" | tostring')
        fi
        newest_clean=$clean_review_time
        newest_clean_surface=review
        newest_clean_id=$clean_review_id
        if [ "$clean_comment_time" \> "$newest_clean" ] || {
            [ "$clean_comment_time" = "$newest_clean" ] &&
                [ "${clean_comment_id:-0}" -gt "${newest_clean_id:-0}" ]
        }; then
            newest_clean=$clean_comment_time
            newest_clean_surface=comment
            newest_clean_id=$clean_comment_id
        fi
        if [ -n "$shell_barrier" ] && ! [ "$newest_clean" \> "$shell_barrier" ]; then
            emit pending "a newer empty review shell is still in flight for this head"
            exit 11
        fi
        [ -n "$newest_clean" ] || bounded_wait "the cycle has no terminal current-head evidence yet"
        [ -n "$newest_clean_id" ] || bounded_wait "clean evidence has no accepted object ID"
        [ "$newest_clean" = "$newest_result_time" ] &&
            [ "$newest_clean_id" = "$newest_result_id" ] ||
            bounded_wait "the newest current-head result is not clean"
        require_latest_window_elapsed
        emit clean "authenticated bot posted the newest current-head result after the latest trigger" \
            "$newest_clean_surface" "$newest_clean_id"
        exit 0
    fi

    # Last of the clean paths, deliberately after the three above: a verdict
    # Codex itself posted for this head is stronger evidence than findings the
    # session answered, so it is reported as such. The detail differs from the
    # others on purpose — the caller must be able to tell "Codex said clean"
    # from "the findings were all answered", because only the second one means
    # a human wrote the rationale that now stands on the PR.
    #
    # Reaching it requires the two endpoints to AGREE, not merely for the
    # replies to check out. `unadjudicated == 0` is a statement about inline
    # comments alone, and on its own it can be true while the attribution that
    # justifies suppressing the findings review is missing: a comment with no
    # `pull_request_review_id` belongs to a review this check cannot name, and
    # an attributed ID absent from the fetched current-head reviews names one
    # it never saw. Either way the settled-review reasoning above rests on
    # evidence that is not there.
    #
    # That is `indeterminate`, deliberately — not `findings` and not `clean`.
    # Nothing here says the findings are open (every reply checked out) and
    # nothing says they are settled (the review side is unaccounted for). It is
    # the same three-way discipline `verdict_class` uses: incomplete evidence
    # is its own answer, and the caller escalates rather than acting on a
    # verdict this check cannot support.
    if [ "$adjudicated_findings" = "1" ]; then
        jq -ne \
            --argjson unattributed "$unattributed_findings" \
            --argjson attributed "$attributed_reviews" \
            --argjson settled "$settled_reviews" \
            --argjson fetched "$fetched_reviews" '
              ($unattributed == 0) and
              (($attributed | length) > 0) and
              all($attributed[]; . as $review | $settled | index($review)) and
              all($settled[]; . as $review | $fetched | index($review))
            ' >/dev/null ||
            {
                emit indeterminate "current-head findings are adjudicated but their review attribution is incomplete across the comment and review endpoints"
                exit 2
            }
        # Here the barrier is UNCONDITIONAL: any dangling shell holds this
        # exit at pending, with no timestamp comparison at all. Two earlier
        # revisions tried to time-order the shell against inline activity —
        # first the whole endpoint (an unrelated comment cleared it), then
        # the adjudication evidence (a reply to an EARLIER finding cleared a
        # NEWER shell, and a reply's author needs no trust to move the max) —
        # and both were fail-open, because a shell is opaque: nothing in it
        # says which future content it carries, so no other thread's
        # timestamps can be correlated against it. What CAN be said is where
        # a dangling shell at this exit can still be headed. The legitimate
        # shell-then-verdict flow never arrives here — a clean verdict is a
        # review body, a top-level comment, or a reaction, and each exits
        # above through its own time-ordered gate — so a shell that is still
        # dangling at this point is a review in flight or an abandoned one,
        # and both are pending: fail closed, bounded by the attempt window.
        # If an abandoned shell still dangles, this exit stays pending after
        # findings are adjudicated and the bounded window escalates.
        # Deliberate, not a gap: an actor shell nobody can
        # explain plus adjudicated findings is incomplete evidence, and the
        # checker's discipline for incomplete evidence is a human hand-off,
        # never a green it cannot support.
        if [ -n "$shell_barrier" ]; then
            emit pending "an empty review shell is still unresolved for this head"
            exit 11
        fi
        adjudicated_review_id=$(jq -r \
            --argjson settled "$settled_reviews" '
              [.[] | select((.id? | type) == "number") |
               . as $r | select($settled | index($r.id)) |
               {id: ($r.id | tostring), time: ($r.submitted_at // "")}] |
              sort_by(.time, (.id | tonumber)) | last // null | .id // ""
            ' "$workdir/reviews.json")
        adjudicated_review_time=$(jq -r \
            --argjson id "$adjudicated_review_id" '
              [.[] | select(.id? == $id)] | first | .submitted_at? // ""
            ' "$workdir/reviews.json")
        [ -n "$adjudicated_review_id" ] || bounded_wait "adjudicated findings have no accepted review result after the latest trigger"
        [ "$adjudicated_review_time" = "$newest_result_time" ] &&
            [ "$adjudicated_review_id" = "$newest_result_id" ] ||
            bounded_wait "the newest current-head result is not the adjudicated review"
        require_latest_window_elapsed
        emit clean "newest current-head findings after the latest trigger are adjudicated by trusted in-thread replies" \
            review "$adjudicated_review_id"
        exit 0
    fi

    # Every non-thread finding on this head carries a recorded disposition and
    # nothing on any surface contradicts it (findings and unrecognized results
    # exited above). That is terminal, and it is reported with its own detail:
    # a human wrote these dispositions, exactly as with the inline
    # adjudicated-clean path, and the caller must be able to tell that from a
    # verdict Codex itself posted.
    if [ "$disposed_applied" = "1" ]; then
        if [ -n "$shell_barrier" ]; then
            emit pending "an empty review shell is still unresolved for this head"
            exit 11
        fi
        # The detail names the DISPOSITIONS actually applied, not just that
        # some existed: "declined" and "filed" mean different things to
        # whoever reads this result, and a mixture means both happened.
        disposed_surface=""
        disposed_id=""
        disposed_review_latest=$(jq -r \
            --argjson disposed "$disposed_reviews" \
            --arg requested "$state_requested" '
              [.[] | select((.id? | type) == "number") |
               . as $r | select($disposed | index($r.id)) |
               select((.submitted_at // "") > $requested) |
               {id: ($r.id | tostring), time: ($r.submitted_at // "")}] |
              sort_by(.time, (.id | tonumber)) | last // null | .id // ""
            ' "$workdir/reviews.json")
        # `created_at` throughout. The summary comment's edit-time stamp went
        # out with the #718 verdict surface in challenge round 3 (carried in
        # #1117); every comment this block can now see is dated once, when it
        # was posted.
        # `> $requested` is DELIBERATE and stays: a settlement recorded before
        # the latest trigger cannot certify the re-review that trigger asked
        # for. `an earlier settled finding cannot make a re-trigger clean
        # without new evidence` pins it, and the reservation comment above
        # states the same rule from the other side — settlements persist for
        # the record, they do not certify a later attempt. Challenge round 3's
        # finding `challenge-r3-codex-adversarial-10` proposed removing this
        # filter and was adjudicated DECLINED as a false positive: removing it
        # is a fail-open and makes that pinned case fail.
        disposed_comment_latest=$(jq -r \
            --argjson disposed "$disposed_comments" \
            --arg requested "$state_requested" '
              [.[] | select((.id? | type) == "number") |
               . as $r | select($disposed | index($r.id)) |
               select((.created_at // "") > $requested) |
               {id: ($r.id | tostring), time: ($r.created_at // "")}] |
              sort_by(.time, (.id | tonumber)) | last // null | .id // ""
            ' "$workdir/comments.json")
        if [ -n "$disposed_review_latest" ]; then
            disposed_surface=review
            disposed_id=$disposed_review_latest
        fi
        if [ -n "$disposed_comment_latest" ]; then
            disposed_comment_time=$(jq -r \
                --argjson id "$disposed_comment_latest" '
                  [.[] | select(.id? == $id)] | first | .created_at? // ""
                ' "$workdir/comments.json")
            disposed_review_time=""
            if [ -n "$disposed_review_latest" ]; then
                disposed_review_time=$(jq -r \
                    --argjson id "$disposed_review_latest" '
                      [.[] | select(.id? == $id)] | first | .submitted_at? // ""
                    ' "$workdir/reviews.json")
            fi
            if [ -z "$disposed_surface" ] ||
                [ "$disposed_comment_time" \> "$disposed_review_time" ] ||
                {
                    [ "$disposed_comment_time" = "$disposed_review_time" ] &&
                        [ "$disposed_comment_latest" -gt "$disposed_review_latest" ]
                }; then
                disposed_surface=comment
                disposed_id=$disposed_comment_latest
            fi
        fi
        case "$disposed_surface" in
        review) disposed_latest_time=${disposed_review_time:-$(jq -r --argjson id "$disposed_id" '[.[] | select(.id? == $id)] | first | .submitted_at? // ""' "$workdir/reviews.json")} ;;
        comment) disposed_latest_time=$disposed_comment_time ;;
        *) disposed_latest_time= ;;
        esac
        [ -n "$disposed_id" ] || bounded_wait "settled findings have no accepted result after the latest trigger"
        [ "$disposed_latest_time" = "$newest_result_time" ] &&
            [ "$disposed_id" = "$newest_result_id" ] ||
            bounded_wait "the newest current-head result is not the settled finding"
        require_latest_window_elapsed
        emit clean "newest current-head non-thread findings after the latest trigger are settled: ${applied_dispositions:-recorded dispositions}" \
            "$disposed_surface" "$disposed_id"
        exit 0
    fi

    bounded_wait "no terminal current-head evidence yet"
    ;;

settle)
    # Inline findings are settled by a trusted reply in their own thread. A
    # badged finding stated in a top-level comment or in a review BODY has no
    # thread to reply to, so nothing on GitHub can ever record that a human
    # answered it and `check` reports `findings` for that head forever — the
    # #275 deadlock, reappearing on the two surfaces the reply rule cannot
    # reach. This command is the local record of that answer, and it is
    # deliberately narrow, and its DOMAIN IS WHAT `check` BLOCKS ON — every
    # body whose `verdict_class` is `findings`, badged or not — never "what
    # carries a badge" (challenge round 2, findings `-1`/`-3`; the pre-round-2
    # badge-only wording was still stated here and in the file header, which
    # is challenge round 5 finding `challenge-r5-codex-adversarial-3`). A
    # target must still come from the pinned actor and resolve to this state's
    # own head, or bind to it by comment id where the body names no commit of
    # its own.
    [ -n "$surface" ] && [ -n "$target_id" ] && [ -n "$disposition" ] &&
        [ -n "$note" ] && [ -n "$actor_id" ] || usage
    valid_uint "$actor_id" || die "invalid actor ID"
    valid_uint "$target_id" || die "invalid target ID"
    case "$surface" in
    comment | review) ;;
    *) die "surface must be comment or review" ;;
    esac
    case "$disposition" in
    declined | filed) ;;
    *) die "disposition must be declined or filed" ;;
    esac
    settled_at=$(now_utc)
    acquire_state_lock
    read_state

    state_repo=$(jq -r '.repo' "$state_file")
    state_pr=$(jq -r '.pr' "$state_file")
    asset_freshness_check "$state_pr" "$state_repo"
    state_head=$(jq -r '.head' "$state_file")
    state_attempt=$(jq -r '.attempt' "$state_file")
    settle_state_requested=$(jq -r '.requested_at // empty' "$state_file")
    valid_repo "$state_repo" || die "state has an invalid repository"
    valid_uint "$state_pr" || die "state has an invalid PR number"
    valid_sha "$state_head" || die "state has an invalid head"
    valid_time "$settle_state_requested" ||
        die "state has an invalid request time"
    # Review round 4, finding `review-r4-codex-verification-6` (confirmed P2):
    # this used to say `state_reserved` was "deliberately left unset, which
    # gives `run_gh` its flat per-call budget" — and it is unset, but
    # `window_anchor` is `${state_requested:-${state_reserved:-}}` and
    # `state_requested` is read five lines up, so the anchor never reached the
    # fallback the comment relied on. Settlement lands long after the window
    # closes, so every read here ran on the one-second clamp: the comment
    # described the intended behaviour and the code did the opposite.
    #
    # The budget is now flat because BOTH anchors are cleared for these reads,
    # explicitly rather than by omission. Settlement is a human act that lands
    # after the cycle reported findings, and a one-second budget on a
    # `gh api` call makes it fail for reasons that have nothing to do with the
    # disposition being recorded. The validated value is kept under its own
    # name for the checks below.
    # Read under its own name and never assigned to the anchor globals, so
    # neither `state_requested` nor `state_reserved` is set in this scope and
    # `window_anchor` stays empty. Cleared explicitly as well, because relying
    # on a global being unset is exactly how the previous comment came to
    # describe behaviour the code did not have.
    state_requested=
    state_reserved=

    case "$surface" in
    comment)
        target=$(run_gh api "repos/$state_repo/issues/comments/$target_id") ||
            die "cannot fetch conversation comment $target_id"
        printf '%s' "$target" | jq -e \
            --argjson id "$actor_id" \
            --argjson target "$target_id" \
            --arg suffix "/issues/$state_pr" '
              (.id == $target) and (.user.id? == $id) and
              ((.issue_url // "") | endswith($suffix))
            ' >/dev/null ||
            die "comment $target_id is not a Codex comment on this PR"
        # Same discipline `check` applies to a top-level result: the comment
        # must name a commit prefix that GitHub resolves to this head. A
        # disposition recorded against some other head answers nothing.
        # THE REJECTION FORM's other half (challenge round 3, findings
        # `challenge-r3-codex-adversarial-2`/`-3`; the summary-table binding
        # this replaces is carried in #1117).
        #
        # A comment binds itself to a head with a `Reviewed commit` line, and
        # when it carries one that binding is verified against GitHub exactly
        # as before — a disposition recorded against another head answers
        # nothing. What changed is the case with NO such line: `check` now
        # blocks on a badged comment it cannot bind, so `settle` has to be able
        # to answer it, or the block would be another stuck head. It can,
        # because the head does not need to come from the body at all: THIS
        # STATE already pins the repo, the PR and the head, and the caller is
        # naming one comment id on that reserved cycle.
        settle_prefix=$(printf '%s' "$target" | jq -r '
              (((.body // "") | [match(
                "Reviewed commit[^0-9a-fA-F]+([0-9a-fA-F]{7,40})";
                "i"
              ).captures[0].string] | first) // "")
            ')
        if [ -z "$settle_prefix" ]; then
            # Unbound: settled by comment id against this cycle's own head.
            # The actor, the PR and the `verdict_class == "findings"` domain
            # above have all already been checked, so nothing here is taken on
            # trust from the body.
            settle_resolved=$state_head
        else
            grep -Eq '^[0-9a-fA-F]{7,40}$' <<<"$settle_prefix" ||
                die "comment $target_id names a malformed reviewed commit"
            settle_prefix_lower=$(printf '%s' "$settle_prefix" |
                tr '[:upper:]' '[:lower:]')
            settle_head_lower=$(printf '%s' "$state_head" |
                tr '[:upper:]' '[:lower:]')
            case "$settle_head_lower" in
            "$settle_prefix_lower"*) ;;
            *) die "comment $target_id reviews a commit that is not this head" ;;
            esac
            settle_resolved_payload=$(run_gh api \
                "repos/$state_repo/commits/$settle_prefix") ||
                die "cannot resolve the reviewed commit prefix through GitHub"
            settle_resolved=$(printf '%s' "$settle_resolved_payload" |
                jq -er '.sha') ||
                die "GitHub returned malformed commit-prefix data"
            valid_sha "$settle_resolved" ||
                die "GitHub returned an invalid resolved commit"
            [ "$settle_resolved" = "$state_head" ] ||
                die "comment $target_id reviews a commit that is not this head"
        fi
        ;;
    review)
        target=$(run_gh api \
            "repos/$state_repo/pulls/$state_pr/reviews/$target_id") ||
            die "cannot fetch review $target_id"
        printf '%s' "$target" | jq -e \
            --argjson id "$actor_id" \
            --argjson target "$target_id" \
            --arg head "$state_head" '
              (.id == $target) and (.user.id? == $id) and (.commit_id? == $head)
            ' >/dev/null ||
            die "review $target_id is not a current-head Codex review"
        ;;
    esac

    # Review round 3, finding `review-r3-codex-verification-3` (confirmed P2):
    # this read was `.created_at` alone while the blocking scan stamps a
    # comment `(.updated_at // .created_at)`, so a payload the scan admitted
    # could die here on `valid_time` and leave the head blocked with no
    # disposition available — the stuck-cycle class, from the two sites
    # reading different fields for the same fact. Same pair, same order, so
    # whatever `check` blocks on, `settle` can time.
    case "$surface" in
    comment) target_result_time=$(printf '%s' "$target" |
        jq -r '(.updated_at // .created_at) // ""') ;;
    review) target_result_time=$(printf '%s' "$target" | jq -r '.submitted_at // ""') ;;
    esac
    valid_time "$target_result_time" ||
        die "target $target_id has no usable result timestamp"
    # Challenge round 2, findings `challenge-r2-codex-adversarial-1` and `-3`
    # (confirmed P1, disposition RESTRUCTURE): settle's domain is WHAT `check`
    # BLOCKS ON, not "what carries a badge".
    #
    # The badge-only rule was the second half of round 1's mistake. A bot
    # comment that `check` classifies `findings` but that carries no badge —
    # a self-report whose wording the `informational` test does not recognize,
    # say — exits 10 with no way to be answered: `settle` refused it for
    # having no badge, and there is no thread to reply in. The head was then
    # un-reviewable through this helper, which is strictly worse than the
    # "false block, recoverable by a human" the round-1 comment promised.
    #
    # Tying the domain to `verdict_class == "findings"` makes every blocking
    # shape answerable, which is what lets the classifier above fail CLOSED
    # safely: a body wrongly read as a finding now costs one recorded
    # disposition instead of stranding the commit. It still keeps settlement
    # off everything `check` does NOT block on — a clean verdict, a carrier
    # body, an unrecognized one, an informational self-report — because none
    # of those reaches `findings`.
    printf '%s' "$target" |
        jq -e "$codex_verdict_defs"' verdict_class == "findings"' >/dev/null ||
        die "target $target_id is not a finding this checker blocks on, so there is nothing to settle"

    # A disposition settles the TARGET, and a target can hold more than one
    # finding: Codex sometimes states several in one body. Since the entry is
    # keyed by object ID, settling any one of them would otherwise mark the
    # whole body answered and let the rest reach a clean verdict unaddressed —
    # and re-settling the same ID replaces the entry rather than adding to it,
    # so there is no way to represent the others.
    #
    # The fingerprint already binds the disposition to the exact body text, so
    # what is missing is not integrity but INTENT: nothing made the operator
    # say they had read all of it. `--covers N` is that statement, required
    # only where it is ambiguous. It is not a claim this command can verify —
    # no mechanism can judge whether an adjudication is any good — but it
    # cannot be satisfied by accident, which is the whole difference between
    # settling a body and settling the one finding you happened to notice.
    # Count RENDERED badges, not severity tokens. Codex writes a finding as
    # `![P2 Badge](https://img.shields.io/badge/P2-yellow…)`, which carries the
    # severity twice — alt text and URL — so a token scan reports two findings
    # for one and demands `--covers 2` for the ordinary single-finding case,
    # breaking the documented invocation. Matching the alt-text form counts
    # each badge once. A body that states findings as plain prose renders no
    # badge at all, so that shape falls back to the token scan, which is
    # correct for it.
    #
    # Since round 2 widened the domain above from "carries a badge" to "is
    # what `check` blocks on", a target can legitimately count ZERO: an
    # unbadged body that classifies `findings`. That needs no `--covers` —
    # there are no separately-badged findings to under-answer — and the
    # `> 1` guard below already says so without a special case.
    badge_count=$(printf '%s' "$target" |
        jq -r '((.body // "") | ascii_downcase) as $body |
               ([$body | scan("!\\[p[0-9]+ badge\\]")] | length) as $rendered |
               if $rendered > 0 then $rendered
               else ([$body | scan("\\bp[0-9]+\\b")] | length) end') ||
        die "cannot count the findings in target $target_id"
    if [ "$badge_count" -gt 1 ]; then
        [ -n "$covers" ] ||
            die "target $target_id carries $badge_count findings; pass --covers $badge_count to state that this disposition answers all of them"
        valid_uint "$covers" || die "--covers must be a positive integer"
        [ "$covers" -eq "$badge_count" ] ||
            die "--covers $covers does not match the $badge_count findings in target $target_id"
    fi

    settle_body=$(printf '%s' "$target" | jq -r '(.body // "") | @json')
    settle_edited=$(printf '%s' "$target" |
        jq -r '.updated_at // .submitted_at // ""')
    settle_fingerprint=$(content_fingerprint "$settle_body" "$settle_edited")

    # Re-settling the same target REPLACES its entry rather than appending: the
    # ordinary reason to settle twice is that Codex edited the finding and the
    # first disposition no longer applies to the text on the PR.
    payload=$(jq \
        --arg surface "$surface" \
        --argjson id "$target_id" \
        --arg disposition "$disposition" \
        --arg note "$note" \
        --arg fingerprint "$settle_fingerprint" \
        --arg settled_at "$settled_at" '
          .version = 2 |
          # Keyed by (surface, id, FINGERPRINT). Re-settling the same text
          # replaces its entry — a retry after a lost result must not leave
          # two contradictory current decisions, nor grow the list on every
          # attempt. Re-settling text Codex has since EDITED appends, because
          # the old entry has a different fingerprint: it goes inert (`check`
          # honours only the entry matching the body as it stands) while
          # surviving as the record of what was decided about the earlier
          # text, which is what SKILL.md promises is kept.
          .settled = (
            ((.settled // []) |
              map(select((.surface != $surface) or (.id != $id) or
                         (.content_fingerprint != $fingerprint)))) +
            [{
              surface:$surface,id:$id,disposition:$disposition,note:$note,
              content_fingerprint:$fingerprint,
              settled_at:$settled_at
            }]
          )
        ' "$state_file")
    checker_write_state "$state_file" "$payload"
    release_state_lock
    printf '%s\n' "$payload"
    ;;

*) usage ;;
esac
