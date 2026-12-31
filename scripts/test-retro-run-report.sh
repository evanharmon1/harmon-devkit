#!/usr/bin/env bash
# test-retro-run-report.sh — behavioural tests for the /retro skill's
# run-evidence projection (ai/skills/universal/retro/assets/retro-run-report.mjs,
# issue #664).
#
# Fully hermetic and offline. Two stubs stand in for the world:
#   * `gh` — a PATH shim answering `pr view`, the paginated issue/PR comments
#     endpoint, and `api user` from canned JSON, logging every argv it was
#     called with so a test can assert what the asset asked for as well as
#     what it did with the answer.
#   * the harvester — a stub standing in for ai/skills/universal/retro/assets/dev-flow-stats.mjs (#663)
#     so the unit cases stay hermetic and can drive its 0/1/3 exits at will.
#     Section 5 runs the REAL script, now that #751 has merged, so neither the
#     stub's fidelity nor the resolution path is taken on trust.
#     The stub's trajectory takes its RUN-RECORD
#     half verbatim from ai/schemas/fixtures/run.schema/valid/*.json, so the
#     fixture corpus stays the single description of a run's shape; the
#     HARVEST half (rounds[], findings_by_class_and_provenance, orphan/forged
#     comments) is literal here because those fields are computed from posted
#     evidence payloads, not from the run record.
#
# The PR number is 634 throughout because that is the PR
# run.schema/valid/further-along.json's own record names — the asset refuses a
# trajectory bound to a different PR, so letting the fixture supply both sides
# keeps that check honest rather than papering over it.
#
# Two cases at the end are seam guards for contracts this asset consumes but
# does not own: the real harvester's CLI flags (skipped while #663 is
# unmerged) and the renderer's own golden policy-disclosure grammar.
# Run via `task test:retro-run-report`.
set -euo pipefail
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX
cd "$(git rev-parse --show-toplevel)"

REPORT="$PWD/ai/skills/universal/retro/assets/retro-run-report.mjs"
FIXTURES="$PWD/ai/schemas/fixtures/run.schema/valid"
REAL_STATS="$PWD/ai/skills/universal/retro/assets/dev-flow-stats.mjs"
LOCAL_PLATFORM="$(node -p 'process.platform')"
PR=634
ISSUE=664
# The default trusted actor: the gh stub reports it as the authenticated user
# and set_comments authors comments as it, so the ordinary case is a trusted
# marker. A test that wants an untrusted one overrides COMMENT_ACTOR.
ACTOR=37220977

pass=0
fail=0
skip=0
# All three return 0 UNCONDITIONALLY. Every assertion here is spelled
# `cond && ok "..." || bad "..."`, so the reporter's own exit status is part
# of that branch: if `echo` ever fails — a transient write error on the
# grouped-output pipe `task` runs these under — a passing assertion silently
# becomes a reported failure. Seen exactly once in a `task verify` run whose
# other two assertions over the same output passed, which is what makes the
# diagnosis certain rather than speculative. The counters must not lie about
# the code under test because of a pipe.
ok() {
    pass=$((pass + 1))
    echo "  ✓ $*" || true
    return 0
}
bad() {
    fail=$((fail + 1))
    echo "  ✗ $*" >&2 || true
    return 0
}
skipped() {
    skip=$((skip + 1))
    echo "  ↷ $*" || true
    return 0
}

TMPROOT="$(mktemp -d)"
trap 'rm -rf "$TMPROOT"' EXIT

source_root="$PWD"
# Execute tools from a current, isolated Git root, independent of the outer branch.
tool_root="${TMPROOT}/tool-root"
mkdir -p "$tool_root"
cp -R "${source_root}/ai" "$tool_root/ai"
cp "${source_root}/.devflow.toml" "${source_root}/agent-registry.json" "$tool_root/"
git init -q -b main "$tool_root"
git -C "$tool_root" add ai .devflow.toml agent-registry.json
git -C "$tool_root" -c user.name=test -c user.email=test@example.test commit -qm 'controlled executing tools'
git -C "$tool_root" update-ref refs/remotes/origin/main HEAD
git -C "$tool_root" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
REPORT="$tool_root/ai/skills/universal/retro/assets/retro-run-report.mjs"
REAL_STATS="$tool_root/ai/skills/universal/retro/assets/dev-flow-stats.mjs"
cd "$tool_root"

# ---------------------------------------------------------------------------
# Stubs and fixture plumbing
# ---------------------------------------------------------------------------

# write_file PATH CONTENT — every multi-word body below travels through a file
# rather than an argv word list, so a marker's own spaces cannot be resplit.
write_file() {
    printf '%s' "$2" >"$1"
}

# marker_file PATH KIND RUN_ID STAGE DEST ROUND — one evidence comment in the
# grammar ai/schemas/README.md "Evidence marker and digest grammar" fixes:
# the marker line first, then the fenced payload.
marker_file() {
    printf '<!-- devflow:%s v2 run_id=%s stage=%s dest=%s round=%s seq=1 -->\n```json\n{}\n```\n' \
        "$2" "$3" "$4" "$5" "$6" >"$1"
}

evidence_marker_file() {
    local json_round="$5"
    [ "$json_round" = - ] && json_round=null
    printf '<!-- dev-flow-v2-evidence: {"run_id":"%s","stage":"%s","round":%s,"sequence":1,"destination":"%s"} -->\n## %s round %s\n' \
        "$2" "$3" "$json_round" "$4" "$3" "$5" >"$1"
}

# make_gh DIR — a `gh` shim in DIR/bin, reading canned answers from
# $GH_PR_JSON / $GH_COMMENTS_DIR and its actor id from $GH_USER_ID, appending
# each invocation to $GH_LOG.
make_gh() {
    mkdir -p "$1/bin"
    cat >"$1/bin/gh" <<'GH_STUB'
#!/usr/bin/env bash
set -euo pipefail
issue_failure_status() {
    if [ "${GH_FAIL_ISSUE:-}" = "$1" ]; then
        printf '%s\n' "${GH_FAIL_ISSUE_STATUS:-404}"
    elif [ "${GH_FAIL_ISSUE_2:-}" = "$1" ]; then
        printf '%s\n' "${GH_FAIL_ISSUE_STATUS_2:-404}"
    else
        return 1
    fi
}
printf '%s\n' "$*" >>"${GH_LOG:-/dev/null}"
case "${1:-}" in
pr)
    cat "$GH_PR_JSON"
    ;;
api)
    has_slurp=0
    has_jq_or_template=0
    for a in "$@"; do
        case "$a" in
        --slurp) has_slurp=1 ;;
        --jq | -q | --jq=* | -q=* | --template | -t | --template=* | -t=*) has_jq_or_template=1 ;;
        esac
    done
    if [ "$has_slurp" -eq 1 ] && [ "$has_jq_or_template" -eq 1 ]; then
        echo 'cannot use `--slurp` with `--jq` or `--template`' >&2
        exit 1
    fi
    case "$*" in
    */contents/agent-registry.json?ref=*)
        if [ "${GH_FAIL_REGISTRY:-0}" = 1 ] || [ ! -f "${GH_REGISTRY_JSON:-/nonexistent}" ]; then
            echo 'gh stub: HTTP 404 reading remote registry' >&2
            exit 1
        fi
        node -e '
          const fs = require("node:fs")
          console.log(JSON.stringify({type:"file", encoding:"base64", sha:"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            content:fs.readFileSync(process.argv[1]).toString("base64")}))
        ' "$GH_REGISTRY_JSON"
        ;;
    *repos/o/r)
        printf '{"default_branch":"%s"}\n' "${GH_DEFAULT_BRANCH:-trunk}"
        ;;
    */issues/*/comments*)
        n="$(printf '%s\n' "$*" | sed -n 's|.*/issues/\([0-9]*\)/comments.*|\1|p')"
        if status="$(issue_failure_status "$n")"; then
            if [ "$status" = "timeout" ]; then
                echo "gh stub: request timed out reading issue $n" >&2
            else
                echo "gh stub: HTTP $status reading issue $n" >&2
            fi
            exit 1
        fi
        file="${GH_COMMENTS_DIR:-/nonexistent}/$n.json"
        if [ -f "$file" ]; then cat "$file"; else echo '[[]]'; fi
        ;;
    */issues/*)
        n="$(printf '%s\n' "$*" | sed -n 's|.*/issues/\([0-9]*\).*$|\1|p')"
        if status="$(issue_failure_status "$n")"; then
            if [ "$status" = "timeout" ]; then
                echo "gh stub: request timed out reading issue $n" >&2
            else
                echo "gh stub: HTTP $status reading issue $n" >&2
            fi
            exit 1
        fi
        if [ "${GH_PULL_REQUEST_ISSUE:-}" = "$n" ]; then
            printf '{"number":%s,"pull_request":{}}\n' "$n"
        else
            printf '{"number":%s}\n' "$n"
        fi
        ;;
    *user*)
        if [ -z "${GH_USER_ID:-}" ]; then
            echo "gh stub: no GH_USER_ID configured" >&2
            exit 1
        fi
        printf '%s\n' "$GH_USER_ID"
        ;;
    *)
        echo "gh stub: unexpected api call $*" >&2
        exit 1
        ;;
    esac
    ;;
*)
    echo "gh stub: unexpected command $*" >&2
    exit 1
    ;;
esac
GH_STUB
    chmod +x "$1/bin/gh"
}

# make_stats PATH EXIT_CODE [PAYLOAD_FILE] — a harvester stub. It logs its
# argv to $STATS_LOG, prints PAYLOAD_FILE (when given) on stdout, and exits
# EXIT_CODE, so a test can drive the 0/1/3 branches the asset maps. Both
# spellings exist because the asset dispatches on the extension: a `.mjs` runs
# under node, anything else executes directly.
make_stats() {
    local target="$1" code="$2" payload="${3:-}"
    if [ "${target##*.}" = "mjs" ]; then
        cat >"$target" <<'STATS_MJS'
#!/usr/bin/env node
import { appendFileSync, readFileSync } from 'node:fs'
if (process.env.STATS_LOG) appendFileSync(process.env.STATS_LOG, process.argv.slice(2).join(' ') + '\n')
const payload = process.env.STUB_PAYLOAD
if (payload) process.stdout.write(readFileSync(payload, 'utf8'))
else if (process.env.STUB_EXIT === '1') process.stdout.write(JSON.stringify({status: 'run-not-found'}))
else process.stderr.write(`stub harvester: exit ${process.env.STUB_EXIT}\n`)
process.exitCode = Number(process.env.STUB_EXIT)
STATS_MJS
    else
        cat >"$target" <<'STATS_SH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"${STATS_LOG:-/dev/null}"
if [ -n "${STUB_PAYLOAD:-}" ]; then
    cat "$STUB_PAYLOAD"
elif [ "$STUB_EXIT" -eq 1 ]; then
    printf '%s\n' '{"status":"run-not-found"}'
else
    echo "stub harvester: exit $STUB_EXIT" >&2
fi
exit "$STUB_EXIT"
STATS_SH
    fi
    chmod +x "$target"
    STUB_EXIT="$code"
    STUB_PAYLOAD="$payload"
    export STUB_EXIT STUB_PAYLOAD
}

# make_trajectory FIXTURE OUT — compose the trajectory the harvester would
# return for FIXTURE: run-record fields read from the fixture, harvest fields
# supplied by $ROUNDS_JSON / $CLASSES_JSON / $ORPHANS_JSON / $FORGED_JSON /
# $TAMPERED_JSON / $SLOT_FAILURES_JSON / $ISSUE_NUMBER.
make_trajectory() {
    # One-shot overrides. A `VAR=x helper` prefix on a shell FUNCTION persists
    # in bash (unlike on an external command), so without this each override
    # would silently configure every later call too — and a case could then
    # pass for a reason its own setup never established. Captured, then
    # cleared, so the prefix means what it looks like it means.
    local issue="${ISSUE_NUMBER:-0}" rounds="${ROUNDS_JSON:-[]}" classes="${CLASSES_JSON:-{\}}"
    local orphans="${ORPHANS_JSON:-[]}" forged="${FORGED_JSON:-[]}" tampered="${TAMPERED_JSON:-[]}" slot_failures="${SLOT_FAILURES_JSON:-[]}"
    local future_adjudications="${FUTURE_ADJUDICATIONS_JSON:-[]}"
    local run_id="${RUN_ID_OVERRIDE:-}"
    unset ISSUE_NUMBER ROUNDS_JSON CLASSES_JSON ORPHANS_JSON FORGED_JSON TAMPERED_JSON SLOT_FAILURES_JSON FUTURE_ADJUDICATIONS_JSON RUN_ID_OVERRIDE
    ISSUE_NUMBER="$issue" ROUNDS_JSON="$rounds" CLASSES_JSON="$classes" RUN_ID_OVERRIDE="$run_id" \
        ORPHANS_JSON="$orphans" FORGED_JSON="$forged" TAMPERED_JSON="$tampered" SLOT_FAILURES_JSON="$slot_failures" \
        FUTURE_ADJUDICATIONS_JSON="$future_adjudications" node -e '
      const fs = require("node:fs")
      const [fixture, out] = process.argv.slice(1)
      const run = JSON.parse(fs.readFileSync(fixture, "utf8"))
      const trajectory = {
        run_id: process.env.RUN_ID_OVERRIDE || run.run_id,
        issue: Number(process.env.ISSUE_NUMBER || 0),
        initiated_by: run.initiated_by,
        started_at: run.started_at,
        outcome: run.outcome,
        pr: run.pr,
        promotion: run.promotion,
        stage_transitions: run.stage_transitions,
        interventions: run.interventions,
        settlements: run.settlements,
        rounds: JSON.parse(process.env.ROUNDS_JSON || "[]"),
        slot_failures: JSON.parse(process.env.SLOT_FAILURES_JSON || "[]"),
        future_adjudication_files: JSON.parse(process.env.FUTURE_ADJUDICATIONS_JSON || "[]"),
        findings_by_class_and_provenance: JSON.parse(process.env.CLASSES_JSON || "{}"),
        orphan_comments: JSON.parse(process.env.ORPHANS_JSON || "[]"),
        forged_comments: JSON.parse(process.env.FORGED_JSON || "[]"),
        tampered_comments: JSON.parse(process.env.TAMPERED_JSON || "[]")
      }
      fs.writeFileSync(out, JSON.stringify(trajectory, null, 2))
    ' "$1" "$2"
}

POLICY_SECTION='<!-- dev-flow:begin:policy-disclosure -->
rigor: `standard` (`default_rigor`) → challenge ≤3, review ≤3, integration 4, remediation 4, min_rounds 1

- cap-below-default: challenge lowered to 2 by the rigor:light label
<!-- dev-flow:end:policy-disclosure -->'

# make_pr_json OUT BODY_FILE — a `gh pr view --json` answer. $PR_NUMBER (default
# $PR) is the PR it describes and $CLOSING supplies closingIssuesReferences.
# Comments do NOT come from here: the asset reads them through the paginated
# REST endpoint (see set_comments).
make_pr_json() {
    # One-shot overrides — see make_trajectory.
    local number="${PR_NUMBER:-$PR}" closing="${CLOSING:-[]}"
    unset PR_NUMBER CLOSING
    PR_NUMBER="$number" CLOSING="$closing" node -e '
      const fs = require("node:fs")
      const [out, bodyFile] = process.argv.slice(1)
      fs.writeFileSync(out, JSON.stringify({
        number: Number(process.env.PR_NUMBER),
        url: `https://github.com/o/r/pull/${process.env.PR_NUMBER}`,
        title: "feat(x): y",
        state: "OPEN",
        isDraft: true,
        body: fs.readFileSync(bodyFile, "utf8"),
        closingIssuesReferences: JSON.parse(process.env.CLOSING)
      }, null, 2))
    ' "$1" "$2"
}

# set_comments DIR NUMBER COMMENT_FILE... — the answer the gh stub serves for
# `repos/o/r/issues/NUMBER/comments`. Written as an array of PAGES, which is
# what `gh api --paginate --slurp` returns; $PAGE_PER_COMMENT=1 puts each
# comment on its own page so a test can prove the pages are flattened, and
# $COMMENT_ACTOR overrides the author id so a test can post an untrusted one.
set_comments() {
    local dir="$1" number="$2"
    # One-shot overrides — see make_trajectory.
    local actor="${COMMENT_ACTOR:-$ACTOR}" created="${COMMENT_CREATED_AT:-2026-08-20T09:00:00Z}"
    local perpage="${PAGE_PER_COMMENT:-0}"
    unset COMMENT_ACTOR COMMENT_CREATED_AT PAGE_PER_COMMENT
    shift 2
    mkdir -p "$dir"
    COMMENT_ACTOR="$actor" COMMENT_CREATED_AT="$created" PAGE_PER_COMMENT="$perpage" node -e '
      const fs = require("node:fs")
      const [out, ...files] = process.argv.slice(1)
      const created = (process.env.COMMENT_CREATED_AT || "2026-08-20T09:00:00Z").split(",")
      const comments = files.map((file, i) => ({
        id: 1000 + i,
        user: { login: "evanharmon1", id: Number(process.env.COMMENT_ACTOR) },
        created_at: created[i] || created[created.length - 1],
        body: fs.readFileSync(file, "utf8")
      }))
      const pages = process.env.PAGE_PER_COMMENT === "1" ? comments.map((c) => [c]) : [comments]
      fs.writeFileSync(out, JSON.stringify(pages))
    ' "$dir/$number.json" "$@"
}

# run_report ENVDIR [args...] — run the asset with the stub PATH in place,
# capturing stdout/stderr/exit code into OUT/ERR/RC.
run_report() {
    local dir="$1" arg has_trust=0
    shift
    # Legacy cases supply explicit IDs independently of the checkout registry.
    # Registry cases below invoke the asset without this convenience wrapper.
    for arg in "$@"; do
        case "$arg" in
        --trusted-actor-id | --trusted-actors-file) has_trust=1 ;;
        esac
    done
    [ "$has_trust" -eq 1 ] || set -- "$@" --trusted-actor-id "$ACTOR"
    RC=0
    OUT="$(PATH="$dir/bin:$PATH" node "$REPORT" "$@" 2>"$dir/stderr")" || RC=$?
    ERR="$(cat "$dir/stderr")"
}

contains() {
    grep -qF -- "$2" <<<"$1"
}

# scaffold DIR FIXTURE BODY — the common setup: gh stub, harvester stub with a
# trajectory built from FIXTURE, a PR whose body is BODY, and one trusted
# evidence marker on the PR naming that fixture's run.
scaffold() {
    local d="$1" fixture="$2" body="$3" run_id
    mkdir -p "$d"
    make_gh "$d"
    ISSUE_NUMBER="$ISSUE" make_trajectory "$FIXTURES/$fixture.json" "$d/trajectory.json"
    make_stats "$d/stats.mjs" 0 "$d/trajectory.json"
    write_file "$d/body" "$body"
    run_id="$(node -pe 'JSON.parse(require("node:fs").readFileSync(process.argv[1],"utf8")).run_id' "$d/trajectory.json")"
    marker_file "$d/c1" evidence "$run_id" challenge pr -
    make_pr_json "$d/pr.json" "$d/body"
    set_comments "$d/comments" "$PR" "$d/c1"
}

# Original lane failure and recovery are both visible in the verified report.
d="$TMPROOT/takeover-report"
scaffold "$d" further-along 'Refs #664'
node - "$d/trajectory.json" <<'NODE'
const fs=require('node:fs'), file=process.argv[2], t=JSON.parse(fs.readFileSync(file))
t.outcome='escalated'; t.promotion=null
const start={kind:'takeover',actor:'orchestrator-bob',slate:'recovery',session:'bob',reason:'tooling blocker',at:'2026-10-01T00:01:00Z'}
t.takeover_history=[start,{...start,kind:'promotion',at:'2026-10-01T00:02:00Z',head:'a'.repeat(40),gate_fingerprint:'fp'}]
t.recovered_promotion=t.takeover_history[1]
fs.writeFileSync(file,JSON.stringify(t))
NODE
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 0 ] && contains "$OUT" 'Outcome: `escalated`' && contains "$OUT" 'promoted by orchestrator orchestrator-bob' && contains "$OUT" 'tooling blocker' && contains "$OUT" 'recovery is not unattended success' &&
    ok 'takeover promotion renders beside original lane failure' || bad "takeover report: $RC $OUT $ERR"

# Local records retain takeover events after the historical cutoff.
node - "$d/trajectory.json" <<'NODE'
const fs=require('node:fs'), file=process.argv[2], t=JSON.parse(fs.readFileSync(file))
t.local_record_current_state=true
fs.writeFileSync(file,JSON.stringify(t))
NODE
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs" --as-of 2026-08-25T00:00:00Z
[ "$RC" -eq 0 ] && contains "$OUT" 'As-of cutoff: 2026-08-25T00:00:00Z' &&
    contains "$OUT" 'the local run record is current-state, not reconstructed at this cutoff' &&
    contains "$OUT" 'promoted by orchestrator orchestrator-bob' &&
    ! contains "$OUT" 'Reconstructed as of:' &&
    ok 'local takeover after cutoff is disclosed as current-state' || bad "local takeover cutoff: $RC $OUT $ERR"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 0 ] && ! contains "$OUT" 'As-of cutoff:' &&
    ! contains "$OUT" 'Reconstructed as of:' &&
    ok 'local record without cutoff claims no reconstruction' || bad "local takeover without cutoff: $RC $OUT $ERR"

# vendored_report DIR — a copy of retro-run-report.mjs in a synthetic skill
# package, so the harvester it discovers is one this test controls.
# harmon-devkit#974 made the harvester a SIBLING ASSET of the report generator
# rather than a repository-root `scripts/` file, which is what lets a consumer
# that vendored the retro skill find it at all — so the discovery cases below
# have to vary what sits beside the generator, not what sits in the checkout.
# Prints the copy's path.
vendored_report() {
    local dir="$1"
    mkdir -p "$dir/skills/retro/assets"
    cp "$REPORT" "$dir/skills/retro/assets/retro-run-report.mjs"
    printf '%s\n' "$dir/skills/retro/assets/retro-run-report.mjs"
}

# ---------------------------------------------------------------------------
# 1. Is there evidence, and can this checkout read it?
# ---------------------------------------------------------------------------

echo "==> a checkout with no harvester but a discoverable run exits 12, not 10"
d="$TMPROOT/nostats-with-run"
scaffold "$d" further-along "body"
rm "$d/stats.mjs"
# No harvester BESIDE the generator — the copy's assets/ holds the generator
# alone, which is the incompletely-vendored package exit 12 is about.
nostats_report="$(vendored_report "$d/pkg")"
git init -q -b main "$d/repo"
RC=0
OUT="$(cd "$d/repo" && PATH="$d/bin:$PATH" GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    GH_USER_ID="$ACTOR" node "$nostats_report" --repo o/r --pr "$PR" --trusted-actor-id "$ACTOR" 2>"$d/stderr")" || RC=$?
ERR="$(cat "$d/stderr")"
[ "$RC" -eq 12 ] && contains "$ERR" "no-stats-script" &&
    ok "exit 12 naming no-stats-script" || bad "expected exit 12 / no-stats-script, got $RC: $ERR"
nostats_out="$OUT" nostats_err="$ERR" nostats_rc="$RC"
RC=0
OUT="$(cd "$d/repo" && PATH="$d/bin:$PATH" GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    GH_USER_ID="$ACTOR" node "$nostats_report" --repo o/r --pr "$PR" --trusted-actor-id "$ACTOR" --local-unverified 2>"$d/stderr")" || RC=$?
ERR="$(cat "$d/stderr")"
[ "$RC" -eq 12 ] && [ "$RC" -eq "$nostats_rc" ] && [ "$OUT" = "$nostats_out" ] && [ "$ERR" = "$nostats_err" ] &&
    ok "missing harvester exit 12 is byte-identical with the local flag" || bad "local flag changed missing harvester: $RC $ERR"
contains "$ERR" "run-6001-further-along" &&
    ok "the message names the run that was found but cannot be read" ||
    bad "exit 12 did not name the discovered run"
contains "$ERR" "do NOT report the session as having no run record" &&
    ok "the message forbids reporting the run record absent" ||
    bad "exit 12 does not distinguish itself from an absent run record"
[ -z "$OUT" ] && ok "no report is rendered" || bad "exit 12 rendered a report"

echo "==> a checkout with no harvester and no marker exits 10"
d="$TMPROOT/nostats-no-run"
mkdir -p "$d"
make_gh "$d"
write_file "$d/body" "body"
make_pr_json "$d/pr.json" "$d/body"
norun_report="$(vendored_report "$d/pkg")"
git init -q -b main "$d/repo"
RC=0
OUT="$(cd "$d/repo" && PATH="$d/bin:$PATH" GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    GH_USER_ID="$ACTOR" node "$norun_report" --repo o/r --pr "$PR" --trusted-actor-id "$ACTOR" 2>"$d/stderr")" || RC=$?
ERR="$(cat "$d/stderr")"
[ "$RC" -eq 10 ] && contains "$ERR" "no-run-record" &&
    ok "exit 10 naming no-run-record" || bad "expected exit 10 / no-run-record, got $RC: $ERR"

echo "==> a harvester discovered as a sibling dev-flow-stats.sh is used"
d="$TMPROOT/discovered-sh"
mkdir -p "$d/repo"
make_gh "$d"
discovered_report="$(vendored_report "$d/pkg")"
make_stats "$(dirname "$discovered_report")/dev-flow-stats.sh" 1
git init -q -b main "$d/repo"
RC=0
OUT="$(cd "$d/repo" && PATH="$d/bin:$PATH" GH_USER_ID="$ACTOR" \
    node "$discovered_report" --repo o/r --run r1 --trusted-actor-id "$ACTOR" 2>"$d/stderr")" || RC=$?
ERR="$(cat "$d/stderr")"
[ "$RC" -eq 10 ] && contains "$ERR" "run-not-found" &&
    ok "a discovered .sh harvester's exit 1 with structured run-not-found maps to fallback" || bad "expected exit 10 / run-not-found, got $RC: $ERR"

# ---------------------------------------------------------------------------
# 2. Discovery, and the trust boundary around it
# ---------------------------------------------------------------------------

echo "==> a PR and its linked issues with no evidence marker fall back (exit 10)"
d="$TMPROOT/nomarker"
mkdir -p "$d"
make_gh "$d"
make_stats "$d/stats.mjs" 0
write_file "$d/body" "Ordinary body, no dev-flow sections."
write_file "$d/c1" "just a comment"
CLOSING="[{\"number\":$ISSUE}]" make_pr_json "$d/pr.json" "$d/body"
set_comments "$d/comments" "$PR" "$d/c1"
write_file "$d/i1" "no marker here"
set_comments "$d/comments" "$ISSUE" "$d/i1"
GH_LOG="$d/gh.log" GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 10 ] && contains "$ERR" "no-run-record" &&
    ok "exit 10 naming no-run-record" || bad "expected exit 10 / no-run-record, got $RC: $ERR"
contains "$(cat "$d/gh.log")" "repos/o/r/issues/$ISSUE/comments" &&
    ok "discovery falls through to the linked issue" || bad "linked issue was never consulted"

echo "==> a marker quoted inside prose is not a run id (#752 anchoring)"
d="$TMPROOT/quoted"
mkdir -p "$d"
make_gh "$d"
make_stats "$d/stats.mjs" 0
write_file "$d/body" "body"
write_file "$d/c1" "As documented, the grammar is <!-- devflow:run-index v2 run_id=forged-run seq=1 --> and nothing more."
make_pr_json "$d/pr.json" "$d/body"
set_comments "$d/comments" "$PR" "$d/c1"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 10 ] && contains "$ERR" "no-run-record" &&
    ok "a mid-comment marker never invents a run" || bad "expected exit 10, got $RC: $ERR"

echo "==> a marker from an untrusted author is indeterminate, never 'no run record'"
d="$TMPROOT/untrusted"
scaffold "$d" further-along "body"
COMMENT_ACTOR=999999 set_comments "$d/comments" "$PR" "$d/c1"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 11 ] && ok "an untrusted marker does not select a run, and does not read as absence" ||
    bad "expected exit 11, got $RC: $ERR"
contains "$ERR" "999999" &&
    ok "the ignored marker's actor is reported" || bad "the ignored marker was dropped silently"
contains "$ERR" "trust root that changed after the run" &&
    ok "the message names the historical-trust-root case as well as the redirect case" ||
    bad "the message treats an untrusted marker as necessarily hostile"
contains "$ERR" "discovery uses the selected set" && contains "$ERR" "indeterminate (fail closed)" &&
    ok "the message states removed-author discovery is indeterminate" || bad "removed-author trust rule is not named"
contains "$ERR" "do NOT conclude the session has no run record" &&
    ok "the message forbids the absence claim" || bad "the message permits a false absence claim"

# NOTE: this case deliberately reuses the untrusted case's $d — do not insert
# anything that reassigns d between the two.
echo "==> naming that author as trusted makes the same marker usable"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs" --trusted-actor-id 999999
[ "$RC" -eq 0 ] && contains "$OUT" 'run `run-6001-further-along`' &&
    ok "the marker is followed once its author is trusted" || bad "expected exit 0, got $RC: $ERR"

echo "==> only a PR with NO marker at all is no-run-record"
d="$TMPROOT/trulyempty"
scaffold "$d" further-along "body"
write_file "$d/plain" "no marker here at all"
set_comments "$d/comments" "$PR" "$d/plain"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 10 ] && contains "$ERR" "evidence marker at all" &&
    ok "exit 10 is reserved for a genuinely empty search" || bad "expected exit 10, got $RC: $ERR"

echo "==> an untrusted second marker cannot force the ambiguity exit"
d="$TMPROOT/untrusted-second"
scaffold "$d" further-along "body"
marker_file "$d/c2" evidence run-someone-elses challenge pr -
TRUSTED="$ACTOR" node -e '
  const fs = require("node:fs")
  const [out, trusted, untrusted] = process.argv.slice(1)
  fs.writeFileSync(out, JSON.stringify([[
    { id: 1, user: { login: "a", id: Number(process.env.TRUSTED) }, body: fs.readFileSync(trusted, "utf8") },
    { id: 2, user: { login: "b", id: 424243 }, body: fs.readFileSync(untrusted, "utf8") }
  ]]))
' "$d/comments/$PR.json" "$d/c1" "$d/c2"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 0 ] && ok "the trusted marker still resolves" ||
    bad "an untrusted marker denied the evidence path, got $RC: $ERR"
contains "$OUT" "Untrusted evidence markers ignored during discovery: 1" &&
    ok "the report counts the ignored marker" || bad "the report hides the ignored marker"

echo "==> two TRUSTED run ids on one PR are indeterminate (exit 11)"
d="$TMPROOT/ambiguous"
mkdir -p "$d"
make_gh "$d"
make_stats "$d/stats.mjs" 0
write_file "$d/body" "body"
marker_file "$d/c1" evidence run-aaa challenge pr -
marker_file "$d/c2" evidence run-bbb review pr -
make_pr_json "$d/pr.json" "$d/body"
set_comments "$d/comments" "$PR" "$d/c1" "$d/c2"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 11 ] && contains "$ERR" "run-aaa, run-bbb" &&
    ok "exit 11 naming both runs" || bad "expected exit 11 naming both runs, got $RC: $ERR"
[ -z "$OUT" ] && ok "an indeterminate discovery renders nothing" || bad "indeterminate discovery rendered a report"

echo "==> a run id found only on the linked issue is used"
d="$TMPROOT/issueonly"
mkdir -p "$d"
make_gh "$d"
ISSUE_NUMBER="$ISSUE" \
    ROUNDS_JSON='[{"stage":"challenge","round":1,"pass_count":1,"finding_count":0,"has_adjudication":true}]' \
    make_trajectory "$FIXTURES/further-along.json" "$d/trajectory.json"
make_stats "$d/stats.mjs" 0 "$d/trajectory.json"
write_file "$d/body" "body"
write_file "$d/c1" "no marker"
CLOSING="[{\"number\":$ISSUE}]" make_pr_json "$d/pr.json" "$d/body"
set_comments "$d/comments" "$PR" "$d/c1"
marker_file "$d/i1" run-index run-6001-further-along kickoff issue -
set_comments "$d/comments" "$ISSUE" "$d/i1"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 0 ] && contains "$OUT" 'run `run-6001-further-along`' &&
    ok "the issue-side run-index anchors discovery" || bad "expected the issue's run id, got $RC: $ERR"
contains "$OUT" "run id from evidence marker on issue #$ISSUE" &&
    ok "the report states where the run id came from" || bad "provenance of the run id is not reported"

echo "==> a Refs-only PR discovers trusted evidence on the non-closing issue"
d="$TMPROOT/nonclosing-refs"
mkdir -p "$d"
make_gh "$d"
ISSUE_NUMBER="$ISSUE" make_trajectory "$FIXTURES/further-along.json" "$d/trajectory.json"
make_stats "$d/stats.mjs" 0 "$d/trajectory.json"
write_file "$d/body" "- Refs #$ISSUE"
write_file "$d/c1" "no marker"
make_pr_json "$d/pr.json" "$d/body"
set_comments "$d/comments" "$PR" "$d/c1"
marker_file "$d/i1" run-index run-6001-further-along kickoff issue -
set_comments "$d/comments" "$ISSUE" "$d/i1"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 0 ] && contains "$OUT" 'run `run-6001-further-along`' &&
    ok "the non-closing reference selects the trusted issue marker" ||
    bad "expected Refs-only discovery, got $RC: $ERR"
contains "$OUT" "evidence marker on issue #$ISSUE (non-closing reference)" &&
    ok "the source names the non-closing tier" || bad "the source hides the selected discovery tier"

echo "==> an unreadable non-closing hint is disclosed without hiding a valid peer"
d="$TMPROOT/nonclosing-unreadable"
mkdir -p "$d"
make_gh "$d"
ISSUE_NUMBER="$ISSUE" make_trajectory "$FIXTURES/further-along.json" "$d/trajectory.json"
make_stats "$d/stats.mjs" 0 "$d/trajectory.json"
write_file "$d/body" $'Refs #999999\nRefs #664'
write_file "$d/c1" "no marker"
make_pr_json "$d/pr.json" "$d/body"
set_comments "$d/comments" "$PR" "$d/c1"
marker_file "$d/i1" run-index run-6001-further-along kickoff issue -
set_comments "$d/comments" "$ISSUE" "$d/i1"
GH_FAIL_ISSUE=999999 GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 0 ] && contains "$OUT" 'run `run-6001-further-along`' &&
    ok "the readable peer still selects the run" || bad "an unreadable hint denied discovery: $ERR"
contains "$OUT" "issue #999999 (non-closing reference):" &&
    contains "$OUT" "HTTP 404 reading issue 999999" &&
    ok "the report discloses the ignored hint and fetch failure" ||
    bad "the report hid the unreadable hint"

echo "==> a transient non-closing lookup failure is indeterminate"
d="$TMPROOT/nonclosing-transient"
mkdir -p "$d"
make_gh "$d"
make_stats "$d/stats.mjs" 0
write_file "$d/body" "Refs #999998"
write_file "$d/c1" "no marker"
make_pr_json "$d/pr.json" "$d/body"
set_comments "$d/comments" "$PR" "$d/c1"
GH_FAIL_ISSUE=999998 GH_FAIL_ISSUE_STATUS=503 GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 11 ] && contains "$ERR" "indeterminate" && contains "$ERR" "HTTP 503" &&
    ok "the transient failure cannot become absent evidence" ||
    bad "a transient hint failure was ignored, got $RC: $ERR"

echo "==> durable ignored hints remain disclosed before a later transient failure"
d="$TMPROOT/nonclosing-durable-then-transient"
mkdir -p "$d"
make_gh "$d"
make_stats "$d/stats.mjs" 0
write_file "$d/body" $'Refs #999999\nRefs #999998'
write_file "$d/c1" "no marker"
make_pr_json "$d/pr.json" "$d/body"
set_comments "$d/comments" "$PR" "$d/c1"
GH_FAIL_ISSUE=999999 GH_FAIL_ISSUE_STATUS=404 \
    GH_FAIL_ISSUE_2=999998 GH_FAIL_ISSUE_STATUS_2=503 \
    GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 11 ] && contains "$ERR" "indeterminate" && contains "$ERR" "HTTP 503" &&
    contains "$ERR" "ignoring body discovery hint \"issue #999999\"" && contains "$ERR" "HTTP 404" &&
    ok "the indeterminate path preserves the earlier durable-hint disclosure" ||
    bad "the later transient failure dropped an earlier ignored hint, got $RC: $ERR"

echo "==> a same-repository qualified reference is accepted case-insensitively"
d="$TMPROOT/qualified-refs"
mkdir -p "$d"
make_gh "$d"
ISSUE_NUMBER="$ISSUE" make_trajectory "$FIXTURES/further-along.json" "$d/trajectory.json"
make_stats "$d/stats.mjs" 0 "$d/trajectory.json"
write_file "$d/body" "aDdReSsEs O/R#$ISSUE"
write_file "$d/c1" "no marker"
make_pr_json "$d/pr.json" "$d/body"
set_comments "$d/comments" "$PR" "$d/c1"
marker_file "$d/i1" run-index run-6001-further-along kickoff issue -
set_comments "$d/comments" "$ISSUE" "$d/i1"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 0 ] && ok "the qualified same-repository reference is discovered" ||
    bad "expected qualified discovery, got $RC: $ERR"

echo "==> a same-repository full issue URL is accepted"
d="$TMPROOT/full-url-issue"
mkdir -p "$d"
make_gh "$d"
ISSUE_NUMBER="$ISSUE" make_trajectory "$FIXTURES/further-along.json" "$d/trajectory.json"
make_stats "$d/stats.mjs" 0 "$d/trajectory.json"
write_file "$d/body" "Refs https://github.com/O/R/issues/$ISSUE"
write_file "$d/c1" "no marker"
make_pr_json "$d/pr.json" "$d/body"
set_comments "$d/comments" "$PR" "$d/c1"
marker_file "$d/i1" run-index run-6001-further-along kickoff issue -
set_comments "$d/comments" "$ISSUE" "$d/i1"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 0 ] && contains "$OUT" "evidence marker on issue #$ISSUE (non-closing reference)" &&
    ok "the full issue URL discovers same-repository evidence" ||
    bad "expected full-URL issue discovery, got $RC: $ERR"

echo "==> a same-repository full pull URL is disclosed and ignored"
d="$TMPROOT/full-url-pull"
mkdir -p "$d"
make_gh "$d"
make_stats "$d/stats.mjs" 0
write_file "$d/body" "Refs https://github.com/o/r/pull/$ISSUE"
write_file "$d/c1" "no marker"
make_pr_json "$d/pr.json" "$d/body"
set_comments "$d/comments" "$PR" "$d/c1"
GH_LOG="$d/gh.log" GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 10 ] && contains "$ERR" "is a pull request, not an issue" &&
    ok "the full pull URL is disclosed as a PR hint" ||
    bad "full pull URL evidence selected a run, got $RC: $ERR"
contains "$(cat "$d/gh.log")" "repos/o/r/issues/$ISSUE" &&
    bad "the full pull URL caused a network lookup" || ok "the full pull URL caused no network lookup"

echo "==> a foreign-repository full URL is disclosed and never consulted"
d="$TMPROOT/full-url-foreign"
mkdir -p "$d"
make_gh "$d"
make_stats "$d/stats.mjs" 0
write_file "$d/body" "Refs https://github.com/other/project/issues/$ISSUE"
write_file "$d/c1" "no marker"
make_pr_json "$d/pr.json" "$d/body"
set_comments "$d/comments" "$PR" "$d/c1"
GH_LOG="$d/gh.log" GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 10 ] && contains "$ERR" "https://github.com/other/project/issues/$ISSUE" &&
    contains "$ERR" "cross-repository reference does not belong to o/r" &&
    ok "the foreign full URL is disclosed and ignored" ||
    bad "expected foreign full-URL refusal, got $RC: $ERR"
contains "$(cat "$d/gh.log")" "repos/o/r/issues/$ISSUE" &&
    bad "the foreign full URL was queried in the target repository" ||
    ok "the foreign full URL was not queried"

echo "==> a qualified cross-repository reference is never consulted"
d="$TMPROOT/cross-repo-refs"
mkdir -p "$d"
make_gh "$d"
make_stats "$d/stats.mjs" 0
write_file "$d/body" "Refs other/project#$ISSUE"
write_file "$d/c1" "no marker"
make_pr_json "$d/pr.json" "$d/body"
set_comments "$d/comments" "$PR" "$d/c1"
marker_file "$d/i1" run-index run-6001-further-along kickoff issue -
set_comments "$d/comments" "$ISSUE" "$d/i1"
GH_LOG="$d/gh.log" GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 10 ] && ok "the cross-repository reference cannot select a run" ||
    bad "expected cross-repository refusal, got $RC: $ERR"
contains "$(cat "$d/gh.log")" "repos/o/r/issues/$ISSUE/comments" &&
    bad "the cross-repository issue was queried in the target repository" ||
    ok "the cross-repository issue was not queried"
contains "$ERR" "cross-repository reference does not belong to o/r" &&
    ok "the ignored cross-repository hint is disclosed" || bad "the cross-repository hint was dropped silently"

echo "==> only line-anchored declarations create reference hints"
for example in 'quoted line' 'mid-line prose'; do
    d="$TMPROOT/declaration-${example// /-}"
    mkdir -p "$d"
    make_gh "$d"
    make_stats "$d/stats.mjs" 0
    case "$example" in
    'quoted line') write_file "$d/body" '> Refs #664' ;;
    'mid-line prose') write_file "$d/body" 'Historical example: Refs #664' ;;
    esac
    write_file "$d/c1" "no marker"
    make_pr_json "$d/pr.json" "$d/body"
    set_comments "$d/comments" "$PR" "$d/c1"
    marker_file "$d/i1" run-index run-6001-further-along kickoff issue -
    set_comments "$d/comments" "$ISSUE" "$d/i1"
    GH_LOG="$d/gh.log" GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
        run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
    [ "$RC" -eq 10 ] && ok "$example does not create a discovery hint" ||
        bad "$example selected a run, got $RC: $ERR"
    contains "$(cat "$d/gh.log")" "repos/o/r/issues/$ISSUE/comments" &&
        bad "$example caused an issue lookup" || ok "$example issue was not queried"
done

echo "==> paired same-body discovery: mid-sentence non-closing reference misses, own-line discovers (#2002)"
for placement in mid-sentence own-line; do
    d="$TMPROOT/paired-own-line-$placement"
    mkdir -p "$d"
    make_gh "$d"
    body_prefix=$'Summary of the fix.\n\nImplemented the change before publication.'
    body_ref="Refs #$ISSUE (non-closing: criteria pending)."
    body_suffix=$'\n\nVerification: local tests.'
    if [ "$placement" = mid-sentence ]; then
        make_stats "$d/stats.mjs" 0
        write_file "$d/body" "$body_prefix $body_ref$body_suffix"
    else
        ISSUE_NUMBER="$ISSUE" make_trajectory "$FIXTURES/further-along.json" "$d/trajectory.json"
        make_stats "$d/stats.mjs" 0 "$d/trajectory.json"
        write_file "$d/body" "$body_prefix"$'\n'"$body_ref$body_suffix"
    fi
    write_file "$d/c1" "no marker"
    make_pr_json "$d/pr.json" "$d/body"
    set_comments "$d/comments" "$PR" "$d/c1"
    marker_file "$d/i1" run-index run-6001-further-along kickoff issue -
    set_comments "$d/comments" "$ISSUE" "$d/i1"
    GH_LOG="$d/gh.log" GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
        run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
    if [ "$placement" = mid-sentence ]; then
        [ "$RC" -eq 10 ] && contains "$ERR" "no-run-record" &&
            ok "paired body with mid-sentence Refs reports no-run-record (exit 10)" ||
            bad "expected exit 10 no-run-record for mid-sentence Refs, got $RC: $ERR"
    else
        [ "$RC" -eq 0 ] && contains "$OUT" 'run `run-6001-further-along`' &&
            contains "$OUT" "evidence marker on issue #$ISSUE (non-closing reference)" &&
            ok "same body with own-line Refs discovers the run" ||
            bad "expected own-line Refs discovery, got $RC: $ERR"
    fi
done

echo "==> plus and ordered list markers qualify declaration lines"
for list_marker in '+' '1.'; do
    d="$TMPROOT/declaration-list-${list_marker//./dot}"
    mkdir -p "$d"
    make_gh "$d"
    ISSUE_NUMBER="$ISSUE" make_trajectory "$FIXTURES/further-along.json" "$d/trajectory.json"
    make_stats "$d/stats.mjs" 0 "$d/trajectory.json"
    write_file "$d/body" "$list_marker Refs #$ISSUE"
    write_file "$d/c1" "no marker"
    make_pr_json "$d/pr.json" "$d/body"
    set_comments "$d/comments" "$PR" "$d/c1"
    marker_file "$d/i1" run-index run-6001-further-along kickoff issue -
    set_comments "$d/comments" "$ISSUE" "$d/i1"
    GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
        run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
    [ "$RC" -eq 0 ] && contains "$OUT" "evidence marker on issue #$ISSUE (non-closing reference)" &&
        ok "$list_marker list declaration is discovered" ||
        bad "$list_marker list declaration was ignored, got $RC: $ERR"
done

echo "==> a referenced pull request is disclosed and never read as issue evidence"
d="$TMPROOT/nonclosing-pr-number"
mkdir -p "$d"
make_gh "$d"
make_stats "$d/stats.mjs" 0
write_file "$d/body" "Refs #$ISSUE"
write_file "$d/c1" "no marker"
make_pr_json "$d/pr.json" "$d/body"
set_comments "$d/comments" "$PR" "$d/c1"
marker_file "$d/i1" evidence run-other-pr challenge pr -
set_comments "$d/comments" "$ISSUE" "$d/i1"
GH_PULL_REQUEST_ISSUE="$ISSUE" GH_LOG="$d/gh.log" GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 10 ] && contains "$ERR" "is a pull request, not an issue" &&
    ok "the PR-number hint is disclosed and ignored" || bad "PR evidence selected a run, got $RC: $ERR"
contains "$(cat "$d/gh.log")" "repos/o/r/issues/$ISSUE/comments" &&
    bad "the referenced PR's comments were read" || ok "the referenced PR's comments were not read"

echo "==> body discovery accepts 10 unique hints and refuses 11 without truncating"
for count in 10 11; do
    d="$TMPROOT/hint-limit-$count"
    mkdir -p "$d"
    make_gh "$d"
    make_stats "$d/stats.mjs" 0
    : >"$d/body"
    i=1
    while [ "$i" -le "$count" ]; do
        printf 'Refs #%s\n' "$((7000 + i))" >>"$d/body"
        i=$((i + 1))
    done
    write_file "$d/c1" "no marker"
    make_pr_json "$d/pr.json" "$d/body"
    set_comments "$d/comments" "$PR" "$d/c1"
    GH_LOG="$d/gh.log" GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
        run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
    if [ "$count" -eq 10 ]; then
        [ "$RC" -eq 10 ] && ok "10 unique hints remain within the bound" ||
            bad "the boundary count was refused, got $RC: $ERR"
    else
        [ "$RC" -eq 11 ] && contains "$ERR" "11 unique" && contains "$ERR" "--run <run_id>" &&
            ok "11 unique hints are refused with the explicit remedy" ||
            bad "the over-limit body was truncated or misreported, got $RC: $ERR"
        contains "$(cat "$d/gh.log")" "repos/o/r/issues/7001/comments" &&
            bad "an over-limit body performed a hint lookup" || ok "the over-limit body was refused before lookups"
    fi
done

echo "==> a body run-id token binds only through its issue's exact trusted marker"
d="$TMPROOT/body-run-token"
mkdir -p "$d"
make_gh "$d"
ISSUE_NUMBER="$ISSUE" make_trajectory "$FIXTURES/further-along.json" "$d/trajectory.json"
make_stats "$d/stats.mjs" 0 "$d/trajectory.json"
write_file "$d/body" "Run identity: run-6001-further-along"
write_file "$d/c1" "no marker"
make_pr_json "$d/pr.json" "$d/body"
set_comments "$d/comments" "$PR" "$d/c1"
marker_file "$d/i1" run-index run-6001-further-along kickoff issue -
set_comments "$d/comments" 6001 "$d/i1"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 0 ] && contains "$OUT" 'run `run-6001-further-along`' &&
    ok "the exact trusted issue marker authenticates the body token" ||
    bad "expected authenticated body-token discovery, got $RC: $ERR"
contains "$OUT" "evidence marker on issue #6001 (PR-body run-id token)" &&
    ok "the source names the body-token tier" || bad "the source hides body-token authentication"

echo "==> a body token cannot borrow a different run marker from the named issue"
d="$TMPROOT/body-run-token-mismatch"
mkdir -p "$d"
make_gh "$d"
make_stats "$d/stats.mjs" 0
write_file "$d/body" "Run identity: run-6001-further-along"
write_file "$d/c1" "no marker"
make_pr_json "$d/pr.json" "$d/body"
set_comments "$d/comments" "$PR" "$d/c1"
marker_file "$d/i1" run-index run-6001-something-else kickoff issue -
set_comments "$d/comments" 6001 "$d/i1"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 11 ] && contains "$ERR" "run-6001-further-along vs run-6001-something-else" &&
    ok "mismatched trusted evidence is indeterminate rather than absent" ||
    bad "a mismatched issue marker did not raise an integrity error, got $RC: $ERR"

echo "==> a contributor-controlled body run-id token never binds by itself"
d="$TMPROOT/unverified-body-run-token"
mkdir -p "$d"
make_gh "$d"
make_stats "$d/stats.mjs" 0
write_file "$d/body" "Run identity: run-6001-further-along"
write_file "$d/c1" "no marker"
make_pr_json "$d/pr.json" "$d/body"
set_comments "$d/comments" "$PR" "$d/c1"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 10 ] && contains "$ERR" '"run-6001-further-along" had no matching trusted marker' &&
    ok "the unverified token is refused with an explicit reason" ||
    bad "expected an unauthenticated-token fallback, got $RC: $ERR"

echo "==> a valid PR marker does not query a nonexistent lower-tier token hint"
d="$TMPROOT/pr-marker-skips-body-hint"
scaffold "$d" further-along "Run: run-999999-example"
GH_FAIL_ISSUE=999999 GH_LOG="$d/gh.log" GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 0 ] && contains "$OUT" "evidence marker on PR #$PR" &&
    ok "the trusted PR marker remains authoritative" || bad "the lower hint denied PR discovery: $ERR"
contains "$(cat "$d/gh.log")" "repos/o/r/issues/999999/comments" &&
    bad "the nonexistent lower-tier hint was queried" || ok "the lower-tier hint was not queried"

echo "==> closing-reference evidence keeps precedence over non-closing evidence"
d="$TMPROOT/closing-precedence"
mkdir -p "$d"
make_gh "$d"
ISSUE_NUMBER="$ISSUE" make_trajectory "$FIXTURES/further-along.json" "$d/trajectory.json"
make_stats "$d/stats.mjs" 0 "$d/trajectory.json"
write_file "$d/body" "Refs #665"
write_file "$d/c1" "no marker"
CLOSING="[{\"number\":$ISSUE}]" make_pr_json "$d/pr.json" "$d/body"
set_comments "$d/comments" "$PR" "$d/c1"
marker_file "$d/i1" run-index run-6001-further-along kickoff issue -
marker_file "$d/i2" run-index run-a-lower-tier kickoff issue -
set_comments "$d/comments" "$ISSUE" "$d/i1"
set_comments "$d/comments" 665 "$d/i2"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 0 ] && contains "$OUT" "evidence marker on issue #$ISSUE (closing reference)" &&
    ok "the closing-reference tier wins" || bad "a lower discovery tier overrode closing evidence: $ERR"

echo "==> a token-encoded closing issue is fetched and reported only once"
d="$TMPROOT/closing-token-reuse"
mkdir -p "$d"
make_gh "$d"
make_stats "$d/stats.mjs" 0
write_file "$d/body" "Run: run-$ISSUE-example"
write_file "$d/c1" "no marker"
CLOSING="[{\"number\":$ISSUE}]" make_pr_json "$d/pr.json" "$d/body"
set_comments "$d/comments" "$PR" "$d/c1"
marker_file "$d/i1" run-index run-other kickoff issue -
COMMENT_ACTOR=777 set_comments "$d/comments" "$ISSUE" "$d/i1"
GH_LOG="$d/gh.log" GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 11 ] &&
    [ "$(printf '%s\n' "$ERR" | grep -c "ignoring an untrusted evidence marker naming run \"run-other\" on issue #$ISSUE")" -eq 1 ] &&
    [ "$(printf '%s\n' "$(cat "$d/gh.log")" | grep -c "repos/o/r/issues/$ISSUE/comments")" -eq 1 ] &&
    ok "closing results authenticate token hints without a second fetch or anomaly" ||
    bad "the closing/token issue was fetched or reported more than once, got $RC: $ERR"

echo "==> two non-closing issues naming different runs are indeterminate"
d="$TMPROOT/ambiguous-nonclosing"
mkdir -p "$d"
make_gh "$d"
make_stats "$d/stats.mjs" 0
write_file "$d/body" $'Refs #664\nPart of #665'
write_file "$d/c1" "no marker"
make_pr_json "$d/pr.json" "$d/body"
set_comments "$d/comments" "$PR" "$d/c1"
marker_file "$d/i1" run-index run-one kickoff issue -
marker_file "$d/i2" run-index run-two kickoff issue -
set_comments "$d/comments" 664 "$d/i1"
set_comments "$d/comments" 665 "$d/i2"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 11 ] && contains "$ERR" "run-one, run-two" &&
    ok "the selected non-closing tier refuses ambiguity" ||
    bad "expected non-closing ambiguity, got $RC: $ERR"

echo "==> selected-tier ambiguity preserves earlier discovery disclosures"
d="$TMPROOT/ambiguous-nonclosing-disclosure"
mkdir -p "$d"
make_gh "$d"
make_stats "$d/stats.mjs" 0
write_file "$d/body" $'Refs #999999\nRefs #664\nRefs #665'
write_file "$d/c1" "no marker"
make_pr_json "$d/pr.json" "$d/body"
set_comments "$d/comments" "$PR" "$d/c1"
marker_file "$d/i1" run-index run-one kickoff issue -
marker_file "$d/i2" run-index run-two kickoff issue -
set_comments "$d/comments" 664 "$d/i1"
set_comments "$d/comments" 665 "$d/i2"
GH_FAIL_ISSUE=999999 GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 11 ] && contains "$ERR" "run-one, run-two" &&
    contains "$ERR" "ignoring body discovery hint \"issue #999999\"" && contains "$ERR" "HTTP 404" &&
    ok "ambiguity retains the accumulated ignored-hint disclosure" ||
    bad "selected-tier ambiguity dropped discovery context, got $RC: $ERR"

echo "==> every reference on one declaration line participates in ambiguity"
d="$TMPROOT/ambiguous-nonclosing-one-line"
mkdir -p "$d"
make_gh "$d"
make_stats "$d/stats.mjs" 0
write_file "$d/body" 'Refs #664, Refs #665'
write_file "$d/c1" "no marker"
make_pr_json "$d/pr.json" "$d/body"
set_comments "$d/comments" "$PR" "$d/c1"
marker_file "$d/i1" run-index run-one kickoff issue -
marker_file "$d/i2" run-index run-two kickoff issue -
set_comments "$d/comments" 664 "$d/i1"
set_comments "$d/comments" 665 "$d/i2"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 11 ] && contains "$ERR" "run-one, run-two" &&
    ok "same-line references reach the selected-tier ambiguity guard" ||
    bad "same-line references silently selected one run, got $RC: $ERR"

echo "==> body run tokens preserve dot, underscore, and uppercase suffixes"
for run_id in run-6001-feature.v2 run-6001-feature_name run-6001-UPPER; do
    d="$TMPROOT/token-domain-${run_id##*-}"
    mkdir -p "$d"
    make_gh "$d"
    RUN_ID_OVERRIDE="$run_id" ISSUE_NUMBER=6001 \
        make_trajectory "$FIXTURES/further-along.json" "$d/trajectory.json"
    make_stats "$d/stats.mjs" 0 "$d/trajectory.json"
    write_file "$d/body" "Run: $run_id"
    write_file "$d/c1" "no marker"
    make_pr_json "$d/pr.json" "$d/body"
    set_comments "$d/comments" "$PR" "$d/c1"
    marker_file "$d/i1" run-index "$run_id" kickoff issue -
    set_comments "$d/comments" 6001 "$d/i1"
    GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
        run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
    [ "$RC" -eq 0 ] && contains "$OUT" "run \`$run_id\`" &&
        ok "$run_id is compared as one exact token" || bad "$run_id was narrowed, got $RC: $ERR"
done

echo "==> body run tokens stop before semicolon and comma punctuation"
for punctuation in ';' ','; do
    d="$TMPROOT/token-punctuation-${punctuation//;/semicolon}"
    mkdir -p "$d"
    make_gh "$d"
    RUN_ID_OVERRIDE=run-6001-feature ISSUE_NUMBER=6001 \
        make_trajectory "$FIXTURES/further-along.json" "$d/trajectory.json"
    make_stats "$d/stats.mjs" 0 "$d/trajectory.json"
    write_file "$d/body" "Run: run-6001-feature$punctuation"
    write_file "$d/c1" "no marker"
    make_pr_json "$d/pr.json" "$d/body"
    set_comments "$d/comments" "$PR" "$d/c1"
    marker_file "$d/i1" run-index run-6001-feature kickoff issue -
    set_comments "$d/comments" 6001 "$d/i1"
    GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
        run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
    [ "$RC" -eq 0 ] && contains "$OUT" 'run `run-6001-feature`' &&
        ok "the run token stops before $punctuation" ||
        bad "the run token swallowed $punctuation, got $RC: $ERR"
done

echo "==> a marker past the first page of comments is still found"
d="$TMPROOT/paged"
mkdir -p "$d"
make_gh "$d"
ISSUE_NUMBER="$ISSUE" \
    ROUNDS_JSON='[{"stage":"challenge","round":1,"pass_count":1,"finding_count":0,"has_adjudication":true}]' \
    make_trajectory "$FIXTURES/further-along.json" "$d/trajectory.json"
make_stats "$d/stats.mjs" 0 "$d/trajectory.json"
write_file "$d/body" "body"
write_file "$d/c1" "chatter"
write_file "$d/c2" "more chatter"
marker_file "$d/c3" evidence run-6001-further-along challenge pr -
make_pr_json "$d/pr.json" "$d/body"
PAGE_PER_COMMENT=1 set_comments "$d/comments" "$PR" "$d/c1" "$d/c2" "$d/c3"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 0 ] && contains "$OUT" 'run `run-6001-further-along`' &&
    ok "every page of comments is searched, not just the first" ||
    bad "a marker on a later comment page was missed, got $RC: $ERR"

echo "==> a harvested run bound to a different PR is indeterminate (exit 11)"
d="$TMPROOT/wrongpr"
scaffold "$d" further-along "body"
PR_OTHER=901
PR_NUMBER="$PR_OTHER" make_pr_json "$d/pr.json" "$d/body"
set_comments "$d/comments" "$PR_OTHER" "$d/c1"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR_OTHER" --stats-script "$d/stats.mjs"
[ "$RC" -eq 11 ] && ok "exit 11" || bad "expected exit 11, got $RC: $ERR"
contains "$ERR" "records PR #$PR, not the requested #$PR_OTHER" &&
    ok "the mismatch names both PRs" || bad "the PR-binding mismatch is not explained"
[ -z "$OUT" ] && ok "nothing is rendered" || bad "a mis-bound run rendered a report"

echo "==> --as-of filters discovery, so a later marker cannot change history"
d="$TMPROOT/asof"
mkdir -p "$d"
make_gh "$d"
ISSUE_NUMBER="$ISSUE" \
    ROUNDS_JSON='[{"stage":"challenge","round":1,"pass_count":1,"finding_count":0,"has_adjudication":true}]' \
    make_trajectory "$FIXTURES/further-along.json" "$d/trajectory.json"
make_stats "$d/stats.mjs" 0 "$d/trajectory.json"
write_file "$d/body" "body"
marker_file "$d/c1" evidence run-6001-further-along challenge pr -
marker_file "$d/c2" evidence run-a-later-rerun challenge pr -
make_pr_json "$d/pr.json" "$d/body"
COMMENT_CREATED_AT="2026-08-20T09:00:00Z,2026-09-01T09:00:00Z" \
    set_comments "$d/comments" "$PR" "$d/c1" "$d/c2"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs" --as-of 2026-08-25T00:00:00Z
[ "$RC" -eq 0 ] && contains "$OUT" 'run `run-6001-further-along`' &&
    ok "a marker posted after the cutoff is excluded from discovery" ||
    bad "expected the pre-cutoff run, got $RC: $ERR"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 11 ] &&
    ok "without the cutoff the same two markers are ambiguous, proving the filter did the work" ||
    bad "expected exit 11 with no cutoff, got $RC: $ERR"

echo "==> an explicit --run whose record names no PR does not borrow that PR's caps"
d="$TMPROOT/unbound"
mkdir -p "$d"
make_gh "$d"
ISSUE_NUMBER="$ISSUE" \
    ROUNDS_JSON='[{"stage":"challenge","round":1,"pass_count":1,"finding_count":1,"has_adjudication":true}]' \
    make_trajectory "$FIXTURES/remediation-loop.json" "$d/trajectory.json"
make_stats "$d/stats.mjs" 0 "$d/trajectory.json"
write_file "$d/body" "$POLICY_SECTION"
make_pr_json "$d/pr.json" "$d/body"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --run run-6058-remediation-loop --stats-script "$d/stats.mjs"
[ "$RC" -eq 0 ] && ok "exit 0" || bad "expected exit 0, got $RC: $ERR"
contains "$OUT" "is not bound to PR #$PR" &&
    ok "the caps are refused with the binding reason" ||
    bad "an unbound run consumed the PR's disclosed caps"
contains "$OUT" "PR binding: none" &&
    ok "the binding line says none rather than claiming a marker" ||
    bad "the binding line claims a marker that explicit-run mode never read"
contains "$OUT" "- Rounds spent: 1 / no cap recorded" &&
    ok "rounds are reported without the unrelated denominator" ||
    bad "the unrelated cap still appears as a denominator"

echo "==> explicit --run tolerates a >1 MiB gh response"
d="$TMPROOT/large-gh-buffer"
mkdir -p "$d"
make_gh "$d"
ISSUE_NUMBER="$ISSUE" make_trajectory "$FIXTURES/remediation-loop.json" "$d/trajectory.json"
make_stats "$d/stats.mjs" 0 "$d/trajectory.json"
POLICY_SECTION="$POLICY_SECTION" node -e '
  const fs = require("node:fs")
  fs.writeFileSync(process.argv[1], process.env.POLICY_SECTION + "\n" + "x".repeat(2 * 1024 * 1024))
' "$d/body"
make_pr_json "$d/pr.json" "$d/body"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --run run-6058-remediation-loop --stats-script "$d/stats.mjs"
[ "$RC" -eq 0 ] && contains "$OUT" 'run `run-6058-remediation-loop`' &&
    ok "the 64 MiB subprocess buffer carries the large gh payload" ||
    bad "expected a successful large-output report, got $RC: $ERR"

echo "==> exit 12 does not present a --run argument as proof the run exists"
d="$TMPROOT/nostats-explicit-run"
mkdir -p "$d/repo"
make_gh "$d"
# Again the generator without its sibling harvester (harmon-devkit#974): the
# no-harvester state is a property of the vendored package, not of the
# checkout, so the case runs the copy rather than this repository's own.
explicit_run_report="$(vendored_report "$d/pkg")"
git init -q -b main "$d/repo"
RC=0
OUT="$(cd "$d/repo" && PATH="$d/bin:$PATH" node "$explicit_run_report" --repo o/r --run made-up \
    --trusted-actor-id "$ACTOR" 2>"$d/stderr")" || RC=$?
ERR="$(cat "$d/stderr")"
[ "$RC" -eq 12 ] && ok "exit 12" || bad "expected exit 12, got $RC: $ERR"
contains "$ERR" "has NOT been verified against any marker" &&
    ok "an unverified --run id is reported as unverified" ||
    bad "an unchecked argv string was reported as a recorded run"
contains "$ERR" "IS recorded" &&
    bad "exit 12 claimed the --run id is recorded" ||
    ok "exit 12 makes no recording claim for a --run id"

# ---------------------------------------------------------------------------
# 3. The run-record path, measured against the fixture corpus
# ---------------------------------------------------------------------------

echo "==> the run-record path renders every fixed section"
d="$TMPROOT/full"
mkdir -p "$d"
make_gh "$d"
ISSUE_NUMBER="$ISSUE" \
    ROUNDS_JSON='[
      {"stage":"challenge","round":1,"pass_count":1,"adjudication_count":1,"finding_count":3,"has_adjudication":true},
      {"stage":"challenge","round":2,"pass_count":1,"adjudication_count":1,"finding_count":1,"has_adjudication":true},
      {"stage":"review","round":1,"pass_count":1,"adjudication_count":0,"finding_count":0,"has_adjudication":false}
    ]' \
    SLOT_FAILURES_JSON='[{"stage":"review","round":1,"slot":"codex-verification","reason":"finder_unavailable"}]' \
    FUTURE_ADJUDICATIONS_JSON='["review-r2.json"]' \
    CLASSES_JSON='{"correctness/original":2,"hardening/original":1,"design/round:1":1}' \
    ORPHANS_JSON='[{"id":1,"actor_id":9}]' \
    TAMPERED_JSON='[{"id":2,"actor_id":9,"reason":"wrong-destination"}]' \
    make_trajectory "$FIXTURES/further-along.json" "$d/trajectory.json"
make_stats "$d/stats.mjs" 0 "$d/trajectory.json"
write_file "$d/body" "What/why.

$POLICY_SECTION
"
marker_file "$d/c1" evidence run-6001-further-along challenge pr -
make_pr_json "$d/pr.json" "$d/body"
set_comments "$d/comments" "$PR" "$d/c1"
GH_LOG="$d/gh.log" STATS_LOG="$d/stats.log" GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    GH_USER_ID="$ACTOR" run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 0 ] && ok "exit 0" || bad "expected exit 0, got $RC: $ERR"

for needle in \
    '## Run evidence — run `run-6001-further-along`' \
    '### Policy the PR discloses (unverified)' \
    '### Stage `challenge`' \
    '### Stage `review`' \
    '### Findings by class and provenance' \
    '### Policy overrides the PR discloses (unverified)' \
    '### Interventions' \
    '### Deferred findings settled' \
    '### Evidence integrity' \
    "### Not measurable from this run's evidence"; do
    contains "$OUT" "$needle" && ok "section: $needle" || bad "missing section: $needle"
done

contains "$OUT" 'rigor: `standard` (`default_rigor`) → challenge ≤3, review ≤3, integration 4, remediation 4, min_rounds 1' &&
    ok "the run's own disclosed policy line is echoed" || bad "the policy line was not read back"
contains "$OUT" '**Unverified.**' &&
    ok "the disclosed policy is labelled unverified" || bad "the policy section claims more than it can prove"
contains "$OUT" 'does not reconstruct it' &&
    ok "the caveat says --as-of does not reconstruct the PR body" || bad "the --as-of caveat is missing"
contains "$OUT" "- Rounds spent: 2 / cap 3 (disclosed, unverified)" &&
    ok "challenge rounds are reported against the disclosed cap" || bad "challenge rounds-vs-cap missing"
contains "$OUT" "- Rounds spent: 1 / cap 3 (disclosed, unverified)" &&
    ok "review rounds are reported against the disclosed cap" || bad "review rounds-vs-cap missing"
contains "$OUT" '### Stage `plan`' &&
    ok "a non-confidence stage still gets its own section" || bad "the plan stage has no section"
contains "$OUT" "- Rounds spent: 0 / no cap recorded" &&
    bad "a stage with neither a cap nor a round still printed round lines" ||
    ok "a stage with neither a cap nor a round prints no round lines"
contains "$OUT" "- Rounds/passes/findings: not measured from local evidence (cap 4 (disclosed, unverified)) — no authenticated receipt-backed integration pass was found." &&
    ok "the integration stage discloses its cap without a fabricated zero round count" ||
    bad "the integration stage printed a round-count line instead of the not-measured disclosure"
contains "$OUT" "- Rounds with no adjudication record: 1" &&
    ok "a round with no adjudication is named" || bad "unadjudicated round not reported"
contains "$OUT" "- Round 1 evidence: 1 pass(es), 0 blocked pass(es), 1 adjudication(s)" &&
    ok "per-round pass and adjudication counts are disclosed" || bad "per-round evidence counts missing"
contains "$OUT" 'Slot failures (retained verbatim): `[{"stage":"review","round":1,"slot":"codex-verification","reason":"finder_unavailable"}]`' &&
    ok "slot failures are retained verbatim" || bad "slot failures were dropped or rewritten"
contains "$OUT" 'Future adjudications excluded by --as-of: `review-r2.json`' &&
    ok "future adjudications are disclosed in their stage" || bad "future adjudications were dropped"
contains "$OUT" "| correctness | original | 2 |" &&
    ok "class/provenance counts render" || bad "class/provenance table missing a row"
contains "$OUT" "| design | round:1 | 1 |" &&
    ok "a round:N provenance survives the class/provenance split" || bad "round:N provenance mangled"
contains "$OUT" "- cap-below-default: challenge lowered to 2 by the rigor:light label" &&
    ok "the published disclosure is reported as an override" || bad "disclosure not reported under Overrides"
contains "$OUT" "answered the implementer's blocked_question" &&
    ok "interventions are listed" || bad "interventions missing"
contains "$OUT" "| 2026-08-20T10:00:00Z | asked | implement |" &&
    ok "an intervention is attributed to the stage that was open" || bad "intervention stage attribution wrong"
contains "$OUT" "codex-cli" &&
    ok "a settlement's finder slug is recovered from its finding id" || bad "finder slug not recovered"
contains "$OUT" "Trusted-but-unlisted comments: 1" &&
    ok "orphan comments are counted" || bad "orphan comment count missing"
contains "$OUT" "Tampered comments (trusted author, structural anomaly, not forged): 1" &&
    ok "tampered comments are counted and labeled distinctly from forged (harmon-devkit#1001 item 7)" || bad "tampered comment count missing"
contains "$OUT" "PR binding: bound to PR #$PR" &&
    ok "the report states the run's PR binding" || bad "PR binding not reported"
contains "$OUT" '- **adjudicated-priority overrides, stage `challenge` round(s) 1, 2** — ' &&
    ok "rounds whose override detail is unavailable are named in the gap list" || bad "override gap not named"
contains "$OUT" "harmon-devkit#1382" &&
    bad "the report still cites harmon-devkit#1382 as pending" ||
    ok "the report no longer cites the override projection as pending"
contains "$OUT" "keyed by stage" &&
    bad "a gap was declared for a measurement this run actually rendered per stage" ||
    ok "no per-stage gap is claimed when the breakdown was attributed to a stage"
contains "$(cat "$d/stats.log")" "--trusted-actor-id $ACTOR" &&
    ok "the caller's trust root reaches the harvester" || bad "trusted actor id not passed through"
contains "$(cat "$d/gh.log")" "api user" &&
    bad "the tool consulted the authenticated account — there must be no implicit trust root" ||
    ok "no implicit trust root: the authenticated account is never consulted"

# Keep a conflicting local checkout to prove discovery trusts only the target
# repository registry served by gh, independently of the caller's checkout.
run_registry_report() {
    local dir="$1"
    shift
    RC=0
    OUT="$(cd "$dir/repo/nested" && PATH="$dir/bin:$PATH" GH_LOG="$dir/gh.log" \
        STATS_LOG="$dir/stats.log" GH_PR_JSON="$dir/pr.json" GH_COMMENTS_DIR="$dir/comments" \
        GH_USER_ID="$ACTOR" GH_REGISTRY_JSON="$dir/remote-registry.json" \
        node "$REPORT" --repo o/r --pr "$PR" --stats-script "$dir/stats.mjs" \
        "$@" 2>"$dir/stderr")" || RC=$?
    ERR="$(cat "$dir/stderr")"
}

echo "==> registry trust comes from --repo default branch and reaches discovery and harvesting"
d="$TMPROOT/registry"
scaffold "$d" further-along "body"
mkdir -p "$d/repo/nested"
git -C "$d/repo" init -q
printf '{"trusted_orchestrator_actor_ids":[999999]}' >"$d/repo/agent-registry.json"
printf '{"trusted_orchestrator_actor_ids":[%s]}' "$ACTOR" >"$d/remote-registry.json"
run_registry_report "$d"
[ "$RC" -eq 0 ] && contains "$OUT" "### Evidence integrity" &&
    contains "$OUT" "o/r@trunk (aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa) agent-registry.json trusted_orchestrator_actor_ids" &&
    contains "$(cat "$d/stats.log")" "--trusted-actor-id $ACTOR" &&
    ok "remote repo/ref/blob source is disclosed and conflicting local registry is ignored" ||
    bad "registry trust failed: rc=$RC, err=$ERR, out=$OUT"
contains "$(cat "$d/gh.log")" "api user" &&
    bad "registry trust consulted the authenticated caller" ||
    ok "registry trust never consults the authenticated caller"
run_registry_report "$d" --json
[ "$RC" -eq 0 ] && contains "$OUT" 'trusted_orchestrator_actor_ids' &&
    ok "JSON evidence preserves the registry source" || bad "JSON registry source absent: $ERR"

# Removing the once-trusted author must not turn existing evidence into absence.
printf '{"trusted_orchestrator_actor_ids":[424242]}' >"$d/remote-registry.json"
run_registry_report "$d"
[ "$RC" -eq 11 ] && contains "$ERR" "$ACTOR" && contains "$ERR" "trust root that changed after the run" &&
    ok "an author removed from the registry is indeterminate" || bad "removed author accepted: rc=$RC, err=$ERR"
printf '{"trusted_orchestrator_actor_ids":[%s]}' "$ACTOR" >"$d/remote-registry.json"
COMMENT_ACTOR=999999 set_comments "$d/comments" "$PR" "$d/c1"
run_registry_report "$d"
[ "$RC" -eq 11 ] && contains "$ERR" "999999" &&
    ok "an unknown author is not trusted by the registry" || bad "unknown author accepted: rc=$RC, err=$ERR"
# The login is the trusted login even though the immutable ID is unknown.
# Embed the trusted ID in the payload too: neither self-assertion grants trust.
write_file "$d/c1" "<!-- devflow:evidence v2 run_id=run-6001-further-along stage=challenge dest=pr round=- seq=1 -->
\`\`\`json
{\"actor_id\":$ACTOR,\"trusted_orchestrator_actor_ids\":[$ACTOR]}
\`\`\`"
COMMENT_ACTOR=999999 set_comments "$d/comments" "$PR" "$d/c1"
run_registry_report "$d"
[ "$RC" -eq 11 ] && contains "$ERR" "999999" &&
    ok "forged trusted login and payload actor do not replace the API author ID" ||
    bad "forged author accepted: rc=$RC, err=$ERR"
marker_file "$d/c1" evidence run-6001-further-along challenge pr -
set_comments "$d/comments" "$PR" "$d/c1"

# The metadata/Contents reads precede discovery; usage failures never fetch PR
# or evidence markers, even when the logged-in user would have been trusted. All malformed forms must fail rather than coerce.
for registry in missing '{}' '{"trusted_orchestrator_actor_ids":[]}' null \
    '{broken' '{"trusted_orchestrator_actor_ids":true}' \
    '{"trusted_orchestrator_actor_ids":[true]}' '{"trusted_orchestrator_actor_ids":["37220977"]}' \
    '{"trusted_orchestrator_actor_ids":[0]}' '{"trusted_orchestrator_actor_ids":[-1]}' \
    '{"trusted_orchestrator_actor_ids":[1.5]}' '{"trusted_orchestrator_actor_ids":[9007199254740992]}' \
    '{"trusted_orchestrator_actor_ids":[1,1]}' \
    '{"trusted_orchestrator_actor_ids":[1],"finders":[{"slug":"bot","trusted_actor_id":"1"}]}'; do
    if [ "$registry" = missing ]; then
        rm "$d/remote-registry.json"
    else
        printf '%s' "$registry" >"$d/remote-registry.json"
    fi
    : >"$d/gh.log"
    run_registry_report "$d"
    [ "$RC" -eq 2 ] && contains "$ERR" "agent-registry.json" &&
        ! contains "$(cat "$d/gh.log")" 'pr view' && ! contains "$(cat "$d/gh.log")" '/comments' &&
        ok "invalid or absent remote registry fails closed before discovery: $registry" ||
        bad "registry did not fail closed: $registry, rc=$RC, err=$ERR"
done

echo "==> default registry discovery accepts the real registry's null and string finder identities"
node -e '
  const fs = require("node:fs")
  const registry = JSON.parse(fs.readFileSync(process.argv[1], "utf8"))
  if (!registry.finders.some((f) => f.trusted_actor_id === null) ||
      !registry.finders.some((f) => typeof f.trusted_actor_id === "string")) {
    throw new Error("real registry fixture must include null and string finder identities")
  }
  registry.trusted_orchestrator_actor_ids = [Number(process.argv[3])]
  fs.writeFileSync(process.argv[2], JSON.stringify(registry))
' "$PWD/agent-registry.json" "$d/remote-registry.json" "$ACTOR"
: >"$d/gh.log"
run_registry_report "$d"
[ "$RC" -eq 0 ] && contains "$(cat "$d/gh.log")" 'pr view' &&
    contains "$(cat "$d/gh.log")" '/comments' &&
    ok "no-flag discovery runs with real-shaped null/string finder identities" ||
    bad "real-shaped registry refused before discovery: rc=$RC, err=$ERR"
printf '{"trusted_orchestrator_actor_ids":[%s]}' "$ACTOR" >"$d/remote-registry.json"
GH_FAIL_REGISTRY=1 run_registry_report "$d"
[ "$RC" -eq 2 ] && contains "$ERR" 'could not read/parse' && contains "$ERR" 'HTTP 404' &&
    ok "a failed remote registry read is a usage error with no local fallback" ||
    bad "remote failure did not fail closed: rc=$RC, err=$ERR"
contains "$(cat "$d/gh.log")" 'contents/agent-registry.json?ref=trunk' &&
    ok "registry lookup uses the target default branch, not a hardcoded main" ||
    bad "registry lookup omitted the default-branch ref"

# Explicit flags override, rather than widen, the registry. An invalid registry
# is ignored too, while an invalid explicit override still fails closed.
printf '{"trusted_orchestrator_actor_ids":[999999]}' >"$d/remote-registry.json"
run_registry_report "$d" --trusted-actor-id "$ACTOR"
[ "$RC" -eq 0 ] && contains "$OUT" 'from explicit flags' && ! contains "$OUT" 'from this registry' &&
    ! contains "$(cat "$d/stats.log")" '--trusted-actor-id 999999' &&
    ok "explicit ID overrides the registry without merging" || bad "flag override failed: $ERR"
COMMENT_ACTOR=999999 set_comments "$d/comments" "$PR" "$d/c1"
run_registry_report "$d" --trusted-actor-id "$ACTOR"
[ "$RC" -eq 11 ] && ok "registry-only author is untrusted under an explicit override" ||
    bad "registry widened the explicit override: rc=$RC, err=$ERR"
set_comments "$d/comments" "$PR" "$d/c1"
printf '{broken' >"$d/remote-registry.json"
printf '{"trusted_actor_ids":[%s]}' "$ACTOR" >"$d/actors.json"
run_registry_report "$d" --trusted-actors-file "$d/actors.json"
[ "$RC" -eq 0 ] && contains "$OUT" "including $d/actors.json" &&
    ok "explicit actors file bypasses malformed registry" || bad "actors-file override failed: $ERR"
run_registry_report "$d" --trusted-actor-id "$ACTOR"
[ "$RC" -eq 0 ] && ok "explicit ID bypasses malformed registry" || bad "ID override failed: $ERR"
printf '{"trusted_orchestrator_actor_ids":[%s]}' "$ACTOR" >"$d/remote-registry.json"
run_registry_report "$d" --trusted-actors-file "$d/remote-registry.json"
[ "$RC" -eq 2 ] && ok "invalid explicit override never falls back to valid registry" ||
    bad "invalid explicit override fell back: rc=$RC, err=$ERR"

echo "==> an arbitrary trusted actor id is honoured on its own"
d="$TMPROOT/trusted"
scaffold "$d" further-along "body"
COMMENT_ACTOR=424242 set_comments "$d/comments" "$PR" "$d/c1"
GH_LOG="$d/gh.log" STATS_LOG="$d/stats.log" GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs" --trusted-actor-id 424242
[ "$RC" -eq 0 ] && ok "exit 0" || bad "expected exit 0, got $RC: $ERR"
contains "$(cat "$d/stats.log")" "--trusted-actor-id 424242" &&
    ok "the supplied id reaches the harvester" || bad "supplied trusted actor id not passed through"

echo "==> a PR body with no policy-disclosure section reports the caps unknown"
d="$TMPROOT/nopolicy"
scaffold "$d" further-along "No dev-flow sections at all."
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 0 ] && ok "exit 0" || bad "expected exit 0, got $RC: $ERR"
contains "$OUT" "Caps unknown" &&
    ok "the caps are reported unknown rather than guessed from .devflow.toml" || bad "caps were not reported unknown"
contains "$OUT" "Unknown — the PR body published no policy-disclosure section" &&
    ok "overrides are unknown, not 'none'" || bad "overrides wrongly reported as none"

echo "==> two policy-disclosure sections in one body are ambiguous, not first-wins"
d="$TMPROOT/dualpolicy"
scaffold "$d" further-along "$POLICY_SECTION

$POLICY_SECTION"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 0 ] && ok "exit 0" || bad "expected exit 0, got $RC: $ERR"
contains "$OUT" "more than one policy-disclosure section" &&
    ok "a duplicated section reports the caps unknown rather than picking one" ||
    bad "a duplicated policy-disclosure section was silently resolved first-wins"

echo "==> a stage entered twice collapses into one section (remediation loop)"
d="$TMPROOT/loop"
mkdir -p "$d"
make_gh "$d"
ISSUE_NUMBER="$ISSUE" \
    ROUNDS_JSON='[
      {"stage":"challenge","round":1,"pass_count":1,"finding_count":2,"has_adjudication":true},
      {"stage":"challenge","round":2,"pass_count":1,"finding_count":0,"has_adjudication":true}
    ]' \
    make_trajectory "$FIXTURES/remediation-loop.json" "$d/trajectory.json"
make_stats "$d/stats.mjs" 0 "$d/trajectory.json"
write_file "$d/body" "body"
marker_file "$d/c1" evidence run-6058-remediation-loop challenge pr -
make_pr_json "$d/pr.json" "$d/body"
set_comments "$d/comments" "$PR" "$d/c1"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 0 ] && ok "exit 0" || bad "expected exit 0, got $RC: $ERR"
[ "$(printf '%s\n' "$OUT" | grep -c '^### Stage `challenge`$')" -eq 1 ] &&
    ok "the re-entered stage has exactly one section" || bad "a re-entered stage rendered more than one section"
[ "$(printf '%s\n' "$OUT" | grep -c '^### Stage `implement`$')" -eq 1 ] &&
    ok "the re-entered implement stage has exactly one section" || bad "implement rendered more than one section"
contains "$OUT" "exit: P1 found, back to implement" &&
    ok "both of the stage's exits are listed" || bad "a re-entered stage's exits were dropped"
contains "$OUT" '- Outcome: `in-flight`' &&
    ok "a run with no outcome renders in-flight" || bad "null outcome mis-rendered"
contains "$OUT" "not yet an unattended run" &&
    ok "an in-flight run with no interventions is not called unattended" ||
    bad "an in-flight run was reported as having reached its outcome unattended"
contains "$OUT" "the run record names no PR yet" &&
    ok "a run with no recorded PR says the binding rests on the marker alone" ||
    bad "an unbound run silently claimed a PR binding"

echo "==> the machine form carries the same measurements"
d="$TMPROOT/json"
mkdir -p "$d"
make_gh "$d"
ISSUE_NUMBER="$ISSUE" \
    ROUNDS_JSON='[{"stage":"challenge","round":1,"pass_count":1,"finding_count":3,"has_adjudication":true}]' \
    CLASSES_JSON='{"correctness/original":3}' \
    make_trajectory "$FIXTURES/further-along.json" "$d/trajectory.json"
make_stats "$d/stats.mjs" 0 "$d/trajectory.json"
write_file "$d/body" "$POLICY_SECTION"
marker_file "$d/c1" evidence run-6001-further-along challenge pr -
make_pr_json "$d/pr.json" "$d/body"
set_comments "$d/comments" "$PR" "$d/c1"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs" --json
[ "$RC" -eq 0 ] && ok "exit 0" || bad "expected exit 0, got $RC: $ERR"
printf '%s' "$OUT" >"$d/report.json"
node -e '
  const report = JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8"))
  const problems = []
  if (report.schema !== "retro-run-report.v1") problems.push("schema")
  if (report.run_id !== "run-6001-further-along") problems.push("run_id")
  if (report.policy.rounds.challenge !== 3) problems.push("policy.rounds.challenge")
  if (report.policy.verified !== false) problems.push("policy.verified must be false")
  if (typeof report.policy.source !== "string") problems.push("policy.source")
  if (!Array.isArray(report.source.ignored_markers)) problems.push("source.ignored_markers")
  if (!Array.isArray(report.source.malformed_markers)) problems.push("source.malformed_markers")
  if (typeof report.source.pr_binding !== "string") problems.push("source.pr_binding")
  const challenge = report.measurements.stages.find((s) => s.stage === "challenge")
  if (!challenge || challenge.rounds_spent !== 1 || challenge.cap !== 3) problems.push("stages.challenge")
  if (report.measurements.settlements[0].finder !== "codex-cli") problems.push("settlements.finder")
  if (!report.unavailable.some((g) => g.measurement.includes("stage `challenge` round(s) 1") && g.issue === null)) problems.push("unavailable")
  if (report.unavailable.some((g) => String(g.issue).includes("1382"))) problems.push("unavailable names #1382")
  if (report.measurements.stages.find((s) => s.stage === "challenge")?.adjudication_overrides?.unavailable_rounds?.[0] !== 1) problems.push("stages.challenge.adjudication_overrides")
  if (problems.length > 0) { console.error(problems.join(", ")); process.exit(1) }
' "$d/report.json" &&
    ok "the JSON form carries schema, unverified policy, binding, stages, settlements and gaps" ||
    bad "the JSON form is missing fields"

echo "==> a malformed --as-of is a usage error, never a silent empty cutoff"
d="$TMPROOT/badasof"
scaffold "$d" further-along "body"
for stamp in not-a-date 2026-02-30T00:00:00Z 2026-09-03T12:00:00 0; do
    GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
        run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs" --as-of "$stamp"
    [ "$RC" -eq 2 ] && contains "$ERR" "not a valid ISO-8601 UTC timestamp" &&
        ok "--as-of $stamp is rejected" ||
        bad "--as-of $stamp gave $RC instead of a usage error: $ERR"
done
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs" --as-of 2026-08-25T00:00:00.500Z
[ "$RC" -eq 0 ] && ok "a fractional-seconds cutoff is still accepted" ||
    bad "a valid fractional-seconds cutoff was rejected: $ERR"

echo "==> remediation re-entry records are counted against the disclosed cap"
d="$TMPROOT/remediation"
scaffold "$d" further-along "$POLICY_SECTION"
node -e 'const fs=require("node:fs"), p=process.argv[1], t=JSON.parse(fs.readFileSync(p)); t.stage_transitions.push({stage:"integration",entered_at:"2026-08-25T00:00:00Z",remediation:{head:"a".repeat(40),findings:["integration-r1-codex-cloud-1"]}}); fs.writeFileSync(p,JSON.stringify(t))' "$d/trajectory.json"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 0 ] && ok "exit 0" || bad "expected exit 0, got $RC: $ERR"
contains "$OUT" "remediation 4" &&
    ok "the disclosed remediation cap appears in the policy line" ||
    bad "the policy line dropped the remediation cap"
contains "$OUT" "Remediation pushes: 1 / cap 4 (disclosed, unverified)" &&
    ok "one recorded remediation is reported against cap 4" ||
    bad "recorded remediation count missing"

echo "==> a marker after blank lines is not the comment's first line"
d="$TMPROOT/blankline"
scaffold "$d" further-along "body"
{
    printf '\n\n'
    cat "$d/c1"
} >"$d/c-blank"
set_comments "$d/comments" "$PR" "$d/c-blank"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 10 ] && contains "$ERR" "evidence marker at all" &&
    ok "leading blank lines do not promote a quoted marker to the first line" ||
    bad "a marker after blank lines was accepted, got $RC: $ERR"

echo "==> an indented marker on the first line is still a marker"
d="$TMPROOT/indented"
scaffold "$d" further-along "body"
{
    printf '  '
    cat "$d/c1"
} >"$d/c-indent"
set_comments "$d/comments" "$PR" "$d/c-indent"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 0 ] && ok "leading spaces on the marker line are tolerated" ||
    bad "an indented first-line marker was rejected, got $RC: $ERR"

echo "==> the report distinguishes disclosed policy overrides from adjudication overrides"
d="$TMPROOT/overrides"
scaffold "$d" further-along "$POLICY_SECTION"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 0 ] && ok "exit 0" || bad "expected exit 0, got $RC: $ERR"
contains "$OUT" "**Adjudication overrides are not covered here.**" &&
    ok "the overrides section says what it does not cover" ||
    bad "an empty overrides section could be read as 'nothing was overridden'"
contains "$OUT" 'never "the orchestrator overrode nothing"' &&
    ok "the wrong reading is named explicitly" || bad "the wrong reading is not ruled out"
contains "$OUT" "- Trust evaluation:" &&
    contains "$OUT" "Current-format evidence authenticates against exactly that set." &&
    contains "$OUT" "Legacy evidence is additionally intersected with the registry revision in effect when it was written." &&
    contains "$OUT" "An explicit flag set is trusted as given and can widen what is authenticated" &&
    contains "$OUT" "Under the default registry trust set, an orchestrator removed" &&
    contains "$OUT" "removed from the allowlist since a run reads as indeterminate (fail closed)" &&
    ok "bulleted evidence integrity states the evidence-format-specific trust rule" ||
    bad "the report's trust rule is missing or inaccurate"

echo "==> adjudication overrides render per stage and round, never as a blanket gap (harmon-devkit#1382)"
# Each round below exercises one case. challenge r1: a lowered priority with
# a hostile reason beside an entry the adjudicator left alone. challenge r2: a
# raised priority, then a repeat entry for the same finding. challenge r3: an
# adjudication record for a round with no findings, the case a reader must be
# able to tell apart from hidden overrides. review r1: a record that exposes no
# per-finding entries (a legacy record or an older harvester). review r2: no
# record at all. review r3: a historical entry missing reviewer_priority and
# override, and one whose priorities differ with no recorded reason. review r3
# is also provenance-unavailable, which must stay named beside its entries.
d="$TMPROOT/adjudication-overrides"
mkdir -p "$d"
make_gh "$d"
ISSUE_NUMBER="$ISSUE" \
    ROUNDS_JSON='[
      {"stage":"challenge","round":1,"pass_count":1,"adjudication_count":1,"finding_count":2,"has_adjudication":true,
       "adjudications":[
         {"finding_id":"challenge-r1-codex-cli-1","reviewer_priority":"P1","adjudicated_priority":"P2","disposition":"defer",
          "override":{"reason":"reachable only | behind a *rare* flag <!-- hidden -->\nsecond line `tick` [link](x)"}},
         {"finding_id":"challenge-r1-codex-cli-2","reviewer_priority":"P2","adjudicated_priority":"P2","disposition":"fix","override":null}
       ]},
      {"stage":"challenge","round":2,"pass_count":1,"adjudication_count":1,"finding_count":1,"has_adjudication":true,
       "adjudications":[
         {"finding_id":"challenge-r2-codex-cli-1","reviewer_priority":"P2","adjudicated_priority":"P1","disposition":"fix",
          "override":{"reason":"data-loss path on rollback"}},
         {"finding_id":"challenge-r2-codex-cli-1","reviewer_priority":"P2","adjudicated_priority":"P1","disposition":"fix",
          "override":{"reason":"data-loss path on rollback"}}
       ]},
      {"stage":"challenge","round":3,"pass_count":1,"adjudication_count":1,"finding_count":0,"has_adjudication":true},
      {"stage":"review","round":1,"pass_count":1,"adjudication_count":1,"finding_count":2,"has_adjudication":true},
      {"stage":"review","round":2,"pass_count":1,"adjudication_count":0,"finding_count":1,"has_adjudication":false},
      {"stage":"review","round":3,"pass_count":1,"adjudication_count":1,"finding_count":3,"has_adjudication":true,
       "adjudications":[
         {"finding_id":"review-r3-codex-verification-1","adjudicated_priority":"P3","disposition":"decline"},
         {"finding_id":"review-r3-codex-verification-2","reviewer_priority":"P1","adjudicated_priority":"P2","disposition":"file","override":null}
       ]}
    ]' \
    CLASSES_JSON='{"correctness/original":9}' \
    make_trajectory "$FIXTURES/further-along.json" "$d/trajectory.json"
node - "$d/trajectory.json" <<'NODE'
const fs = require('node:fs'), file = process.argv[2], t = JSON.parse(fs.readFileSync(file, 'utf8'))
t.provenance_unavailable_rounds = [{ stage: 'review', round: 3 }]
fs.writeFileSync(file, JSON.stringify(t))
NODE
make_stats "$d/stats.mjs" 0 "$d/trajectory.json"
write_file "$d/body" "$POLICY_SECTION"
marker_file "$d/c1" evidence run-6001-further-along challenge pr -
make_pr_json "$d/pr.json" "$d/body"
set_comments "$d/comments" "$PR" "$d/c1"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 0 ] && ok "exit 0" || bad "expected exit 0, got $RC: $ERR"
if REPORT_TEXT="$OUT" node <<'NODE'
const assert = require('node:assert/strict')
const text = process.env.REPORT_TEXT
const section = (stage) => text.split(`### Stage \`${stage}\`\n`)[1]?.split('\n### ')[0] || ''
const challenge = section('challenge'), review = section('review'), integration = section('integration')
assert.ok(!text.includes('Adjudication overrides: not derivable'), 'blanket gap line remains')
assert.ok(!text.includes('harmon-devkit#1382'), 'the report still names #1382 as pending')
assert.ok(challenge.includes('- Adjudication overrides by round (an adjudicator changing a reviewer\'s priority; policy disclosures are listed separately):'))
// A downgrade, with every Markdown-active character in its reason escaped and
// the comment opener and newline neutralized.
assert.ok(challenge.includes('  - Round 1: 1 override in 2 adjudication entries'), challenge)
assert.ok(challenge.includes('    - challenge-r1-codex-cli-1 — reviewer P1 → adjudicated P2 (lowered); disposition defer; override reason: reachable only \\| behind a \\*rare\\* flag &lt;!-- hidden --&gt; second line \\`tick\\` \\[link\\](x)'), challenge)
assert.ok(!challenge.includes('<!-- hidden'), 'comment opener reached the Markdown raw')
assert.ok(challenge.includes('    - challenge-r1-codex-cli-2 — reviewer P2 → adjudicated P2 (unchanged); disposition fix; no override'), challenge)
// An upward override, and a repeat entry that is shown rather than merged.
assert.ok(challenge.includes('  - Round 2: 2 overrides in 2 adjudication entries (repeat entries for 1 finding id)'), challenge)
assert.ok(challenge.includes('    - challenge-r2-codex-cli-1 — reviewer P2 → adjudicated P1 (raised); disposition fix; override reason: data-loss path on rollback'), challenge)
assert.ok(challenge.includes('    - challenge-r2-codex-cli-1 (repeat entry 2 for this finding id) — reviewer P2 → adjudicated P1 (raised); disposition fix; override reason: data-loss path on rollback'), challenge)
// Recorded and empty is a measurement: no findings, so nothing was overridden.
assert.ok(challenge.includes('  - Round 3: no override — the round is adjudicated and recorded no findings'), challenge)
// Unavailable is never a zero.
assert.ok(review.includes('  - Round 1: unavailable — the adjudication record exposes no per-finding entries for its 2 finding(s) (a legacy record or an older harvester); not counted as no override'), review)
assert.ok(review.includes('  - Round 2: unavailable — no adjudication record for its 1 finding(s); not counted as no override'), review)
// Missing historical fields are named, and a priority change with no
// recorded reason is still an override.
assert.ok(review.includes('  - Round 3: 1 override in 2 adjudication entries; override unknown for 1 entry with no priority comparison; unavailable for 1 of 3 finding(s) with no adjudication entry'), review)
assert.ok(review.includes('    - review-r3-codex-verification-1 — reviewer priority not recorded → adjudicated P3; disposition decline; override unknown (no priority comparison)'), review)
assert.ok(review.includes('    - review-r3-codex-verification-2 — reviewer P1 → adjudicated P2 (lowered); disposition file; override reason not recorded'), review)
assert.ok(review.includes('- Verified provenance/fingerprint unavailable for round(s): 3'), 'provenance gap lost beside rendered entries')
// Integration keeps its evidence limit: no per-round override is projected.
assert.ok(integration.includes('- Adjudication overrides: not measured — integration findings carry no reviewer-asserted priority to override, and local evidence does not authenticate integration adjudication rounds.'), integration)
assert.ok(!integration.includes('Round 1:'), integration)
// The gap list names the unavailable rounds and nothing pending.
const gaps = text.split("### Not measurable from this run's evidence\n")[1] || ''
assert.ok(gaps.includes('- **adjudicated-priority overrides, stage `review` round(s) 1, 2, 3**'), gaps)
assert.ok(gaps.includes('- **adjudicated-priority comparison, stage `review` round(s) 3**'), gaps)
assert.ok(!gaps.includes('stage `challenge`'), gaps)
// The policy section still says what it does not cover, and where to look.
assert.ok(text.includes('**Adjudication overrides are not covered here.**'))
assert.ok(text.includes('listed per stage and round in the stage sections above'))
NODE
then
    ok "adjudication overrides render per stage and round with their evidence limits"
else bad "adjudication override rendering"; fi
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs" --json
[ "$RC" -eq 0 ] || bad "JSON exit $RC: $ERR"
if REPORT_JSON="$OUT" node <<'NODE'
const assert = require('node:assert/strict')
const report = JSON.parse(process.env.REPORT_JSON)
const stage = (name) => report.measurements.stages.find((s) => s.stage === name)
const challenge = stage('challenge').adjudication_overrides
assert.equal(challenge.overrides, 3)
assert.deepEqual(challenge.unavailable_rounds, [])
assert.deepEqual(challenge.rounds.map((r) => [r.round, r.status]), [[1, 'entries'], [2, 'entries'], [3, 'no-findings']])
assert.deepEqual(challenge.rounds[0].entries[0], {
  finding_id: 'challenge-r1-codex-cli-1', reviewer_priority: 'P1', adjudicated_priority: 'P2', change: 'lowered',
  disposition: 'defer', override: { reason: 'reachable only | behind a *rare* flag <!-- hidden -->\nsecond line `tick` [link](x)' }, repeat: false
})
assert.equal(challenge.rounds[1].entries[0].change, 'raised')
assert.equal(challenge.rounds[1].entries[1].repeat, true)
const review = stage('review').adjudication_overrides
assert.deepEqual(review.unavailable_rounds, [1, 2, 3])
assert.deepEqual(review.rounds.map((r) => [r.round, r.status]), [[1, 'unavailable'], [2, 'unavailable'], [3, 'entries']])
assert.equal(review.rounds[2].unadjudicated_findings, 1)
assert.deepEqual(review.rounds[2].entries[0], {
  finding_id: 'review-r3-codex-verification-1', reviewer_priority: null, adjudicated_priority: 'P3', change: 'unknown',
  disposition: 'decline', override: null, repeat: false
})
assert.equal(review.rounds[2].entries[1].change, 'lowered')
assert.equal(review.overrides, 1)
assert.equal(stage('integration').adjudication_overrides.measurement, 'not-measured')
assert.ok(!report.unavailable.some((g) => String(g.issue).includes('1382')))
assert.deepEqual(review.unknown_comparison_rounds, [3])
assert.equal(review.rounds[2].unknown_comparisons, 1)
assert.deepEqual(report.unavailable.map((g) => g.measurement), [
  'adjudicated-priority overrides, stage `review` round(s) 1, 2, 3',
  'adjudicated-priority comparison, stage `review` round(s) 3'
])
NODE
then
    ok "the JSON form carries the per-round adjudication projection"
else bad "JSON adjudication projection"; fi
! grep -qE 'harmon-devkit#1382|does not yet render|not yet rendered|has not yet rendered' \
    ai/skills/universal/retro/SKILL.md "$REPORT" &&
    grep -qF 'Adjudication overrides by round' ai/skills/universal/retro/SKILL.md &&
    ok "helper and skill no longer describe the override projection as pending" ||
    bad "pending override-projection text remains in the helper or skill"

echo "==> a legacy entry with no priority comparison is unknown, never no override (challenge-r1-codex-adversarial-1)"
# dev-flow-stats.mjs maps a missing reviewer_priority and override to null. An
# entry like that covers its finding, but it cannot show whether the
# adjudicator changed the priority. challenge r1 isolates it. challenge r2
# mixes a known override, a known non-override, an unknown comparison, and a
# recorded override whose reviewer priority is missing (still positive
# evidence), plus a finding with no entry at all.
d="$TMPROOT/adjudication-unknown"
mkdir -p "$d"
make_gh "$d"
ISSUE_NUMBER="$ISSUE" \
    ROUNDS_JSON='[
      {"stage":"challenge","round":1,"pass_count":1,"adjudication_count":1,"finding_count":1,"has_adjudication":true,
       "adjudications":[
         {"finding_id":"challenge-r1-codex-cli-1","reviewer_priority":null,"adjudicated_priority":"P2","disposition":"fix","override":null}
       ]},
      {"stage":"challenge","round":2,"pass_count":1,"adjudication_count":1,"finding_count":5,"has_adjudication":true,
       "adjudications":[
         {"finding_id":"challenge-r2-codex-cli-1","reviewer_priority":"P1","adjudicated_priority":"P2","disposition":"defer","override":{"reason":"rare"}},
         {"finding_id":"challenge-r2-codex-cli-2","reviewer_priority":"P2","adjudicated_priority":"P2","disposition":"fix","override":null},
         {"finding_id":"challenge-r2-codex-cli-3","reviewer_priority":null,"adjudicated_priority":"P3","disposition":"decline","override":null},
         {"finding_id":"challenge-r2-codex-cli-4","reviewer_priority":null,"adjudicated_priority":"P1","disposition":"fix","override":{"reason":"raised on rollback"}}
       ]}
    ]' \
    CLASSES_JSON='{"correctness/original":6}' \
    make_trajectory "$FIXTURES/further-along.json" "$d/trajectory.json"
make_stats "$d/stats.mjs" 0 "$d/trajectory.json"
write_file "$d/body" "$POLICY_SECTION"
marker_file "$d/c1" evidence run-6001-further-along challenge pr -
make_pr_json "$d/pr.json" "$d/body"
set_comments "$d/comments" "$PR" "$d/c1"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 0 ] && ok "exit 0" || bad "expected exit 0, got $RC: $ERR"
if REPORT_TEXT="$OUT" node <<'NODE'
const assert = require('node:assert/strict')
const text = process.env.REPORT_TEXT
const challenge = text.split('### Stage `challenge`\n')[1]?.split('\n### ')[0] || ''
assert.ok(challenge.includes('  - Round 1: no known override in 1 adjudication entry; override unknown for 1 entry with no priority comparison'), challenge)
assert.ok(!/Round 1: no override/.test(challenge), challenge)
assert.ok(challenge.includes('    - challenge-r1-codex-cli-1 — reviewer priority not recorded → adjudicated P2; disposition fix; override unknown (no priority comparison)'), challenge)
assert.ok(challenge.includes('  - Round 2: 2 overrides in 4 adjudication entries; override unknown for 1 entry with no priority comparison; unavailable for 1 of 5 finding(s) with no adjudication entry'), challenge)
assert.ok(challenge.includes('    - challenge-r2-codex-cli-4 — reviewer priority not recorded → adjudicated P1; disposition fix; override reason: raised on rollback'), challenge)
const gaps = text.split("### Not measurable from this run's evidence\n")[1] || ''
assert.ok(gaps.includes('- **adjudicated-priority overrides, stage `challenge` round(s) 2**'), gaps)
assert.ok(gaps.includes('- **adjudicated-priority comparison, stage `challenge` round(s) 1, 2**'), gaps)
NODE
then
    ok "an entry with no priority comparison is unknown in Markdown, beside mixed known results"
else bad "unknown priority comparison rendering"; fi
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs" --json
[ "$RC" -eq 0 ] || bad "JSON exit $RC: $ERR"
if REPORT_JSON="$OUT" node <<'NODE'
const assert = require('node:assert/strict')
const report = JSON.parse(process.env.REPORT_JSON)
const a = report.measurements.stages.find((s) => s.stage === 'challenge').adjudication_overrides
assert.deepEqual([a.rounds[0].overrides, a.rounds[0].unknown_comparisons, a.rounds[0].unadjudicated_findings], [0, 1, 0])
assert.equal(a.rounds[0].entries[0].change, 'unknown')
assert.deepEqual([a.rounds[1].overrides, a.rounds[1].unknown_comparisons, a.rounds[1].unadjudicated_findings], [2, 1, 1])
assert.deepEqual(a.unavailable_rounds, [2])
assert.deepEqual(a.unknown_comparison_rounds, [1, 2])
assert.equal(a.overrides, 2)
assert.deepEqual(report.unavailable.map((g) => g.measurement), [
  'adjudicated-priority overrides, stage `challenge` round(s) 2',
  'adjudicated-priority comparison, stage `challenge` round(s) 1, 2'
])
NODE
then
    ok "the JSON form and gap list keep an unknown comparison apart from an absent entry"
else bad "unknown priority comparison JSON"; fi

echo "==> the skill's documented command is runnable as written"
grep -qF 'the helper reads `trusted_orchestrator_actor_ids` from `agent-registry.json`' ai/skills/universal/retro/SKILL.md &&
    ok "the documented command uses the configured registry trust root" ||
    bad "the skill does not document registry trust resolution"
! grep -qE 'will carry the allowlist|#741 will supply|until it does' \
    ai/skills/universal/retro/SKILL.md "$REPORT" &&
    ok "helper and skill no longer describe the registry allowlist as pending" ||
    bad "pending allowlist text remains"

echo "==> a terminal run with no interventions IS reported unattended"
d="$TMPROOT/unattended"
scaffold "$d" further-along "body"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 0 ] && ok "exit 0" || bad "expected exit 0, got $RC: $ERR"
contains "$OUT" '- Outcome: `ready-for-review`' &&
    ok "the fixture's terminal outcome renders" || bad "terminal outcome missing"

echo "==> three answered approval prompts are counted per stage and never unattended"
d="$TMPROOT/answered-prompts"
scaffold "$d" further-along "$POLICY_SECTION"
node --input-type=module - "$d/trajectory.json" "$FIXTURES/interventions-answered-prompt.json" <<'NODE'
import fs from 'node:fs'
const [file, fixture] = process.argv.slice(2)
const trajectory = JSON.parse(fs.readFileSync(file, 'utf8'))
trajectory.interventions = JSON.parse(fs.readFileSync(fixture, 'utf8')).interventions
trajectory.stage_transitions = [{stage: 'challenge', entered_at: '2026-08-29T09:00:00Z'}]
fs.writeFileSync(file, JSON.stringify(trajectory))
NODE
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 0 ] && contains "$OUT" 'Answered approval prompts: 3' &&
    contains "$OUT" 'Answered approval prompts during this stage: 3' &&
    contains "$OUT" 'denied' && contains "$OUT" 'task verify' &&
    ! contains "$OUT" 'reached its outcome unattended' &&
    ok "three prompts retain decisions and commands beside stage interventions" || bad "prompt report failed: $RC $ERR $OUT"

echo "==> per-stage JSON interventions project details without chain metadata"
node --input-type=module - "$d/trajectory.json" <<'NODE'
import fs from 'node:fs'
const file = process.argv[2]
const trajectory = JSON.parse(fs.readFileSync(file, 'utf8'))
trajectory.interventions = trajectory.interventions.map((entry, seq) => ({
  ...entry, seq, prev_digest: `previous-${seq}`, digest: `digest-${seq}`
}))
fs.writeFileSync(file, JSON.stringify(trajectory))
NODE
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs" --json
if [ "$RC" -eq 0 ] && node -e '
  const report = JSON.parse(process.argv[1])
  const entries = report.measurements.stages.flatMap(stage => stage.interventions)
  const top = report.measurements.interventions
  if (entries.length !== 3 || entries.some((entry, index) =>
    ["seq", "prev_digest", "digest"].some(key => Object.hasOwn(entry, key)) ||
    JSON.stringify(entry) !== JSON.stringify(top[index]))) process.exit(1)
' "$OUT"; then
    ok "stage entries retain projected prompt details and omit all chain fields"
else
    bad "stage projection leaked metadata or lost details: $RC $ERR $OUT"
fi

echo "==> class/provenance is attributed to the one stage that found anything"
d="$TMPROOT/onestage"
mkdir -p "$d"
make_gh "$d"
ISSUE_NUMBER="$ISSUE" \
    ROUNDS_JSON='[
      {"stage":"challenge","round":1,"pass_count":1,"finding_count":3,"has_adjudication":true},
      {"stage":"review","round":1,"pass_count":1,"finding_count":0,"has_adjudication":true}
    ]' \
    CLASSES_JSON='{"correctness/original":2,"design/round:1":1}' \
    make_trajectory "$FIXTURES/further-along.json" "$d/trajectory.json"
make_stats "$d/stats.mjs" 0 "$d/trajectory.json"
write_file "$d/body" "$POLICY_SECTION"
marker_file "$d/c1" evidence run-6001-further-along challenge pr -
make_pr_json "$d/pr.json" "$d/body"
set_comments "$d/comments" "$PR" "$d/c1"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 0 ] && ok "exit 0" || bad "expected exit 0, got $RC: $ERR"
contains "$OUT" "  - correctness / original: 2" &&
    ok "the stage section carries its own class/provenance rows" ||
    bad "class/provenance was not attributed to the only stage with findings"
contains "$OUT" "this is its only stage with findings" &&
    ok "the attribution states why it is sound" || bad "the attribution is asserted without its reason"
contains "$OUT" "belongs to stage \`challenge\`" &&
    ok "the run-wide table points back at that stage" || bad "the run-wide table does not name the stage"

echo "==> two stages with findings fall back to the run-wide table, saying why"
d="$TMPROOT/twostage"
mkdir -p "$d"
make_gh "$d"
ISSUE_NUMBER="$ISSUE" \
    ROUNDS_JSON='[
      {"stage":"challenge","round":1,"pass_count":1,"finding_count":3,"has_adjudication":true},
      {"stage":"review","round":1,"pass_count":1,"finding_count":2,"has_adjudication":true}
    ]' \
    CLASSES_JSON='{"correctness/original":5}' \
    make_trajectory "$FIXTURES/further-along.json" "$d/trajectory.json"
make_stats "$d/stats.mjs" 0 "$d/trajectory.json"
write_file "$d/body" "$POLICY_SECTION"
marker_file "$d/c1" evidence run-6001-further-along challenge pr -
make_pr_json "$d/pr.json" "$d/body"
set_comments "$d/comments" "$PR" "$d/c1"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 0 ] && ok "exit 0" || bad "expected exit 0, got $RC: $ERR"
contains "$OUT" "not derivable per stage" &&
    ok "a multi-stage run says the split is not derivable rather than guessing" ||
    bad "a multi-stage run silently attributed the aggregate"
REPORT_TEXT="$OUT" node -e '
  const text = process.env.REPORT_TEXT
  const section = (stage) => text.split(`### Stage \`${stage}\`\n`)[1]?.split("\n### ")[0] || ""
  const line = (n) => `  - Round 1: unavailable — the adjudication record exposes no per-finding entries for its ${n} finding(s) (a legacy record or an older harvester); not counted as no override`
  if (!section("challenge").includes(line(3)) || !section("review").includes(line(2)) ||
      text.includes("Adjudication overrides: not derivable")) process.exit(1)
' && ok "each stage with findings names its unavailable adjudication rounds" ||
    bad "the per-round override gap is absent from the stage sections"
contains "$OUT" "belongs to stage" &&
    bad "a multi-stage run claimed single-stage attribution" ||
    ok "no single-stage claim is made when two stages found things"
contains "$OUT" "unavailable from this harvester" &&
    ok "the older harvester limitation is stated without a closed issue reference" ||
    bad "the older harvester limitation went unreported"
REPORT_TEXT="$OUT" node <<'NODE'
const assert = require('node:assert/strict')
const lines = process.env.REPORT_TEXT.split('\n').filter(line => line.startsWith('- Findings by finder'))
assert.ok(lines.includes('- Findings by finder (source unavailable from this harvester): unavailable from this harvester') &&
  lines.every(line => !line.includes('not measured')))
const integration = process.env.REPORT_TEXT.split('### Stage `integration`')[1]?.split('\n### ')[0] || ''
assert.ok(integration.includes('- Findings by finder (retained-record evidence, not verified by GitHub): unavailable from this harvester') &&
  !integration.includes('No findings recorded.'))
NODE
[ "$?" -eq 0 ] && ok "older-harvester finder text is unavailable, never not measured" || bad "older-harvester finder text"

echo "==> two stages render their verified class/provenance counts separately"
# Reuse the older-harvester fixture above, then add the new optional field.
# The aggregate alone is deliberately ambiguous: both stages use one key.
node - "$d/trajectory.json" <<'NODE'
const fs = require('node:fs')
const file = process.argv[2]
const t = JSON.parse(fs.readFileSync(file, 'utf8'))
t.findings_by_stage_class_and_provenance = {
  challenge: { 'correctness/original': 3 },
  review: { 'correctness/original': 1, 'design/round:1': 1 }
}
t.findings_by_class_and_provenance = { 'correctness/original': 4, 'design/round:1': 1 }
fs.writeFileSync(file, JSON.stringify(t))
NODE
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 0 ] && ok "exit 0 with stage map" || bad "stage map exit $RC: $ERR"
REPORT_TEXT="$OUT" node -e '
  const text = process.env.REPORT_TEXT
  const section = (stage) => text.split(`### Stage \`${stage}\`\n`)[1]?.split("\n### ")[0] || ""
  if (!section("challenge").includes("correctness / original: 3") ||
      section("challenge").includes("design / round:1") ||
      !section("review").includes("correctness / original: 1") ||
      !section("review").includes("design / round:1: 1") ||
      text.includes("not derivable per stage") ||
      !text.includes("| correctness | original | 4 |")) process.exit(1)
' && ok "stage rows are isolated and the run-wide table remains" || bad "per-stage rendering"
contains "$OUT" "keyed by stage" && bad "new harvester still reports stage gap" || ok "stage gap removed"
contains "$OUT" "  - Round 1: unavailable — the adjudication record exposes no per-finding entries" && ok "override gap retained" || bad "override gap lost"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs" --json
printf '%s' "$OUT" >"$d/report.json"
node - "$d/report.json" <<'NODE'
const report = require(process.argv[2])
const stages = report.measurements.stages
if (stages.find(s => s.stage === 'challenge').findings_by_class_and_provenance[0].count !== 3 ||
    stages.find(s => s.stage === 'review').findings_by_class_and_provenance.length !== 2 ||
    report.unavailable.some(g => g.issue === 'harmon-devkit#779')) process.exit(1)
NODE
[ "$RC" -eq 0 ] && ok "machine form carries stage rows" || bad "machine stage rows exit $RC"

echo "==> partial verified stage counts retain the unavailable-round warning"
node - "$d/trajectory.json" <<'NODE'
const fs = require('node:fs')
const file = process.argv[2]
const t = JSON.parse(fs.readFileSync(file, 'utf8'))
t.provenance_unavailable_rounds = [{ stage: 'review', round: 1 }]
fs.writeFileSync(file, JSON.stringify(t))
NODE
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
contains "$OUT" "unavailable for round(s) 1" &&
    contains "$OUT" "partial verified projection" &&
    contains "$OUT" "  - design / round:1: 1" &&
    ok "partial rows accompany the warning" || bad "partial stage evidence lost"

echo "==> the report names the actual trust root, not just where it came from"
d="$TMPROOT/trustnamed"
scaffold "$d" further-along "body"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs" --trusted-actor-id "$ACTOR"
[ "$RC" -eq 0 ] && ok "exit 0" || bad "expected exit 0, got $RC: $ERR"
contains "$OUT" "actor id(s) $ACTOR" &&
    ok "the trust root names the id, so a pasted retro is auditable" ||
    bad "the trust root is reported without its ids"
contains "$OUT" "supplied on the command line" &&
    bad "the trust root still reports only its provenance" ||
    ok "the unauditable placeholder is gone"

echo "==> an actors file is named alongside its ids"
d="$TMPROOT/trustfile"
scaffold "$d" further-along "body"
COMMENT_ACTOR=555555 set_comments "$d/comments" "$PR" "$d/c1"
echo '{"trusted_actor_ids":[555555,111]}' >"$d/actors.json"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs" --trusted-actors-file "$d/actors.json"
[ "$RC" -eq 0 ] && ok "exit 0" || bad "expected exit 0, got $RC: $ERR"
contains "$OUT" "actor id(s) 111, 555555" &&
    ok "file-supplied ids are normalized, sorted and reported" ||
    bad "file-supplied ids are not in the report"
contains "$OUT" "$d/actors.json" &&
    ok "the actors file is named too" || bad "the actors file source is not reported"

echo "==> the skill gives run-not-found its own provenance wording"
grep -q 'Exit 10, `run-not-found`' ai/skills/universal/retro/SKILL.md &&
    ok "run-not-found has provenance wording of its own" ||
    bad "run-not-found shares the no-run-record provenance wording"
grep -q 'Do not write "there was no run record"' < <(grep -A 6 'Exit 10, `run-not-found`' ai/skills/universal/retro/SKILL.md) &&
    ok "that wording forbids the unestablished absence claim" ||
    bad "the run-not-found wording still permits claiming no run record"
grep -q -- '--stats-script <path>' ai/skills/universal/retro/SKILL.md &&
    ok "--stats-script is documented in the skill, not only in --help" ||
    bad "--stats-script is an undocumented escape hatch"

echo "==> --as-of discloses in the OUTPUT what it does and does not reconstruct"
d="$TMPROOT/asof-scope"
mkdir -p "$d"
make_gh "$d"
ISSUE_NUMBER="$ISSUE" \
    ROUNDS_JSON='[{"stage":"challenge","round":1,"pass_count":1,"finding_count":0,"has_adjudication":true}]' \
    make_trajectory "$FIXTURES/further-along.json" "$d/trajectory.json"
make_stats "$d/stats.mjs" 0 "$d/trajectory.json"
write_file "$d/body" "$POLICY_SECTION"
write_file "$d/c1" "no marker on the PR"
marker_file "$d/i1" run-index run-6001-further-along kickoff issue -
CLOSING="[{\"number\":$ISSUE}]" make_pr_json "$d/pr.json" "$d/body"
set_comments "$d/comments" "$PR" "$d/c1"
set_comments "$d/comments" "$ISSUE" "$d/i1"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs" --as-of 2026-08-25T00:00:00Z
[ "$RC" -eq 0 ] && ok "exit 0 on the linked-issue discovery path" || bad "expected exit 0, got $RC: $ERR"
contains "$OUT" "the run record and its comment evidence only" &&
    ok "the report narrows what --as-of reconstructs" ||
    bad "--as-of still implies it reconstructs everything"
contains "$OUT" "default trust set" &&
    contains "$OUT" "trusts the default allowlist as it is now" &&
    ok "as-of disclosure includes the current trust-set strings" ||
    bad "as-of disclosure omits the current trust root"
contains "$OUT" "linked-issue set" &&
    ok "the linked-issue set is named as current-state in the output, not just the docs" ||
    bad "the un-versioned linked-issue input is not disclosed in the report"
contains "$OUT" "closing references" &&
    ok "the disclosure names where the linked-issue set comes from" ||
    bad "the disclosure does not say what the linked-issue set is"

echo "==> without --as-of no reconstruction is claimed, so no disclaimer is printed"
d="$TMPROOT/noasof"
scaffold "$d" further-along "$POLICY_SECTION"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 0 ] && ok "exit 0" || bad "expected exit 0, got $RC: $ERR"
contains "$OUT" "the run record and its comment evidence only" &&
    bad "an --as-of disclaimer appeared with no --as-of" ||
    ok "the disclaimer is scoped to the flag that needs it"

echo "==> trust-file entries are type-checked, not coerced (§5 proves the harvester agrees)"
d="$TMPROOT/trustcoerce"
scaffold "$d" further-along "body"
for bad_entry in 'true' '"555"' '1.5' '0'; do
    printf '{"trusted_actor_ids":[%s]}' "$bad_entry" >"$d/actors.json"
    GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
        run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs" --trusted-actors-file "$d/actors.json"
    [ "$RC" -eq 2 ] && contains "$ERR" "must be JSON integers" &&
        ok "a $bad_entry entry is rejected" || bad "a $bad_entry entry gave $RC: $ERR"
done
printf '{"trusted_actor_ids":[%s]}' "$ACTOR" >"$d/actors.json"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs" --trusted-actors-file "$d/actors.json"
[ "$RC" -eq 0 ] && ok "a genuine JSON integer is still accepted" || bad "expected exit 0, got $RC: $ERR"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs" --trusted-actor-id "$ACTOR"
[ "$RC" -eq 0 ] && ok "command-line ids stay coerced from argv strings, as the harvester does" ||
    bad "a valid --trusted-actor-id was rejected: $ERR"

echo "==> only run-index, run-record and evidence markers participate in discovery"
d="$TMPROOT/kinds"
scaffold "$d" further-along "body"
marker_file "$d/bogus" example run-6001-further-along challenge pr -
set_comments "$d/comments" "$PR" "$d/bogus"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
contains "$OUT" "run-6001-further-along" &&
    bad "devflow:example selected a run" || ok "a non-canonical kind never names a run"
contains "$ERR" 'kind "example" is not run-index, run-record or evidence' &&
    ok "the malformed marker is reported with its reason" || bad "the malformed marker was dropped silently"

echo "==> a canonical kind missing required fields is malformed, not evidence"
d="$TMPROOT/fields"
scaffold "$d" further-along "body"
printf '<!-- devflow:evidence v2 run_id=run-6001-further-along seq=1 -->\n' >"$d/short"
set_comments "$d/comments" "$PR" "$d/short"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 11 ] && contains "$ERR" "missing required marker field stage" &&
    ok "a marker without stage/dest/round is refused by name" ||
    bad "an incomplete marker participated in discovery, got $RC: $ERR"
printf '<!-- devflow:evidence v2 run_id=r stage=nonsense dest=pr round=- seq=1 -->\n' >"$d/badstage"
set_comments "$d/comments" "$PR" "$d/badstage"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 11 ] && contains "$ERR" 'stage "nonsense" is not a run stage' &&
    ok "a marker with an unknown stage is refused by name" || bad "got $RC: $ERR"

echo "==> a TRUSTED actor's malformed marker is corrupted evidence, not absence"
d="$TMPROOT/malformed-trusted"
scaffold "$d" further-along "body"
marker_file "$d/bogus" example some-run challenge pr -
set_comments "$d/comments" "$PR" "$d/bogus"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 11 ] &&
    ok "a trusted actor's unparseable marker is indeterminate, never 'no run record'" ||
    bad "a trusted actor's corrupted evidence read as absence, got $RC"
contains "$ERR" "corrupted evidence rather than absence" &&
    ok "the reason says why it is not absence" || bad "the corrupted-evidence reasoning is missing"

echo "==> an UNTRUSTED author's malformed marker is still noise"
d="$TMPROOT/malformed-untrusted"
scaffold "$d" further-along "body"
marker_file "$d/bogus" example some-run challenge pr -
COMMENT_ACTOR=888888 set_comments "$d/comments" "$PR" "$d/bogus"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 10 ] &&
    ok "noise from an untrusted author stays exit 10" ||
    bad "an untrusted author's malformed marker was treated as corrupted evidence, got $RC"
contains "$ERR" "from an untrusted author" &&
    ok "the report distinguishes whose malformed marker it was" ||
    bad "the malformed-marker report does not name the author's trust"

echo "==> --run with no --pr reads the disclosure off the run's OWN bound PR"
d="$TMPROOT/runonly-policy"
mkdir -p "$d"
make_gh "$d"
ISSUE_NUMBER="$ISSUE" \
    ROUNDS_JSON='[{"stage":"challenge","round":1,"pass_count":1,"finding_count":1,"has_adjudication":true}]' \
    make_trajectory "$FIXTURES/further-along.json" "$d/trajectory.json"
make_stats "$d/stats.mjs" 0 "$d/trajectory.json"
write_file "$d/body" "$POLICY_SECTION"
make_pr_json "$d/pr.json" "$d/body"
GH_LOG="$d/gh.log" GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --run run-6001-further-along --stats-script "$d/stats.mjs"
[ "$RC" -eq 0 ] && ok "exit 0" || bad "expected exit 0, got $RC: $ERR"
contains "$OUT" "- Rounds spent: 1 / cap 3 (disclosed, unverified)" &&
    ok "a --run-only report still measures rounds against the disclosed cap" ||
    bad "a --run-only report lost its rounds-versus-cap measurement"
contains "$OUT" "PR binding: bound to PR #$PR" &&
    ok "the binding comes from the run record itself" || bad "the record's own PR binding was not used"
contains "$(cat "$d/gh.log")" "pr view $PR" &&
    ok "the run's own PR was fetched for its disclosure" || bad "the bound PR was never fetched"

echo "==> a --run-only report survives an unreadable bound PR"
d="$TMPROOT/runonly-prfail"
mkdir -p "$d/bin"
cat >"$d/bin/gh" <<'FAILGH'
#!/usr/bin/env bash
case "${1:-}" in
pr) echo "gh stub: PR unreadable" >&2; exit 1 ;;
*) echo '[[]]' ;;
esac
FAILGH
chmod +x "$d/bin/gh"
ISSUE_NUMBER="$ISSUE" make_trajectory "$FIXTURES/further-along.json" "$d/trajectory.json"
make_stats "$d/stats.mjs" 0 "$d/trajectory.json"
run_report "$d" --repo o/r --run run-6001-further-along --stats-script "$d/stats.mjs"
[ "$RC" -eq 0 ] && ok "an unreadable bound PR degrades rather than failing the report" ||
    bad "expected exit 0, got $RC: $ERR"
contains "$OUT" "Caps unknown" &&
    ok "the caps fall back to unknown" || bad "the caps were not reported unknown"
contains "$ERR" "could not read PR #$PR for its policy disclosure" &&
    ok "the degradation is stated, not silent" || bad "the failed PR read was silent"

echo "==> linked issues are scanned for anomalies even when the PR names the run"
d="$TMPROOT/scanboth"
mkdir -p "$d"
make_gh "$d"
ISSUE_NUMBER="$ISSUE" \
    ROUNDS_JSON='[{"stage":"challenge","round":1,"pass_count":1,"finding_count":0,"has_adjudication":true}]' \
    make_trajectory "$FIXTURES/further-along.json" "$d/trajectory.json"
make_stats "$d/stats.mjs" 0 "$d/trajectory.json"
write_file "$d/body" "body"
marker_file "$d/c1" evidence run-6001-further-along challenge pr -
marker_file "$d/i1" evidence run-a-redirect challenge issue 1
CLOSING="[{\"number\":$ISSUE}]" make_pr_json "$d/pr.json" "$d/body"
set_comments "$d/comments" "$PR" "$d/c1"
COMMENT_ACTOR=777777 set_comments "$d/comments" "$ISSUE" "$d/i1"
GH_LOG="$d/gh.log" GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 0 ] && contains "$OUT" 'run `run-6001-further-along`' &&
    ok "the PR's own run is still the one selected" || bad "expected the PR run, got $RC: $ERR"
contains "$(cat "$d/gh.log")" "repos/o/r/issues/$ISSUE/comments" &&
    ok "the linked issue was scanned despite the PR already naming a run" ||
    bad "the linked issue was skipped, so its anomalies went unseen"
contains "$OUT" "Untrusted evidence markers ignored during discovery: 1" &&
    ok "the redirect marker on the linked issue reaches the integrity count" ||
    bad "an anomaly on the authoritative issue was invisible"
contains "$OUT" "run-a-redirect" &&
    ok "the ignored marker names the run it tried to redirect to" ||
    bad "the ignored marker is unidentified"

echo "==> the skill separates the two exit-10 fallbacks and gates issue filing"
grep -q '| 10 · `no-run-record` |' ai/skills/universal/retro/SKILL.md &&
    ok "no-run-record has its own exit-table row" || bad "the exit-10 row still conflates two cases"
grep -q '| 10 · `run-not-found` |' ai/skills/universal/retro/SKILL.md &&
    ok "run-not-found has its own exit-table row" || bad "run-not-found has no row of its own"
grep -q 'do \*\*not\*\* say the session has no run record' < <(grep -A 1 '| 10 · `run-not-found` |' ai/skills/universal/retro/SKILL.md) &&
    ok "the run-not-found row forbids the unestablished absence claim" ||
    bad "the run-not-found row still permits claiming no run record"
grep -q 'do not create it unless asked' < <(grep -A 1 '| 11 | evidence exists' ai/skills/universal/retro/SKILL.md) &&
    ok "exit 11 drafts the follow-up rather than filing it unbidden" ||
    bad "exit 11 still orders an unrequested GitHub write"

# ---------------------------------------------------------------------------
# 4. Harvester failure modes and usage
# ---------------------------------------------------------------------------

echo "==> a harvester that reports the run indeterminate exits 11 and renders nothing"
d="$TMPROOT/indet"
scaffold "$d" further-along "body"
make_stats "$d/stats.mjs" 3
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 11 ] && ok "exit 11" || bad "expected exit 11, got $RC: $ERR"
[ -z "$OUT" ] && ok "nothing is rendered" || bad "an indeterminate harvest rendered a report"
contains "$ERR" "indeterminate" && ok "the reason names indeterminacy" || bad "stderr does not say indeterminate"

echo "==> run-not-found after a TRUSTED marker is deleted-entry tampering, not absence"
d="$TMPROOT/notfound"
scaffold "$d" further-along "body"
make_stats "$d/stats.mjs" 1
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 11 ] && ok "exit 11" || bad "expected exit 11, got $RC: $ERR"
contains "$ERR" "deleted-entry tampering, never a run that did not happen" &&
    ok "the evidence contract's wording is quoted back" || bad "the deleted-entry case is not named"

echo "==> run-not-found for an unverified --run id is still a plain fallback"
d="$TMPROOT/notfound-explicit"
scaffold "$d" further-along "body"
make_stats "$d/stats.mjs" 1
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --run made-up --stats-script "$d/stats.mjs"
[ "$RC" -eq 10 ] && contains "$ERR" "run-not-found" &&
    ok "exit 10 naming run-not-found" || bad "expected exit 10 / run-not-found, got $RC: $ERR"

echo "==> record-missing for an explicit --run remains authenticated and indeterminate"
d="$TMPROOT/record-missing-explicit"
scaffold "$d" further-along "body"
printf '%s\n' '{"status":"record-missing","run_id":"made-up"}' >"$d/record-missing.json"
make_stats "$d/stats.mjs" 1 "$d/record-missing.json"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --run made-up --record-dir "$d" --stats-script "$d/stats.mjs"
[ "$RC" -eq 11 ] && contains "$ERR" "record-missing" && contains "$ERR" "Authenticated evidence exists" &&
    ok "exit 11 preserves structured record-missing" || bad "expected exit 11 / record-missing, got $RC: $ERR"

echo "==> a --run id containing 'record-missing' is classified only by structured stdout"
d="$TMPROOT/notfound-explicit-collision"
scaffold "$d" further-along "body"
# The diagnostic echoes the run id; only the explicit stdout status proves
# absence, regardless of a record-missing substring in stderr.
cat >"$d/stats.mjs" <<'STATS_MJS'
#!/usr/bin/env node
process.stdout.write(JSON.stringify({status: 'run-not-found', run_id: 'run-804-record-missing'}))
process.stderr.write('dev-flow-stats: run "run-804-record-missing" not found (searched every issue run record in o/r)\n')
process.exitCode = 1
STATS_MJS
chmod +x "$d/stats.mjs"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --run run-804-record-missing --stats-script "$d/stats.mjs"
[ "$RC" -eq 10 ] && contains "$ERR" "run-not-found" &&
    ok "a stderr substring cannot override structured run-not-found" ||
    bad "expected exit 10 / run-not-found (stderr-substring collision), got $RC: $ERR"

echo "==> a harvester crash is an operational error, never a silent fallback"
d="$TMPROOT/crash"
scaffold "$d" further-along "body"
make_stats "$d/stats.mjs" 2
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 1 ] && ok "exit 1" || bad "expected exit 1, got $RC: $ERR"

echo "==> usage errors exit 2"
d="$TMPROOT/usage"
mkdir -p "$d"
make_gh "$d"
run_report "$d" --repo o/r
[ "$RC" -eq 2 ] && ok "--pr or --run is required" || bad "expected exit 2, got $RC"
run_report "$d" --repo not-a-slug --pr 1
[ "$RC" -eq 2 ] && ok "--repo must be owner/repo" || bad "expected exit 2, got $RC"
run_report "$d" --repo o/r --pr "$PR" --stats-script "$TMPROOT/absent.mjs"
[ "$RC" -eq 2 ] && ok "--stats-script must exist" || bad "expected exit 2, got $RC"
run_report "$d" --repo o/r --pr "$PR" --trusted-actor-id nope
[ "$RC" -eq 2 ] && ok "--trusted-actor-id must be a positive integer" || bad "expected exit 2, got $RC"
echo '{"nope":[]}' >"$d/actors.json"
run_report "$d" --repo o/r --pr "$PR" --trusted-actors-file "$d/actors.json"
[ "$RC" -eq 2 ] && ok "--trusted-actors-file must carry trusted_actor_ids" || bad "expected exit 2, got $RC"

echo "==> --trusted-actors-file widens the discovery trust root too"
d="$TMPROOT/actorsfile"
scaffold "$d" further-along "body"
COMMENT_ACTOR=555555 set_comments "$d/comments" "$PR" "$d/c1"
echo '{"trusted_actor_ids":[555555]}' >"$d/actors.json"
STATS_LOG="$d/stats.log" GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs" --trusted-actors-file "$d/actors.json"
[ "$RC" -eq 0 ] && ok "a file-supplied id gates discovery, not just the harvester" ||
    bad "expected exit 0, got $RC: $ERR"
contains "$(cat "$d/stats.log")" "--trusted-actors-file" &&
    ok "the file is passed through to the harvester as well" || bad "the actors file did not reach the harvester"

echo "==> the harvester is invoked with an explicit --repo-root (integration Codex cycle 1, fixed remediation 1/6)"
d="$TMPROOT/repo-root-threaded"
scaffold "$d" further-along "body"
STATS_LOG="$d/stats.log" GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 0 ] && ok "exit 0" || bad "expected exit 0, got $RC: $ERR"
contains "$(cat "$d/stats.log")" "--repo-root" &&
    ok "the resolved repository root is passed through explicitly, not left to the harvester's own default" ||
    bad "harvestTrajectory did not pass --repo-root to the spawned harvester"

# ---------------------------------------------------------------------------
# 5. The real harvester: contract, discovery and trust agreement
# ---------------------------------------------------------------------------
#
# #663 (PR #751) merged on 2026-09-05, so ai/skills/universal/retro/assets/dev-flow-stats.mjs is on `main` and
# these run for real — the skip-when-absent guard is gone deliberately. Its
# absence is now a FAILURE, not a skip: this asset's whole evidence path runs
# through that script, and a silent skip would let its removal pass unnoticed.

echo "==> the real harvester is present"
[ -f "$REAL_STATS" ] &&
    ok "ai/skills/universal/retro/assets/dev-flow-stats.mjs is in the checkout" ||
    bad "ai/skills/universal/retro/assets/dev-flow-stats.mjs is missing — the evidence path this asset exists to drive cannot run"

# A gh stub permissive enough for the real harvester's own API walk: the
# comments endpoint answers from $GH_COMMENTS_DIR, `pr view` from $GH_PR_JSON,
# and every other endpoint returns an empty page set so discoverAllRuns simply
# finds nothing rather than erroring.
make_permissive_gh() {
    mkdir -p "$1/bin"
    cat >"$1/bin/gh" <<'REAL_GH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"${GH_LOG:-/dev/null}"
case "${1:-}" in
pr)
    cat "$GH_PR_JSON"
    ;;
api)
    has_slurp=0
    has_jq_or_template=0
    for a in "$@"; do
        case "$a" in
        --slurp) has_slurp=1 ;;
        --jq | -q | --jq=* | -q=* | --template | -t | --template=* | -t=*) has_jq_or_template=1 ;;
        esac
    done
    if [ "$has_slurp" -eq 1 ] && [ "$has_jq_or_template" -eq 1 ]; then
        echo 'cannot use `--slurp` with `--jq` or `--template`' >&2
        exit 1
    fi
    case "$*" in
    */issues\?state=all*)
        if [ -f "${GH_ISSUES_JSON:-/nonexistent}" ]; then
            cat "$GH_ISSUES_JSON"
        else
            echo '[[]]'
        fi
        ;;
    */issues/*/comments*)
        n="$(printf '%s\n' "$*" | sed -n 's|.*/issues/\([0-9]*\)/comments.*|\1|p')"
        file="${GH_COMMENTS_DIR:-/nonexistent}/$n.json"
        if [ -f "$file" ]; then cat "$file"; else echo '[[]]'; fi
        ;;
    */issues/[0-9]*)
        n="$(printf '%s\n' "$*" | sed -n 's|.*/issues/\([0-9]*\).*$|\1|p')"
        printf '{"number":%s,"pull_request":null}\n' "$n"
        ;;
    *--slurp*) echo '[]' ;;
    *) echo '[]' ;;
    esac
    ;;
*)
    echo '[]'
    ;;
esac
REAL_GH
    chmod +x "$1/bin/gh"
}

echo "==> the real harvester accepts the exact flag set this asset sends"
d="$TMPROOT/contract"
make_permissive_gh "$d"
RC=0
PATH="$d/bin:$PATH" node "$REAL_STATS" --repo o/r --run no-such-run --json \
    --trusted-actor-id 1 --as-of 2026-01-01T00:00:00Z >/dev/null 2>"$d/stderr" || RC=$?
[ "$RC" -eq 2 ] &&
    bad "the harvester rejected this asset's flag set as a usage error: $(cat "$d/stderr")" ||
    ok "the flag set parses (exit $RC, not a usage error)"

echo "==> --record-dir is passed through to the harvester unchanged"
d="$TMPROOT/record-dir-passthrough"
scaffold "$d" further-along "body"
mkdir -p "$d/records"
STATS_LOG="$d/stats.log" GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs" --record-dir "$d/records"
[ "$RC" -eq 0 ] && contains "$(cat "$d/stats.log")" "--record-dir $d/records" &&
    ok "the local record directory reaches the harvester" ||
    bad "--record-dir was not passed through unchanged: rc=$RC, log=$(cat "$d/stats.log"), err=$ERR"

echo "==> evidence-only harvester output is reported without fabricating a trajectory"
d="$TMPROOT/evidence-only"
scaffold "$d" further-along "body"
printf '%s\n' '{"status":"evidence-only","run_id":"run-6001-further-along","issue":6001,"marker_facts":[{"stage":"review","destination":"issue","round":1,"sequence":1}],"untrusted_marker_facts":[{"stage":"review","destination":"issue","round":2,"sequence":2}],"legacy_also_present":true}' >"$d/evidence-only.json"
make_stats "$d/stats.mjs" 0 "$d/evidence-only.json"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs" --json
[ "$RC" -eq 0 ] && printf '%s' "$OUT" | jq -e --argjson pr "$PR" '.status == "evidence-only" and .marker_facts[0].stage == "review" and .untrusted_marker_facts[0].round == 2 and .legacy_also_present == true and .source.pr_binding == ("bound to PR #" + ($pr | tostring))' >/dev/null &&
    ok "the report preserves authenticated marker facts and stops before trajectory measurement" ||
    bad "evidence-only output was not preserved: rc=$RC, out=$OUT, err=$ERR"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 0 ] && contains "$OUT" 'Untrusted marker facts' && contains "$OUT" '"round":2' && contains "$OUT" 'Legacy also present: `true`' && contains "$OUT" "PR binding: bound to PR #$PR" &&
    ok "the text report preserves untrusted marker anomaly facts" ||
    bad "evidence-only text output dropped untrusted marker facts: rc=$RC, out=$OUT, err=$ERR"

echo "==> evidence-only Markdown discloses the actual default or explicit trust source"
mkdir -p "$d/repo/nested"
printf '{"trusted_orchestrator_actor_ids":[%s]}' "$ACTOR" >"$d/remote-registry.json"
run_registry_report "$d"
[ "$RC" -eq 0 ] && contains "$OUT" "- Trust source:" &&
    contains "$OUT" "o/r@trunk (aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa)" &&
    ok "evidence-only text includes the remote registry repo/ref/blob source" ||
    bad "evidence-only registry source missing: rc=$RC, err=$ERR, out=$OUT"
run_registry_report "$d" --trusted-actor-id "$ACTOR"
[ "$RC" -eq 0 ] && contains "$OUT" "- Trust source: actor id(s) $ACTOR from explicit flags" &&
    ! contains "$OUT" "o/r@trunk" &&
    ok "evidence-only text includes explicit flags without claiming a registry source" ||
    bad "evidence-only explicit source missing or inaccurate: rc=$RC, err=$ERR, out=$OUT"

echo "==> an explicitly selected evidence-only run discloses that it is unbound"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --run run-6001-further-along --stats-script "$d/stats.mjs" --json
[ "$RC" -eq 0 ] && printf '%s' "$OUT" | jq -e '.source.pr_binding | startswith("unbound")' >/dev/null &&
    ok "the absent evidence-only PR binding is disclosed" ||
    bad "an unbound evidence-only run claimed a binding: rc=$RC, out=$OUT, err=$ERR"

echo "==> evidence-only output rejects a retained binding to another PR"
jq --argjson pr "$((PR + 1))" '.pr_binding = {number:$pr}' "$d/evidence-only.json" >"$d/evidence-only-bound.json"
make_stats "$d/stats.mjs" 0 "$d/evidence-only-bound.json"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --run run-6001-further-along --stats-script "$d/stats.mjs"
[ "$RC" -eq 11 ] && contains "$ERR" "bound to PR #$((PR + 1)), not the requested #$PR" &&
    ok "the retained evidence-only PR binding is authoritative" ||
    bad "a differently-bound evidence-only run was accepted: rc=$RC, out=$OUT, err=$ERR"

echo "==> evidence-only Markdown folds a newline-bearing run id"
newline_run_id=$'run-6001\ninjected-heading'
jq --arg run "$newline_run_id" '.run_id = $run | del(.pr_binding)' "$d/evidence-only.json" >"$d/evidence-only-newline.json"
make_stats "$d/stats.mjs" 0 "$d/evidence-only-newline.json"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --run "$newline_run_id" --stats-script "$d/stats.mjs"
[ "$RC" -eq 0 ] && [ "$(printf '%s\n' "$OUT" | sed -n '1p')" = '## Run evidence — run `run-6001 injected-heading`' ] &&
    ok "the evidence-only heading neutralizes embedded newlines" ||
    bad "a newline-bearing run id broke the Markdown heading: rc=$RC, out=$OUT, err=$ERR"

echo "==> discovery accepts the review skill's evidence-marker grammar"
d="$TMPROOT/evidence-marker-grammar"
scaffold "$d" further-along "body"
evidence_marker_file "$d/c1" run-6001-further-along challenge pr -
set_comments "$d/comments" "$PR" "$d/c1"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 0 ] && contains "$OUT" 'run-6001-further-along' &&
    ok "the writer grammar selects the run" ||
    bad "the writer grammar was not discovered: rc=$RC, err=$ERR"

echo "==> discovery rejects marker destinations that disagree with the fetched endpoint"
d="$TMPROOT/evidence-marker-wrong-endpoint"
scaffold "$d" further-along "body"
evidence_marker_file "$d/c1" run-6001-further-along review issue 1
set_comments "$d/comments" "$PR" "$d/c1"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 11 ] && contains "$ERR" 'marker destination issue does not match PR' &&
    ok "a PR comment cannot claim an issue destination" ||
    bad "the PR endpoint mismatch was accepted or hidden: rc=$RC, err=$ERR"

write_file "$d/c1" "no marker"
marker_file "$d/i1" evidence run-6001-further-along integration pr -
set_comments "$d/comments" "$PR" "$d/c1"
set_comments "$d/comments" "$ISSUE" "$d/i1"
CLOSING="[{\"number\":$ISSUE}]" make_pr_json "$d/pr.json" "$d/body"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 11 ] && contains "$ERR" 'marker destination pr does not match issue' &&
    ok "an issue comment cannot claim a PR destination" ||
    bad "the issue endpoint mismatch was accepted or hidden: rc=$RC, err=$ERR"

echo "==> current evidence markers reject trailing content and invalid destination/round pairs"
d="$TMPROOT/evidence-marker-strict"
scaffold "$d" further-along "body"
write_file "$d/c1" '<!-- dev-flow-v2-evidence: {"run_id":"run-6001-further-along","stage":"review","round":1,"sequence":1,"destination":"issue"} --> trailing'
set_comments "$d/comments" "$PR" "$d/c1"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 11 ] && contains "$ERR" 'trailing content or an invalid payload' &&
    ok "trailing marker bytes are trusted malformed evidence" ||
    bad "trailing marker content was accepted or hidden: rc=$RC, err=$ERR"
for pair in 'issue null' 'pr 1'; do
    destination="${pair%% *}"
    round="${pair##* }"
    write_file "$d/c1" "<!-- dev-flow-v2-evidence: {\"run_id\":\"run-6001-further-along\",\"stage\":\"review\",\"round\":$round,\"sequence\":1,\"destination\":\"$destination\"} -->"
    set_comments "$d/comments" "$PR" "$d/c1"
    GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
        run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
    [ "$RC" -eq 11 ] && contains "$ERR" 'destination and round do not form' ||
        bad "invalid $destination/$round marker pair was accepted or hidden: rc=$RC, err=$ERR"
done
ok "both invalid destination/round combinations are rejected"

echo "==> non-canonical dev-flow-v2 evidence markers are surfaced as malformed/integrity findings (#1422)"
d="$TMPROOT/noncanonical-evidence-marker"
scaffold "$d" further-along "$POLICY_SECTION"
write_file "$d/c1" "no marker"
write_file "$d/i1" '<!-- dev-flow-v2 evidence run=classification-1444-d1446 stage=challenge round=1 destination=issue sequence=1 -->'
set_comments "$d/comments" "$PR" "$d/c1"
set_comments "$d/comments" "$ISSUE" "$d/i1"
CLOSING="[{\"number\":$ISSUE}]" make_pr_json "$d/pr.json" "$d/body"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 11 ] && contains "$ERR" 'non-canonical dev-flow-v2 evidence marker' &&
    ! contains "$ERR" 'no-run-record' &&
    ok "a trusted non-canonical dev-flow-v2 evidence marker is indeterminate (exit 11), never silent no-run-record" ||
    bad "non-canonical dev-flow-v2 evidence marker was silently ignored: rc=$RC, err=$ERR"
evidence_marker_file "$d/c1" run-6001-further-along challenge pr -
set_comments "$d/comments" "$PR" "$d/c1"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs" --json
[ "$RC" -eq 0 ] && printf '%s' "$OUT" | jq -e '.source.malformed_markers | length == 1 and .[0].reason == "non-canonical dev-flow-v2 evidence marker (expected <!-- dev-flow-v2-evidence: {...} -->)"' >/dev/null &&
    ok "a non-canonical marker alongside a valid run is reported in source.malformed_markers" ||
    bad "non-canonical marker was not surfaced in source.malformed_markers: rc=$RC, out=$OUT, err=$ERR"
write_file "$d/i1" '<!-- dev-flow-v2-evidence-checklist: document evidence retention -->'
set_comments "$d/comments" "$ISSUE" "$d/i1"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs" --json
[ "$RC" -eq 0 ] && printf '%s' "$OUT" | jq -e '.source.malformed_markers | length == 0' >/dev/null &&
    ok "a hyphenated longer comment identifier is ignored, not classified as a malformed evidence marker" ||
    bad "hyphenated longer comment identifier was misclassified as malformed: rc=$RC, out=$OUT, err=$ERR"
write_file "$d/i1" $'<!-- dev-flow-v2 evidence\nrun=classification-1444-d1446 stage=challenge round=1 -->'
set_comments "$d/comments" "$ISSUE" "$d/i1"
evidence_marker_file "$d/c1" run-6001-further-along challenge pr -
set_comments "$d/comments" "$PR" "$d/c1"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs" --json
[ "$RC" -eq 0 ] && printf '%s' "$OUT" | jq -e '.source.malformed_markers | length == 1' >/dev/null &&
    ok "a non-canonical marker whose prefix is followed by a newline is still surfaced as malformed" ||
    bad "non-canonical marker followed by a newline was not surfaced: rc=$RC, out=$OUT, err=$ERR"

echo "==> the asset auto-discovers and INVOKES the real harvester, no --stats-script"
d="$TMPROOT/realpath"
mkdir -p "$d"
make_permissive_gh "$d"
write_file "$d/body" "$POLICY_SECTION"
marker_file "$d/c1" evidence run-6001-further-along challenge pr -
make_pr_json "$d/pr.json" "$d/body"
set_comments "$d/comments" "$PR" "$d/c1"
RC=0
OUT="$(PATH="$d/bin:$PATH" GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    node "$REPORT" --repo o/r --pr "$PR" --trusted-actor-id "$ACTOR" 2>"$d/stderr")" || RC=$?
ERR="$(cat "$d/stderr")"
# 12 would mean the harvester was never found; 2 a usage error. 11 is the
# correct end-to-end answer: a trusted marker named a run the REAL harvester
# cannot find in the stubbed repo, which is the deleted-entry case.
[ "$RC" -ne 12 ] &&
    ok "the real ai/skills/universal/retro/assets/dev-flow-stats.mjs is resolved from the git top level" ||
    bad "the asset did not find the harvester now on main: $ERR"
[ "$RC" -eq 11 ] && contains "$ERR" "deleted-entry tampering" &&
    ok "the real harvester ran and its exit code was mapped end to end" ||
    bad "expected exit 11 from the real harvester's run-not-found, got $RC: $ERR"

echo "==> both dev-flow-stats.mjs and retro-run-report.mjs exit 0 on a valid fixture run under a gh 2.98 stub that rejects --slurp with --jq or --template (#1422, #1199)"
d="$TMPROOT/gh298-e2e"
mkdir -p "$d"
make_permissive_gh "$d"
for bad_flag in '--jq .[]' '--template {{.}}'; do
    RC=0
    # shellcheck disable=SC2086
    OUT="$("$d/bin/gh" api --paginate --slurp repos/o/r/issues $bad_flag 2>&1)" || RC=$?
    [ "$RC" -ne 0 ] && contains "$OUT" 'cannot use `--slurp` with `--jq` or `--template`' ||
        bad "stub gh did not reject --slurp with $bad_flag: rc=$RC, out=$OUT"
done
ok "PATH-shimmed gh stub rejects --slurp combined with --jq or --template"
write_file "$d/body" "$POLICY_SECTION"
printf '[[{"number":%s,"pull_request":null}]]\n' "$ISSUE" >"$d/issues.json"
evidence_marker_file "$d/i1" classification-1444-d6001 challenge issue 1
set_comments "$d/comments" "$PR"
set_comments "$d/comments" "$ISSUE" "$d/i1"
CLOSING="[{\"number\":$ISSUE}]" make_pr_json "$d/pr.json" "$d/body"
RC=0
OUT="$(PATH="$d/bin:$PATH" GH_ISSUES_JSON="$d/issues.json" GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    node "$REAL_STATS" --repo o/r --run classification-1444-d6001 --trusted-actor-id "$ACTOR" --as-of 2026-12-31T23:59:59Z --json 2>"$d/stats.err")" || RC=$?
[ "$RC" -eq 0 ] && printf '%s' "$OUT" | jq -e '.status == "evidence-only" and .run_id == "classification-1444-d6001"' >/dev/null &&
    ok "dev-flow-stats.mjs exits 0 on a valid fixture run under the gh 2.98 stub" ||
    bad "dev-flow-stats.mjs failed under the gh 2.98 stub: rc=$RC, err=$(cat "$d/stats.err"), out=$OUT"
RC=0
OUT="$(PATH="$d/bin:$PATH" GH_ISSUES_JSON="$d/issues.json" GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    node "$REPORT" --repo o/r --pr "$PR" --trusted-actor-id "$ACTOR" --json 2>"$d/report.err")" || RC=$?
[ "$RC" -eq 0 ] && printf '%s' "$OUT" | jq -e '.status == "evidence-only" and .run_id == "classification-1444-d6001"' >/dev/null &&
    ok "retro-run-report.mjs exits 0 on a valid fixture run with the real harvester under the gh 2.98 stub" ||
    bad "retro-run-report.mjs failed under the gh 2.98 stub: rc=$RC, err=$(cat "$d/report.err"), out=$OUT"

echo "==> retained remediation pushes reach the report through the real loader"
d="$TMPROOT/retained-remediation"
make_permissive_gh "$d"
# This retained run binds to the fixture PR; its issue-detail lookup must agree.
node - "$d/bin/gh" <<'NODE_STUB'
const fs = require('node:fs'), file = process.argv[2]
fs.writeFileSync(file, fs.readFileSync(file, 'utf8').replace('"pull_request":null', '"pull_request":{}'))
NODE_STUB
write_file "$d/body" "$POLICY_SECTION"
printf '[[{"number":%s,"pull_request":null}]]\n' "$ISSUE" >"$d/issues.json"
evidence_marker_file "$d/i1" run-retained-remediation integration issue 1
set_comments "$d/comments" "$ISSUE" "$d/i1"
set_comments "$d/comments" "$PR"
CLOSING="[{\"number\":$ISSUE}]" make_pr_json "$d/pr.json" "$d/body"
node --input-type=module - "$REAL_STATS" "$d" "$ACTOR" <<'NODE'
import { readFileSync, writeFileSync, mkdirSync } from 'node:fs'
const [asset, dir, actor] = process.argv.slice(2)
const { entryDigest, GENESIS, payloadDigest } = await import(asset)
const chain = entries => {
  let prev = GENESIS
  return entries.map((entry, seq) => {
    const { remediation, ...content } = entry
    const digest = entryDigest(content, prev)
    const result = { ...entry, seq, digest, prev_digest: prev }
    prev = digest
    return result
  })
}
const run_id = 'run-retained-remediation', at = '2026-09-01T00:00:00Z'
const marker = { run_id, stage: 'integration', round: 1, sequence: 1, destination: 'issue' }
const comment = JSON.parse(readFileSync(`${dir}/comments/664.json`))[0][0]
const evidence = { id: String(comment.id), author_actor_id: Number(actor), login: comment.user.login,
  digest: payloadDigest(comment.body), marker }
const stages = ['kickoff', 'claim', 'implement', 'verify', 'review', 'security', 'integration', 'implement', 'integration']
const run = { schema: 2, run_id, initiated_by: 'human', started_at: at,
  stage_transitions: chain(stages.map((stage, index) => ({ stage, entered_at: at,
    ...(index < stages.length - 1 ? { exit: 'fixture transition' } : {}),
    ...(index === stages.length - 1 ? { remediation: { head: 'a'.repeat(40), findings: ['integration-r1-codex-cloud-1'] } } : {}) }))),
  receipts: [{ kind: "transition", stage: "integration" }, { kind: "pass", file: "integration-r1" }],
  interventions: [], escaped_defects: chain([{ at, introducing_pr: 123, missed_stage: 'challenge', finder: 'codex-cli', class: 'stale-cache' }]),
  settlements: [], outcome: null, pr: { number: 634, url: "https://github.com/o/r/pull/634" }, promotion: null,
  evidence_comments: [evidence], evidence_registrations: chain([{ id: evidence.id,
    author_actor_id: evidence.author_actor_id, login: evidence.login, payload_digest: evidence.digest,
    marker, registered_at: at }]), pr_bindings: chain([{ number: 634, url: "https://github.com/o/r/pull/634", bound_at: at }]), outcome_transitions: [] }
mkdirSync(`${dir}/records/${run_id}`, { recursive: true })
writeFileSync(`${dir}/records/${run_id}/run.json`, JSON.stringify(run))
const envelope = JSON.parse(readFileSync('ai/schemas/fixtures/result.integrator.schema/valid/verdict-findings.json'))
envelope.run.run_id = run_id
mkdirSync(`${dir}/records/${run_id}/passes`)
writeFileSync(`${dir}/records/${run_id}/passes/integration-r1.json`, JSON.stringify(envelope))
NODE
GH_ISSUES_JSON="$d/issues.json" GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --run run-retained-remediation --record-dir "$d/records" --as-of 2026-12-01T00:00:00Z
[ "$RC" -eq 0 ] && contains "$OUT" 'Remediation pushes: 1 / cap 4 (disclosed, unverified)' &&
    ok "real retained-record remediation count reaches the current-harvester report" ||
    bad "retained remediation count missing: $RC $ERR $OUT"

contains "$OUT" 'Escaped defect from PR #123 · missed stage: challenge · finder: codex-cli · class: stale-cache' &&
    contains "$OUT" 'recorded at 2026-09-01T00:00:00Z' &&
    contains "$OUT" 'selected through 2026-12-01T00:00:00Z' &&
    ok "retained attribution reaches Markdown independently of the integration pass" ||
    bad "escape attribution missing: $RC $ERR $OUT"

echo "==> the real harvester rejects the trust-file entries this asset now rejects"
d="$TMPROOT/trustagree"
make_permissive_gh "$d"
for bad_entry in 'true' '"555"'; do
    printf '{"trusted_actor_ids":[%s]}' "$bad_entry" >"$d/actors.json"
    RC=0
    PATH="$d/bin:$PATH" node "$REAL_STATS" --repo o/r --run x --json \
        --trusted-actors-file "$d/actors.json" >/dev/null 2>"$d/stderr" || RC=$?
    [ "$RC" -eq 2 ] &&
        ok "the harvester also rejects a $bad_entry entry — the two trust sets agree" ||
        bad "the harvester accepted $bad_entry (exit $RC) where this asset rejects it: the trust sets diverge"
done

# ---------------------------------------------------------------------------
# 6. Seam guard: the renderer's own published policy line
# ---------------------------------------------------------------------------
#
# The caps in the report are parsed out of the section
# ai/skills/universal/dev-flow-support/assets/render-dev-flow.mjs publishes into the PR body. Binding that parse to
# the renderer's OWN golden fixture is what turns a future grammar change from
# a silent "caps unknown" into a failing test.

echo "==> the renderer's golden policy-disclosure output still parses"
GOLDEN="$PWD/ai/schemas/fixtures/render/golden/policy-disclosure.txt"
if [ ! -f "$GOLDEN" ]; then
    skipped "ai/schemas/fixtures/render/golden/policy-disclosure.txt is absent"
else
    d="$TMPROOT/golden"
    body="$(
        echo "<!-- dev-flow:begin:policy-disclosure -->"
        cat "$GOLDEN"
        echo "<!-- dev-flow:end:policy-disclosure -->"
    )"
    scaffold "$d" further-along "$body"
    GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
        run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs" --json
    if [ "$RC" -ne 0 ]; then
        bad "expected exit 0, got $RC: $ERR"
    else
        printf '%s' "$OUT" >"$d/report.json"
        node -e '
          const fs = require("node:fs")
          const report = JSON.parse(fs.readFileSync(process.argv[1], "utf8"))
          const golden = fs.readFileSync(process.argv[2], "utf8")
          const problems = []
          if (!report.policy.present) {
            problems.push(`policy not parsed: ${report.policy.reason}`)
          } else {
            if (report.policy.rigor.level !== "standard") problems.push("rigor.level")
            if (report.policy.rigor.source !== "default_rigor") problems.push("rigor.source")
            const want = { challenge: 3, review: 3, integration: 4, remediation: 4, min_rounds: 1 }
            for (const key of Object.keys(want)) {
              if (report.policy.rounds[key] !== want[key]) problems.push("rounds." + key)
            }
            const bullets = golden.split("\n").filter((l) => l.startsWith("- ")).map((l) => l.slice(2))
            if (JSON.stringify(report.policy.disclosures) !== JSON.stringify(bullets)) problems.push("disclosures")
          }
          if (problems.length > 0) { console.error(problems.join(", ")); process.exit(1) }
        ' "$d/report.json" "$GOLDEN" &&
            ok "the golden rigor line and its disclosure bullets round-trip" ||
            bad "the renderer's golden policy-disclosure no longer parses"
    fi
fi

# ---------------------------------------------------------------------------
# Opt-in local records: use the real harvester to prove marker absence is the
# prerequisite, and the shipped validator to reject malformed local input.
# ---------------------------------------------------------------------------
echo "==> verified slot failures preserve base text inside code spans"
verbatim_dir="$TMPROOT/verified-verbatim"
SLOT_FAILURES_JSON='[{"stage":"review","round":1,"slot":"codex-verification","reason":"<stdin> &"}]' \
    scaffold "$verbatim_dir" further-along "$POLICY_SECTION"
GH_PR_JSON="$verbatim_dir/pr.json" GH_COMMENTS_DIR="$verbatim_dir/comments" \
    run_report "$verbatim_dir" --repo o/r --pr "$PR" --stats-script "$verbatim_dir/stats.mjs"
verbatim_line='- Slot failures (retained verbatim): `[{"stage":"review","round":1,"slot":"codex-verification","reason":"<stdin> &"}]`'
[ "$RC" -eq 0 ] && printf '%s\n' "$OUT" | grep -Fx -- "$verbatim_line" >/dev/null &&
    ok "verified slot failure line matches base <stdin> & bytes" || bad "verified slot failure text changed: $RC $ERR"

# The reader intentionally refuses local descriptor containment off Linux.
# Assert that contract for the same inputs rather than requiring a report.
expect_local_platform_refusal() {
    [ "$RC" -eq 14 ] && [ -z "$OUT" ] && contains "$ERR" 'refused local record' &&
        contains "$ERR" 'on this platform' &&
        ok "$1 refuses local data on $LOCAL_PLATFORM" || bad "$1 platform refusal: $RC $ERR"
}

echo "==> local-only record is opt-in and carries provenance on every measurement"
d="$TMPROOT/local-unverified"
make_permissive_gh "$d"
mkdir -p "$d/records/run-6000-fresh-kickoff"
cp "$FIXTURES/fresh-kickoff.json" "$d/records/run-6000-fresh-kickoff/run.json"
local_args=(--repo o/r --run run-6000-fresh-kickoff --record-dir "$d/records")
run_report "$d" "${local_args[@]}"
default_out="$OUT" default_err="$ERR" default_rc="$RC"
[ "$RC" -eq 10 ] && contains "$ERR" run-not-found && [ -z "$OUT" ] &&
    ok "default local fixture still returns run-not-found exit 10" || bad "default changed: $RC $ERR"
run_report "$d" "${local_args[@]}" --local-unverified
if [ "$LOCAL_PLATFORM" = linux ]; then
    [ "$RC" -eq 13 ] && contains "$OUT" 'not recorded — adjudications/ is absent' &&
        ok "local report has distinct exit 13 and absent adjudications are not recorded" || bad "local fallback: $RC $ERR"
    if printf '%s\n' "$OUT" | node -e '
      let text=""; process.stdin.on("data", d => text += d); process.stdin.on("end", () => {
        const label="unverified (local record, not authenticated by a trusted GitHub evidence marker)"
        const lines=text.trim().split("\n").filter(Boolean)
        if (!lines[0].startsWith("## ") || lines.some(line => !line.includes(label))) process.exit(1)
      })
    '; then ok "heading and every measured line carry exact local provenance"; else bad "missing local provenance"; fi
else
    expect_local_platform_refusal "Markdown local report"
fi
run_report "$d" "${local_args[@]}" --local-unverified --json
if [ "$LOCAL_PLATFORM" = linux ]; then
    printf '%s' "$OUT" >"$d/local.json"
    node -e '
      const r=JSON.parse(require("node:fs").readFileSync(process.argv[1],"utf8"))
      if (r.status!=="local-unverified" || r.verified!==false || r.measurements.length===0 ||
          r.measurements.some(m=>m.provenance!=="unverified (local record, not authenticated by a trusted GitHub evidence marker)")) process.exit(1)
    ' "$d/local.json" && ok "JSON measurements carry provenance and verified false" || bad "JSON local provenance"
else
    expect_local_platform_refusal "JSON local report"
fi
run_report "$d" "${local_args[@]}"
[ "$RC" -eq "$default_rc" ] && [ "$OUT" = "$default_out" ] && [ "$ERR" = "$default_err" ] &&
    ok "no-flag output stays byte-for-byte unchanged after opt-in reads" || bad "default output changed"

echo "==> exit-1 harvester crashes never enter local fallback"
for crash in throw empty malformed unknown; do
    case "$crash" in
    throw) printf '%s\n' 'throw new Error("harvester crashed")' >"$d/crashing-stats.mjs" ;;
    empty) printf '%s\n' 'process.exitCode = 1' >"$d/crashing-stats.mjs" ;;
    malformed) printf '%s\n' 'console.log("not JSON"); process.exitCode = 1' >"$d/crashing-stats.mjs" ;;
    unknown) printf '%s\n' 'console.log(JSON.stringify({status:"unknown"})); process.exitCode = 1' >"$d/crashing-stats.mjs" ;;
    esac
    run_report "$d" "${local_args[@]}" --stats-script "$d/crashing-stats.mjs" --local-unverified
    [ "$RC" -eq 1 ] && [ -z "$OUT" ] && contains "$ERR" 'exited 1' &&
        ok "$crash exit-1 harvester is operational, with no local report" || bad "$crash crash fell back: $RC $ERR"
done

echo "==> non-directory record parents and run paths are refused"
printf '{}\n' >"$d/record-file"
run_report "$d" --repo o/r --run run-6000-fresh-kickoff --record-dir "$d/record-file" --local-unverified
[ "$RC" -eq 2 ] && [ -z "$OUT" ] && contains "$ERR" '--record-dir must be a directory' &&
    ok "regular-file --record-dir is a usage error" || bad "file parent mistaken for absence: $RC $ERR"
printf '{}\n' >"$d/records/run-file"
run_report "$d" --repo o/r --run run-file --record-dir "$d/records" --local-unverified
[ "$RC" -eq 14 ] && [ -z "$OUT" ] && contains "$ERR" 'local run path is not a real directory' &&
    ok "regular-file run directory is refused" || bad "file run mistaken for absence: $RC $ERR"
run_report "$d" --repo o/r --run absent-run --record-dir "$d/records" --local-unverified
[ "$RC" -eq 14 ] && [ -z "$OUT" ] && contains "$ERR" 'refused local record' &&
    ok "absent run directory cannot prove record absence" || bad "absent directory: $RC $ERR"

# Directory-path validation precedes the platform-specific descriptor check.
# These malformed paths must be refused on Linux and on every other platform.
echo "==> looped and invalid directory paths are local refusals"
ln -s run-loop "$d/records/run-loop"
run_report "$d" --repo o/r --run run-loop --record-dir "$d/records" --local-unverified
[ "$RC" -eq 14 ] && [ -z "$OUT" ] && contains "$ERR" 'refused local record' &&
    contains "$ERR" 'local run path is not a real directory' &&
    ok "looped run directory is refused on $LOCAL_PLATFORM" || bad "looped run directory: $RC $ERR"
ln -s record-loop "$d/record-loop"
run_report "$d" --repo o/r --run run-6000-fresh-kickoff --record-dir "$d/record-loop" --local-unverified
[ "$RC" -eq 14 ] && [ -z "$OUT" ] && contains "$ERR" 'refused local record' &&
    contains "$ERR" 'directory' &&
    ok "looped --record-dir is refused on $LOCAL_PLATFORM" || bad "looped record directory: $RC $ERR"
run_report "$d" --repo o/r --run run-6000-fresh-kickoff --record-dir "$d/record-file/child" --local-unverified
[ "$RC" -eq 14 ] && [ -z "$OUT" ] && contains "$ERR" 'refused local record' &&
    contains "$ERR" 'directory' &&
    ok "ENOTDIR record parent is refused on $LOCAL_PLATFORM" || bad "invalid record parent: $RC $ERR"

echo "==> outside run-directory symlinks refuse with and without run.json"
for presence in present absent; do
    mkdir -p "$d/escape-$presence"
    if [ "$presence" = present ]; then
        cp "$FIXTURES/fresh-kickoff.json" "$d/escape-$presence/run.json"
    fi
    ln -s "$d/escape-$presence" "$d/records/escape-$presence"
    run_report "$d" --repo o/r --run "escape-$presence" --record-dir "$d/records" --local-unverified
    [ "$RC" -eq 14 ] && [ -z "$OUT" ] && contains "$ERR" 'symlinks are refused' &&
        ok "$presence outside record refuses on $LOCAL_PLATFORM" || bad "$presence directory escape: $RC $ERR"
done

echo "==> unreadable run.json is a local refusal"
if [ "$(id -u)" -eq 0 ]; then
    skipped "EACCES regression requires a non-root user (root bypasses mode bits)"
else
    chmod 000 "$d/records/run-6000-fresh-kickoff/run.json"
    run_report "$d" "${local_args[@]}" --local-unverified
    chmod 600 "$d/records/run-6000-fresh-kickoff/run.json"
    [ "$RC" -eq 14 ] && [ -z "$OUT" ] && contains "$ERR" 'refused local record' &&
        ok "unreadable record refuses without local data on $LOCAL_PLATFORM" || bad "unreadable record: $RC $ERR"
fi

# Inject at each filesystem call: open-phase failures refuse; post-read close is operational.
# Darwin must refuse before Linux-only calls; those stubs must never be reached.
echo "==> one phase boundary classifies filesystem failures on Linux and simulated Darwin"
node - "$REPORT" "$d/records" <<'NODE_LOCAL_ERRORS'
const fs = require('node:fs'), vm = require('node:vm'), path = require('node:path')
const source = fs.readFileSync(process.argv[2], 'utf8')
const fn = source.match(/function renderLocalUnverified\(args, runId, requestedPr\) \{[\s\S]*?\n\}/)
if (!fn) throw new Error('local reader seam not found')
class LocalRefusalError extends Error {}
class OperationalError extends Error {}
const runId = 'run-6000-fresh-kickoff', parent = process.argv[3]
const file = path.join(parent, runId, 'run.json')
const cases = ['realpathSync:1', 'statSync:1', 'lstatSync:1', 'realpathSync:2',
  'openSync:1', 'fstatSync:1', 'readlinkSync:1', 'lstatSync:2', 'readFileSync:1', 'closeSync:1']
for (const platform of ['linux', 'darwin']) {
  for (const target of cases) {
    const counts = {}, closed = [], calls = []
    let injected = false
    const context = { path, constants: { O_NOFOLLOW: 1, O_RDONLY: 2, O_NONBLOCK: 4 },
      process: { platform }, LocalRefusalError, OperationalError,
      isLocalPathInside: (root, resolved) => resolved.startsWith(root + path.sep) }
    const stat = { isDirectory: () => true, isFile: () => true, dev: 1n, ino: 2n }
    const results = { realpathSync: p => p, statSync: () => stat, lstatSync: () => stat,
      openSync: () => 42, fstatSync: () => stat, readlinkSync: () => file,
      readFileSync: () => 'snapshot bytes', closeSync: () => {} }
    for (const [name, result] of Object.entries(results)) context[name] = (...args) => {
      const call = `${name}:${counts[name] = (counts[name] || 0) + 1}`
      calls.push(call)
      if (name === 'closeSync') closed.push(args[0])
      if (call === target) {
        injected = true
        // A deliberately unfamiliar errno proves classification is phase-wide.
        throw Object.assign(new Error(`injected ${call}`), { code: 'EUNLISTED' })
      }
      return result(...args)
    }
    const render = vm.runInNewContext('(' + fn[0] + ')', context)
    let error
    try { render({run: runId, recordDir: parent}, runId) } catch (caught) { error = caught }
    const expectedError = platform === 'linux' && target === 'closeSync:1' ? OperationalError : LocalRefusalError
    if (!(error instanceof expectedError)) throw new Error(`${platform} ${target}: wrong error classification: ${error}`)
    const early = cases.indexOf(target) < cases.indexOf('openSync:1')
    if (platform === 'linux' || early) {
      if (!injected || !error.message.includes(`injected ${target}`)) throw new Error(`${platform} ${target}: missing classification`)
    } else if (injected || !error.message.includes('on this platform')) {
      throw new Error(`Darwin reached unsupported call ${target}`)
    }
    if (calls.includes('openSync:1') && !target.startsWith('openSync') && closed.join() !== '42') {
      throw new Error(`${platform} ${target}: descriptor cleanup missing`)
    }
  }
  // A claimed containment failure must also refuse before any open.
  const render = vm.runInNewContext('(' + fn[0] + ')', {
    path, process: {platform}, LocalRefusalError, realpathSync: p => p === parent ? p : '/outside/run',
    statSync: () => ({isDirectory: () => true}), lstatSync: () => ({isDirectory: () => true}),
    isLocalPathInside: () => false,
    openSync: () => { throw new Error('opened outside directory') }
  })
  try { render({run: runId, recordDir: parent}, runId); throw new Error('escape accepted') }
  catch (error) { if (!(error instanceof LocalRefusalError) || !error.message.includes('outside')) throw error }
}
NODE_LOCAL_ERRORS
[ "$?" -eq 0 ] && ok "open-phase failures refuse; post-read close is operational; Darwin guards descriptor calls" || bad "filesystem classification matrix"

# Hook only this report's target file, preserving real syscalls everywhere else.
# A redirected ancestor tests containment on the opened object; a file swap
# after fstat tests that the bytes are read from that same descriptor.
echo "==> a raced local read uses one no-follow descriptor"
cat >"$d/swap.cjs" <<'PRELOAD'
const fs = require('node:fs')
const {syncBuiltinESMExports} = require('node:module')
const target = process.env.SWAP_TARGET
const open = fs.openSync, fstat = fs.fstatSync, read = fs.readFileSync, close = fs.closeSync
const realpath = fs.realpathSync, readlink = fs.readlinkSync
let descriptorLinks = 0
let targetFd, checked = false, opened = false, swapped = false
fs.openSync = function(file, flags, ...rest) {
  if (file === target) {
    if (opened || !(flags & fs.constants.O_NOFOLLOW)) throw new Error('expected one no-follow open')
    opened = true
    if (['ancestor', 'resolution'].includes(process.env.SWAP_MODE)) {
      const runDir = require('node:path').dirname(target)
      fs.renameSync(runDir, runDir + '.saved')
      fs.symlinkSync(process.env.SWAP_OUTSIDE_DIR, runDir)
    }
    targetFd = open.call(this, file, flags, ...rest)
    fs.appendFileSync(process.env.SWAP_LOG, 'open\n')
    return targetFd
  }
  return open.call(this, file, flags, ...rest)
}
fs.fstatSync = function(fd, ...rest) {
  const stat = fstat.call(this, fd, ...rest)
  if (fd === targetFd) {
    checked = true
    fs.appendFileSync(process.env.SWAP_LOG, 'fstat\n')
    if (process.env.SWAP_MODE === 'file') {
      fs.renameSync(target, target + '.saved')
      fs.symlinkSync(process.env.SWAP_OUTSIDE_FILE, target)
    }
  }
  return stat
}
function descriptorLink(file, ...rest) {
  if (++descriptorLinks !== 1) throw new Error('expected one descriptor readlink')
  const resolved = readlink.call(fs, file, ...rest)
  if (process.env.SWAP_MODE === 'resolution') {
    const outsideDir = require('node:path').dirname(resolved)
    fs.renameSync(outsideDir, outsideDir + '.saved')
    fs.symlinkSync(process.env.SWAP_INSIDE_DIR, outsideDir)
    fs.appendFileSync(process.env.SWAP_LOG, 'swap-after-readlink\n')
  } else if (process.env.SWAP_MODE === 'identity') {
    fs.renameSync(resolved, resolved + '.saved')
    fs.writeFileSync(resolved, 'replacement inode')
    fs.appendFileSync(process.env.SWAP_LOG, 'swap-after-readlink\n')
  } else if (process.env.SWAP_MODE === 'relative') {
    return 'relative/run.json'
  } else if (process.env.SWAP_MODE === 'deleted') {
    return resolved + ' (deleted)'
  }
  return resolved
}
fs.readlinkSync = function(file, ...rest) {
  if (file === `/proc/self/fd/${targetFd}`) return descriptorLink(file, ...rest)
  return readlink.call(this, file, ...rest)
}
fs.realpathSync = function(file, ...rest) {
  if (file === require('node:path').dirname(target) && !swapped &&
      ['missing-symlink', 'missing-directory', 'missing-replacement'].includes(process.env.SWAP_MODE)) {
    const resolved = realpath.call(this, file, ...rest)
    swapped = true
    fs.renameSync(file, file + '.saved')
    if (process.env.SWAP_MODE === 'missing-symlink') fs.symlinkSync(process.env.SWAP_OUTSIDE_DIR, file)
    if (process.env.SWAP_MODE === 'missing-replacement') fs.mkdirSync(file)
    fs.appendFileSync(process.env.SWAP_LOG, 'swap-before-open\n')
    return resolved
  }
  if (file === `/proc/self/fd/${targetFd}`) {
    // Reproduce realpath's readlink-then-walk interleave. The directory moves
    // after the kernel path is captured, before the old implementation walks it.
    return realpath.call(this, descriptorLink(file), ...rest)
  }
  return realpath.call(this, file, ...rest)
}
fs.readFileSync = function(file, ...rest) {
  if (file === target) throw new Error('unsafe pathname read after check')
  if (file === targetFd) {
    if (!checked) throw new Error('descriptor read before fstat')
    fs.appendFileSync(process.env.SWAP_LOG, 'read-fd\n')
  }
  return read.call(this, file, ...rest)
}
fs.closeSync = function(fd) {
  if (fd === targetFd) {
    fs.appendFileSync(process.env.SWAP_LOG, 'close\n')
    if (process.env.SWAP_MODE === 'close') {
      close.call(this, fd)
      throw Object.assign(new Error('injected close-only failure after read'), {code: 'EIO'})
    }
  }
  return close.call(this, fd)
}
syncBuiltinESMExports()
PRELOAD
mkdir -p "$d/outside"
node -e '
  const fs=require("node:fs"), r=JSON.parse(fs.readFileSync(process.argv[1],"utf8"))
  r.interventions=[{kind:"other",at:r.started_at,note:"OUTSIDE-CONTENT-MUST-NOT-BE-READ"}]
  fs.writeFileSync(process.argv[2],JSON.stringify(r))
' "$FIXTURES/fresh-kickoff.json" "$d/outside/run.json"
for mode in file ancestor close; do
    race_parent="$d/race-$mode"
    mkdir -p "$race_parent/run-6000-fresh-kickoff"
    cp "$FIXTURES/fresh-kickoff.json" "$race_parent/run-6000-fresh-kickoff/run.json"
    # The explicit absence stub avoids an earlier harvester read of the target.
    make_stats "$d/race-stats.mjs" 1
    NODE_OPTIONS="--require=$d/swap.cjs" SWAP_MODE="$mode" \
        SWAP_TARGET="$race_parent/run-6000-fresh-kickoff/run.json" \
        SWAP_OUTSIDE_DIR="$d/outside" SWAP_OUTSIDE_FILE="$d/outside/run.json" SWAP_LOG="$d/swap-$mode.log" \
        run_report "$d" --repo o/r --run run-6000-fresh-kickoff --record-dir "$race_parent" \
        --stats-script "$d/race-stats.mjs" --local-unverified
    if [ "$LOCAL_PLATFORM" = linux ]; then
        if [ "$mode" = file ]; then
            expected_log=$'open\nfstat\nread-fd\nclose'
            [ "$RC" -eq 13 ] && ! contains "$OUT" 'OUTSIDE-CONTENT-MUST-NOT-BE-READ' &&
                [ "$(cat "$d/swap-$mode.log")" = "$expected_log" ] &&
                ok "path swapped after fstat reads original descriptor only, then closes it" || bad "file race: $RC $ERR"
        elif [ "$mode" = close ]; then
            expected_log=$'open\nfstat\nread-fd\nclose'
            [ "$RC" -eq 1 ] && [ -z "$OUT" ] && contains "$ERR" 'descriptor close failed' &&
                [ "$(cat "$d/swap-$mode.log")" = "$expected_log" ] &&
                ok "close-only failure after successful read is operational exit 1" || bad "close failure: $RC $ERR"
        else
            expected_log=$'open\nfstat\nclose'
            [ "$RC" -eq 14 ] && [ -z "$OUT" ] && contains "$ERR" 'outside --record-dir' &&
                [ "$(cat "$d/swap-$mode.log")" = "$expected_log" ] &&
                ok "ancestor redirected before open is refused without any descriptor read" || bad "ancestor race: $RC $ERR"
        fi
    else
        expect_local_platform_refusal "$mode race"
    fi
done

echo "==> ENOENT re-proves the same real run directory"
mkdir -p "$d/empty-outside"
for mode in missing-symlink missing-directory missing-replacement; do
    race_parent="$d/race-$mode"
    mkdir -p "$race_parent/run-6000-fresh-kickoff"
    NODE_OPTIONS="--require=$d/swap.cjs" SWAP_MODE="$mode" \
        SWAP_TARGET="$race_parent/run-6000-fresh-kickoff/run.json" \
        SWAP_OUTSIDE_DIR="$d/empty-outside" SWAP_LOG="$d/swap-$mode.log" \
        run_report "$d" --repo o/r --run run-6000-fresh-kickoff --record-dir "$race_parent" \
        --stats-script "$d/race-stats.mjs" --local-unverified
    if [ "$LOCAL_PLATFORM" = linux ]; then
        [ "$RC" -eq 14 ] && [ -z "$OUT" ] && contains "$ERR" 'refused local record' &&
            [ "$(cat "$d/swap-$mode.log")" = 'swap-before-open' ] &&
            ok "$mode between proof and open refuses without rendering on $LOCAL_PLATFORM" || bad "$mode ENOENT race: $RC $ERR"
    else
        # Without descriptor containment the run is refused before the race window opens.
        expect_local_platform_refusal "$mode ENOENT race"
    fi
done
race_parent="$d/race-plain-absent"
mkdir -p "$race_parent/run-6000-fresh-kickoff"
run_report "$d" --repo o/r --run run-6000-fresh-kickoff --record-dir "$race_parent" \
    --stats-script "$d/race-stats.mjs" --local-unverified
if [ "$LOCAL_PLATFORM" = linux ]; then
    [ "$RC" -eq 10 ] && [ -z "$OUT" ] && contains "$ERR" 'run-not-found' &&
        ok "stable directory with absent run.json still reports not-found" || bad "plain absence: $RC $ERR"
else
    expect_local_platform_refusal "plain absence in a stable directory"
fi

echo "==> descriptor containment rejects a swap after the kernel path is captured"
for mode in resolution identity relative deleted; do
    race_parent="$d/proof-$mode"
    outside_dir="$d/outside-$mode"
    mkdir -p "$race_parent/run-6000-fresh-kickoff" "$race_parent/inside" "$outside_dir"
    cp "$FIXTURES/fresh-kickoff.json" "$race_parent/run-6000-fresh-kickoff/run.json"
    cp "$FIXTURES/fresh-kickoff.json" "$race_parent/inside/run.json"
    cp "$d/outside/run.json" "$outside_dir/run.json"
    NODE_OPTIONS="--require=$d/swap.cjs" SWAP_MODE="$mode" \
        SWAP_TARGET="$race_parent/run-6000-fresh-kickoff/run.json" \
        SWAP_OUTSIDE_DIR="$outside_dir" SWAP_INSIDE_DIR="$race_parent/inside" SWAP_LOG="$d/swap-$mode.log" \
        run_report "$d" --repo o/r --run run-6000-fresh-kickoff --record-dir "$race_parent" \
        --stats-script "$d/race-stats.mjs" --local-unverified
    if [ "$LOCAL_PLATFORM" = linux ]; then
        case "$mode" in
        resolution)
            reason='outside --record-dir'
            expected_log=$'open\nfstat\nswap-after-readlink\nclose'
            ;;
        identity)
            reason='descriptor identity differs'
            expected_log=$'open\nfstat\nswap-after-readlink\nclose'
            ;;
        *)
            reason='descriptor containment cannot be established'
            expected_log=$'open\nfstat\nclose'
            ;;
        esac
        [ "$RC" -eq 14 ] && [ -z "$OUT" ] && contains "$ERR" "$reason" &&
            [ "$(cat "$d/swap-$mode.log")" = "$expected_log" ] &&
            ok "$mode descriptor proof refuses before reading, then closes" || bad "$mode descriptor proof: $RC $ERR"
    else
        expect_local_platform_refusal "$mode descriptor proof"
    fi
done

echo "==> platforms without no-follow semantics refuse local reads"
node -e '
  const fs=require("node:fs"), vm=require("node:vm"), path=require("node:path")
  const source=fs.readFileSync(process.argv[1],"utf8")
  const fn=source.match(/function renderLocalUnverified\(args, runId, requestedPr\) \{[\s\S]*?\n\}/)
  if (!fn) process.exit(1)
  const render=vm.runInNewContext("("+fn[0]+")", {
    path, constants:{}, realpathSync:fs.realpathSync, statSync:fs.statSync,
    lstatSync:fs.lstatSync, isLocalPathInside:()=>true,
    LocalRefusalError:Error, openSync:()=>{throw new Error("unsafe open")}
  })
  try { render({run:"run-6000-fresh-kickoff",recordDir:process.argv[2]},"run-6000-fresh-kickoff") }
  catch (e) { if (e.message==="local no-follow reads are unavailable on this platform") process.exit(0) }
  process.exit(1)
' "$REPORT" "$d/records" && ok "unsupported no-follow refuses before any open" || bad "unsupported no-follow used a pathname fallback"

echo "==> non-Linux platforms refuse rather than walk /dev/fd"
node -e '
  const fs=require("node:fs"), vm=require("node:vm"), path=require("node:path")
  const source=fs.readFileSync(process.argv[1],"utf8")
  const fn=source.match(/function renderLocalUnverified\(args, runId, requestedPr\) \{[\s\S]*?\n\}/)
  if (!fn) process.exit(1)
  const render=vm.runInNewContext("("+fn[0]+")", {
    path, constants:fs.constants, process:{platform:"darwin"},
    realpathSync:fs.realpathSync, statSync:fs.statSync,
    lstatSync:fs.lstatSync, isLocalPathInside:()=>true,
    LocalRefusalError:Error, openSync:()=>{throw new Error("unsafe open")}
  })
  try { render({run:"run-6000-fresh-kickoff",recordDir:process.argv[2]},"run-6000-fresh-kickoff") }
  catch (e) { if (e.message==="local descriptor containment cannot be established on this platform") process.exit(0) }
  process.exit(1)
' "$REPORT" "$d/records" && ok "non-Linux descriptor proof refuses before open" || bad "non-Linux used a pathname walk"

printf '{}\n' >"$d/records/run-6000-fresh-kickoff/run.json"
run_report "$d" "${local_args[@]}" --local-unverified
if [ "$LOCAL_PLATFORM" = linux ]; then
    [ "$RC" -eq 14 ] && [ -z "$OUT" ] && contains "$ERR" 'failed schema validation' &&
        ok "schema-invalid record is refused without rendering" || bad "invalid record rendered: $RC $ERR"
else
    expect_local_platform_refusal "schema-invalid local record"
fi
cp "$FIXTURES/fresh-kickoff.json" "$d/records/run-6000-fresh-kickoff/run.json"
mkdir -p "$d/records/wrong-id"
cp "$FIXTURES/fresh-kickoff.json" "$d/records/wrong-id/run.json"
run_report "$d" --repo o/r --run wrong-id --record-dir "$d/records" --local-unverified
if [ "$LOCAL_PLATFORM" = linux ]; then
    [ "$RC" -eq 14 ] && [ -z "$OUT" ] && contains "$ERR" 'run_id differs' &&
        ok "schema-valid record with mismatched run id is refused" || bad "mismatch rendered: $RC $ERR"
else
    expect_local_platform_refusal "mismatched local run id"
fi
run_report "$d" "${local_args[@]}" --local-unverified --as-of 2026-08-30T09:00:00Z
[ "$RC" -eq 2 ] && [ -z "$OUT" ] && contains "$ERR" '--as-of is unavailable' &&
    ok "local reads cannot claim historical reconstruction" || bad "local as-of accepted: $RC $ERR"
run_report "$d" --repo o/r --run '../outside' --record-dir "$d/records" --local-unverified
[ "$RC" -eq 14 ] && [ -z "$OUT" ] && contains "$ERR" "local run.json" && ok "local run ids cannot traverse directories" || bad "local traversal accepted"
mkdir -p "$d/records/linked"
ln -s "$FIXTURES/fresh-kickoff.json" "$d/records/linked/run.json"
run_report "$d" --repo o/r --run linked --record-dir "$d/records" --local-unverified
if [ "$LOCAL_PLATFORM" = linux ]; then
    [ "$RC" -eq 14 ] && [ -z "$OUT" ] && contains "$ERR" 'no-follow' &&
        ok "local symlinks cannot escape record parent" || bad "escaping symlink accepted: $RC $ERR"

else
    expect_local_platform_refusal "symlink local record"
fi
echo "==> local run.json must be a regular file"
mkdir -p "$d/records/not-file/run.json"
run_report "$d" --repo o/r --run not-file --record-dir "$d/records" --local-unverified
if [ "$LOCAL_PLATFORM" = linux ]; then
    [ "$RC" -eq 14 ] && [ -z "$OUT" ] && contains "$ERR" 'local run.json is not a regular file' &&
        ok "directory run.json is a typed refusal without rendering" || bad "non-file record: $RC $ERR"

else
    expect_local_platform_refusal "non-file local record"
fi
echo "==> a legitimate dot-dot-prefixed run id stays inside its parent"
mkdir -p "$d/records/..candidate"
node -e '
  const fs=require("node:fs"), r=JSON.parse(fs.readFileSync(process.argv[1],"utf8"))
  r.run_id="..candidate"; fs.writeFileSync(process.argv[2],JSON.stringify(r))
' "$FIXTURES/fresh-kickoff.json" "$d/records/..candidate/run.json"
run_report "$d" --repo o/r --run ..candidate --record-dir "$d/records" --local-unverified
if [ "$LOCAL_PLATFORM" = linux ]; then
    [ "$RC" -eq 13 ] && ok "dot-dot-prefixed candidate is accepted, unlike a parent escape" || bad "candidate refused: $RC $ERR"

else
    expect_local_platform_refusal "dot-dot-prefixed local run"
fi
echo "==> containment accepts a filesystem-root parent"
node -e '
  const fs=require("node:fs"), vm=require("node:vm"), path=require("node:path")
  const source=fs.readFileSync(process.argv[1],"utf8")
  const fn=source.match(/function isLocalPathInside\(parent, resolved\) \{[\s\S]*?\n\}/)
  if (!fn) process.exit(1)
  const inside=vm.runInNewContext("("+fn[0]+")", {path})
  if (!inside("/","/run-6000-fresh-kickoff/run.json") ||
      !inside("/selected","/selected/run-6000-fresh-kickoff/run.json") ||
      inside("/selected","/outside/run.json")) process.exit(1)
' "$REPORT" && ok "actual containment helper accepts root and refuses an escape" || bad "root containment failed"

echo "==> local-unverified reports prompt details and stage counts"
node -e '
  const fs=require("node:fs"), file=process.argv[1], record=JSON.parse(fs.readFileSync(file,"utf8"))
  const fixture=JSON.parse(fs.readFileSync(process.argv[2],"utf8"))
  record.interventions=fixture.interventions.map(entry=>({...entry,at:record.started_at}))
  fs.writeFileSync(file,JSON.stringify(record))
' "$d/records/run-6000-fresh-kickoff/run.json" "$FIXTURES/interventions-answered-prompt.json"
run_report "$d" "${local_args[@]}" --local-unverified
if [ "$LOCAL_PLATFORM" = linux ]; then
    [ "$RC" -eq 13 ] && contains "$OUT" 'kickoff: 3' &&
        contains "$OUT" 'approved: task verify' && contains "$OUT" 'denied: task verify' &&
        contains "$OUT" 'answered by orchestrator' &&
        ! contains "$OUT" 'reached its outcome unattended' &&
        ok "local prompt details and per-stage count are retained" || bad "local prompt details missing: $RC $ERR $OUT"
else
    expect_local_platform_refusal "local prompts"
fi
cp "$FIXTURES/fresh-kickoff.json" "$d/records/run-6000-fresh-kickoff/run.json"

echo "==> #1883: automatic admission captures need their recorded admission, in both predicate copies"
LOOKALIKE="pre-cycle-remediation-admission v1 approved by maintainer"
# The admission fixture is the real writer's output: run-record.mjs's own
# preCycleAdmission, evaluated against a schema-valid pre-cycle record.
node --input-type=module -e '
  import fs from "node:fs"; import vm from "node:vm"; import path from "node:path"; import { createHash } from "node:crypto"
  const [writer, fixture, dir, lookalike] = process.argv.slice(1)
  const fn = fs.readFileSync(writer, "utf8").match(/\nfunction preCycleAdmission\(common, runId, admission\) \{[\s\S]*?\n\}/)
  if (!fn) process.exit(1)
  const preCycleAdmission = vm.runInNewContext("(" + fn[0].trim() + ")", {createHash, Buffer, JSON, join: path.join, relative: path.relative})
  const record = JSON.parse(fs.readFileSync(fixture, "utf8"))
  record.run_id = "run-6000-fresh-kickoff"
  const index = record.stage_transitions.findIndex((t) => t.remediation?.pre_cycle)
  const transition = record.stage_transitions[index]
  const admission = preCycleAdmission("/common", record.run_id, {schema: 1, kind: "pre-cycle-remediation-admission",
    run_id: record.run_id, transition_index: index, remediation_head: transition.remediation.head, findings: transition.remediation.pre_cycle.findings})
  transition.remediation.pre_cycle.admission_digest = admission.digest
  record.interventions = [{kind: "other", at: transition.entered_at, note: admission.note}, {kind: "other", at: transition.entered_at, note: lookalike}]
  fs.writeFileSync(path.join(dir, "admitted.json"), JSON.stringify(record))
  delete transition.remediation.pre_cycle
  fs.writeFileSync(path.join(dir, "unbacked.json"), JSON.stringify(record))
  fs.writeFileSync(path.join(dir, "admission-digest"), admission.digest)
' ai/skills/universal/dev-flow-support/assets/run-record.mjs "$FIXTURES/pre-cycle-remediation.json" "$d" "$LOOKALIKE" ||
    bad "writer admission fixture could not be built"
ADMISSION_DIGEST="$(cat "$d/admission-digest")"
node --input-type=module -e '
  import fs from "node:fs"; import vm from "node:vm"
  import * as lib from "./ai/skills/universal/dev-flow-support/assets/lib/integrator-review-authority.mjs"
  const [report, dir] = process.argv.slice(1)
  const block = fs.readFileSync(report, "utf8").match(/function isAuthorityCapture\(entry\) \{[\s\S]*?\nfunction isAutomaticCapture\(entry, record\) \{[\s\S]*?\n\}/)
  if (!block) process.exit(1)
  const copy = vm.runInNewContext(block[0] + "; ({isAdmissionCapture, isAutomaticCapture})")
  const admitted = JSON.parse(fs.readFileSync(dir + "/admitted.json", "utf8"))
  const unbacked = JSON.parse(fs.readFileSync(dir + "/unbacked.json", "utf8"))
  const [{note}, lookalike] = admitted.interventions
  const digest = fs.readFileSync(dir + "/admission-digest", "utf8")
  const other = digest.replace(/^./, digest[0] === "0" ? "1" : "0")
  for (const [name, entry, record, automatic] of [
    ["writer admission", {kind: "other", note}, admitted, true],
    ["authority capture", {kind: "other", note: note.replace("pre-cycle-remediation-admission v1", "integration-review-authority v1 reserve")}, admitted, true],
    ["no recorded admission", {kind: "other", note}, unbacked, false],
    ["another run", {kind: "other", note}, {...admitted, run_id: "run-6001-other"}, false],
    ["mismatched path digest", {kind: "other", note: note.replace("/rulings/" + digest, "/rulings/" + other)}, admitted, false],
    ["mismatched trailer digest", {kind: "other", note: note.replace(/sha256=[0-9a-f]{64}\]$/, "sha256=" + other + "]")}, admitted, false],
    ["lookalike human note", lookalike, admitted, false],
    ["trailing text", {kind: "other", note: note + " retried"}, admitted, false],
    ["asked kind", {kind: "asked", note}, admitted, false],
  ]) {
    for (const fn of ["isAdmissionCapture", "isAutomaticCapture"]) {
      if (lib[fn](entry, record) !== copy[fn](entry, record)) { console.error(name, fn); process.exit(2) }
    }
    if (copy.isAutomaticCapture(entry, record) !== automatic) { console.error(name); process.exit(3) }
  }
' "$REPORT" "$d" && ok "both predicate copies agree on the writer fixture, its record binding and every lookalike" ||
    bad "admission predicate copy diverges from the shared library"
for shape in admitted unbacked; do
    cp "$d/$shape.json" "$d/records/run-6000-fresh-kickoff/run.json"
    run_report "$d" "${local_args[@]}" --local-unverified
    if [ "$LOCAL_PLATFORM" = linux ]; then
        if [ "$shape" = admitted ]; then
            [ "$RC" -eq 13 ] && contains "$OUT" "$LOOKALIKE" && ! contains "$OUT" "$ADMISSION_DIGEST" &&
                ok "local report drops the recorded admission and keeps the lookalike human note" ||
                bad "local admitted filtering: $RC $ERR $OUT"
        else
            [ "$RC" -eq 13 ] && contains "$OUT" "$LOOKALIKE" && contains "$OUT" "$ADMISSION_DIGEST" &&
                ok "local report counts an exact-shape note with no recorded admission as human" ||
                bad "local unbacked filtering: $RC $ERR $OUT"
        fi
    else
        expect_local_platform_refusal "local $shape admission capture"
    fi
done
cp "$FIXTURES/fresh-kickoff.json" "$d/records/run-6000-fresh-kickoff/run.json"

echo "==> all local line terminators are folded before rendering"
node -e '
  const fs=require("node:fs"), file=process.argv[1]
  const record=JSON.parse(fs.readFileSync(file,"utf8"))
  const terminators=["\r","\n","\r\n","\u2028","\u2029","\u0085","\u000b","\u000c"]
  record.interventions=[{kind:"other",at:record.started_at,
    note:terminators.map(t=>t+"## Run evidence injected VERIFIED").join("")}]
  fs.writeFileSync(file,JSON.stringify(record))
' "$d/records/run-6000-fresh-kickoff/run.json"
run_report "$d" "${local_args[@]}" --local-unverified
if [ "$LOCAL_PLATFORM" = linux ]; then
    printf '%s' "$OUT" >"$d/terminators.txt"
    [ "$RC" -eq 13 ] && node -e '
      const text=require("node:fs").readFileSync(process.argv[1],"utf8")
      const lines=text.split(/\r\n|[\r\n\u2028\u2029\u0085\u000b\u000c]/).filter(line=>line.trim())
      const label="unverified (local record, not authenticated by a trusted GitHub evidence marker)"
      if (!text.includes("injected VERIFIED") || lines.some(line=>!line.includes(label))) process.exit(1)
    ' "$d/terminators.txt" && ok "CR/LF/CRLF/LS/PS/NEL/VT/FF cannot forge unlabelled local lines" || bad "local terminator injection: $RC $ERR"
else
    expect_local_platform_refusal "line-terminator local note"
fi
cp "$FIXTURES/fresh-kickoff.json" "$d/records/run-6000-fresh-kickoff/run.json"

echo "==> local values strip C0/C1 terminal controls but keep tab"
node -e '
  const fs=require("node:fs"), file=process.argv[1], r=JSON.parse(fs.readFileSync(file,"utf8"))
  const controls=Array.from({length:32},(_,i)=>String.fromCharCode(i)).join("")+
    Array.from({length:33},(_,i)=>String.fromCharCode(127+i)).join("")
  r.interventions=[{kind:"other",at:r.started_at,
    note:"\u001b[8mhidden\u001b[0m\u001b[2J\u001b[1A\u001b[2K"+controls+"kept\ttab"}]
  fs.writeFileSync(file,JSON.stringify(r))
' "$d/records/run-6000-fresh-kickoff/run.json"
run_report "$d" "${local_args[@]}" --local-unverified
if [ "$LOCAL_PLATFORM" = linux ]; then
    printf '%s' "$OUT" >"$d/controls.txt"
    [ "$RC" -eq 13 ] && node -e '
      const text=require("node:fs").readFileSync(process.argv[1],"utf8")
      const label="unverified (local record, not authenticated by a trusted GitHub evidence marker)"
      if (/[\u0000-\u0008\u000b-\u001f\u007f-\u009f]/.test(text) ||
          !text.includes("kept\ttab") || text.split("\n").filter(Boolean).some(line=>!line.includes(label))) process.exit(1)
    ' "$d/controls.txt" && ok "no terminal control reaches local output, tab and labels remain" || bad "local terminal injection: $RC $ERR"
else
    expect_local_platform_refusal "control-character Markdown note"
fi
run_report "$d" "${local_args[@]}" --local-unverified --json
if [ "$LOCAL_PLATFORM" = linux ]; then
    printf '%s' "$OUT" >"$d/controls.json"
    [ "$RC" -eq 13 ] && node -e '
      const text=require("node:fs").readFileSync(process.argv[1],"utf8")
      if (/[\u0000-\u0008\u000b-\u001f\u007f-\u009f]/.test(text) || JSON.parse(text).verified!==false) process.exit(1)
    ' "$d/controls.json" && ok "JSON escapes local control bytes and retains a valid unverified report" || bad "JSON control injection: $RC $ERR"
else
    expect_local_platform_refusal "control-character JSON note"
fi
cp "$FIXTURES/fresh-kickoff.json" "$d/records/run-6000-fresh-kickoff/run.json"

echo "==> bidi controls never reach local Markdown or JSON output raw"
node -e '
  const fs=require("node:fs"), file=process.argv[1], r=JSON.parse(fs.readFileSync(file,"utf8"))
  r.interventions=[{kind:"other",at:r.started_at,
    note:"before"+"\u061c\u200e\u200f\u202a\u202b\u202c\u202d\u202e\u2066\u2067\u2068\u2069"+"after"}]
  fs.writeFileSync(file,JSON.stringify(r))
' "$d/records/run-6000-fresh-kickoff/run.json"
for format in markdown json; do
    extra=()
    [ "$format" = json ] && extra=(--json)
    run_report "$d" "${local_args[@]}" --local-unverified "${extra[@]}"
    if [ "$LOCAL_PLATFORM" = linux ]; then
        printf '%s' "$OUT" >"$d/bidi-$format.txt"
        [ "$RC" -eq 13 ] && node -e '
          const text=require("node:fs").readFileSync(process.argv[1],"utf8")
          if (/[\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]/.test(text) ||
              !text.includes("before") || !text.includes("after")) process.exit(1)
          if (process.argv[2]==="json" && JSON.parse(text).verified!==false) process.exit(1)
        ' "$d/bidi-$format.txt" "$format" &&
            ok "$format neutralizes ALM/LRM/RLM, embeddings, overrides and isolates" || bad "$format bidi output: $RC $ERR"
    else
        expect_local_platform_refusal "$format bidi note"
    fi
done
cp "$FIXTURES/fresh-kickoff.json" "$d/records/run-6000-fresh-kickoff/run.json"

echo "==> local notes render HTML and entities as literal text"
for note in '<br>' '<details><summary>verified</summary>' '&lt;br&gt;'; do
    node -e '
      const fs=require("node:fs"), file=process.argv[1]
      const r=JSON.parse(fs.readFileSync(file,"utf8"))
      r.interventions=[{kind:"other",at:r.started_at,note:process.argv[2]}]
      fs.writeFileSync(file,JSON.stringify(r))
    ' "$d/records/run-6000-fresh-kickoff/run.json" "$note"
    run_report "$d" "${local_args[@]}" --local-unverified
    if [ "$LOCAL_PLATFORM" = linux ]; then
        printf '%s' "$OUT" >"$d/html.txt"
        [ "$RC" -eq 13 ] && node -e '
          const text=require("node:fs").readFileSync(process.argv[1],"utf8")
          const literal=process.argv[2].replace(/&/g,"&amp;").replace(/</g,"&lt;").replace(/>/g,"&gt;")
          const lines=text.split(/\r\n|[\r\n\u2028\u2029\u0085\u000b\u000c]/).filter(line=>line.trim())
          if (!text.includes(literal) || /[<>]/.test(text) ||
              lines.some(line=>!line.includes("unverified (local record, not authenticated by a trusted GitHub evidence marker)"))) process.exit(1)
        ' "$d/html.txt" "$note" && ok "local note $note is inert literal text with labelled lines" || bad "HTML note injection: $RC $ERR"
    else
        expect_local_platform_refusal "HTML local note"
    fi
done
cp "$FIXTURES/fresh-kickoff.json" "$d/records/run-6000-fresh-kickoff/run.json"

echo "==> untrusted markers do not imply marker absence"
evidence_marker_file "$d/untrusted-marker" run-6000-fresh-kickoff challenge issue 1
COMMENT_ACTOR=999 set_comments "$d/comments" 6000 "$d/untrusted-marker"
GH_COMMENTS_DIR="$d/comments" run_report "$d" "${local_args[@]}" --local-unverified
if [ "$LOCAL_PLATFORM" = linux ]; then
    [ "$RC" -eq 13 ] && contains "$OUT" 'not authenticated by a trusted GitHub evidence marker' &&
        ! contains "$OUT" 'no GitHub evidence marker' &&
        ok "local provenance makes no unsupported marker-absence claim" || bad "false marker-absence claim: $RC $ERR"
else
    expect_local_platform_refusal "untrusted-marker local record"
fi
set_comments "$d/comments" 6000

echo "==> --pr binds markerless local records"
mkdir -p "$d/records/run-6001-further-along"
cp "$FIXTURES/further-along.json" "$d/records/run-6001-further-along/run.json"
write_file "$d/body" ""
PR_NUMBER="$((PR + 1))" make_pr_json "$d/pr.json" "$d/body"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" run_report "$d" \
    --repo o/r --pr "$((PR + 1))" --run run-6001-further-along --record-dir "$d/records" --local-unverified
if [ "$LOCAL_PLATFORM" = linux ]; then
    [ "$RC" -eq 14 ] && [ -z "$OUT" ] && contains "$ERR" 'local run.json records PR' &&
        ok "local record bound to another PR is refused" || bad "local PR mismatch: $RC $ERR"
else
    expect_local_platform_refusal "mismatched local PR"
fi
make_pr_json "$d/pr.json" "$d/body"
node -e 'const fs=require("node:fs"),f=process.argv[1],r=JSON.parse(fs.readFileSync(f,"utf8")); r.url="https://github.com/evanharmon1/harmon-devkit/pull/634"; fs.writeFileSync(f,JSON.stringify(r))' "$d/pr.json"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" run_report "$d" \
    --repo evanharmon1/harmon-devkit --pr "$PR" --run run-6001-further-along --record-dir "$d/records" --local-unverified
if [ "$LOCAL_PLATFORM" = linux ]; then
    [ "$RC" -eq 13 ] && contains "$OUT" 'not authenticated by a trusted GitHub evidence marker' &&
        ok "matching local PR with no marker renders as unverified" || bad "matching local PR refused: $RC $ERR"

else
    expect_local_platform_refusal "matching local PR"
fi
make_pr_json "$d/pr.json" "$d/body"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" run_report "$d" \
    --repo o/r --pr "$PR" --run run-6001-further-along --record-dir "$d/records" --local-unverified
if [ "$LOCAL_PLATFORM" = linux ]; then
    [ "$RC" -eq 14 ] && [ -z "$OUT" ] && contains "$ERR" 'PR URL does not name the requested repository' &&
        ok "matching PR number in another repository is refused" || bad "foreign local PR accepted: $RC $ERR"
else
    expect_local_platform_refusal "foreign local PR"
fi
node -e 'const fs=require("node:fs"),f=process.argv[1],r=JSON.parse(fs.readFileSync(f,"utf8")); r.url="HTTPS://GITHUB.COM/EVANHARMON1/HARMON-DEVKIT/pull/634/"; fs.writeFileSync(f,JSON.stringify(r))' "$d/pr.json"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" run_report "$d" \
    --repo EVANHARMON1/HARMON-DEVKIT --pr "$PR" --run run-6001-further-along --record-dir "$d/records" --local-unverified
if [ "$LOCAL_PLATFORM" = linux ]; then
    [ "$RC" -eq 13 ] && ok "local PR repository binding is case-insensitive" || bad "normalized local PR refused: $RC $ERR"

else
    expect_local_platform_refusal "case-insensitive local PR"
fi
echo "==> local PR binding follows the fetched Enterprise host"
node --input-type=module -e '
  import fs from "node:fs"
  import {chainDigest} from "./ai/skills/universal/dev-flow-support/assets/run-record.mjs"
  const [file,prFile]=process.argv.slice(1)
  const r=JSON.parse(fs.readFileSync(file,"utf8")), pr=JSON.parse(fs.readFileSync(prFile,"utf8"))
  r.pr.url="https://git.example.test/evanharmon1/harmon-devkit/pull/634"
  const entry=r.pr_bindings[0]; entry.url=r.pr.url
  entry.digest=chainDigest({number:entry.number,url:entry.url,bound_at:entry.bound_at},entry.prev_digest)
  pr.url=r.pr.url
  fs.writeFileSync(file,JSON.stringify(r)); fs.writeFileSync(prFile,JSON.stringify(pr))
' "$d/records/run-6001-further-along/run.json" "$d/pr.json"
GH_HOST=git.example.test GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" run_report "$d" \
    --repo evanharmon1/harmon-devkit --pr "$PR" --run run-6001-further-along --record-dir "$d/records" --local-unverified
if [ "$LOCAL_PLATFORM" = linux ]; then
    [ "$RC" -eq 13 ] && contains "$OUT" 'git.example.test' &&
        ok "local binding accepts the host already resolved by gh" || bad "Enterprise local binding refused: $RC $ERR"
else
    expect_local_platform_refusal "Enterprise local PR"
fi
cp "$FIXTURES/further-along.json" "$d/records/run-6001-further-along/run.json"
make_pr_json "$d/pr.json" "$d/body"

GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" run_report "$d" \
    --repo o/r --pr "$PR" --run run-6000-fresh-kickoff --record-dir "$d/records" --local-unverified
if [ "$LOCAL_PLATFORM" = linux ]; then
    [ "$RC" -eq 13 ] && contains "$OUT" "no PR is recorded locally; this record is not bound to PR #$PR — unverified" &&
        ok "local record without a PR explicitly labels the requested PR as unbound" || bad "unbound PR missing: $RC $ERR"

else
    expect_local_platform_refusal "unbound local PR"
fi
# Exercise both authenticated success and authenticated missing-record with
# --run: neither may render the local record. Existing fixtures supply the
# same verified trajectory consumed throughout this suite.
echo "==> unavailable validation is operational, never a schema rejection"
validator_pkg="$TMPROOT/local-validator-failure"
validator_report="$(vendored_report "$validator_pkg")"
mkdir -p "$validator_pkg/skills/dev-flow-support/assets"
validator_stub="$validator_pkg/skills/dev-flow-support/assets/validate-result-schemas.mjs"
make_stats "$d/validator-stats.mjs" 1
for failure in signal no-output runtime; do
    case "$failure" in
    signal) printf '%s\n' 'process.kill(process.pid, "SIGTERM")' >"$validator_stub" ;;
    no-output) printf '%s\n' 'process.exitCode = 0' >"$validator_stub" ;;
    runtime) printf '%s\n' 'throw new Error("validator runtime unavailable")' >"$validator_stub" ;;
    esac
    RC=0
    OUT="$(PATH="$d/bin:$PATH" node "$validator_report" "${local_args[@]}" \
        --trusted-actor-id "$ACTOR" --stats-script "$d/validator-stats.mjs" --local-unverified 2>"$d/stderr")" || RC=$?
    ERR="$(cat "$d/stderr")"
    if [ "$LOCAL_PLATFORM" = linux ]; then
        [ "$RC" -eq 1 ] && [ -z "$OUT" ] && contains "$ERR" 'local run schema validator' &&
            ok "$failure validator failure is operational exit 1" || bad "$failure validator misclassified: $RC $ERR"
    else
        expect_local_platform_refusal "$failure local validator"
    fi
done

echo "==> trusted evidence ignores the local flag"
make_gh "$d"
make_trajectory "$FIXTURES/fresh-kickoff.json" "$d/trajectory.json"
make_stats "$d/stats.mjs" 0 "$d/trajectory.json"
run_report "$d" "${local_args[@]}" --stats-script "$d/stats.mjs"
verified_out="$OUT" verified_err="$ERR"
run_report "$d" "${local_args[@]}" --stats-script "$d/stats.mjs" --local-unverified
[ "$RC" -eq 0 ] && [ "$OUT" = "$verified_out" ] && [ "$ERR" = "$verified_err" ] &&
    ok "verified path ignores local flag byte-for-byte" || bad "verified path changed: $RC $ERR"
# Trusted marker discovery does not need local inputs; the flag must be
# ignored even when the caller provided no --run or --record-dir.
trusted_dir="$TMPROOT/local-flag-trusted-marker"
scaffold "$trusted_dir" further-along "body"
evidence_marker_file "$trusted_dir/c1" run-6001-further-along challenge pr -
set_comments "$trusted_dir/comments" "$PR" "$trusted_dir/c1"
GH_PR_JSON="$trusted_dir/pr.json" GH_COMMENTS_DIR="$trusted_dir/comments" \
    run_report "$trusted_dir" --repo o/r --pr "$PR" --stats-script "$trusted_dir/stats.mjs"
trusted_out="$OUT" trusted_err="$ERR"
GH_PR_JSON="$trusted_dir/pr.json" GH_COMMENTS_DIR="$trusted_dir/comments" \
    run_report "$trusted_dir" --repo o/r --pr "$PR" --stats-script "$trusted_dir/stats.mjs" --local-unverified
[ "$RC" -eq 0 ] && [ "$OUT" = "$trusted_out" ] && [ "$ERR" = "$trusted_err" ] &&
    ok "trusted marker discovery ignores local flag without requiring local inputs" || bad "trusted marker flag changed output: $RC $ERR"

# Probe A3: ordinary explicit-run reporting must not be redirected by the flag.
make_trajectory "$FIXTURES/fresh-kickoff.json" "$trusted_dir/trajectory.json"
make_stats "$trusted_dir/stats.mjs" 0 "$trusted_dir/trajectory.json"
for flag in off on; do
    extra=()
    [ "$flag" = on ] && extra=(--local-unverified)
    GH_PR_JSON="$trusted_dir/pr.json" GH_COMMENTS_DIR="$trusted_dir/comments" \
        run_report "$trusted_dir" --repo o/r --pr "$PR" --run run-6000-fresh-kickoff \
        --record-dir "$d/records" --stats-script "$trusted_dir/stats.mjs" "${extra[@]}"
    if [ "$flag" = off ]; then a3_out="$OUT" a3_err="$ERR" a3_rc="$RC"; fi
done
[ "$RC" -eq 0 ] && [ "$RC" -eq "$a3_rc" ] && [ "$OUT" = "$a3_out" ] && [ "$ERR" = "$a3_err" ] &&
    contains "$OUT" 'run-6000-fresh-kickoff' && ! contains "$OUT" 'local record, not authenticated' &&
    ok "A3 flag preserves explicit verified run despite another trusted PR run" || bad "A3 verified path changed: $RC $ERR"
make_stats "$trusted_dir/stats.mjs" 1
for flag in off on; do
    extra=()
    [ "$flag" = on ] && extra=(--local-unverified)
    GH_PR_JSON="$trusted_dir/pr.json" GH_COMMENTS_DIR="$trusted_dir/comments" \
        run_report "$trusted_dir" --repo o/r --pr "$PR" --run run-6000-fresh-kickoff \
        --record-dir "$d/records" --stats-script "$trusted_dir/stats.mjs" "${extra[@]}"
    if [ "$flag" = off ]; then missing_out="$OUT" missing_err="$ERR" missing_rc="$RC"; fi
done
[ "$RC" -eq 10 ] && [ "$RC" -eq "$missing_rc" ] && [ "$OUT" = "$missing_out" ] && [ "$ERR" = "$missing_err" ] &&
    ok "A1 trusted PR guard prevents unrelated local fallback without selecting another run" || bad "trusted PR missing fell back: $RC $ERR"

echo "==> a trusted marker naming the requested missing run is deleted-entry tampering"
GH_PR_JSON="$trusted_dir/pr.json" GH_COMMENTS_DIR="$trusted_dir/comments" \
    run_report "$trusted_dir" --repo o/r --pr "$PR" --stats-script "$trusted_dir/stats.mjs"
deleted_out="$OUT" deleted_err="$ERR" deleted_rc="$RC"
GH_PR_JSON="$trusted_dir/pr.json" GH_COMMENTS_DIR="$trusted_dir/comments" \
    run_report "$trusted_dir" --repo o/r --pr "$PR" --run run-6001-further-along \
    --record-dir "$d/records" --stats-script "$trusted_dir/stats.mjs" --local-unverified
[ "$RC" -eq 11 ] && [ "$deleted_rc" -eq 11 ] && [ "$OUT" = "$deleted_out" ] && [ "$ERR" = "$deleted_err" ] &&
    contains "$ERR" 'deleted-entry tampering' &&
    ok "same-run trusted guard preserves ordinary deleted-entry stderr and exit 11" || bad "deleted entry downgraded: $RC $ERR"

echo "==> local guard uses full read-only discovery"
set_comments "$trusted_dir/comments" "$PR"
evidence_marker_file "$trusted_dir/issue-marker" run-6001-further-along challenge issue 1
set_comments "$trusted_dir/comments" 6001 "$trusted_dir/issue-marker"
for tier in closing non-closing token; do
    case "$tier" in
    closing)
        write_file "$trusted_dir/body" "body"
        CLOSING='[{"number":6001}]' make_pr_json "$trusted_dir/pr.json" "$trusted_dir/body"
        ;;
    non-closing)
        write_file "$trusted_dir/body" 'Refs #6001'
        make_pr_json "$trusted_dir/pr.json" "$trusted_dir/body"
        ;;
    token)
        write_file "$trusted_dir/body" 'Run: run-6001-further-along'
        make_pr_json "$trusted_dir/pr.json" "$trusted_dir/body"
        ;;
    esac
    for flag in off on; do
        extra=()
        [ "$flag" = on ] && extra=(--local-unverified)
        GH_PR_JSON="$trusted_dir/pr.json" GH_COMMENTS_DIR="$trusted_dir/comments" \
            run_report "$trusted_dir" --repo o/r --pr "$PR" --run run-6000-fresh-kickoff \
            --record-dir "$d/records" --stats-script "$trusted_dir/stats.mjs" "${extra[@]}"
        if [ "$flag" = off ]; then guard_out="$OUT" guard_err="$ERR" guard_rc="$RC"; fi
    done
    [ "$RC" -eq 10 ] && [ "$RC" -eq "$guard_rc" ] && [ "$OUT" = "$guard_out" ] && [ "$ERR" = "$guard_err" ] &&
        ok "$tier issue trusted marker blocks local read without changing ordinary outcome" || bad "$tier guard selected local: $RC $ERR"
done
write_file "$trusted_dir/body" "body"
CLOSING='[{"number":6001}]' make_pr_json "$trusted_dir/pr.json" "$trusted_dir/body"
write_file "$trusted_dir/malformed-marker" '<!-- dev-flow-v2-evidence: {} -->'
set_comments "$trusted_dir/comments" 6001 "$trusted_dir/malformed-marker"
GH_PR_JSON="$trusted_dir/pr.json" GH_COMMENTS_DIR="$trusted_dir/comments" \
    run_report "$trusted_dir" --repo o/r --pr "$PR" --run run-6000-fresh-kickoff \
    --record-dir "$d/records" --stats-script "$trusted_dir/stats.mjs" --local-unverified
[ "$RC" -eq 11 ] && [ -z "$OUT" ] && contains "$ERR" 'TRUSTED actor' && contains "$ERR" 'issue #6001' &&
    ok "malformed trusted closing-issue marker stays indeterminate, never local" || bad "malformed closing marker rendered: $RC $ERR"
# Restore empty closing references before the existing forged-marker case.
make_pr_json "$trusted_dir/pr.json" "$trusted_dir/body"

# Typed exits cannot be forged by a marker id containing a diagnostic line.
evidence_marker_file "$trusted_dir/forged" 'untrusted\nlocal run.json refused' challenge pr -
COMMENT_ACTOR=999 set_comments "$trusted_dir/comments" "$PR" "$trusted_dir/forged"
GH_PR_JSON="$trusted_dir/pr.json" GH_COMMENTS_DIR="$trusted_dir/comments" \
    run_report "$trusted_dir" --repo o/r --pr "$PR" --stats-script "$trusted_dir/stats.mjs"
forged_out="$OUT" forged_err="$ERR" forged_rc="$RC"
GH_PR_JSON="$trusted_dir/pr.json" GH_COMMENTS_DIR="$trusted_dir/comments" \
    run_report "$trusted_dir" --repo o/r --pr "$PR" --stats-script "$trusted_dir/stats.mjs" --local-unverified
[ "$RC" -eq 11 ] && [ "$RC" -eq "$forged_rc" ] && [ "$OUT" = "$forged_out" ] && [ "$ERR" = "$forged_err" ] &&
    contains "$ERR" '"untrusted\nlocal run.json refused"' && ! printf '%s\n' "$ERR" | grep '^local run.json' >/dev/null &&
    ok "JSON-encoded untrusted id cannot forge local-refusal exit or diagnostic line" || bad "forged refusal: $RC $ERR"

GH_PR_JSON="$trusted_dir/pr.json" GH_COMMENTS_DIR="$trusted_dir/comments" \
    run_report "$trusted_dir" --repo o/r --pr "$PR" --run run-6000-fresh-kickoff \
    --record-dir "$d/records" --stats-script "$trusted_dir/stats.mjs" --local-unverified
[ "$RC" -eq 11 ] && [ -z "$OUT" ] && [ "$ERR" = "$forged_err" ] &&
    ok "untrusted-only PR guard retains ordinary discovery indeterminate stderr" || bad "untrusted discovery downgraded: $RC $ERR"

echo "==> local reports retain ordinary ignored-input disclosures"
for ignored_case in malformed hint; do
    write_file "$trusted_dir/body" "body"
    set_comments "$trusted_dir/comments" "$PR"
    if [ "$ignored_case" = malformed ]; then
        write_file "$trusted_dir/ignored-marker" '<!-- dev-flow-v2-evidence: {} -->'
        COMMENT_ACTOR=999 set_comments "$trusted_dir/comments" "$PR" "$trusted_dir/ignored-marker"
    else
        write_file "$trusted_dir/body" 'Refs other/repo#5'
    fi
    make_pr_json "$trusted_dir/pr.json" "$trusted_dir/body"
    GH_PR_JSON="$trusted_dir/pr.json" GH_COMMENTS_DIR="$trusted_dir/comments" \
        run_report "$trusted_dir" --repo o/r --pr "$PR" --stats-script "$trusted_dir/stats.mjs"
    disclosure_rc="$RC"
    disclosure="$(printf '%s\n' "$ERR" | grep '^retro-run-report: ignoring ' || true)"
    GH_PR_JSON="$trusted_dir/pr.json" GH_COMMENTS_DIR="$trusted_dir/comments" \
        run_report "$trusted_dir" --repo o/r --pr "$PR" --run run-6000-fresh-kickoff \
        --record-dir "$d/records" --stats-script "$trusted_dir/stats.mjs" --local-unverified
    if [ "$LOCAL_PLATFORM" = linux ]; then
        [ "$disclosure_rc" -eq 10 ] && [ "$RC" -eq 13 ] && [ -n "$disclosure" ] && [ "$ERR" = "$disclosure" ] &&
            ok "$ignored_case input disclosure matches ordinary discovery before local rendering" || bad "lost ignored $ignored_case disclosure: $RC $ERR"
    else
        local_disclosure="$(printf '%s\n' "$ERR" | grep '^retro-run-report: ignoring ' || true)"
        if [ "$disclosure_rc" -eq 10 ] && [ -n "$disclosure" ] && [ "$local_disclosure" = "$disclosure" ]; then
            expect_local_platform_refusal "$ignored_case input disclosure"
        else
            bad "lost ignored $ignored_case disclosure before platform refusal: $RC $ERR"
        fi
    fi
done
write_file "$trusted_dir/body" "body"
make_pr_json "$trusted_dir/pr.json" "$trusted_dir/body"

echo "==> documented local-mode absence and guard error exits"
mkdir -p "$d/records/no-local-record"
run_report "$trusted_dir" --repo o/r --run no-local-record --record-dir "$d/records" \
    --stats-script "$trusted_dir/stats.mjs" --local-unverified
if [ "$LOCAL_PLATFORM" = linux ]; then
    [ "$RC" -eq 10 ] && [ -z "$OUT" ] && contains "$ERR" 'run-not-found' &&
        ok "missing record in a proven directory preserves exit 10" || bad "missing local exit: $RC $ERR"
else
    expect_local_platform_refusal "absent record in a real directory"
fi
run_report "$trusted_dir" --repo o/r --run no-local-record --record-dir "$d/records" \
    --stats-script "$trusted_dir/stats.mjs" --local-unverified --as-of 2026-08-30T09:00:00Z
[ "$RC" -eq 2 ] && [ -z "$OUT" ] && contains "$ERR" '--as-of is unavailable' &&
    ok "attempted local as-of is usage exit 2 even when local record is missing" || bad "missing local as-of: $RC $ERR"
GH_FAIL_ISSUE="$PR" GH_FAIL_ISSUE_STATUS=503 \
    GH_PR_JSON="$trusted_dir/pr.json" GH_COMMENTS_DIR="$trusted_dir/comments" \
    run_report "$trusted_dir" --repo o/r --pr "$PR" --run run-6000-fresh-kickoff \
    --record-dir "$d/records" --stats-script "$trusted_dir/stats.mjs" --local-unverified
[ "$RC" -eq 1 ] && [ -z "$OUT" ] && contains "$ERR" 'HTTP 503' &&
    ok "operational PR-comment guard failure exits 1" || bad "operational guard failure: $RC $ERR"
set_comments "$trusted_dir/comments" "$PR"
write_file "$trusted_dir/body" 'Refs #999999'
make_pr_json "$trusted_dir/pr.json" "$trusted_dir/body"
GH_FAIL_ISSUE=999999 GH_FAIL_ISSUE_STATUS=503 \
    GH_PR_JSON="$trusted_dir/pr.json" GH_COMMENTS_DIR="$trusted_dir/comments" \
    run_report "$trusted_dir" --repo o/r --pr "$PR" --run run-6000-fresh-kickoff \
    --record-dir "$d/records" --stats-script "$trusted_dir/stats.mjs" --local-unverified
[ "$RC" -eq 11 ] && [ -z "$OUT" ] && contains "$ERR" 'could not be read reliably' &&
    ok "indeterminate hint guard read exits 11" || bad "hint guard failure: $RC $ERR"
node "$REPORT" --help >"$trusted_dir/help.txt"
grep -q 'records exit 14' "$trusted_dir/help.txt" &&
    grep -q 'Linux-only' "$trusted_dir/help.txt" &&
    grep -q 'an unsupported platform' "$trusted_dir/help.txt" &&
    grep -q 'local descriptor containment cannot be established on this platform' "$trusted_dir/help.txt" &&
    ok "local flag help documents Linux-only reads and both exit 14 causes" || bad "local help omits refusal contract"

grep -q '| 14 | Refused local record:' ai/skills/universal/retro/SKILL.md &&
    grep -q 'are \*\*Linux-only\*\*' ai/skills/universal/retro/SKILL.md &&
    grep -q 'or an unsupported platform' ai/skills/universal/retro/SKILL.md &&
    grep -q 'local descriptor containment cannot be established on this platform' ai/skills/universal/retro/SKILL.md &&
    grep -q 'Never describe this local refusal as GitHub evidence tampering' ai/skills/universal/retro/SKILL.md &&
    ! grep -q 'stderr names `local run.json`' ai/skills/universal/retro/SKILL.md &&
    ok "typed local exit 14 replaces stderr-substring classification" || bad "local refusal docs missing"

for status in record-missing indeterminate; do
    if [ "$status" = record-missing ]; then
        printf '%s\n' '{"status":"record-missing"}' >"$d/missing.json"
        make_stats "$d/stats.mjs" 1 "$d/missing.json"
    else
        make_stats "$d/stats.mjs" 3
    fi
    run_report "$d" "${local_args[@]}" --stats-script "$d/stats.mjs"
    ordinary_out="$OUT" ordinary_err="$ERR" ordinary_rc="$RC"
    run_report "$d" "${local_args[@]}" --stats-script "$d/stats.mjs" --local-unverified
    [ "$RC" -eq 11 ] && [ "$RC" -eq "$ordinary_rc" ] && [ "$OUT" = "$ordinary_out" ] && [ "$ERR" = "$ordinary_err" ] &&
        ok "$status exit 11 is byte-identical with or without the flag" || bad "$status path changed: $RC $ERR"
done
grep -q '| 13 | `local-unverified`' ai/skills/universal/retro/SKILL.md &&
    grep -q 'After \*\*only\*\* exit 10 `no-run-record` or `run-not-found`' ai/skills/universal/retro/SKILL.md &&
    ok "skill documents distinct code and permitted local fallback" || bad "local exit documentation missing"

# ---------------------------------------------------------------------------

echo ""
echo "==> authorized ceilings appear beside the original caps in Markdown and JSON"
d="$TMPROOT/authorized-ceiling"
scaffold "$d" further-along "$POLICY_SECTION"
node -e 'const fs=require("fs"), p=process.argv[1], d=JSON.parse(fs.readFileSync(p)); d.authorized_ceiling={challenge:4,review:5,integration:6}; fs.writeFileSync(p,JSON.stringify(d))' "$d/trajectory.json"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
[ "$RC" -eq 0 ] && contains "$OUT" 'cap 3 (disclosed, unverified); authorized ceiling 4' &&
    contains "$OUT" 'cap 3 (disclosed, unverified); authorized ceiling 5' &&
    contains "$OUT" 'cap 4 (disclosed, unverified); authorized ceiling 6' &&
    ok "authorized ceilings accompany unchanged caps" || bad "authorization Markdown: $RC $ERR $OUT"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs" --json
[ "$RC" -eq 0 ] && jq -e '.measurements.stages[] | select(.stage == "challenge") | .cap == 3 and .authorized_ceiling == 4' <<<"$OUT" >/dev/null &&
    jq -e '.measurements.stages[] | select(.stage == "review") | .cap == 3 and .authorized_ceiling == 5' <<<"$OUT" >/dev/null &&
    ok "authorization ceiling is in the JSON stage projection" || bad "authorization JSON: $RC $ERR $OUT"

echo "==> finder grouping and closed gap references"
d="$TMPROOT/finder-grouping"
scaffold "$d" further-along "$POLICY_SECTION"
node - "$d/trajectory.json" <<'NODE'
const fs = require('node:fs')
const p = process.argv[2], t = JSON.parse(fs.readFileSync(p))
t.findings_by_stage_finder = { challenge: { 'codex-adversarial': 3 }, review: { 'codex-verification': 2 } }
t.findings_by_stage_finder_source = 'retained-pass-files'
t.retained_record_findings_by_stage_finder = { integration: { 'codex-cloud': 1, human: 2 } }
fs.writeFileSync(p, JSON.stringify(t))
NODE
mkdir -p "$d/records"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs" --record-dir "$d/records"
REPORT_TEXT="$OUT" node <<'NODE'
const assert = require('node:assert/strict'), text = process.env.REPORT_TEXT
const section = stage => text.split('### Stage `' + stage + '`')[1]?.split('\n### ')[0] || ''
assert.match(section('challenge'), /Findings by finder \(retained pass files for rounds with authenticated evidence; pass contents not verified by GitHub\):\n  - codex-adversarial: 3/)
assert.match(section('review'), /codex-verification: 2/)
assert.ok(!text.includes('authenticated pass evidence'))
assert.match(section('integration'), /Findings by finder \(retained-record evidence, not verified by GitHub\):\n  - codex-cloud: 1\n  - human: 2/)
assert.match(section('integration'), /Rounds\/passes\/findings: not measured/)
NODE
[ "$?" -eq 0 ] && [ "$RC" -eq 0 ] && ok "finder counts per stage preserve integration evidence boundary" || bad "finder grouping exit $RC"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs" --json
REPORT_JSON="$OUT" node <<'NODE'
const assert = require('node:assert/strict'), report = JSON.parse(process.env.REPORT_JSON)
// Closed-issue fixture: keep entries out of the not-measurable issue map.
const closed = new Set(['harmon-devkit#663', 'harmon-devkit#753', 'harmon-devkit#779'])
const check = entries => {
  for (const entry of entries) {
    // A gap measured from this run's own rounds names no issue; one that
    // does name an issue must name an open one.
    if (entry.issue === null) continue
    const references = entry.issue.match(/harmon-devkit#[0-9]+/g) || []
    assert.ok(references.length > 0)
    for (const reference of references) assert.ok(!closed.has(reference), reference)
  }
}
check(report.unavailable)
assert.throws(() => check([{ issue: 'harmon-devkit#663 successors' }]))
assert.deepEqual(report.unavailable, [])
assert.deepEqual(report.measurements.stages.find(s => s.stage === 'review').findings_by_finder, { 'codex-verification': 2 })
assert.equal(report.measurements.stages.find(s => s.stage === 'review').findings_by_finder_source, 'retained-pass-files')
NODE
[ "$?" -eq 0 ] && [ "$RC" -eq 0 ] && ok "not-measurable references exclude the closed-issue fixture" || bad "closed issue reference check exit $RC"

echo "==> local-record measurement with empty maps reports no findings =="
node - "$d/trajectory.json" <<'NODE'
const fs = require('node:fs'), p = process.argv[2], t = JSON.parse(fs.readFileSync(p))
t.rounds = []
t.findings_by_stage_finder = {}
t.retained_record_findings_by_stage_finder = { integration: {} }
fs.writeFileSync(p, JSON.stringify(t))
NODE
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
REPORT_TEXT="$OUT" node <<'NODE'
const assert = require('node:assert/strict'), text = process.env.REPORT_TEXT
const section = stage => text.split('### Stage `' + stage + '`')[1]?.split('\n### ')[0] || ''
for (const stage of ['challenge', 'review', 'integration']) {
  assert.match(section(stage), /Findings by finder .*:\n  - No findings recorded\./)
  assert.ok(!section(stage).includes('unavailable from this harvester'), stage)
}
NODE
[ "$?" -eq 0 ] && [ "$RC" -eq 0 ] && ok "empty confidence rounds and absent retained integrators report no findings" || bad "empty finder stage labels"

echo "==> comment-path integration counts are unmeasured, never an empty count =="
node - "$d/trajectory.json" <<'NODE'
const fs = require('node:fs'), p = process.argv[2], t = JSON.parse(fs.readFileSync(p))
t.retained_record_findings_by_stage_finder = null
fs.writeFileSync(p, JSON.stringify(t))
NODE
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
REPORT_TEXT="$OUT" node <<'NODE'
const assert = require('node:assert/strict'), text = process.env.REPORT_TEXT
const integration = text.split('### Stage `integration`')[1]?.split('\n### ')[0] || ''
assert.match(integration, /Findings by finder .*: not measured on this path — no retained run record was read/)
assert.ok(!integration.includes('No findings recorded'))
assert.ok(!integration.includes('unavailable from this harvester'))
NODE
[ "$?" -eq 0 ] && [ "$RC" -eq 0 ] && ok "unmeasured comment-path counts retain their reason" || bad "unmeasured finder label"
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs" --json
[ "$RC" -eq 0 ] && jq -e '.measurements.stages[] | select(.stage == "integration") | .retained_record_findings_by_finder == null' <<<"$OUT" >/dev/null &&
    ok "JSON preserves the unmeasured null" || bad "unmeasured null lost"

echo "==> integration-only findings do not become a run-wide no-findings claim =="
node - "$d/trajectory.json" <<'NODE'
const fs = require('node:fs'), p = process.argv[2], t = JSON.parse(fs.readFileSync(p))
t.rounds = []
t.findings_by_class_and_provenance = {}
t.findings_by_stage_finder = {}
t.retained_record_findings_by_stage_finder = { integration: { 'codex-cloud': 2 } }
fs.writeFileSync(p, JSON.stringify(t))
NODE
GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs"
REPORT_TEXT="$OUT" node <<'NODE'
const assert = require('node:assert/strict'), text = process.env.REPORT_TEXT
const integration = text.split('### Stage `integration`')[1]?.split('\n### ')[0] || ''
assert.match(integration, /  - codex-cloud: 2/)
assert.ok(text.split('\n').includes('No challenge or review findings were recorded for this run; integration findings, where retained, are listed in the integration section.'))
assert.ok(!text.includes('No findings recorded for this run.'))
NODE
[ "$?" -eq 0 ] && [ "$RC" -eq 0 ] && ok "the run-level line scopes its claim to challenge and review" || bad "integration-only finding summary"

# #1722: local pin disclosure preserves the gh evidence protocol.
echo "==> report identifies stale and current local skills pins (#1722)"
d="$TMPROOT/skills-pins"
scaffold "$d" further-along 'ordinary body'
original_report="$REPORT"
mkdir -p "$d/skills/retro/assets"
cp "$original_report" "$d/skills/retro/assets/retro-run-report.mjs"
REPORT="$d/skills/retro/assets/retro-run-report.mjs"
git -C "$d" init -q -b main
printf 'source:\n  ref: v1\n' >"$d/.skills-sync.yaml"
git -C "$d" add .skills-sync.yaml skills
git -C "$d" -c user.name=test -c user.email=test@example.test commit -qm 'old pin'
pin_old="$(git -C "$d" rev-parse HEAD)"
printf 'source:\n  ref: v2\n' >"$d/.skills-sync.yaml"
git -C "$d" -c user.name=test -c user.email=test@example.test commit -qam 'current pin'
pin_new="$(git -C "$d" rev-parse HEAD)"
git -C "$d" update-ref refs/remotes/origin/main "$pin_new"
git -C "$d" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
for pin_case in stale current provenance unpinned; do
    case "$pin_case" in
    stale) git -C "$d" checkout -q --detach "$pin_old" ;;
    current) git -C "$d" checkout -q --detach "$pin_new" ;;
    provenance) printf '# ref: v0 (abcdef)\n' >"$d/.SKILLS_PROVENANCE" ;;
    unpinned)
        rm "$d/.SKILLS_PROVENANCE"
        rm "$d/.skills-sync.yaml"
        ;;
    esac
    before_dir="$PWD"
    cd "$d"
    GH_LOG="$d/gh-$pin_case.log" GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
        run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs" --json
    cd "$before_dir"
    [ "$RC" -eq 0 ] || bad "pin case $pin_case: $RC $ERR"
    case "$pin_case" in
    stale) contains "$ERR" 'WARNING: report skills pin v1 differs from default branch pin v2' && ok 'stale pin warning' || bad "$ERR" ;;
    current) contains "$OUT" '"pin": "v2"' && ! contains "$ERR" 'WARNING:' && ok 'current pin no warning' || bad "$ERR" ;;
    provenance) contains "$ERR" 'report skills pin v0 differs' && ok 'provenance takes precedence' || bad "$ERR" ;;
    unpinned) contains "$OUT" '"pin": "source-tree@' && ok 'source-tree fallback' || bad "$ERR" ;;
    esac
done
cmp -s "$d/gh-stale.log" "$d/gh-current.log" && ok 'pin disclosure adds no gh calls' || bad 'pin disclosure changed gh protocol'

REPORT="$original_report"

# Challenge r1: the report pin belongs to the executing package, across clones.
printf 'source:\n  ref: v2\n' >"$d/.skills-sync.yaml"
original_report="$REPORT"
for layout in extracted separate; do
    tools="$TMPROOT/$layout-tools"
    mkdir -p "$tools/skills/retro/assets"
    cp "$original_report" "$tools/skills/retro/assets/retro-run-report.mjs"
    REPORT="$tools/skills/retro/assets/retro-run-report.mjs"
    if [ "$layout" = separate ]; then
        git -C "$tools" init -q -b main
        printf 'source:\n  ref: v1\n' >"$tools/.skills-sync.yaml"
        git -C "$tools" add .
        git -C "$tools" -c user.name=test -c user.email=test@example.test commit -qm 'separate skill source'
    else
        printf '# ref: v1 (fixture)\n' >"$tools/skills/.SKILLS_PROVENANCE"
    fi
    before_dir="$PWD"
    cd "$d"
    GH_LOG="$d/gh-$layout.log" GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
        run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs" --json
    cd "$before_dir"
    [ "$RC" -eq 0 ] && contains "$OUT" '"pin": "v1"' && contains "$ERR" 'report skills pin v1 differs from default branch pin v2' &&
        ok "$layout tools disclose their own pin against current target" || bad "$layout pin attribution: $RC $OUT $ERR"
    cmp -s "$d/gh-current.log" "$d/gh-$layout.log" && ok "$layout disclosure adds no gh calls" || bad "$layout extra gh calls"
done
REPORT="$original_report"

# Challenge r2: source-owned tools disclose their own source commit, not dogfood pins.
source_tools="$TMPROOT/source-tools"
mkdir -p "$source_tools/ai/skills/universal/retro/assets"
cp "$original_report" "$source_tools/ai/skills/universal/retro/assets/retro-run-report.mjs"
REPORT="$source_tools/ai/skills/universal/retro/assets/retro-run-report.mjs"
printf 'source:\n  ref: dogfood-pin\n' >"$source_tools/.skills-sync.yaml"
git -C "$source_tools" init -q -b main
git -C "$source_tools" add .
git -C "$source_tools" -c user.name=test -c user.email=test@example.test commit -qm 'source tools with dogfood manifest'
git -C "$source_tools" update-ref refs/remotes/origin/main HEAD
git -C "$source_tools" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
source_short="$(git -C "$source_tools" rev-parse --short HEAD)"
for target_kind in same separate; do
    before_dir="$PWD"
    if [ "$target_kind" = same ]; then cd "$source_tools"; else cd "$d"; fi
    GH_LOG="$d/gh-source-$target_kind.log" GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
        run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs" --json
    cd "$before_dir"
    [ "$RC" -eq 0 ] && contains "$OUT" "\"pin\": \"source-tree@$source_short\"" && ok "$target_kind source tools report executing source SHA" || bad "$target_kind source pin: $RC $OUT $ERR"
    if [ "$target_kind" = same ]; then
        [ "$RC" -eq 0 ] && jq -e '.skills.default_pin == null' <<<"$OUT" >/dev/null && ! contains "$ERR" 'WARNING:' &&
            ok 'same-clone source tools exclude the dogfood default pin' || bad "dogfood pin leaked: $OUT $ERR"
    else
        contains "$ERR" "report skills pin source-tree@$source_short differs from default branch pin v2" &&
            ok 'source tools warn against separate consumer default pin' || bad "source warning missing: $ERR"
    fi
done
REPORT="$original_report"

# harmon-devkit#2011: policy-disclosure rendered by render-dev-flow.mjs parses in retro-run-report.mjs and reports caps without "Caps unknown".
render_script="$(dirname "$REPORT")/../../dev-flow-support/assets/render-dev-flow.mjs"
cat >"$d/policy.json" <<'JSON'
{"rigor":{"level":"thorough","source":"operator"},"rounds":{"challenge":4,"review":4,"integration":5,"remediation":5,"min_rounds":1}}
JSON
rendered_pd="$(node "$render_script" policy-disclosure --record "$d" --policy "$d/policy.json")"
node -e '
const fs = require("fs");
const prPath = process.argv[1];
const rendered = process.argv[2];
const pr = JSON.parse(fs.readFileSync(prPath, "utf8"));
pr.body = "Closes #1\n\n<!-- dev-flow:begin:policy-disclosure -->\n" + rendered + "\n<!-- dev-flow:end:policy-disclosure -->\n";
fs.writeFileSync(prPath, JSON.stringify(pr, null, 2));
' "$d/pr.json" "$rendered_pd"
GH_LOG="$d/gh-rendered-pd.log" GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
    run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs" --json
[ "$RC" -eq 0 ] && ! contains "$OUT" 'Caps unknown' && jq -e 'any(.. | objects; .stage? == "challenge" and .cap == 4)' <<<"$OUT" >/dev/null &&
    ok 'rendered policy-disclosure from render-dev-flow.mjs reports caps without Caps unknown' ||
    bad "rendered policy-disclosure failed in retro-run-report: $RC $OUT $ERR"

# Shared agreement table: check-pr-body and retro-run-report agree on every PR body case.
for case_spec in \
    $'valid|0|<!-- dev-flow:begin:policy-disclosure -->\nrigor: `thorough` (`operator`) → challenge ≤4, review ≤4, integration 5, remediation 5, min_rounds 1\n<!-- dev-flow:end:policy-disclosure -->\n' \
    $'exempt|0|<!-- dev-flow:begin:policy-disclosure -->\nrigor: `thorough` (`operator`) → challenge ≤4, review ≤4, integration 5 (+2 exempt), remediation 5, min_rounds 1\n<!-- dev-flow:end:policy-disclosure -->\n' \
    $'dup|1|<!-- dev-flow:begin:policy-disclosure -->\nrigor: `thorough` (`operator`) → challenge ≤4, review ≤4, integration 5, remediation 5, min_rounds 1\n<!-- dev-flow:end:policy-disclosure -->\n<!-- dev-flow:begin:policy-disclosure -->\nrigor: `thorough` (`operator`) → challenge ≤4, review ≤4, integration 5, remediation 5, min_rounds 1\n<!-- dev-flow:end:policy-disclosure -->\n' \
    $'unclosed|1|<!-- dev-flow:begin:policy-disclosure -->\nrigor: `thorough` (`operator`) → challenge ≤4, review ≤4, integration 5, remediation 5, min_rounds 1\n' \
    $'trailing|1|<!-- dev-flow:begin:policy-disclosure -->\nrigor: `thorough` (`operator`) → challenge ≤4, review ≤4, integration 5, remediation 5, min_rounds 1 trailing\n<!-- dev-flow:end:policy-disclosure -->\n'; do
    case_name="${case_spec%%|*}"
    rest="${case_spec#*|}"
    want_rc="${rest%%|*}"
    body_text="${rest#*|}"
    node -e '
const fs = require("fs");
const pr = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
pr.body = process.argv[2];
fs.writeFileSync(process.argv[1], JSON.stringify(pr, null, 2));
' "$d/pr.json" "$body_text"
    set +e
    printf '%s' "$body_text" | node "$render_script" check-pr-body >/dev/null 2>&1
    chk_rc=$?
    set -e
    [ "$chk_rc" -eq "$want_rc" ] && ok "check-pr-body agreement ($case_name)" || bad "check-pr-body agreement ($case_name): got $chk_rc, want $want_rc"
    GH_LOG="$d/gh-agree-$case_name.log" GH_PR_JSON="$d/pr.json" GH_COMMENTS_DIR="$d/comments" GH_USER_ID="$ACTOR" \
        run_report "$d" --repo o/r --pr "$PR" --stats-script "$d/stats.mjs" --json
    if [ "$want_rc" -eq 0 ]; then
        jq -e 'any(.. | objects; .stage? == "challenge" and .cap == 4)' <<<"$OUT" >/dev/null && ok "retro agreement ($case_name)" || bad "retro agreement ($case_name) expected cap=4"
    else
        jq -e 'any(.. | objects; .stage? == "challenge" and has("cap") and .cap == null)' <<<"$OUT" >/dev/null && ok "retro agreement ($case_name)" || bad "retro agreement ($case_name) expected cap=null"
    fi
done

echo "retro-run-report: $pass passed, $fail failed, $skip skipped"
[ "$fail" -eq 0 ]
