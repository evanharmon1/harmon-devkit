#!/usr/bin/env bash
# Regression tests for the integration-stage readiness gate, CI failure
# sightings and read-only gh wrapper (ai/skills/universal/integrate/assets/
# readiness-gate.sh, ci-failure-sightings.mjs and gh-ro.sh).
#
# The point of the gate is that no condition can be printed-and-promoted past:
# every fixture below asserts an exit code AND the machine token naming the
# decisive condition, and the full-pass fixture asserts the fingerprint is
# printed and stable. gh is stubbed on PATH; nothing talks to the network.
#
# The gate is NOT fully hermetic any more: it resolves render-dev-flow.sh and
# validate-result-schemas.mjs from the sibling `dev-flow-support` skill package
# (`$script_dir/../../dev-flow-support/assets`, harmon-devkit#974 — it used to
# reach for the checkout's `git rev-parse --show-toplevel`), so those two run
# for REAL against the record/integrator-result fixtures this file builds,
# rather than being stubbed. That is deliberate — it proves the integration,
# not just that the gate calls the right command name — and it is why `gate`
# below is called directly from its real path: a copy of the gate resolves its
# helpers relative to WHERE IT WAS COPIED, so any copied-gate fixture has to
# reproduce the package layout around it (see recheck_dir below, which does).

set -euo pipefail
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
assets="${repo_root}/ai/skills/universal/integrate/assets"
gate="${assets}/readiness-gate.sh"
ghro="${assets}/gh-ro.sh"
ghwb="${assets}/gh-write-broker.sh"
validator="${repo_root}/ai/skills/universal/dev-flow-support/assets/validate-result-schemas.mjs"
test_tmp="$(mktemp -d -t integrate-readiness-test-XXXXXX)"
trap 'rm -rf "$test_tmp"' EXIT

source_root="$repo_root"
# Execute tools from a current, isolated Git root, independent of the outer branch.
tool_root="${test_tmp}/tool-root"
mkdir -p "$tool_root"
cp -R "${source_root}/ai" "$tool_root/ai"
cp "${source_root}/.devflow.toml" "${source_root}/agent-registry.json" "$tool_root/"
# harmon-devkit#1474: every gate call that reaches its last step renders the
# policy disclosure, about half a second each. The block follows from the
# record's policy (and receipted effort observations), so this copy of the
# renderer wrapper remembers it per distinct policy. The first rendering of each
# policy, and every other projection, run the real renderer.
export DISCLOSURE_CACHE="${test_tmp}/disclosure-cache"
mkdir -p "$DISCLOSURE_CACHE"
tool_support="${tool_root}/ai/skills/universal/dev-flow-support/assets"
mv "${tool_support}/render-dev-flow.sh" "${tool_support}/render-dev-flow.real.sh"
cat >"${tool_support}/render-dev-flow.sh" <<'WRAPPER'
#!/usr/bin/env bash
# Builtins, cat and grep only: some cases run the gate on a minimal PATH.
set -euo pipefail
real="${BASH_SOURCE[0]%.sh}.real.sh"
# A case can log when the block is asked for, or make the rendering fail.
if [ "${1:-}" = policy-disclosure ]; then
    [ -z "${RENDER_LOG:-}" ] || printf 'RENDER %s\n' "$1" >>"$RENDER_LOG"
    if [ -f "${DISCLOSURE_FAIL_ONCE:-}" ]; then
        printf '%s\n' "$(<"$DISCLOSURE_FAIL_ONCE")" >&2
        rm -f "$DISCLOSURE_FAIL_ONCE"
        exit 1
    fi
    if [ -n "${DISCLOSURE_FAIL:-}" ]; then
        printf '%s\n' "$DISCLOSURE_FAIL" >&2
        exit 1
    fi
fi
if [ -z "${DISCLOSURE_CACHE:-}" ] || [ "$#" -ne 3 ] || [ "$1 $2" != "policy-disclosure --record" ] ||
    [ ! -f "$3/policy.json" ] || grep -qs invocation_observations "$3"/passes/*.json; then
    exec "$real" "$@"
fi
policy="$(<"$3/policy.json")"
entries=0
for key in "$DISCLOSURE_CACHE"/*.key; do
    [ -f "$key" ] || continue
    entries=$((entries + 1))
    if [ "$(<"$key")" = "$policy" ]; then
        cat "${key%.key}.block"
        exit 0
    fi
done
block="$("$real" "$@")"
printf '%s\n' "$block" >"$DISCLOSURE_CACHE/$entries.block"
printf '%s\n' "$policy" >"$DISCLOSURE_CACHE/$entries.key"
printf '%s\n' "$block"
WRAPPER
chmod +x "${tool_support}/render-dev-flow.sh"
git init -q -b main "$tool_root"
git -C "$tool_root" add ai .devflow.toml agent-registry.json
git -C "$tool_root" -c user.name=test -c user.email=test@example.test commit -qm 'controlled executing tools'
git -C "$tool_root" update-ref refs/remotes/origin/main HEAD
git -C "$tool_root" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
repo_root="$tool_root"
assets="$repo_root/ai/skills/universal/integrate/assets"
gate="$assets/readiness-gate.sh"
ghro="$assets/gh-ro.sh"
ghwb="$assets/gh-write-broker.sh"
validator="$repo_root/ai/skills/universal/dev-flow-support/assets/validate-result-schemas.mjs"

bin_dir="${test_tmp}/bin"
fixtures="${test_tmp}/fixtures"
record_dir="${test_tmp}/record"
log="${test_tmp}/gh.log"
mkdir -p "$bin_dir" "$fixtures" "$record_dir/adjudications" "$record_dir/passes"

fail() {
    # shell-robustness: ok — always exits, so its status is never read
    echo "FAIL: $*" >&2
    exit 1
}

sed -n '/^`release --state FILE/,/^`carry`/p' "$assets/check-codex-cloud-review.sh" |
    grep -F '`settle-reservation --state FILE --note REASON`' >/dev/null || fail 'checker header omits settlement recovery'

# Watchdog for gate invocations, same idiom as test-integrate-codex.sh: a
# fired watchdog means the helper hung, which is a distinct failure from any
# assertion below.
watchdog_bin=
if command -v timeout >/dev/null 2>&1; then
    watchdog_bin=timeout
elif command -v gtimeout >/dev/null 2>&1; then
    watchdog_bin=gtimeout
else
    fail "GNU timeout is required for the test suite's hang watchdog (coreutils; gtimeout on macOS)"
fi
# The watchdog only guards against a hang and never decides an assertion, so
# its bound is generous: a host busy with other gates must not trip it
# (harmon-devkit#2103). READINESS_TEST_WATCHDOG_SEC raises or lowers it.
watchdog_sec="${READINESS_TEST_WATCHDOG_SEC:-600}"
case "$watchdog_sec" in
'' | *[!0-9]* | 0*) fail "READINESS_TEST_WATCHDOG_SEC must be a positive integer, got: $watchdog_sec" ;;
esac

check_watchdog() {
    rc=$1
    label=$2
    output=$3
    [ "$rc" -ne 124 ] && [ "$rc" -ne 137 ] ||
        fail "$label: watchdog fired after ${watchdog_sec}s — genuinely hung, not an assertion mismatch: $output"
}

cat >"${bin_dir}/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$GH_LOG"

if [ -n "${SIGHTINGS_DIR:-}" ]; then
    # Only the two fixed GET shapes are accepted. Never route a fixture to GitHub.
    [[ "$1 $2 $3" == "api --method GET" ]] || exit 90
    shift 3
    allow_color=false
    if [[ "${1:-}" == --allow-escape-sequences ]]; then
        allow_color=true
        shift
        [[ "$1" == */logs ]] || exit 91
    fi
    [[ "$#" == 1 && "$1" == repos/example/repo/actions/* ]] || exit 92
    route=${1#repos/example/repo/actions/}
    route=${route//\//_}
    if [[ "$route" == workflows_* ]]; then
        [[ "$1" == "repos/example/repo/actions/workflows/7/runs?created=$SIGHTINGS_PERIOD&per_page=100&page="* ]] || exit 93
        route="runs_${route##*page=}"
    elif [[ "$route" == runs_*_jobs\?filter=all* ]]; then
        route="${route%%\?*}_${route##*page=}"
    fi
    if [[ -f "$SIGHTINGS_DIR/slow-$route" ]]; then sleep 1; fi
    if [[ -f "$SIGHTINGS_DIR/wait-$route" ]]; then
        until [[ -f "$SIGHTINGS_DIR/done-$(<"$SIGHTINGS_DIR/wait-$route")" ]]; do sleep 0.02; done
    fi
    if [[ "$allow_color" == false ]] && grep -q $'\033' "$SIGHTINGS_DIR/$route"; then exit 94; fi
    cat "$SIGHTINGS_DIR/$route"
    touch "$SIGHTINGS_DIR/done-$route"
    exit 0
fi

if [ "${1:-}" = pr ] && [ "${2:-}" = view ] &&
    [[ "$*" = *"--json baseRefOid --jq .baseRefOid"* ]]; then
    if [ -f "$GH_FIXTURES/asset-base" ]; then
        cat "$GH_FIXTURES/asset-base"
    else
        jq -r '.baseRefOid' "$GH_FIXTURES/pr-view.json"
    fi
    exit 0
fi

# Broker fixtures use the same gh log, with explicit read and post responses.
if [ -f "$GH_FIXTURES/broker-mode" ]; then
    if [ "${1:-}" = pr ] && [ "${2:-}" = view ]; then
        cat "$GH_FIXTURES/broker-pr.json"
        exit 0
    fi
    if [ "${1:-}" = api ]; then
        if [[ "$*" = *"--method GET"* ]]; then
            if [[ "$*" = *" user" ]]; then
                if [ -f "$GH_FIXTURES/broker-actor-id" ]; then
                    cat "$GH_FIXTURES/broker-actor-id"
                else
                    printf '77\n'
                fi
            else
                cat "$GH_FIXTURES/broker-comments.json"
                if [ -f "$GH_FIXTURES/broker-pr-after-scan.json" ]; then
                    cp "$GH_FIXTURES/broker-pr-after-scan.json" "$GH_FIXTURES/broker-pr.json"
                fi
            fi
            exit 0
        fi
        if [ -f "$GH_FIXTURES/broker-post-exit" ]; then
            exit "$(cat "$GH_FIXTURES/broker-post-exit")"
        fi
        jq --arg body "$4" '
            .[0] += [{id:9001, body:($body | sub("^body="; "")),
                      created_at:"2026-10-09T00:00:00Z", user:{id:77}}]
        ' "$GH_FIXTURES/broker-comments.json" >"$GH_FIXTURES/broker-comments.json.tmp"
        mv "$GH_FIXTURES/broker-comments.json.tmp" "$GH_FIXTURES/broker-comments.json"
        printf '9001\n'
        exit 0
    fi
    exit 90
fi

# gh-ro pass-through cases: exit with a scripted code so propagation is
# observable without any endpoint dispatch.
if [ -f "$GH_FIXTURES/ro-exit" ]; then
    exit "$(cat "$GH_FIXTURES/ro-exit")"
fi

if [ "${1:-}" = pr ] && [ "${2:-}" = view ]; then
    if [[ "$*" = *"--json baseRefOid --jq .baseRefOid"* ]]; then
        jq -r '.baseRefOid' "$GH_FIXTURES/pr-view.json"
        exit 0
    fi
    if [ -f "$GH_FIXTURES/fail-closing-references" ] &&
        [[ "$*" = *closingIssuesReferences* ]]; then
        exit 94
    fi
    count_file="$GH_FIXTURES/pr-view-count"
    count=0
    [ ! -f "$count_file" ] || count="$(cat "$count_file")"
    count=$((count + 1))
    printf '%s\n' "$count" >"$count_file"
    if [ "$count" -ge 3 ] && [ -f "$GH_FIXTURES/pr-view-third.json" ]; then
        file="$GH_FIXTURES/pr-view-third.json"
    elif [ "$count" -ge 2 ] && [ -f "$GH_FIXTURES/pr-view-second.json" ]; then
        file="$GH_FIXTURES/pr-view-second.json"
    else
        file="$GH_FIXTURES/pr-view.json"
    fi
    if [[ "$*" = *closingIssuesReferences* ]]; then
        linkage="$GH_FIXTURES/closing-view.json"
        if [ "$count" -ge 3 ] && [ -f "$GH_FIXTURES/second-closing-view.json" ]; then
            linkage="$GH_FIXTURES/second-closing-view.json"
        fi
        jq -c --slurpfile linkage "$linkage" \
            '. + $linkage[0]' "$file"
    else
        cat "$file"
    fi
    exit 0
fi

[ "${1:-}" = api ] || exit 90
shift
endpoint=
skip_next=0
for arg in "$@"; do
    if [ "$skip_next" = 1 ]; then
        skip_next=0
        continue
    fi
    case "$arg" in
    --paginate | --slurp) ;;
    --method | -F | -f | --jq | -q) skip_next=1 ;;
    *) [ -n "$endpoint" ] || endpoint=$arg ;;
    esac
done
[ -n "$endpoint" ] || exit 91

if [ -f "$GH_FIXTURES/fail-endpoint" ] &&
    grep -Fq "$(cat "$GH_FIXTURES/fail-endpoint")" <<<"$endpoint"; then
    if [ -f "$GH_FIXTURES/fail-body" ]; then
        cat "$GH_FIXTURES/fail-body"
    fi
    if [ -f "$GH_FIXTURES/fail-diagnostic" ]; then
        cat "$GH_FIXTURES/fail-diagnostic" >&2
    fi
    exit 92
fi

case "$endpoint" in
repos/*/rules/branches/*)
    if [ -f "$GH_FIXTURES/rules.pages.json" ]; then
        cat "$GH_FIXTURES/rules.pages.json"
    else
        # Legacy scenarios model a repo requiring every fixture context. New
        # required/optional/missing scenarios supply rules.pages.json explicitly.
        jq -cn --slurpfile runs "$GH_FIXTURES/check-runs.pages.json" \
            --slurpfile statuses "$GH_FIXTURES/statuses.pages.json" '
          [[{type:"required_status_checks",parameters:{required_status_checks:
            ([$runs[0][]?.check_runs[]?.name, $statuses[0][][]?.context] | unique |
             map({context:.,integration_id:null}))}}]]'
    fi
    exit 0
    ;;
repos/*/branches/*/protection/required_status_checks)
    if [ -f "$GH_FIXTURES/classic-checks.json" ]; then
        cat "$GH_FIXTURES/classic-checks.json"
    else
        printf '%s\n' '{"contexts":[],"checks":[]}'
    fi
    exit 0
    ;;
repos/*/contents/agent-registry.json*)
    # registry-stderr, when present, is a line gh writes beside a good answer.
    [ ! -f "$GH_FIXTURES/registry-stderr" ] || cat "$GH_FIXTURES/registry-stderr" >&2
    # registry-<ref>.b64, when present, is the registry as of that ref.
    file=registry.b64
    [ ! -f "$GH_FIXTURES/registry-${endpoint##*ref=}.b64" ] || file="registry-${endpoint##*ref=}.b64"
    ;;
user) file=user.json ;;
graphql)
    if [ -f "$GH_FIXTURES/threads.pages.json" ]; then
        if [[ "$*" = *--paginate* ]]; then
            cat "$GH_FIXTURES/threads.pages.json"
        else
            jq '.[0:1]' "$GH_FIXTURES/threads.pages.json"
        fi
    else
        # Review-thread IDs and root database IDs are separate API surfaces.
        # Default fixtures leave threads unresolved; cases resolve explicitly.
        jq -cn --slurpfile inline "$GH_FIXTURES/inline.pages.json" \
            --slurpfile resolved "$GH_FIXTURES/resolved-roots.json" '
          [{data:{repository:{pullRequest:{reviewThreads:{
            pageInfo:{hasNextPage:false,endCursor:null},
            nodes:[$inline[0][][] | select(.in_reply_to_id == null) |
              .id as $id | {id:("T"+($id|tostring)),
                isResolved:($resolved[0] | index($id) != null),
                comments:{nodes:[{databaseId:$id}]}}]}}}}}]'
    fi
    exit 0
    ;;

repos/*/pulls/*/comments*) file=inline.pages.json ;;
repos/*/pulls/*/reviews*) file=reviews.pages.json ;;
repos/*/issues/*/comments*) file=top.pages.json ;;
repos/*/issues/[0-9]*)
    issue_number="${endpoint##*/}"
    file="issue-${issue_number}.json"
    [ -f "$GH_FIXTURES/$file" ] || file=issue.json
    ;;
repos/*/commits/*/check-runs*) file=check-runs.pages.json ;;
repos/*/commits/*/statuses*) file=statuses.pages.json ;;
repos/*/actions/runs*) file=workflow-runs.pages.json ;;
repos/*/git/ref/heads/*) file=live-base.json ;;
repos/*/compare/*) file=compare.json ;;
repos/*/pulls/*) file=pr.json ;;
*) exit 93 ;;
esac
# The gate re-reads several surfaces before its verdict (checks twice, and
# every fingerprint surface once evaluated + once fresh); a second-<fixture>
# file, when present, is what the LATER fetches of that fixture see.
if [ -f "$GH_FIXTURES/second-$file" ] || [ -f "$GH_FIXTURES/third-$file" ]; then
    count_file="$GH_FIXTURES/count-$file"
    count=0
    [ ! -f "$count_file" ] || count="$(cat "$count_file")"
    count=$((count + 1))
    printf '%s\n' "$count" >"$count_file"
    if [ "$count" -ge 3 ] && [ -f "$GH_FIXTURES/third-$file" ]; then
        file="third-$file"
    elif [ "$count" -ge 2 ] && [ -f "$GH_FIXTURES/second-$file" ]; then
        file="second-$file"
    fi
fi
cat "$GH_FIXTURES/$file"
STUB
chmod +x "${bin_dir}/gh"

# Review round 2, finding `review-r2-codex-verification-3` (confirmed P2): the
# retry-delay case asserted a whole-second `date +%s` difference measured
# around the ENTIRE gate invocation, and the gate costs about a second on its
# own, so the assertion had zero headroom — replacing the sleep with a no-op
# left the suite green. Wall clock cannot pin this; the REQUEST can. This stub
# records what the gate asked to sleep for and returns immediately, so a case
# asserts the configured delay rather than hoping to observe it.
#
# It delegates to the real sleep whenever `SLEEP_CALL_LOG` is unset, so it can
# never silently remove a delay some future case actually depends on — and
# where no real sleep can be found it fails the suite rather than returning
# success, because those are the only two ways to keep that promise.
cat >"${bin_dir}/sleep" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [ -n "${SLEEP_CALL_LOG:-}" ]; then
    printf '%s\n' "$*" >>"$SLEEP_CALL_LOG"
    exit 0
fi
# Review round 3, finding `review-r3-codex-verification-5` (confirmed P3):
# this was `|| exit 0`, which is precisely the silent delay removal the
# comment above promises can never happen — and suite-wide rather than for one
# case. A harness that cannot honour a delay fails loudly.
# `SLEEP_REAL_PATH` exists for the same reason `CODEX_RECHECK_RETRY_DELAY`
# does: so a case can drive this branch. The lookup path was hardcoded, which
# made the refusal below unprovable -- and an unprovable guard is how the
# `|| exit 0` it replaced shipped in the first place.
real_sleep="$(PATH="${SLEEP_REAL_PATH:-/usr/bin:/bin}" command -v sleep)" || {
    printf 'test harness: no real sleep on PATH; refusing to skip a delay\n' >&2
    exit 1
}
exec "$real_sleep" "$@"
STUB
chmod +x "${bin_dir}/sleep"

export PATH="${bin_dir}:$PATH"
export GH_FIXTURES="$fixtures"
export GH_LOG="$log"

echo "==> CI failure sightings across branches, attempts and job moves"
python3 - "$assets" "$source_root/scripts/fixtures/ci-failure-sightings" "$test_tmp" <<'SIGHTINGS'
from datetime import datetime, timedelta
import json
import os
from pathlib import Path
import subprocess
import sys
from tempfile import mkdtemp
from urllib.parse import quote

assets, samples, tmp = map(Path, sys.argv[1:])
helper = assets / "ci-failure-sightings.mjs"
log = Path(os.environ["GH_LOG"])
start = "2026-12-15T00:00:00Z"
end = "2026-12-28T00:00:00Z"
step = dict(conclusion="failure", started_at=start, completed_at=end, name="Test")
run = dict(id=20, workflow_id=7, head_branch="feature", head_sha="a"*40, created_at=start, status="completed",
           run_attempt=1, conclusion="failure")
job = dict(id=30, run_id=20, run_attempt=1, name="new-job", completed_at=end,
           head_sha=run["head_sha"], steps=[step], conclusion="failure")
prior = dict(run, id=10, head_branch="main", run_attempt=2, conclusion="success")
old = dict(job, id=11, run_id=10, name="old-job", completed_at="2026-12-22T01:00:00Z")
green = dict(old, id=12, run_attempt=2, conclusion="success")


def page(key, items, count=None):
    return {key: items, "total_count": len(items) if count is None else count}


def sample(number):
    return (samples / f"{number}.txt").read_text()


def lines(*text):
    return "".join(f"2026-12-22T00:00:00.000Z {line}\n" for line in text)


def case(label, code, subject, history=None, *, days=None, program=helper, agent=False, **override):
    routes = Path(mkdtemp(dir=tmp, prefix="sightings-"))
    data = dict(jobs_30=job, runs_20=run, jobs_30_logs=subject, runs_20_jobs_1=page("jobs", [job]),
                runs_1=page("workflow_runs", [run, prior]), runs_10_jobs_1=page("jobs", [green, old]),
                jobs_11_logs=history if history is not None else lines("unidentified failure"))
    data.update(override)
    for name, value in data.items():
        path = routes / name
        if value is not None:
            path.write_text(value if isinstance(value, str) else json.dumps(value))
    log.write_text("")
    args = ["node", program, "--repo", "example/repo", "--job", "30"]
    if days is not None:
        args.extend(["--days", str(days)])
    since = datetime.strptime(end, "%Y-%m-%dT%H:%M:%SZ") - timedelta(days=14 if days is None else days)
    proc = subprocess.run(args, env=dict(os.environ, SIGHTINGS_DIR=str(routes),
                          SIGHTINGS_PERIOD=quote(f"{since:%Y-%m-%dT%H:%M:%SZ}..{end}"),
                          FOREMAN_DEVCONTAINER="agent" if agent else "dev"),
                          capture_output=True, text=True, timeout=30)
    assert proc.returncode == code, (label, proc.returncode, proc.stdout, proc.stderr)
    result = json.loads(proc.stdout)
    assert result["status"] == ["first-sighting", "seen-before", "could-not-tell"][code], (label, result)
    calls = log.read_text().splitlines()
    for call in calls:
        prefix = "api --method GET " + ("--allow-escape-sequences " if call.endswith("/logs") and not agent else "")
        assert call.startswith(prefix + "repos/example/repo/actions/"), (label, call)
    if code != 2:
        assert len(calls) == result["requests"] and result["logs"] >= 1, label
        assert any("workflows/7/runs?created=" in c and "&per_page=100&page=1" in c for c in calls)
        assert any("runs/10/jobs?filter=all&per_page=100&page=1" in c for c in calls)
    return result


# The fifteen sanitized excerpts retain job IDs and timestamps. Match each
# repeated signature to its predecessor, including the green second attempts.
families = {
    "test:setup-remote": [156121979021, 156573789702, 157177246238, 157761830462, 159532851858, 159610672031],
    "Test": [152276955873, 161141939068, 161224607966],
    "test:gate-runner": [160717289163, 160910642936],
}
for target, ids in families.items():
    previous = None
    for number in ids:
        current = sample(number)
        result = case(number, int(previous is not None), current, previous)
        assert result["test"] == target and len(result["failures"]) == 1, result
        previous = current
both = sample(159906736971)
case("unittest summary", 0, both, lines("FAILED (failures=1)"))
error = "ERROR: test_success_and_step_summary (__main__.ConcurrentFixture.test_success_and_step_summary)"
case("unittest error", 1, lines(error, "Traceback", "FAILED (errors=1)"), lines(error))
case("only unittest summary", 2, lines("FAILED (errors=1)"))
heading = "AssertionError [ERR_ASSERTION]: Expected values to be strictly equal:"
unclear = case("repeated heading", 2, lines(heading, "1 !== 2"), lines(heading, "3 !== 4"))
assert unclear["failures"][0]["ambiguous"][0]["line"] == heading and "colon" in unclear["reason"]
case("new heading", 0, lines(heading))
assert case("C owns the failing task chain", 0, both, sample(159918949983))["test"] == "test:verify-ci-parity"
assert case("D also appears in C's job", 1, sample(159918949983), both)["test"] == "test:consumer-pin-audit"
assert case("named closure failure", 0, sample(160343693545))["test"] == "test:dev-flow-exit"
diff = case("format diff before exit", 0, sample(160497939319))
assert diff["failures"][0]["line"] == "# commit made between that moment and the start of the gate (here: when the"

a = sample(159532851858)
b = sample(156121979021)
first = [run] + [dict(run, id=100+i, conclusion="success") for i in range(99)]
pages = dict(runs_1=page("workflow_runs", first, 101), runs_2=page("workflow_runs", [prior], 101))
result = case("1.60 vs 1.58 on page two", 1, a, b, **pages)
assert result["from"] == "2026-12-14T00:00:00.000Z"
assert result["failures"][0]["matches"] == [
    dict(run=10, job=11, name="old-job", branch="main", date=old["completed_at"], attempt=1, sha=run["head_sha"])]
case("no dependence on previous target or group", 1, a, lines("  AssertionError: hook   waited 7 s instead of returning at the short deadline"))
case("unnamed previous failure", 0, a, sample(160497939319))
case("truncated output in test name", 1, a, lines("PASS log truncated at newline") + b)
case("different assertion", 0, a, b.replace("short deadline", "long deadline"))
case("same PR, cancelled parent", 1, a, b, runs_1=page("workflow_runs", [run, dict(prior, head_branch="feature", conclusion="cancelled")]))
interrupted = dict(old, id=160977766191, name="test-skills", conclusion="cancelled",
                   steps=[dict(step, conclusion="cancelled")], completed_at="2026-12-27T05:51:28Z")
result = case("failure before cancellation", 1, lines("TEST FAIL: timed out waiting for the third runner to look twice more"),
              jobs_30=dict(job, name="test-skills"), runs_1=page("workflow_runs", [run, dict(prior, conclusion="cancelled")]),
              runs_10_jobs_1=page("jobs", [interrupted]), jobs_160977766191_logs=sample(160977766191))
assert result["failures"][0]["matches"][0]["job"] == 160977766191
case("timeout under another name", 1, a, b, runs_10_jobs_1=page("jobs", [dict(old, conclusion="timed_out")]))
skip = [interrupted, dict(old, name=job["name"], conclusion="cancelled", steps=[]),
        dict(old, id=13, conclusion="timed_out", steps=[])]
assert case("other cancellation or no steps", 0, a, b, runs_10_jobs_1=page("jobs", skip))["logs"] == 1
case("unreadable cancelled log", 2, a, jobs_30=dict(job, name="test-skills"), runs_10_jobs_1=page("jobs", [interrupted]))
case("nested timestamps", 1, lines("2026-12-29T12:10:10Z FAIL check"), lines("2026-12-20T07:05:01Z FAIL check"))
case("newer failure excluded", 0, a, b, runs_10_jobs_1=page("jobs", [green, dict(old, completed_at="2026-12-29T00:00:00Z")]))
consumer = lines("FAIL suite.case expected HTTP 403", "FAIL suite.case waited 2s")
result = case("several lines without Task", 1, consumer, lines("FAIL suite.case waited 3s"))
assert result["test"] == step["name"] and [x["status"] for x in result["failures"]] == ["first-sighting", "seen-before"]
case("all new", 0, consumer)
result = case("semantic numbers", 2, consumer, lines("FAIL suite.case expected HTTP 500"))
assert "403" in result["failures"][0]["line"] and "500" in result["failures"][0]["ambiguous"][0]["line"]
case("units", 2, lines("FAIL case 12 lines in 8 MiB"), lines("FAIL case 42 lines in 1 MiB"))
case("percentage", 2, lines("FAIL got 5%"), lines("FAIL got 6%"))
case("compound duration", 1, lines("FAIL case waited 1m02s"), lines("FAIL case waited 3m45s"))
case("decorated previous line", 1, a, lines("##[error]\x1b[31mAssertionError: hook waited 2s instead of returning at the short deadline\x1b[0m"))
case("same run, earlier attempt", 1, a, b, runs_20=dict(run, run_attempt=2),
     jobs_30=dict(job, run_attempt=2), runs_1=page("workflow_runs", [dict(run, run_attempt=2), prior]),
     runs_20_jobs_1=page("jobs", [dict(job, run_attempt=2), dict(old, id=17, run_id=20)]),
     jobs_17_logs=b, jobs_11_logs=lines("other failure"))
siblings = [dict(old, id=i, conclusion="skipped") for i in range(1000, 1099)]
case("job page two", 1, a, b, runs_10_jobs_1=page("jobs", [green] + siblings, 101),
     runs_10_jobs_2=page("jobs", [old], 101))
case("outside failed step", 2, a, jobs_30=dict(job, steps=[dict(step, started_at="2026-12-27T00:00:00Z")]))
case("exit only", 2, lines("FAIL: exit status 1"))
case("step without a target", 0, lines("AssertionError: no identifier"))
case("exit annotation alone", 2, lines("##[error]Process completed with exit code 1."))
case("missing step name", 2, consumer, jobs_30=dict(job, steps=[dict(step, name="")]))
case("temp paths", 1, lines("FAIL read /tmp/work.aBd891/file"), lines("FAIL read /tmp/work.PQ3456/file"))
case("commit IDs", 1, lines("FAIL sha a123456"), lines("FAIL sha " + "98bd"*10))
case("ordinary hex words", 0, lines("FAIL abcdefa"), lines("FAIL abcdefb"))
case("number only", 2, lines("FAIL 1234567"), lines("FAIL 1234568"))
case("duration", 1, lines("FAIL took 980ms"), lines("FAIL took 1m00.2s"))
case("duration crosses a second", 1, lines("FAIL after 980ms"), lines("FAIL after 1.02s"))
case("dot folders", 0, lines("FAIL /repo/.claude/file"), lines("FAIL /repo/.agents/file"))
case("temporary component", 1, lines("FAIL /tmp/name-a1B2c3/out"), lines("FAIL /tmp/name-z9Y8x7/out"))
case("runner temporary component", 1, lines("FAIL /work/_temp/one/out"), lines("FAIL /work/_temp/two/out"))
case("different files", 0, lines("FAIL /tmp/one/a/out"), lines("FAIL /tmp/two/b/log"))
case("64 digit ID", 1, lines("FAIL " + "abcd1234"*8), lines("FAIL " + "9876dcba"*8))
curl = lines("download", "curl: (56) connection reset", "##[error]Process completed with exit code 56.")
case("plain curl", 1, curl, lines("curl: (56) connection reset"))
case("cleanup in the same second", 1, curl + lines("Post job cleanup."), lines("curl: (56) connection reset"))
inner = lines('task: Failed to run task "inner": exit status 1', '::group::outer', '##[group]nested',
              'FAIL before', '##[endgroup]', 'FAIL after', '::endgroup::', 'FAIL unrelated',
              'task: Failed to run task "suite": task: Failed to run task "outer": exit status 1')
chosen = case("inner Task", 1, inner, lines("FAIL before"))
assert chosen["test"] == "outer" and [f["line"] for f in chosen["failures"]] == ["FAIL before", "FAIL after"]
case("stacked marks", 1, lines("##[error]✗ ✖ check failed"), lines("::error title=test:suite::check failed"))
stacked = lines("##[error]other", "::error title=suite::##[error]✗ real failure", "tail")
assert [f["line"] for f in case("annotated cross", 1, stacked, lines("real failure"))["failures"]] == ["real failure"]
case("workflow annotation", 1, lines("::error title=suite::real failure", "tail"), lines("real failure"))
trailer = 'task: Failed to run task "suite": exit status 1'
case("empty group", 1, lines("::group::suite", "::endgroup::", trailer, "connection reset"), lines("connection reset"))
case("status group", 1, lines("connection reset", "::group::suite", "exit 1", "::endgroup::", trailer), lines("connection reset"))
case("Task trailer", 1, lines("connection reset", trailer), lines("connection reset"))
case("only Task status", 2, lines('task: "suite" failed: exit status 1'))
cancelled = dict(prior, conclusion="cancelled", head_branch=None)
result = case("cancelled last attempt", 1, a, b, runs_1=page("workflow_runs", [run, cancelled]),
              runs_10_jobs_1=page("jobs", [old]))
assert result["failures"][0]["matches"][0]["branch"] == "unknown"
case("jobless first attempt", 0, a, runs_10_jobs_1=page("jobs", [green]))
case("jobless last attempt", 0, a, runs_10_jobs_1=page("jobs", [old]))
network = lines("##[error]download failed with HTTP 502", "##[error]Process completed with exit code 1.")
result = case("network", 1, network, network, jobs_30=dict(job, steps=[dict(step, name="Download")]))
assert result["test"] == "Download" and [r["line"] for r in result["failures"]] == ["download failed with HTTP 502"]
marks = lines("✖ other", "FAILED one", "--- FAIL: TestFoo (0.02s)", "##[error]secondary")
assert len(case("marks before annotations", 0, marks)["failures"]) == 3
case("BOM and start skew", 1, lines("setup", "\ufeffFAIL check").replace("\n2026", "\n\ufeff2026"),
     lines("FAIL check"), jobs_30=dict(job, steps=[dict(step, started_at="2026-12-22T00:00:01Z")]))
case("empty jobs", 0, a, runs_10_jobs_1=page("jobs", []))
case("active run with new attempt", 0, a, runs_1=page("workflow_runs", [run, dict(prior, status="in_progress", conclusion=None)]),
     runs_10_jobs_1=page("jobs", [dict(old, status="requested", conclusion=None)]))
case("non-failure conclusion", 0, a, b, runs_10_jobs_1=page("jobs", [green, dict(old, conclusion="startup_failure")]))
case("same outage", 0, a, runs_20_jobs_1=page("jobs", [job, dict(old, id=17, run_id=20)]), jobs_17_logs=b)
assert not any("/jobs/17/logs" in call for call in log.read_text().splitlines())
hostile = "FAIL suite.case \x1b[34m$(bad)\x1b[0m\t" + "x"*400
result = case("untrusted text", 0, lines(hostile))
shown = result["failures"][0]["line"]
assert len(shown) == 300 and shown.startswith("FAIL suite.case $(bad) ") and "$(bad)" not in log.read_text()
dirty = "\x1b[34m" + "z"*400 + "\x1b[0m"
evidence = case("job metadata", 1, a, b, runs_1=page("workflow_runs", [run, dict(prior, head_branch=dirty)]),
                runs_10_jobs_1=page("jobs", [green, dict(old, name=dirty)]))["failures"][0]["matches"][0]
assert evidence["branch"] == evidence["name"] == "z"*300
case("compare beyond display limit", 0, lines(hostile), lines(hostile + " different"))

for label, changed in [
    ("missing job", {"jobs_30": None}), ("missing run", {"runs_20": None}),
    ("missing subject name", {"jobs_30": dict(job, name=None)}),
    ("cancelled", {"jobs_30": dict(job, conclusion="cancelled")}),
    ("timeout", {"jobs_30": dict(job, conclusion="timed_out")}),
    ("obsolete attempt", {"runs_20": dict(run, run_attempt=2)}),
    ("expired current", {"jobs_30_logs": None}), ("expired prior", {"jobs_11_logs": None}),
    ("truncated", {"jobs_11_logs": b[:-1]}),
    ("empty log", {"jobs_11_logs": ""}), ("not a log", {"jobs_11_logs": "access denied\n"}),
    ("bad JSON", {"runs_1": "?"}), ("wrong workflow", {"runs_1": page("workflow_runs", [run, dict(prior, workflow_id=8)])}),
    ("page unavailable", {**pages, "runs_2": None}),
    ("count changed", {**pages, "runs_2": page("workflow_runs", [prior], 102)}),
    ("duplicate", {**pages, "runs_2": page("workflow_runs", [run], 101)}),
    ("short page", {"runs_1": page("workflow_runs", [run], 2)}),
    ("search ceiling", {"runs_1": page("workflow_runs", first, 1000)}),
    ("no current run", {"runs_1": page("workflow_runs", [prior])}),
    ("job list unavailable", {"runs_10_jobs_1": None}),
    ("job page missing", {"runs_10_jobs_1": page("jobs", [old], 2)}),
    ("no second job page", {"runs_10_jobs_1": page("jobs", [green] + siblings, 101), "runs_10_jobs_2": None}),
    ("wrong run", {"runs_10_jobs_1": page("jobs", [green, job])}),
    ("missing date", {"runs_10_jobs_1": page("jobs", [green, dict(old, completed_at=None)])}),
]:
    result = case(label, 2, a, lines("other failure"), **changed)
    assert result["reason"], label
    if label == "timeout":
        assert result["reason"] == "timed out, no failure line"


def skills_log(*body, final):
    return lines("##[error]other job", "::group::suite", *body, "::endgroup::",
                 'task: Failed to run task "suite": exit status 1', "== test-skills groups ==", final)


node = skills_log("AssertionError [ERR_ASSERTION]: missing row", "at test.js:42", final="1s finished test:one")
same = skills_log("AssertionError [ERR_ASSERTION]: missing row", "at test.js:17", final="3s finished test:two")
case("Node mark", 1, node, same.replace("other job", "another job"))
different = skills_log("AssertionError [ERR_ASSERTION]: wrong flag", final="3s finished test:two")
assert case("different tables", 0, different, node)["failures"][0]["line"].startswith("AssertionError [")
case("bare assertion", 1, skills_log("AssertionError", "at file", final="done"), lines("AssertionError"))
case("scoped annotation", 1, skills_log("##[error]HTTP 502", "at file", final="done"), lines("HTTP 502"))
assert case("scoped tail", 1, skills_log("}", final="1s finished test:one"), lines("}"))["failures"][0]["line"] == "}"
case("outside error ignored", 0, skills_log("unexpected EOF", final="done"), lines("other job", "done"))
case("nested temp", 1, lines("FAIL /tmp/a-x1/tmp.Q9/run.json"), lines("FAIL /tmp/b-x2/tmp.R8/run.json"))
case("nested runner temp", 1, lines("FAIL /_temp/one/two/file"), lines("FAIL /_temp/three/file"))
case("temporary file only", 1, lines("FAIL /tmp/random.123"), lines("FAIL /tmp/random.456"))

other = dict(run, id=15)
beside = dict(runs_1=page("workflow_runs", [run, prior, other]), runs_10_jobs_1=page("jobs", [green]),
              runs_15_jobs_1=page("jobs", [dict(old, id=16, run_id=15)]), jobs_16_logs=b)
assert not case("jobless attempt beside match", 1, a, **beside)["gaps"]
case("page gap beside match", 1, a, **{**beside, "runs_10_jobs_1": None})
case("missing middle page", 1, a, b, runs_1=page("workflow_runs", first, 201), runs_2=None,
     runs_3=page("workflow_runs", [prior], 201))
case("missing first page", 1, a, b, runs_1=None, runs_2=page("workflow_runs", [prior], 101))
case("partial job page", 1, a, b, runs_10_jobs_1=page("jobs", [old], 2))

ordered = [dict(old, id=40+i, completed_at=f"2026-12-22T00:00:0{i}Z") for i in range(5)]
after_gap = dict(runs_10_jobs_1=page("jobs", [green, *[dict(old, id=i) for i in range(44, 39, -1)]]), jobs_44_logs=None,
                 jobs_43_logs="", jobs_42_logs=lines("other"), jobs_41_logs=lines("other"), jobs_40_logs=b)
result = case("log gap before later batch", 1, a, **after_gap)
assert result["failures"][0]["matches"][0]["job"] == 40
assert all(str(i)+"/logs" in result["reason"] for i in (43, 44))
after_gap["jobs_40_logs"] = lines("other")
result = case("multiple gaps without match", 2, a, **after_gap)
assert all(str(i)+"/logs" in result["reason"] for i in (43, 44))
after_gap.update(runs_10_jobs_1=page("jobs", [green, *ordered]), jobs_44_logs=b, jobs_43_logs=b, jobs_40_logs=b)
result = case("newest first", 1, a, **after_gap)
assert [m["job"] for m in result["failures"][0]["matches"]] == [44, 43, 40]

# The first batch contains a match. The second batch is unreadable.
many = [old, green] + [dict(old, id=i) for i in range(40, 44)]
late = case("late error", 1, a, b, runs_10_jobs_1=page("jobs", many),
            jobs_40_logs=b, jobs_41_logs=b, jobs_42_logs=b, jobs_43_logs=None)
assert late["failures"][0]["matches"] and "43/logs" in late["reason"]
assert late["failures"][0]["status"] == "seen-before" and "incomplete" in late["reason"]
mixed = case("same batch error", 1, a, b, runs_10_jobs_1=page("jobs", [green, many[2], old]), jobs_40_logs=None)
assert mixed["failures"][0]["matches"][0]["job"] == 11 and "40/logs" in mixed["reason"]
mixed = case("exact and ambiguous", 1, consumer, lines("FAIL suite.case expected HTTP 500") + consumer)
assert mixed["failures"][0]["status"] == "seen-before" and "numbers" in mixed["reason"]
assert "incomplete" in mixed["reason"]

# Make alternate job lists finish last in a batch of four. All three earlier
# jobs have the same timestamp, so inserting them in arrival order would show.
extra = [dict(run, id=i) for i in (21, 22)]
inputs = dict(runs_1=page("workflow_runs", [run, prior, *extra]))
for r in extra:
    i = r["id"]
    inputs[f"runs_{i}_jobs_1"] = page("jobs", [dict(old, id=i, run_id=i)])
    inputs[f"jobs_{i}_logs"] = b
answers = []
for slow, fast in [(10, 22), (22, 10)]:
    wait = {f"wait-runs_{slow}_jobs_1": f"runs_{fast}_jobs_1"}
    answers.append(case("concurrent job lists", 1, a, b, **inputs, **wait))
assert answers[0] == answers[1] and len(answers[0]["failures"][0]["matches"]) == 3
for days in (0, 31):
    case("invalid days", 2, a, days=days)
    assert not log.read_text()
assert case("30-day search", 0, a, days=30)["from"] == "2026-11-28T00:00:00.000Z"

# Shrink each ceiling in an isolated copy so time and memory bounds are
# deterministic on shared runners. The production helper has no test flags.
copy = assets / "probe.mjs"
source = helper.read_text()
for limit, reduced in [("searchMs", 0), ("callMs", 0), ("requests", 6), ("logs", 1),
                       ("perLog", len(a)), ("total", len(a) + len(b))]:
    marker = "const deadline ="
    copy.write_text(source.replace(marker, f"limits.{limit} = {reduced}\n{marker}"))
    case(limit, 2, a, b, program=copy)
copy.write_text(source.replace(marker, f"limits.callMs = 500\n{marker}"))
slow = case("slow read", 2, a, b, program=copy, **{"slow-jobs_30": ""})
assert "jobs/30" in slow["reason"]
copy.write_text(source.replace(marker, f"limits.requests = 7\nlimits.logs = 2\n{marker}"))
case("inclusive request and log limits", 1, a, b, program=copy)
copy.write_text(source.replace(marker, f"limits.logs = 2\n{marker}"))
result = case("newest inside budget", 1, a, program=copy, **after_gap)
assert [m["job"] for m in result["failures"][0]["matches"]] == [44] and "log count" in result["reason"]
preferred = [dict(j, name=job["name"]) if j["id"] in (40, 43) else j for j in ordered]
result = case("same name first inside budget", 1, a, program=copy,
              **{**after_gap, "runs_10_jobs_1": page("jobs", preferred)})
assert [m["job"] for m in result["failures"][0]["matches"]] == [43], result
copy.unlink()

# Replace only the installed absolute wrapper path, never call the live one.
wrapper = tmp / "agent-get"
wrapper.write_text('#!/bin/bash\n[[ $# == 1 && $1 != -* ]] || exit 2\nexec gh api --method GET "$@"\n')
wrapper.chmod(0o755)
assert subprocess.run([wrapper, "--allow-escape-sequences", "repos/example/repo/actions/jobs/30/logs"]).returncode == 2
copy.write_text(source.replace("/usr/local/bin/gh-api-read", str(wrapper)))
case("agent GET only", 1, a, b, program=copy, agent=True)
case("agent refuses color", 2, lines("\x1b[31mFAIL test\x1b[0m"), program=copy, agent=True)
wrapper.write_text('#!/bin/bash\nexit 2\n')
case("agent refusal", 2, a, program=copy, agent=True)
assert not log.read_text()
copy.unlink()

_, header, body = (assets.parent / "SKILL.md").read_text().split("---", 2)
assert "Bash(node ${CLAUDE_SKILL_DIR}/assets/ci-failure-sightings.mjs:*)" in header
assert body.count(helper.name) == 1 and "flaked job only under the CI failure check below" in body
before, rule = body.split("- **CI failure check.**")
rule, after = rule.split("\n- ", 1)
assert "Diagnose every failed workflow" in before and "CI failure check above" in after
for phrase in ("If the PR could have caused the failure, fix it without a lookup and never re-run it",
               "Record any re-run in a PR comment naming the job ID and failing test", "where `orchestrate` specifies",
               "Check that record first", "Without the helper's JSON output, treat any exit status as 2",
               "A recorded re-run or sighting of the same failure rules out a re-run", "Before any other re-run",
               "If a read failed and the helper returned 2, you may repeat the lookup once",
               "every failed or timed-out job", "only report others' results", "databaseId",
               'gh run view <run-id> --repo "$repo" --json jobs',
               'node ${CLAUDE_SKILL_DIR}/assets/ci-failure-sightings.mjs --repo "$repo" --job <job-id>',
               "Only 0 for every such job permits one re-run", "On 1, never re-run. File and fix the flake",
               "On 2, no qualifying jobs, or an answer that omits a test you see failing, do not re-run",
               "Report what could not be read alongside the failure"):
    assert phrase in rule, phrase
orchestrate = (assets.parents[1] / "orchestrate/SKILL.md").read_text()
assert helper.name not in orchestrate and "Before any re-run, apply the CI failure check in `integrate`." in orchestrate
assert "Re-run a CI job once | Only under the CI failure check and workflow safety check in `integrate`" in orchestrate
print("CI failure sightings: PASS")
SIGHTINGS

head_sha="1111111111111111111111111111111111111111"
asset_base_sha=$(git -C "$repo_root" rev-parse HEAD)
printf '%s\n' "$asset_base_sha" >"${fixtures}/asset-base"
# A second, distinct full SHA for the fixtures that need one head to disagree
# with another (harmon-devkit#685's promotion-head binding).
stale_head_sha="2222222222222222222222222222222222222222"
moved_sha="2222222222222222222222222222222222222222"

default_body() {
    cat <<'BODY'
What/why prose.

## Verification

- task verify
BODY
}

# ensure_issue_evidence_markers — harmon-devkit#685 (challenge round 3) makes
# a per-round issue evidence comment a promotion condition, so a record the
# gate is handed must carry one for every adjudication document in it. Rather
# than making ~10 cases remember that, run_gate/run_promoted complete the record
# themselves; the cases that are ABOUT the marker being missing set
# skip_evidence_markers=1 for exactly one invocation.
#
# The registration digest is the canonical-JSON sha256 over
# {id, author_actor_id, login, payload_digest, marker, registered_at,
# prev_digest} that validate-result-schemas.mjs's checkRunChainIntegrity
# recomputes — `jq -Sc` is that canonical form. The marker's stage must also
# appear in stage_transitions (checkEvidenceMarkerStageVisited), which is why
# every default record below carries the full lifecycle path rather than a
# lone integration entry.
skip_evidence_markers=0

add_issue_evidence_marker() {
    add_evidence_marker "$1" "$2" issue
}

# $3 = destination (issue|pr). A `pr` marker must be chain-registered exactly
# like an issue one: the gate's authenticity check rejects any marker the
# append-only chain never registered, so an injected one would never reach the
# destination condition it is meant to exercise.
add_evidence_marker() {
    local stage="$1" round="$2" destination="${3:-issue}"
    local marker comment_id payload_digest registered_at prev content digest
    comment_id="21${#stage}${stage}${destination}$(printf '%04d' "$round")"
    comment_id="$(printf '%s' "$comment_id" | tr -cd '0-9')0"
    payload_digest="sha256:$(printf '%064d' "$round")"
    registered_at="${marker_registered_at:-2026-01-01T00:30:00Z}"
    marker="$(jq -cn --arg stage "$stage" --argjson round "$round" \
        --arg destination "$destination" --arg run "${marker_run_id:-test-run}" \
        '{run_id:$run, stage:$stage, destination:$destination,
          round:$round, sequence:1}')"
    prev="$(jq -r '(.evidence_registrations | last | .digest) // "genesis"' "${record_dir}/run.json")"
    content="$(jq -cn --arg id "$comment_id" --arg digest "$payload_digest" \
        --arg at "$registered_at" --argjson marker "$marker" --arg prev "$prev" \
        '{id:$id, author_actor_id:12345678, login:"evanharmon1",
          payload_digest:$digest, marker:$marker, registered_at:$at,
          prev_digest:$prev}')"
    digest="$(printf '%s' "$content" | jq -Sc . | tr -d '\n' | sha256sum | cut -d' ' -f1)"
    jq -c --arg id "$comment_id" --arg digest "$payload_digest" \
        --arg at "$registered_at" --argjson marker "$marker" \
        --arg prev "$prev" --arg entry_digest "$digest" '
      .evidence_comments += [{id:$id, author_actor_id:12345678,
                              login:"evanharmon1", digest:$digest,
                              marker:$marker}]
      | .evidence_registrations += [{seq:(.evidence_registrations | length),
          digest:$entry_digest, prev_digest:$prev, id:$id,
          author_actor_id:12345678, login:"evanharmon1",
          payload_digest:$digest, marker:$marker, registered_at:$at}]' \
        "${record_dir}/run.json" >"${record_dir}/run.json.tmp"
    mv "${record_dir}/run.json.tmp" "${record_dir}/run.json"
}

ensure_issue_evidence_markers() {
    local adj stage round
    [ "$skip_evidence_markers" -eq 0 ] || return 0
    for adj in "${record_dir}"/adjudications/*.json; do
        [ -f "$adj" ] || continue
        stage="$(jq -r '.stage' "$adj" 2>/dev/null)" || continue
        round="$(jq -r '.round' "$adj" 2>/dev/null)" || continue
        [ "$stage" != null ] && [ "$round" != null ] || continue
        jq -e --arg stage "$stage" --argjson round "$round" \
            'any(.evidence_comments[]?.marker;
                 .stage == $stage and .round == $round and .destination == "issue")' \
            "${record_dir}/run.json" >/dev/null 2>&1 && continue
        add_issue_evidence_marker "$stage" "$round"
    done
    node "$validator" run "${record_dir}/run.json" >/dev/null ||
        fail "completing the record's issue evidence markers produced an invalid run record"
}

# The full, legal lifecycle path every default record carries: run.schema.json
# requires the first entry to be kickoff and every consecutive pair to be an
# ALLOWED_EDGES edge, and checkEvidenceMarkerStageVisited requires a marker's
# stage to appear here — so a record that adjudicates a review round must
# record having been in review. $1 = "ended" gives the last entry an exit too,
# required once outcome is non-null.
# $2 = number of integration -> implement -> integration remediation loops to
# record (default 0). A record whose gated pass applies a code-changing
# disposition needs at least one: integration's only outgoing edge is
# implement, so a code change during integration always records the re-entry
# (Codex cloud-review cycle 1 on PR #800).
lifecycle_transitions() {
    jq -cn --arg ended "${1:-}" --argjson loops "${2:-0}" '
      ([["kickoff","claimed"],["claim","planned"],["plan","briefed"],
        ["implement","verified"],["verify","green"],["challenge","converged"],
        ["review","converged"],["security","clean"]]
       + ([range(0; $loops)] | map(
           [["integration","remediating"],["implement","fixed"],
            ["verify","green"],["security","clean"]]) | add // [])
       + [["integration","converged"]])
      | to_entries
      | map({stage: .value[0],
             entered_at: ("2026-01-01T00:" + (.key | tostring | ("0" * (2 - length)) + .) + ":00Z"),
             exit: .value[1]})
      | if $ended == "ended" then . else (.[-1] |= del(.exit)) end'
}

# A minimal valid run.json (ai/schemas/run.schema.json) with no findings at
# all — zero adjudications means readiness-input's finding index has nothing
# disposition:"defer" to report, so deferred_findings.{settled,unsettled} are
# always [] against it. This is the default record for every test that is
# not itself about deferred-finding settlement.
write_finder_policy() {
    jq -cn --argjson finders "$1" --argjson entries "${2:-[]}" '
      {rigor:{level:"standard",source:"test"},
       rounds:{challenge:100,review:100,integration:100,remediation:100,min_rounds:1},
       stages:{integration:{finders:$finders,finder:$entries}}}' >"${record_dir}/policy.json"
}

write_default_record() {
    jq -cn --arg head "$head_sha" --argjson transitions "$(lifecycle_transitions)" '
      {schema:2, run_id:"test-run", initiated_by:"human",
       started_at:"2026-01-01T00:00:00Z",
       stage_transitions:$transitions,
       interventions:[], outcome:null,
       pr:{number:493,url:"https://github.com/example/repo/pull/493"},
       evidence_comments:[], settlements:[], promotion:null,
       evidence_registrations:[], outcome_transitions:[],
       pr_bindings:[{seq:0,prev_digest:"genesis",
         digest:"ec64b9703afdb8ec84d58495e89b4b11dc8c0a96720b330f649e0fe10a498ec1",
         number:493,url:"https://github.com/example/repo/pull/493",
         bound_at:"2026-01-01T00:00:00Z"}]}' \
        >"${record_dir}/run.json"
    rm -f "${record_dir}"/adjudications/*.json "${record_dir}"/passes/*.json "${record_dir}/policy.json"
    write_finder_policy '["codex-cloud"]'
}

write_record_with_integration_entries() {
    jq -cn --argjson n "$1" '
      # A minute counter keeps entered_at non-decreasing across the whole
      # array (checkRunChronology) while the edges stay on ALLOWED_EDGES'"'"'s
      # own graph: kickoff -> claim -> plan -> implement -> verify ->
      # security -> integration, then $n loops of
      # integration -> implement -> verify -> security -> integration.
      def at($m): "2026-01-01T" + (($m / 60 | floor) | tostring | ("0" * (2 - length)) + .) + ":" + (($m % 60) | tostring | ("0" * (2 - length)) + .) + ":00Z";
      [{stage:"kickoff",exit:"claimed"},
       {stage:"claim",exit:"planned"},
       {stage:"plan",exit:"briefed"},
       {stage:"implement",exit:"verified"},
       {stage:"verify",exit:"green"},
       {stage:"security",exit:"clean"}]
      + ([range(0; $n)] | map(
          [{stage:"integration",exit:"remediating"},
           {stage:"implement",exit:"fixed"},
           {stage:"verify",exit:"green"},
           {stage:"security",exit:"clean"}]) | flatten)
      + [{stage:"integration"}]
      | to_entries | map(.value + {entered_at: at(.key)})
      | . as $transitions
      | {schema:2, run_id:"test-run", initiated_by:"human",
         started_at:"2026-01-01T00:00:00Z",
         stage_transitions:$transitions,
         interventions:[], outcome:null,
         pr:{number:493,url:"https://github.com/example/repo/pull/493"},
         evidence_comments:[], settlements:[], promotion:null,
         evidence_registrations:[], outcome_transitions:[],
         pr_bindings:[{seq:0,prev_digest:"genesis",
           digest:"ec64b9703afdb8ec84d58495e89b4b11dc8c0a96720b330f649e0fe10a498ec1",
           number:493,url:"https://github.com/example/repo/pull/493",
           bound_at:"2026-01-01T00:00:00Z"}]}' >"${record_dir}/run.json"
    node "$validator" run "${record_dir}/run.json" >/dev/null ||
        fail "#685(4) record fixture with $1 remediation loop(s) is not a valid run record"
    rm -f "${record_dir}"/adjudications/*.json "${record_dir}"/passes/*.json
}

# record_pushes HEAD:FINDING[,FINDING...] ... — records one remediation push
# on each integration re-entry of run.json, in order (harmon-devkit#1386:
# every integration -> implement -> integration loop carries its own record,
# whose head is the next head a cycle reviews or a carry attests).
record_pushes() {
    jq --args '
      [.stage_transitions | to_entries[] | select(.value.stage == "integration") | .key][1:] as $reentries
      | reduce range(0; $ARGS.positional | length) as $i (.;
          ($ARGS.positional[$i] | split(":")) as $push
          | .stage_transitions[$reentries[$i]].remediation =
              {head: $push[0], findings: ($push[1] | split(",") | map(select(. != "")))})' \
        "$@" <"${record_dir}/run.json" >"${record_dir}/run.json.tmp"
    mv "${record_dir}/run.json.tmp" "${record_dir}/run.json"
}

# record_pre_cycle_remediation — record the narrow #1861 recovery in a real
# integration -> implement -> integration loop. The source body is retained as
# a digest only: its reviewer label is not severity authority. The trusted
# writer test owns live comment authentication; this gate test proves the
# immutable receipt is consumed identically by readiness and dev-flow exit.
record_pre_cycle_remediation() {
    PRE_CYCLE_RECORD="${record_dir}/run.json" PRE_CYCLE_WRITER="${repo_root}/ai/skills/universal/dev-flow-support/assets/run-record.mjs" \
        PRE_CYCLE_HEAD="$head_sha" PRE_CYCLE_SOURCE="$stale_head_sha" node --input-type=module <<'NODE'
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import { dirname, join } from 'node:path'
const recordFile = process.env.PRE_CYCLE_RECORD
const record = JSON.parse(readFileSync(recordFile, 'utf8'))
const { chainDigest } = await import(process.env.PRE_CYCLE_WRITER)
const source = {
  comment_id: 4483086823,
  author_actor_id: 136622811,
  created_at: '2026-01-01T00:07:00Z',
  updated_at: '2026-01-01T00:07:00Z',
  head: process.env.PRE_CYCLE_SOURCE,
  body_digest: 'sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
}
const verification = {
  head: process.env.PRE_CYCLE_HEAD,
  reply_id: 4483740368,
  author_actor_id: 37220977,
  created_at: '2026-01-01T00:09:00Z',
  updated_at: '2026-01-01T00:09:00Z',
  body_digest: 'sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
}
const content = {
  finding_id: 'pre-cycle-coderabbit-4483086823',
  original_priority: 'P1',
  adjudicated_priority: 'P1',
  source,
  verification,
}
const preCycle = { seq: 0, ...content, prev_digest: 'genesis' }
preCycle.digest = chainDigest(content, preCycle.prev_digest)
const reentries = record.stage_transitions
  .map((transition, index) => ({ transition, index }))
  .filter(({ transition }) => transition.stage === 'integration')
if (reentries.length !== 2) throw new Error('pre-cycle fixture requires exactly one integration re-entry')
const admission = { schema: 1, kind: 'pre-cycle-remediation-admission', run_id: record.run_id,
  transition_index: reentries[1].index, remediation_head: process.env.PRE_CYCLE_HEAD, findings: [preCycle] }
const admissionBytes = Buffer.from(`${JSON.stringify(admission, null, 2)}\n`)
const admissionDigest = (await import('node:crypto')).createHash('sha256').update(admissionBytes).digest('hex')
const rulings = join(dirname(recordFile), 'rulings')
mkdirSync(rulings, { recursive: true })
writeFileSync(join(rulings, admissionDigest), admissionBytes, { flag: 'wx' })
// The reader bounds recovery against the first independently retained review
// reservation, not a later receipt or settlement. Keep this as the same
// genuine reserve-authority shape the public capture writer retains: the
// admission's verification is at 00:09, the first request starts at 00:10,
// and the genuine clean cycle settles at 00:11 below.
const reserve = {
  schema: 1,
  kind: 'reserve',
  captured_at: '2026-01-01T00:10:01Z',
  previous_authority_digest: null,
  snapshot: {
    version: 2,
    repo: 'example/repo',
    pr: 493,
    head: process.env.PRE_CYCLE_HEAD,
    phase: 'reserved',
    trigger_comment_id: null,
    charged_cycles: 1,
    exempt_cycles: 0,
    attempt: 1,
    run_id: record.run_id,
    timeout_min: 10,
    reserved_at: '2026-01-01T00:10:00Z',
    finder: { slug: 'codex-cloud' },
  },
}
const reserveBytes = Buffer.from(`${JSON.stringify(reserve, null, 2)}\n`)
const reserveDigest = (await import('node:crypto')).createHash('sha256').update(reserveBytes).digest('hex')
writeFileSync(join(rulings, reserveDigest), reserveBytes, { flag: 'wx' })
record.interventions.push({
  kind: 'other',
  at: '2026-01-01T00:03:00Z',
  note: `pre-cycle-remediation-admission v1 sha256=${admissionDigest} [ruling dev-flow-v2/runs/${record.run_id}/rulings/${admissionDigest} sha256=${admissionDigest}]`,
})
record.stage_transitions[reentries[1].index].remediation = {
  head: process.env.PRE_CYCLE_HEAD,
  findings: [],
  pre_cycle: { admission_digest: admissionDigest, findings: [preCycle] },
}
writeFileSync(recordFile, `${JSON.stringify(record, null, 2)}\n`)
NODE
    node "$validator" run "${record_dir}/run.json" >/dev/null ||
        fail "#1861 pre-cycle remediation fixture is not a valid run record"
}

# write_review_r1_pass — the reviewer pass that RAISED review-r1-codex-cli-9.
# The known-ids universe is derived from passes, not adjudications (integrate
# cycle 2 on PR #800: an adjudication is a judgement ABOUT a finding, never
# evidence one was produced), so every fixture whose gated pass disposes of
# that finding needs the pass behind it or its record is incomplete.
# $1 = the finding id this pass raises (default review-r1-codex-cli-9); it
# must match whatever the accompanying adjudication document adjudicates, or
# render-dev-flow rejects the pass as carrying an unadjudicated finding.
write_review_r1_pass() {
    jq -cn --arg head "$head_sha" --arg fid "${1:-review-r1-codex-cli-9}" '
      {schema:2, role:"reviewer", status:"completed", head:$head,
       produced_at:"2026-01-01T00:00:00Z",
       producer:{harness:"codex-cli",model:"test",tier:"standard"},
       run:{run_id:"test-run",initiated_by:"human"},
       payload:{stage:"review", round:1, reviewed_head:$head,
                slot:"codex-cli", finder:"codex-cli",
                findings:[{id:$fid,
                           path:"scripts/example.mjs", line:10,
                           class:"correctness", provenance:"original",
                           fingerprint:"new", priority:"P2",
                           recommended_disposition:"defer",
                           evidence:"needs a second look"}],
                counts:{P0:0,P1:0,P2:1,P3:0}}}' \
        >"${record_dir}/passes/review-r1-codex-cli.json"
}

# A schema-valid result.envelope (role integrator) at
# ${fixtures}/integrator-result-<name>.json. $2 is the codex_cycle sub-object
# (or the literal string "null"); $3 overrides the head baked into the
# envelope/codex_cycle/accepted (defaults to $head_sha) so a head-mismatch
# fixture can be built without hand-editing JSON.
write_integrator_result() {
    local name="$1" codex_cycle="$2" head="${3:-$head_sha}"
    local out="${fixtures}/integrator-result-${name}.json"
    # verdict is constrained against codex_cycle.exit_code by
    # validate-result-schemas.mjs's EXIT_CODE_VERDICT_CONSTRAINTS (0->clean,
    # 10->findings, 11|12|16->pending, 13|2|19->escalate); the gate's own step 9c
    # additionally requires status:"completed" and verdict:"clean" of the
    # gated pass, after the codex_cycle/findings checks, so a non-clean
    # fixture that gets past those still fails there. A null codex_cycle
    # (cap 0) takes the same "clean" path as exit_code 0.
    local exit_code
    exit_code="$(jq -r '.exit_code // "null"' <<<"$codex_cycle")"
    local verdict findings='[]' checks='[]'
    case "$exit_code" in
    null | 0)
        verdict=clean
        checks='[{"name":"build","bucket":"pass","run_id":"1","required":true}]'
        ;;
    10)
        verdict=findings
        findings='[{"id":"integration-r1-codex-cloud-1","body":"a finding","source_id":"1"}]'
        ;;
    11 | 12 | 16) verdict=pending ;;
    # 14 excludes BOTH clean and pending (the PR is gone, so there is nothing
    # to wait for and nothing to certify), which is why it needs its own arm
    # rather than the pending default — review round 1 finding
    # `review-r1-codex-verification-4` added the first fixture to reach it.
    13 | 14 | 15 | 19 | 2) verdict=escalate ;;
    *) verdict=pending ;;
    esac
    jq -cn --arg head "$head" --argjson codex_cycle "$codex_cycle" \
        --argjson checks "$checks" --argjson findings "$findings" \
        --arg verdict "$verdict" '
      {schema:2, role:"integrator", status:"completed", head:$head,
       produced_at:"2026-01-01T00:00:00Z",
       producer:{harness:"claude-code",model:"test",tier:"economy"},
       run:{run_id:"test-run",initiated_by:"human"},
       payload:({checks:$checks, codex_cycle:$codex_cycle, integration_round:1,
                 findings:$findings, unanswered_thread_roots:[],
                 settled_at:"2026-01-01T00:00:00Z", verdict:$verdict}
         + (if $verdict == "clean" then {applied_dispositions:[]} else {} end))}' \
        >"$out"
    node "$validator" envelope "$out" >/dev/null ||
        fail "write_integrator_result $name: fixture failed schema validation"
    printf '%s' "$out"
}

# codex_cycle with exit_code 0 requires `accepted` (schema: required exactly
# when exit_code is 0 or 10); everything else omits it.
codex_cycle_json() {
    local exit_code="$1" head="${2:-$head_sha}"
    case "$exit_code" in
    0 | 10)
        jq -cn --arg head "$head" --argjson exit_code "$exit_code" \
            '{head:$head, cycle:1, attempt:1, trigger_comment_id:"1",
              accepted:{surface:"review", id:"1", reviewed_commit:$head},
              exit_code:$exit_code}'
        ;;
    *)
        jq -cn --arg head "$head" --argjson exit_code "$exit_code" \
            '{head:$head, cycle:1, attempt:1, trigger_comment_id:"1",
              exit_code:$exit_code}'
        ;;
    esac
}

write_defaults() {
    skip_disclosure=0
    jq -cn --arg head "$head_sha" \
        '{state:"OPEN",isDraft:true,headRefOid:$head,
          reviewDecision:"REVIEW_REQUIRED",mergeStateStatus:"BLOCKED",
          headRefName:"feature-branch",baseRefName:"main",baseRefOid:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}' \
        >"${fixtures}/pr-view.json"
    jq -cn --arg body "$(default_body)" \
        '{body:$body,closingIssuesReferences:[]}' \
        >"${fixtures}/closing-view.json"
    jq -cn --arg head "$head_sha" --arg body "$(default_body)" \
        '{number:493,title:"feat: change",body:$body,
          head:{sha:$head},user:{id:4242,login:"pr-author"}}' \
        >"${fixtures}/pr.json"
    # One completed-success run, one skipped (neutral) run.
    jq -cn '[{total_count:2,check_runs:[
        {name:"build",status:"completed",conclusion:"success"},
        {name:"optional",status:"completed",conclusion:"skipped"}]}]' \
        >"${fixtures}/check-runs.pages.json"
    # A context whose OLDER post is pending and NEWER is success: pins that
    # the gate reads only the latest status per context.
    jq -cn '[[{context:"ci/legacy",state:"pending",id:1},
              {context:"ci/legacy",state:"success",id:3}]]' \
        >"${fixtures}/statuses.pages.json"
    # No GitHub Actions workflow runs for this head by default: check runs
    # with no matching check_suite_id fall back to their app id (harmon-devkit#714).
    printf '%s\n' '[{"total_count":0,"workflow_runs":[]}]' \
        >"${fixtures}/workflow-runs.pages.json"
    # Head level with its base by default. `behind_by` is the TRUTH check the
    # gate uses; mergeStateStatus above is only the cache.
    jq -cn '{behind_by:0,ahead_by:1,status:"ahead",base_commit:{sha:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}}' >"${fixtures}/compare.json"
    jq -cn '{object:{sha:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}}' >"${fixtures}/live-base.json"
    jq -cn '{login:"pr-author"}' >"${fixtures}/user.json"
    jq -cn '{number:380}' >"${fixtures}/issue.json"
    printf '%s\n' '[[]]' >"${fixtures}/inline.pages.json"
    printf '%s\n' '[[]]' >"${fixtures}/reviews.pages.json"
    printf '%s\n' '[[]]' >"${fixtures}/top.pages.json"
    printf '%s\n' '[]' >"${fixtures}/resolved-roots.json"
    rm -f "${fixtures}/threads.pages.json" "${fixtures}/rules.pages.json" "${fixtures}/classic-checks.json"
    rm -f "${fixtures}/fail-endpoint" "${fixtures}/fail-diagnostic" "${fixtures}/fail-body"
    rm -f "${fixtures}/fail-closing-references"
    rm -f "${fixtures}/pr-view-count" "${fixtures}/pr-view-second.json" "${fixtures}/pr-view-third.json"
    rm -f "${fixtures}/second-closing-view.json"
    rm -f "${fixtures}"/issue-*.json
    rm -f "${fixtures}"/count-* "${fixtures}"/second-* "${fixtures}"/third-*
    rm -f "${fixtures}/ro-exit"
    : >"$log"
    write_default_record
    write_integrator_result disabled null >/dev/null
}

# Both --record and --integrator-result are baked in here as the default
# (cap-0-equivalent, clean) case; a test that needs a different record or
# integrator result appends its own "$@" override — the gate's flag parser
# overwrites on repeat, so the last occurrence of either flag wins.
# persist_gated_result — harmon-devkit#1272 (integration-r1-codex-cloud-1):
# step 9f requires the record's latest integration pass to BE the gated
# result. The orchestrator persists every integrator pass, so a case whose
# record holds no integration pass gets the gated result (one carrying a
# Codex cycle) persisted here, the same way ensure_issue_evidence_markers
# completes the markers. Only a clean, schema-valid result is persisted; a case
# ABOUT an unpersisted result sets
# skip_persist_gated=1 for exactly one invocation. $@ = the run's own flags
# (the last --integrator-result wins, as in the gate's parser).
skip_persist_gated=0
persist_gated_result() {
    local result="${fixtures}/integrator-result-disabled.json" previous= arg round
    for arg in "$@"; do
        [ "$previous" != --integrator-result ] || result="$arg"
        previous="$arg"
    done
    [ "$skip_persist_gated" -eq 0 ] || return 0
    ! compgen -G "${record_dir}/passes/integration-r*.json" >/dev/null || return 0
    jq -e '.payload.codex_cycle != null and (.payload.findings | length) == 0' "$result" >/dev/null 2>&1 || return 0
    # A deliberately schema-invalid result is the gate's input validation to
    # refuse, not a pass the orchestrator would ever have persisted.
    node "$validator" envelope "$result" >/dev/null 2>&1 || return 0
    round="$(jq -r '.payload.integration_round' "$result")"
    cp "$result" "${record_dir}/passes/integration-r${round}-codex-cloud.json"
}

# harmon-devkit#1474: the gate requires the run's rendered policy disclosure, so
# every runner appends it to the fixture bodies. A case ABOUT the section writes
# its own bodies and sets skip_disclosure=1; write_defaults clears it.
skip_disclosure=0
disclosure_open='<!-- dev-flow:begin:policy-disclosure -->'
disclosure_close='<!-- dev-flow:end:policy-disclosure -->'

disclosure_block() {
    [ -f "${record_dir}/policy.json" ] || return 1
    "$repo_root/ai/skills/universal/dev-flow-support/assets/render-dev-flow.sh" \
        policy-disclosure --record "$record_dir" 2>/dev/null
}

# A record the renderer refuses gets no block: the gate fails it on its own
# earlier condition. A non-string body is left exactly as the case wrote it.
add_disclosure() {
    local block file
    [ "$skip_disclosure" -eq 0 ] || return 0
    block="$(disclosure_block)" || return 0
    for file in "${fixtures}"/{,second-,third-}{closing-view,pr}.json; do
        [ -f "$file" ] || continue
        jq --arg open "$disclosure_open" --arg close "$disclosure_close" --arg block "$block" '
          if (.body? | type) == "string" then
            .body = ((.body | split("\n\n" + $open)[0] // "") + "\n\n" + $open + "\n" + $block + "\n" + $close)
          else . end' "$file" >"${file}.disclosed"
        mv "${file}.disclosed" "$file"
    done
}

run_gate() {
    ensure_issue_evidence_markers
    persist_gated_result "$@"
    add_disclosure
    set +e
    gate_out="$("$watchdog_bin" -k 5 "$watchdog_sec" "$gate" check \
        --repo example/repo --pr 493 --head "$head_sha" \
        --record "$record_dir" \
        --integrator-result "${fixtures}/integrator-result-disabled.json" \
        --integration-cap 0 --remediation-cap 4 \
        "$@" 2>&1)"
    gate_rc=$?
    set -e
    check_watchdog "$gate_rc" run_gate "$gate_out"
}

run_promoted() {
    ensure_issue_evidence_markers
    persist_gated_result "$@"
    add_disclosure
    set +e
    gate_out="$("$watchdog_bin" -k 5 "$watchdog_sec" "$gate" promoted \
        --repo example/repo --pr 493 --head "$head_sha" \
        --record "$record_dir" \
        --integrator-result "${fixtures}/integrator-result-disabled.json" \
        --integration-cap 0 --remediation-cap 4 \
        "$@" 2>&1)"
    gate_rc=$?
    set -e
    check_watchdog "$gate_rc" run_promoted "$gate_out"
}

# --codex-recheck's target is resolved as readiness-gate.sh's own sibling
# (script_dir/check-codex-cloud-review.sh), so proving a clean recheck
# actually unblocks the gate means giving it a REAL sibling — a copy of the
# gate beside a fake checker stub scripted via $RECHECK_FAKE_EXIT — rather
# than driving the real checker's full GitHub call sequence end to end
# (scripts/test-integrate-codex.sh owns that coverage; this file only proves
# the wiring). The stub is #!/bin/sh with no external calls, so it execs
# correctly even under the restricted-PATH fixture further down.
# The copy must sit in a real skills layout, not a bare directory: since
# harmon-devkit#974 the gate resolves its shared helpers as
# `$script_dir/../../dev-flow-support/assets/...`, so a copy dropped anywhere
# else cannot find them. Reproducing the vendored shape here is the point —
# it is the same two-levels-up hop a consumer's `.claude/skills/` tree has.
recheck_root="${test_tmp}/recheck-gate"
recheck_dir="${recheck_root}/ai/skills/universal/integrate/assets"
mkdir -p "$recheck_dir" "${recheck_root}/ai/skills/universal/dev-flow-support"
cp -R "${repo_root}/ai/skills/universal/dev-flow-support/assets" \
    "${recheck_root}/ai/skills/universal/dev-flow-support/assets"
cp "$gate" "${recheck_dir}/readiness-gate.sh"
cp "${assets}/asset-freshness.sh" "${recheck_dir}/asset-freshness.sh"
cp "${assets}/trusted-registry.sh" "${recheck_dir}/trusted-registry.sh"
cp "${assets}/comment-activity.jq" "${recheck_dir}/comment-activity.jq"
chmod +x "${recheck_dir}/readiness-gate.sh"
# Challenge round 3, finding `challenge-r3-codex-adversarial-13` (confirmed
# P2): a constant-exit stub cannot express a SEQUENCE, so the #508 recheck
# retry — read, and on 16 read once more — had no way to be exercised, and
# deleting the retry outright left every case passing. `RECHECK_FAKE_EXITS` is
# a space-separated list consumed one entry per invocation (the last entry
# repeats once exhausted), which is the minimum needed to tell "16 then clean"
# from "16 twice". `RECHECK_FAKE_EXIT` keeps working unchanged for the many
# cases that only need one fixed answer.
cat >"${recheck_dir}/check-codex-cloud-review.sh" <<'STUB'
#!/bin/sh
# harmon-devkit#1406: every invocation is logged beside the gh calls, so a case
# can tell where in the gate's sequence the checker ran and with which flags.
[ -z "${GH_LOG:-}" ] || printf 'CHECKER %s\n' "$*" >>"$GH_LOG"
# `ci-split`: the recorded split is the state's; the CI-settled one is
# $RECHECK_CI_SPLIT ("charged/exempt") when a case sets it, else the same.
if [ "${1:-}" = ci-split ]; then
    split_state=
    while [ "$#" -gt 0 ]; do
        [ "$1" != --state ] || split_state=$2
        shift
    done
    jq -c --arg settled "${RECHECK_CI_SPLIT:-}" '
        {charged:.charged_cycles, exempt:.exempt_cycles} as $r
        | {recorded:$r, detail:"stub",
           settled:(if $settled == "" then $r else
             ($settled | split("/") | {charged:(.[0] | tonumber), exempt:(.[1] | tonumber)}) end)}' \
        "$split_state"
    exit 0
fi
if [ -n "${RECHECK_MUTATE_STATE:-}" ]; then
    if [ "${RECHECK_REPLACE_IDENTICAL:-0}" = 1 ]; then
        cp "$RECHECK_MUTATE_STATE" "$RECHECK_MUTATE_STATE.next"
    else
        jq '.phase = "reserved" | .charged_cycles = 2' "$RECHECK_MUTATE_STATE" >"$RECHECK_MUTATE_STATE.next"
    fi
    mv "$RECHECK_MUTATE_STATE.next" "$RECHECK_MUTATE_STATE"
fi
if [ -n "${RECHECK_FAKE_EXITS:-}" ]; then
    counter="${RECHECK_CALL_COUNTER:-/dev/null}"
    n=0
    [ ! -f "$counter" ] || n=$(cat "$counter")
    n=$((n + 1))
    [ "$counter" = /dev/null ] || printf '%s' "$n" >"$counter"
    i=0
    for code in $RECHECK_FAKE_EXITS; do
        i=$((i + 1))
        [ "$i" -lt "$n" ] || exit "$code"
    done
    exit "$code"
fi
exit "${RECHECK_FAKE_EXIT:-0}"
STUB
chmod +x "${recheck_dir}/check-codex-cloud-review.sh"
recheck_gate="${recheck_dir}/readiness-gate.sh"
git init -q "$recheck_root"
recheck_objects=$(git -C "$repo_root" rev-parse --git-path objects)
case "$recheck_objects" in
/*) ;;
*) recheck_objects="$repo_root/$recheck_objects" ;;
esac
recheck_objects=$(cd "$recheck_objects" && pwd -P)
mkdir -p "${recheck_root}/.git/objects/info"
printf '%s\n' "$recheck_objects" >"${recheck_root}/.git/objects/info/alternates"
git -C "$recheck_root" update-ref refs/heads/asset-base "$asset_base_sha"
git -C "$recheck_root" symbolic-ref HEAD refs/heads/asset-base

# recheck_codex_freshness checks repo/pr/head against the gate's own before
# ever invoking the checker, so these three fields are the only ones that
# matter here — a real check-codex-cloud-review.sh state file carries much
# more (phase, trigger, timestamps), but the fake stub above never reads it.
recheck_state="${fixtures}/codex-recheck-state.json"
jq -cn --arg repo example/repo --argjson pr 493 --arg head "$head_sha" \
    '{repo:$repo, pr:$pr, head:$head}' >"$recheck_state"

# Runs $recheck_gate (the copy with the fake checker sibling) in place of the
# real gate for exactly one run_gate call, with the fake checker scripted to
# exit clean — for the handful of "codex_cycle exit_code 0" tests elsewhere
# in this file that need --codex-recheck to actually confirm freshness
# rather than merely be present.
run_gate_recheck_clean() {
    local saved_gate="$gate"
    gate="$recheck_gate"
    export RECHECK_FAKE_EXIT=0
    run_gate --codex-recheck "$recheck_state" "$@"
    unset RECHECK_FAKE_EXIT
    gate="$saved_gate"
}

# The gate emits its verdict as the final line; earlier lines are incidental
# stderr from the tools it drives.
gate_field() {
    printf '%s\n' "$gate_out" | tail -n 1 | jq -r --arg f "$1" '.[$f]'
}

# harmon-devkit#1360: every behind-base message names the server-side catch-up
# as the default and the local merge only as its fallback.
assert_behind_remedy() {
    case "$1" in
    *"update-branch.sh (GitHub update-branch in merge mode, guarded by the expected head) by default"*"fall back to a local merge under the full round gate only on a conflict or a ruleset refusal"*) ;;
    *) fail "behind-base message does not name update-branch as default and the local merge as fallback: $1" ;;
    esac
    case "$1" in
    *"merge the base into the branch, re-verify, push once"*)
        fail "behind-base message still prescribes the local merge as the default: $1"
        ;;
    esac
}

assert_gate() {
    expected_rc=$1
    expected_status=$2
    expected_condition=$3
    [ "$gate_rc" -eq "$expected_rc" ] ||
        fail "expected rc $expected_rc, got $gate_rc: $gate_out"
    actual_status="$(gate_field status 2>/dev/null || true)"
    [ "$actual_status" = "$expected_status" ] ||
        fail "expected status $expected_status, got '$actual_status': $gate_out"
    actual_condition="$(gate_field condition 2>/dev/null || true)"
    [ "$actual_condition" = "$expected_condition" ] ||
        fail "expected condition $expected_condition, got '$actual_condition': $gate_out"
}

# harmon-devkit#1272: the gate runs the exit engine's integration exit over
# --record. write_integration_cycle records one adjudicated integrator round
# in the record: $1 round, $2 reviewed head, $3 Codex cycle ordinal, $4 the
# finding's adjudicated priority, $5 its disposition, $6 its checkpoint JSON
# (or "none" — round 1 owes none). $3 "none" records a pass with no Codex
# cycle (cap 0, or a human finding between cycles); $7 overrides the cycle's
# exit code (default 10); $8 "noadj" writes the pass without an adjudication.
# Each round settles at minute 4*round+3 (round_settled_at), between the
# integration re-entries write_record_with_integration_entries places at
# minutes 6, 10, 14, … — the engine places a remediation push by its
# re-entry time (harmon-devkit#1386).
round_settled_at() {
    printf '2026-01-01T00:%02d:00Z' "$((4 * $1 + 3))"
}
write_integration_cycle() {
    local round="$1" cycle_head="$2" cycle="$3" priority="$4" disposition="$5" checkpoint="$6"
    local exit_code="${7:-10}" adjudicate="${8:-adj}"
    jq -cn --arg head "$cycle_head" --argjson round "$round" --arg cycle "$cycle" \
        --argjson exit_code "$exit_code" --arg settled "$(round_settled_at "$round")" '
      {schema:2, role:"integrator", status:"completed", head:$head,
       produced_at:$settled,
       producer:{harness:"claude-code",model:"test",tier:"economy"},
       run:{run_id:"test-run",initiated_by:"human"},
       payload:{checks:[{name:"build",bucket:"pass",run_id:"1",required:true}],
                codex_cycle:(if $cycle == "none" then null else
                  {head:$head, cycle:($cycle | tonumber), attempt:1,
                   trigger_comment_id:"1", exit_code:$exit_code}
                  + (if $exit_code == 10 then {accepted:{surface:"review", id:"1", reviewed_commit:$head}} else {} end)
                  end),
                integration_round:$round,
                findings:[{id:("integration-r\($round)-codex-cloud-1"),
                           body:"a cloud finding",source_id:"9\($round)"}],
                unanswered_thread_roots:[], settled_at:$settled,
                verdict:(if $exit_code == 10 or $cycle == "none" then "findings" else "pending" end)}}' \
        >"${record_dir}/passes/integration-r${round}-codex-cloud.json"
    [ "$adjudicate" = adj ] || return 0
    jq -cn --arg head "$cycle_head" --argjson round "$round" --arg p "$priority" \
        --arg d "$disposition" --arg cp "$checkpoint" '
      {schema:2, run_id:"test-run", stage:"integration", round:$round,
       reviewed_head:$head,
       adjudications:[({finding_id:("integration-r\($round)-codex-cloud-1"),
         reviewer_priority:null, adjudicated_priority:$p,
         disposition:$d, reason:"adjudicated against the code",
         evidence:"reproduced locally", override:null}
         + (if $cp == "none" then {} else {checkpoint:($cp | fromjson)} end))]}' \
        >"${record_dir}/adjudications/integration-r${round}.json"
}
cycle2_result="$(write_integrator_result cycle2-clean \
    "$(jq -cn --arg head "$head_sha" '{head:$head, cycle:2, attempt:1,
        trigger_comment_id:"1", exit_code:0,
        accepted:{surface:"review", id:"1", reviewed_commit:$head}}')")"

cycle3_result="$(write_integrator_result cycle3-clean \
    "$(jq -cn --arg head "$head_sha" '{head:$head, cycle:3, attempt:1,
        trigger_comment_id:"1", exit_code:0,
        accepted:{surface:"review", id:"1", reviewed_commit:$head}}')")"
# gated_round — the clean result being gated, as integration round $1 of Codex
# cycle $2 on $head_sha, persisted as the record's latest pass (9f binds the
# two: integration-r1-codex-cloud-1). Prints the result's path.
gated_round() {
    local round="$1" cycle="$2" out
    out="$(write_integrator_result "gated-r${round}-c${cycle}" \
        "$(jq -cn --arg head "$head_sha" --argjson cycle "$cycle" '{head:$head, cycle:$cycle,
            attempt:1, trigger_comment_id:"1", exit_code:0,
            accepted:{surface:"review", id:"1", reviewed_commit:$head}}')")"
    jq --argjson round "$round" --arg settled "$(round_settled_at "$round")" \
        '.payload.integration_round = $round | .payload.settled_at = $settled | .produced_at = $settled' "$out" >"${out}.next"
    mv "${out}.next" "$out"
    node "$validator" envelope "$out" >/dev/null ||
        fail "gated_round $round $cycle: fixture failed schema validation"
    cp "$out" "${record_dir}/passes/integration-r${round}-codex-cloud.json"
    printf '%s' "$out"
}

# #1070: the orchestrator may gate its live checker state directly. Deliberately
# invoke without run_gate's default integrator result or pass persistence.
run_checker_gate() {
    ensure_issue_evidence_markers
    add_disclosure
    set +e
    gate_out="$("$watchdog_bin" -k 5 "$watchdog_sec" "$recheck_gate" "${checker_mode:-check}" \
        --repo example/repo --pr 493 --head "$head_sha" \
        --record "$record_dir" --integration-cap 1 --remediation-cap 4 \
        --codex-recheck "$recheck_state" "$@" 2>&1)"
    gate_rc=$?
    set -e
    check_watchdog "$gate_rc" run_checker_gate "$gate_out"
}

write_checker_defaults() {
    write_defaults
    base64 <"${repo_root}/agent-registry.json" >"${fixtures}/registry.b64"
    jq -cn '{rigor:{level:"standard",source:"test"},
      rounds:{challenge:4,review:4,integration:1,remediation:4,min_rounds:1},
      stages:{integration:{finders:["codex-cloud"]}}}' >"${record_dir}/policy.json"
    # The reserve payload's real shape, not a synthetic cycle field.
    # The sibling checker stub independently supplies terminal-clean.
    jq -cn --arg head "$head_sha" \
        '{version:2,repo:"example/repo",pr:493,head:$head,attempt:1,
          phase:"attached",reserved_at:"2026-01-01T00:00:00Z",
          trigger_comment_id:"1",requested_at:"2026-01-01T00:01:00Z",
          previous_trigger_comment_id:null,first_trigger_comment_id:null,
          requires_full_window:false,timeout_min:15,settled:[],finder:null,
          charge:"charged",charge_reason:"first cycle",
          charged_cycles:1,exempt_cycles:0,run_id:"test-run",base_sha:null}' >"$recheck_state"
}

# The writer suite supplies its actual admitted mixed history to this focused
# end-to-end readiness scenario. All network reads still use this suite's GH
# fixtures; the checker history and role bytes are copied without rewriting.
if [ "${1:-}" = --checker-history-record ]; then
    [ "$#" -eq 4 ] || fail 'usage: --checker-history-record RECORD_DIR STATE_FILE REPO_DIR'
    supplied_record="$2"
    supplied_pass="$supplied_record/passes/integration-r1-integrator.json"
    head_sha="$(jq -er '.head' "$supplied_pass")"
    write_defaults
    supplied_run="$(jq -er '.run_id' "$supplied_record/run.json")"
    record_dir="$test_tmp/mixed-common/dev-flow-v2/runs/$supplied_run"
    mkdir -p "$record_dir"
    cp -R "$supplied_record/." "$record_dir/"
    marker_run_id="$supplied_run"
    marker_registered_at=2026-10-01T00:36:00Z
    supplied_pass="$record_dir/passes/integration-r1-integrator.json"
    # Keep the gate's ordinary GH fixture, but use the real canonical checker
    # against the writer fixture's independent live-review transport.
    cat >"${recheck_dir}/check-codex-cloud-review.sh" <<'REAL_CHECKER'
#!/usr/bin/env bash
exec env PATH="${MIXED_CHECKER_PATH:?}" bash "${MIXED_REAL_CHECKER:?}" "$@"
REAL_CHECKER
    chmod +x "${recheck_dir}/check-codex-cloud-review.sh"
    gate="$recheck_gate"
    base64 <"${repo_root}/agent-registry.json" >"${fixtures}/registry.b64"
    run_gate --integration-cap 5 --integrator-result "$supplied_pass" --codex-recheck "$3" --codex-repo-dir "$4"
    assert_gate 0 pass ready
    echo 'actual checker-only cycle 1, catch-up without carry, authenticated dispatched cycle 2/pass round 1: readiness PASS'
    exit 0
fi

run_checks() {
    gate_rc=0
    gate_out="$("$watchdog_bin" -k 5 "$watchdog_sec" "$gate" checks \
        --repo example/repo --pr 493 --head "$head_sha" 2>&1)" || gate_rc=$?
    check_watchdog "$gate_rc" run_checks "$gate_out"
}

echo "==> Review scheduling uses the handoff classifier without requiring review evidence"
write_defaults
touch "$fixtures/fail-closing-references"
printf '%s\n' '[[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"build","integration_id":42}]}}]]' >"$fixtures/rules.pages.json"
review_checks() {
    jq -cn --arg required "$1" --arg advisory "$2" '[{check_runs:[
        {name:"build",id:11,app:{id:42},status:"completed",conclusion:$required},
        {name:"build",id:12,app:{id:7},status:"completed",conclusion:"failure"},
        {name:"macOS",id:13,status:(if $advisory == "queued" then "queued" else "completed" end),conclusion:$advisory}
    ]}]' >"$fixtures/check-runs.pages.json"
    run_checks
}
review_checks success cancelled
assert_gate 0 pass checks-passed
tail -1 <<<"$gate_out" | jq -e '.required_contexts == ["build"] and .required_ids == ["11"] and
    .reportable_checks == {failing:["build","macOS"],total:2} and (has("fingerprint")|not)' >/dev/null ||
    fail "checks lost app identity or advisory evidence: $gate_out"
review_checks failure success
assert_gate 1 fail checks-failing
review_checks success queued
assert_gate 2 indeterminate checks-pending
printf '%s\n' '[{"check_runs":[]}]' >"$fixtures/check-runs.pages.json"
run_checks
assert_gate 2 indeterminate checks-missing
printf '%s\n' '[[]]' >"$fixtures/statuses.pages.json"
run_checks
assert_gate 2 indeterminate checks-empty
write_defaults
jq '.baseRefName = "other"' "$fixtures/pr-view.json" >"$fixtures/pr-view-second.json"
run_checks
assert_gate 2 indeterminate head-moved
write_defaults
review_checks success cancelled
assert_gate 1 fail checks-failing
printf '%s\n' 'rules/branches/' >"$fixtures/fail-endpoint"
run_checks
assert_gate 2 indeterminate checks-indeterminate

write_defaults
previous=2222222222222222222222222222222222222222
jq --arg sha "$previous" '.headRefOid = $sha' "$fixtures/pr-view.json" >"$fixtures/pr-view-second.json"
mv "$fixtures/pr-view-second.json" "$fixtures/pr-view.json"
run_checks
assert_gate 2 indeterminate head-lag
grep -Fq "compare/$previous...$head_sha" "$log" || fail "head ancestry comparison reversed"
for relation in behind diverged; do
    jq -cn --arg status "$relation" '{status:$status}' >"$fixtures/compare.json"
    run_checks
    assert_gate 1 fail head-mismatch
done
printf '%s\n' 'compare/' >"$fixtures/fail-endpoint"
run_checks
assert_gate 2 indeterminate fetch-failed

echo "==> R4/I1: real attached payload without cycle passes a clean quiet PR"
write_checker_defaults
jq -e 'has("cycle") | not' "$recheck_state" >/dev/null ||
    fail "real checker state must not invent a cycle field"
run_checker_gate
assert_gate 0 pass ready
[ "$(gate_field cycle_evidence | jq -r '.kind')" = checker-state ] ||
    fail "checker-only verdict must name checker-state evidence: $gate_out"
[ "$(gate_field cycle_evidence | jq -r '.path')" = "$recheck_state" ] ||
    fail "checker-only verdict must name the state file: $gate_out"
[ "$(gate_field cycle_evidence | jq -r '.cycle')" = 1 ] ||
    fail "checker-only verdict must record its cycle: $gate_out"
! compgen -G "${record_dir}/passes/integration-*.json" >/dev/null ||
    fail "checker-only test accidentally supplied an integrator pass"

echo "==> #1532: checker-only draft and promoted checks use only the run's declared notices"
tail -1 <<<"$gate_out" | jq -e 'has("expected_activity") | not' >/dev/null || fail "unexpected opt-in"
declare_notice() {
    jq --argjson actor "$1" '.stages.integration.expected_activity =
        {notices:[{actor_id:$actor,surface:"review",body:"Trial ended."}],workflows:[]}' \
        "$record_dir/policy.json" >"$record_dir/policy.next"
    mv "$record_dir/policy.next" "$record_dir/policy.json"
}
declare_notice 199175422
run_checker_gate
assert_gate 0 pass ready
[ "$(gate_field activity_conflict)" = codex-cloud ] || fail "lost legacy Codex identity"
declare_notice 55
run_checker_gate
assert_gate 0 pass ready
[ "$(gate_field activity_conflict)" = null ] || fail "advisory notice conflicts with Codex"
before_notice=$(gate_field fingerprint)
jq -cn '[[{id:88,user:{id:55,type:"Bot",login:"trial"},body:"Trial ended.",state:"COMMENTED"}]]' >"$fixtures/reviews.pages.json"
run_checker_gate
assert_gate 0 pass ready
[ "$(gate_field fingerprint)" != "$before_notice" ] || fail "the check digest lost an earlier notice"
jq -cn --argjson table "$(gate_field expected_activity)" '{expected_activity:$table,old:{review:[],comment:[]}}' >"$fixtures/activity.json"
comparison="$("$watchdog_bin" -k 5 "$watchdog_sec" "$gate" fingerprint --repo example/repo --pr 493 \
    --promotion-activity "$fixtures/activity.json" 2>"$fixtures/activity.err")" || fail "manual comparison failed"
jq -e --arg before "$before_notice" --arg full "$(gate_field fingerprint)" \
    '.fingerprint == $before and .full_fingerprint == $full and .notices == ["review 88"]' <<<"$comparison" >/dev/null ||
    fail "expected the two digests and the listed review in JSON: $comparison"
! grep -q 'review 88' "$fixtures/activity.err" || fail "the listed review leaked to stderr"
jq '.isDraft=false' "$fixtures/pr-view.json" >"$fixtures/non-draft"
mv "$fixtures/non-draft" "$fixtures/pr-view.json"
checker_mode=promoted run_checker_gate
assert_gate 0 pass promoted
accepted="$fixtures/accepted.json"
jq -cn '{expected_activity:{notices:[{actor_id:55,surface:"review",body:"Trial ended."}]}}' >"$accepted"
checker_mode=promoted run_checker_gate --promotion-activity "$accepted"
[ "$gate_rc" -ne 0 ] && grep -q 'Usage:' <<<"$gate_out" || fail "promoted accepted policy input"
declare_notice 56
checker_mode=promoted run_checker_gate
assert_gate 2 indeterminate checker-fast-path-unavailable
write_checker_defaults

echo "==> #1183: a solo record written by the inline path passes the checker-only gate"
# No orchestrator and no brief envelope: an interactive session reserves the
# run with run-record.mjs solo-init and writes every stage through the real
# writers (transition, receipt, adjudicate, bind-pr). The gate is handed that
# record exactly as /integrate hands it one, with the session's own checker
# state, and must accept it. The record's passes review the solo branch's real
# head (receipt admits nothing else), so the gate is run against that head.
solo="${test_tmp}/solo"
# `|| exit 1` on every step: errexit is suppressed inside a subshell whose
# status the caller tests, so it cannot be relied on here.
make_solo_repo() {
    rm -rf "$solo"
    mkdir -p "$solo"
    (
        cd "$solo" || exit 1
        git init -q -b main . || exit 1
        git config user.name Test
        git config user.email test@example.invalid
        git config commit.gpgsign false
        cp "${repo_root}/agent-registry.json" "${repo_root}/.devflow.toml" . || exit 1
        git add . || exit 1
        git commit -q -m "chore: initial" || exit 1
        git update-ref refs/remotes/origin/main HEAD || exit 1
        git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main || exit 1
        git switch -q -c feature-branch || exit 1
        printf 'the change\n' >change.txt
        git add change.txt || exit 1
        git commit -q -m "feat: a change" || exit 1
        git rev-parse HEAD
    ) || fail "could not build the solo scratch repository"
}
build_solo_record() {
    local writer="${repo_root}/ai/skills/universal/dev-flow-support/assets/run-record.mjs"
    local run=run-380-solo run_dir
    (
        cd "$solo" || exit 1
        slate="solo-run-380-solo"
        session="solo-session"
        rc=0
        node "${repo_root}/ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs" resolve \
            --policy .devflow.toml --registry agent-registry.json --json >policy.json || rc=$?
        [ "$rc" -eq 0 ] || [ "$rc" -eq 3 ] || exit 1
        owner_token="$(node "$writer" lock acquire --slate "$slate" --session "$session" --issues 380)" || exit 1
        identity="$(node "$writer" solo-init --owner-token "$owner_token" --session "$session" --run-id "$run" --issue 380 --title "A change" \
            --url https://github.com/example/repo/issues/380 --branch feature-branch \
            --base "$(git rev-parse main)" --policy policy.json \
            --actor-id "$(jq -r '.trusted_orchestrator_actor_ids[0]' agent-registry.json)" \
            --strategy-source default_strategy)" || exit 1
        w() { node "$writer" "$1" --slate "$slate" --session "$session" --owner-token "$owner_token" --run-id "$run" "${@:2}" >/dev/null || exit 1; }
        # The stage-advance binding out of an open confidence stage (harmon-devkit#958).
        bound() {
            printf '%s\n' --from-stage "$1" --generation "$(jq -r .generation <<<"$identity")" --record-digest \
                "sha256:$(node -e 'process.stdout.write(require("crypto").createHash("sha256").update(require("fs").readFileSync(process.argv[1])).digest("hex"))' \
                    "$(jq -r .record_directory <<<"$identity")/run.json")"
        }
        w transition --stage claim
        w transition --stage implement --exit claimed
        w transition --stage verify --exit "committed $head_sha"
        for stage in challenge review; do
            role=challenger finder=codex-adversarial
            [ "$stage" = review ] && role=reviewer finder=codex-verification
            binding=()
            if [ "$stage" = review ]; then
                while IFS= read -r line; do binding+=("$line"); done < <(bound challenge)
            fi
            w transition --stage "$stage" --exit green ${binding[@]+"${binding[@]}"}
            now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
            jq -n --arg role "$role" --arg stage "$stage" --arg finder "$finder" --arg head "$head_sha" \
                --arg now "$now" --arg run "$run" '
                {schema:2, role:$role, status:"completed", head:$head, produced_at:$now,
                 producer:{harness:"claude-code", model:"claude-opus-5-5", tier:"frontier"},
                 run:{run_id:$run, initiated_by:"human"},
                 payload:({stage:$stage, round:1, reviewed_head:$head, finder:$finder, slot:$finder,
                           findings:[], counts:{P0:0,P1:0,P2:0,P3:0}}
                          + (if $role == "challenger" then {attack_scenarios:[{id:"as-1", description:"tried to break the change",
                                                                               outcome:"held", finding_id:null}]} else {} end))}' >pass.json || exit 1
            w receipt --pass pass.json
            jq -n --arg stage "$stage" --arg head "$head_sha" --arg run "$run" \
                '{schema:2, run_id:$run, stage:$stage, round:1, reviewed_head:$head, adjudications:[]}' >adj.json || exit 1
            w adjudicate --file adj.json
        done
        binding=()
        while IFS= read -r line; do binding+=("$line"); done < <(bound review)
        w transition --stage security --exit "converged: empty_round" "${binding[@]}"
        w transition --stage integration --exit clean
        w bind-pr --number 493 --url https://github.com/example/repo/pull/493
    ) || fail "the inline path's real writers could not build a solo record"
    run_dir="$(git -C "$solo" rev-parse --path-format=absolute --git-common-dir)/dev-flow-v2/runs/$run"
    rm -rf "$record_dir"
    mkdir -p "$record_dir"
    cp -R "$run_dir/run.json" "$run_dir/policy.json" "$run_dir/passes" "$run_dir/adjudications" "$record_dir/"
}
saved_head_sha="$head_sha"
head_sha="$(make_solo_repo)"
write_checker_defaults
build_solo_record
jq '.run_id = "run-380-solo"' "$recheck_state" >"$recheck_state.next"
mv "$recheck_state.next" "$recheck_state"
marker_run_id=run-380-solo marker_registered_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)" run_checker_gate
assert_gate 0 pass ready
[ "$(gate_field cycle_evidence | jq -r '.kind')" = checker-state ] ||
    fail "the solo record must pass on checker-state evidence alone: $gate_out"
head_sha="$saved_head_sha"

echo "==> I1: integration finder selections require an integrator"
write_checker_defaults
jq '.finder_selection = [{stage:"integration",configured:["codex-cloud"],requested:["coderabbit-cloud"],effective:["codex-cloud","coderabbit-cloud"]}]' \
    "$record_dir/run.json" >"$record_dir/run.next"
mv "$record_dir/run.next" "$record_dir/run.json"
run_checker_gate
assert_gate 2 indeterminate checker-fast-path-unavailable

echo "==> I1: the active run stage must be integration"
write_checker_defaults
jq '.stage_transitions[-1].exit = "fix" | .stage_transitions += [{stage:"implement",entered_at:"2026-01-01T03:00:00Z"}]' "$record_dir/run.json" >"$record_dir/run.next"
mv "$record_dir/run.next" "$record_dir/run.json"
run_checker_gate
assert_gate 2 indeterminate checker-fast-path-unavailable

echo "==> I1: a reservation cannot supply checker-only evidence"
write_checker_defaults
jq '.phase = "reserved"' "$recheck_state" >"$recheck_state.next"
mv "$recheck_state.next" "$recheck_state"
run_checker_gate
assert_gate 2 indeterminate checker-fast-path-unavailable

echo "==> I2: changed live checker bytes invalidate the snapshot verdict"
write_checker_defaults
export RECHECK_MUTATE_STATE="$recheck_state"
run_checker_gate
unset RECHECK_MUTATE_STATE
assert_gate 2 indeterminate codex-stale
jq -e '.phase == "reserved" and .charged_cycles == 2' "$recheck_state" >/dev/null ||
    fail "snapshot regression did not replace the original state"

echo "==> I2: replacing the live file with identical bytes still passes"
write_checker_defaults
export RECHECK_MUTATE_STATE="$recheck_state" RECHECK_REPLACE_IDENTICAL=1
run_checker_gate
unset RECHECK_MUTATE_STATE RECHECK_REPLACE_IDENTICAL
assert_gate 0 pass ready

echo "==> R5: a real Codex finder profile qualifies; other finder actors do not"
write_checker_defaults
checker_finder_profile="$(jq -c '.finders[] | select(.slug == "codex-cloud") | {
  slug:.slug, actor_id:(.trusted_actor_id | tostring), actor_login:.trusted_actor_login,
  trigger_mechanism:.collection.trigger.mechanism, trigger_body:.collection.trigger.body,
  reviewer_login:.collection.trigger.reviewer_login,
  surfaces:.collection.terminal_signals.surfaces,
  head_binding:.collection.terminal_signals.head_binding,
  verdict_mode:.collection.terminal_signals.verdict_mode,
  clean_verdict:.collection.terminal_signals.clean_verdict,
  actionable_pattern:.collection.terminal_signals.actionable_pattern,
  severity_marker:.collection.terminal_signals.severity_marker,
  metadata_line:.collection.terminal_signals.metadata_line,
  about_summary:.collection.terminal_signals.about_summary,
  heading:.collection.terminal_signals.heading,
  carrier_sentence:.collection.terminal_signals.carrier_sentence,
  success_reaction:.collection.terminal_signals.success_reaction,
  pending_reaction:.collection.terminal_signals.pending_reaction
}' "${repo_root}/agent-registry.json")"
jq --argjson finder "$checker_finder_profile" '.finder = $finder' \
    "$recheck_state" >"${recheck_state}.next"
mv "${recheck_state}.next" "$recheck_state"
run_checker_gate
assert_gate 0 pass ready
echo "==> I2: agreeing registry and state cannot replace the policy-pinned Codex actor"
for foreign_actor in id login; do
    write_checker_defaults
    if [ "$foreign_actor" = id ]; then
        jq '(.finders[] | select(.slug == "codex-cloud") | .trusted_actor_id) = "12345678"' \
            "${repo_root}/agent-registry.json" | base64 >"${fixtures}/registry.b64"
        foreign_profile="$(jq -c '.actor_id = "12345678"' <<<"$checker_finder_profile")"
    else
        jq '(.finders[] | select(.slug == "codex-cloud") | .trusted_actor_login) = "other-reviewer[bot]"' \
            "${repo_root}/agent-registry.json" | base64 >"${fixtures}/registry.b64"
        foreign_profile="$(jq -c '.actor_login = "other-reviewer[bot]"' <<<"$checker_finder_profile")"
    fi
    jq --argjson finder "$foreign_profile" '.finder = $finder' "$recheck_state" >"$recheck_state.next"
    mv "$recheck_state.next" "$recheck_state"
    run_checker_gate
    assert_gate 2 indeterminate checker-fast-path-unavailable
done

echo "==> I1: trusted profile must inspect both comment and review surfaces"
for omitted_surface in comment review; do
    write_checker_defaults
    jq --arg omit "$omitted_surface" '(.finders[] | select(.slug == "codex-cloud") | .collection.terminal_signals.surfaces) -= [$omit]' \
        "${repo_root}/agent-registry.json" | base64 >"${fixtures}/registry.b64"
    reduced_profile="$(jq -c --arg omit "$omitted_surface" '.surfaces -= [$omit]' <<<"$checker_finder_profile")"
    jq --argjson finder "$reduced_profile" '.finder = $finder' "$recheck_state" >"$recheck_state.next"
    mv "$recheck_state.next" "$recheck_state"
    run_checker_gate
    assert_gate 2 indeterminate checker-fast-path-unavailable
done

echo "==> I1: null finder requires trusted legacy defaults"
write_checker_defaults
jq '(.finders[] | select(.slug == "codex-cloud") | .collection.terminal_signals.success_reaction) = "hooray"' \
    "${repo_root}/agent-registry.json" | base64 >"${fixtures}/registry.b64"
run_checker_gate
assert_gate 2 indeterminate checker-fast-path-unavailable

for changed_classifier in '.success_reaction = "eyes"' '.surfaces = ["reaction"]'; do
    write_checker_defaults
    tampered_profile="$(jq -c "$changed_classifier" <<<"$checker_finder_profile")"
    jq --argjson finder "$tampered_profile" '.finder = $finder' \
        "$recheck_state" >"${recheck_state}.next"
    mv "${recheck_state}.next" "$recheck_state"
    run_checker_gate
    assert_gate 2 indeterminate checker-fast-path-unavailable
done
for finder_slug in copilot-cloud codex-cloud; do
    write_checker_defaults
    jq --argjson finder "$checker_finder_profile" --arg slug "$finder_slug" \
        '.finder = ($finder + {slug:$slug,actor_id:"175728472"})' \
        "$recheck_state" >"${recheck_state}.next"
    mv "${recheck_state}.next" "$recheck_state"
    run_checker_gate
    assert_gate 2 indeterminate checker-fast-path-unavailable
done

echo "==> R5: any exempt cycle requires integrator evidence despite a declared cap"
write_checker_defaults
jq '.exempt_cycles = 1' "$recheck_state" >"${recheck_state}.next"
mv "${recheck_state}.next" "$recheck_state"
run_checker_gate --integration-exempt-cap 1
assert_gate 2 indeterminate checker-fast-path-unavailable

echo "==> #1070: non-clean checker evidence remains indeterminate"
write_checker_defaults
recorded_result="$(gated_round 1 1)"
run_checker_gate
assert_gate 2 indeterminate checker-fast-path-unavailable
write_checker_defaults
recorded_result="$(gated_round 1 1)"
jq '.payload.verdict = "pending"' "$recorded_result" >"${recorded_result}.next"
mv "${recorded_result}.next" "$recorded_result"
cp "$recorded_result" "${record_dir}/passes/integration-r1-codex-cloud.json"
run_checker_gate
assert_gate 2 indeterminate checker-fast-path-unavailable

echo "==> R2: any integration adjudication requires the integrator path"
write_checker_defaults
jq -cn --arg head "$head_sha" '{schema:2,run_id:"test-run",stage:"integration",round:1,
  reviewed_head:$head,adjudications:[]}' >"${record_dir}/adjudications/integration-r1.json"
run_checker_gate
assert_gate 2 indeterminate checker-fast-path-unavailable

echo "==> R3: every non-allowlisted body requires the integrator path"
for surface in top reviews; do
    for finding_body in \
        '[P1] control: plain badge' \
        '**[P1]** rollback drops the users table' \
        '1. [P0] data loss on retry' \
        '> [P1] quoted concern' \
        'Severity: P1 - this breaks the migration' \
        '⚠️ P1 rollback is unsafe' \
        '- **[P2]** list bold bracket' \
        'Please do not promote: this deletes production data on rollback.' \
        'Adjudicated an earlier head; gate evidence recorded' \
        '@codex review extra words'; do
        write_checker_defaults
        # The caller/maintainer account is deliberately not exempt.
        jq -cn --arg body "$finding_body" '[[{id:50,body:$body,state:"COMMENTED",
          user:{id:1,login:"pr-author"}}]]' >"${fixtures}/${surface}.pages.json"
        run_checker_gate
        assert_gate 2 indeterminate checker-fast-path-unavailable
    done
done

echo "==> R3: only Codex bodies and exact trimmed triggers qualify"
write_checker_defaults
printf '%s\n' '[[{"id":50,"body":"  @codex review\n","user":{"id":1}},
  {"id":51,"body":"[P1] Codex body classified by the live checker","user":{"id":199175422}}]]' >"${fixtures}/top.pages.json"
printf '%s\n' '[[{"id":60,"body":"","user":{"id":9}},
  {"id":61,"body":"@codex review","user":{"id":9}},
  {"id":62,"body":"Codex verdict","user":{"id":199175422}}]]' >"${fixtures}/reviews.pages.json"
run_checker_gate
assert_gate 0 pass ready
write_checker_defaults
printf '%s\n' '[[{"id":50,"body":"","user":{"id":1}}]]' >"${fixtures}/top.pages.json"
run_checker_gate
assert_gate 2 indeterminate checker-fast-path-unavailable

# #1504: readiness delegates receipt classification to the live checker;
# this suite's sibling checker stub supplies the clean result, while the
# checker suite exercises actual marked/unmarked receipts and negative cases.
for receipt_profile in legacy finder; do
    echo "==> receipt comment keeps the $receipt_profile checker-only path available"
    write_checker_defaults
    if [ "$receipt_profile" = finder ]; then
        jq --slurpfile registry "${repo_root}/agent-registry.json" '
          .finder = ($registry[0].finders[] | select(.slug == "codex-cloud") |
            {slug:.slug,actor_id:(.trusted_actor_id | tostring),actor_login:.trusted_actor_login,
             trigger_mechanism:.collection.trigger.mechanism,trigger_body:.collection.trigger.body,
             reviewer_login:.collection.trigger.reviewer_login} + .collection.terminal_signals)
          ' "$recheck_state" >"$recheck_state.next"
        mv "$recheck_state.next" "$recheck_state"
    fi
    jq -cn --arg head "$head_sha" '[[{id:8400,user:{id:199175422},
      body:("<!-- codex-review-receipt:v1 -->\n\nCodex Review: Didn\u0027t find any major issues. Keep them coming!\n\n**Reviewed commit:** `" + $head + "`")}]]' \
        >"${fixtures}/top.pages.json"
    run_checker_gate
    assert_gate 0 pass ready
    grep -Fq 'CHECKER check' "$log" || fail "readiness did not recheck the receipt"
done

echo "==> R2: only resolved codex-cloud alone qualifies"
for finders in '[]' '["coderabbit-cloud"]' '["codex-cloud","coderabbit-cloud"]'; do
    write_checker_defaults
    jq --argjson finders "$finders" '.stages.integration.finders = $finders' \
        "${record_dir}/policy.json" >"${record_dir}/policy.next"
    mv "${record_dir}/policy.next" "${record_dir}/policy.json"
    run_checker_gate
    assert_gate 2 indeterminate checker-fast-path-unavailable
done
write_checker_defaults
rm "${record_dir}/policy.json"
run_checker_gate
assert_gate 2 indeterminate checker-fast-path-unavailable

for checker_exit in 2 11 12 13 14; do
    write_checker_defaults
    export RECHECK_FAKE_EXIT="$checker_exit"
    run_checker_gate
    unset RECHECK_FAKE_EXIT
    assert_gate 2 indeterminate codex-stale
done

echo "==> #1070: checker identity and cycle spend cannot be bypassed"
write_checker_defaults
jq --arg head "$moved_sha" '.head = $head' "$recheck_state" >"${recheck_state}.next"
mv "${recheck_state}.next" "$recheck_state"
run_checker_gate
assert_gate 2 indeterminate codex-stale
write_checker_defaults
jq '.charged_cycles = 2' "$recheck_state" >"${recheck_state}.next"
mv "${recheck_state}.next" "$recheck_state"
run_checker_gate
assert_gate 2 indeterminate checker-fast-path-unavailable
write_checker_defaults
jq '.settled = [{comment_id:50}]' "$recheck_state" >"${recheck_state}.next"
mv "${recheck_state}.next" "$recheck_state"
run_checker_gate
assert_gate 2 indeterminate checker-fast-path-unavailable
write_checker_defaults
jq 'del(.charged_cycles,.exempt_cycles)' "$recheck_state" >"${recheck_state}.next"
mv "${recheck_state}.next" "$recheck_state"
run_checker_gate
assert_gate 2 indeterminate malformed-data
write_checker_defaults
jq 'del(.exempt_cycles)' "$recheck_state" >"${recheck_state}.next"
mv "${recheck_state}.next" "$recheck_state"
run_checker_gate
assert_gate 2 indeterminate malformed-data
write_checker_defaults
run_checker_gate --integration-cap 0
assert_gate 2 indeterminate codex-cap-mismatch
write_checker_defaults
jq '.charged_cycles = -1' "$recheck_state" >"${recheck_state}.next"
mv "${recheck_state}.next" "$recheck_state"
run_checker_gate
assert_gate 2 indeterminate malformed-data

echo "==> R4 REPRO-A/B: answered human and Codex inline findings need an integrator"
for reviewer_id in 9 199175422; do
    write_checker_defaults
    jq -cn --argjson reviewer "$reviewer_id" '[[
      {id:20,body:"[P1] rollback loses data",path:"example.sh",
       user:{id:$reviewer,login:"reviewer"},
       created_at:"2026-01-01T00:00:00Z",updated_at:"2026-01-01T00:00:00Z"},
      {id:21,in_reply_to_id:20,body:(if $reviewer == 9 then "ack" else
          "Declined: verified against this head; no defect." end),
       user:{id:1,login:"pr-author"},
       created_at:"2026-01-01T00:01:00Z",updated_at:"2026-01-01T00:01:00Z"}
    ]]' >"${fixtures}/inline.pages.json"
    printf '%s\n' '[20]' >"${fixtures}/resolved-roots.json"
    # Empty review prose, no top-level finding, one charged cycle and no
    # settled entries: the inline surface alone must close the fast path.
    run_checker_gate
    assert_gate 2 indeterminate checker-fast-path-unavailable
done

echo "==> #1070: direct evidence still reads live CI, thread replies and deferred record"
write_checker_defaults
printf '%s\n' '[{"total_count":1,"check_runs":[{"name":"build","status":"in_progress","conclusion":null}]}]' >"${fixtures}/check-runs.pages.json"
run_checker_gate
assert_gate 2 indeterminate checks-pending
write_checker_defaults
printf '%s\n' '[[{"id":20,"body":"review finding","user":{"id":9,"login":"reviewer"}}]]' >"${fixtures}/inline.pages.json"
run_checker_gate
assert_gate 1 fail threads-unanswered
write_checker_defaults
jq -cn --arg head "$head_sha" \
    '{schema:2, run_id:"test-run", stage:"review", round:1,
      reviewed_head:$head,
      adjudications:[{finding_id:"review-r1-codex-cli-1",
        reviewer_priority:"P2", adjudicated_priority:"P2",
        disposition:"defer", reason:"carrying to integration",
        evidence:"needs a second look", override:null}]}' \
    >"${record_dir}/adjudications/review-r1.json"
write_review_r1_pass review-r1-codex-cli-1
run_checker_gate
assert_gate 1 fail deferred-unsettled

echo "==> #1070: a supplied malformed integrator result never falls back to checker evidence"
write_checker_defaults
printf '%s\n' '{}' >"${fixtures}/bad-result.json"
run_checker_gate --integrator-result "${fixtures}/bad-result.json"
assert_gate 2 indeterminate codex-indeterminate
write_defaults
jq -cn --arg head "$head_sha" '{repo:"example/repo",pr:493,head:$head}' >"$recheck_state"

echo "==> full pass (Codex cycle terminal-clean) prints a fingerprint, stable across two runs on identical data"
write_defaults
clean_result="$(write_integrator_result clean "$(codex_cycle_json 0)")"
run_gate_recheck_clean --integrator-result "$clean_result" --integration-cap 1
assert_gate 0 pass ready
[ "$(gate_field cycle_evidence | jq -r '.kind')" = integrator-result ] ||
    fail "supplied-result verdict must name integrator-result evidence: $gate_out"
first_fingerprint="$(gate_field fingerprint)"
[ -n "$first_fingerprint" ] && [ "$first_fingerprint" != "null" ] ||
    fail "pass did not print a fingerprint: $gate_out"
rm -f "${fixtures}/pr-view-count"
run_gate_recheck_clean --integrator-result "$clean_result" --integration-cap 1
assert_gate 0 pass ready
second_fingerprint="$(gate_field fingerprint)"
[ "$first_fingerprint" = "$second_fingerprint" ] ||
    fail "fingerprint unstable across identical runs: $first_fingerprint vs $second_fingerprint"

echo "==> the fingerprint subcommand reproduces the pass fingerprint (post-promotion compare)"
set +e
fp_out="$("$watchdog_bin" -k 5 "$watchdog_sec" "$gate" fingerprint \
    --repo example/repo --pr 493 2>&1)"
fp_rc=$?
set -e
check_watchdog "$fp_rc" fingerprint "$fp_out"
[ "$fp_rc" -eq 0 ] || fail "fingerprint subcommand failed: $fp_out"
standalone_fingerprint="$(printf '%s\n' "$fp_out" | tail -n 1 | jq -r '.fingerprint')"
[ "$standalone_fingerprint" = "$first_fingerprint" ] ||
    fail "fingerprint subcommand disagrees with check's: $standalone_fingerprint vs $first_fingerprint"

# harmon-devkit#1787: declared bot status spans. The bodies are real versions of
# CodeRabbit's one comment on harmon-devkit#2616, #2618, #2619 and #2621,
# numbered from 0 in edit order.
echo "==> #1787: a declared status rewrite leaves the fingerprint unchanged; undeclared it moves"
activity_fx="${source_root}/scripts/fixtures/comment-activity"
activity_base="b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"
activity_start='<!-- This is an auto-generated comment: skip review by coderabbit.ai -->'
activity_end='<!-- end of auto-generated comment: skip review by coderabbit.ai -->'
activity_edit=0
write_defaults
jq --arg base "$activity_base" '.base = {sha:$base}' "${fixtures}/pr.json" >"${fixtures}/pr.json.next"
mv "${fixtures}/pr.json.next" "${fixtures}/pr.json"

# Without the key: the repository's own registry carries it once the list ships.
plain_registry() { jq -c 'del(.status_comments)' "${repo_root}/agent-registry.json" | base64 >"${fixtures}/registry.b64"; }
# declared_registry [JQ_FILTER] — the registry plus the CodeRabbit entry.
declared_registry() {
    jq -c --slurpfile add "$activity_fx/registry-status-comments.json" ". + \$add[0] | ${1:-.}" \
        "${repo_root}/agent-registry.json" | base64 >"${fixtures}/registry.b64"
}
# version_file PR VERSION — one comment version as a file.
version_file() {
    jq -er --arg v "$2" '.versions[$v].body' "$activity_fx/pr-$1.json" >"${test_tmp}/activity-$1-$2.md" ||
        fail "#1787: no version $2 of the #$1 comment"
    printf '%s' "${test_tmp}/activity-$1-$2.md"
}
# top_comment BODY_FILE [ACTOR] — the PR's one top-level comment; each call is a later edit.
top_comment() {
    activity_edit=$((activity_edit + 1))
    jq -cn --rawfile body "$1" --argjson actor "${2:-136622811}" --arg at "edit-$activity_edit" \
        '[[{id:90,user:{id:$actor,login:"coderabbitai[bot]"},body:$body,updated_at:$at}]]' >"${fixtures}/top.pages.json" ||
        fail "#1787: cannot write the top-level comment fixture"
    return 0
}
activity() {
    "$watchdog_bin" -k 5 "$watchdog_sec" "$gate" fingerprint --repo example/repo --pr 493 2>"${test_tmp}/activity.err" |
        jq -er .fingerprint
}
# expect_activity same|moved LABEL BEFORE AFTER [ACTOR]
expect_activity() {
    local before after
    top_comment "$3" "${5:-}"
    before="$(activity)" || fail "#1787 $2: no fingerprint: $(cat "${test_tmp}/activity.err")"
    top_comment "$4" "${5:-}"
    after="$(activity)" || fail "#1787 $2: no fingerprint: $(cat "${test_tmp}/activity.err")"
    case "$1" in
    same) [ "$before" = "$after" ] || fail "#1787 $2: the fingerprint moved" ;;
    moved) [ "$before" != "$after" ] || fail "#1787 $2: the fingerprint did not move" ;;
    *) fail "#1787: unknown expectation $1" ;;
    esac
}

# The four rewrites `gh pr ready` caused, the one a PR body edit caused
# (harmon-devkit#2619 v7, which stopped the handoff driver) and a blank-line one.
for pair in "2616 v7 v8" "2618 v9 v10" "2619 v8 v9" "2621 v8 v9" "2619 v6 v7" "2621 v7 v8"; do
    read -r activity_pr before_version after_version <<<"$pair"
    before_file="$(version_file "$activity_pr" "$before_version")"
    after_file="$(version_file "$activity_pr" "$after_version")"
    declared_registry
    expect_activity same "$pair declared" "$before_file" "$after_file"
    plain_registry
    expect_activity moved "$pair undeclared" "$before_file" "$after_file"
done

echo "==> #1787: review content still moves it with the list declared"
declared_registry
v8="$(version_file 2621 v8)"
v9="$(version_file 2621 v9)"
expect_activity moved "findings appear" "$(version_file 2621 v2)" "$(version_file 2621 v3)"
expect_activity moved "a refreshed assessment" "$(version_file 2621 v3)" "$(version_file 2621 v4)"
# changed NAME SED_PROGRAM [BASE] — v9 (or BASE) with one edit, which must have applied.
changed() {
    sed "$2" "${3:-$v9}" >"${test_tmp}/activity-$1.md" || fail "#1787 $1: sed failed"
    ! cmp -s "${3:-$v9}" "${test_tmp}/activity-$1.md" || fail "#1787 $1: the edit did not apply"
    printf '%s' "${test_tmp}/activity-$1.md"
}
expect_activity moved "the risk level" "$v9" "$(changed level 's|Low</strong> · previous review|High</strong> · previous review|')"
expect_activity moved "the architecture finding" "$v9" "$(changed architecture 's/Trivial · security/Major · security/')"
expect_activity moved "text added outside every span" "$v9" "$(changed appended '$a\
The rollback loses data.')"
expect_activity moved "an unquoted line inside the block" \
    "$(changed unquoted-a "s|^${activity_end}\$|The rollback loses data.\\
&|")" \
    "$(changed unquoted-b "s|^${activity_end}\$|The retry never stops.\\
&|")"
# A block counts only first after the marker, or first after its `after` section.
# v8 has that section and no block: whatever pair stands further down counts.
pair_after() { # NAME TEXT — v8 with a quoted pair at its end
    changed "$1" "\$a\\
${activity_start}\\
> $2\\
${activity_end}" "$v8"
}
expect_activity moved "a quoted finding in a block further down" \
    "$(pair_after quoted-a 'The rollback loses data.')" "$(pair_after quoted-b 'The retry never stops.')"
fenced_pair() { # NAME TEXT — the same pair inside a code fence
    changed "$1" "\$a\\
\`\`\`\\
${activity_start}\\
> $2\\
${activity_end}\\
\`\`\`" "$v8"
}
expect_activity moved "a pair in a code fence" \
    "$(fenced_pair fence-a 'The rollback loses data.')" "$(fenced_pair fence-b 'The retry never stops.')"
# v9 carries the block; run_id NAME ID PROGRAM [BASE] edits the text inside it.
run_id() {
    changed "$1" "s|\\(Run ID\\*\\*: \\)\`[0-9a-f-]*\`|\\1\`$2\`|${3:+;$3}" "${4:-$v9}"
}
expect_activity same "text inside the block, after its section" "$v9" "$(run_id section-layout 1111)"
bare="$(version_file 2621 v0)"
expect_activity same "text inside the block, first after the marker" "$bare" "$(run_id bare-layout 1111 '' "$bare")"
# still_counts LABEL PROGRAM — with PROGRAM applied the block is not declared text.
still_counts() {
    expect_activity moved "$1" "$(run_id "kept-a" 1111 "$2")" "$(run_id "kept-b" 2222 "$2")"
}
still_counts "an end line that repeats" "\$a\\
${activity_end}"
still_counts "a start line that repeats" "\$a\\
${activity_start}"
still_counts "a second copy of the section's start line" '$a\
<!-- review_stack_entry_start -->'
still_counts "a section that is not directly behind the marker" '3a\
Text ahead of the section.'
still_counts "a section that never ends" 's|^<!-- review_stack_entry_end -->$|<!-- no end -->|'
cr=$'\r'
quick_retry='^> Use the checkbox below for a quick retry:$'
expect_activity moved "a lone carriage return in a quoted line" \
    "$(changed cr-a "s|${quick_retry}|> ok${cr}The rollback loses data.|")" \
    "$(changed cr-b "s|${quick_retry}|> ok${cr}The retry never stops.|")"
expect_activity same "a carriage return at a quoted line's end" \
    "$(changed cr-end "s|${quick_retry}|&${cr}|")" "$(run_id cr-end-run 1111 "s|${quick_retry}|&${cr}|")"

# A tail is cut only in its declared form, at the end of a line with its prefix.
tail='<code>8db2b<\/code>$'
expect_activity moved "another word where the tail stands" \
    "$(changed high "s| · previous review ${tail}| · High|")" \
    "$(changed critical "s| · previous review ${tail}| · Critical|")"
expect_activity moved "the tail form ahead of the end of the line" \
    "$(changed mid-a "s| · previous review ${tail}|& and more|")" \
    "$(changed mid-b "s| · previous review ${tail}| · previous review <code>11111<\/code> and more|")"
expect_activity moved "the prefix further along a line" \
    "$(changed prefix-a '$a\
> <strong>Merge Risk:</strong> High · up to <code>aaaaa</code>')" \
    "$(changed prefix-b '$a\
> <strong>Merge Risk:</strong> High · up to <code>bbbbb</code>')"
expect_activity moved "trailing spaces on a line with no tail" "$v9" "$(changed trailing 's|^\*\*Change:\*\* Bug fix$|&  |')"
expect_activity moved "a space inside a line" "$v9" "$(changed inner 's|Bug fix$|Bugfix|')"
# An entry, or a tail, declared twice still cuts one tail: the one before counts.
twice_a="$(changed twice-a "s| · previous review ${tail}| · up to <code>aaaaa<\/code>&|")"
twice_b="$(changed twice-b "s| · previous review ${tail}| · up to <code>ccccc<\/code>&|")"
declared_registry '.status_comments += .status_comments'
expect_activity moved "an entry declared twice" "$twice_a" "$twice_b"
declared_registry '.status_comments[0].line_tails += .status_comments[0].line_tails'
expect_activity moved "a tail declared twice" "$twice_a" "$twice_b"
declared_registry
expect_activity same "spaces ahead of a cut tail" "$v9" "$(changed spaces "s| · previous review ${tail}|   &|")"
# Where two entries match a comment the first alone counts: this one declares no block.
declared_registry '.status_comments = [(.status_comments[0] | del(.block))] + .status_comments'
expect_activity moved "a block only the second matching entry declares" "$v9" "$(run_id second-entry 1111)"
declared_registry
expect_activity moved "the same marker from another actor" "$v8" "$v9" 1
printf 'Review skipped.\n' >"${test_tmp}/activity-unmarked.md"
expect_activity moved "the same actor without the marker" "${test_tmp}/activity-unmarked.md" "${test_tmp}/activity-unmarked.md"
top_comment "$v9"
one_comment="$(activity)"
jq -c '.[0] += [.[0][0] + {id:91}]' "${fixtures}/top.pages.json" >"${fixtures}/top.pages.json.next"
mv "${fixtures}/top.pages.json.next" "${fixtures}/top.pages.json"
two_comments="$(activity)" || fail "#1787: no fingerprint for two comments: $(cat "${test_tmp}/activity.err")"
[ "$two_comments" != "$one_comment" ] || fail "#1787: a new comment from the declared bot did not move the fingerprint"

echo "==> #1787: the list is read at the PR's base commit, never at its head"
declared_registry
mv "${fixtures}/registry.b64" "${fixtures}/registry-${head_sha}.b64"
plain_registry
: >"$log"
expect_activity moved "a list only the head carries" "$v8" "$v9"
[ "$(grep -n -m1 'contents/agent-registry.json' "$log" | cut -d: -f1)" -lt \
    "$(grep -n -m1 'issues/493/comments' "$log" | cut -d: -f1)" ] || fail "#1787: the list was read after the comments"
grep -Fq "contents/agent-registry.json?ref=${activity_base}" "$log" || fail "#1787: the registry was not read at the base commit"
! grep -Fq "contents/agent-registry.json?ref=${head_sha}" "$log" || fail "#1787: the registry was read at the head"
rm -f "${fixtures}/registry-${head_sha}.b64"

echo "==> #1787: no key, no registry, a failed read or a malformed entry give today's bytes"
top_comment "$v9"
# Today's derivation, spelled out: title and body, then reviews, top-level
# comments, inline comments and threads.
todays="$(printf '%s\n' "$(jq -cS '{title,body}' "${fixtures}/pr.json")" '[]' \
    "$(jq -c 'add // [] | map({id, u:.user.login, b:.body, t:.updated_at}) | sort_by(.id)' "${fixtures}/top.pages.json")" \
    '[]' '[]' | if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi)"
todays="${todays%% *}"
# said PATTERN TEXT — how many lines of TEXT match.
said() { grep -c "$1" <<<"$2" || :; }
unread='cannot read agent-registry.json at'
malformed_line='status_comments .* is malformed'
# todays_bytes LABEL UNREAD MALFORMED — and how often each was said.
todays_bytes() {
    local got messages
    got="$(activity)" || fail "#1787 $1: no fingerprint: $(cat "${test_tmp}/activity.err")"
    [ "$got" = "$todays" ] || fail "#1787 $1: not today's fingerprint"
    messages="$(cat "${test_tmp}/activity.err")"
    [ "$(said "$unread" "$messages")" = "$2" ] || fail "#1787 $1: a failed read said other than $2 times: $messages"
    [ "$(said "$malformed_line" "$messages")" = "$3" ] || fail "#1787 $1: a malformed list said other than $3 times: $messages"
}
plain_registry
todays_bytes "no key" 0 0
printf '%s\n' 'contents/agent-registry.json' >"${fixtures}/fail-endpoint"
printf '%s\n' 'gh: Server Error (HTTP 500)' >"${fixtures}/fail-diagnostic"
printf '%s\n' '{"message":"Server Error","status":"500"}' >"${fixtures}/fail-body"
declared_registry
todays_bytes "a failed read" 1 0
# A 404 as gh prints it: the body on standard output, its own line on the other.
printf '%s\n' 'gh: Not Found (HTTP 404)' >"${fixtures}/fail-diagnostic"
printf '%s\n' '{"message":"Not Found","status":"404"}' >"${fixtures}/fail-body"
todays_bytes "a repository without the file" 0 0
rm -f "${fixtures}/fail-body"
todays_bytes "a failure that only mentions 404 on standard error" 1 0
rm -f "${fixtures}/fail-endpoint" "${fixtures}/fail-diagnostic"
printf 'not a registry\n' | base64 >"${fixtures}/registry.b64"
todays_bytes "an unreadable registry" 1 0
declared_registry
printf '!!\n' >>"${fixtures}/registry.b64"
todays_bytes "broken base64" 1 0
declared_registry
base64 -d <"${fixtures}/registry.b64" >"${test_tmp}/activity-registry.json"
cat "${test_tmp}/activity-registry.json" "${test_tmp}/activity-registry.json" | base64 >"${fixtures}/registry.b64"
todays_bytes "two JSON documents" 1 0
declared_registry 'del(.status_comments[0].block, .status_comments[0].line_tails)'
todays_bytes "an entry that declares no span" 0 0
# The last tail compiles alone and not anchored: its comment swallows the anchor.
for malformed in \
    '.status_comments[0].actor_id = 136622811' \
    '.status_comments[0].actor_id = "coderabbitai[bot]"' \
    '.status_comments[0].actor_id += "\n"' \
    '.status_comments[0].marker = ""' \
    '.status_comments[0].block.start = ""' \
    '.status_comments[0].block.end = ""' \
    '.status_comments[0].block.after = "a"' \
    'del(.status_comments[0].block.after.end)' \
    '.status_comments[0].block.after.start = ""' \
    '.status_comments[0].block.after.extra = "a"' \
    '.status_comments[0].block |= (.after.start = .start)' \
    '.status_comments[0].block |= (.after.end = .end)' \
    '.status_comments[0].block |= (.after.end = .start)' \
    '.status_comments[0].block = [.status_comments[0].block]' \
    '.status_comments[0].line_tails[0].tail = "(?x)a #"' \
    '.status_comments[0].line_tails[0].prefix = "<strong"' \
    'del(.status_comments[0].line_tails[0].tail)' \
    '.status_comments[0].line_tails[0].tail = ""' \
    '.status_comments[0].line_tails[0].tail = "("' \
    '.status_comments[0].line_tails[0].tail = "a)|(b"' \
    '.status_comments[0].line_tails[0].tail = "x*"' \
    '.status_comments[0].line_tails[0].from = " · "' \
    '.status_comments[0].blocks = []' \
    '.status_comments = {}' \
    '.status_comments += [{actor_id: "2"}]'; do
    declared_registry "$malformed"
    todays_bytes "malformed: $malformed" 0 1
done

echo "==> #1787: a line on standard error beside a good read changes nothing"
declared_registry
printf '%s\n' 'A new release of gh is available' >"${fixtures}/registry-stderr"
expect_activity same "a hint beside the list" "$v8" "$v9"
[ "$(said "$unread" "$(cat "${test_tmp}/activity.err")")" = 0 ] || fail "#1787: a good read was called failed"
rm -f "${fixtures}/registry-stderr"

echo "==> #1787: a base commit in capitals reads the same list"
declared_registry
jq '.base.sha |= ascii_upcase' "${fixtures}/pr.json" >"${fixtures}/pr.json.next"
mv "${fixtures}/pr.json.next" "${fixtures}/pr.json"
expect_activity same "a base commit in capitals" "$v8" "$v9"

echo "==> #1787: the check's list is the one the second read uses, and each fault is said once"
# A check computes the fingerprint twice and reads the list once.
for activity_case in declared malformed unreadable; do
    write_defaults
    jq --arg base "$activity_base" '.base = {sha:$base}' "${fixtures}/pr.json" >"${fixtures}/pr.json.next"
    mv "${fixtures}/pr.json.next" "${fixtures}/pr.json"
    case "$activity_case" in
    declared) declared_registry ;;
    malformed) declared_registry '.status_comments[0].marker = ""' ;;
    unreadable) printf 'not a registry\n' | base64 >"${fixtures}/registry.b64" ;;
    esac
    top_comment "$v9"
    run_gate
    assert_gate 0 pass ready
    checked="$(gate_field fingerprint)"
    used="$(gate_field status_rules | jq -c .)"
    [ "$(grep -c 'contents/agent-registry.json' "$log")" = 1 ] || fail "#1787 $activity_case: the check did not read the list exactly once"
    [ "$(said "$malformed_line" "$gate_out")" = "$([ "$activity_case" = malformed ] && echo 1 || echo 0)" ] ||
        fail "#1787 $activity_case: the malformed list was not said the right number of times: $gate_out"
    [ "$(said "$unread" "$gate_out")" = "$([ "$activity_case" = unreadable ] && echo 1 || echo 0)" ] ||
        fail "#1787 $activity_case: the failed read was not said the right number of times: $gate_out"
    case "$activity_case" in
    declared) [ "$used" != '[]' ] || fail "#1787: the verdict carries no list" ;;
    *) [ "$used" = '[]' ] || fail "#1787 $activity_case: the verdict carries a list: $used" ;;
    esac
    # With the list given nothing is read, so a registry gone since changes nothing.
    rm -f "${fixtures}/registry.b64"
    : >"$log"
    given="$("$watchdog_bin" -k 5 "$watchdog_sec" "$gate" fingerprint --repo example/repo --pr 493 --status-rules "$used" | jq -er .fingerprint)" ||
        fail "#1787 $activity_case: no fingerprint from the given list"
    [ "$given" = "$checked" ] || fail "#1787 $activity_case: the given list does not reproduce the check's value"
    ! grep -q 'contents/agent-registry.json' "$log" || fail "#1787 $activity_case: a given list was read again"
done
for refused in '' '{}' 'nonsense' '[{"actor_id":"1"}]'; do
    ! "$watchdog_bin" -k 5 "$watchdog_sec" "$gate" fingerprint --repo example/repo --pr 493 --status-rules "$refused" >/dev/null 2>&1 ||
        fail "#1787: --status-rules accepted $refused"
done
run_gate --status-rules '[]'
[ "$gate_rc" -ne 0 ] && [[ "$gate_out" != *'"status":"pass"'* ]] || fail "#1787: check accepted a caller's list: $gate_out"
rm -f "${fixtures}/registry.b64"

echo "==> BLOCKED mergeStateStatus and REVIEW_REQUIRED are promotable (never require CLEAN)"
# The defaults above already pin BLOCKED + REVIEW_REQUIRED; this case exists
# so a regression toward must-be-CLEAN names itself.
write_defaults
run_gate
assert_gate 0 pass ready

echo "==> #2139: a Codex-review-off policy (challenge, review, integration, min_rounds all 0) reaches the ordinary conditions"
# harmon-init writes exactly this rounds table when use_codex_review is off, and
# the policy reader resolves it. The gate's readiness-input projection reads
# policy.json through render-dev-flow, which used to refuse the zero floor and
# so returned malformed-data after all the work was done.
write_defaults
jq '.rounds = {challenge:0,review:0,integration:0,integration_exempt:0,remediation:4,min_rounds:0}' \
    "${record_dir}/policy.json" >"${record_dir}/policy.json.tmp"
mv "${record_dir}/policy.json.tmp" "${record_dir}/policy.json"
run_gate
assert_gate 0 pass ready

echo "==> #2139: a zero min_rounds with an enabled confidence stage is still malformed-data at the gate"
write_defaults
jq '.rounds = {challenge:3,review:0,integration:0,integration_exempt:0,remediation:4,min_rounds:0}' \
    "${record_dir}/policy.json" >"${record_dir}/policy.json.tmp"
mv "${record_dir}/policy.json.tmp" "${record_dir}/policy.json"
run_gate
assert_gate 2 indeterminate malformed-data
assert_contains_gate_detail() { [[ "$gate_out" == *"$1"* ]] || fail "expected gate output to contain '$1': $gate_out"; }
assert_contains_gate_detail "rounds.min_rounds must be a positive integer"

# ---- the run's rendered policy disclosure (harmon-devkit#1474) --------------

# disclosure_case TEXT — a clean, passing default setup whose PR body is the
# default description followed by TEXT, exactly as given.
disclosure_body() {
    local body file
    body="$(default_body)"$'\n\n'"$1"
    for file in closing-view pr; do
        jq --arg body "$body" '.body = $body' "${fixtures}/${file}.json" >"${fixtures}/${file}.next"
        mv "${fixtures}/${file}.next" "${fixtures}/${file}.json"
    done
}
disclosure_case() {
    write_defaults
    skip_disclosure=1
    disclosure_body "$1"
}
assert_unproven() {
    assert_gate 2 indeterminate policy-disclosure-unproven
    assert_contains_gate_detail "$1"
}
# wrap_disclosure BLOCK — the bytes `publish` writes around a rendering.
wrap_disclosure() {
    printf '%s\n%s\n%s' "$disclosure_open" "$1" "$disclosure_close"
}

write_defaults
current_block="$(disclosure_block)" || fail "cannot render the default record's disclosure"
current_section="$(wrap_disclosure "$current_block")"

echo "==> #1474: a body with no rendered section is held, and told how to publish it"
disclosure_case ""
run_gate
assert_unproven "has no rendered policy-disclosure section"
assert_contains_gate_detail "publish --record $record_dir --repo example/repo --pr 493 --head $head_sha --sections policy-disclosure"

echo "==> #1474: a hand-written section is not a rendered one"
disclosure_case "## Policy disclosure"$'\n\n'"$current_block"
run_gate
assert_unproven "has no rendered policy-disclosure section"

echo "==> #1474: a rendered block with one cap edited is not the run's current one"
[ "$current_section" != "${current_section/challenge ≤100/challenge ≤99}" ] ||
    fail "the edited-cap fixture changed nothing: $current_section"
disclosure_case "${current_section/challenge ≤100/challenge ≤99}"
run_gate
assert_unproven "is not the run's current one"

echo "==> #1474: a block rendered from another policy is not the run's current one"
write_defaults
cp "${record_dir}/policy.json" "${test_tmp}/policy.saved"
jq '.rigor = {level:"deep",source:"operator"}' "${test_tmp}/policy.saved" >"${record_dir}/policy.json"
other_section="$(wrap_disclosure "$(disclosure_block)")"
disclosure_case "$other_section"
run_gate
assert_unproven "is not the run's current one"

echo "==> #1474: two sections, an unclosed one and a reversed pair are all held"
for broken in \
    "$current_section"$'\n\n'"$current_section" \
    "$disclosure_open"$'\n'"$current_block" \
    "$disclosure_close"$'\n'"$current_block"$'\n'"$disclosure_open" \
    "$current_section"$'\n\n'"prose quoting $disclosure_open"; do
    disclosure_case "$broken"
    run_gate
    assert_unproven "more than one policy-disclosure section, or a marker without its pair"
    assert_contains_gate_detail "remove every such marker and the text of each old section; then run "
done

echo "==> #1474: extra text inside the markers, on either side of the block, is held"
for padded in \
    "$disclosure_open"$'\n'"added by hand"$'\n'"$current_block"$'\n'"$disclosure_close" \
    "$disclosure_open"$'\n'"$current_block"$'\n'"added by hand"$'\n'"$disclosure_close"; do
    disclosure_case "$padded"
    run_gate
    assert_unproven "is not the run's current one"
done

echo "==> #1474: a lone carriage return inside a marker is not a line end"
disclosure_case "${current_section/policy-disclosure -->/policy-disclosure$'\r' -->}"
grep -q '\\r' "${fixtures}/pr.json" || fail "the lone-CR fixture carries no carriage return"
run_gate
assert_unproven "more than one policy-disclosure section, or a marker without its pair"

echo "==> #1474: the block is rendered before the last pull request read"
disclosure_case "$current_section"
export RENDER_LOG="$log"
run_gate
unset RENDER_LOG
assert_gate 0 pass ready
renders="$(grep -n '^RENDER ' "$log")" || fail "the gate did not ask for the block"
reads="$(grep -n '^pr view ' "$log")" || fail "the gate read no pull request"
render_line="${renders%%:*}"
first_read="${reads%%:*}"
last_read="${reads##*$'\n'}"
last_read="${last_read%%:*}"
[ "$render_line" -gt "$first_read" ] && [ "$render_line" -lt "$last_read" ] ||
    fail "rendered at log line $render_line, outside the pull request reads $first_read..$last_read"

echo "==> #1474: a failed rendering is reported from that run, not from a second one"
disclosure_case "$current_section"
printf 'what the first run said\n' >"${test_tmp}/fail-once"
export DISCLOSURE_FAIL_ONCE="${test_tmp}/fail-once" RENDER_LOG="$log"
run_gate
unset DISCLOSURE_FAIL_ONCE RENDER_LOG
assert_unproven "cannot render the run's policy disclosure: what the first run said"
[ "$(grep -c '^RENDER ' "$log")" -eq 1 ] || fail "the renderer was not asked exactly once: $(grep -c '^RENDER ' "$log")"

echo "==> #1474: a failed rendering is reported in its own place, after older conditions"
disclosure_case "$current_section"
export DISCLOSURE_FAIL="renderer broke in this case"
run_gate
assert_unproven "cannot render the run's policy disclosure: renderer broke in this case"
disclosure_case "$current_section"
jq -cn --arg head "$head_sha" \
    '{state:"OPEN",isDraft:true,headRefOid:$head,
      reviewDecision:"CHANGES_REQUESTED",mergeStateStatus:"BLOCKED",
      headRefName:"feature-branch",baseRefName:"main",baseRefOid:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}' \
    >"${fixtures}/pr-view-third.json"
run_gate
unset DISCLOSURE_FAIL
assert_gate 1 fail changes-requested

echo "==> #1474: a disclosure added to the record after publishing holds until republished"
disclosure_case "$current_section"
run_gate
assert_gate 0 pass ready
jq '.disclosures = [{kind:"operator pin",detail:"added after publishing"}]' \
    "${record_dir}/policy.json" >"${record_dir}/policy.json.tmp"
mv "${record_dir}/policy.json.tmp" "${record_dir}/policy.json"
run_gate
assert_unproven "is not the run's current one"
disclosure_body "$(wrap_disclosure "$(disclosure_block)")"
run_gate
assert_gate 0 pass ready

echo "==> #1474: a CRLF body carrying the current section passes"
disclosure_case "${current_section//$'\n'/$'\r\n'}"
grep -q '\\r' "${fixtures}/pr.json" || fail "the CRLF fixture carries no carriage return"
run_gate
assert_gate 0 pass ready

echo "==> #1474: promoted holds the same way, and its named edit clears it"
# Both a missing section and a stale one: "leave exactly one section" is the
# edit for either. disclosure_body replaces what follows the description.
for stale in "" "${current_section/challenge ≤100/challenge ≤99}"; do
    disclosure_case "$stale"
    jq '.isDraft = false' "${fixtures}/pr-view.json" >"${fixtures}/p"
    mv "${fixtures}/p" "${fixtures}/pr-view.json"
    run_promoted
    assert_unproven "publish refuses a promoted PR, so use gh pr edit to leave exactly one section"
    # Follow the message as written: its command, its two marker lines.
    remedy="$(gate_field detail)"
    remedy_command="${remedy#*then the output of }"
    remedy_command="${remedy_command%, then a *}"
    remedy_open="${remedy#*in the body: a \'}"
    remedy_open="${remedy_open%%\' line*}"
    remedy_close="${remedy##*then a \'}"
    remedy_close="${remedy_close%%\' line*}"
    # shellcheck disable=SC2086 # the named command is run word for word
    remedy_output="$($remedy_command 2>/dev/null)" || fail "the named command failed: $remedy_command"
    disclosure_body "$remedy_open"$'\n'"$remedy_output"$'\n'"$remedy_close"
    run_promoted
    assert_gate 0 pass promoted
done

echo "==> #1474: a gate host without gitleaks is told which tool is missing"
write_defaults
run_gate
assert_gate 0 pass ready
no_gitleaks_bin="${test_tmp}/no-gitleaks-bin"
mkdir -p "$no_gitleaks_bin"
for tool in bash jq grep tr dirname cat node git rm mktemp sha256sum shasum timeout; do
    tool_path="$(command -v "$tool" 2>/dev/null || true)"
    [ -z "$tool_path" ] || ln -sf "$tool_path" "${no_gitleaks_bin}/$tool"
done
ln -sf "${bin_dir}/gh" "${no_gitleaks_bin}/gh"
set +e
gate_out="$("$watchdog_bin" -k 5 "$watchdog_sec" env PATH="$no_gitleaks_bin" "$gate" check \
    --repo example/repo --pr 493 --head "$head_sha" --record "$record_dir" \
    --integrator-result "${fixtures}/integrator-result-disabled.json" \
    --integration-cap 0 --remediation-cap 4 2>&1)"
gate_rc=$?
set -e
check_watchdog "$gate_rc" no-gitleaks "$gate_out"
assert_unproven "gitleaks is not installed on this host"

echo "==> #1474: the checker fast path demands the section too"
write_checker_defaults
skip_disclosure=1
run_checker_gate
assert_unproven "has no rendered policy-disclosure section"
skip_disclosure=0
run_checker_gate
assert_gate 0 pass ready

echo "==> a GraphQL empty body and REST null body are the same no-claim description"
write_defaults
skip_disclosure=1
jq '.body = "" | .closingIssuesReferences = []' \
    "${fixtures}/closing-view.json" >"${fixtures}/closing-view.json.tmp"
mv "${fixtures}/closing-view.json.tmp" "${fixtures}/closing-view.json"
jq '.body = null' \
    "${fixtures}/pr.json" >"${fixtures}/pr.json.tmp"
mv "${fixtures}/pr.json.tmp" "${fixtures}/pr.json"
run_gate
# An empty body carries no policy disclosure, so reaching that last condition is
# what proves the two were compared as the same, unmoved description.
assert_gate 2 indeterminate policy-disclosure-unproven

echo "==> a missing REST body stays malformed instead of becoming empty"
write_defaults
jq '.body = "" | .closingIssuesReferences = []' \
    "${fixtures}/closing-view.json" >"${fixtures}/closing-view.json.tmp"
mv "${fixtures}/closing-view.json.tmp" "${fixtures}/closing-view.json"
jq 'del(.body)' \
    "${fixtures}/pr.json" >"${fixtures}/pr.json.tmp"
mv "${fixtures}/pr.json.tmp" "${fixtures}/pr.json"
run_gate
assert_gate 2 indeterminate malformed-data

echo "==> a GraphQL false body stays malformed instead of becoming empty"
write_defaults
jq '.body = false | .closingIssuesReferences = []' \
    "${fixtures}/closing-view.json" >"${fixtures}/closing-view.json.tmp"
mv "${fixtures}/closing-view.json.tmp" "${fixtures}/closing-view.json"
jq '.body = null' \
    "${fixtures}/pr.json" >"${fixtures}/pr.json.tmp"
mv "${fixtures}/pr.json.tmp" "${fixtures}/pr.json"
run_gate
assert_gate 2 indeterminate malformed-data

echo "==> a REST body of any other non-string shape stays malformed"
write_defaults
jq '.body = []' \
    "${fixtures}/pr.json" >"${fixtures}/pr.json.tmp"
mv "${fixtures}/pr.json.tmp" "${fixtures}/pr.json"
run_gate
assert_gate 2 indeterminate malformed-data

echo "==> a claimed same-repo closing keyword without linkage fails closed"
write_defaults
closing_body='Closes #380'
jq --arg body "$closing_body" '.body = $body | .closingIssuesReferences = []' \
    "${fixtures}/closing-view.json" >"${fixtures}/closing-view.json.tmp"
mv "${fixtures}/closing-view.json.tmp" "${fixtures}/closing-view.json"
jq --arg body "$closing_body" '.body = $body' \
    "${fixtures}/pr.json" >"${fixtures}/pr.json.tmp"
mv "${fixtures}/pr.json.tmp" "${fixtures}/pr.json"
run_gate
assert_gate 1 fail closing-linkage-missing

echo "==> a claimed full-URL closing keyword without linkage fails closed"
write_defaults
closing_body='Closes https://github.com/owner/repo/issues/5'
jq --arg body "$closing_body" '.body = $body | .closingIssuesReferences = []' \
    "${fixtures}/closing-view.json" >"${fixtures}/closing-view.json.tmp"
mv "${fixtures}/closing-view.json.tmp" "${fixtures}/closing-view.json"
jq --arg body "$closing_body" '.body = $body' \
    "${fixtures}/pr.json" >"${fixtures}/pr.json.tmp"
mv "${fixtures}/pr.json.tmp" "${fixtures}/pr.json"
run_gate
assert_gate 1 fail closing-linkage-missing

echo "==> a claimed full-URL closing keyword with linkage passes"
write_defaults
closing_body='Fixed https://github.com/owner/repo/issues/5'
closing_refs='[{"number":5,"repository":{"name":"repo","owner":{"login":"owner"}}}]'
jq --arg body "$closing_body" --argjson refs "$closing_refs" \
    '.body = $body | .closingIssuesReferences = $refs' \
    "${fixtures}/closing-view.json" >"${fixtures}/closing-view.json.tmp"
mv "${fixtures}/closing-view.json.tmp" "${fixtures}/closing-view.json"
jq --arg body "$closing_body" '.body = $body' \
    "${fixtures}/pr.json" >"${fixtures}/pr.json.tmp"
mv "${fixtures}/pr.json.tmp" "${fixtures}/pr.json"
run_gate
assert_gate 0 pass ready

echo "==> a non-closing Refs-only body does not require linkage"
write_defaults
refs_body='Refs #380'
jq --arg body "$refs_body" '.body = $body | .closingIssuesReferences = []' \
    "${fixtures}/closing-view.json" >"${fixtures}/closing-view.json.tmp"
mv "${fixtures}/closing-view.json.tmp" "${fixtures}/closing-view.json"
jq --arg body "$refs_body" '.body = $body' \
    "${fixtures}/pr.json" >"${fixtures}/pr.json.tmp"
mv "${fixtures}/pr.json.tmp" "${fixtures}/pr.json"
run_gate
assert_gate 0 pass ready

echo "==> a closing keyword on one line does not claim a reference on the next"
write_defaults
cross_line_body="$(printf 'Closes\n#380\n')"
jq --arg body "$cross_line_body" '.body = $body | .closingIssuesReferences = []' \
    "${fixtures}/closing-view.json" >"${fixtures}/closing-view.json.tmp"
mv "${fixtures}/closing-view.json.tmp" "${fixtures}/closing-view.json"
jq --arg body "$cross_line_body" '.body = $body' \
    "${fixtures}/pr.json" >"${fixtures}/pr.json.tmp"
mv "${fixtures}/pr.json.tmp" "${fixtures}/pr.json"
run_gate
assert_gate 0 pass ready

echo "==> a closing keyword targeting a pull request needs no issue linkage"
write_defaults
closing_body='Closes #493'
jq --arg body "$closing_body" '.body = $body | .closingIssuesReferences = []' \
    "${fixtures}/closing-view.json" >"${fixtures}/closing-view.json.tmp"
mv "${fixtures}/closing-view.json.tmp" "${fixtures}/closing-view.json"
jq --arg body "$closing_body" '.body = $body' \
    "${fixtures}/pr.json" >"${fixtures}/pr.json.tmp"
mv "${fixtures}/pr.json.tmp" "${fixtures}/pr.json"
jq -cn '{number:493,pull_request:{url:"https://api.github.test/repos/example/repo/pulls/493"}}' \
    >"${fixtures}/issue-493.json"
run_gate
assert_gate 0 pass ready
resolve_count="$(awk '$0 ~ /^api repos\/example\/repo\/issues\/493([[:space:]]|$)/ { count++ } END { print count + 0 }' "$log")"
[ "$resolve_count" -eq 1 ] ||
    fail "expected the same-repo PR target to resolve once, saw $resolve_count reads"

echo "==> a null pull_request marker is malformed, not a PR-target exemption"
write_defaults
closing_body='Closes #493'
jq --arg body "$closing_body" '.body = $body | .closingIssuesReferences = []' \
    "${fixtures}/closing-view.json" >"${fixtures}/closing-view.json.tmp"
mv "${fixtures}/closing-view.json.tmp" "${fixtures}/closing-view.json"
jq --arg body "$closing_body" '.body = $body' \
    "${fixtures}/pr.json" >"${fixtures}/pr.json.tmp"
mv "${fixtures}/pr.json.tmp" "${fixtures}/pr.json"
jq -cn '{number:493,pull_request:null}' >"${fixtures}/issue-493.json"
run_gate
assert_gate 2 indeterminate malformed-data

echo "==> a non-object pull_request marker is malformed, not a PR-target exemption"
write_defaults
closing_body='Closes #493'
jq --arg body "$closing_body" '.body = $body | .closingIssuesReferences = []' \
    "${fixtures}/closing-view.json" >"${fixtures}/closing-view.json.tmp"
mv "${fixtures}/closing-view.json.tmp" "${fixtures}/closing-view.json"
jq --arg body "$closing_body" '.body = $body' \
    "${fixtures}/pr.json" >"${fixtures}/pr.json.tmp"
mv "${fixtures}/pr.json.tmp" "${fixtures}/pr.json"
jq -cn '{number:493,pull_request:"not-an-object"}' >"${fixtures}/issue-493.json"
run_gate
assert_gate 2 indeterminate malformed-data

echo "==> a failed claimed-target resolve is indeterminate"
write_defaults
closing_body='Closes #380'
jq --arg body "$closing_body" '.body = $body | .closingIssuesReferences = []' \
    "${fixtures}/closing-view.json" >"${fixtures}/closing-view.json.tmp"
mv "${fixtures}/closing-view.json.tmp" "${fixtures}/closing-view.json"
jq --arg body "$closing_body" '.body = $body' \
    "${fixtures}/pr.json" >"${fixtures}/pr.json.tmp"
mv "${fixtures}/pr.json.tmp" "${fixtures}/pr.json"
printf '%s\n' 'repos/example/repo/issues/380' >"${fixtures}/fail-endpoint"
run_gate
assert_gate 2 indeterminate fetch-failed

echo "==> a claimed same-repo closing keyword with linkage passes"
write_defaults
closing_body='Fixed #380'
closing_refs='[{"number":380,"repository":{"name":"repo","owner":{"login":"example"}}}]'
jq --arg body "$closing_body" --argjson refs "$closing_refs" \
    '.body = $body | .closingIssuesReferences = $refs' \
    "${fixtures}/closing-view.json" >"${fixtures}/closing-view.json.tmp"
mv "${fixtures}/closing-view.json.tmp" "${fixtures}/closing-view.json"
jq --arg body "$closing_body" '.body = $body' \
    "${fixtures}/pr.json" >"${fixtures}/pr.json.tmp"
mv "${fixtures}/pr.json.tmp" "${fixtures}/pr.json"
run_gate
assert_gate 0 pass ready

echo "==> a linked leading-zero issue number is normalized numerically"
write_defaults
closing_body='Closes #0380'
closing_refs='[{"number":380,"repository":{"name":"repo","owner":{"login":"example"}}}]'
jq --arg body "$closing_body" --argjson refs "$closing_refs" \
    '.body = $body | .closingIssuesReferences = $refs' \
    "${fixtures}/closing-view.json" >"${fixtures}/closing-view.json.tmp"
mv "${fixtures}/closing-view.json.tmp" "${fixtures}/closing-view.json"
jq --arg body "$closing_body" '.body = $body' \
    "${fixtures}/pr.json" >"${fixtures}/pr.json.tmp"
mv "${fixtures}/pr.json.tmp" "${fixtures}/pr.json"
run_gate
assert_gate 0 pass ready

echo "==> linkage disappearing before the final snapshot fails closed"
write_defaults
closing_body='Fixes #380'
closing_refs='[{"number":380,"repository":{"name":"repo","owner":{"login":"example"}}}]'
jq --arg body "$closing_body" --argjson refs "$closing_refs" \
    '.body = $body | .closingIssuesReferences = $refs' \
    "${fixtures}/closing-view.json" >"${fixtures}/closing-view.json.tmp"
mv "${fixtures}/closing-view.json.tmp" "${fixtures}/closing-view.json"
jq --arg body "$closing_body" '.body = $body' \
    "${fixtures}/pr.json" >"${fixtures}/pr.json.tmp"
mv "${fixtures}/pr.json.tmp" "${fixtures}/pr.json"
jq --arg body "$closing_body" '.body = $body | .closingIssuesReferences = []' \
    "${fixtures}/closing-view.json" >"${fixtures}/second-closing-view.json"
run_gate
assert_gate 1 fail closing-linkage-missing

echo "==> a claimed cross-repo closing keyword with linkage passes"
write_defaults
closing_body='Resolved owner/repo#5'
closing_refs='[{"number":5,"repository":{"name":"repo","owner":{"login":"owner"}}}]'
jq --arg body "$closing_body" --argjson refs "$closing_refs" \
    '.body = $body | .closingIssuesReferences = $refs' \
    "${fixtures}/closing-view.json" >"${fixtures}/closing-view.json.tmp"
mv "${fixtures}/closing-view.json.tmp" "${fixtures}/closing-view.json"
jq --arg body "$closing_body" '.body = $body' \
    "${fixtures}/pr.json" >"${fixtures}/pr.json.tmp"
mv "${fixtures}/pr.json.tmp" "${fixtures}/pr.json"
run_gate
assert_gate 0 pass ready

echo "==> a closing-linkage fetch failure is indeterminate"
write_defaults
closing_body='Closes #380'
jq --arg body "$closing_body" '.body = $body' \
    "${fixtures}/pr.json" >"${fixtures}/pr.json.tmp"
mv "${fixtures}/pr.json.tmp" "${fixtures}/pr.json"
: >"${fixtures}/fail-closing-references"
run_gate
assert_gate 2 indeterminate fetch-failed

# harmon-devkit#2432: a deferred note the run record lacks lives only in the PR
# body's "## Unrecorded deferred findings" section, so the gate reads it there.
# unrecorded_case LABEL RC STATUS CONDITION SECTION — append SECTION to the
# default body on both body surfaces and require the gate's verdict.
unrecorded_case() {
    local body
    echo "==> unrecorded deferred findings: $1"
    write_defaults
    body="$(default_body)$(printf '\n\n%b' "$5")"
    jq --arg body "$body" '.body = $body' \
        "${fixtures}/closing-view.json" >"${fixtures}/closing-view.json.tmp"
    mv "${fixtures}/closing-view.json.tmp" "${fixtures}/closing-view.json"
    jq --arg body "$body" '.body = $body' \
        "${fixtures}/pr.json" >"${fixtures}/pr.json.tmp"
    mv "${fixtures}/pr.json.tmp" "${fixtures}/pr.json"
    run_gate
    assert_gate "$2" "$3" "$4"
}
unrecorded_case "an unchecked entry fails" 1 fail deferred-unsettled \
    '## Unrecorded deferred findings\n\n- [ ] scripts/x.sh:3 — a note the record lacks'
unrecorded_case "an unchecked starred entry fails" 1 fail deferred-unsettled \
    '## Unrecorded deferred findings\n\n* [ ] scripts/x.sh:3 — a note the record lacks'
unrecorded_case "an unchecked ordered entry with CRLF line ends fails" 1 fail deferred-unsettled \
    '## Unrecorded deferred findings\r\n\r\n1. [ ] scripts/x.sh:3 — a note the record lacks\r\n'
unrecorded_case "an unchecked entry under a level-3 subheading fails" 1 fail deferred-unsettled \
    '## Unrecorded deferred findings\n\n### From review\n\n- [ ] scripts/x.sh:3 — a note the record lacks'
unrecorded_case "a ticked entry passes" 0 pass ready \
    '## Unrecorded deferred findings\n\n- [x] scripts/x.sh:3 — a note the record lacks — declined: not reachable'
unrecorded_case "a fenced example heading opens no section" 0 pass ready \
    '```markdown\n## Unrecorded deferred findings\n```\n\n- [ ] an unrelated task'
unrecorded_case "a fenced heading-like line does not end the section" 1 fail deferred-unsettled \
    '## Unrecorded deferred findings\n\n~~~sh\n# a comment\n## not a heading\n~~~\n\n- [ ] scripts/x.sh:3 — after the fence'
unrecorded_case "an unchecked item in a later section passes" 0 pass ready \
    '## Unrecorded deferred findings\n\n- [x] scripts/x.sh:3 — settled — filed as #12\n\n## Follow-ups\n\n- [ ] an unrelated task'
grep -Fq 'unrecorded deferred finding(s) in the PR body not yet settled, e.g.: - [ ]' <<<"$(
    unrecorded_case "the detail names the entry" 1 fail deferred-unsettled \
        '## Unrecorded deferred findings\n\n- [ ] scripts/x.sh:3 — named'
    printf '%s' "$gate_out"
)" || fail "deferred-unsettled did not name the unrecorded entry"

# ---- SKILL.md base-reconciliation contract (harmon-devkit#873, #836) -------
# Prose, not behaviour — but the prose is the whole fix for #873, and a
# directional distinction that quietly disappears from a document fails
# silently and forever. An implementer who reads "never merge to main" and
# concludes it forbids merging main INTO the branch waits for a reconciliation
# that will never come (observed on evanharmon1/harmon-init#1203).
echo "==> SKILL.md keeps the base-reconciliation contract"
skill_md="${repo_root}/ai/skills/universal/integrate/SKILL.md"
[ -f "$skill_md" ] || fail "integrate SKILL.md not found at $skill_md"
# Match against a WHITESPACE-NORMALIZED copy: the assertions are about prose
# that markdown wraps, and one keyed to today's line breaks would fail the next
# time someone re-wraps a paragraph — which invites "fixing" it by loosening
# the pattern until it no longer asserts anything.
skill_flat="$(tr '\n' ' ' <"$skill_md" | tr -s ' ')"
assert_skill() {
    case "$skill_flat" in
    *"$2"*) ;;
    *) fail "SKILL.md lost: $1" ;;
    esac
}
assert_skill "the permitted base-into-feature direction" \
    "base branch **into** the feature branch is permitted"
assert_skill "the prohibited feature-into-base direction" \
    "feature branch **into** the base is the operation that needs per-merge human approval"
assert_skill "the no-rebase rule for pushed history" \
    "never rebased or force-pushed"
assert_skill "behind-ness deferred to the gate, not acted on mid-stage" \
    "not a mid-stage blocker"
assert_skill "the base bound to the PR's own baseRefName in the target repo" \
    "own \`baseRefName\` in the **target** repository"
assert_skill "the local-merge fallback being an ordinary remediation round" \
    "Fallback — a local merge, as an ordinary remediation round."
assert_skill "the server-side catch-up as the standard path" \
    "Standard path — GitHub update-branch, on the server."
assert_skill "a server-side catch-up spending no remediation round" \
    "A server-side catch-up spends no remediation round."
assert_skill "the catch-up's carry or cycle owed only under cloud review and a positive cap" \
    "Where Codex cloud review is on **and** the resolved \`integration\` cap is positive"
assert_skill "the fast-forward to the recorded OID, not the configured upstream" \
    "never the configured upstream"
assert_skill "the fork without maintainer edits stopping rather than falling back" \
    "stop and ask for maintainer edits"
assert_skill "thread fingerprint prose permits agent-last settlement" \
    "Thread \`isResolved\` remains hashed. Settlement follows §2: an agent reply, then resolution or the agent speaking last."
assert_skill "ready-claim prose permits an unresolved thread when the agent spoke last" \
    "A rejection reply with no later reviewer activity settles an unresolved thread."
assert_skill "a promoted PR caught up only on the maintainer's request" \
    "A promoted PR is caught up on the maintainer's request or as authorized"
assert_skill "the exhausted-remediation blocked stop" \
    "no remediation budget left, a fallback reconciliation is the **blocked stop**"
assert_skill "the last cycle reserved for the reconciled head" \
    "last permitted cycle is therefore reserved for the reconciled head"
assert_skill "the executable preflight for the reserved cycle" \
    "readiness-gate.sh behind --repo <repo> --pr <n>"
assert_skill "promotion staying a one-way door when the base moves after it" \
    "Undoing a promotion because the base moved afterwards is **not** the remedy"
assert_skill "indeterminate never licensing an undo" \
    "every \`promoted\` exit 2, whatever its condition"
assert_skill "the stay-draft rule scoped to this session's own promotion" \
    "governs **this session's own promotion decision**"
assert_skill "an unestablished promotion being escalated, not accepted" \
    "escalated loudly, not silently accepted"
assert_skill "post-promotion drift being reported, not undone" \
    "State that changed *after* a correct promotion"
assert_skill "behind-base counted as drift, not an undo trigger" \
    "\`behind-base\`, \`base-retargeted\`, \`head-moved\`"
assert_skill "the undo branch being limited to established injustice" \
    "the gate positively established that the promotion sits on"
assert_skill "the rule being about kinds, not a list of conditions" \
    "a rule about kinds rather than a list of conditions"
assert_skill "the last remediation push reserved like the last cycle" \
    "last remediation push is reserved the same way the last cycle is"
assert_skill "the cap-0 integration carve-out" \
    "integration cap is 0 no cloud cycle is owed"
assert_skill "the overriding never-ready-when-behind invariant" \
    "gate can establish is behind is never reported ready"
assert_skill "the Base reconciliation section heading" \
    "### Base reconciliation"

echo "==> a head behind its base fails behind-base even when the cache says CLEAN"
# The omator#758 shape (harmon-devkit#836): GitHub returned CLEAN/MERGEABLE for
# a head 16 commits behind main. mergeStateStatus is a lazily recomputed cache;
# behind_by is the commit graph. If this ever passes, the gate is reporting
# ready for a PR the maintainer will have to "Update branch" — which moves the
# head and invalidates the Codex result the gate just relied on.
write_defaults
jq -cn --arg head "$head_sha" \
    '{state:"OPEN",isDraft:true,headRefOid:$head,
      reviewDecision:"REVIEW_REQUIRED",mergeStateStatus:"CLEAN",
      headRefName:"feature-branch",baseRefName:"main",baseRefOid:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}' \
    >"${fixtures}/pr-view.json"
jq -cn '{behind_by:16,ahead_by:3,status:"diverged",base_commit:{sha:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}}' >"${fixtures}/compare.json"
run_gate
assert_gate 1 fail behind-base
assert_behind_remedy "$(gate_field detail)"

echo "==> a head level with its base passes with the same CLEAN cache"
# The negative control for the case above: same mergeStateStatus, behind_by 0.
write_defaults
jq -cn --arg head "$head_sha" \
    '{state:"OPEN",isDraft:true,headRefOid:$head,
      reviewDecision:"REVIEW_REQUIRED",mergeStateStatus:"CLEAN",
      headRefName:"feature-branch",baseRefName:"main",baseRefOid:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}' \
    >"${fixtures}/pr-view.json"
jq -cn '{behind_by:0,ahead_by:3,status:"ahead",base_commit:{sha:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}}' >"${fixtures}/compare.json"
run_gate
assert_gate 0 pass ready

echo "==> a base that advances DURING the gate fails on the final re-read"
# The race the single up-front comparison cannot see: level when checked, behind
# by the verdict. Gate evaluation is long, and the pre-verdict re-read used to
# consult only mergeStateStatus — the cache this condition exists to distrust —
# so a lagging cache let the gate pass for a head that had fallen behind.
write_defaults
jq -cn '{behind_by:2,ahead_by:3,status:"diverged",base_commit:{sha:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}}' >"${fixtures}/second-compare.json"
run_gate
assert_gate 1 fail behind-base

echo "==> a retarget DURING the gate stops the run rather than re-measuring"
# Every condition already evaluated used the OLD base, so re-deriving against
# the new one mid-verdict would mix two baselines in one verdict.
write_defaults
jq -cn --arg head "$head_sha" \
    '{state:"OPEN",isDraft:true,headRefOid:$head,
      reviewDecision:"REVIEW_REQUIRED",mergeStateStatus:"BLOCKED",
      baseRefName:"release/2.0",baseRefOid:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}' \
    >"${fixtures}/pr-view-second.json"
run_gate
assert_gate 1 fail base-retargeted
grep -Fq 'release/2.0' <<<"$gate_out" ||
    fail "retarget case did not name the new base ref: $gate_out"

echo "==> promoted re-check fails a head behind its base"
write_defaults
jq '.isDraft = false' "${fixtures}/pr-view.json" >"${fixtures}/p"
mv "${fixtures}/p" "${fixtures}/pr-view.json"
jq -cn '{behind_by:1,ahead_by:1,status:"diverged",base_commit:{sha:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}}' >"${fixtures}/compare.json"
run_gate_promoted() {
    add_disclosure
    set +e
    gate_out="$("$watchdog_bin" -k 5 "$watchdog_sec" "$gate" promoted \
        --repo example/repo --pr 493 --head "$head_sha" \
        --record "$record_dir" \
        --integrator-result "${fixtures}/integrator-result-disabled.json" \
        --integration-cap 0 --remediation-cap 4 "$@" 2>&1)"
    gate_rc=$?
    set -e
}
run_gate_promoted
assert_gate 1 fail behind-base
# A cache saying BLOCKED cannot hide the graph's behind_by=1.
grep -Fq '1 commit(s) behind' <<<"$gate_out" || fail "behind distance missing: $gate_out"

echo "==> #1952 AC3: merge-ready on a behind PR fails merge-ready-behind (check and promoted)"
write_defaults
jq '.labels = [{"name":"merge-ready"}]' "${fixtures}/pr-view.json" >"${fixtures}/p"
mv "${fixtures}/p" "${fixtures}/pr-view.json"
jq -cn '{behind_by:2,ahead_by:1,status:"diverged",base_commit:{sha:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}}' >"${fixtures}/compare.json"
run_gate
assert_gate 1 fail merge-ready-behind
assert_behind_remedy "$(gate_field detail)"

jq '.isDraft = false' "${fixtures}/pr-view.json" >"${fixtures}/p"
mv "${fixtures}/p" "${fixtures}/pr-view.json"
jq -cn '{behind_by:1,ahead_by:1,status:"diverged",base_commit:{sha:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}}' >"${fixtures}/compare.json"
run_gate_promoted
assert_gate 1 fail merge-ready-behind
assert_behind_remedy "$(gate_field detail)"

# Positive control: merge-ready with behind_by == 0 passes promoted mode.
jq -cn '{behind_by:0,ahead_by:1,status:"ahead",base_commit:{sha:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}}' >"${fixtures}/compare.json"
run_gate_promoted
assert_gate 0 pass promoted

# ...and the TRUE lag shape: cache says BEHIND while the graph says 0. Only
# then is `merge-state-stale` an honest claim, and it is indeterminate in both
# modes — safe because SKILL.md §2 never undoes on an exit 2. (Where the graph
# also says behind, the two signals agree, re-polling can never resolve it,
# and promoted must reach `behind-base` instead — covered separately.)
jq -cn --arg head "$head_sha" \
    '{state:"OPEN",isDraft:false,headRefOid:$head,
      reviewDecision:"REVIEW_REQUIRED",mergeStateStatus:"BEHIND",
      headRefName:"feature-branch",baseRefName:"main",baseRefOid:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}' \
    >"${fixtures}/pr-view.json"
jq -cn '{behind_by:0,ahead_by:1,status:"ahead",base_commit:{sha:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}}' \
    >"${fixtures}/compare.json"
run_gate_promoted
[ "$gate_rc" -eq 2 ] ||
    fail "a true cache lag in promoted should be indeterminate (rc $gate_rc): $gate_out"
grep -Fq 'merge-state-stale' <<<"$gate_out" ||
    fail "cached-BEHIND promoted did not name the cache lag: $gate_out"

echo "==> a head that moves DURING the final compare fails as head-moved"
# The compare is a network call after the pre-verdict scalar read, so without
# re-binding afterwards the verdict would rest on an identity nothing checked.
# Only the THIRD read moves. Seeding the counter instead made the FIRST read
# return the moved SHA, so the gate exited early on `head-mismatch` and the
# case passed with the new guard deleted — a vacuous assertion (review r3).
write_defaults
jq -cn --arg head "$moved_sha" \
    '{state:"OPEN",isDraft:true,headRefOid:$head,
      reviewDecision:"REVIEW_REQUIRED",mergeStateStatus:"BLOCKED",
      headRefName:"feature-branch",baseRefName:"main",baseRefOid:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}' \
    >"${fixtures}/pr-view-third.json"
run_gate
assert_gate 1 fail head-moved

echo "==> a promotion DURING the final compare fails, not just a head move"
# The post-compare read reapplies every scalar gate, not only identity:
# checking head/base alone would let a close, a promotion, a CHANGES_REQUESTED
# review or a DIRTY merge state land during the comparison and still say ready.
write_defaults
jq -cn --arg head "$head_sha" \
    '{state:"OPEN",isDraft:false,headRefOid:$head,
      reviewDecision:"REVIEW_REQUIRED",mergeStateStatus:"BLOCKED",
      headRefName:"feature-branch",baseRefName:"main",baseRefOid:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}' \
    >"${fixtures}/pr-view-third.json"
run_gate
assert_gate 1 fail pr-not-draft

echo "==> a CHANGES_REQUESTED review DURING the final compare fails"
write_defaults
jq -cn --arg head "$head_sha" \
    '{state:"OPEN",isDraft:true,headRefOid:$head,
      reviewDecision:"CHANGES_REQUESTED",mergeStateStatus:"BLOCKED",
      headRefName:"feature-branch",baseRefName:"main",baseRefOid:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}' \
    >"${fixtures}/pr-view-third.json"
run_gate
assert_gate 1 fail changes-requested

echo "==> promoted re-establishes drift that appears DURING the run"
# Level at the start, behind by the verdict: promoted must still say behind-base
# rather than emitting a plain clean verdict the caller reports as ready.
write_defaults
jq -cn --arg head "$head_sha" \
    '{state:"OPEN",isDraft:false,headRefOid:$head,
      reviewDecision:"REVIEW_REQUIRED",mergeStateStatus:"BLOCKED",
      headRefName:"feature-branch",baseRefName:"main",baseRefOid:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}' \
    >"${fixtures}/pr-view.json"
jq -cn '{behind_by:0,ahead_by:1,status:"ahead",base_commit:{sha:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}}' >"${fixtures}/compare.json"
jq -cn '{behind_by:5,ahead_by:1,status:"diverged",base_commit:{sha:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}}' >"${fixtures}/second-compare.json"
run_gate_promoted
assert_gate 1 fail behind-base

echo "==> UNKNOWN arriving DURING the final compare is indeterminate, not ready"
# Writing only the DIRTY arm on the final read let the other two prohibited
# merge states fall straight through to `ready` (review round 4).
write_defaults
jq -cn --arg head "$head_sha" \
    '{state:"OPEN",isDraft:true,headRefOid:$head,
      reviewDecision:"REVIEW_REQUIRED",mergeStateStatus:"UNKNOWN",
      headRefName:"feature-branch",baseRefName:"main",baseRefOid:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}' \
    >"${fixtures}/pr-view-third.json"
run_gate
assert_gate 2 indeterminate merge-state-unknown

echo "==> a cache turning BEHIND DURING the final compare is indeterminate"
write_defaults
jq -cn --arg head "$head_sha" \
    '{state:"OPEN",isDraft:true,headRefOid:$head,
      reviewDecision:"REVIEW_REQUIRED",mergeStateStatus:"BEHIND",
      headRefName:"feature-branch",baseRefName:"main",baseRefOid:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}' \
    >"${fixtures}/pr-view-third.json"
run_gate
assert_gate 2 indeterminate merge-state-stale

echo "==> promoted drift that RESOLVES before the verdict is not reported"
# behind at the first comparison, level at the recheck: only ever SETTING
# promoted_behind left the stale count standing and reported drift that was gone.
write_defaults
jq -cn --arg head "$head_sha" \
    '{state:"OPEN",isDraft:false,headRefOid:$head,
      reviewDecision:"REVIEW_REQUIRED",mergeStateStatus:"BLOCKED",
      headRefName:"feature-branch",baseRefName:"main",baseRefOid:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}' \
    >"${fixtures}/pr-view.json"
jq -cn '{behind_by:6,ahead_by:1,status:"diverged",base_commit:{sha:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}}' >"${fixtures}/compare.json"
jq -cn '{behind_by:0,ahead_by:1,status:"ahead",base_commit:{sha:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}}' >"${fixtures}/second-compare.json"
run_gate_promoted
assert_gate 1 fail behind-base

echo "==> a retarget during PROMOTED stops it too, and names the new base"
# Evidence gathered against the old base says nothing about a new one.
# Safe to fail now: §2 classifies base-retargeted as drift, reported not undone.
write_defaults
jq -cn --arg head "$head_sha" \
    '{state:"OPEN",isDraft:false,headRefOid:$head,
      reviewDecision:"REVIEW_REQUIRED",mergeStateStatus:"BLOCKED",
      headRefName:"feature-branch",baseRefName:"main",baseRefOid:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}' \
    >"${fixtures}/pr-view.json"
jq -cn --arg head "$head_sha" \
    '{state:"OPEN",isDraft:false,headRefOid:$head,
      reviewDecision:"REVIEW_REQUIRED",mergeStateStatus:"BLOCKED",
      headRefName:"feature-branch",baseRefName:"release/2.0",baseRefOid:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}' \
    >"${fixtures}/pr-view-second.json"
run_gate_promoted
[ "$gate_rc" -eq 1 ] || fail "promoted accepted a retarget (rc $gate_rc): $gate_out"
grep -Fq 'base-retargeted' <<<"$gate_out" || fail "promoted retarget not named: $gate_out"

echo "==> the base branch ADVANCING after the compare invalidates the count"
# Name and head unchanged, tip moved: comparing names alone reported `level`
# off a stale count (review round 5).
write_defaults
jq -cn '{object:{sha:"cafecafecafecafecafecafecafecafecafecafe"}}' \
    >"${fixtures}/third-live-base.json"
run_gate
assert_gate 1 fail behind-base

echo "==> the base-tip race is reachable in PROMOTED too, and is classed as drift"
# check mode already covers this; promoted reaches the same `behind-base` via the
# final identity read, and §2 must class it as drift or the undo branch claims
# a valid human handoff (Codex, current head).
write_defaults
jq -cn --arg head "$head_sha" \
    '{state:"OPEN",isDraft:false,headRefOid:$head,
      reviewDecision:"REVIEW_REQUIRED",mergeStateStatus:"BLOCKED",
      headRefName:"feature-branch",baseRefName:"main",baseRefOid:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}' \
    >"${fixtures}/pr-view.json"
jq -cn '{object:{sha:"cafecafecafecafecafecafecafecafecafecafe"}}' \
    >"${fixtures}/third-live-base.json"
run_gate_promoted
[ "$gate_rc" -eq 1 ] || fail "promoted base-tip race exited $gate_rc: $gate_out"
grep -Fq 'behind-base' <<<"$gate_out" ||
    fail "promoted base-tip race did not emit behind-base: $gate_out"

echo "==> a genuinely behind promoted reaches behind-base, not a permanent stale"
# Both signals agree here, so `merge-state-stale` would be a false lag claim
# AND a permanent indeterminate — re-polling cannot resolve real drift, and it
# would block the drift verdict promoted mode exists to produce (Codex, cycle 2).
write_defaults
jq -cn --arg head "$head_sha" \
    '{state:"OPEN",isDraft:false,headRefOid:$head,
      reviewDecision:"REVIEW_REQUIRED",mergeStateStatus:"BEHIND",
      headRefName:"feature-branch",baseRefName:"main",baseRefOid:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}' \
    >"${fixtures}/pr-view.json"
jq -cn '{behind_by:7,ahead_by:1,status:"diverged",base_commit:{sha:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}}' \
    >"${fixtures}/compare.json"
run_gate_promoted
assert_gate 1 fail behind-base

echo "==> no network read follows the final checks evaluation"
# The gate promises its final scalar read is the last network call. A compare
# placed after the content fingerprint and second evaluate_checks broke that:
# a check turning red during it went unseen (Codex, cycle 2).
gate_src="${repo_root}/ai/skills/universal/integrate/assets/readiness-gate.sh"
last_checks="$(grep -n '^evaluate_checks$' "$gate_src" | tail -1 | cut -d: -f1)"
last_compare="$(grep -n 'establish_behind "\$recheck"' "$gate_src" | tail -1 | cut -d: -f1)"
[ -n "$last_checks" ] && [ -n "$last_compare" ] ||
    fail "could not locate the final checks evaluation or the base comparison"
[ "$last_compare" -lt "$last_checks" ] ||
    fail "the base comparison (line $last_compare) runs AFTER the final evaluate_checks (line $last_checks) — a network call behind the last snapshots"

echo "==> the behind preflight refuses a head that moved while comparing"
# The preflight makes exactly two PR reads: the first captures the identity,
# the second re-binds it after comparing. Only the second moves here.
write_defaults
jq -cn --arg head "$moved_sha" \
    '{state:"OPEN",isDraft:true,headRefOid:$head,
      reviewDecision:"REVIEW_REQUIRED",mergeStateStatus:"BLOCKED",
      headRefName:"feature-branch",baseRefName:"main",baseRefOid:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}' \
    >"${fixtures}/pr-view-second.json"
set +e
preflight_out="$("$watchdog_bin" -k 5 "$watchdog_sec" "$gate" behind \
    --repo example/repo --pr 493 2>&1)"
preflight_rc=$?
set -e
[ "$preflight_rc" -eq 2 ] ||
    fail "behind preflight certified a moved head (rc $preflight_rc): $preflight_out"
grep -Fq 'behind-base-unknown' <<<"$preflight_out" ||
    fail "behind preflight did not name the identity drift: $preflight_out"

echo "==> the gate emits no stray output before its own argument parsing"
# A header-comment edit once dropped its leading `#`, leaving an executable
# line at top level. `set -euo pipefail` is BELOW the header, so it failed with
# 127, execution continued, and every test still passed while stderr carried
# "command not found" on every single run. Assert the shape, not that one line.
stray_out="$("$gate" 2>&1 || true)"
case "$stray_out" in
*"command not found"* | *"No such file or directory"*)
    fail "the gate emits stray shell output before parsing arguments: $stray_out"
    ;;
esac
grep -q '^Usage:' <<<"$stray_out" ||
    fail "a bare invocation did not print usage first: $stray_out"

echo "==> the behind preflight reports level, behind, and indeterminate"
# The reserved-cycle rule sends integrators here instead of re-deriving the
# comparison, so it must carry the same fail-closed behaviour as the gate.
write_defaults
jq -cn '{behind_by:0,ahead_by:2,status:"ahead",base_commit:{sha:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}}' >"${fixtures}/compare.json"
set +e
preflight_out="$("$watchdog_bin" -k 5 "$watchdog_sec" "$gate" behind \
    --repo example/repo --pr 493 2>&1)"
preflight_rc=$?
set -e
[ "$preflight_rc" -eq 0 ] || fail "behind preflight on a level head exited $preflight_rc: $preflight_out"
grep -Fq '"status":"level"' <<<"$preflight_out" ||
    fail "behind preflight did not report level: $preflight_out"

jq -cn '{behind_by:4,ahead_by:2,status:"diverged",base_commit:{sha:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}}' >"${fixtures}/compare.json"
set +e
preflight_out="$("$watchdog_bin" -k 5 "$watchdog_sec" "$gate" behind \
    --repo example/repo --pr 493 2>&1)"
preflight_rc=$?
set -e
[ "$preflight_rc" -eq 1 ] || fail "behind preflight on a behind head exited $preflight_rc: $preflight_out"
grep -Fq 'behind-base' <<<"$preflight_out" ||
    fail "behind preflight did not name behind-base: $preflight_out"
assert_behind_remedy "$preflight_out"

# Indeterminate must NOT read as level: spending the reserved cycle on an
# unverified head is the failure this preflight exists to prevent.
write_defaults
printf '%s\n' 'compare' >"${fixtures}/fail-endpoint"
set +e
preflight_out="$("$watchdog_bin" -k 5 "$watchdog_sec" "$gate" behind \
    --repo example/repo --pr 493 2>&1)"
preflight_rc=$?
set -e
[ "$preflight_rc" -eq 2 ] || fail "behind preflight on an unreadable compare exited $preflight_rc: $preflight_out"
grep -Fq 'behind-base-unknown' <<<"$preflight_out" ||
    fail "behind preflight did not report behind-base-unknown: $preflight_out"
write_defaults

# harmon-devkit#1611: cached PR baseRefOid may remain old while the live
# branch and PR identity are stable. It must not manufacture a concurrency race.
run_base_preflight() {
    set +e
    preflight_out="$("$watchdog_bin" -k 5 "$watchdog_sec" "$gate" behind \
        --repo example/repo --pr 493 2>&1)"
    preflight_rc=$?
    set -e
    check_watchdog "$preflight_rc" run_base_preflight "$preflight_out"
}

echo "==> cached PR base SHA does not override a stable live branch"
for distance in 0 4; do
    write_defaults
    jq '.baseRefOid = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"' \
        "${fixtures}/pr-view.json" >"${fixtures}/pr-view.next"
    mv "${fixtures}/pr-view.next" "${fixtures}/pr-view.json"
    jq --argjson distance "$distance" '.behind_by = $distance' \
        "${fixtures}/compare.json" >"${fixtures}/compare.next"
    mv "${fixtures}/compare.next" "${fixtures}/compare.json"
    run_base_preflight
    if [ "$distance" -eq 0 ]; then
        [ "$preflight_rc" -eq 0 ] || fail "old cached base blocked level preflight: $preflight_out"
        grep -Fq '"behind_by":0' <<<"$preflight_out" || fail "level preflight lost count: $preflight_out"
        # The final gate had the same stale-cache comparison as preflight.
        run_gate
        assert_gate 0 pass ready
    else
        [ "$preflight_rc" -eq 1 ] || fail "old cached base blocked determinate behind: $preflight_out"
        grep -Fq '4 commit(s) behind' <<<"$preflight_out" || fail "behind count lost: $preflight_out"
    fi
done

echo "==> live base movement, retargets and unreadable tips remain indeterminate"
for race in live-base compare-base retarget unreadable-base malformed-base; do
    write_defaults
    case "$race" in
    live-base)
        jq -cn '{object:{sha:"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}' \
            >"${fixtures}/second-live-base.json"
        ;;
    compare-base)
        jq '.base_commit.sha = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"' \
            "${fixtures}/compare.json" >"${fixtures}/compare.next"
        mv "${fixtures}/compare.next" "${fixtures}/compare.json"
        ;;
    retarget)
        jq '.baseRefName = "release/2.0"' "${fixtures}/pr-view.json" \
            >"${fixtures}/pr-view-second.json"
        ;;
    unreadable-base) printf '%s\n' 'git/ref/heads' >"${fixtures}/fail-endpoint" ;;
    malformed-base) jq -cn '{object:{sha:"not-a-sha"}}' >"${fixtures}/live-base.json" ;;
    esac
    run_base_preflight
    [ "$preflight_rc" -eq 2 ] || fail "$race preflight accepted an unbound comparison: $preflight_out"
    grep -Fq 'behind-base-unknown' <<<"$preflight_out" || fail "$race lost indeterminate token: $preflight_out"
done

echo "==> malformed behind counts cannot produce a determinate verdict"
for count in -1 0.5 null; do
    write_defaults
    jq --argjson count "$count" '.behind_by = $count' \
        "${fixtures}/compare.json" >"${fixtures}/compare.next"
    mv "${fixtures}/compare.next" "${fixtures}/compare.json"
    run_base_preflight
    [ "$preflight_rc" -eq 2 ] || fail "malformed count $count accepted: $preflight_out"
done

echo "==> a URL-significant base ref is encoded, and a slash is left literal"
# `release#1` interpolated raw would truncate the endpoint at the fragment and
# silently compare against `release` — the wrong branch, answered confidently.
# `/` must survive, because GitHub expects it literally inside a ref.
write_defaults
jq -cn --arg head "$head_sha" \
    '{state:"OPEN",isDraft:true,headRefOid:$head,
      reviewDecision:"REVIEW_REQUIRED",mergeStateStatus:"BLOCKED",
      headRefName:"feature-branch",baseRefName:"release#1/rc",baseRefOid:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}' \
    >"${fixtures}/pr-view.json"
jq -cn '{behind_by:0,ahead_by:1,status:"ahead",base_commit:{sha:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}}' >"${fixtures}/compare.json"
run_gate
assert_gate 0 pass ready
grep -Fq 'compare/release%231/rc...' "$log" ||
    fail "compare endpoint did not encode the base ref: $(grep -F compare/ "$log" | head -1)"

grep -Fq 'git/ref/heads/release%231/rc' "$log" ||
    fail "live base endpoint did not encode the base ref"

echo "==> a cache-only BEHIND (graph says 0) is indeterminate, not a merge to do"
# Merging a base the head is already level with creates no commit, so there is
# nothing to push or re-review and the blocker would reproduce forever.
write_defaults
jq -cn --arg head "$head_sha" \
    '{state:"OPEN",isDraft:true,headRefOid:$head,
      reviewDecision:"REVIEW_REQUIRED",mergeStateStatus:"BEHIND",
      headRefName:"feature-branch",baseRefName:"main",baseRefOid:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}' \
    >"${fixtures}/pr-view.json"
run_gate
assert_gate 2 indeterminate merge-state-stale

echo "==> an unreadable compare is indeterminate, never a pass"
write_defaults
printf '%s\n' 'compare' >"${fixtures}/fail-endpoint"
run_gate
assert_gate 2 indeterminate behind-base-unknown

echo "==> a compare payload without a numeric behind_by is indeterminate"
write_defaults
jq -cn '{status:"ahead"}' >"${fixtures}/compare.json"
run_gate
assert_gate 2 indeterminate behind-base-unknown

echo "==> a closed PR fails as pr-not-open"
write_defaults
jq -cn --arg head "$head_sha" \
    '{state:"MERGED",isDraft:false,headRefOid:$head,
      reviewDecision:"",mergeStateStatus:"UNKNOWN",
      headRefName:"feature-branch",baseRefName:"main",baseRefOid:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}' >"${fixtures}/pr-view.json"
run_gate
assert_gate 1 fail pr-not-open

echo "==> a non-draft PR fails as pr-not-draft"
write_defaults
jq -cn --arg head "$head_sha" \
    '{state:"OPEN",isDraft:false,headRefOid:$head,
      reviewDecision:"REVIEW_REQUIRED",mergeStateStatus:"BLOCKED",
      headRefName:"feature-branch",baseRefName:"main",baseRefOid:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}' \
    >"${fixtures}/pr-view.json"
run_gate
assert_gate 1 fail pr-not-draft

echo "==> a head other than the adjudicated one fails as head-mismatch"
write_defaults
jq -cn --arg head "$moved_sha" \
    '{state:"OPEN",isDraft:true,headRefOid:$head,
      reviewDecision:"REVIEW_REQUIRED",mergeStateStatus:"BLOCKED",
      headRefName:"feature-branch",baseRefName:"main",baseRefOid:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}' \
    >"${fixtures}/pr-view.json"
run_gate
assert_gate 1 fail head-mismatch

# #1195 / integration-r3-codex-cloud-1: permission fallback runs no review.
# Prove the documented no-cycle blocked/pending envelope validates for green,
# failing and unavailable Actions evidence; never attach a prior clean cycle.
echo "==> permission fallback returns schema-valid blocked pending without a cycle"
for fallback_bucket in pass fail unavailable; do
    write_defaults
    fallback_base="$(write_integrator_result "fallback-${fallback_bucket}-base" null)"
    fallback_result="${fixtures}/integrator-result-fallback-${fallback_bucket}.json"
    jq --arg bucket "$fallback_bucket" '
        .status = "blocked" | .payload.verdict = "pending" |
        .payload.codex_cycle = null | .payload.finder_cycles = [] |
        del(.payload.applied_dispositions) |
        .payload.checks = (if $bucket == "unavailable" then [] else
            [{name:"build",bucket:$bucket,run_id:"1195",required:false}] end) |
        .payload.findings = (if $bucket == "fail" then
            [{id:"integration-r1-human-1",body:"Actions run failed",source_id:"1195"}]
            else [] end)' "$fallback_base" >"$fallback_result"
    node "$validator" envelope "$fallback_result" >/dev/null ||
        fail "permission fallback ${fallback_bucket}: no-cycle result failed validation"
done

echo "==> permission denials and other read failures stay indeterminate despite green Actions runs"
# The gate deliberately reads page-safe REST check-runs, not the GraphQL
# rollup. Exercise token-independent denial wording and a non-permission
# failure at that read boundary: none can certify green Actions as readiness.
for diagnostic in \
    'GraphQL: Resource not accessible by integration (node.statusCheckRollup)' \
    'GraphQL: Resource not accessible by personal access token (node.statusCheckRollup)' \
    'HTTP 403' \
    'HTTP 502: Bad Gateway'; do
    write_defaults
    jq -cn --arg head "$head_sha" '[{total_count:1,workflow_runs:[
        {id:1,head_sha:$head,status:"completed",conclusion:"success",
         workflow_id:1,event:"pull_request",check_suite_id:1,
         head_branch:"feature-branch",pull_requests:[{number:493}]}]}]' \
        >"${fixtures}/workflow-runs.pages.json"
    printf 'check-runs' >"${fixtures}/fail-endpoint"
    printf '%s\n' "$diagnostic" >"${fixtures}/fail-diagnostic"
    run_gate
    assert_gate 2 indeterminate fetch-failed
    grep -Fq 'cannot fetch check runs for the head' <<<"$gate_out" ||
        fail "read failure lost the decisive check evidence gap: $gate_out"
done

echo "==> a failing check run fails as checks-failing and names the check"
write_defaults
jq -cn '[{total_count:2,check_runs:[
    {name:"build",status:"completed",conclusion:"success"},
    {name:"lint",status:"completed",conclusion:"failure"}]}]' \
    >"${fixtures}/check-runs.pages.json"
run_gate
assert_gate 1 fail checks-failing
grep -Fq 'lint' <<<"$gate_out" ||
    fail "checks-failing did not name the failing check: $gate_out"

echo "==> a pending (unconcluded) check run fails as checks-pending"
write_defaults
jq -cn '[{total_count:2,check_runs:[
    {name:"build",status:"completed",conclusion:"success"},
    {name:"verify",status:"in_progress",conclusion:null}]}]' \
    >"${fixtures}/check-runs.pages.json"
run_gate
assert_gate 2 indeterminate checks-pending
grep -Fq 'verify' <<<"$gate_out" ||
    fail "checks-pending did not name the pending check: $gate_out"

echo "==> a failing latest legacy status fails as checks-failing"
write_defaults
jq -cn '[[{context:"ci/legacy",state:"success",id:1},
          {context:"ci/legacy",state:"failure",id:3}]]' \
    >"${fixtures}/statuses.pages.json"
run_gate
assert_gate 1 fail checks-failing

echo "==> a multi-MB check-runs payload still classifies (ARG_MAX regression)"
# A much-rerun head accumulates thousands of check runs. Passed to jq through
# argv (`--argjson runs`), that payload exceeds the kernel's per-argument
# limit and jq dies "Argument list too long" — which the gate could only
# report as `malformed-data`, indeterminate for a mechanical reason, on
# exactly the heads it matters most for (harmon-init#821's gate, 2026-08-12).
# The fixture must stay far above the limit for this test to keep reproducing,
# so its size is asserted rather than assumed.
write_defaults
jq -cn '[{total_count:60001,
    check_runs:([range(0;60000) |
        {name:("rerun-" + (. | tostring)),
         status:"completed",conclusion:"success"}] +
        [{name:"lint",status:"completed",conclusion:"failure"}])}]' \
    >"${fixtures}/check-runs.pages.json"
oversized_bytes="$(wc -c <"${fixtures}/check-runs.pages.json")"
[ "$oversized_bytes" -gt 1048576 ] ||
    fail "the ARG_MAX fixture shrank to ${oversized_bytes} bytes — below the per-argument limit it exists to exceed, so it no longer reproduces"
run_gate
assert_gate 1 fail checks-failing
grep -Fq 'lint' <<<"$gate_out" ||
    fail "the oversized payload was not classified — the failing check went unnamed: $gate_out"

# The downstream twin of the same death: with the classification surviving
# --slurpfile, a payload where the checks FAIL en masse used to join every
# name into the detail string, and emit's `jq --arg detail` put that
# multi-megabyte join back into one argv entry (exit 126). The detail must
# stay bounded — first names plus a count — while still naming real checks.
echo "==> an oversized payload of FAILING checks yields a bounded detail"
write_defaults
jq -cn '[{total_count:60000,
    check_runs:[range(0;60000) |
        {name:("broken-" + (. | tostring)),
         status:"completed",conclusion:"failure"}]}]' \
    >"${fixtures}/check-runs.pages.json"
run_gate
assert_gate 1 fail checks-failing
grep -Fq 'broken-0' <<<"$gate_out" ||
    fail "the bounded detail names no failing check: $gate_out"
grep -Eq 'and 599[0-9]+ more' <<<"$gate_out" ||
    fail "the bounded detail does not carry the truncation count: $gate_out"
detail_bytes="$(printf '%s' "$gate_out" | wc -c)"
[ "$detail_bytes" -lt 8192 ] ||
    fail "the failing-checks detail is ${detail_bytes} bytes — unbounded diagnostics reintroduce the argv death one step downstream"

echo "==> a stale failed check suite superseded by a later success passes (harmon-devkit#714)"
# A workflow triggering on pull_request.edited (this repo's guard jobs) starts
# a fresh check suite on every PR-body edit against an unchanged head:
# filter=latest collapses only WITHIN one suite, so an early failure and a
# later success for the same check name both survive as separate check runs.
# The gate must collapse them itself, by workflow identity, and keep the
# later one — "later" by check-run id (delivery order), not started_at,
# which queuing can reorder relative to delivery.
write_defaults
jq -cn '[{total_count:2,check_runs:[
    {id:1,name:"guard",status:"completed",conclusion:"failure",
     started_at:"2026-01-01T00:00:00Z",check_suite:{id:10}},
    {id:2,name:"guard",status:"completed",conclusion:"success",
     started_at:"2026-01-01T00:05:00Z",check_suite:{id:20}}]}]' \
    >"${fixtures}/check-runs.pages.json"
jq -cn '[{total_count:2,workflow_runs:[
    {check_suite_id:10,workflow_id:100,event:"pull_request"},
    {check_suite_id:20,workflow_id:100,event:"pull_request"}]}]' \
    >"${fixtures}/workflow-runs.pages.json"
run_gate
assert_gate 0 pass ready

echo "==> a stale PASSING check suite superseded by a later failure still fails (inverse of the above)"
write_defaults
jq -cn '[{total_count:2,check_runs:[
    {id:1,name:"guard",status:"completed",conclusion:"success",
     started_at:"2026-01-01T00:00:00Z",check_suite:{id:30}},
    {id:2,name:"guard",status:"completed",conclusion:"failure",
     started_at:"2026-01-01T00:05:00Z",check_suite:{id:40}}]}]' \
    >"${fixtures}/check-runs.pages.json"
jq -cn '[{total_count:2,workflow_runs:[
    {check_suite_id:30,workflow_id:100,event:"pull_request"},
    {check_suite_id:40,workflow_id:100,event:"pull_request"}]}]' \
    >"${fixtures}/workflow-runs.pages.json"
run_gate
assert_gate 1 fail checks-failing
grep -Fq 'guard' <<<"$gate_out" ||
    fail "checks-failing did not name the check whose latest run fails: $gate_out"

echo "==> a cancelled check suite superseded by a later success passes (harmon-devkit#461)"
write_defaults
jq -cn '[{total_count:2,check_runs:[
    {id:1,name:"guard",status:"completed",conclusion:"cancelled",
     started_at:"2026-01-01T00:00:00Z",check_suite:{id:45}},
    {id:2,name:"guard",status:"completed",conclusion:"success",
     started_at:"2026-01-01T00:05:00Z",check_suite:{id:46}}]}]' \
    >"${fixtures}/check-runs.pages.json"
jq -cn '[{total_count:2,workflow_runs:[
    {check_suite_id:45,workflow_id:100,event:"pull_request"},
    {check_suite_id:46,workflow_id:100,event:"pull_request"}]}]' \
    >"${fixtures}/workflow-runs.pages.json"
run_gate
assert_gate 0 pass ready

echo "==> a cancelled-only check suite blocks (harmon-devkit#461)"
write_defaults
jq -cn '[{total_count:1,check_runs:[
    {id:1,name:"guard",status:"completed",conclusion:"cancelled",
     check_suite:{id:47}}]}]' \
    >"${fixtures}/check-runs.pages.json"
jq -cn '[{total_count:1,workflow_runs:[
    {check_suite_id:47,workflow_id:100,event:"pull_request"}]}]' \
    >"${fixtures}/workflow-runs.pages.json"
run_gate
assert_gate 1 fail checks-failing
grep -Fq 'guard' <<<"$gate_out" ||
    fail "checks-failing did not name the cancelled check: $gate_out"

echo "==> a newer cancelled suite supersedes an earlier success and blocks (harmon-devkit#461)"
write_defaults
jq -cn '[{total_count:2,check_runs:[
    {id:1,name:"guard",status:"completed",conclusion:"success",
     started_at:"2026-01-01T00:00:00Z",check_suite:{id:48}},
    {id:2,name:"guard",status:"completed",conclusion:"cancelled",
     started_at:"2026-01-01T00:05:00Z",check_suite:{id:49}}]}]' \
    >"${fixtures}/check-runs.pages.json"
jq -cn '[{total_count:2,workflow_runs:[
    {check_suite_id:48,workflow_id:100,event:"pull_request"},
    {check_suite_id:49,workflow_id:100,event:"pull_request"}]}]' \
    >"${fixtures}/workflow-runs.pages.json"
run_gate
assert_gate 1 fail checks-failing
grep -Fq 'guard' <<<"$gate_out" ||
    fail "checks-failing did not name the newer cancelled check: $gate_out"

echo "==> a newer still-running suite remains pending after an older cancelled run (harmon-devkit#461)"
write_defaults
jq -cn '[{total_count:2,check_runs:[
    {id:1,name:"guard",status:"completed",conclusion:"cancelled",
     started_at:"2026-01-01T00:00:00Z",check_suite:{id:50}},
    {id:2,name:"guard",status:"in_progress",conclusion:null,
     started_at:"2026-01-01T00:05:00Z",check_suite:{id:51}}]}]' \
    >"${fixtures}/check-runs.pages.json"
jq -cn '[{total_count:2,workflow_runs:[
    {check_suite_id:50,workflow_id:100,event:"pull_request"},
    {check_suite_id:51,workflow_id:100,event:"pull_request"}]}]' \
    >"${fixtures}/workflow-runs.pages.json"
run_gate
assert_gate 2 indeterminate checks-pending
grep -Fq 'guard' <<<"$gate_out" ||
    fail "checks-pending did not name the still-running check: $gate_out"

echo "==> a suite that started later but was delivered earlier is not mistaken for the latest"
# started_at reflects when a runner picked the job up, not delivery order;
# under queuing an EARLIER delivery (the lower check_suite id) can start
# running AFTER a later one. Suite 80 is still the later delivery even though
# its run started first (00:00 vs suite 70's 00:05) — the gate must trust
# check_suite.id, not started_at, so suite 80's failure is the one that
# counts.
write_defaults
jq -cn '[{total_count:2,check_runs:[
    {id:1,name:"guard",status:"completed",conclusion:"success",
     started_at:"2026-01-01T00:05:00Z",check_suite:{id:70}},
    {id:2,name:"guard",status:"completed",conclusion:"failure",
     started_at:"2026-01-01T00:00:00Z",check_suite:{id:80}}]}]' \
    >"${fixtures}/check-runs.pages.json"
jq -cn '[{total_count:2,workflow_runs:[
    {check_suite_id:70,workflow_id:100,event:"pull_request"},
    {check_suite_id:80,workflow_id:100,event:"pull_request"}]}]' \
    >"${fixtures}/workflow-runs.pages.json"
run_gate
assert_gate 1 fail checks-failing

echo "==> two distinct workflows whose jobs share a literal name are kept apart, never suite-broken"
# Same started_at and two different check_suite ids below: collapsing by name
# alone (the pre-#714 bug) feeds group_by a single group, and picking the
# latest suite then keeps whichever suite id is higher regardless of which
# workflow it belongs to — silently hiding this workflow's failure behind the
# other's success. Keyed on workflow identity, the two never share a group,
# so the failure cannot be hidden by which suite happens to sort higher.
write_defaults
jq -cn '[{total_count:2,check_runs:[
    {id:1,name:"guard",status:"completed",conclusion:"failure",
     started_at:"2026-01-01T00:00:00Z",check_suite:{id:50}},
    {id:2,name:"guard",status:"completed",conclusion:"success",
     started_at:"2026-01-01T00:00:00Z",check_suite:{id:60}}]}]' \
    >"${fixtures}/check-runs.pages.json"
jq -cn '[{total_count:2,workflow_runs:[
    {check_suite_id:50,workflow_id:100,event:"pull_request"},
    {check_suite_id:60,workflow_id:200,event:"pull_request"}]}]' \
    >"${fixtures}/workflow-runs.pages.json"
run_gate
assert_gate 1 fail checks-failing
grep -Fq 'guard' <<<"$gate_out" ||
    fail "checks-failing did not surface the failing workflow's guard job when a same-named passing job from a different workflow has a higher id: $gate_out"

echo "==> the same workflow answering two different trigger events is kept apart (harmon-devkit#714 round 1)"
# build.yml here runs on pull_request, push, merge_group, AND workflow_dispatch
# alike. A later successful manual dispatch of the same workflow/job name is
# not a supersession of an earlier failed pull_request run — they answer
# different questions on the same commit. The event must be part of the
# collapse key, not just the workflow id.
write_defaults
jq -cn '[{total_count:2,check_runs:[
    {id:1,name:"verify",status:"completed",conclusion:"failure",
     started_at:"2026-01-01T00:00:00Z",check_suite:{id:90}},
    {id:2,name:"verify",status:"completed",conclusion:"success",
     started_at:"2026-01-01T00:05:00Z",check_suite:{id:91}}]}]' \
    >"${fixtures}/check-runs.pages.json"
jq -cn '[{total_count:2,workflow_runs:[
    {check_suite_id:90,workflow_id:100,event:"pull_request"},
    {check_suite_id:91,workflow_id:100,event:"workflow_dispatch"}]}]' \
    >"${fixtures}/workflow-runs.pages.json"
run_gate
assert_gate 1 fail checks-failing
grep -Fq 'verify' <<<"$gate_out" ||
    fail "checks-failing did not surface the failed pull_request run when a later workflow_dispatch of the same workflow/job succeeded: $gate_out"

echo "==> two jobs in one workflow that render the same name are BOTH kept when they coexist in the latest suite (harmon-devkit#714 round 2)"
# A workflow can define two job blocks that both render as "verify" (a
# hardcoded name:, or a matrix with no differentiating label). Both check
# runs land in the SAME latest suite -- collapsing the whole identity group
# to a single highest-id winner would keep whichever job happened to get the
# higher id and silently drop the other's failure, even though neither
# superseded the other. An OLDER suite's run for the same identity must
# still be dropped as genuinely superseded.
write_defaults
jq -cn '[{total_count:3,check_runs:[
    {id:1,name:"verify",status:"completed",conclusion:"success",
     started_at:"2026-01-01T00:00:00Z",check_suite:{id:100}},
    {id:2,name:"verify",status:"completed",conclusion:"failure",
     started_at:"2026-01-01T00:00:00Z",check_suite:{id:200}},
    {id:3,name:"verify",status:"completed",conclusion:"success",
     started_at:"2026-01-01T00:00:00Z",check_suite:{id:200}}]}]' \
    >"${fixtures}/check-runs.pages.json"
jq -cn '[{total_count:1,workflow_runs:[
    {check_suite_id:200,workflow_id:100,event:"pull_request"}]}]' \
    >"${fixtures}/workflow-runs.pages.json"
run_gate
assert_gate 1 fail checks-failing
grep -Fq 'verify' <<<"$gate_out" ||
    fail "checks-failing did not surface the failing sibling job when a same-named passing sibling shares its (latest) suite: $gate_out"

echo "==> a same-sha run scoped to a DIFFERENT PR cannot supersede this PR's failure (harmon-devkit#714 round 3)"
# head_sha alone does not scope to one PR: the same commit can back open PRs
# against more than one base branch, and actions/runs returns every run for
# the sha regardless of which PR it belongs to. A newer, higher-suite-id run
# that is provably for PR 999 (not this gate's PR 493) must not be treated
# as superseding this PR's own failing suite, even though its check_suite id
# sorts higher.
write_defaults
jq -cn '[{total_count:2,check_runs:[
    {id:1,name:"guard",status:"completed",conclusion:"failure",
     started_at:"2026-01-01T00:00:00Z",check_suite:{id:10}},
    {id:2,name:"guard",status:"completed",conclusion:"success",
     started_at:"2026-01-01T00:05:00Z",check_suite:{id:20}}]}]' \
    >"${fixtures}/check-runs.pages.json"
jq -cn '[{total_count:2,workflow_runs:[
    {check_suite_id:10,workflow_id:100,event:"pull_request",
     pull_requests:[{number:493}]},
    {check_suite_id:20,workflow_id:100,event:"pull_request",
     pull_requests:[{number:999}]}]}]' \
    >"${fixtures}/workflow-runs.pages.json"
run_gate
assert_gate 1 fail checks-failing
grep -Fq 'guard' <<<"$gate_out" ||
    fail "checks-failing did not survive when a higher-suite-id run scoped to a different PR shared the same name/workflow/event: $gate_out"

echo "==> an empty pull_requests association still allows the normal collapse (unscoped, as before)"
# GitHub is known to leave pull_requests empty even for a run that genuinely
# belongs to the open PR being gated -- absence must not be read as "wrong
# PR," or every ordinary same-PR case using this shape would wrongly split
# into two identities and both survive as false failures.
write_defaults
jq -cn '[{total_count:2,check_runs:[
    {id:1,name:"guard",status:"completed",conclusion:"failure",
     started_at:"2026-01-01T00:00:00Z",check_suite:{id:10}},
    {id:2,name:"guard",status:"completed",conclusion:"success",
     started_at:"2026-01-01T00:05:00Z",check_suite:{id:20}}]}]' \
    >"${fixtures}/check-runs.pages.json"
jq -cn '[{total_count:2,workflow_runs:[
    {check_suite_id:10,workflow_id:100,event:"pull_request",pull_requests:[]},
    {check_suite_id:20,workflow_id:100,event:"pull_request",pull_requests:[]}]}]' \
    >"${fixtures}/workflow-runs.pages.json"
run_gate
assert_gate 0 pass ready

echo "==> a run naming MULTIPLE PRs (a genuinely shared head) cannot clear this PR's own failure (harmon-devkit#714 review r1)"
# GitHub populates pull_requests with EVERY open PR whose head currently
# matches, not the one that triggered the run, so a run listing both 493 and
# 999 does not confidently belong to either -- a same-PR-number membership
# test alone would wrongly treat it as "ours" and let its later success
# supersede this PR's own confidently-scoped failure. It must still be kept
# (dropping it could hide a real failure), just never allowed to collapse
# against a run this gate IS confident belongs to this PR.
write_defaults
jq -cn '[{total_count:2,check_runs:[
    {id:1,name:"guard",status:"completed",conclusion:"failure",
     started_at:"2026-01-01T00:00:00Z",check_suite:{id:10}},
    {id:2,name:"guard",status:"completed",conclusion:"success",
     started_at:"2026-01-01T00:05:00Z",check_suite:{id:20}}]}]' \
    >"${fixtures}/check-runs.pages.json"
jq -cn '[{total_count:2,workflow_runs:[
    {check_suite_id:10,workflow_id:100,event:"pull_request",
     pull_requests:[{number:493}]},
    {check_suite_id:20,workflow_id:100,event:"pull_request",
     pull_requests:[{number:493},{number:999}]}]}]' \
    >"${fixtures}/workflow-runs.pages.json"
run_gate
assert_gate 1 fail checks-failing
grep -Fq 'guard' <<<"$gate_out" ||
    fail "checks-failing did not survive when a later run naming multiple PRs (including this one) shared the same name/workflow/event: $gate_out"

echo "==> a failing run that itself names multiple PRs still surfaces (ambiguous is kept, not dropped)"
write_defaults
jq -cn '[{total_count:1,check_runs:[
    {id:1,name:"guard",status:"completed",conclusion:"failure",
     started_at:"2026-01-01T00:00:00Z",check_suite:{id:10}}]}]' \
    >"${fixtures}/check-runs.pages.json"
jq -cn '[{total_count:1,workflow_runs:[
    {check_suite_id:10,workflow_id:100,event:"pull_request",
     pull_requests:[{number:493},{number:999}]}]}]' \
    >"${fixtures}/workflow-runs.pages.json"
run_gate
assert_gate 1 fail checks-failing
grep -Fq 'guard' <<<"$gate_out" ||
    fail "a failing run naming multiple PRs (including this one) was dropped instead of surfaced: $gate_out"

echo "==> two ambiguous (multi-PR) suites do not clear one another (harmon-devkit#714 review r2)"
# There is no more confident basis for "later ambiguous suite supersedes an
# earlier ambiguous suite" than there was for "supersedes this PR's own
# confidently-scoped run" -- an ambiguous suite's identity must be
# permanently distinct so a later ambiguous success cannot hide an earlier
# ambiguous failure.
write_defaults
jq -cn '[{total_count:2,check_runs:[
    {id:1,name:"guard",status:"completed",conclusion:"failure",
     started_at:"2026-01-01T00:00:00Z",check_suite:{id:10}},
    {id:2,name:"guard",status:"completed",conclusion:"success",
     started_at:"2026-01-01T00:05:00Z",check_suite:{id:20}}]}]' \
    >"${fixtures}/check-runs.pages.json"
jq -cn '[{total_count:2,workflow_runs:[
    {check_suite_id:10,workflow_id:100,event:"pull_request",
     pull_requests:[{number:493},{number:999}]},
    {check_suite_id:20,workflow_id:100,event:"pull_request",
     pull_requests:[{number:493},{number:999}]}]}]' \
    >"${fixtures}/workflow-runs.pages.json"
run_gate
assert_gate 1 fail checks-failing
grep -Fq 'guard' <<<"$gate_out" ||
    fail "checks-failing did not survive when a later ambiguous suite's success shared its nominal workflow/event with an earlier ambiguous failure: $gate_out"

echo "==> a failing run unambiguously scoped to another PR is dropped outright, not just its metadata (harmon-devkit#714 review r2)"
# Excluding a run from the workflow lookup alone is not enough: its check
# run must not survive at all, or it falls to the app-id identity and, if
# failing, wrongly fails a PR it was never testing.
write_defaults
jq -cn '[{total_count:1,check_runs:[
    {id:1,name:"guard",status:"completed",conclusion:"failure",
     started_at:"2026-01-01T00:00:00Z",check_suite:{id:10}}]}]' \
    >"${fixtures}/check-runs.pages.json"
jq -cn '[{total_count:1,workflow_runs:[
    {check_suite_id:10,workflow_id:100,event:"pull_request",
     pull_requests:[{number:999}]}]}]' \
    >"${fixtures}/workflow-runs.pages.json"
run_gate
assert_gate 2 indeterminate checks-missing

echo "==> two different non-Actions apps sharing a check name are never conflated (harmon-devkit#714 review r3)"
# A check run with no actions/runs match falls back to its own app id. Piping
# the suite lookup result into a variable changes jq's current input for
# that branch -- reading .app.id from inside it (instead of capturing the
# outer run's app id first) silently reads the LOOKUP's non-existent app.id
# instead, which is always null, so every non-Actions run collapsed into the
# same "app:0" bucket regardless of which app actually posted it. Two
# different real app ids sharing a check name must stay in separate
# identities, or one app's later success can hide an entirely different
# app's failure.
write_defaults
jq -cn '[{total_count:2,check_runs:[
    {id:1,name:"lint",status:"completed",conclusion:"failure",
     started_at:"2026-01-01T00:00:00Z",check_suite:{id:10},app:{id:42}},
    {id:2,name:"lint",status:"completed",conclusion:"success",
     started_at:"2026-01-01T00:05:00Z",check_suite:{id:20},app:{id:77}}]}]' \
    >"${fixtures}/check-runs.pages.json"
run_gate
assert_gate 1 fail checks-failing
grep -Fq 'lint' <<<"$gate_out" ||
    fail "checks-failing did not survive when a different non-Actions app's later success shared a check name with an earlier failure: $gate_out"

echo "==> a shared head where BOTH PRs get an empty pull_requests is still told apart by branch name (harmon-devkit#714 shepherd, PR #723)"
# GitHub can return an empty pull_requests for a run genuinely triggered by a
# SIBLING PR too, not only for this one -- pull_requests[] membership alone
# then has nothing to compare. head_branch is available at no extra fetch
# cost and, when it does not match this PR's own branch (write_defaults sets
# headRefName to "feature-branch"), is positive evidence the run belongs to
# a different PR even though pull_requests came back empty on both sides.
write_defaults
jq -cn '[{total_count:2,check_runs:[
    {id:1,name:"guard",status:"completed",conclusion:"failure",
     started_at:"2026-01-01T00:00:00Z",check_suite:{id:10}},
    {id:2,name:"guard",status:"completed",conclusion:"success",
     started_at:"2026-01-01T00:05:00Z",check_suite:{id:20}}]}]' \
    >"${fixtures}/check-runs.pages.json"
jq -cn '[{total_count:2,workflow_runs:[
    {check_suite_id:10,workflow_id:100,event:"pull_request",
     pull_requests:[],head_branch:"feature-branch"},
    {check_suite_id:20,workflow_id:100,event:"pull_request",
     pull_requests:[],head_branch:"someone-elses-branch"}]}]' \
    >"${fixtures}/workflow-runs.pages.json"
run_gate
assert_gate 1 fail checks-failing
grep -Fq 'guard' <<<"$gate_out" ||
    fail "checks-failing did not survive when a later run on a DIFFERENT branch (both sides reporting empty pull_requests) shared the same name/workflow/event: $gate_out"

echo "==> a push/workflow_dispatch run on another branch is never excluded by the branch heuristic (harmon-devkit#714 shepherd r2)"
# The branch-mismatch exclusion only makes sense for pull_request-triggered
# runs -- a push or workflow_dispatch run has no PR to belong to at all, so
# judging it against this PR's branch name is a category error. It already
# gets its own distinct identity via `event`, so a later same-named
# pull_request success must not hide an earlier push-triggered failure.
write_defaults
jq -cn '[{total_count:2,check_runs:[
    {id:1,name:"guard",status:"completed",conclusion:"failure",
     started_at:"2026-01-01T00:00:00Z",check_suite:{id:10}},
    {id:2,name:"guard",status:"completed",conclusion:"success",
     started_at:"2026-01-01T00:05:00Z",check_suite:{id:20}}]}]' \
    >"${fixtures}/check-runs.pages.json"
jq -cn '[{total_count:2,workflow_runs:[
    {check_suite_id:10,workflow_id:100,event:"push",
     pull_requests:[],head_branch:"main"},
    {check_suite_id:20,workflow_id:100,event:"pull_request",
     pull_requests:[],head_branch:"feature-branch"}]}]' \
    >"${fixtures}/workflow-runs.pages.json"
run_gate
assert_gate 1 fail checks-failing
grep -Fq 'guard' <<<"$gate_out" ||
    fail "checks-failing did not survive a push-triggered failure on an unrelated branch, which the branch heuristic must not exclude: $gate_out"

echo "==> a multi-PR run that OMITS this PR entirely is excluded, not treated as ambiguous (harmon-devkit#714 shepherd r2)"
# A pull_requests list naming two or more OTHER PRs, with this PR's number
# nowhere in it, is just as conclusive as a singleton naming one other PR --
# length alone must not decide ambiguity; whether this PR's number appears
# in the list does.
write_defaults
jq -cn '[{total_count:1,check_runs:[
    {id:1,name:"guard",status:"completed",conclusion:"failure",
     started_at:"2026-01-01T00:00:00Z",check_suite:{id:10}}]}]' \
    >"${fixtures}/check-runs.pages.json"
jq -cn '[{total_count:1,workflow_runs:[
    {check_suite_id:10,workflow_id:100,event:"pull_request",
     pull_requests:[{number:999},{number:1000}]}]}]' \
    >"${fixtures}/workflow-runs.pages.json"
run_gate
assert_gate 2 indeterminate checks-missing

echo "==> a push run with a stale PR association naming only a sibling is never excluded (harmon-devkit#714 shepherd r3)"
# pull_requests[] on a non-pull_request-triggered run is a best-effort
# historical association GitHub attaches after the fact, not evidence about
# what the run itself tested -- a push run naming only PR 999 must not be
# judged "other-pr" and dropped, the same category error as judging it by
# branch would be.
write_defaults
jq -cn '[{total_count:1,check_runs:[
    {id:1,name:"guard",status:"completed",conclusion:"failure",
     started_at:"2026-01-01T00:00:00Z",check_suite:{id:10}}]}]' \
    >"${fixtures}/check-runs.pages.json"
jq -cn '[{total_count:1,workflow_runs:[
    {check_suite_id:10,workflow_id:100,event:"push",
     pull_requests:[{number:999}],head_branch:"main"}]}]' \
    >"${fixtures}/workflow-runs.pages.json"
run_gate
assert_gate 1 fail checks-failing
grep -Fq 'guard' <<<"$gate_out" ||
    fail "checks-failing did not survive a push run whose only pull_requests association names a different PR: $gate_out"

echo "==> two push suites on different branches sharing a sha are kept apart by branch (harmon-devkit#714 shepherd r3)"
# The same tree pushed to two branches produces two independently
# significant answers -- without the branch in the identity, both would
# render as the same wf:<id>:push and collapse, letting one branch's later
# success hide the other's earlier failure.
write_defaults
jq -cn '[{total_count:2,check_runs:[
    {id:1,name:"guard",status:"completed",conclusion:"failure",
     started_at:"2026-01-01T00:00:00Z",check_suite:{id:10}},
    {id:2,name:"guard",status:"completed",conclusion:"success",
     started_at:"2026-01-01T00:05:00Z",check_suite:{id:20}}]}]' \
    >"${fixtures}/check-runs.pages.json"
jq -cn '[{total_count:2,workflow_runs:[
    {check_suite_id:10,workflow_id:100,event:"push",
     pull_requests:[],head_branch:"main"},
    {check_suite_id:20,workflow_id:100,event:"push",
     pull_requests:[],head_branch:"release"}]}]' \
    >"${fixtures}/workflow-runs.pages.json"
run_gate
assert_gate 1 fail checks-failing
grep -Fq 'guard' <<<"$gate_out" ||
    fail "checks-failing did not survive when a push suite on a different branch shared the workflow/event but not the branch: $gate_out"

echo "==> an EMPTY check list is indeterminate, never a pass"
write_defaults
printf '%s\n' '[{"total_count":0,"check_runs":[]}]' \
    >"${fixtures}/check-runs.pages.json"
printf '%s\n' '[[]]' >"${fixtures}/statuses.pages.json"
run_gate
assert_gate 2 indeterminate checks-indeterminate

echo "==> CHANGES_REQUESTED fails as changes-requested"
write_defaults
jq -cn --arg head "$head_sha" \
    '{state:"OPEN",isDraft:true,headRefOid:$head,
      reviewDecision:"CHANGES_REQUESTED",mergeStateStatus:"BLOCKED",
      headRefName:"feature-branch",baseRefName:"main",baseRefOid:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}' \
    >"${fixtures}/pr-view.json"
run_gate
assert_gate 1 fail changes-requested

# BEHIND is RECLASSIFIED, not relaxed: the graph check above already failed a
# genuinely behind head as `behind-base`, so reaching the cache branch means
# the cache disagrees with the graph. Both outcomes refuse promotion — exit 1
# vs exit 2 — but `merge-state-stale` says "re-poll", where the old
# `merge-state-behind` sent the caller to merge a base it is level with.
echo "==> DIRTY fails; a cache-only BEHIND and UNKNOWN are indeterminate"
for pair in "DIRTY 1 fail merge-state-dirty" "BEHIND 2 indeterminate merge-state-stale" \
    "UNKNOWN 2 indeterminate merge-state-unknown"; do
    # shellcheck disable=SC2086
    set -- $pair
    write_defaults
    jq -cn --arg head "$head_sha" --arg ms "$1" \
        '{state:"OPEN",isDraft:true,headRefOid:$head,
          reviewDecision:"REVIEW_REQUIRED",mergeStateStatus:$ms,
          headRefName:"feature-branch",baseRefName:"main",baseRefOid:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}' \
        >"${fixtures}/pr-view.json"
    run_gate
    assert_gate "$2" "$3" "$4"
done

echo "==> an unsettled deferred finding fails as deferred-unsettled"
write_defaults
jq -cn --arg head "$head_sha" \
    '{schema:2, run_id:"test-run", stage:"review", round:1,
      reviewed_head:$head,
      adjudications:[{finding_id:"review-r1-codex-cli-1",
        reviewer_priority:"P2", adjudicated_priority:"P2",
        disposition:"defer", reason:"carrying to integration",
        evidence:"needs a second look", override:null}]}' \
    >"${record_dir}/adjudications/review-r1.json"
write_review_r1_pass review-r1-codex-cli-1
# run.json's settlements[] stays empty from write_default_record — nothing
# has settled the one deferred finding the adjudication above declares.
run_gate
assert_gate 1 fail deferred-unsettled
grep -Fq 'review-r1-codex-cli-1' <<<"$gate_out" ||
    fail "deferred-unsettled did not name the unsettled finding: $gate_out"

echo "==> the same finding, once settled in run.json, passes that condition"
write_defaults
jq -cn --arg head "$head_sha" \
    '{schema:2, run_id:"test-run", stage:"review", round:1,
      reviewed_head:$head,
      adjudications:[{finding_id:"review-r1-codex-cli-1",
        reviewer_priority:"P2", adjudicated_priority:"P2",
        disposition:"defer", reason:"carrying to integration",
        evidence:"needs a second look", override:null}]}' \
    >"${record_dir}/adjudications/review-r1.json"
write_review_r1_pass review-r1-codex-cli-1
jq -cn --arg head "$head_sha" --argjson transitions "$(lifecycle_transitions)" \
    '{schema:2, run_id:"test-run", initiated_by:"human",
      started_at:"2026-01-01T00:00:00Z",
      stage_transitions:$transitions,
      interventions:[], outcome:null,
      pr:{number:493,url:"https://github.com/example/repo/pull/493"},
      evidence_comments:[],
      settlements:[{finding_id:"review-r1-codex-cli-1", disposition:"decline",
        settled_at:"2026-01-01T00:12:00Z",
        reference:{type:"comment_id",value:"555"}}],
      promotion:null,
      evidence_registrations:[], outcome_transitions:[],
      pr_bindings:[{seq:0,prev_digest:"genesis",
        digest:"ec64b9703afdb8ec84d58495e89b4b11dc8c0a96720b330f649e0fe10a498ec1",
        number:493,url:"https://github.com/example/repo/pull/493",
        bound_at:"2026-01-01T00:00:00Z"}]}' >"${record_dir}/run.json"
run_gate
assert_gate 0 pass ready

echo "==> a record with no deferred findings at all passes that condition"
write_defaults
run_gate
assert_gate 0 pass ready

# 9a: the pass's own findings[] is unconditional evidence, independent of
# codex_cycle (review round 2 gauntlet challenge, harmon-devkit#639). A
# schema-valid verdict:"clean" cannot itself carry an undispositioned finding
# (validate-result-schemas.mjs already ties every listed finding to a
# decline/file disposition there), so exercise the gap the schema does allow:
# a non-"clean" verdict (here "findings") whose codex_cycle is independently
# waived by --integration-cap 0. Nothing else in the gate (thread-linkage is
# inline-only, deferred-findings only covers findings already carried from an
# earlier stage) can ever catch a finding surfaced only here.
echo "==> a pass reporting a non-empty findings[] fails as unresolved-integrator-findings"
write_defaults
findings_result="${fixtures}/integrator-result-with-findings.json"
jq -cn --arg head "$head_sha" '
  {schema:2, role:"integrator", status:"completed", head:$head,
   produced_at:"2026-01-01T00:00:00Z",
   producer:{harness:"claude-code",model:"test",tier:"economy"},
   run:{run_id:"test-run",initiated_by:"human"},
   payload:{checks:[{name:"build",bucket:"pass",run_id:"1",required:true}],
            codex_cycle:null, integration_round:1,
            findings:[{id:"integration-r1-human-1",
                       body:"a top-level finding needing adjudication",
                       source_id:"42"}],
            unanswered_thread_roots:[], settled_at:"2026-01-01T00:00:00Z",
            verdict:"findings"}}' \
    >"$findings_result"
node "$validator" envelope "$findings_result" >/dev/null ||
    fail "with-findings fixture failed schema validation"
run_gate --integrator-result "$findings_result"
assert_gate 1 fail unresolved-integrator-findings
grep -Fq 'integration-r1-human-1' <<<"$gate_out" ||
    fail "unresolved-integrator-findings did not name the finding: $gate_out"

# 9c (Codex cloud-review cycle on PR harmon-devkit#758): a pass that never
# finished is not a waiver. Under --integration-cap 0 a null codex_cycle is
# the legitimate waived case, but the SAME null cycle is what the agent
# reports when it skipped the cycle because CI was still pending (verdict
# "pending"), or when it stopped in its §1 before reading anything (status
# "blocked") — and both can carry empty findings[]/unanswered_thread_roots
# that mean "never collected". Live checks/threads above are green in these
# fixtures, so nothing but the verdict/status requirement itself can catch
# them.
write_integrator_pass_fixture() {
    local name="$1" status="$2" verdict="$3"
    local out="${fixtures}/integrator-result-${name}.json"
    jq -cn --arg head "$head_sha" --arg status "$status" --arg verdict "$verdict" '
      {schema:2, role:"integrator", status:$status, head:$head,
       produced_at:"2026-01-01T00:00:00Z",
       producer:{harness:"claude-code",model:"test",tier:"economy"},
       run:{run_id:"test-run",initiated_by:"human"},
       payload:{checks:[{name:"build",bucket:"pass",run_id:"1",required:true}],
                codex_cycle:null, integration_round:1, findings:[],
                unanswered_thread_roots:[], settled_at:"2026-01-01T00:00:00Z",
                verdict:$verdict}}' >"$out"
    node "$validator" envelope "$out" >/dev/null ||
        fail "$name fixture failed schema validation"
    printf '%s' "$out"
}

echo "==> a cap-0 pass with verdict pending (CI unsettled, cycle skipped) fails as integrator-not-clean"
write_defaults
pending_result="$(write_integrator_pass_fixture cap-zero-pending completed pending)"
run_gate --integrator-result "$pending_result" --integration-cap 0
assert_gate 1 fail integrator-not-clean
grep -Fq 'verdict is pending' <<<"$gate_out" ||
    fail "integrator-not-clean did not name the verdict: $gate_out"

echo "==> a cap-0 pass with status blocked fails as integrator-not-clean"
write_defaults
blocked_result="$(write_integrator_pass_fixture cap-zero-blocked blocked pending)"
run_gate --integrator-result "$blocked_result" --integration-cap 0
assert_gate 1 fail integrator-not-clean
grep -Fq 'status is blocked' <<<"$gate_out" ||
    fail "integrator-not-clean did not name the status: $gate_out"

echo "==> a cap-0 pass with verdict escalate fails as integrator-not-clean"
write_defaults
escalate_result="$(write_integrator_pass_fixture cap-zero-escalate completed escalate)"
run_gate --integrator-result "$escalate_result" --integration-cap 0
assert_gate 1 fail integrator-not-clean

echo "==> #1602: promoted current all-green head passes the full handoff check"
write_defaults
jq '.isDraft = false' "${fixtures}/pr-view.json" >"${fixtures}/p"
mv "${fixtures}/p" "${fixtures}/pr-view.json"
run_promoted
assert_gate 0 pass promoted

echo "==> #1602: required checks gate and optional failures are reportable"
write_defaults
printf '%s\n' '[[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"build","integration_id":null}]}}]]' >"${fixtures}/rules.pages.json"
printf '%s\n' '[{"check_runs":[{"name":"build","status":"completed","conclusion":"success"},{"name":"advisory","status":"completed","conclusion":"failure"}]}]' >"${fixtures}/check-runs.pages.json"
run_gate
assert_gate 0 pass ready
printf '%s\n' "$gate_out" | tail -1 | jq -e '.reportable_checks == {failing:["advisory"],total:1}' >/dev/null || fail "optional failure not reported: $gate_out"
# Rules include a context which never registered, despite other green checks.
printf '%s\n' '[[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"never-ran","integration_id":null}]}}]]' >"${fixtures}/rules.pages.json"
run_gate
assert_gate 2 indeterminate checks-missing
# An App-bound requirement cannot be cleared by another App's same-name check.
printf '%s\n' '[[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"build","integration_id":42}]}}]]' >"${fixtures}/rules.pages.json"
run_gate
assert_gate 2 indeterminate checks-missing
printf '%s\n' 'rules/branches/' >"${fixtures}/fail-endpoint"
run_gate
assert_gate 2 indeterminate checks-indeterminate

echo "==> #1602 r1: absent rules and classic-only protection fail closed on red CI"
for absent_rules in '[[]]' '[[{"type":"pull_request","parameters":{}}]]'; do
    write_defaults
    printf '%s\n' "$absent_rules" >"${fixtures}/rules.pages.json"
    printf '%s\n' '[{"check_runs":[{"name":"build","status":"completed","conclusion":"failure"}]}]' >"${fixtures}/check-runs.pages.json"
    run_gate
    assert_gate 1 fail checks-failing
done
# REPRO-J: an empty context list is no requirement and cannot narrow red CI.
printf '%s\n' '[[{"type":"required_status_checks","parameters":{"required_status_checks":[]}}]]' >"${fixtures}/rules.pages.json"
run_gate
assert_gate 1 fail checks-failing

echo "==> #1602 r3: definitive classic-none 404s leave ruleset requirements (REPRO-K)"
for classic_none in 'Branch not protected' 'Required status checks not enabled'; do
    write_defaults
    printf '%s\n' '[[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"build"}]}}]]' >"${fixtures}/rules.pages.json"
    printf '%s\n' '[{"check_runs":[{"name":"build","status":"completed","conclusion":"success"},{"name":"advisory","status":"completed","conclusion":"failure"}]}]' >"${fixtures}/check-runs.pages.json"
    printf '%s\n' 'protection/required_status_checks' >"${fixtures}/fail-endpoint"
    # Real gh emits the error JSON on stdout without a trailing newline,
    # followed by the diagnostic on stderr. Exercise that combined shape.
    jq -ncj --arg message "$classic_none" '{message:$message,status:"404"}' >"${fixtures}/fail-body"
    printf 'gh: %s (HTTP 404)\n' "$classic_none" >"${fixtures}/fail-diagnostic"
    run_gate
    assert_gate 0 pass ready
    printf '%s\n' "$gate_out" | tail -1 | jq -e '.reportable_checks.failing == ["advisory"]' >/dev/null ||
        fail "ruleset-only advisory failure was not reported"
    jq '.isDraft=false' "${fixtures}/pr-view.json" >"${fixtures}/p"
    mv "${fixtures}/p" "${fixtures}/pr-view.json"
    run_promoted
    assert_gate 0 pass promoted
done

echo "==> #1602 review r2: narrow only when every rule is understood (criterion 33)"
for required_source in advisory workflows-none workflows-empty code_scanning required_deployments future_required_check; do
    write_defaults
    case "$required_source" in
    advisory)
        rule_type=none
        required_name=advisory
        ;;
    workflows-*)
        rule_type=workflows
        required_name='org-required / lint'
        ;;
    code_scanning)
        rule_type=code_scanning
        required_name=CodeQL
        ;;
    required_deployments | future_required_check)
        rule_type="$required_source"
        required_name="$required_source"
        ;;
    esac
    jq -cn --arg type "$rule_type" '[[
      {type:"deletion"},{type:"non_fast_forward"},{type:"creation"},
      {type:"required_linear_history"},
      {type:"pull_request",parameters:{required_approving_review_count:1}},
      {type:"required_status_checks",parameters:{required_status_checks:[{context:"build"}]}},
      (if $type == "none" then empty else {type:$type,parameters:(if $type == "workflows" then
        {do_not_enforce_on_create:false,workflows:[{path:".github/workflows/org-required.yml",repository_id:99,ref:"refs/heads/main"}]}
        elif $type == "code_scanning" then {code_scanning_tools:[{tool:"CodeQL",security_alerts_threshold:"high_or_higher",alerts_threshold:"errors"}]}
        elif $type == "required_deployments" then {required_deployment_environments:["production"]}
        else {} end)} end)
    ]]' >"${fixtures}/rules.pages.json"
    jq -cn --arg name "$required_name" '[{check_runs:[
      {name:"build",status:"completed",conclusion:"success"},
      {name:$name,status:"completed",conclusion:"failure"}
    ]}]' >"${fixtures}/check-runs.pages.json"
    if [ "$required_source" = workflows-none ]; then
        printf '%s\n' 'protection/required_status_checks' >"${fixtures}/fail-endpoint"
        printf '%s\n' 'gh: Branch not protected (HTTP 404)' >"${fixtures}/fail-diagnostic"
    fi
    run_gate
    if [ "$required_source" = advisory ]; then
        assert_gate 0 pass ready
        jq -e '.reportable_checks.failing == ["advisory"]' <<<"$gate_out" >/dev/null ||
            fail "realistic ruleset did not report its advisory failure"
    else
        assert_gate 1 fail checks-failing
    fi
    jq '.isDraft=false' "${fixtures}/pr-view.json" >"${fixtures}/p"
    mv "${fixtures}/p" "${fixtures}/pr-view.json"
    run_promoted
    if [ "$required_source" = advisory ]; then
        assert_gate 0 pass promoted
    else
        assert_gate 1 fail checks-failing
    fi
done

echo "==> #1602 r2: union ruleset and classic requirements (REPRO-I)"
write_defaults
printf '%s\n' '[[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"build"}]}}]]' >"${fixtures}/rules.pages.json"
printf '%s\n' '{"contexts":["security"]}' >"${fixtures}/classic-checks.json"
printf '%s\n' '[{"check_runs":[{"name":"build","status":"completed","conclusion":"success"},{"name":"security","status":"completed","conclusion":"failure"}]}]' >"${fixtures}/check-runs.pages.json"
run_gate
assert_gate 1 fail checks-failing
# A successful classic read narrows optional failures only after both
# sources are known; ambiguous errors must never infer no protection.
printf '%s\n' '{"contexts":[]}' >"${fixtures}/classic-checks.json"
for classic_error in 'gh: Branch not protected (HTTP 403)' 'gh: Not Found (HTTP 404)' \
    'gh: Required status checks not enabled (HTTP 500)' malformed; do
    if [ "$classic_error" = malformed ]; then
        rm -f "${fixtures}/fail-endpoint"
        printf '%s\n' '{}' >"${fixtures}/classic-checks.json"
    else
        printf '%s\n' 'protection/required_status_checks' >"${fixtures}/fail-endpoint"
        printf '%s\n' "$classic_error" >"${fixtures}/fail-diagnostic"
    fi
    run_gate
    assert_gate 1 fail checks-failing
done
# Broadening on a classic read error must retain known-but-missing ruleset
# requirements, not replace them with only the checks that happened to run.
printf '%s\n' 'protection/required_status_checks' >"${fixtures}/fail-endpoint"
printf '%s\n' '[[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"never-ran"}]}}]]' >"${fixtures}/rules.pages.json"
printf '%s\n' '[{"check_runs":[{"name":"build","status":"completed","conclusion":"success"}]}]' >"${fixtures}/check-runs.pages.json"
run_gate
assert_gate 2 indeterminate checks-missing
rm -f "${fixtures}/fail-diagnostic" "${fixtures}/fail-endpoint"
printf '%s\n' '[[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"build"}]}}]]' >"${fixtures}/rules.pages.json"
printf '%s\n' '[{"check_runs":[{"name":"build","status":"completed","conclusion":"success"},{"name":"security","status":"completed","conclusion":"failure"}]}]' >"${fixtures}/check-runs.pages.json"
printf '%s\n' '{"contexts":["security"],"checks":[{"context":"security","app_id":42}]}' >"${fixtures}/classic-checks.json"
run_gate
assert_gate 2 indeterminate checks-missing

echo "==> #1602: a required finder never driven fails coverage; explicit advisory finders do not gate"
for finder_mode in legacy required advisory disabled; do
    write_defaults
    case "$finder_mode" in
    legacy) entry='[]' ;;
    required) entry='[{"id":"coderabbit-cloud","gates":true,"budget":2}]' ;;
    advisory) entry='[{"id":"coderabbit-cloud","gates":false,"budget":2}]' ;;
    disabled) entry='[{"id":"coderabbit-cloud","budget":0}]' ;;
    esac
    write_finder_policy '["codex-cloud","coderabbit-cloud"]' "$entry"
    coverage_result="$(write_integrator_result coverage "$(codex_cycle_json 0)")"
    if [ "$finder_mode" = advisory ]; then
        # REPRO-E: the old producer instruction put EVERY driven finder in
        # finder_cycles, making an otherwise clean pass schema-invalid when
        # an advisory review was still pending. Pin the producer correction
        # as well as the gate: omission alone also passed before that fix.
        finder_instructions="$(sed -n '/^### Per-finder cycles/,/^### /p' \
            "${repo_root}/ai/agents/integrator.md" | tr '\n' ' ')"
        [[ "$finder_instructions" = *'Keep non-gating (`gates=false` or `budget=0`) finder activity, including pending reviews, outside `finder_cycles` and `codex_cycle`'* ]] ||
            fail "integrator must exclude advisory pending cycles from gating result fields (REPRO-E)"
        jq --arg head "$head_sha" '.payload.finder_cycles =
            [{finder:"coderabbit-cloud",head:$head,cycle:1,attempt:1,exit_code:11}]' \
            "$coverage_result" >"${fixtures}/advisory-pending-in-envelope.json"
        if node "$validator" envelope "${fixtures}/advisory-pending-in-envelope.json" \
            >"${fixtures}/advisory-validation.log" 2>&1; then
            fail "pending finder in a clean envelope unexpectedly validated"
        fi
        grep -Fq 'exit_code is 11' "${fixtures}/advisory-validation.log" ||
            fail "advisory fixture failed for a reason other than pending-cycle verdict"
        # Follow the corrected producer instruction: the pending cycle stays
        # outside the immutable envelope. Validate that result before gating.
        node "$validator" envelope "$coverage_result" >/dev/null ||
            fail "clean result excluding advisory activity did not validate"
    fi
    run_gate_recheck_clean --integrator-result "$coverage_result" --integration-cap 2
    case "$finder_mode" in
    legacy | required) assert_gate 1 fail finder-missing ;;
    *) assert_gate 0 pass ready ;;
    esac
done

echo "==> #1602: required finder terminal evidence and per-finder spend"
write_defaults
write_finder_policy '["codex-cloud","coderabbit-cloud"]' '[{"id":"coderabbit-cloud","budget":1}]'
coverage_result="$(write_integrator_result coverage "$(codex_cycle_json 0)")"
jq '.payload.finder_cycles = [{finder:"coderabbit-cloud",head:.head,cycle:1,charged:1,exempt:0,attempt:1,exit_code:0,accepted:{surface:"review",id:"2",reviewed_commit:.head}}]' "$coverage_result" >"${fixtures}/coverage.json"
run_gate_recheck_clean --integrator-result "${fixtures}/coverage.json" --integration-cap 2
assert_gate 0 pass ready
declare_notice 55
run_gate_recheck_clean --integrator-result "${fixtures}/coverage.json" --integration-cap 2
assert_gate 0 pass ready
[ "$(gate_field activity_conflict)" = coderabbit-cloud ] || fail "unresolved required identity"
jq '.stages.integration.finder[0].completion.actor_id=55' "$record_dir/policy.json" >"$record_dir/policy.next"
mv "$record_dir/policy.next" "$record_dir/policy.json"
run_gate_recheck_clean --integrator-result "${fixtures}/coverage.json" --integration-cap 2
assert_gate 0 pass ready
[ "$(gate_field activity_conflict)" = coderabbit-cloud ] || fail "required actor collision"
jq '.payload.finder_cycles[0] |= (.cycle=2 | .charged=2)' "${fixtures}/coverage.json" >"${fixtures}/coverage-capped.json"
run_gate_recheck_clean --integrator-result "${fixtures}/coverage-capped.json" --integration-cap 2
assert_gate 1 fail finder-capped

echo "==> #1602 r2: every non-Codex cycle spends its budget"
write_defaults
write_finder_policy '["codex-cloud","coderabbit-cloud"]' '[{"id":"coderabbit-cloud","budget":1}]'
coverage_result="$(write_integrator_result coverage "$(codex_cycle_json 0)")"
jq '.payload.finder_cycles = [{finder:"coderabbit-cloud",head:.head,cycle:10,charged:1,exempt:9,attempt:1,exit_code:0,accepted:{surface:"review",id:"2",reviewed_commit:.head}}]' "$coverage_result" >"${fixtures}/coverage.json"
run_gate_recheck_clean --integrator-result "${fixtures}/coverage.json" --integration-cap 2
assert_gate 1 fail finder-capped

echo "==> #1602 r1: fully spent finders are not required again on later heads"
write_defaults
write_finder_policy '["coderabbit-cloud"]' '[{"id":"coderabbit-cloud","budget":1}]'
prior_result="$(write_integrator_result prior-spend null)"
jq --arg old "$stale_head_sha" '.head=$old | .payload.finder_cycles = [{finder:"coderabbit-cloud",head:$old,cycle:1,charged:1,exempt:0,attempt:1,exit_code:0,accepted:{surface:"review",id:"2",reviewed_commit:$old}}]' "$prior_result" >"${record_dir}/passes/integration-r1-coderabbit-cloud.json"
current_result="$(write_integrator_result later-spend null)"
jq '.payload.integration_round=2' "$current_result" >"${fixtures}/later-spend.json"
cp "${fixtures}/later-spend.json" "${record_dir}/passes/integration-r2-coderabbit-cloud.json"
declare_notice 55
run_gate --integrator-result "${fixtures}/later-spend.json" --integration-cap 2
assert_gate 0 pass ready
[ "$(gate_field activity_conflict)" = null ] || fail "spent finder still required for notices"

echo "==> #1602 r2: prior spend never removes Codex or an implicit non-Codex requirement (REPRO-G)"
for prior_finder in codex-cloud coderabbit-cloud; do
    write_defaults
    write_finder_policy "[\"$prior_finder\"]" '[]'
    if [ "$prior_finder" = codex-cloud ]; then
        prior_result="$(write_integrator_result spent-codex "$(codex_cycle_json 0 "$stale_head_sha")" "$stale_head_sha")"
        cp "$prior_result" "${record_dir}/passes/integration-r1-codex-cloud.json"
    else
        prior_result="$(write_integrator_result spent-implicit null)"
        jq --arg old "$stale_head_sha" '.head=$old | .payload.finder_cycles = [{finder:"coderabbit-cloud",head:$old,cycle:1,attempt:1,exit_code:0,accepted:{surface:"review",id:"2",reviewed_commit:$old}}]' "$prior_result" >"${record_dir}/passes/integration-r1-coderabbit-cloud.json"
    fi
    current_result="$(write_integrator_result still-required null)"
    jq '.payload.integration_round=2' "$current_result" >"${fixtures}/still-required.json"
    cp "${fixtures}/still-required.json" "${record_dir}/passes/integration-r2-current.json"
    run_gate --integrator-result "${fixtures}/still-required.json" --integration-cap 1
    case "$prior_finder" in
    codex-cloud) assert_gate 2 indeterminate codex-cap-mismatch ;;
    *) assert_gate 1 fail finder-missing ;;
    esac
done

echo "==> #1602 r3: an explicit spent Codex budget still requires current evidence (REPRO-M/M3a)"
write_defaults
write_finder_policy '["codex-cloud"]' '[{"id":"codex-cloud","budget":1}]'
prior_result="$(write_integrator_result spent-explicit-codex "$(codex_cycle_json 0 "$stale_head_sha")" "$stale_head_sha")"
cp "$prior_result" "${record_dir}/passes/integration-r1-codex-cloud.json"
current_result="$(write_integrator_result explicit-still-required null)"
jq '.payload.integration_round=2' "$current_result" >"${fixtures}/explicit-still-required.json"
cp "${fixtures}/explicit-still-required.json" "${record_dir}/passes/integration-r2-current.json"
run_gate --integrator-result "${fixtures}/explicit-still-required.json" --integration-cap 1
assert_gate 2 indeterminate codex-cap-mismatch

echo "==> an unanswered inline thread fails as threads-unanswered"
write_defaults
jq -cn '[[{id:900,user:{login:"reviewer-bot"},path:"f.sh",in_reply_to_id:null,
           created_at:"2026-08-01T00:00:00Z",updated_at:"2026-08-01T00:00:00Z",
           body:"finding"}]]' >"${fixtures}/inline.pages.json"
run_gate
assert_gate 1 fail threads-unanswered
grep -Fq '900' <<<"$gate_out" ||
    fail "threads-unanswered did not name the root: $gate_out"
# Ruling 61a: resolution cannot waive the agent reply.
jq -cn '[{data:{repository:{pullRequest:{reviewThreads:{
  nodes:[{id:"T900",isResolved:true,comments:{nodes:[{databaseId:900}]}}],
  pageInfo:{hasNextPage:false,endCursor:null}
}}}}}]' >"${fixtures}/threads.pages.json"
run_gate
assert_gate 1 fail threads-unanswered
jq '.isDraft=false' "${fixtures}/pr-view.json" >"${fixtures}/p"
mv "${fixtures}/p" "${fixtures}/pr-view.json"
run_promoted
assert_gate 1 fail threads-unanswered

echo "==> an answered thread passes; a reviewer follow-up after the reply fails"
write_defaults
jq -cn '[[
    {id:900,user:{login:"reviewer-bot"},path:"f.sh",in_reply_to_id:null,
     created_at:"2026-08-01T00:00:00Z",updated_at:"2026-08-01T00:00:00Z",
     body:"finding"},
    {id:901,user:{login:"pr-author"},path:"f.sh",in_reply_to_id:900,
     created_at:"2026-08-01T01:00:00Z",updated_at:"2026-08-01T01:00:00Z",
     body:"fixed in abc"}]]' >"${fixtures}/inline.pages.json"
run_gate
assert_gate 0 pass ready
printf '%s\n' '[900]' >"${fixtures}/resolved-roots.json"
run_gate
assert_gate 0 pass ready
write_defaults
jq -cn '[[
    {id:900,user:{login:"reviewer-bot"},path:"f.sh",in_reply_to_id:null,
     created_at:"2026-08-01T00:00:00Z",updated_at:"2026-08-01T00:00:00Z",
     body:"finding"},
    {id:901,user:{login:"pr-author"},path:"f.sh",in_reply_to_id:900,
     created_at:"2026-08-01T01:00:00Z",updated_at:"2026-08-01T01:00:00Z",
     body:"fixed in abc"},
    {id:902,user:{login:"reviewer-bot"},path:"f.sh",in_reply_to_id:900,
     created_at:"2026-08-01T02:00:00Z",updated_at:"2026-08-01T02:00:00Z",
     body:"follow-up"}]]' >"${fixtures}/inline.pages.json"
run_gate
assert_gate 1 fail threads-new-follow-up
# Ruling 61: a resolved acknowledgement passes; reopening makes it block.
jq '.[0][-1].body = "Thanks, this addresses my concern."' "${fixtures}/inline.pages.json" >"${fixtures}/ack.json"
mv "${fixtures}/ack.json" "${fixtures}/inline.pages.json"
printf '%s\n' '[900]' >"${fixtures}/resolved-roots.json"
run_gate
assert_gate 0 pass ready
jq '.isDraft=false' "${fixtures}/pr-view.json" >"${fixtures}/p"
mv "${fixtures}/p" "${fixtures}/pr-view.json"
run_promoted
assert_gate 0 pass promoted
printf '%s\n' '[]' >"${fixtures}/resolved-roots.json"
run_promoted
assert_gate 1 fail threads-new-follow-up
jq '.isDraft=true' "${fixtures}/pr-view.json" >"${fixtures}/p"
mv "${fixtures}/p" "${fixtures}/pr-view.json"
# With the thread unresolved, one final agent reply settles it.
jq '.[0] += [{id:903,user:{login:"pr-author"},path:"f.sh",in_reply_to_id:900,
  created_at:"2026-08-01T03:00:00Z",updated_at:"2026-08-01T03:00:00Z",body:"acknowledged"}]' \
    "${fixtures}/inline.pages.json" >"${fixtures}/ack.json"
mv "${fixtures}/ack.json" "${fixtures}/inline.pages.json"
run_gate
assert_gate 0 pass ready
jq '.[0] |= map(select(.id != 903))' "${fixtures}/inline.pages.json" >"${fixtures}/ack.json"
mv "${fixtures}/ack.json" "${fixtures}/inline.pages.json"
printf '%s\n' '[]' >"${fixtures}/resolved-roots.json"
run_gate
assert_gate 1 fail threads-new-follow-up

echo "==> #1602 r4: resolution settles REPRO-C; reopening exposes the finding"
printf '%s\n' '[900]' >"${fixtures}/resolved-roots.json"
jq '.[0][-1].body = "P1: the guard still passes on an empty list"' "${fixtures}/inline.pages.json" >"${fixtures}/ack.json"
mv "${fixtures}/ack.json" "${fixtures}/inline.pages.json"
run_gate
assert_gate 0 pass ready
jq '.isDraft=false' "${fixtures}/pr-view.json" >"${fixtures}/p"
mv "${fixtures}/p" "${fixtures}/pr-view.json"
run_promoted
assert_gate 0 pass promoted
printf '%s\n' '[]' >"${fixtures}/resolved-roots.json"
run_promoted
assert_gate 1 fail threads-new-follow-up

echo "==> #1602 r4: integrator producer follows resolved-or-agent-last settlement"
python3 - "${repo_root}/ai/agents/integrator.md" <<'PY'
from pathlib import Path
import json
import os
import subprocess
import sys

section = Path(sys.argv[1]).read_text().split("## 5. Find what still needs a reply", 1)[1]
start = 'jq -c --arg me "$me"'
end = '<<<"$comments"'
command = start + section.split(start, 1)[1].split(end, 1)[0] + end
root = dict(id=900, user={"login": "reviewer"}, created_at="2026-08-01T00:00:00Z",
            updated_at="2026-08-01T00:00:00Z", body="finding")
reply = dict(id=901, in_reply_to_id=900, user={"login": "pr-author"},
             created_at="2026-08-01T01:00:00Z", updated_at="2026-08-01T01:00:00Z", body="fixed")
ack = dict(id=902, in_reply_to_id=900, user={"login": "reviewer"},
           created_at="2026-08-01T02:00:00Z", updated_at="2026-08-01T02:00:00Z", body="Thanks")
for resolved, comments, expected in [
    (True, [root, reply, ack], []),
    (False, [root, reply, ack], [900]),
    (False, [root, reply], []),
    (True, [root], [900]),
    (False, [root], [900]),
]:
    env = dict(os.environ, me="pr-author", comments=json.dumps([comments]),
               thread_resolution=json.dumps([dict(root=900, resolved=resolved)]))
    result = subprocess.run(["bash", "-c", command], env=env, capture_output=True, text=True)
    assert result.returncode == 0, result.stderr
    actual = [json.loads(line) for line in result.stdout.splitlines()]
    assert actual == expected, ("integrator producer thread settlement", resolved, actual, expected)
for invalid in [[], [dict(root=900, resolved=False)] * 2]:
    env = dict(os.environ, me="pr-author", comments=json.dumps([[root, reply]]),
               thread_resolution=json.dumps(invalid))
    result = subprocess.run(["bash", "-c", command], env=env, capture_output=True, text=True)
    assert result.returncode != 0, "integrator producer accepted unknown resolution"
PY

echo "==> #1602 review r2: agent-posture fallback validates and preserves cycle evidence"
write_defaults
agent_clean="$(write_integrator_result agent-clean "$(codex_cycle_json 0)")"
agent_pending="$(write_integrator_result agent-pending "$(codex_cycle_json 11)")"
agent_escalate="$(write_integrator_result agent-escalate "$(codex_cycle_json 13)")"
agent_disabled="$(write_integrator_result agent-disabled null)"
python3 - "${repo_root}/ai/agents/integrator.md" "$validator" \
    "$agent_clean" "$agent_pending" "$agent_escalate" "$agent_disabled" <<'PY_AGENT'
from pathlib import Path
import json
import os
import subprocess
import sys

section = Path(sys.argv[1]).read_text().split("## 5. Find what still needs a reply", 1)[1]
marker = "# Agent-posture thread-resolution fallback, after §7 assembly."
assert marker in section, "missing executable agent-posture fallback"
command = section.split(marker, 1)[1].split("```", 1)[0]
clean_original = json.loads(Path(sys.argv[3]).read_text())
for path in map(Path, sys.argv[3:]):
    original = json.loads(path.read_text())
    # Preserve each finder cycle as well as the Codex cycle.
    if original["payload"]["codex_cycle"] is not None:
        finder = dict(original["payload"]["codex_cycle"], finder="gemini-cloud")
        original["payload"]["finder_cycles"] = [finder]
    for comments in [[], [dict(id=900, body="finding"), dict(id=901, in_reply_to_id=900, body="reply")]]:
        original["payload"]["unanswered_thread_roots"] = ["800"] if comments else []
        path.write_text(json.dumps(original))
        env = dict(os.environ, comments=json.dumps([comments]), out_file=str(path),
                   thread_blocker_id="integration-r1-human-100")
        result = subprocess.run(["bash", "-e", "-c", command], env=env, capture_output=True, text=True)
        assert result.returncode == 0, result.stderr
        actual = json.loads(path.read_text())
        assert actual["status"] == "blocked"
        before, after = original["payload"], actual["payload"]
        assert after["codex_cycle"] == before["codex_cycle"]
        assert after.get("finder_cycles") == before.get("finder_cycles")
        assert after["checks"] == before["checks"]
        assert after["findings"][:-1] == before["findings"]
        assert after["findings"][-1]["source_id"] == "thread-resolution-unavailable"
        assert after["unanswered_thread_roots"] == (["800", "900"] if comments else [])
        assert after["verdict"] == ("escalate" if before["verdict"] == "escalate" else "findings")
        assert "applied_dispositions" not in after
        validated = subprocess.run(["node", sys.argv[2], "envelope", str(path)], capture_output=True, text=True)
        assert validated.returncode == 0, validated.stdout + validated.stderr
for invalid_comments in [json.dumps([dict(id=900, body="flat page")]), "{", None]:
    path = Path(sys.argv[3])
    path.write_text(json.dumps(clean_original))
    env = dict(os.environ, out_file=str(path), thread_blocker_id="integration-r1-human-100")
    env.pop("comments", None)
    if invalid_comments is not None:
        env["comments"] = invalid_comments
    # No errexit: the fallback itself must stop a caller from continuing.
    result = subprocess.run(["bash", "-c", command + "\nprintf 'fallback continued\\n'\n"],
                            env=env, capture_output=True, text=True)
    assert result.returncode != 0, "errored fallback returned success"
    assert "fallback continued" not in result.stdout, "errored fallback fell through"
    assert not path.exists(), "errored fallback left its earlier clean result"
    assert not Path(str(path) + ".thread-blocked").exists(), "errored fallback left a temporary result"
PY_AGENT

echo "==> #1602 r1: GraphQL-only, missing, duplicate and multi-page root mappings"
for mapping in graphql-only resolved-only unknown unknown-flag duplicate pages; do
    write_defaults
    if [ "$mapping" != graphql-only ] && [ "$mapping" != resolved-only ]; then
        jq -cn '[[{id:900,user:{login:"reviewer"},path:"f.sh",created_at:"2026-08-01T00:00:00Z",updated_at:"2026-08-01T00:00:00Z",body:"finding"},
          {id:901,user:{login:"pr-author"},in_reply_to_id:900,path:"f.sh",created_at:"2026-08-01T01:00:00Z",updated_at:"2026-08-01T01:00:00Z",body:"fixed"}]]' >"${fixtures}/inline.pages.json"
    fi
    jq -cn --arg mode "$mapping" '
      {id:"T900",isResolved:false,comments:{nodes:[{databaseId:900}]}} as $thread |
      def page($nodes;$more): {data:{repository:{pullRequest:{reviewThreads:{nodes:$nodes,pageInfo:{hasNextPage:$more,endCursor:(if $more then "next" else null end)}}}}}};
      if $mode == "unknown" then [page([];false)]
      elif $mode == "resolved-only" then [page([($thread | .isResolved=true)];false)]
      elif $mode == "unknown-flag" then [page([($thread | .isResolved=null)];false)]
      elif $mode == "duplicate" then [page([$thread];true),page([$thread];false)]
      elif $mode == "pages" then [page([];true),page([$thread];false)]
      else [page([$thread];false)] end' >"${fixtures}/threads.pages.json"
    run_gate
    case "$mapping" in
    graphql-only | resolved-only) assert_gate 1 fail threads-unanswered ;;
    unknown | unknown-flag) assert_gate 2 indeterminate malformed-data ;;
    duplicate) assert_gate 2 indeterminate malformed-data ;;
    pages) assert_gate 0 pass ready ;;
    esac
done

# --------------------------------------------------------------------------
# harmon-devkit#675: the #665 thread, verbatim. Root 3886138416 is a badged P1
# from the connector; the owner replied "Fixed in dfc3648…" at 09:23:57Z; the
# connector then ran a fix task of its own and posted its report at 09:25:52Z
# ("### Summary … Committed the change on `codex/name-review-trigger-broker`
# as `77379cf` … A pull request could not be created"). The gate raised
# `threads-new-follow-up` and blocked until a human replied to a machine a
# second time.
# --------------------------------------------------------------------------
self_fix_thread() {
    jq -cn --arg followup "$1" '[[
        {id:3886138416,user:{login:"chatgpt-codex-connector[bot]",id:199175422},
         path:"AGENTS.md",in_reply_to_id:null,
         created_at:"2026-08-29T09:20:04Z",updated_at:"2026-08-29T09:20:05Z",
         body:"**![P1 Badge](https://img.shields.io/badge/P1-orange?style=flat) Authorize a writer for the Codex trigger**\n\nprose"},
        {id:3886146197,user:{login:"pr-author",id:37220977},
         path:"AGENTS.md",in_reply_to_id:3886138416,
         author_association:"OWNER",
         created_at:"2026-08-29T09:23:57Z",updated_at:"2026-08-29T09:23:57Z",
         body:"Adjudicated P2. Fixed in dfc3648."},
        {id:3886149775,user:{login:"chatgpt-codex-connector[bot]",id:199175422},
         path:"AGENTS.md",in_reply_to_id:3886138416,
         created_at:"2026-08-29T09:25:52Z",updated_at:"2026-08-29T09:25:52Z",
         body:$followup}]]' >"${fixtures}/inline.pages.json"
}

echo "==> harmon-devkit#675: an unbadged bot self-fix summary is informational, not a follow-up"
write_defaults
self_fix_thread "### Summary

* Named the Codex-cycle helper broker.
* Committed the change on \`codex/name-review-trigger-broker\` as \`77379cf\`.
* A pull request could not be created because the required tool is unavailable."
run_gate
assert_gate 0 pass ready

echo "==> challenge-r1-codex-adversarial-1: an unbadged bot follow-up with the heading but NO self-work marker blocks"
# The reproduced hole: the first predicate accepted a bare `### Summary`
# heading, so an unbadged concern the bot wrote under it passed as
# informational. A self-report now needs positive evidence that the bot is
# describing its own work.
write_defaults
self_fix_thread "### Summary

The authorization check on the trigger broker is missing; any caller can post."
run_gate
assert_gate 1 fail threads-new-follow-up

echo "==> challenge-r1-codex-adversarial-1: a finding footer defeats the self-report shape"
write_defaults
self_fix_thread "### Summary

* Committed the change on \`codex/name-review-trigger-broker\` as \`77379cf\`.

The rollback path still drops the lock.

Useful? React with 👍 / 👎."
run_gate
assert_gate 1 fail threads-new-follow-up

echo "==> challenge-r1-codex-adversarial-1: each observed self-work marker still reads as informational"
for marker in \
    "Committed the change on \`codex/name-review-trigger-broker\` as \`77379cf\`." \
    "A pull request could not be created because the required tool is unavailable." \
    "Reviewed commit \`dfc3648\` and found no additional code changes necessary."; do
    write_defaults
    self_fix_thread "### Summary

* $marker"
    run_gate
    assert_gate 0 pass ready
done

echo "==> review-r1-codex-verification-2: a finder_cycles exit-16 uses the finder-prefixed token too"
# The 15 arm was renamed in challenge round 1 and its 16 sibling was left
# codex-prefixed and untested. Both are per-finder conditions; both say so.
write_defaults
write_finder_policy '["codex-cloud","coderabbit-cloud"]'
fc_transient="$(write_integrator_result fc-transient "$(codex_cycle_json 0)")"
jq '.payload.verdict = "pending"
    | .payload.findings = [{id:"integration-r1-coderabbit-cloud-1",
                            body:"a finder finding",source_id:"1"}]
    | del(.payload.applied_dispositions)
    | .payload.finder_cycles = [{finder:"coderabbit-cloud",head:.head,
                                 cycle:1,attempt:1,exit_code:16}]' \
    "$fc_transient" >"${fixtures}/integrator-result-fc-transient-16.json"
node "$validator" envelope "${fixtures}/integrator-result-fc-transient-16.json" >/dev/null ||
    fail "the finder-transient fixture must itself be schema-valid"
run_gate_recheck_clean \
    --integrator-result "${fixtures}/integrator-result-fc-transient-16.json" \
    --integration-cap 1
assert_gate 2 indeterminate finder-transient-read

echo "==> review-r1-codex-verification-4: a codex_cycle exit-14 is a recognized terminal, not the catch-all"
# 14 is documented at every other layer; here it fell into `*)` and was
# reported as an unrecognized value.
write_defaults
result="$(write_integrator_result exit-14 "$(codex_cycle_json 14)")"
run_gate --integrator-result "$result" --integration-cap 1
assert_gate 1 fail codex-pr-not-open
printf '%s\n' "$gate_out" | tail -n 1 | jq -e '.detail | test("no longer open")' >/dev/null ||
    fail "the exit-14 condition must name the closed PR: $gate_out"

echo "==> 4067133481: a live recheck that comes back quota-exhausted is a blocker, not staleness"
# 16 had its own handling on this path and 15 did not, so a recheck that came
# back quota-exhausted fell into the generic `codex-stale` arm -- which
# prescribes dispatching a fresh integrator pass, the one remedy exit 15 rules
# out. The cached path has emitted `codex-quota-exhausted` since #573; this
# path had the same obligation and not the same code.
write_defaults
quota_recheck="$(write_integrator_result clean "$(codex_cycle_json 0)")"
saved_gate="$gate"
gate="$recheck_gate"
export RECHECK_FAKE_EXITS="15"
run_gate --codex-recheck "$recheck_state" \
    --integrator-result "$quota_recheck" --integration-cap 1
unset RECHECK_FAKE_EXITS
gate="$saved_gate"
assert_gate 1 fail codex-quota-exhausted
printf '%s\n' "$gate_out" | tail -n 1 | jq -e '.detail | test("usage limit is exhausted")' >/dev/null ||
    fail "the recheck quota condition must name the exhausted limit: $gate_out"
printf '%s\n' "$gate_out" | tail -n 1 | jq -e '.detail | test("1115")' >/dev/null ||
    fail "the recheck quota condition must name the recovery route: $gate_out"

echo "==> review-r1/r2-codex-verification-3: the recheck retry waits the CONFIGURED delay"
# The retry used to re-invoke with no delay at all, so both reads landed within
# microseconds and a transient failure could not have cleared between them.
#
# Review round 2 (`review-r2-codex-verification-3`): the first version of this
# case asserted `delay_elapsed -ge 1` over the whole gate run, which the gate
# saturates on its own — replacing the sleep with a no-op passed it, so the
# case pinned nothing it named. The delay is observed through the PATH `sleep`
# stub now, and the configured value is deliberately 7 rather than 1: a mutant
# that drops the sleep records nothing, and one that hardcodes some other
# delay records the wrong number. Neither can pass.
write_defaults
clean_delay="$(write_integrator_result clean "$(codex_cycle_json 0)")"
saved_gate="$gate"
gate="$recheck_gate"
export RECHECK_FAKE_EXITS="16 0"
export RECHECK_CALL_COUNTER="${test_tmp}/recheck-delay-calls"
export CODEX_RECHECK_RETRY_DELAY=7
export SLEEP_CALL_LOG="${test_tmp}/recheck-delay-sleeps"
rm -f "$RECHECK_CALL_COUNTER" "$SLEEP_CALL_LOG"
run_gate --codex-recheck "$recheck_state" \
    --integrator-result "$clean_delay" --integration-cap 1
unset RECHECK_FAKE_EXITS RECHECK_CALL_COUNTER CODEX_RECHECK_RETRY_DELAY SLEEP_CALL_LOG
gate="$saved_gate"
assert_gate 0 pass ready
[ "$(cat "${test_tmp}/recheck-delay-calls")" = "2" ] ||
    fail "the retry must still fire exactly once"
[ -s "${test_tmp}/recheck-delay-sleeps" ] ||
    fail "the retry must sleep before re-reading, but no sleep was requested"
[ "$(cat "${test_tmp}/recheck-delay-sleeps")" = "7" ] ||
    fail "the retry must sleep the configured delay, asked for: $(cat "${test_tmp}/recheck-delay-sleeps")"

echo "==> item C: a finder_cycles quota exit uses the finder-prefixed condition token"
write_defaults
write_finder_policy '["codex-cloud","coderabbit-cloud"]'
fc_quota="$(write_integrator_result fc-quota "$(codex_cycle_json 0)")"
# A clean verdict requires every finder cycle to be terminal-clean, so the
# fixture carries `findings` instead — exit_code 0 permits it, and condition 8b
# (finder cycles) is evaluated before 9a (the pass's own findings[]), so the
# finder arm is what this case reaches.
jq '.payload.verdict = "escalate"
    | .payload.findings = [{id:"integration-r1-coderabbit-cloud-1",
                            body:"a finder finding",source_id:"1"}]
    | del(.payload.applied_dispositions)
    | .payload.finder_cycles = [{finder:"coderabbit-cloud",head:.head,
                                 cycle:1,attempt:1,exit_code:15}]' \
    "$fc_quota" >"${fixtures}/integrator-result-fc-quota-15.json"
node "$validator" envelope "${fixtures}/integrator-result-fc-quota-15.json" >/dev/null ||
    fail "the finder-quota fixture must itself be schema-valid"
run_gate_recheck_clean \
    --integrator-result "${fixtures}/integrator-result-fc-quota-15.json" \
    --integration-cap 1
assert_gate 1 fail finder-quota-exhausted

# --------------------------------------------------------------------------
# Review round 2, finding `review-r2-codex-verification-4` (confirmed P2,
# disposition RESTRUCTURE): one `exit_condition` mapping now serves both the
# codex_cycle and finder_cycles surfaces, so the suite owes a case per code
# per surface. The codex surface already has one for every code (0 through the
# recheck cases, 2, 10-13, 14, 15, 16); these complete the finder side, whose
# 14 and catch-all arms did not exist before this round.
# --------------------------------------------------------------------------
write_finder_cycle_result() {
    write_finder_policy '["codex-cloud","coderabbit-cloud"]'
    wfc_label=$1
    wfc_exit=$2
    # A DISTINCT base name: the finished fixture is
    # integrator-result-fc-<label>.json, so building it from a base of the
    # same name would let the shell truncate the output before jq read it.
    wfc_base="$(write_integrator_result "fc-${wfc_label}-base" "$(codex_cycle_json 0)")"
    # A clean verdict requires every finder cycle to be terminal-clean, so the
    # fixture carries `findings` instead — exit_code 0 permits it, and
    # condition 8b (finder cycles) is evaluated before 9a (the pass's own
    # findings[]), so the finder arm is what these cases reach. `accepted` is
    # schema-required for exit 0 and 10 and forbidden nowhere else, so it is
    # attached only for those two.
    # The verdict must be the one the cycle's exit code demands: the envelope
    # validator aggregates EXIT_CODE_VERDICT_CONSTRAINTS over codex_cycle AND
    # every finder_cycles entry now (harmon-devkit#1050 integration cycle 1),
    # so a finder at 16 makes the pass `pending` and a finder at 15 or 19 makes it
    # `escalate` however clean the Codex cycle is.
    jq --argjson ec "$wfc_exit" \
        '(if $ec == 11 or $ec == 12 or $ec == 16 then "pending"
          elif $ec == 13 or $ec == 14 or $ec == 15 or $ec == 19 or $ec == 2 then "escalate"
          else "findings" end) as $verdict
         | .payload.verdict = $verdict
         | .payload.findings = [{id:"integration-r1-coderabbit-cloud-1",
                                 body:"a finder finding",source_id:"1"}]
         | del(.payload.applied_dispositions)
         | .payload.finder_cycles =
             [({finder:"coderabbit-cloud",head:.head,
                cycle:1,attempt:1,exit_code:$ec}
               + (if ($ec == 0 or $ec == 10) then
                    {accepted:{surface:"comment",id:"1",
                               reviewed_commit:.head}}
                  else {} end))]' \
        "$wfc_base" >"${fixtures}/integrator-result-fc-${wfc_label}.json"
    node "$validator" envelope "${fixtures}/integrator-result-fc-${wfc_label}.json" >/dev/null ||
        fail "the fc-${wfc_label} fixture must itself be schema-valid: $(node "$validator" envelope "${fixtures}/integrator-result-fc-${wfc_label}.json" 2>&1 | tail -5)"
    printf '%s\n' "${fixtures}/integrator-result-fc-${wfc_label}.json"
}

echo "==> review-r2-codex-verification-4: a finder_cycles exit 10/11/12/13 is finder-not-clean"
for fc_code in 10 11 12 13; do
    write_defaults
    fc_result="$(write_finder_cycle_result "notclean-${fc_code}" "$fc_code")"
    run_gate_recheck_clean --integrator-result "$fc_result" --integration-cap 1
    assert_gate 1 fail finder-not-clean
done

echo "==> review-r2-codex-verification-4: a finder_cycles exit-14 is a recognized terminal, not the catch-all"
# The defect this round found: 14 is in the finder_cycles exit_code enum, whose
# schema description reads "Same contract as codex_cycle.exit_code above", yet
# the finder arm reported it as an unrecognized value under a codex-prefixed
# condition — prescribing a re-poll of a PR GitHub had already answered was
# closed, while the codex arm correctly ended the stage.
write_defaults
fc_closed="$(write_finder_cycle_result closed-14 14)"
run_gate_recheck_clean --integrator-result "$fc_closed" --integration-cap 1
assert_gate 1 fail finder-pr-not-open
printf '%s\n' "$gate_out" | tail -n 1 | jq -e '.detail | test("no longer open")' >/dev/null ||
    fail "the finder exit-14 condition must name the closed PR: $gate_out"
printf '%s\n' "$gate_out" | tail -n 1 | jq -e '.detail | test("coderabbit-cloud")' >/dev/null ||
    fail "the finder condition must name which finder answered: $gate_out"

echo "==> review-r2/r3-codex-verification-4: a finder exit 2 is its own arm, not the catch-all"
# Round 2 gave this case the title "an unrecognized finder exit_code" and drove
# exit_code 2, which enshrined the one documented code the gate mis-described
# as though being unrecognized were correct for it
# (`review-r3-codex-verification-4`). 2 has its own arm now, and the assertion
# below is on the DETAIL as well as the token: the token was already right, the
# sentence the operator reads was not.
#
# The catch-all itself has no case, deliberately and on evidence: the gate
# validates the integrator envelope before reading it, so an exit_code outside
# the schema enum is rejected as `codex-indeterminate` ("is not a schema-valid
# result.envelope") and never reaches `exit_condition` at all. An attempt to
# drive it proved exactly that. It stays as defence against a future caller
# that skips validation -- deleting it would let an unexpected value fall out
# of the `case` with no condition at all -- and the enum sweep below is what
# guarantees no DOCUMENTED code lands there.
write_defaults
fc_indet="$(write_finder_cycle_result indeterminate-2 2)"
run_gate_recheck_clean --integrator-result "$fc_indet" --integration-cap 1
assert_gate 2 indeterminate finder-indeterminate
printf '%s\n' "$gate_out" | tail -n 1 | jq -e '.detail | test("could not determine a verdict")' >/dev/null ||
    fail "a documented exit 2 must name the undetermined verdict, not call itself unrecognized: $gate_out"
printf '%s\n' "$gate_out" | tail -n 1 | jq -e '.detail | test("not a recognized") | not' >/dev/null ||
    fail "exit 2 is documented and must not be reported unrecognized: $gate_out"

echo "==> review-r3-codex-verification-5: the sleep stub refuses to skip a delay it cannot honour"
# Round 2 added this stub with `|| exit 0`, which silently removed the delay
# whenever no real sleep was found -- precisely what its own comment promised
# could never happen, and suite-wide rather than for one case. The branch is
# unreachable through the gate (every case that reaches the stub sets
# SLEEP_CALL_LOG, and every supported image has coreutils sleep), so it is
# exercised directly against the stub. That is the whole point: the shipped
# `|| exit 0` had no case at all.
stub_rc=0
(
    unset SLEEP_CALL_LOG
    SLEEP_REAL_PATH=/nonexistent bash "${bin_dir}/sleep" 1
) >/dev/null 2>&1 || stub_rc=$?
[ "$stub_rc" -eq 1 ] ||
    fail "a harness that cannot honour a delay must fail loudly, got rc $stub_rc"
stub_msg="$(
    (
        unset SLEEP_CALL_LOG
        SLEEP_REAL_PATH=/nonexistent bash "${bin_dir}/sleep" 1
    ) 2>&1 || true
)"
case "$stub_msg" in
*"refusing to skip a delay"*) ;;
*) fail "the refusal must name what it refused: $stub_msg" ;;
esac
# And where a real sleep exists it still delegates rather than no-oping.
(
    unset SLEEP_CALL_LOG
    bash "${bin_dir}/sleep" 0
) || fail "the stub must delegate to the real sleep when it can find one"

echo "==> review-r3-codex-verification-4: every schema exit code has its own arm, on BOTH surfaces"
# THE ASSERTION THAT ENDS THE ONE-MEMBER-PER-ROUND PATTERN. Three consecutive
# review rounds each closed a single member of this enum by hand: r1 gave 14
# an arm on the codex surface, r2 keyed the mapping by surface so 14 was right
# on both, r3 found 2 still in the catch-all. Round 2's claim that adding a
# code is now one arm in one place is only true if something checks that every
# code was actually added -- so this reads the enum out of the schema and
# drives every member through both surfaces, asserting none of them is
# described as unrecognized and each carries its own surface prefix.
#
# 0 is excluded deliberately: it is the one code `exit_condition` does not
# own, because its meaning IS surface-specific (the Codex cycle re-checks its
# cached clean result, a finder cycle is simply terminal-clean), so it stays
# at each call site and has its own cases elsewhere in this suite.
# Every `exit_code` enum anywhere in the integrator schema, unioned: the
# codex_cycle field and the finder_cycles mirror declare the same contract, so
# a code documented on either must have an arm.
enum_codes="$(jq -r '
  .. | objects | select(has("exit_code")) | .exit_code.enum? // empty
  | .[] | tostring' "${repo_root}/ai/schemas/result.integrator.schema.json" |
    sort -u | grep -v '^0$' | tr '\n' ' ')"
[ -n "$enum_codes" ] ||
    fail "could not read the exit-code enum out of result.integrator.schema.json"
echo "    enum members under test: $enum_codes"
for enum_code in $enum_codes; do
    # codex surface
    write_defaults
    enum_result="$(write_integrator_result "enum-codex-${enum_code}" "$(codex_cycle_json "$enum_code")")"
    run_gate --integrator-result "$enum_result" --integration-cap 1
    enum_line="$(printf '%s\n' "$gate_out" | tail -n 1)"
    printf '%s\n' "$enum_line" | jq -e '.detail | test("not a recognized") | not' >/dev/null ||
        fail "codex exit_code $enum_code is documented but reported unrecognized: $enum_line"
    printf '%s\n' "$enum_line" | jq -e '.condition | startswith("codex-")' >/dev/null ||
        fail "codex exit_code $enum_code must carry a codex-prefixed condition: $enum_line"
    # finder surface
    write_defaults
    enum_fc="$(write_finder_cycle_result "enum-finder-${enum_code}" "$enum_code")"
    run_gate_recheck_clean --integrator-result "$enum_fc" --integration-cap 1
    enum_line="$(printf '%s\n' "$gate_out" | tail -n 1)"
    printf '%s\n' "$enum_line" | jq -e '.detail | test("not a recognized") | not' >/dev/null ||
        fail "finder exit_code $enum_code is documented but reported unrecognized: $enum_line"
    printf '%s\n' "$enum_line" | jq -e '.condition | startswith("finder-")' >/dev/null ||
        fail "finder exit_code $enum_code must carry a finder-prefixed condition: $enum_line"
done

echo "==> harmon-devkit#675: a BADGED bot follow-up still blocks"
write_defaults
self_fix_thread "### Summary

**P1** the write boundary still has no executable path.

* Committed the change on \`codex/name-review-trigger-broker\` as \`77379cf\`."
run_gate
assert_gate 1 fail threads-new-follow-up

echo "==> harmon-devkit#675: an ordinary unbadged bot follow-up with no self-report shape still blocks"
write_defaults
self_fix_thread "Have you considered handling the empty case here as well?"
run_gate
assert_gate 1 fail threads-new-follow-up

echo "==> harmon-devkit#675: a self-report from a NON-bot actor still blocks"
# The exemption is pinned to the trusted actor id, not to the body shape
# alone: anyone can write "### Summary" in a review comment.
write_defaults
jq -cn '[[
    {id:900,user:{login:"reviewer-bot",id:4242},path:"f.sh",in_reply_to_id:null,
     created_at:"2026-08-01T00:00:00Z",updated_at:"2026-08-01T00:00:00Z",
     body:"finding"},
    {id:901,user:{login:"pr-author"},path:"f.sh",in_reply_to_id:900,
     created_at:"2026-08-01T01:00:00Z",updated_at:"2026-08-01T01:00:00Z",
     body:"fixed in abc"},
    {id:902,user:{login:"human-reviewer",id:7777},path:"f.sh",in_reply_to_id:900,
     created_at:"2026-08-01T02:00:00Z",updated_at:"2026-08-01T02:00:00Z",
     body:"### Summary\n\nCommitted the change on `wip` as `abcdef1`."}]]' \
    >"${fixtures}/inline.pages.json"
run_gate
assert_gate 1 fail threads-new-follow-up

echo "==> harmon-devkit#675: an unanswered thread whose ONLY comment is a bot self-report still blocks"
# The exemption is scoped to the follow-up state; a thread with no reply from
# you at all is still unanswered, whoever wrote it.
write_defaults
jq -cn '[[
    {id:905,user:{login:"chatgpt-codex-connector[bot]",id:199175422},
     path:"f.sh",in_reply_to_id:null,
     created_at:"2026-08-01T00:00:00Z",updated_at:"2026-08-01T00:00:00Z",
     body:"### Summary\n\nCommitted the change on `wip` as `abcdef1`."}]]' \
    >"${fixtures}/inline.pages.json"
run_gate
assert_gate 1 fail threads-unanswered

edited_thread() {
    jq -cn '[[
        {id:900,user:{login:"reviewer-bot"},path:"f.sh",in_reply_to_id:null,
         created_at:"2026-08-01T00:00:00Z",updated_at:"2026-08-01T02:00:00Z",
         body:"finding, reworded"},
        {id:901,user:{login:"pr-author"},path:"f.sh",in_reply_to_id:900,
         created_at:"2026-08-01T01:00:00Z",updated_at:"2026-08-01T01:00:00Z",
         body:"fixed in abc"}]]' >"${fixtures}/inline.pages.json"
}

echo "==> an edit after the reply fails distinctly as threads-edited-since-reply"
write_defaults
edited_thread
run_gate
assert_gate 1 fail threads-edited-since-reply
printf '%s\n' '[900]' >"${fixtures}/resolved-roots.json"
run_gate
assert_gate 0 pass ready
jq '.isDraft=false' "${fixtures}/pr-view.json" >"${fixtures}/p"
mv "${fixtures}/p" "${fixtures}/pr-view.json"
run_promoted
assert_gate 0 pass promoted
printf '%s\n' '[]' >"${fixtures}/resolved-roots.json"
run_promoted
assert_gate 1 fail threads-edited-since-reply

echo "==> --allow-edited-root never waives thread resolution"
write_defaults
edited_thread
run_gate --allow-edited-root 900
assert_gate 0 pass ready

echo "==> --allow-edited-root never clears an unanswered thread"
write_defaults
jq -cn '[[{id:900,user:{login:"reviewer-bot"},path:"f.sh",in_reply_to_id:null,
           created_at:"2026-08-01T00:00:00Z",updated_at:"2026-08-01T00:00:00Z",
           body:"finding"}]]' >"${fixtures}/inline.pages.json"
run_gate --allow-edited-root 900
assert_gate 1 fail threads-unanswered

echo "==> a failed identity lookup is indeterminate, never answered"
write_defaults
printf 'user' >"${fixtures}/fail-endpoint"
run_gate
assert_gate 2 indeterminate fetch-failed

echo "==> a failed inline-comment fetch is indeterminate, never a pass"
write_defaults
printf 'pulls/493/comments' >"${fixtures}/fail-endpoint"
run_gate
assert_gate 2 indeterminate fetch-failed

echo "==> a failed fingerprint-surface fetch (reviews) is indeterminate"
write_defaults
printf 'pulls/493/reviews' >"${fixtures}/fail-endpoint"
run_gate
assert_gate 2 indeterminate fetch-failed

echo "==> a failed thread-resolution fetch (graphql) is indeterminate"
write_defaults
printf 'graphql' >"${fixtures}/fail-endpoint"
run_gate
assert_gate 2 indeterminate fetch-failed

echo "==> a head that moves mid-gate fails as head-moved on the final re-read"
write_defaults
jq -cn --arg head "$moved_sha" \
    '{state:"OPEN",isDraft:true,headRefOid:$head,
      reviewDecision:"REVIEW_REQUIRED",mergeStateStatus:"BLOCKED",baseRefName:"main",baseRefOid:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}' \
    >"${fixtures}/pr-view-second.json"
run_gate
assert_gate 1 fail head-moved

echo "==> a promotion mid-gate fails as pr-not-draft on the final re-read"
write_defaults
jq -cn --arg head "$head_sha" \
    '{state:"OPEN",isDraft:false,headRefOid:$head,
      reviewDecision:"REVIEW_REQUIRED",mergeStateStatus:"BLOCKED",baseRefName:"main",baseRefOid:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}' \
    >"${fixtures}/pr-view-second.json"
run_gate
assert_gate 1 fail pr-not-draft

echo "==> an integrator result reporting Codex findings/pending/retry/escalate all fail as codex-not-clean"
for exit_code in 10 11 12 13; do
    write_defaults
    result="$(write_integrator_result "exit-${exit_code}" "$(codex_cycle_json "$exit_code")")"
    run_gate --integrator-result "$result" --integration-cap 1
    assert_gate 1 fail codex-not-clean
done

echo "==> a codex_cycle exit_code of 2 (indeterminate) is codex-indeterminate"
write_defaults
result="$(write_integrator_result exit-2 "$(codex_cycle_json 2)")"
run_gate --integrator-result "$result" --integration-cap 1
assert_gate 2 indeterminate codex-indeterminate

echo "==> harmon-devkit#508: exit 16 is codex-transient-read, never codex-not-clean"
# The original defect: the helper mapped a transient evidence-read failure to
# exit 12, which the gate rendered as `codex-not-clean` — a hard fail asserting
# a review problem that did not exist, with blind re-runs as the only remedy.
# A failed read is unknown WITH THE REASON, so the caller repeats the read.
write_defaults
result="$(write_integrator_result exit-16 "$(codex_cycle_json 16)")"
run_gate --integrator-result "$result" --integration-cap 1
assert_gate 2 indeterminate codex-transient-read
printf '%s\n' "$gate_out" | tail -n 1 | jq -e '.detail | test("evidence read failed")' >/dev/null ||
    fail "the transient-read condition must name the failed read: $gate_out"

echo "==> harmon-devkit#573: exit 15 is codex-quota-exhausted, a named blocker rather than an unknown"
write_defaults
result="$(write_integrator_result exit-15 "$(codex_cycle_json 15)")"
run_gate --integrator-result "$result" --integration-cap 1
assert_gate 1 fail codex-quota-exhausted
printf '%s\n' "$gate_out" | tail -n 1 | jq -e '.detail | test("usage limit is exhausted")' >/dev/null ||
    fail "the quota condition must name the exhausted limit: $gate_out"

echo "==> harmon-devkit#508: a cached clean cycle whose recheck cannot read twice is codex-transient-read"
# The gate re-invokes the checker to reconfirm a cached clean result. A read
# failure there is retried ONCE; only a second failure is reported, and it is
# reported as a read problem rather than as staleness — those are different
# things to the operator, and only one of them means the clean result is gone.
write_defaults
clean_recheck="$(write_integrator_result clean "$(codex_cycle_json 0)")"
saved_gate="$gate"
gate="$recheck_gate"
export RECHECK_FAKE_EXIT=16
run_gate --codex-recheck "$recheck_state" \
    --integrator-result "$clean_recheck" --integration-cap 1
unset RECHECK_FAKE_EXIT
gate="$saved_gate"
assert_gate 2 indeterminate codex-transient-read
printf '%s\n' "$gate_out" | tail -n 1 | jq -e '.detail | test("one retry")' >/dev/null ||
    fail "the recheck must report that it retried the read once: $gate_out"

echo "==> challenge-r3-codex-adversarial-13: a transient recheck read that succeeds on the RETRY passes"
# The case the constant-exit stub could not express: 16 first, clean second.
# Deleting the retry from readiness-gate.sh makes exactly this case fail.
write_defaults
clean_retry="$(write_integrator_result clean "$(codex_cycle_json 0)")"
saved_gate="$gate"
gate="$recheck_gate"
export RECHECK_FAKE_EXITS="16 0"
export RECHECK_CALL_COUNTER="${test_tmp}/recheck-calls"
rm -f "$RECHECK_CALL_COUNTER"
run_gate --codex-recheck "$recheck_state" \
    --integrator-result "$clean_retry" --integration-cap 1
unset RECHECK_FAKE_EXITS RECHECK_CALL_COUNTER
gate="$saved_gate"
assert_gate 0 pass ready
[ "$(cat "${test_tmp}/recheck-calls")" = "2" ] ||
    fail "the recheck must have been retried exactly once, saw $(cat "${test_tmp}/recheck-calls") call(s)"

echo "==> challenge-r3-codex-adversarial-13: the retry is bounded at ONE — a third read is never made"
write_defaults
saved_gate="$gate"
gate="$recheck_gate"
export RECHECK_FAKE_EXITS="16 16 0"
export RECHECK_CALL_COUNTER="${test_tmp}/recheck-calls"
rm -f "$RECHECK_CALL_COUNTER"
run_gate --codex-recheck "$recheck_state" \
    --integrator-result "$clean_retry" --integration-cap 1
unset RECHECK_FAKE_EXITS RECHECK_CALL_COUNTER
gate="$saved_gate"
assert_gate 2 indeterminate codex-transient-read
[ "$(cat "${test_tmp}/recheck-calls")" = "2" ] ||
    fail "the retry must be bounded at one, saw $(cat "${test_tmp}/recheck-calls") call(s)"

echo "==> I1: live findings positively fail as codex-not-clean"
# The inverse guard: the retry above must not swallow a real staleness signal.
write_defaults
saved_gate="$gate"
gate="$recheck_gate"
export RECHECK_FAKE_EXIT=10
run_gate --codex-recheck "$recheck_state" \
    --integrator-result "$clean_recheck" --integration-cap 1
unset RECHECK_FAKE_EXIT
gate="$saved_gate"
assert_gate 1 fail codex-not-clean

echo "==> a missing --integrator-result file is refused as a usage error, never a pass"
write_defaults
set +e
missing_out="$("$gate" check --repo example/repo --pr 493 --head "$head_sha" \
    --record "$record_dir" \
    --integrator-result "${fixtures}/no-such-result.json" 2>&1)"
missing_rc=$?
set -e
[ "$missing_rc" -eq 2 ] ||
    fail "a missing --integrator-result file should exit 2, got $missing_rc: $missing_out"
grep -Fq 'integrator-result' <<<"$missing_out" ||
    fail "the missing-integrator-result error does not name the flag: $missing_out"

echo "==> an integrator result naming a different head is refused before the Codex condition is read"
write_defaults
result="$(write_integrator_result other-head null "$moved_sha")"
run_gate --integrator-result "$result"
assert_gate 2 indeterminate codex-indeterminate

echo "==> an integrator result whose role is not integrator is refused"
write_defaults
non_integrator_result="${fixtures}/integrator-result-wrong-role.json"
jq -cn --arg head "$head_sha" \
    '{schema:2, role:"reviewer", status:"completed", head:$head,
      produced_at:"2026-01-01T00:00:00Z",
      producer:{harness:"claude-code",model:"test",tier:"economy"},
      run:{run_id:"test-run",initiated_by:"human"},
      payload:{stage:"review",reviewed_head:$head,findings:[],
               verdict:"clean"}}' >"$non_integrator_result"
run_gate --integrator-result "$non_integrator_result"
assert_gate 2 indeterminate codex-indeterminate

echo "==> an --integrator-result that fails schema validation is refused"
write_defaults
malformed_result="${fixtures}/integrator-result-malformed.json"
printf '%s\n' '{"not":"a valid envelope"}' >"$malformed_result"
run_gate --integrator-result "$malformed_result"
assert_gate 2 indeterminate codex-indeterminate

echo "==> an integrator result from a different run (same head) is refused — the run-identity invariant"
write_defaults
stale_run_result="$(write_integrator_result stale-run null)"
# write_integrator_result always stamps run:{run_id:"test-run",
# initiated_by:"human"}, matching write_default_record's own run.json — this
# is the one fixture in the suite that deliberately makes them disagree,
# simulating a superseded/resumed run's evidence surviving on disk with the
# SAME head as the active run (specs/dev-flow-v2.md:177-185).
jq -c '.run.run_id = "a-different-run"' "$stale_run_result" >"${stale_run_result}.tmp"
mv "${stale_run_result}.tmp" "$stale_run_result"
run_gate --integrator-result "$stale_run_result"
assert_gate 2 indeterminate codex-indeterminate

# ── harmon-devkit#685 criteria owned by #639 ────────────────────────────────
# codex_cycle.cycle <= [rounds.<policy>].integration; cap 0 <=> null cycle; a
# clean verdict with a null cycle under a positive cap is not clean.
# --integration-cap is required context the caller supplies (this script
# never reads .devflow.toml itself) — see the dedicated "never skippable by
# silence" case above for the omitted-flag usage error; every case below
# passes it explicitly.

echo "==> a non-null codex_cycle against --integration-cap 0 is codex-cap-mismatch"
write_defaults
clean_result="$(write_integrator_result cap-zero-nonnull "$(codex_cycle_json 0)")"
run_gate --integrator-result "$clean_result" --integration-cap 0
assert_gate 2 indeterminate codex-cap-mismatch

echo "==> a null codex_cycle against a positive --integration-cap is codex-cap-mismatch"
write_defaults
run_gate --integration-cap 3
assert_gate 2 indeterminate codex-cap-mismatch

echo "==> a null codex_cycle against --integration-cap 0 passes (the waived case)"
write_defaults
run_gate --integration-cap 0
assert_gate 0 pass ready

echo "==> codex_cycle.cycle within --integration-cap passes"
write_defaults
cycle_two="$(jq -c '.cycle = 2' <<<"$(codex_cycle_json 0)")"
clean_result="$(write_integrator_result cap-cycle-ok "$cycle_two")"
# 9f binds the gated result to the record's latest pass, so the record
# holds cycle 1 before it (harmon-devkit#1272).
write_integration_cycle 1 "$stale_head_sha" 1 P2 decline none
jq '.payload.integration_round = 2' "$clean_result" >"${clean_result}.next" && mv "${clean_result}.next" "$clean_result"
cp "$clean_result" "${record_dir}/passes/integration-r2-codex-cloud.json"
run_gate_recheck_clean --integrator-result "$clean_result" --integration-cap 2
assert_gate 0 pass ready

echo "==> integration authorization admits cycle C+1 without raising the resolved cap"
# Reuse the complete two-cycle record above, first under cap 1 with no authority.
run_gate_recheck_clean --integrator-result "$clean_result" --integration-cap 1
assert_gate 2 indeterminate codex-cap-mismatch
jq '.cap_authorizations=[{stage:"integration",round:2,actor:"maintainer",instruction:"run charged cycle 2",at:"2026-10-16T00:00:00Z"}]' \
    "$record_dir/run.json" >"$record_dir/run.next"
mv "$record_dir/run.next" "$record_dir/run.json"
run_gate_recheck_clean --integrator-result "$clean_result" --integration-cap 1
assert_gate 0 pass ready
# A retry adds a pass round, not a charged cycle. Persist that snapshot for 9f.
jq '.payload.integration_round=3 | .payload.codex_cycle.attempt=2' "$clean_result" >"${clean_result}.next"
mv "${clean_result}.next" "$clean_result"
cp "$clean_result" "$record_dir/passes/integration-r3-codex-cloud.json"
run_gate_recheck_clean --integrator-result "$clean_result" --integration-cap 1
assert_gate 0 pass ready
# One exempt cycle after the authorized charged cycle keeps charged spend at 2.
jq '.payload.integration_round=4 | .payload.codex_cycle.cycle=3 |
    .payload.codex_cycle.attempt=1 | .payload.codex_cycle.charged=2 | .payload.codex_cycle.exempt=1' \
    "$clean_result" >"${clean_result}.next"
mv "${clean_result}.next" "$clean_result"
cp "$clean_result" "$record_dir/passes/integration-r4-codex-cloud.json"
jq '.charged_cycles=2 | .exempt_cycles=1' "$recheck_state" >"${recheck_state}.next"
mv "${recheck_state}.next" "$recheck_state"
run_gate_recheck_clean --integrator-result "$clean_result" --integration-cap 1 --integration-exempt-cap 1
assert_gate 0 pass ready
jq '.payload.codex_cycle.charged=3 | .payload.codex_cycle.exempt=0' "$clean_result" >"${clean_result}.next"
mv "${clean_result}.next" "$clean_result"
run_gate --integrator-result "$clean_result" --integration-cap 1
assert_gate 2 indeterminate codex-cap-mismatch

echo "==> codex_cycle.cycle exceeding --integration-cap is codex-cap-mismatch"
write_defaults
cycle_three="$(jq -c '.cycle = 3' <<<"$(codex_cycle_json 0)")"
clean_result="$(write_integrator_result cap-cycle-exceeded "$cycle_three")"
run_gate --integrator-result "$clean_result" --integration-cap 2
assert_gate 2 indeterminate codex-cap-mismatch

# harmon-init#1326: base-merge-only cycles are exempt from the integration
# cap and spend a separate ceiling instead. A producer declares that it
# classified its cycles by reporting `charged`/`exempt`; one that does not is
# treated exactly as before, which is what keeps an older pinned skill working
# rather than silently granting it an exemption it never computed.

echo "==> a total cycle count above the cap passes when the excess is exempt"
write_defaults
# 3 cycles run, only 2 charged: the third was a base merge that changed
# nothing under review. Under the OLD single-counter rule this was a
# cap-mismatch — that is the whole bug #1326 fixes.
split_ok="$(jq -c '.cycle = 3 | .charged = 2 | .exempt = 1' <<<"$(codex_cycle_json 0)")"
clean_result="$(write_integrator_result cap-split-ok "$split_ok")"
# 9f binds the gated result to the record's latest pass, so the record
# holds cycles 1 and 2 before it (harmon-devkit#1272).
write_integration_cycle 1 3333333333333333333333333333333333333333 1 P2 decline none
write_integration_cycle 2 "$stale_head_sha" 2 P2 decline '{"attacks_remediation":false}'
jq '.payload.integration_round = 3' "$clean_result" >"${clean_result}.next" && mv "${clean_result}.next" "$clean_result"
cp "$clean_result" "${record_dir}/passes/integration-r3-codex-cloud.json"
# A claimed split owes durable proof, so the checker state carries the same
# counters a real run would have written — the result agreeing with itself is
# not evidence.
jq '.charged_cycles = 2 | .exempt_cycles = 1' "$recheck_state" >"${recheck_state}.next"
mv "${recheck_state}.next" "$recheck_state"
run_gate_recheck_clean --integrator-result "$clean_result" \
    --integration-cap 2 --integration-exempt-cap 2
assert_gate 0 pass ready

# harmon-devkit#1406: a with-push / after-ci-first cycle whose head CI failed is
# settled exempt by the checker. Two cycles under a charged cap of 1 pass when
# the first one is that CI-failed exemption.
ci_split_case() {
    write_defaults
    ci_split="$(jq -c '.cycle = 2 | .charged = 1 | .exempt = 1' <<<"$(codex_cycle_json 0)")"
    clean_result="$(write_integrator_result "cap-ci-split-$1" "$ci_split")"
    write_integration_cycle 1 3333333333333333333333333333333333333333 1 P2 decline none
    jq '.payload.integration_round = 2' "$clean_result" >"${clean_result}.next" &&
        mv "${clean_result}.next" "$clean_result"
    cp "$clean_result" "${record_dir}/passes/integration-r2-codex-cloud.json"
    jq '.charged_cycles = 1 | .exempt_cycles = 1 | .charge = "exempt" |
        .ci_exempt = {reserved_reason:"first cycle", failed_runs:["CI #11"]}' \
        "$recheck_state" >"${recheck_state}.next"
    mv "${recheck_state}.next" "$recheck_state"
}
echo "==> a CI-failed exempt cycle passes the cap check against its own ceiling"
ci_split_case ok
run_gate_recheck_clean --integrator-result "$clean_result" \
    --integration-cap 1 --integration-exempt-cap 1
assert_gate 0 pass ready

echo "==> a state whose charge the latest CI would settle differently is codex-cap-mismatch"
# The gate never settles a charge itself (threads 4260347229/-240): its recheck
# runs `check --read-only`, and `ci-split` reports that CI now implies 2/0 (a
# failure re-run to green) while the state still records 1/1.
ci_split_case resettled
: >"$log"
state_before="$(cat "$recheck_state")"
export RECHECK_CI_SPLIT=2/0
run_gate_recheck_clean --integrator-result "$clean_result" \
    --integration-cap 2 --integration-exempt-cap 2
unset RECHECK_CI_SPLIT
assert_gate 2 indeterminate codex-cap-mismatch
case "$gate_out" in
*"not settled from the latest CI evidence"*) ;;
*) fail "the unsettled split must be named: $gate_out" ;;
esac
[ "$(cat "$recheck_state")" = "$state_before" ] || fail "the gate must leave the checker state byte-identical"
gate_checks="$(grep '^CHECKER check ' "$log" || true)"
[ -n "$gate_checks" ] || fail "the gate must have run its live recheck"
! grep -v -- '--read-only' <<<"$gate_checks" >/dev/null ||
    fail "every gate recheck must run check --read-only: $gate_checks"

echo "==> the CI-settled charge is read after the gate's final checks read"
# Thread 4260347252: a failed run re-run green between an early split read and
# the final checks read would leave an exemption on a ready verdict, so the
# split is read after the LAST check-runs fetch.
ci_split_case ordered
: >"$log"
run_gate_recheck_clean --integrator-result "$clean_result" \
    --integration-cap 2 --integration-exempt-cap 2
assert_gate 0 pass ready
split_line="$(grep -n '^CHECKER ci-split ' "$log" | tail -n 1 | cut -d: -f1)"
checks_line="$(grep -n 'check-runs' "$log" | tail -n 1 | cut -d: -f1)"
[ -n "$split_line" ] && [ -n "$checks_line" ] && [ "$split_line" -gt "$checks_line" ] ||
    fail "ci-split must follow the final check-runs read (ci-split line ${split_line:-none}, last checks line ${checks_line:-none})"

echo "==> a claimed split with no durable counters is codex-cap-mismatch"
# The result agreeing with itself is not evidence. A producer old enough to
# have written counter-less state also omits the split entirely and takes the
# legacy branch, so a split arriving with no state counters is an assertion
# with nothing behind it — and accepting it would let spend be moved from the
# charged column into the exempt one to satisfy both ceilings.
write_defaults
# The preceding case wrote counters into the shared recheck state; this case is
# about their ABSENCE, so strip them rather than inherit them.
jq 'del(.charged_cycles) | del(.exempt_cycles)' "$recheck_state" >"${recheck_state}.next"
mv "${recheck_state}.next" "$recheck_state"
split_unproven="$(jq -c '.cycle = 3 | .charged = 2 | .exempt = 1' <<<"$(codex_cycle_json 0)")"
clean_result="$(write_integrator_result cap-split-unproven "$split_unproven")"
run_gate_recheck_clean --integrator-result "$clean_result" \
    --integration-cap 2 --integration-exempt-cap 2
assert_gate 2 indeterminate codex-cap-mismatch

echo "==> charged cycles exceeding --integration-cap is still codex-cap-mismatch"
write_defaults
# The exemption must not launder a genuine overspend: 3 CHARGED against a cap
# of 2 is over the cap no matter how many exempt cycles sit beside it.
split_over="$(jq -c '.cycle = 4 | .charged = 3 | .exempt = 1' <<<"$(codex_cycle_json 0)")"
clean_result="$(write_integrator_result cap-split-over "$split_over")"
run_gate --integrator-result "$clean_result" \
    --integration-cap 2 --integration-exempt-cap 2
assert_gate 2 indeterminate codex-cap-mismatch

echo "==> exempt cycles exceeding --integration-exempt-cap is codex-cap-mismatch"
write_defaults
# Exempt is not free: a busy base branch must not be able to spend a whole run
# on re-reviews of code nobody changed.
exempt_over="$(jq -c '.cycle = 4 | .charged = 1 | .exempt = 3' <<<"$(codex_cycle_json 0)")"
clean_result="$(write_integrator_result cap-exempt-over "$exempt_over")"
run_gate --integrator-result "$clean_result" \
    --integration-cap 2 --integration-exempt-cap 2
assert_gate 2 indeterminate codex-cap-mismatch

echo "==> exempt cycles with no declared exempt ceiling is codex-cap-mismatch"
write_defaults
# An undeclared ceiling is nothing to check against, so a pass claiming exempt
# cycles under a caller that never declared one is refused, not trusted.
exempt_undeclared="$(jq -c '.cycle = 2 | .charged = 1 | .exempt = 1' <<<"$(codex_cycle_json 0)")"
clean_result="$(write_integrator_result cap-exempt-undeclared "$exempt_undeclared")"
run_gate --integrator-result "$clean_result" --integration-cap 2
assert_gate 2 indeterminate codex-cap-mismatch

echo "==> exempt without charged is malformed-data"
# The mirror of the case below. This direction is the dangerous one: without
# the check, `exempt` alone falls through to the legacy single-counter branch
# and is silently ignored, hiding spend rather than reporting it.
write_defaults
lone_exempt="$(jq -c '.cycle = 2 | .exempt = 1' <<<"$(codex_cycle_json 0)")"
clean_result="$(write_integrator_result cap-lone-exempt "$lone_exempt")"
run_gate --integrator-result "$clean_result" \
    --integration-cap 2 --integration-exempt-cap 2
assert_gate 2 indeterminate malformed-data

echo "==> charged without exempt is malformed-data"
write_defaults
half_split="$(jq -c '.cycle = 2 | .charged = 2' <<<"$(codex_cycle_json 0)")"
clean_result="$(write_integrator_result cap-half-split "$half_split")"
run_gate --integrator-result "$clean_result" \
    --integration-cap 2 --integration-exempt-cap 2
assert_gate 2 indeterminate malformed-data

echo "==> charged + exempt disagreeing with cycle is malformed-data"
write_defaults
# The three numbers are one statement about the same run; a producer whose
# arithmetic does not close is not one whose counters can be trusted.
bad_sum="$(jq -c '.cycle = 5 | .charged = 2 | .exempt = 1' <<<"$(codex_cycle_json 0)")"
clean_result="$(write_integrator_result cap-bad-sum "$bad_sum")"
run_gate --integrator-result "$clean_result" \
    --integration-cap 3 --integration-exempt-cap 3
assert_gate 2 indeterminate malformed-data

# --codex-recheck (harmon-devkit#639 gauntlet challenge round 1, finding 3):
# a cached codex_cycle.exit_code 0 can go stale between the dispatched
# integrator pass and this gate, so a clean exit_code 0 reconfirms itself
# against live state rather than being trusted unconditionally. All four
# cases below are cap-agnostic — no --integration-cap involved — since the
# recheck applies whenever codex_cycle reports exit_code 0, independent of
# whether a cap was given at all.

echo "==> a clean codex_cycle with no --codex-recheck is codex-stale"
write_defaults
recheck_missing_result="$(write_integrator_result recheck-missing "$(codex_cycle_json 0)")"
run_gate --integrator-result "$recheck_missing_result" --integration-cap 1
assert_gate 2 indeterminate codex-stale

echo "==> --codex-recheck naming a file that does not exist is codex-stale"
write_defaults
recheck_absent_result="$(write_integrator_result recheck-absent "$(codex_cycle_json 0)")"
run_gate --integrator-result "$recheck_absent_result" --integration-cap 1 \
    --codex-recheck "${fixtures}/does-not-exist.json"
assert_gate 2 indeterminate codex-stale

echo "==> --codex-recheck naming a state file for a different repo/pr/head is codex-stale"
write_defaults
recheck_mismatch_result="$(write_integrator_result recheck-mismatch "$(codex_cycle_json 0)")"
mismatched_state="${fixtures}/codex-recheck-state-mismatched.json"
jq -cn --arg repo other/repo --argjson pr 1 --arg head "$moved_sha" \
    '{repo:$repo, pr:$pr, head:$head}' >"$mismatched_state"
run_gate --integrator-result "$recheck_mismatch_result" --integration-cap 1 \
    --codex-recheck "$mismatched_state"
assert_gate 2 indeterminate codex-stale

echo "==> --codex-recheck against a real but not-yet-attached state is codex-stale (the real checker, exit 2)"
write_defaults
recheck_disagree_result="$(write_integrator_result recheck-disagrees "$(codex_cycle_json 0)")"
not_attached_state="${fixtures}/codex-recheck-state-not-attached.json"
jq -cn --arg repo example/repo --argjson pr 493 --arg head "$head_sha" \
    '{version:2, repo:$repo, pr:$pr, head:$head, attempt:1, phase:"reserved",
      settled:null, cycle_requested_at:null,
      previous_trigger_comment_id:null, timeout_min:15}' \
    >"$not_attached_state"
run_gate --integrator-result "$recheck_disagree_result" --integration-cap 1 \
    --codex-recheck "$not_attached_state"
assert_gate 2 indeterminate codex-stale
grep -Fq 'not attached' <<<"$gate_out" ||
    fail "codex-stale did not surface the real checker's own complaint: $gate_out"

# promotion.head equals the final integrator result's head AND its
# accepted-cycle reviewed commit; a stale pass cannot certify a newer head.
# The gate never gets a chance to check this itself: validate-result-
# schemas.mjs's own envelope receipt validation already rejects any envelope
# whose accepted.reviewed_commit disagrees with the envelope's own head
# (unconditionally, cap or no cap) — and the gate's separate envelope_head
# == --head check closes the remaining leg, so the two together are what
# make a stale reviewed_commit unable to certify a newer head. Prove the
# upstream half directly, since the gate can never observe a fixture that
# fails it (write_integrator_result's own validation step refuses first).
echo "==> a schema-valid envelope cannot carry a stale accepted.reviewed_commit"
stale_result="${fixtures}/integrator-result-stale-reviewed-commit.json"
jq -cn --arg head "$head_sha" '
  {schema:2, role:"integrator", status:"completed", head:$head,
   produced_at:"2026-01-01T00:00:00Z",
   producer:{harness:"claude-code",model:"test",tier:"economy"},
   run:{run_id:"test-run",initiated_by:"human"},
   payload:{checks:[{name:"build",bucket:"pass",run_id:"1",required:true}],
            codex_cycle:{head:$head, cycle:1, attempt:1,
              trigger_comment_id:"1",
              accepted:{surface:"review", id:"1",
                reviewed_commit:"3333333333333333333333333333333333333333"},
              exit_code:0},
            integration_round:1, findings:[], unanswered_thread_roots:[],
            settled_at:"2026-01-01T00:00:00Z", verdict:"clean",
            applied_dispositions:[]}}' >"$stale_result"
validator_out="$(node "$validator" envelope "$stale_result" 2>&1)" &&
    fail "a stale accepted.reviewed_commit should fail schema validation, got: $validator_out"
grep -Fq 'reviewed_commit' <<<"$validator_out" ||
    fail "the validator's rejection does not name reviewed_commit: $validator_out"

# Codex cloud-review cycle on PR harmon-devkit#758: a Codex-clean cycle
# (exit_code 0) alongside a separate, same-pass human/CI finding is the
# routine mixed-source case ai/agents/integrator.md §7 documents
# (verdict:"findings" even though the Codex cycle itself is clean) — the
# schema must not force verdict:"clean" whenever exit_code is 0, or this
# ordinary case could never produce a validatable envelope.
echo "==> a clean codex_cycle (exit_code 0) alongside verdict:findings is schema-valid"
mixed_source_result="${fixtures}/integrator-result-mixed-source.json"
jq -cn --arg head "$head_sha" '
  {schema:2, role:"integrator", status:"completed", head:$head,
   produced_at:"2026-01-01T00:00:00Z",
   producer:{harness:"claude-code",model:"test",tier:"economy"},
   run:{run_id:"test-run",initiated_by:"human"},
   payload:{checks:[{name:"build",bucket:"pass",run_id:"1",required:true}],
            codex_cycle:{head:$head, cycle:1, attempt:1,
              trigger_comment_id:"1",
              accepted:{surface:"review", id:"1", reviewed_commit:$head},
              exit_code:0},
            integration_round:1,
            findings:[{id:"integration-r1-human-1",
                       body:"a top-level finding needing adjudication",
                       source_id:"42"}],
            unanswered_thread_roots:[], settled_at:"2026-01-01T00:00:00Z",
            verdict:"findings"}}' >"$mixed_source_result"
node "$validator" envelope "$mixed_source_result" >/dev/null ||
    fail "a clean codex_cycle alongside verdict:findings should validate: $(node "$validator" envelope "$mixed_source_result" 2>&1)"

# 9b is scoped to DEFERRED findings only (review round 2 gauntlet challenge,
# harmon-devkit#639): a finding this same integration pass discovered fresh
# was never carried with disposition `defer` by any adjudication document, so
# render-dev-flow.mjs's own cross-document consistency would reject a
# settlement for one outright — requiring a settlement here would make such a
# finding impossible to ever pass this gate, resolved or not. Prove that
# first, before proving the deferred case below still requires one.
echo "==> applied_dispositions naming a FRESH (never-deferred) finding needs no settlement and passes"
write_defaults
# One remediation loop, because this pass applies `fix`: a code change during
# integration always records an integration -> implement -> integration
# re-entry (Codex cloud-review cycle 1 on PR #800), so a record claiming the
# fix with zero loops is internally inconsistent. This case is about
# settlement, not remediation, so give it the consistent record.
write_record_with_integration_entries 1
fresh_result="${fixtures}/integrator-result-fresh-disposition.json"
jq -cn --arg head "$head_sha" '
  {schema:2, role:"integrator", status:"completed", head:$head,
   produced_at:"2026-01-01T00:00:00Z",
   producer:{harness:"claude-code",model:"test",tier:"economy"},
   run:{run_id:"test-run",initiated_by:"human"},
   payload:{checks:[{name:"build",bucket:"pass",run_id:"1",required:true}],
            codex_cycle:null, integration_round:1, findings:[],
            unanswered_thread_roots:[], settled_at:"2026-01-01T00:00:00Z",
            verdict:"clean",
            applied_dispositions:[{finding_id:"integration-r1-human-1",
                                    disposition:"fix"}]}}' \
    >"$fresh_result"
node "$validator" envelope "$fresh_result" >/dev/null ||
    fail "fresh-disposition fixture failed schema validation"
# The record must hold the evidence for integration-r1-human-1, or the
# gate's known-ids universe (harmon-devkit#685, challenge round 2) has
# nothing to account for it — which is the separate thing the next case
# asserts. This case is about settlement, so give it the earlier integrator
# pass that surfaced the finding AND the adjudication that dispositioned it:
# render-dev-flow.mjs's own cross-document check rejects a pass whose
# finding no adjudication document covers, so a record carrying one without
# the other is not a record at all.
write_earlier_integration_finding() {
    jq -cn --arg head "$head_sha" '
      {schema:2, role:"integrator", status:"completed", head:$head,
       produced_at:"2026-01-01T00:00:00Z",
       producer:{harness:"claude-code",model:"test",tier:"economy"},
       run:{run_id:"test-run",initiated_by:"human"},
       payload:{checks:[{name:"build",bucket:"pass",run_id:"1",required:true}],
                codex_cycle:null, integration_round:1,
                findings:[{id:"integration-r1-human-1",
                           body:"a human review finding",source_id:"9100"}],
                unanswered_thread_roots:[], settled_at:"2026-01-01T00:00:00Z",
                verdict:"findings"}}' \
        >"${record_dir}/passes/integration-r1.json"
    jq -cn --arg head "$head_sha" '
      {schema:2, run_id:"test-run", stage:"integration", round:1,
       reviewed_head:$head,
       adjudications:[{finding_id:"integration-r1-human-1",
         reviewer_priority:null, adjudicated_priority:"P2",
         disposition:"fix", reason:"confirmed against the code",
         evidence:"reproduced locally", override:null}]}' \
        >"${record_dir}/adjudications/integration-r1.json"
}
write_earlier_integration_finding
run_gate --integrator-result "$fresh_result"
assert_gate 0 pass ready

echo "==> #685(10): an applied_disposition the record has no evidence for anywhere is refused"
write_defaults
run_gate --integrator-result "$fresh_result"
assert_gate 2 indeterminate codex-indeterminate
grep -Fq "known finding universe" <<<"$gate_out" ||
    fail "#685(10): the gate did not name the finding universe: $gate_out"

echo "==> a receipted integrator result does not collide with itself"
write_defaults
receipted_result="${record_dir}/passes/integration-r1.json"
jq '.payload.findings = [{id:"integration-r1-human-1", body:"a human review finding", source_id:"9100"}] |
    .payload.applied_dispositions = [{finding_id:"integration-r1-human-1", disposition:"decline"}]' \
    "$fresh_result" >"$receipted_result"
jq -cn --arg head "$head_sha" '
  {schema:2, run_id:"test-run", stage:"integration", round:1, reviewed_head:$head,
   adjudications:[{finding_id:"integration-r1-human-1", reviewer_priority:null,
     adjudicated_priority:"P2", disposition:"decline", reason:"not applicable",
     evidence:"checked", override:null}]}' >"${record_dir}/adjudications/integration-r1.json"
printf '%s\n' '{invalid json' >"${fixtures}/invalid-json-result.json"
run_gate --integrator-result "${fixtures}/invalid-json-result.json"
assert_gate 2 indeterminate codex-indeterminate
grep -Fq "integrator result ${fixtures}/invalid-json-result.json is not valid JSON" <<<"$gate_out" ||
    fail "invalid gated JSON did not identify the integrator result: $gate_out"
run_gate --integrator-result "${record_dir}/passes/../passes/integration-r1.json"
assert_gate 1 fail unresolved-integrator-findings
cp "$receipted_result" "${fixtures}/copied-result.json"
run_gate --integrator-result "${fixtures}/copied-result.json"
assert_gate 1 fail unresolved-integrator-findings
jq -c . "$receipted_result" >"${fixtures}/reserialized-result.json"
run_gate --integrator-result "${fixtures}/reserialized-result.json"
assert_gate 1 fail unresolved-integrator-findings
jq '.payload.findings[0].body = "a different report of the same finding"' \
    "$receipted_result" >"${fixtures}/duplicate-result.json"
run_gate --integrator-result "${fixtures}/duplicate-result.json"
assert_gate 2 indeterminate codex-indeterminate
echo "==> jq failures in the known-finding universe fail closed"
shim_dir="${fixtures}/jq-shim"
mkdir -p "$shim_dir"
real_jq="$(command -v jq)"
cat >"${shim_dir}/jq" <<'SHIM'
#!/usr/bin/env bash
for arg in "$@"; do
    case "${JQ_SHIM_MODE:-}:$arg" in
        'compare:$a == $b'|'ids:.payload.findings[]?.id // empty'|'build:[inputs | select(. != "")] | unique')
            exit 3 ;;
    esac
done
exec "$REAL_JQ" "$@"
SHIM
chmod +x "${shim_dir}/jq"
for mode in compare ids build; do
    case "$mode" in
    compare) expected_detail='could not compare integrator result with a recorded pass' ;;
    ids) expected_detail='could not read finding ids from a recorded pass' ;;
    build) expected_detail="could not build the run's known finding universe" ;;
    esac
    PATH="${shim_dir}:$PATH" REAL_JQ="$real_jq" JQ_SHIM_MODE="$mode" \
        run_gate --integrator-result "${fixtures}/duplicate-result.json"
    assert_gate 2 indeterminate codex-indeterminate
    grep -Fq "$expected_detail" <<<"$gate_out" ||
        fail "jq $mode failure did not report its cause: $gate_out"
done
jq '.payload.applied_dispositions += [{finding_id:"integration-r1-human-2", disposition:"decline"}]' \
    "$receipted_result" >"${fixtures}/unknown-result.json"
cp "${fixtures}/unknown-result.json" "$receipted_result"
run_gate --integrator-result "$receipted_result"
assert_gate 2 indeterminate codex-indeterminate
jq 'del(.payload.applied_dispositions[1])' "$receipted_result" >"${fixtures}/restored-result.json"
cp "${fixtures}/restored-result.json" "$receipted_result"
cp "$receipted_result" "${record_dir}/passes/another-pass.json"
run_gate --integrator-result "$receipted_result"
assert_gate 2 indeterminate malformed-data
grep -Fq 'also appears in an earlier pass file' <<<"$gate_out" ||
    fail "duplicate finding in another pass was not reported: $gate_out"

# A disposition claim alone, with no durable settlement behind it, cannot
# promote a genuinely deferred finding — check 6 (deferred-unsettled) already
# guards every deferred-and-unsettled finding regardless of what the current
# pass's applied_dispositions claims, so it fires here before 9b's own
# (narrower, settlement-existence-only) check ever gets a chance to.
echo "==> a DEFERRED finding claimed fixed in applied_dispositions still fails as deferred-unsettled without a settlement"
write_defaults
jq -cn --arg head "$head_sha" \
    '{schema:2, run_id:"test-run", stage:"review", round:1,
      reviewed_head:$head,
      adjudications:[{finding_id:"review-r1-codex-cli-9",
        reviewer_priority:"P2", adjudicated_priority:"P2",
        disposition:"defer", reason:"carrying to integration",
        evidence:"needs a second look", override:null}]}' \
    >"${record_dir}/adjudications/review-r1.json"
write_review_r1_pass
undisclosed_result="${fixtures}/integrator-result-undisclosed.json"
jq -cn --arg head "$head_sha" '
  {schema:2, role:"integrator", status:"completed", head:$head,
   produced_at:"2026-01-01T00:00:00Z",
   producer:{harness:"claude-code",model:"test",tier:"economy"},
   run:{run_id:"test-run",initiated_by:"human"},
   payload:{checks:[{name:"build",bucket:"pass",run_id:"1",required:true}],
            codex_cycle:null, integration_round:1, findings:[],
            unanswered_thread_roots:[], settled_at:"2026-01-01T00:00:00Z",
            verdict:"clean",
            applied_dispositions:[{finding_id:"review-r1-codex-cli-9",
                                    disposition:"fix"}]}}' \
    >"$undisclosed_result"
node "$validator" envelope "$undisclosed_result" >/dev/null ||
    fail "undisclosed-disposition fixture failed schema validation"
run_gate --integrator-result "$undisclosed_result"
assert_gate 1 fail deferred-unsettled
grep -Fq 'review-r1-codex-cli-9' <<<"$gate_out" ||
    fail "deferred-unsettled did not name the unsettled finding: $gate_out"

echo "==> applied_dispositions naming a finding WITH a matching settlement passes"
write_defaults
# render-dev-flow.mjs's own cross-document consistency rejects an "orphan"
# settlement (one naming a finding no adjudication document declares) and a
# settlement for a finding never dispositioned defer — both real invariants,
# so the fixture needs a genuine defer-dispositioned adjudication behind the
# settlement, not just the settlement alone.
jq -cn --arg head "$head_sha" \
    '{schema:2, run_id:"test-run", stage:"review", round:1,
      reviewed_head:$head,
      adjudications:[{finding_id:"review-r1-codex-cli-9",
        reviewer_priority:"P2", adjudicated_priority:"P2",
        disposition:"defer", reason:"carrying to integration",
        evidence:"needs a second look", override:null}]}' \
    >"${record_dir}/adjudications/review-r1.json"
write_review_r1_pass
# One remediation loop: this pass settles the deferred finding with `fix`, and
# a code change during integration always records the integration -> implement
# -> integration re-entry (Codex cloud-review cycle 1 on PR #800).
jq -cn --arg head "$head_sha" --argjson transitions "$(lifecycle_transitions "" 1)" \
    '{schema:2, run_id:"test-run", initiated_by:"human",
      started_at:"2026-01-01T00:00:00Z",
      stage_transitions:$transitions,
      interventions:[], outcome:null,
      pr:{number:493,url:"https://github.com/example/repo/pull/493"},
      evidence_comments:[],
      settlements:[{finding_id:"review-r1-codex-cli-9", disposition:"fix",
        settled_at:"2026-01-01T00:16:00Z",
        reference:{type:"sha",value:"c0ffeec0ffeec0ffeec0ffeec0ffeec0ffeec0ff"}}],
      promotion:null,
      evidence_registrations:[], outcome_transitions:[],
      pr_bindings:[{seq:0,prev_digest:"genesis",
        digest:"ec64b9703afdb8ec84d58495e89b4b11dc8c0a96720b330f649e0fe10a498ec1",
        number:493,url:"https://github.com/example/repo/pull/493",
        bound_at:"2026-01-01T00:00:00Z"}]}' >"${record_dir}/run.json"
disclosed_result="${fixtures}/integrator-result-disclosed.json"
jq -cn --arg head "$head_sha" '
  {schema:2, role:"integrator", status:"completed", head:$head,
   produced_at:"2026-01-01T00:00:00Z",
   producer:{harness:"claude-code",model:"test",tier:"economy"},
   run:{run_id:"test-run",initiated_by:"human"},
   payload:{checks:[{name:"build",bucket:"pass",run_id:"1",required:true}],
            codex_cycle:null, integration_round:1, findings:[],
            unanswered_thread_roots:[], settled_at:"2026-01-01T00:00:00Z",
            verdict:"clean",
            applied_dispositions:[{finding_id:"review-r1-codex-cli-9",
                                    disposition:"fix"}]}}' \
    >"$disclosed_result"
node "$validator" envelope "$disclosed_result" >/dev/null ||
    fail "disclosed-disposition fixture failed schema validation"
run_gate --integrator-result "$disclosed_result"
assert_gate 0 pass ready

# review round 3 gauntlet challenge, harmon-devkit#639 (Codex cloud-review
# cycle on PR #758): an id-only match let run.json record a DIFFERENT
# disposition than applied_dispositions claims and still read as settled.
echo "==> applied_dispositions naming fix but run.json's settlement says decline is disposition-unsettled"
write_defaults
jq -cn --arg head "$head_sha" \
    '{schema:2, run_id:"test-run", stage:"review", round:1,
      reviewed_head:$head,
      adjudications:[{finding_id:"review-r1-codex-cli-9",
        reviewer_priority:"P2", adjudicated_priority:"P2",
        disposition:"defer", reason:"carrying to integration",
        evidence:"needs a second look", override:null}]}' \
    >"${record_dir}/adjudications/review-r1.json"
write_review_r1_pass
jq -cn --arg head "$head_sha" --argjson transitions "$(lifecycle_transitions)" \
    '{schema:2, run_id:"test-run", initiated_by:"human",
      started_at:"2026-01-01T00:00:00Z",
      stage_transitions:$transitions,
      interventions:[], outcome:null,
      pr:{number:493,url:"https://github.com/example/repo/pull/493"},
      evidence_comments:[],
      settlements:[{finding_id:"review-r1-codex-cli-9", disposition:"decline",
        settled_at:"2026-01-01T00:12:00Z",
        reference:{type:"comment_id",value:"555"}}],
      promotion:null,
      evidence_registrations:[], outcome_transitions:[],
      pr_bindings:[{seq:0,prev_digest:"genesis",
        digest:"ec64b9703afdb8ec84d58495e89b4b11dc8c0a96720b330f649e0fe10a498ec1",
        number:493,url:"https://github.com/example/repo/pull/493",
        bound_at:"2026-01-01T00:00:00Z"}]}' >"${record_dir}/run.json"
mismatched_disposition_result="${fixtures}/integrator-result-mismatched-disposition.json"
jq -cn --arg head "$head_sha" '
  {schema:2, role:"integrator", status:"completed", head:$head,
   produced_at:"2026-01-01T00:00:00Z",
   producer:{harness:"claude-code",model:"test",tier:"economy"},
   run:{run_id:"test-run",initiated_by:"human"},
   payload:{checks:[{name:"build",bucket:"pass",run_id:"1",required:true}],
            codex_cycle:null, integration_round:1, findings:[],
            unanswered_thread_roots:[], settled_at:"2026-01-01T00:00:00Z",
            verdict:"clean",
            applied_dispositions:[{finding_id:"review-r1-codex-cli-9",
                                    disposition:"fix"}]}}' \
    >"$mismatched_disposition_result"
node "$validator" envelope "$mismatched_disposition_result" >/dev/null ||
    fail "mismatched-disposition fixture failed schema validation"
run_gate --integrator-result "$mismatched_disposition_result"
assert_gate 1 fail disposition-unsettled
grep -Fq 'review-r1-codex-cli-9' <<<"$gate_out" ||
    fail "disposition-unsettled did not name the mismatched finding: $gate_out"

# ---------------------------------------------------------------------------
# harmon-devkit#685 — run-trajectory receipt invariants de-scoped from #634,
# carried here as required test cases. Each block below names the acceptance
# criterion it discharges and pairs the attack with its legitimate neighbour,
# so a check cannot be satisfied by an over-broad reading of either half.
# ---------------------------------------------------------------------------

# --- #685 criterion 9: the moment an integrator pass applies fix|decline|file
# --- to a deferred finding, the matching append-only settlement exists,
# --- REGARDLESS OF OUTCOME. The `fix` case is covered above; decline and file
# --- are the two dispositions that leave the head alone, so nothing else in
# --- this gate would ever notice them going unrecorded.
write_deferred_adjudication() {
    write_review_r1_pass
    jq -cn --arg head "$head_sha" \
        '{schema:2, run_id:"test-run", stage:"review", round:1,
          reviewed_head:$head,
          adjudications:[{finding_id:"review-r1-codex-cli-9",
            reviewer_priority:"P2", adjudicated_priority:"P2",
            disposition:"defer", reason:"carrying to integration",
            evidence:"needs a second look", override:null}]}' \
        >"${record_dir}/adjudications/review-r1.json"
}

# $1 name, $2 disposition
write_disposition_result() {
    local out="${fixtures}/integrator-result-685-$1.json"
    jq -cn --arg head "$head_sha" --arg disp "$2" '
      {schema:2, role:"integrator", status:"completed", head:$head,
       produced_at:"2026-01-01T00:00:00Z",
       producer:{harness:"claude-code",model:"test",tier:"economy"},
       run:{run_id:"test-run",initiated_by:"human"},
       payload:{checks:[{name:"build",bucket:"pass",run_id:"1",required:true}],
                codex_cycle:null, integration_round:1, findings:[],
                unanswered_thread_roots:[], settled_at:"2026-01-01T00:00:00Z",
                verdict:"clean",
                applied_dispositions:[{finding_id:"review-r1-codex-cli-9",
                                        disposition:$disp}]}}' \
        >"$out"
    node "$validator" envelope "$out" >/dev/null ||
        fail "#685 disposition fixture ($2) failed schema validation"
    printf '%s\n' "$out"
}

for disposition in decline file; do
    echo "==> #685(9): a DEFERRED finding ${disposition}d in applied_dispositions with no settlement fails"
    write_defaults
    write_deferred_adjudication
    disposition_result="$(write_disposition_result "unsettled-${disposition}" "$disposition")"
    run_gate --integrator-result "$disposition_result"
    assert_gate 1 fail deferred-unsettled
    grep -Fq 'review-r1-codex-cli-9' <<<"$gate_out" ||
        fail "#685(9) ${disposition}: gate did not name the unsettled finding: $gate_out"
done

# $1 settlement disposition, $2 reference type, $3 reference value. Writes a
# whole record rather than patching: write_defaults resets run.json via
# write_default_record, so every case here restates it in full.
write_record_with_settlement() {
    jq -cn --arg disp "$1" --arg reftype "$2" --arg refvalue "$3" --argjson transitions "$(lifecycle_transitions "" 1)" '
      {schema:2, run_id:"test-run", initiated_by:"human",
       started_at:"2026-01-01T00:00:00Z",
       stage_transitions:$transitions,
       interventions:[], outcome:null,
       pr:{number:493,url:"https://github.com/example/repo/pull/493"},
       evidence_comments:[],
       settlements:[{finding_id:"review-r1-codex-cli-9", disposition:$disp,
                     settled_at:"2026-01-01T00:13:00Z",
                     reference:{type:$reftype, value:$refvalue}}],
       promotion:null, evidence_registrations:[], outcome_transitions:[],
       pr_bindings:[{seq:0,prev_digest:"genesis",
         digest:"ec64b9703afdb8ec84d58495e89b4b11dc8c0a96720b330f649e0fe10a498ec1",
         number:493,url:"https://github.com/example/repo/pull/493",
         bound_at:"2026-01-01T00:00:00Z"}]}' >"${record_dir}/run.json"
}

echo "==> #685(9): the same decline, once settled in run.json with the SAME disposition, passes"
write_defaults
write_record_with_settlement decline comment_id 9001
write_deferred_adjudication
disposition_result="$(write_disposition_result settled-decline decline)"
run_gate --integrator-result "$disposition_result"
assert_gate 0 pass ready

echo "==> #685(9): a settlement recording file where the pass applied decline is disposition-unsettled"
write_defaults
write_record_with_settlement file issue_number 9002
write_deferred_adjudication
run_gate --integrator-result "$disposition_result"
assert_gate 1 fail disposition-unsettled

# --- #2303: a confirmed P2 deferred past its round blocks the handoff check
# --- until it is fixed, declined with evidence, or filed as a follow-up issue.
echo "==> #2303: a deferred P2 with no settlement fails the handoff check"
write_defaults
write_deferred_adjudication
run_gate
assert_gate 1 fail deferred-unsettled
grep -Fq 'review-r1-codex-cli-9' <<<"$gate_out" ||
    fail "#2303: deferred-unsettled did not name the deferred P2: $gate_out"

echo "==> #2303: the same deferred P2, filed as a follow-up issue, passes the handoff check"
write_defaults
write_record_with_settlement file issue_number 9002
write_deferred_adjudication
run_gate
assert_gate 0 pass ready

# --- #685 criterion 7: every adjudicated round has a matching issue evidence
# --- marker, and a pr-destination marker does not substitute. The validator
# --- enforces this over a run record once it is promoted; this is the
# --- pre-promotion half, so an otherwise-clean PR cannot be promoted before
# --- the invariant holds (challenge round 3, confirmed). run_gate completes
# --- the markers for every other case, so these three opt out of that.
echo "==> #685(7): an adjudicated round with no issue evidence marker cannot promote"
write_defaults
write_deferred_adjudication
write_record_with_settlement decline comment_id 9001
skip_evidence_markers=1
disposition_result="$(write_disposition_result marker-missing decline)"
run_gate --integrator-result "$disposition_result"
skip_evidence_markers=0
assert_gate 1 fail evidence-marker-missing
grep -Fq 'review round 1' <<<"$gate_out" ||
    fail "#685(7): the gate did not name the unrecorded round: $gate_out"

echo "==> #685(7): a pr-destination marker for that round does not substitute"
write_defaults
write_deferred_adjudication
write_record_with_settlement decline comment_id 9001
add_evidence_marker review 1 pr
skip_evidence_markers=1
run_gate --integrator-result "$disposition_result"
skip_evidence_markers=0
assert_gate 1 fail evidence-marker-missing
grep -Fq 'never substitutes' <<<"$gate_out" ||
    fail "#685(7): the gate did not say a pr comment never substitutes: $gate_out"

echo "==> #685(7): the same round, once its issue evidence is recorded, promotes"
write_defaults
write_deferred_adjudication
write_record_with_settlement decline comment_id 9001
run_gate --integrator-result "$disposition_result"
assert_gate 0 pass ready

# --- #685 criterion 6: promotion.head equals the head of the final integrator
# --- result and its accepted-cycle reviewed commit; a stale integration pass
# --- cannot certify a newer promoted head. The envelope-head and
# --- accepted.reviewed_commit halves are proven elsewhere in this file; this
# --- is the record's own promotion entry, which was bound to nothing.
# $1 = the head the record claims it promoted (a promoted record is
# outcome: ready-for-review, which run.schema.json ties to a non-null
# promotion and a last stage_transitions entry of integration).
write_promoted_record() {
    jq -cn --arg head "$1" --argjson transitions "$(lifecycle_transitions ended)" '
      {schema:2, run_id:"test-run", initiated_by:"human",
       started_at:"2026-01-01T00:00:00Z",
       stage_transitions:$transitions,
       interventions:[], outcome:"ready-for-review",
       pr:{number:493,url:"https://github.com/example/repo/pull/493"},
       evidence_comments:[], settlements:[],
       promotion:{head:$head, promoted_at:"2026-01-01T02:00:00Z",
                  gate_fingerprint:"sha256:fingerprint"},
       evidence_registrations:[],
       outcome_transitions:[{seq:0,prev_digest:"genesis",
         digest:"9e521465a134c406ecae9a38eab52d859721d5c0307652016f2d02d0c5a96bcf",
         outcome:"ready-for-review", at:"2026-01-01T02:00:00Z"}],
       pr_bindings:[{seq:0,prev_digest:"genesis",
         digest:"ec64b9703afdb8ec84d58495e89b4b11dc8c0a96720b330f649e0fe10a498ec1",
         number:493,url:"https://github.com/example/repo/pull/493",
         bound_at:"2026-01-01T00:00:00Z"}]}' >"${record_dir}/run.json"
    rm -f "${record_dir}"/adjudications/*.json "${record_dir}"/passes/*.json
}

write_promoted_pr_view() {
    jq -cn --arg head "$head_sha" \
        '{state:"OPEN",isDraft:false,headRefOid:$head,
          reviewDecision:"REVIEW_REQUIRED",mergeStateStatus:"BLOCKED",
          headRefName:"feature-branch",baseRefName:"main",baseRefOid:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}' >"${fixtures}/pr-view.json"
}

echo "==> I1: promoted live checker findings fail, rather than leaving promotion indeterminate"
write_defaults
write_promoted_record "$head_sha"
write_promoted_pr_view
saved_gate="$gate"
gate="$recheck_gate"
export RECHECK_FAKE_EXIT=10
run_promoted --codex-recheck "$recheck_state" --integrator-result "$clean_recheck" --integration-cap 1
unset RECHECK_FAKE_EXIT
gate="$saved_gate"
assert_gate 1 fail codex-not-clean

echo "==> challenge-r3-codex-adversarial-1: a promoted PR with recorded Codex exit 19 is indeterminate"
write_defaults
write_promoted_record "$head_sha"
write_promoted_pr_view
stale_codex_result="$(write_integrator_result promoted-codex-asset-stale "$(codex_cycle_json 19)")"
run_promoted --integrator-result "$stale_codex_result" --integration-cap 1
assert_gate 2 indeterminate codex-asset-freshness-unknown
[[ "$gate_out" != *'"status":"fail"'* ]] ||
    fail "a stale recorded Codex result must never fail a promoted PR: $gate_out"

echo "==> challenge-r3-codex-adversarial-1: a promoted PR with recorded finder exit 19 is indeterminate"
write_defaults
write_promoted_record "$head_sha"
write_promoted_pr_view
stale_finder_result="$(write_finder_cycle_result promoted-finder-asset-stale 19)"
saved_gate="$gate"
gate="$recheck_gate"
export RECHECK_FAKE_EXIT=0
run_promoted --codex-recheck "$recheck_state" \
    --integrator-result "$stale_finder_result" --integration-cap 1
unset RECHECK_FAKE_EXIT
gate="$saved_gate"
assert_gate 2 indeterminate finder-asset-freshness-unknown
[[ "$gate_out" != *'"status":"fail"'* ]] ||
    fail "a stale recorded finder result must never fail a promoted PR: $gate_out"

echo "==> #685(6): promoted passes when run.json's promotion.head IS the gated head"
write_defaults
write_promoted_record "$head_sha"
write_promoted_pr_view
run_promoted
assert_gate 0 pass promoted

echo "==> #685(6): a promotion.head naming a different commit is promotion-head-mismatch"
write_defaults
write_promoted_record "$stale_head_sha"
write_promoted_pr_view
run_promoted
assert_gate 2 indeterminate promotion-head-mismatch

echo "==> #685(6): the same stale promotion.head is refused by check too, not only promoted"
write_defaults
write_promoted_record "$stale_head_sha"
run_gate
assert_gate 2 indeterminate promotion-head-mismatch

# --- #685 criterion 4: integration -> implement -> integration loops are
# --- counted against [rounds.<policy>].remediation; exceeding it is capped
# --- with escalation, and code-changing integration dispositions past the cap
# --- are rejected. --remediation-cap is what supplies the resolved value.
# $1 = number of integration entries in stage_transitions

echo "==> #685(4): remediation loops within --remediation-cap pass"
write_defaults
write_record_with_integration_entries 2
run_gate --remediation-cap 3
assert_gate 0 pass ready

echo "==> #685(4): remediation loops exceeding --remediation-cap fail as remediation-capped"
write_defaults
write_record_with_integration_entries 2
run_gate --remediation-cap 1
assert_gate 1 fail remediation-capped

echo "==> #685(4): omitting --remediation-cap is a usage error, never a skipped check"
write_defaults
write_record_with_integration_entries 2
set +e
missing_cap_out="$("$watchdog_bin" -k 5 "$watchdog_sec" "$gate" check \
    --repo example/repo --pr 493 --head "$head_sha" --record "$record_dir" \
    --integrator-result "${fixtures}/integrator-result-disabled.json" \
    --integration-cap 0 2>&1)"
missing_cap_rc=$?
set -e
[ "$missing_cap_rc" -eq 2 ] ||
    fail "#685(4): omitting --remediation-cap should exit 2, got $missing_cap_rc: $missing_cap_out"

# A record that is exactly AT one remediation loop (two integration entries)
# and carries a settlement for the deferred finding, so the cases below turn
# only on the disposition the gated pass applies.
# $1 settlement disposition, $2 reference type, $3 reference value.
write_at_cap_record() {
    jq -cn --arg disp "$1" --arg reftype "$2" --arg refvalue "$3" '
      {schema:2, run_id:"test-run", initiated_by:"human",
       started_at:"2026-01-01T00:00:00Z",
       # Exactly one remediation loop, on the full lifecycle path — review
       # included, because a record that adjudicates a review round must
       # record having been in review (checkEvidenceMarkerStageVisited).
       stage_transitions:[
         {stage:"kickoff",entered_at:"2026-01-01T00:00:00Z",exit:"claimed"},
         {stage:"claim",entered_at:"2026-01-01T00:01:00Z",exit:"planned"},
         {stage:"plan",entered_at:"2026-01-01T00:02:00Z",exit:"briefed"},
         {stage:"implement",entered_at:"2026-01-01T00:03:00Z",exit:"verified"},
         {stage:"verify",entered_at:"2026-01-01T00:04:00Z",exit:"green"},
         {stage:"challenge",entered_at:"2026-01-01T00:05:00Z",exit:"converged"},
         {stage:"review",entered_at:"2026-01-01T00:06:00Z",exit:"converged"},
         {stage:"security",entered_at:"2026-01-01T00:07:00Z",exit:"clean"},
         {stage:"integration",entered_at:"2026-01-01T00:08:00Z",exit:"remediating"},
         {stage:"implement",entered_at:"2026-01-01T00:09:00Z",exit:"fixed"},
         {stage:"verify",entered_at:"2026-01-01T00:10:00Z",exit:"green"},
         {stage:"security",entered_at:"2026-01-01T00:11:00Z",exit:"clean"},
         {stage:"integration",entered_at:"2026-01-01T00:12:00Z"}],
       interventions:[], outcome:null,
       pr:{number:493,url:"https://github.com/example/repo/pull/493"},
       evidence_comments:[],
       settlements:[{finding_id:"review-r1-codex-cli-9", disposition:$disp,
                     settled_at:"2026-01-01T00:11:00Z",
                     reference:{type:$reftype, value:$refvalue}}],
       promotion:null, evidence_registrations:[], outcome_transitions:[],
       pr_bindings:[{seq:0,prev_digest:"genesis",
         digest:"ec64b9703afdb8ec84d58495e89b4b11dc8c0a96720b330f649e0fe10a498ec1",
         number:493,url:"https://github.com/example/repo/pull/493",
         bound_at:"2026-01-01T00:00:00Z"}]}' >"${record_dir}/run.json"
    node "$validator" run "${record_dir}/run.json" >/dev/null ||
        fail "#685(4) at-cap record fixture is not a valid run record"
}

# The regression that the criterion's "code-changing dispositions past the
# cap" clause invites and that must NOT happen (challenge round 1,
# confirmed): a run that spends its whole remediation budget converges with
# the fix that caused the final loop still listed in applied_dispositions —
# SKILL.md has the dispatched agent echo everything "accumulated so far this
# integration stage" onto the clean pass that closes the stage. Reading that
# as "a code change still needs applying" would refuse exactly the run that
# converged on budget.
echo "==> #685(4): AT the cap, a clean pass still echoing its historical fix converges"
write_defaults
write_at_cap_record fix sha "$head_sha"
write_deferred_adjudication
fix_result="$(write_disposition_result at-cap-fix fix)"
run_gate --integrator-result "$fix_result" --remediation-cap 1
assert_gate 0 pass ready

echo "==> #685(4): one loop OVER the cap fails whatever the dispositions say"
write_defaults
write_at_cap_record fix sha "$head_sha"
write_deferred_adjudication
run_gate --integrator-result "$fix_result" --remediation-cap 0
assert_gate 1 fail remediation-capped

# The round-indexed form of this bound (`loops >= the finding's own round`)
# was implemented at integrate cycle 2 and WITHDRAWN at cycle 3: a finding
# id's round segment is its pass's `integration_round`, which counts passes
# rather than rounds, so a finding first raised by pass 2 and fixed by the
# first fix push has one legitimate loop and the round-indexed bound rejected
# it forever. Its two cases are deleted with it rather than left asserting a
# property the gate no longer has. The residual it reached for — one loop
# covering several later code-changing cycles — needs per-finding loop
# attribution the record does not carry, and is filed as
# harmon-devkit#808.

echo "==> #685(4): a non-integer --remediation-cap is a usage error, never silently ignored"
write_defaults
write_default_record
set +e
bad_cap_out="$("$watchdog_bin" -k 5 "$watchdog_sec" "$gate" check \
    --repo example/repo --pr 493 --head "$head_sha" --record "$record_dir" \
    --integrator-result "${fixtures}/integrator-result-disabled.json" \
    --integration-cap 0 --remediation-cap not-a-number 2>&1)"
bad_cap_rc=$?
set -e
[ "$bad_cap_rc" -eq 2 ] ||
    fail "#685(4): a malformed --remediation-cap should exit 2, got $bad_cap_rc: $bad_cap_out"
grep -Fq -- '--remediation-cap must be a non-negative integer' <<<"$bad_cap_out" ||
    fail "#685(4): malformed --remediation-cap did not name the flag: $bad_cap_out"

# --- #685 criterion 5: codex_cycle.cycle <= [rounds].integration; cap 0 =>
# --- null cycle; a clean verdict with a null cycle under a positive cap is
# --- not clean. The five `check`-mode cases above cover all three clauses;
# --- this pins that `promoted` — the mode the connector-flip reconcile path
# --- uses — waives none of them just because the PR is already promoted.
echo "==> #685(5): promoted refuses a null codex_cycle under a positive --integration-cap too"
write_defaults
write_default_record
jq -cn --arg head "$head_sha" \
    '{state:"OPEN",isDraft:false,headRefOid:$head,
      reviewDecision:"REVIEW_REQUIRED",mergeStateStatus:"BLOCKED",
      headRefName:"feature-branch",baseRefName:"main",baseRefOid:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}' >"${fixtures}/pr-view.json"
run_promoted --integration-cap 3
assert_gate 2 indeterminate codex-cap-mismatch

echo "==> a CHANGES_REQUESTED review landing mid-gate fails on the final re-read"
write_defaults
jq -cn --arg head "$head_sha" \
    '{state:"OPEN",isDraft:true,headRefOid:$head,
      reviewDecision:"CHANGES_REQUESTED",mergeStateStatus:"BLOCKED",baseRefName:"main",baseRefOid:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}' \
    >"${fixtures}/pr-view-second.json"
run_gate
assert_gate 1 fail changes-requested

echo "==> a DIRTY merge state arising mid-gate fails on the final re-read"
write_defaults
jq -cn --arg head "$head_sha" \
    '{state:"OPEN",isDraft:true,headRefOid:$head,
      reviewDecision:"REVIEW_REQUIRED",mergeStateStatus:"DIRTY",baseRefName:"main",baseRefOid:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}' \
    >"${fixtures}/pr-view-second.json"
run_gate
assert_gate 1 fail merge-state-dirty

echo "==> a body edit after fingerprinting fails on the final re-read"
write_defaults
final_body="$(printf 'What/why prose edited after fingerprinting.\n\n## Verification\n\n- task verify\n')"
jq -cn --arg head "$head_sha" \
    '{state:"OPEN",isDraft:true,headRefOid:$head,
      reviewDecision:"REVIEW_REQUIRED",mergeStateStatus:"BLOCKED",
      headRefName:"feature-branch",baseRefName:"main",baseRefOid:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}' \
    >"${fixtures}/pr-view-third.json"
jq -cn --arg body "$final_body" \
    '{body:$body,closingIssuesReferences:[]}' \
    >"${fixtures}/second-closing-view.json"
run_gate
assert_gate 1 fail content-moved

echo "==> the fingerprint is double-read: gated evaluation plus a fresh compare"
write_defaults
run_gate
assert_gate 0 pass ready
pr_object_fetches="$(grep -cxF 'api repos/example/repo/pulls/493' "$log")"
[ "$pr_object_fetches" -eq 2 ] ||
    fail "expected exactly two PR-object fetches (the gated body, then the fresh compare), saw $pr_object_fetches"

echo "==> a body edit mid-gate fails as content-moved, never laundered into a pass"
write_defaults
edited_body="$(printf 'What/why prose, edited after the gate read it.\n\n## Verification\n\n- task verify\n')"
jq -cn --arg head "$head_sha" --arg body "$edited_body" \
    '{number:493,title:"t",body:$body,head:{sha:$head},
      user:{id:4242,login:"pr-author"}}' >"${fixtures}/second-pr.json"
run_gate
assert_gate 1 fail content-moved
grep -Fq 'PR-title/body' <<<"$gate_out" ||
    fail "content-moved did not name the changed surface: $gate_out"

echo "==> a top-level comment landing mid-gate fails as content-moved"
write_defaults
jq -cn '[[{id:70,user:{login:"reviewer-bot"},body:"a late finding",
           updated_at:"2026-08-01T03:00:00Z"}]]' \
    >"${fixtures}/second-top.pages.json"
run_gate
assert_gate 1 fail content-moved
grep -Fq 'top-level-comments' <<<"$gate_out" ||
    fail "content-moved did not name the changed surface: $gate_out"

echo "==> a check turning red mid-gate fails on the final re-evaluation"
write_defaults
# The same required context is green on entry and red on the second read.
printf '%s\n' '[[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"late-red","integration_id":null}]}}]]' >"${fixtures}/rules.pages.json"
jq -cn '[{total_count:1,check_runs:[
    {name:"late-red",status:"completed",conclusion:"success"}]}]' \
    >"${fixtures}/check-runs.pages.json"
jq -cn '[{total_count:1,check_runs:[
    {name:"late-red",status:"completed",conclusion:"failure"}]}]' \
    >"${fixtures}/second-check-runs.pages.json"
run_gate
assert_gate 1 fail checks-failing
grep -Fq 'late-red' <<<"$gate_out" ||
    fail "the final re-evaluation did not name the late-failing check: $gate_out"

echo "==> without GNU timeout the gate still runs, loudly unbounded"
write_defaults
clean_result="$(write_integrator_result timeout-fallback "$(codex_cycle_json 0)")"
persist_gated_result --integrator-result "$clean_result"
restricted_bin="${test_tmp}/restricted-bin"
mkdir -p "$restricted_bin"
# node, git, and gitleaks are required now (node for schema validation, git
# because the record projections are derived from the checkout, gitleaks
# because render-dev-flow.mjs secret-scans every projection it
# renders, unconditionally, before printing it), on top of the original
# minimal toolset this fixture restricts PATH to. `rm` joined them with
# harmon-devkit#685, when the gate started materializing the run's
# known-finding-id universe in a temp file and cleaning it up in an EXIT
# trap. The trap now ends in `|| :` so a missing `rm` can no longer become
# the verdict the caller reads, but `rm` stays listed here deliberately:
# this fixture is about running under a minimal toolset, not about proving
# the cleanup degrades — the trap's own robustness is asserted just below.
# `mktemp` joined it for the same reason at challenge round 3, when that temp
# file stopped being a predictable $$-derived path.
for tool in bash jq grep tr dirname cat node git gitleaks rm mktemp; do
    tool_path="$(command -v "$tool")" ||
        fail "missing $tool for the no-timeout fixture"
    ln -s "$tool_path" "${restricted_bin}/$tool"
done
for hasher in sha256sum shasum; do
    hasher_path="$(command -v "$hasher" 2>/dev/null || true)"
    [ -z "$hasher_path" ] || ln -s "$hasher_path" "${restricted_bin}/$hasher"
done
ln -s "${bin_dir}/gh" "${restricted_bin}/gh"
add_disclosure
# $recheck_gate (not $gate) and RECHECK_FAKE_EXIT=0: codex_cycle here is
# exit_code 0, so recheck_codex_freshness runs and needs its fake checker
# sibling to confirm clean — see run_gate_recheck_clean's comment above. The
# fake stub is #!/bin/sh with no external calls, so it execs fine under this
# restricted PATH too.
set +e
gate_out="$("$watchdog_bin" -k 5 "$watchdog_sec" env PATH="$restricted_bin" RECHECK_FAKE_EXIT=0 \
    "$recheck_gate" check --repo example/repo --pr 493 --head "$head_sha" \
    --record "$record_dir" --integrator-result "$clean_result" \
    --integration-cap 1 --remediation-cap 4 --codex-recheck "$recheck_state" 2>&1)"
gate_rc=$?
set -e
check_watchdog "$gate_rc" no-timeout-fallback "$gate_out"
assert_gate 0 pass ready
if [[ "$gate_out" == *"command not found"* ]]; then
    fail "minimal-toolset gate invoked an unavailable command: $gate_out"
fi
grep -Fq 'no GNU timeout' <<<"$gate_out" ||
    fail "the timeout fallback must warn that calls are unbounded: $gate_out"

echo "==> #685: a cleanup that cannot run never becomes the verdict"
# The gate's verdict IS its exit code, so its EXIT trap must not be able to
# change it. Drop `rm` from the restricted toolset and the same green run
# must still report pass/0 rather than the trap's own failure — this fixture
# reproduced exactly that as a bare 127 while the trap lacked its `|| :`.
rm -f "${restricted_bin}/rm"
set +e
gate_out="$("$watchdog_bin" -k 5 "$watchdog_sec" env PATH="$restricted_bin" RECHECK_FAKE_EXIT=0 \
    "$recheck_gate" check --repo example/repo --pr 493 --head "$head_sha" \
    --record "$record_dir" --integrator-result "$clean_result" \
    --integration-cap 1 --remediation-cap 4 --codex-recheck "$recheck_state" 2>&1)"
gate_rc=$?
set -e
check_watchdog "$gate_rc" no-rm-fallback "$gate_out"
assert_gate 0 pass ready

nondraft_pr_view() {
    jq -cn --arg head "$head_sha" \
        '{state:"OPEN",isDraft:false,headRefOid:$head,
          reviewDecision:"REVIEW_REQUIRED",mergeStateStatus:"BLOCKED",
          headRefName:"feature-branch",baseRefName:"main",baseRefOid:"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"}' \
        >"${fixtures}/pr-view.json"
}

echo "==> promoted passes a green already-promoted PR (check refuses the same PR)"
write_defaults
nondraft_pr_view
run_promoted
assert_gate 0 pass promoted
write_defaults
nondraft_pr_view
run_gate
assert_gate 1 fail pr-not-draft

echo "==> promoted still fails red checks on an already-promoted PR"
write_defaults
nondraft_pr_view
jq -cn '[{total_count:1,check_runs:[
    {name:"lint",status:"completed",conclusion:"failure"}]}]' \
    >"${fixtures}/check-runs.pages.json"
run_promoted
assert_gate 1 fail checks-failing

echo "==> promoted refuses a draft target — there is no promotion to promoted"
write_defaults
run_promoted
assert_gate 1 fail pr-draft

echo "==> --record, either evidence input, and both caps are required"
write_defaults
clean_result="$(write_integrator_result skip-check "$(codex_cycle_json 0)")"
set +e
usage_out="$("$gate" check --repo example/repo --pr 493 --head "$head_sha" 2>&1)"
usage_rc=$?
set -e
[ "$usage_rc" -eq 2 ] ||
    fail "omitting --record and both evidence inputs should exit 2, got $usage_rc: $usage_out"
set +e
no_record_out="$("$gate" check --repo example/repo --pr 493 --head "$head_sha" \
    --integrator-result "$clean_result" --integration-cap 1 --remediation-cap 4 2>&1)"
no_record_rc=$?
set -e
[ "$no_record_rc" -eq 2 ] ||
    fail "omitting --record alone should exit 2, got $no_record_rc: $no_record_out"
set +e
no_result_out="$("$gate" check --repo example/repo --pr 493 --head "$head_sha" \
    --record "$record_dir" --integration-cap 1 --remediation-cap 4 2>&1)"
no_result_rc=$?
set -e
[ "$no_result_rc" -eq 2 ] ||
    fail "omitting both --integrator-result and --codex-recheck should exit 2, got $no_result_rc: $no_result_out"
set +e
no_cap_out="$("$gate" check --repo example/repo --pr 493 --head "$head_sha" \
    --record "$record_dir" --integrator-result "$clean_result" --remediation-cap 4 2>&1)"
no_cap_rc=$?
set -e
[ "$no_cap_rc" -eq 2 ] ||
    fail "omitting --integration-cap alone should exit 2, got $no_cap_rc: $no_cap_out"
set +e
no_remediation_out="$("$gate" check --repo example/repo --pr 493 --head "$head_sha" \
    --record "$record_dir" --integrator-result "$clean_result" --integration-cap 1 2>&1)"
no_remediation_rc=$?
set -e
[ "$no_remediation_rc" -eq 2 ] ||
    fail "omitting --remediation-cap alone should exit 2, got $no_remediation_rc: $no_remediation_out"

echo "==> a short --head is a usage error, exit 2"
write_defaults
clean_result="$(write_integrator_result short-head "$(codex_cycle_json 0)")"
set +e
short_out="$("$gate" check --repo example/repo --pr 493 --head abc123 \
    --record "$record_dir" --integrator-result "$clean_result" \
    --integration-cap 1 --remediation-cap 4 2>&1)"
short_rc=$?
set -e
[ "$short_rc" -eq 2 ] ||
    fail "a short --head should exit 2, got $short_rc: $short_out"

# ---------------------------------- gh-ro ----------------------------------

refuse_case() {
    label=$1
    shift
    set +e
    ro_out="$("$ghro" "$@" 2>&1)"
    ro_rc=$?
    set -e
    [ "$ro_rc" -eq 2 ] ||
        fail "gh-ro $label: expected refusal rc 2, got $ro_rc: $ro_out"
    grep -Fq 'refused' <<<"$ro_out" ||
        fail "gh-ro $label: refusal did not say refused: $ro_out"
    if grep -q '^api ' "$log"; then
        fail "gh-ro $label: a refused invocation still reached gh: $(cat "$log")"
    fi
}

echo "==> gh-ro refuses every mutation-capable argument"
write_defaults
refuse_case "-X POST" repos/example/repo/issues/493/comments -X POST
refuse_case "--method DELETE" repos/example/repo/issues/comments/1 --method DELETE
refuse_case "--method=PATCH" repos/example/repo/pulls/493 --method=PATCH
refuse_case "-f body" repos/example/repo/issues/493/comments -f body=hi
refuse_case "--field" repos/example/repo/issues/493/comments --field body=hi
refuse_case "-F body" repos/example/repo/issues/493/comments -F body=@file
refuse_case "--raw-field" repos/example/repo/issues/493/comments --raw-field body=hi
refuse_case "--input" repos/example/repo/issues/493/comments --input payload.json
refuse_case "--hostname" repos/example/repo/pulls/493 --hostname ghe.example
refuse_case "--header" repos/example/repo/pulls/493 -H 'Accept: application/vnd.github+json'
refuse_case "unknown flag" repos/example/repo/pulls/493 --verbose
refuse_case "attached -XGET" repos/example/repo/pulls/493 -XGET
refuse_case "graphql" graphql -f query=x
refuse_case "graphql alone" graphql
refuse_case "/graphql" /graphql
refuse_case "GraphQL case" GraphQL
refuse_case "absolute https URL" https://api.github.com/repos/example/repo/pulls/493
refuse_case "absolute http URL" http://127.0.0.1/latest/meta-data
refuse_case "two endpoints" repos/a/b/pulls/1 repos/a/b/pulls/2
refuse_case "no endpoint" --paginate
refuse_case "trailing -X without value" repos/a/b/pulls/1 -X

echo "==> gh-ro forwards a vetted read and pins --method GET exactly once"
write_defaults
printf '0\n' >"${fixtures}/ro-exit"
"$ghro" repos/example/repo/pulls/493/comments --paginate --slurp --jq '.[0]' \
    >/dev/null
grep -Fxq 'api --method GET --paginate --slurp --jq .[0] repos/example/repo/pulls/493/comments' "$log" ||
    fail "gh-ro forwarded unexpected arguments: $(cat "$log")"

echo "==> gh-ro accepts an explicit GET without duplicating the method flag"
write_defaults
printf '0\n' >"${fixtures}/ro-exit"
"$ghro" user --jq .login -X GET >/dev/null
grep -Fxq 'api --method GET --jq .login user' "$log" ||
    fail "gh-ro -X GET handling forwarded unexpected arguments: $(cat "$log")"
write_defaults
printf '0\n' >"${fixtures}/ro-exit"
"$ghro" user --method=GET >/dev/null
grep -Fxq 'api --method GET user' "$log" ||
    fail "gh-ro --method=GET handling forwarded unexpected arguments: $(cat "$log")"

echo "==> gh-ro propagates gh's own exit code"
write_defaults
printf '7\n' >"${fixtures}/ro-exit"
set +e
"$ghro" repos/example/repo/pulls/493/comments --paginate >/dev/null 2>&1
ro_rc=$?
set -e
[ "$ro_rc" -eq 7 ] ||
    fail "gh-ro should propagate gh's exit 7, got $ro_rc"

# ------------------------------ gh-write-broker -----------------------------

wb_refuse_case() {
    label=$1
    shift
    set +e
    wb_out="$("$ghwb" "$@" 2>&1)"
    wb_rc=$?
    set -e
    [ "$wb_rc" -eq 2 ] ||
        fail "gh-write-broker $label: expected refusal rc 2, got $wb_rc: $wb_out"
    grep -qE 'refused|Usage:' <<<"$wb_out" ||
        fail "gh-write-broker $label: refusal did not say refused or print usage: $wb_out"
    if grep -q '^api ' "$log"; then
        fail "gh-write-broker $label: a refused invocation still reached gh: $(cat "$log")"
    fi
}

echo "==> gh-write-broker refuses a malformed or mismatched call before reaching gh"
write_defaults
reply_body="${fixtures}/reply-body.txt"
printf 'exact reply text' >"$reply_body"
empty_body="${fixtures}/empty-body.txt"
: >"$empty_body"
wb_refuse_case "trigger with --comment-id" trigger --repo example/repo --pr 493 --comment-id 900
wb_refuse_case "trigger with --body-file" trigger --repo example/repo --pr 493 --body-file "$reply_body"
wb_refuse_case "reply missing --comment-id" reply --repo example/repo --pr 493 --body-file "$reply_body"
wb_refuse_case "reply missing --body-file" reply --repo example/repo --pr 493 --comment-id 900
wb_refuse_case "reply with nonexistent --body-file" reply --repo example/repo --pr 493 --comment-id 900 --body-file "${fixtures}/does-not-exist.txt"
wb_refuse_case "reply with empty --body-file" reply --repo example/repo --pr 493 --comment-id 900 --body-file "$empty_body"
wb_refuse_case "reply with non-numeric --comment-id" reply --repo example/repo --pr 493 --comment-id abc --body-file "$reply_body"
wb_refuse_case "top-level is not a recognized subcommand" top-level --repo example/repo --pr 493 --body-file "$reply_body"
wb_refuse_case "invalid repo" trigger --repo not-a-repo --pr 493
wb_refuse_case "invalid pr" trigger --repo example/repo --pr abc
wb_refuse_case "unknown subcommand" delete --repo example/repo --pr 493
wb_refuse_case "no subcommand"

# Copy only the broker under test and stub its sibling attach boundary. This
# checks the exact posted id and state handoff; the checker has its own suite.
broker_dir="${test_tmp}/broker-assets"
broker_repo="${test_tmp}/broker-repo"
mkdir -p "$broker_dir" "$broker_repo"
cp "$ghwb" "$broker_dir/gh-write-broker.sh"
cp "$ghro" "$broker_dir/gh-ro.sh"
git init -q "$broker_repo"
cat >"$broker_dir/check-codex-cloud-review.sh" <<'ATTACH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$GH_FIXTURES/broker-attach.log"
[ "$1" = attach ] && [ "$2" = --state ] && [ "$4" = --trigger-id ]
[ ! -f "$GH_FIXTURES/broker-attach-fail" ] || exit 7
jq --arg id "$5" '.phase = "attached" | .trigger_comment_id = $id' "$3" >"$3.tmp"
mv "$3.tmp" "$3"
ATTACH
chmod +x "$broker_dir/check-codex-cloud-review.sh"
broker_state="$(git -C "$broker_repo" rev-parse --git-path integrate-codex/example/repo/493.json)"
broker_state="$broker_repo/$broker_state"
mkdir -p "$(dirname "$broker_state")"

broker_defaults() {
    write_defaults
    : >"$fixtures/broker-mode"
    rm -f "$fixtures/broker-post-exit" "$fixtures/broker-attach-fail"
    rm -f "$fixtures/broker-actor-id" "$fixtures/broker-pr-after-scan.json"
    : >"$fixtures/broker-attach.log"
    printf '[[]]\n' >"$fixtures/broker-comments.json"
    jq -n --arg head "$head_sha" \
        '{phase:"reserved",repo:"example/repo",pr:493,head:$head,reservation_id:"0123456789abcdef0123456789abcdef",
          reserved_at:"2026-10-09T00:00:00Z"}' >"$broker_state"
    jq -n --arg head "$head_sha" \
        '{state:"OPEN",isDraft:true,headRefOid:$head}' >"$fixtures/broker-pr.json"
}

run_broker() {
    wb_rc=0
    wb_out="$(cd "$broker_repo" && "$broker_dir/gh-write-broker.sh" trigger \
        --repo example/repo --pr 493 2>&1)" || wb_rc=$?
}

broker_refused() {
    run_broker
    [ "$wb_rc" -eq 2 ] || fail "broker should refuse: $wb_rc: $wb_out"
    grep -Fq refused <<<"$wb_out" || fail "broker refusal missing: $wb_out"
    if grep -q '^api repos/' "$log"; then
        fail "refused broker posted: $(cat "$log")"
    fi
    [ ! -s "$fixtures/broker-attach.log" ] || fail "refused broker attached"
}

echo "==> gh-write-broker refuses a missing reservation without posting"
broker_defaults
rm "$broker_state"
broker_refused

echo "==> gh-write-broker refuses an attached cycle without double posting"
broker_defaults
jq '.phase = "attached"' "$broker_state" >"$broker_state.tmp"
mv "$broker_state.tmp" "$broker_state"
broker_refused

echo "==> gh-write-broker refuses a mismatched reservation or empty head"
for broker_filter in '.repo = "other/repo"' '.pr = 494' '.head = ""'; do
    broker_defaults
    jq "$broker_filter" "$broker_state" >"$broker_state.tmp"
    mv "$broker_state.tmp" "$broker_state"
    broker_refused
done

echo "==> gh-write-broker refuses PR drift, a non-draft, or a closed PR"
for broker_filter in '.headRefOid = "different"' '.isDraft = false' '.state = "CLOSED"'; do
    broker_defaults
    jq "$broker_filter" "$fixtures/broker-pr.json" >"$fixtures/broker-pr.json.tmp"
    mv "$fixtures/broker-pr.json.tmp" "$fixtures/broker-pr.json"
    broker_refused
done

echo "==> gh-write-broker refuses head drift or promotion during the comment scan"
for broker_filter in '.headRefOid = "different"' '.isDraft = false'; do
    broker_defaults
    jq "$broker_filter" "$fixtures/broker-pr.json" >"$fixtures/broker-pr-after-scan.json"
    broker_refused
    tail -n 1 "$log" | grep -F 'pr view 493' >/dev/null || fail "broker did not re-read the PR after scanning"
done

echo "==> gh-write-broker refuses a nonnumeric actor id"
broker_defaults
printf 'not-a-number\n' >"$fixtures/broker-actor-id"
broker_refused
grep -Fq 'invalid authenticated actor id' <<<"$wb_out" || fail "invalid actor id was not refused"

echo "==> gh-write-broker posts when the paginated comment result is empty"
broker_defaults
printf '[]\n' >"$fixtures/broker-comments.json"
run_broker
[ "$wb_rc" -eq 0 ] && [ "$wb_out" = 9001 ] || fail "empty comment result did not post: $wb_rc: $wb_out"
[ "$(grep -c '^api repos/' "$log")" -eq 1 ] || fail "empty comment result did not post once"

echo "==> gh-write-broker posts once and immediately attaches the printed id"
broker_defaults
run_broker
[ "$wb_rc" -eq 0 ] && [ "$wb_out" = 9001 ] || fail "broker happy path: $wb_rc: $wb_out"
[ "$(grep -c '^api repos/' "$log")" -eq 1 ] || fail "broker did not post once"
grep -Fxq "api repos/example/repo/issues/493/comments -f body=@codex review --jq .id" "$log" ||
    fail "gh-write-broker trigger forwarded unexpected arguments: $(cat "$log")"
broker_reservation_id=$(jq -er '.reservation_id | select(type == "string" and test("^[0-9a-f]{32}$"))' "$broker_state") ||
    fail "broker did not retain a reservation identity"
grep -Fxq "attach --state .git/integrate-codex/example/repo/493.json --trigger-id 9001 --reservation-id $broker_reservation_id" \
    "$fixtures/broker-attach.log" || fail "broker did not attach the posted id"
jq -e '.phase == "attached" and .trigger_comment_id == "9001"' "$broker_state" >/dev/null ||
    fail "broker state did not end attached"
: >"$log"
: >"$fixtures/broker-attach.log"
broker_refused
[ ! -s "$log" ] || fail "repeated broker posted again"

echo "==> gh-write-broker reports the posted id if attach fails"
broker_defaults
: >"$fixtures/broker-attach-fail"
run_broker
[ "$wb_rc" -eq 3 ] || fail "broker attach failure should exit 3: $wb_rc"
grep -Fq 'trigger comment 9001 exists but attach failed' <<<"$wb_out" ||
    fail "broker attach failure lost the posted id: $wb_out"
[ "$(grep -c '^api repos/' "$log")" -eq 1 ] || fail "attach failure posted more than once"
jq -e '.phase == "reserved"' "$broker_state" >/dev/null || fail "failed attach changed phase"

echo "==> gh-write-broker re-run adopts after a failed attach without another post"
rm "$fixtures/broker-attach-fail"
run_broker
[ "$wb_rc" -eq 0 ] && [ "$wb_out" = 9001 ] || fail "broker failed adoption retry: $wb_rc: $wb_out"
[ "$(grep -c '^api repos/' "$log")" -eq 1 ] || fail "retry posted a second trigger"
jq -e '.phase == "attached" and .trigger_comment_id == "9001"' "$broker_state" >/dev/null ||
    fail "retry did not attach the existing trigger"

echo "==> gh-write-broker adopts one matching post-reservation actor trigger"
broker_defaults
jq -n --arg body "@codex review" '
    [[{id:8001,body:("  " + $body + "\n"),created_at:"2026-10-09T00:00:00Z",user:{id:77}}]]
' >"$fixtures/broker-comments.json"
run_broker
[ "$wb_rc" -eq 0 ] && [ "$wb_out" = 8001 ] || fail "broker did not adopt existing trigger: $wb_rc: $wb_out"
if grep -q '^api repos/' "$log"; then
    fail "adoption posted another trigger"
fi
jq -e '.phase == "attached" and .trigger_comment_id == "8001"' "$broker_state" >/dev/null ||
    fail "adoption attached the wrong id"

echo "==> gh-write-broker ignores another actor or a pre-reservation trigger"
for broker_filter in '.[0][0].user.id = 78' '.[0][0].created_at = "2026-10-08T23:59:59Z"'; do
    broker_defaults
    jq -n --arg body "@codex review" '
        [[{id:8001,body:$body,created_at:"2026-10-09T00:00:00Z",user:{id:77}}]]
    ' | jq "$broker_filter" >"$fixtures/broker-comments.json"
    run_broker
    [ "$wb_rc" -eq 0 ] && [ "$wb_out" = 9001 ] || fail "broker adopted an ineligible trigger: $wb_rc: $wb_out"
    [ "$(grep -c '^api repos/' "$log")" -eq 1 ] || fail "ignored trigger prevented posting"
done

echo "==> gh-write-broker refuses two matching comments across paginated pages"
broker_defaults
jq -n --arg body "@codex review" '
    [[{id:8001,body:$body,created_at:"2026-10-09T00:00:00Z",user:{id:77}}],
     [{id:8002,body:$body,created_at:"2026-10-09T00:00:01Z",user:{id:77}}]]
' >"$fixtures/broker-comments.json"
broker_refused
grep -Fq anomaly <<<"$wb_out" || fail "multiple triggers did not report an anomaly"

echo "==> gh-write-broker propagates the post exit without attaching"
broker_defaults
printf '7\n' >"$fixtures/broker-post-exit"
run_broker
[ "$wb_rc" -eq 7 ] || fail "broker lost post exit: $wb_rc"
[ ! -s "$fixtures/broker-attach.log" ] || fail "failed post still attached"
rm -f "$fixtures/broker-mode"

echo "==> gh-write-broker reply posts exactly the given file to exactly that comment's replies"
write_defaults
printf '0\n' >"${fixtures}/ro-exit"
"$ghwb" reply --repo example/repo --pr 493 --comment-id 900 --body-file "$reply_body" >/dev/null
grep -Fxq "api repos/example/repo/pulls/493/comments/900/replies -F body=@${reply_body}" "$log" ||
    fail "gh-write-broker reply forwarded unexpected arguments: $(cat "$log")"

echo "==> gh-write-broker propagates gh's own exit code"
write_defaults
printf '7\n' >"${fixtures}/ro-exit"
set +e
"$ghwb" reply --repo example/repo --pr 493 --comment-id 900 --body-file "$reply_body" >/dev/null 2>&1
wb_rc=$?
set -e
[ "$wb_rc" -eq 7 ] ||
    fail "gh-write-broker should propagate gh's exit 7, got $wb_rc"

# harmon-init#752: a CARRIED cycle is the one result shape claiming that no
# reviewer ever read the gated head. The gate cannot re-derive the patch
# identity itself — that is the checker's job, and --codex-recheck is what
# runs it — but it can refuse a claim with nothing durable behind it, which is
# the same integrity rule the charged/exempt split answers to.
carried_origin=0a1b2c3d4e5f60718293a4b5c6d7e8f900112233
carried_id=fedcba9876543210fedcba9876543210fedcba98

# The carry record, as BOTH the result discloses it and the checker state
# records it — one definition, because challenge round 2 made the gate compare
# them as whole objects rather than field by field, and two definitions here
# would let this suite pass a mismatch the gate is supposed to catch.
# $1 origin head, $2 change id, $3 attested head
carried_record_json() {
    jq -cn --arg origin "$1" --arg id "$2" --arg attests "$3" '{
        origin_head: $origin,
        attests_head: $attests,
        from_head: $origin,
        base_sha: "99887766554433221100998877665544332211aa",
        change_id: $id,
        algorithm: "git-diff-digest/three-dot/v1",
        generation: 1,
        carried_at: "2026-09-22T12:00:00Z"
      }'
}

# $1 origin head, $2 change id
carried_cycle_json() {
    jq -c --arg origin "$1" \
        --argjson carried "$(carried_record_json "$1" "$2" "$head_sha")" '
      .accepted.reviewed_commit = $origin |
      .carried = $carried' <<<"$(codex_cycle_json 0)"
}

echo "==> R5: a carried single charged cycle remains checker-only eligible"
write_checker_defaults
jq --arg o "$carried_origin" \
    --argjson carry "$(carried_record_json "$carried_origin" "$carried_id" "$head_sha" |
        jq -c 'del(.origin_head)')" \
    '.head = $o | .carry = $carry' "$recheck_state" >"${recheck_state}.next"
mv "${recheck_state}.next" "$recheck_state"
run_checker_gate
assert_gate 0 pass ready

echo "==> #1928: settled review history disables checker-only fast path even on a clean carried state"
jq '.interventions += [{kind:"other",at:"2026-09-22T12:00:00Z",note:"integration-review-authority v1 settle sha256=1111111111111111111111111111111111111111111111111111111111111111 [ruling dev-flow-v2/runs/run-1/rulings/1111111111111111111111111111111111111111111111111111111111111111 sha256=1111111111111111111111111111111111111111111111111111111111111111]"}]' \
    "${record_dir}/run.json" >"${record_dir}/run.json.next"
mv "${record_dir}/run.json.next" "${record_dir}/run.json"
run_checker_gate
assert_gate 2 indeterminate checker-fast-path-unavailable

echo "==> a carried verdict the checker state corroborates passes"
write_defaults
jq --arg o "$carried_origin" \
    --argjson carry "$(carried_record_json "$carried_origin" "$carried_id" "$head_sha" |
        jq -c 'del(.origin_head)')" \
    '.head = $o | .carry = $carry' "$recheck_state" >"${recheck_state}.next"
mv "${recheck_state}.next" "$recheck_state"
carried_result="$(write_integrator_result carried-ok "$(carried_cycle_json "$carried_origin" "$carried_id")")"
run_gate_recheck_clean --integrator-result "$carried_result" \
    --integration-cap 2 --integration-exempt-cap 2
assert_gate 0 pass ready

echo "==> #1602 r1: carry=fresh forbids a carried Codex review"
write_finder_policy '["codex-cloud"]' '[{"id":"codex-cloud","carry":"fresh"}]'
run_gate_recheck_clean --integrator-result "$carried_result" --integration-cap 2 --integration-exempt-cap 2
assert_gate 1 fail finder-capped

echo "==> #1602 r1: promoted catch-up requires a live carry from the promoted head"
write_finder_policy '["codex-cloud"]' '[]'
write_promoted_record "$carried_origin"
jq '.isDraft=false' "${fixtures}/pr-view.json" >"${fixtures}/promoted-view.json"
mv "${fixtures}/promoted-view.json" "${fixtures}/pr-view.json"
saved_gate="$gate"
gate="$recheck_gate"
run_promoted --integrator-result "$carried_result" --integration-cap 2 --integration-exempt-cap 2 --codex-recheck "$recheck_state"
assert_gate 0 pass promoted
# A terminal promoted record retains the OLD pass. Prove that no record
# rewrite or new integration pass is needed for the carry-only re-check.
jq --arg old "$carried_origin" '.head=$old | .payload.codex_cycle.head=$old |
  del(.payload.codex_cycle.carried)' "$carried_result" >"${fixtures}/promoted-original-result.json"
cp "${fixtures}/promoted-original-result.json" "${record_dir}/passes/integration-r1-codex-cloud.json"
record_before="$(cat "${record_dir}/passes/integration-r1-codex-cloud.json")"
run_promoted --integrator-result "${fixtures}/promoted-original-result.json" --integration-cap 2 --integration-exempt-cap 2 --codex-recheck "$recheck_state"
assert_gate 0 pass promoted
# REPRO-H: the same identity survives A -> B -> C; from_head now names B.
jq '.carry.from_head="3333333333333333333333333333333333333333" | .carry.generation=2' "$recheck_state" >"${recheck_state}.next"
mv "${recheck_state}.next" "$recheck_state"
run_promoted --integrator-result "${fixtures}/promoted-original-result.json" --integration-cap 2 --integration-exempt-cap 2 --codex-recheck "$recheck_state"
assert_gate 0 pass promoted
export RECHECK_FAKE_EXIT=10
run_promoted --integrator-result "${fixtures}/promoted-original-result.json" --integration-cap 2 --integration-exempt-cap 2 --codex-recheck "$recheck_state"
assert_gate 1 fail codex-not-clean
unset RECHECK_FAKE_EXIT
[ "$(cat "${record_dir}/passes/integration-r1-codex-cloud.json")" = "$record_before" ] || fail "promoted carry mutated the terminal receipt"
cp "$carried_result" "${record_dir}/passes/integration-r1-codex-cloud.json"
# All other conditions still gate on the new head.
printf '%s\n' '[{"check_runs":[{"name":"build","status":"completed","conclusion":"failure"}]}]' >"${fixtures}/check-runs.pages.json"
run_promoted --integrator-result "$carried_result" --integration-cap 2 --integration-exempt-cap 2 --codex-recheck "$recheck_state"
assert_gate 1 fail checks-failing
printf '%s\n' '[{"check_runs":[{"name":"build","status":"completed","conclusion":"success"}]}]' >"${fixtures}/check-runs.pages.json"
jq --arg old "$stale_head_sha" '.promotion.head=$old' "${record_dir}/run.json" >"${fixtures}/run-promoted.json"
mv "${fixtures}/run-promoted.json" "${record_dir}/run.json"
run_promoted --integrator-result "$carried_result" --integration-cap 2 --integration-exempt-cap 2 --codex-recheck "$recheck_state"
assert_gate 2 indeterminate promotion-head-mismatch
# Promotion may itself have used a carry from the reviewed head. Its
# immutable receipt binds that intermediate head to the same identity.
promoted_intermediate=4444444444444444444444444444444444444444
write_promoted_record "$promoted_intermediate"
jq --arg promoted "$promoted_intermediate" '.head=$promoted |
  .payload.codex_cycle.head=$promoted |
  .payload.codex_cycle.carried.attests_head=$promoted' "$carried_result" >"${fixtures}/promoted-carried-receipt.json"
cp "${fixtures}/promoted-carried-receipt.json" "${record_dir}/passes/integration-r1-codex-cloud.json"
run_promoted --integrator-result "${fixtures}/promoted-carried-receipt.json" --integration-cap 2 --integration-exempt-cap 2 --codex-recheck "$recheck_state"
assert_gate 0 pass promoted
jq -c '{head,cycle:.payload.codex_cycle}' "${fixtures}/promoted-carried-receipt.json" >"${fixtures}/promotion-receipt.json"
# Isolate the production predicate: upstream schema checks also reject some
# mismatches, so a full-gate test alone would leave individual guards untested.
# Keep the quoted Python heredoc outside command substitution: Bash 3.2
# otherwise misparses the embedded quote pattern and expands later shell text.
python3 - "$gate" >"${fixtures}/promotion-receipt-predicate.jq" <<'PY'
from pathlib import Path
import sys
text = Path(sys.argv[1]).read_text()
start = '--argjson receipt "$promotion_receipt" \'\n'
end = '\' "$codex_recheck_state"'
assert text.count(start) == 1
predicate = text.split(start, 1)[1].split(end, 1)
assert len(predicate) == 2
print(predicate[0])
PY
carry_receipt_predicate="$(cat "${fixtures}/promotion-receipt-predicate.jq")"
promotion_receipt="$(cat "${fixtures}/promotion-receipt.json")"
jq -e --arg promoted "$promoted_intermediate" --arg head "$head_sha" \
    --argjson receipt "$promotion_receipt" "$carry_receipt_predicate" "$recheck_state" >/dev/null ||
    fail "valid multi-hop promotion receipt predicate failed"
for receipt_binding in origin_head attests_head head; do
    echo "==> #1602 r3: multi-hop receipt rejects mismatched $receipt_binding (M4d/M4e/M4f)"
    case "$receipt_binding" in
    origin_head) receipt_mutation='.cycle.carried.origin_head=$wrong' ;;
    attests_head) receipt_mutation='.cycle.carried.attests_head=$wrong' ;;
    head) receipt_mutation='.head=$wrong' ;;
    esac
    wrong_receipt="$(jq -c --arg wrong "$stale_head_sha" "$receipt_mutation" <<<"$promotion_receipt")"
    if jq -e --arg promoted "$promoted_intermediate" --arg head "$head_sha" \
        --argjson receipt "$wrong_receipt" "$carry_receipt_predicate" "$recheck_state" >/dev/null; then
        fail "multi-hop receipt accepted mismatched $receipt_binding"
    fi
done
jq '.carry.change_id="1111111111111111111111111111111111111111"' "$recheck_state" >"${recheck_state}.next"
mv "${recheck_state}.next" "$recheck_state"
run_promoted --integrator-result "${fixtures}/promoted-carried-receipt.json" --integration-cap 2 --integration-exempt-cap 2 --codex-recheck "$recheck_state"
assert_gate 2 indeterminate promotion-head-mismatch
gate="$saved_gate"

echo "==> a carried verdict with no --codex-recheck state is codex-carried-unproven"
# The advisory flag stops being advisory for exactly this shape: with no
# reviewer evidence for this head, the result's own say-so is all there is.
write_defaults
carried_result="$(write_integrator_result carried-no-state "$(carried_cycle_json "$carried_origin" "$carried_id")")"
run_gate --integrator-result "$carried_result" \
    --integration-cap 2 --integration-exempt-cap 2
assert_gate 2 indeterminate codex-carried-unproven

echo "==> a carried verdict the checker state does not record is codex-carried-unproven"
write_defaults
jq --arg h "$head_sha" 'del(.carry) | .head = $h' "$recheck_state" >"${recheck_state}.next"
mv "${recheck_state}.next" "$recheck_state"
carried_result="$(write_integrator_result carried-unrecorded "$(carried_cycle_json "$carried_origin" "$carried_id")")"
run_gate_recheck_clean --integrator-result "$carried_result" \
    --integration-cap 2 --integration-exempt-cap 2
assert_gate 2 indeterminate codex-carried-unproven

echo "==> a carried verdict whose identity disagrees with the state is codex-carried-unproven"
# The direction that matters: a producer naming a DIFFERENT proven change
# would otherwise have this head accepted on a verdict about other bytes.
write_defaults
jq --arg o "$carried_origin" \
    --argjson carry "$(carried_record_json "$carried_origin" "$carried_id" "$head_sha" |
        jq -c 'del(.origin_head)')" \
    '.head = $o | .carry = $carry' "$recheck_state" >"${recheck_state}.next"
mv "${recheck_state}.next" "$recheck_state"
carried_result="$(write_integrator_result carried-wrong-patch \
    "$(carried_cycle_json "$carried_origin" 1111111111111111111111111111111111111111)")"
run_gate_recheck_clean --integrator-result "$carried_result" \
    --integration-cap 2 --integration-exempt-cap 2
assert_gate 2 indeterminate codex-carried-unproven

echo "==> a carried record altered in ANY field is codex-carried-unproven"
# Challenge round 2, finding `challenge-r2-codex-adversarial-3` (confirmed P2):
# spot-checking two fields let a schema-valid result rewrite the rest of the
# provenance — `from_head`, `base_sha`, `generation`, `carried_at` — and still
# pass. The disclosure IS the record, so it is compared as one object; this
# case mutates a field nobody would think to check individually.
write_defaults
jq --arg o "$carried_origin" \
    --argjson carry "$(carried_record_json "$carried_origin" "$carried_id" "$head_sha" |
        jq -c 'del(.origin_head)')" \
    '.head = $o | .carry = $carry' "$recheck_state" >"${recheck_state}.next"
mv "${recheck_state}.next" "$recheck_state"
carried_result="$(write_integrator_result carried-altered-provenance \
    "$(jq -c '.carried.generation = 7' \
        <<<"$(carried_cycle_json "$carried_origin" "$carried_id")")")"
run_gate_recheck_clean --integrator-result "$carried_result" \
    --integration-cap 2 --integration-exempt-cap 2
assert_gate 2 indeterminate codex-carried-unproven

write_defaults
jq --arg h "$head_sha" 'del(.carry) | .head = $h' "$recheck_state" >"${recheck_state}.next"
mv "${recheck_state}.next" "$recheck_state"

# harmon-init#752. The checker suite grew this property test at
# harmon-init#1326's challenge round 3, after a flag was added to the inner assigning
# `case` and not the outer name allowlist. The same mistake was made in THIS
# script's gate on the same day — and the fix was replicated to one of the two
# sites, which is the shape the whole finding was about. So the property lives
# here too now: every flag the gate's own synopsis documents must parse.
echo "==> OMITTING the carried disclosure when the state attests this head is codex-carried-unproven"
# Challenge round 5, finding `challenge-r5-codex-adversarial-1` (confirmed P1):
# every carried check fired on the result CLAIMING a carry, so omitting the
# claim skipped all of them. The producer sets `accepted.reviewed_commit` to
# the envelope head — schema-valid, because without `carried` the ordinary
# head-agreement rule is satisfied — and the freshness recheck then accepts the
# very state that says this head was never reviewed. A disclosure that can be
# dropped discloses nothing, so the obligation runs in both directions.
write_defaults
jq --arg o "$carried_origin" \
    --argjson carry "$(carried_record_json "$carried_origin" "$carried_id" "$head_sha" |
        jq -c 'del(.origin_head)')" \
    '.head = $o | .carry = $carry' "$recheck_state" >"${recheck_state}.next"
mv "${recheck_state}.next" "$recheck_state"
# An ORDINARY-looking result: no `carried`, receipt naming the gated head.
undisclosed="$(write_integrator_result carried-undisclosed "$(codex_cycle_json 0)")"
node "$validator" envelope "$undisclosed" >/dev/null ||
    fail "the undisclosed-carry fixture must itself be schema-valid — the point is that the GATE refuses it, not the schema"
run_gate_recheck_clean --integrator-result "$undisclosed" \
    --integration-cap 2 --integration-exempt-cap 2
assert_gate 2 indeterminate codex-carried-unproven

echo "==> a non-codex finder claiming a carry is codex-carried-unproven"
# There is no carry mechanism for any finder but codex-cloud, and nothing
# durable records one, so the claim is unfounded by construction rather than
# merely unproven. The receipt validator's carve-out is schema-wide; this is
# where that breadth is closed.
write_defaults
jq --arg o "$carried_origin" \
    --argjson carry "$(carried_record_json "$carried_origin" "$carried_id" "$head_sha" |
        jq -c 'del(.origin_head)')" \
    '.head = $o | .carry = $carry' "$recheck_state" >"${recheck_state}.next"
mv "${recheck_state}.next" "$recheck_state"
carried_base="$(write_integrator_result carried-foreign-finder \
    "$(carried_cycle_json "$carried_origin" "$carried_id")")"
jq --arg origin "$carried_origin" \
    --argjson carried "$(carried_record_json "$carried_origin" "$carried_id" "$head_sha")" '
    .payload.finder_cycles = [{
      finder: "coderabbit-cloud", head: .head, cycle: 1, attempt: 1,
      trigger_comment_id: "9001", exit_code: 0,
      accepted: {surface: "review", id: "9002", reviewed_commit: $origin},
      carried: $carried}]' \
    "$carried_base" >"${fixtures}/integrator-result-carried-foreign-finder-fc.json"
# Integration cycle 3, finding `integration-r3-codex-cloud-2`: the SCHEMA now
# refuses a carry on any finder but codex-cloud, and the gate validates its
# input against that schema before reading a single finder entry. Assert the
# premise, then that the gate really does refuse the shape — through the
# validation it runs itself, not a check that could be deleted unnoticed.
if node "$validator" envelope \
    "${fixtures}/integrator-result-carried-foreign-finder-fc.json" >/dev/null 2>&1; then
    fail "the schema must refuse a carried verdict on a non-codex finder"
fi
run_gate_recheck_clean \
    --integrator-result "${fixtures}/integrator-result-carried-foreign-finder-fc.json" \
    --integration-cap 2 --integration-exempt-cap 2
assert_gate 2 indeterminate codex-indeterminate

write_defaults
jq --arg h "$head_sha" 'del(.carry) | .head = $h' "$recheck_state" >"${recheck_state}.next"
mv "${recheck_state}.next" "$recheck_state"

echo "==> every flag named in the gate's usage text is actually parsed"
gate_usage="$("$gate" --help 2>&1 || true)"
gate_flags="$(printf '%s\n' "$gate_usage" |
    awk '/^Usage:/{inblock=1; next} inblock && /^[[:space:]]*$/{exit} inblock' |
    grep -oE -- '--[a-z][a-z-]*' | sort -u)"
[ -n "$gate_flags" ] || fail "could not extract any flag from the gate's usage text"
grep -qxF -- '--promotion-activity' <<<"$gate_flags" || fail "usage omits --promotion-activity"
while IFS= read -r gate_flag; do
    [ -n "$gate_flag" ] || continue
    case "$gate_flag" in
    --help) continue ;;
    --promotion-activity)
        # Only fingerprint may accept the caller's notice baseline.
        write_defaults
        jq -cn '{expected_activity:{notices:[],workflows:[]},old:{review:[],comment:[]}}' >"$fixtures/activity.json"
        gate_probe="$("$gate" fingerprint --repo example/repo --pr 493 --status-rules '[]' "$gate_flag" "$fixtures/activity.json")" ||
            fail "fingerprint rejected $gate_flag"
        jq -e '.status == "fingerprint" and (.fingerprint | length == 64) and
            .fingerprint == .full_fingerprint and .notices == [] and (has("accepted") | not)' <<<"$gate_probe" >/dev/null ||
            fail "unexpected promotion fingerprint output: $gate_probe"
        continue
        ;;
    esac
    # Unlike the checker's probe, this one has to supply every REQUIRED flag
    # first: the gate prints usage for a missing one, so a bare probe reports
    # each parsed flag as unparsed and the property test would fail on all of
    # them at once — which is a test that can never pass rather than one that
    # catches the bug. With the requirements satisfied, `probe` as a VALUE is
    # rejected by the gate's own validation (`die`, no usage block), so usage
    # in the output can only mean the flag name itself fell through.
    gate_probe="$("$gate" check \
        --repo example/repo --pr 493 \
        --head 1111111111111111111111111111111111111111 \
        --record "${test_tmp}/no-such-record" \
        --integrator-result "${test_tmp}/no-such-result.json" \
        --integration-cap 1 --remediation-cap 1 \
        "$gate_flag" probe 2>&1 || true)"
    case "$gate_probe" in
    *"Usage:"*)
        fail "flag $gate_flag appears in the gate's usage text but is not parsed (missing from the outer allowlist?)"
        ;;
    esac
done <<EOF
$gate_flags
EOF

echo "==> #1272: a stage closed by converged, its P2s declined or filed without a push, passes"
write_defaults
write_record_with_integration_entries 1
record_pushes "$head_sha:integration-r1-codex-cloud-1"
write_integration_cycle 1 "$stale_head_sha" 1 P2 fix none
write_integration_cycle 2 "$head_sha" 2 P2 decline '{"attacks_remediation":false}'
run_gate_recheck_clean --integrator-result "$(gated_round 3 2)" --integration-cap 4
assert_gate 0 pass ready

echo "==> #1272: a self-feeding cycle settled by stop-and-file (P2 only) passes"
write_defaults
write_record_with_integration_entries 1
record_pushes "$head_sha:integration-r1-codex-cloud-1"
write_integration_cycle 1 "$stale_head_sha" 1 P2 fix none
write_integration_cycle 2 "$head_sha" 2 P2 file '{"attacks_remediation":true,"remedy":"stop-and-file"}'
run_gate_recheck_clean --integrator-result "$(gated_round 3 2)" --integration-cap 4
assert_gate 0 pass ready

echo "==> #1272: a tell cycle holding a confirmed P1 settled by filing keeps the PR draft"
write_defaults
write_record_with_integration_entries 1
record_pushes "$head_sha:integration-r1-codex-cloud-1"
write_integration_cycle 1 "$stale_head_sha" 1 P1 fix none
write_integration_cycle 2 "$head_sha" 2 P1 file '{"attacks_remediation":true,"remedy":"stop-and-file"}'
run_gate_recheck_clean --integrator-result "$(gated_round 3 2)" --integration-cap 4
assert_gate 1 fail integration-filed-gating-finding

echo "==> #1272: a run capped with a confirmed P1 filed keeps the PR draft"
write_defaults
write_record_with_integration_entries 1
record_pushes "$head_sha:integration-r1-codex-cloud-1"
write_integration_cycle 1 "$stale_head_sha" 1 P1 fix none
write_integration_cycle 2 "$head_sha" 2 P1 file '{"attacks_remediation":false}'
run_gate_recheck_clean --integrator-result "$(gated_round 3 2)" --integration-cap 2
assert_gate 1 fail integration-filed-gating-finding

echo "==> #1272 r5: cap 0 with a filed human P1 keeps the PR draft"
write_defaults
write_record_with_integration_entries 1
write_integration_cycle 1 "$head_sha" none P1 file none
run_gate
assert_gate 1 fail integration-filed-gating-finding

echo "==> #1272 r5: no completed cycle with a filed P1 keeps the PR draft"
write_defaults
write_record_with_integration_entries 1
record_pushes "$head_sha:integration-r1-codex-cloud-1"
write_integration_cycle 1 "$head_sha" 1 P1 file none 11
run_gate_recheck_clean --integrator-result "$(gated_round 2 1)" --integration-cap 4
assert_gate 1 fail integration-filed-gating-finding

echo "==> #1272 r5: a converged stage (engine exit 20) with a filed P1 keeps the PR draft"
write_defaults
write_record_with_integration_entries 2
record_pushes "$stale_head_sha:integration-r1-codex-cloud-1" "$head_sha:integration-r2-codex-cloud-1"
write_integration_cycle 1 3333333333333333333333333333333333333333 1 P1 file none
write_integration_cycle 2 "$stale_head_sha" 2 P2 decline '{"attacks_remediation":false}'
write_integration_cycle 3 "$head_sha" 3 P2 decline '{"attacks_remediation":false}'
run_gate_recheck_clean --integrator-result "$(gated_round 4 3)" --integration-cap 4
assert_gate 1 fail integration-filed-gating-finding

echo "==> #1272 r5: a P2-only tell then a filed non-cycle human P1 keeps the PR draft"
write_defaults
write_record_with_integration_entries 1
record_pushes "$head_sha:integration-r1-codex-cloud-1"
write_integration_cycle 1 "$stale_head_sha" 1 P2 fix none
write_integration_cycle 2 "$head_sha" 2 P2 file '{"attacks_remediation":true,"remedy":"stop-and-file"}'
write_integration_cycle 3 "$head_sha" none P1 file '{"attacks_remediation":false}'
run_gate_recheck_clean --integrator-result "$(gated_round 4 2)" --integration-cap 4
assert_gate 1 fail integration-filed-gating-finding

echo "==> #1272 r5: cap 0 with unadjudicated integration findings is indeterminate"
write_defaults
write_record_with_integration_entries 1
write_integration_cycle 1 "$head_sha" none P2 fix none 10 noadj
run_gate
# Step 6's readiness-input projection refuses the unadjudicated pass before
# step 9f reads the record; either way the record cannot promote.
assert_gate 2 indeterminate malformed-data
grep -Fq "never adjudicated" <<<"$gate_out" ||
    fail "#1272 r5: the unadjudicated integration pass was not named: $gate_out"

echo "==> #1272 r5: a P1 fixed and followed by a clean cycle passes"
write_defaults
write_record_with_integration_entries 1
record_pushes "$head_sha:integration-r1-codex-cloud-1"
write_integration_cycle 1 "$stale_head_sha" 1 P1 fix none
write_integration_cycle 2 "$head_sha" 2 P2 decline '{"attacks_remediation":false}'
run_gate_recheck_clean --integrator-result "$(gated_round 3 2)" --integration-cap 4
assert_gate 0 pass ready

echo "==> #1861: authenticated pending pre-cycle P1 dispatches before the first reserve"
write_defaults
write_record_with_integration_entries 1
record_pre_cycle_remediation
# The authenticated admission precedes the first Codex reservation. It must
# retain its chain and chronology, but a reader cannot require evidence that
# the ordinary next action (dispatch cycle 1) has not created yet.
for pre_cycle_ruling in "${record_dir}"/rulings/*; do
    [ "$(jq -r '.kind // empty' "$pre_cycle_ruling")" = reserve ] && rm -f "$pre_cycle_ruling"
done
pending_pre_cycle_exit="$(node "${repo_root}/ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs" \
    --run "$record_dir" --stage integration --policy "${repo_root}/.devflow.toml" --json 2>&1)"
[ "$?" -eq 0 ] || fail "#1861 pending pre-cycle recovery did not dispatch: $pending_pre_cycle_exit"
printf '%s\n' "$pending_pre_cycle_exit" | jq -e \
    '.outcome == "continue" and .reason == "no_completed_cycle" and .action == "dispatch" and .next_round == 1' \
    >/dev/null || fail "#1861 pending pre-cycle recovery returned the wrong exit: $pending_pre_cycle_exit"
if ! node --input-type=module - "$repo_root/ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs" "$record_dir" "$validator" <<'NODE'
import { pathToFileURL } from 'node:url'
const { integrationExitForRunDir } = await import(pathToFileURL(process.argv[2]).href)
const result = await integrationExitForRunDir(process.argv[3], { integrationCap: 4, validatorPath: process.argv[4] })
if (result.outcome !== 'continue' || result.reason !== 'no_completed_cycle' || result.action !== 'dispatch' || result.next_round !== 1) process.exit(1)
NODE
then
    fail "#1861 integrationExitForRunDir rejected a pending pre-cycle recovery before reserve"
fi
cp "${record_dir}/policy.json" "${record_dir}/policy.saved.json"
rm "${record_dir}/policy.json"
if ! node --input-type=module - "$repo_root/ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs" "$record_dir" "$validator" <<'NODE'
import { pathToFileURL } from 'node:url'
const { integrationExitForRunDir } = await import(pathToFileURL(process.argv[2]).href)
try {
  await integrationExitForRunDir(process.argv[3], { integrationCap: 4, validatorPath: process.argv[4] })
  process.exit(1)
} catch (error) {
  if (error.code !== 'policy-unreadable') process.exit(2)
}
NODE
then
    fail "#1861 unreadable policy projection was not a structured indeterminate"
fi
printf '%s\n' '{not-json' >"${record_dir}/policy.json"
if ! node --input-type=module - "$repo_root/ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs" "$record_dir" "$validator" <<'NODE'
import { pathToFileURL } from 'node:url'
const { integrationExitForRunDir } = await import(pathToFileURL(process.argv[2]).href)
try {
  await integrationExitForRunDir(process.argv[3], { integrationCap: 4, validatorPath: process.argv[4] })
  process.exit(1)
} catch (error) {
  if (error.code !== 'policy-unreadable') process.exit(2)
}
NODE
then
    fail "#1861 malformed policy projection was not a structured indeterminate"
fi
mv "${record_dir}/policy.saved.json" "${record_dir}/policy.json"
rm -rf "${record_dir}/rulings"

echo "==> #1861: authenticated pre-cycle P1 and its first clean fix-head cycle pass together"
write_defaults
write_record_with_integration_entries 1
record_pre_cycle_remediation
printf '%s\n' '[{"check_runs":[{"name":"build","status":"completed","conclusion":"failure"}]}]' >"${fixtures}/check-runs.pages.json"
run_gate --integration-cap 4
assert_gate 1 fail checks-failing
printf '%s\n' '[{"check_runs":[{"name":"build","status":"completed","conclusion":"success"}]}]' >"${fixtures}/check-runs.pages.json"
pre_cycle_result="$(gated_round 1 1)"
jq '.payload.settled_at = "2026-01-01T00:11:00Z" | .produced_at = "2026-01-01T00:11:00Z"' \
    "$pre_cycle_result" >"${pre_cycle_result}.next"
mv "${pre_cycle_result}.next" "$pre_cycle_result"
cp "$pre_cycle_result" "${record_dir}/passes/integration-r1-codex-cloud.json"
set +e
pre_cycle_exit="$(node "${repo_root}/ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs" \
    --run "$record_dir" --stage integration --policy "${repo_root}/.devflow.toml" --json 2>&1)"
pre_cycle_exit_rc=$?
set -e
[ "$pre_cycle_exit_rc" -eq 0 ] || fail "#1861 standalone exit rejected valid pre-cycle recovery: $pre_cycle_exit"
printf '%s\n' "$pre_cycle_exit" | jq -e \
    '.outcome == "continue" and .reason == "last_cycle_clean" and .action == "settle" and
     .cycles == [{cycle:1,rounds:[1],head:"1111111111111111111111111111111111111111",clean:true,tell:false}]' \
    >/dev/null || fail "#1861 standalone exit did not bind the first clean cycle to the remediation head: $pre_cycle_exit"
run_gate_recheck_clean --integrator-result "$pre_cycle_result" --integration-cap 4
assert_gate 0 pass ready

echo "==> #1861: the earliest retained reserve rejects a verification edited after review began"
# Keep the valid reserve authority and add a separately content-addressed
# reserve with the same genuine public-capture shape but an earlier request
# time. The reader must discover the earliest retained artifact, rather than
# trusting settlement time or whichever reserve happens to be read last.
early_reserve_ruling="$(
    PRE_CYCLE_RULINGS="${record_dir}/rulings" node --input-type=module <<'NODE'
import { createHash } from 'node:crypto'
import { readdirSync, readFileSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'
const rulings = process.env.PRE_CYCLE_RULINGS
const reserveFile = readdirSync(rulings)
  .map((name) => ({ name, authority: JSON.parse(readFileSync(join(rulings, name), 'utf8')) }))
  .find(({ authority }) => authority?.schema === 1 && authority?.kind === 'reserve')
if (!reserveFile) throw new Error('valid #1861 fixture has no retained reserve authority')
const early = structuredClone(reserveFile.authority)
early.captured_at = '2026-01-01T00:08:01Z'
early.snapshot.reserved_at = '2026-01-01T00:08:00Z'
const bytes = Buffer.from(`${JSON.stringify(early, null, 2)}\n`)
const digest = createHash('sha256').update(bytes).digest('hex')
writeFileSync(join(rulings, digest), bytes, { flag: 'wx' })
process.stdout.write(digest)
NODE
)"
set +e
early_reserve_stderr="${fixtures}/early-retained-reserve.err"
early_reserve_exit="$(node "${repo_root}/ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs" \
    --run "$record_dir" --stage integration --policy "${repo_root}/.devflow.toml" --json 2>"$early_reserve_stderr")"
early_reserve_rc=$?
set -e
[ "$early_reserve_rc" -eq 2 ] || fail "#1861 early retained reserve unexpectedly passed: $(<"$early_reserve_stderr") $early_reserve_exit"
printf '%s\n' "$early_reserve_exit" | jq -e \
    '.outcome == "indeterminate" and .code == "pre-cycle-chronology" and (.reason | contains("invalid finding/fix chronology"))' \
    >/dev/null || fail "#1861 early retained reserve did not report pre-cycle chronology: $(<"$early_reserve_stderr") $early_reserve_exit"
run_gate_recheck_clean --integrator-result "$pre_cycle_result" --integration-cap 4
assert_gate 2 indeterminate integration-exit-indeterminate
rm -f "${record_dir}/rulings/${early_reserve_ruling}"

echo "==> #1861: deleting mutable pre-cycle projection and note cannot erase its retained admission"
cp "${record_dir}/run.json" "${record_dir}/run.json.pre-cycle-authenticated"
jq 'del(.stage_transitions[-1].remediation.pre_cycle) |
    .interventions |= map(select((.note // "") | startswith("pre-cycle-remediation-admission") | not))' \
    "${record_dir}/run.json" >"${record_dir}/run.json.tmp"
mv "${record_dir}/run.json.tmp" "${record_dir}/run.json"
set +e
deleted_pre_cycle_stderr="${fixtures}/deleted-pre-cycle.err"
deleted_pre_cycle_exit="$(node "${repo_root}/ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs" \
    --run "$record_dir" --stage integration --policy "${repo_root}/.devflow.toml" --json 2>"$deleted_pre_cycle_stderr")"
deleted_pre_cycle_rc=$?
set -e
[ "$deleted_pre_cycle_rc" -eq 2 ] || fail "#1861 deleted pre-cycle projection unexpectedly passed: $(<"$deleted_pre_cycle_stderr") $deleted_pre_cycle_exit"
printf '%s\n' "$deleted_pre_cycle_exit" | jq -e \
    '.outcome == "indeterminate" and .code == "pre-cycle-admission-missing" and (.reason | contains("retained pre-cycle admission"))' \
    >/dev/null || fail "#1861 deleted pre-cycle projection did not report its retained admission: $(<"$deleted_pre_cycle_stderr") $deleted_pre_cycle_exit"
cp "${record_dir}/run.json.pre-cycle-authenticated" "${record_dir}/run.json"

echo "==> #1861: rehashing a mutable projection cannot substitute admitted identities"
PRE_CYCLE_RECORD="${record_dir}/run.json" PRE_CYCLE_WRITER="${repo_root}/ai/skills/universal/dev-flow-support/assets/run-record.mjs" node --input-type=module <<'NODE'
import { readFileSync, writeFileSync } from 'node:fs'
const record = JSON.parse(readFileSync(process.env.PRE_CYCLE_RECORD, 'utf8'))
const finding = record.stage_transitions.at(-1).remediation.pre_cycle.findings[0]
finding.source.author_actor_id = 1
const { chainDigest } = await import(process.env.PRE_CYCLE_WRITER)
finding.digest = chainDigest({ finding_id: finding.finding_id, original_priority: finding.original_priority,
  adjudicated_priority: finding.adjudicated_priority, source: finding.source, verification: finding.verification }, finding.prev_digest)
writeFileSync(process.env.PRE_CYCLE_RECORD, `${JSON.stringify(record, null, 2)}\n`)
NODE
set +e
rehashed_pre_cycle_stderr="${fixtures}/rehashed-pre-cycle.err"
rehashed_pre_cycle_exit="$(node "${repo_root}/ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs" \
    --run "$record_dir" --stage integration --policy "${repo_root}/.devflow.toml" --json 2>"$rehashed_pre_cycle_stderr")"
rehashed_pre_cycle_rc=$?
set -e
[ "$rehashed_pre_cycle_rc" -eq 2 ] || fail "#1861 rehashed pre-cycle projection unexpectedly passed: $(<"$rehashed_pre_cycle_stderr") $rehashed_pre_cycle_exit"
printf '%s\n' "$rehashed_pre_cycle_exit" | jq -e \
    '.outcome == "indeterminate" and .code == "pre-cycle-admission-missing" and (.reason | contains("matching independently retained pre-cycle admission"))' \
    >/dev/null || fail "#1861 rehashed pre-cycle projection did not reject the substituted admission: $(<"$rehashed_pre_cycle_stderr") $rehashed_pre_cycle_exit"
mv "${record_dir}/run.json.pre-cycle-authenticated" "${record_dir}/run.json"

echo "==> #1861: a tampered retained pre-cycle receipt blocks the same handoff"
jq '.stage_transitions[-1].remediation.pre_cycle.findings[0].verification.body_digest =
      "sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"' \
    "${record_dir}/run.json" >"${record_dir}/run.json.tmp"
mv "${record_dir}/run.json.tmp" "${record_dir}/run.json"
# The normal helper first fills issue-evidence markers and validates the
# resulting record. That is correct for ordinary fixtures but would hide this
# deliberate post-setup tamper before the gate can reject it. Invoke the same
# recheck-capable gate directly after the already-passing setup instead.
set +e
export RECHECK_FAKE_EXIT=0
gate_out="$("$watchdog_bin" -k 5 "$watchdog_sec" "$recheck_gate" check \
    --repo example/repo --pr 493 --head "$head_sha" --record "$record_dir" \
    --integrator-result "$pre_cycle_result" --integration-cap 4 --remediation-cap 4 \
    --codex-recheck "$recheck_state" 2>&1)"
gate_rc=$?
unset RECHECK_FAKE_EXIT
set -e
check_watchdog "$gate_rc" "#1861 tampered pre-cycle receipt" "$gate_out"
assert_gate 2 indeterminate integration-exit-indeterminate
# The #1861 manual fixture retains admission/reserve rulings outside run.json.
# Later scenarios replace run.json through write_defaults, so remove these
# temporary artifacts at the scenario boundary as well; otherwise an old
# admission incorrectly constrains an unrelated #1272 record.
rm -rf "${record_dir}/rulings"
[ ! -e "${record_dir}/rulings" ] || fail "#1861 fixture rulings survived scenario cleanup"

echo "==> #1861: cap-zero pre-cycle recovery preserves its recorded remediation binding"
write_defaults
write_record_with_integration_entries 1
record_pre_cycle_remediation
# Cap zero disables Codex, so no reservation or completed Codex cycle is owed.
# The retained authenticated admission and its exact remediation-head binding
# remain mandatory.
for pre_cycle_ruling in "${record_dir}"/rulings/*; do
    [ "$(jq -r '.kind // empty' "$pre_cycle_ruling")" = reserve ] && rm -f "$pre_cycle_ruling"
done
run_gate --integration-cap 0
assert_gate 0 pass ready
rm -rf "${record_dir}/rulings"

echo "==> #1272 integration-r1: a record missing the later cycles (a filed-P1 cycle 2) is unbound"
write_defaults
write_record_with_integration_entries 1
record_pushes "$head_sha:integration-r1-codex-cloud-1"
write_integration_cycle 1 "$stale_head_sha" 1 P2 decline none
run_gate_recheck_clean --integrator-result "$cycle3_result" --integration-cap 4
assert_gate 2 indeterminate integration-record-unbound

echo "==> #1272 integration-r1: a cycle-3 result over a record with no integration pass is unbound"
write_defaults
skip_persist_gated=1
run_gate_recheck_clean --integrator-result "$cycle3_result" --integration-cap 4
skip_persist_gated=0
assert_gate 2 indeterminate integration-record-unbound

echo "==> #1272 integration-r1: a record holding a pass later than the gated one is unbound"
write_defaults
write_record_with_integration_entries 1
record_pushes "$head_sha:integration-r1-codex-cloud-1"
write_integration_cycle 1 "$stale_head_sha" 1 P2 decline none
gated_r2="$(gated_round 2 2)"
jq '.payload.integration_round = 3' "$gated_r2" >"${record_dir}/passes/integration-r3-codex-cloud.json"
run_gate_recheck_clean --integrator-result "$gated_r2" --integration-cap 4
assert_gate 2 indeterminate integration-record-unbound

echo "==> #1783: uncaptured clean/carry/released reservation history has a named recovery refusal"
write_defaults
write_record_with_integration_entries 0
# Only the last real cycle was receipted; an unused released reservation adds
# no cycle. An earlier uncaptured clean verdict and its carry do not fabricate
# the missing integrator pass. This fixture deliberately preserves the gap.
write_integration_cycle 1 "$head_sha" 2 P2 decline none
run_gate_recheck_clean --integrator-result "$(gated_round 2 2)" --integration-cap 4
assert_gate 2 indeterminate integration-history-incomplete
grep -Fq 'never' <<<"$(tr '[:upper:]' '[:lower:]' <<<"$gate_out")" || fail 'history refusal omitted recovery constraint'
echo "==> #1630: retained checker cycle 1 plus current dispatched cycle 2/pass round 1 passes readiness"
write_defaults
checker_record_previous="$record_dir"
record_dir="$test_tmp/checker-common/dev-flow-v2/runs/test-run"
mkdir -p "$record_dir"
cp -R "$checker_record_previous/." "$record_dir/"
checker_gated="$(gated_round 1 2)"
node --input-type=module - "$record_dir" "$stale_head_sha" "$repo_root/ai/skills/universal/dev-flow-support/assets/lib/integrator-review-authority.mjs" <<'NODE'
import { readFileSync, writeFileSync, mkdirSync } from 'node:fs'
import { join } from 'node:path'
const [dir, head, authorityModule] = process.argv.slice(2)
const { digestBytes, authorityNote } = await import(authorityModule)
const record = JSON.parse(readFileSync(join(dir, 'run.json')))
mkdirSync(join(dir, 'rulings'), { recursive: true })
mkdirSync(join(dir, 'checker-cycles'), { recursive: true })
const state = { repo:'example/repo', pr:493, head, charged_cycles:1, exempt_cycles:0,
  attempt:1, run_id:'test-run', phase:'reserved', trigger_comment_id:null, timeout_min:15,
  reserved_at:'2026-01-01T00:00:00Z' }
let previous = null
for (const kind of ['reserve', 'attach']) {
  if (kind === 'attach') Object.assign(state, { phase:'attached', trigger_comment_id:'200',
    first_trigger_comment_id:'200', requested_at:'2026-01-01T00:01:00Z' })
  const authority = { schema:1, kind, captured_at:'2026-01-01T00:01:30Z', previous_authority_digest:previous, snapshot:structuredClone(state) }
  const bytes = Buffer.from(JSON.stringify(authority)), digest = digestBytes(bytes)
  writeFileSync(join(dir, 'rulings', digest), bytes)
  record.interventions.push({ kind:'other', at:authority.captured_at,
    note:`${authorityNote(kind, digest)} [ruling dev-flow-v2/runs/test-run/rulings/${digest} sha256=${digest}]` })
  previous = digest
}
const at = '2026-01-01T00:02:00Z'
const receipt = { schema:1, kind:'checker-cycle', run_id:'test-run', initiated_by:'human', head,
  captured_at:at, authority_digest:previous,
  cycle:{ head, cycle:1, charged:1, exempt:0, attempt:1, trigger_comment_id:'200', exit_code:0,
    accepted:{ surface:'comment', id:'201', reviewed_commit:head } } }
const bytes = Buffer.from(JSON.stringify(receipt)), digest = digestBytes(bytes)
writeFileSync(join(dir, 'checker-cycles', `${digest}.json`), bytes)
record.checker_cycle_receipts = [{ digest, at }]
writeFileSync(join(dir, 'run.json'), JSON.stringify(record))
NODE
run_gate_recheck_clean --integration-cap 5 --integrator-result "$checker_gated"
assert_gate 0 pass ready
# The retained cycle pays only history. The currently gated role result must
# still be persisted and bound, and missing/altered history stays fail-closed.
cp "$record_dir/passes/integration-r1-codex-cloud.json" "$test_tmp/checker-bound-pass.json"
rm "$record_dir/passes/integration-r1-codex-cloud.json"
skip_persist_gated=1
run_gate_recheck_clean --integration-cap 5 --integrator-result "$checker_gated"
skip_persist_gated=0
assert_gate 2 indeterminate integration-record-unbound
cp "$test_tmp/checker-bound-pass.json" "$record_dir/passes/integration-r1-codex-cloud.json"
checker_history_digest="$(jq -r '.checker_cycle_receipts[0].digest' "$record_dir/run.json")"
printf '\n' >>"$record_dir/checker-cycles/$checker_history_digest.json"
run_gate_recheck_clean --integration-cap 5 --integrator-result "$checker_gated"
assert_gate 2 indeterminate integration-history-incomplete
record_dir="$checker_record_previous"

echo "==> #1272: a remediation push after a tell cycle with no delete/restructure remedy is indeterminate"
write_defaults
write_record_with_integration_entries 2
record_pushes "$stale_head_sha:integration-r1-codex-cloud-1" "$head_sha:integration-r2-codex-cloud-1"
write_integration_cycle 1 3333333333333333333333333333333333333333 1 P1 fix none
write_integration_cycle 2 "$stale_head_sha" 2 P2 fix '{"attacks_remediation":true,"remedy":"retain"}'
write_integration_cycle 3 "$head_sha" 3 P2 decline '{"attacks_remediation":false}'
run_gate_recheck_clean --integrator-result "$(gated_round 4 3)" --integration-cap 4
assert_gate 2 indeterminate integration-exit-indeterminate
grep -Fq "without a recorded delete or restructure remedy" <<<"$gate_out" ||
    fail "#1272: the gate did not name the unrecorded tell remedy: $gate_out"

echo "==> readiness asset freshness is indeterminate on a stale fixture checkout"
fresh_repo="${test_tmp}/asset-freshness-gate"
fresh_gate="${fresh_repo}/integrate/assets/readiness-gate.sh"
fresh_support_assets="${fresh_repo}/dev-flow-support/assets"
mkdir -p "${fresh_repo}/integrate/assets" "${fresh_repo}/dev-flow-support"
cp "$gate" "$fresh_gate"
cp "${assets}/asset-freshness.sh" "${fresh_repo}/integrate/assets/asset-freshness.sh"
cp "${assets}/trusted-registry.sh" "${fresh_repo}/integrate/assets/trusted-registry.sh"
cp "${assets}/comment-activity.jq" "${fresh_repo}/integrate/assets/comment-activity.jq"
cp -R "${repo_root}/ai/skills/universal/dev-flow-support/assets" \
    "${fresh_repo}/dev-flow-support/"
git init -q "$fresh_repo"
git -C "$fresh_repo" config user.name "Readiness Freshness Test"
git -C "$fresh_repo" config user.email "readiness-freshness@example.invalid"
printf '%s\n' '* diff=masked' >"$fresh_repo/.gitattributes"
git -C "$fresh_repo" add .gitattributes
git -C "$fresh_repo" add integrate/assets dev-flow-support/assets
git -C "$fresh_repo" commit -q -m "test: seed readiness gate fixture"
fresh_checkout_head=$(git -C "$fresh_repo" rev-parse HEAD)
printf '%s\n' 'outside the vendored asset directories' >"$fresh_repo/outside-assets.txt"
git -C "$fresh_repo" add outside-assets.txt
git -C "$fresh_repo" commit -q -m "test: advance outside readiness asset directories"
fresh_outside_base=$(git -C "$fresh_repo" rev-parse HEAD)
git -C "$fresh_repo" checkout -q "$fresh_checkout_head"
printf '\n# freshness fixture change\n' >>"$fresh_gate"
git -C "$fresh_repo" add integrate/assets/readiness-gate.sh
git -C "$fresh_repo" commit -q -m "test: advance readiness gate fixture"
fresh_integrate_base=$(git -C "$fresh_repo" rev-parse HEAD)
git -C "$fresh_repo" checkout -q "$fresh_checkout_head"
git -C "$fresh_repo" rm -qr dev-flow-support/assets
git -C "$fresh_repo" commit -q -m "test: remove readiness support asset path"
fresh_missing_path_base=$(git -C "$fresh_repo" rev-parse HEAD)
git -C "$fresh_repo" checkout -q "$fresh_checkout_head"
git -C "$fresh_repo" checkout -q -b freshness-head-missing-path
git -C "$fresh_repo" rm -qr --cached dev-flow-support/assets
git -C "$fresh_repo" commit -q -m "test: omit readiness support path at checkout HEAD"
fresh_missing_path_head=$(git -C "$fresh_repo" rev-parse HEAD)
git -C "$fresh_repo" add dev-flow-support/assets
git -C "$fresh_repo" commit -q -m "test: restore readiness support path at PR base"
fresh_head_missing_path_base=$(git -C "$fresh_repo" rev-parse HEAD)
git -C "$fresh_repo" checkout -q "$fresh_checkout_head"
printf '%s\n' "$fresh_integrate_base" >"${fixtures}/asset-base"
set +e
freshness_out=$("$fresh_gate" behind --repo example/repo --pr 493 2>&1)
freshness_rc=$?
set -e
[ "$freshness_rc" -eq 2 ] ||
    fail "stale readiness ancestor should exit 2, got $freshness_rc: $freshness_out"
freshness_status=$(tail -n 1 <<<"$freshness_out" | jq -r '.status // empty')
freshness_condition=$(tail -n 1 <<<"$freshness_out" | jq -r '.condition // empty')
[ "$freshness_status" = indeterminate ] && [ "$freshness_condition" = asset-freshness-unknown ] ||
    fail "stale readiness ancestor did not report asset-freshness-unknown: $freshness_out"
[[ "$freshness_out" == *"checkout HEAD $fresh_checkout_head"* &&
    "$freshness_out" == *"PR base $fresh_integrate_base"* ]] ||
    fail "stale readiness refusal did not name both SHAs: $freshness_out"
[[ "$freshness_out" == *"update this checkout to the PR base or newer (fetch and fast-forward)"* ]] ||
    fail "stale readiness refusal did not name the workable update remedy: $freshness_out"

echo "==> asset freshness compares asset tree ids without diff configuration"
external_diff_helper="${test_tmp}/external-diff-returns-clean"
textconv_helper="${test_tmp}/textconv-returns-clean"
external_diff_marker="${test_tmp}/external-diff-called"
textconv_marker="${test_tmp}/textconv-called"
cat >"$external_diff_helper" <<'EXTERNAL_DIFF'
#!/usr/bin/env bash
printf 'called\n' >>"$FRESHNESS_DIFF_MARKER"
exit 0
EXTERNAL_DIFF
cat >"$textconv_helper" <<'TEXTCONV'
#!/usr/bin/env bash
printf 'called\n' >>"$FRESHNESS_TEXTCONV_MARKER"
printf 'same converted bytes\n'
TEXTCONV
chmod +x "$external_diff_helper" "$textconv_helper"
(
    run_gh() { gh "$@"; }
    source "${fresh_repo}/integrate/assets/asset-freshness.sh"
    freshness_case() {
        local base=$1 expected=$2 label=$3 rc=0
        printf '%s\n' "$base" >"${fixtures}/asset-base"
        check_vendored_asset_freshness 493 example/repo \
            "${fresh_repo}/integrate/assets" "$watchdog_bin" >/dev/null 2>&1 || rc=$?
        [ "$rc" -eq "$expected" ] ||
            fail "$label freshness comparison expected $expected, got $rc"
    }

    unset GIT_EXTERNAL_DIFF GIT_EXTERNAL_DIFF_TRUST_EXIT_CODE
    freshness_case "$fresh_integrate_base" 19 "integrate-assets stale"
    freshness_case "$fresh_outside_base" 0 "outside-only clean"
    freshness_case "$fresh_checkout_head" 0 "identical-tree clean"
    freshness_case "$fresh_missing_path_base" 2 "missing asset path indeterminate"
    [[ "$asset_freshness_detail" == "asset freshness indeterminate: vendored asset tree is not tracked at revision $fresh_missing_path_base:dev-flow-support/assets; both asset directories must be tracked at each revision" ]] ||
        fail "missing base asset path did not name its untracked revision and path: $asset_freshness_detail"

    git -C "$fresh_repo" checkout -q "$fresh_missing_path_head"
    git -C "$fresh_repo" checkout -q "$fresh_head_missing_path_base" -- dev-flow-support/assets
    freshness_case "$fresh_head_missing_path_base" 2 "head missing asset path indeterminate"
    [[ "$asset_freshness_detail" == "asset freshness indeterminate: vendored asset tree is not tracked at revision $fresh_missing_path_head:dev-flow-support/assets; both asset directories must be tracked at each revision" ]] ||
        fail "missing HEAD asset path did not name its untracked revision and path: $asset_freshness_detail"
    git -C "$fresh_repo" checkout -q -f "$fresh_checkout_head"

    FRESHNESS_DIFF_MARKER="$external_diff_marker" \
        GIT_EXTERNAL_DIFF="$external_diff_helper" \
        GIT_EXTERNAL_DIFF_TRUST_EXIT_CODE=true \
        freshness_case "$fresh_integrate_base" 19 "trusted external-diff stale"
    FRESHNESS_DIFF_MARKER="$external_diff_marker" \
        GIT_EXTERNAL_DIFF="$external_diff_helper" \
        GIT_EXTERNAL_DIFF_TRUST_EXIT_CODE=true \
        freshness_case "$fresh_checkout_head" 0 "trusted external-diff clean"
    [ ! -e "$external_diff_marker" ] ||
        fail "freshness comparison invoked the trusted external diff helper"

    git -C "$fresh_repo" replace "$fresh_integrate_base" "$fresh_checkout_head"
    freshness_case "$fresh_integrate_base" 19 "replace-ref stale"
    git -C "$fresh_repo" replace -d "$fresh_integrate_base" >/dev/null

    git -C "$fresh_repo" config diff.external "$external_diff_helper"
    git -C "$fresh_repo" config diff.trustExitCode true
    FRESHNESS_DIFF_MARKER="$external_diff_marker" \
        freshness_case "$fresh_integrate_base" 19 "configured external-diff stale"
    [ ! -e "$external_diff_marker" ] ||
        fail "freshness comparison invoked the configured external diff helper"
    git -C "$fresh_repo" config --unset-all diff.external
    git -C "$fresh_repo" config --unset-all diff.trustExitCode

    git -C "$fresh_repo" config diff.masked.textconv "$textconv_helper"
    FRESHNESS_TEXTCONV_MARKER="$textconv_marker" \
        freshness_case "$fresh_integrate_base" 19 "textconv stale"
    FRESHNESS_TEXTCONV_MARKER="$textconv_marker" \
        freshness_case "$fresh_checkout_head" 0 "textconv clean"
    [ ! -e "$textconv_marker" ] ||
        fail "freshness comparison invoked the textconv driver"
    git -C "$fresh_repo" config --unset-all diff.masked.textconv
)
printf '%s\n' "$fresh_integrate_base" >"${fixtures}/asset-base"

echo "==> stale asset checkout is indeterminate in promoted mode"
write_defaults
jq '.isDraft = false' "${fixtures}/pr-view.json" >"${fixtures}/pr-view.next"
mv "${fixtures}/pr-view.next" "${fixtures}/pr-view.json"
set +e
freshness_out=$("$fresh_gate" promoted --repo example/repo --pr 493 --head "$head_sha" \
    --record "$record_dir" \
    --integrator-result "${fixtures}/integrator-result-disabled.json" \
    --integration-cap 0 --remediation-cap 4 2>&1)
freshness_rc=$?
set -e
[ "$freshness_rc" -eq 2 ] &&
    [ "$(tail -n 1 <<<"$freshness_out" | jq -r '.status // empty')" = indeterminate ] &&
    [ "$(tail -n 1 <<<"$freshness_out" | jq -r '.condition // empty')" = asset-freshness-unknown ] &&
    [[ "$freshness_out" != *'"status":"fail"'* ]] ||
    fail "stale promoted checkout must be indeterminate and must not report fail: $freshness_out"

echo "==> check stays indeterminate and fingerprint ignores stale asset checkout"
rm -f "${fixtures}/pr-view-count"
set +e
freshness_out=$("$fresh_gate" check --repo example/repo --pr 493 --head "$head_sha" \
    --record "$record_dir" \
    --integrator-result "${fixtures}/integrator-result-disabled.json" \
    --integration-cap 0 --remediation-cap 4 2>&1)
freshness_rc=$?
set -e
[ "$freshness_rc" -eq 2 ] &&
    [ "$(tail -n 1 <<<"$freshness_out" | jq -r '.status // empty')" = indeterminate ] &&
    [[ "$freshness_out" != *'"status":"fail"'* ]] ||
    fail "check on a promoted stale checkout must be indeterminate: $freshness_out"
[ ! -e "${fixtures}/pr-view-count" ] ||
    fail "check must not make a per-command PR read after stale preflight"

echo "==> fresh fingerprint remains available for comparison"
git -C "$fresh_repo" checkout -q "$fresh_integrate_base"
printf '%s\n' "$fresh_integrate_base" >"${fixtures}/asset-base"
rm -f "${fixtures}/pr-view-count"
set +e
fresh_fingerprint_out=$("$fresh_gate" fingerprint --repo example/repo --pr 493 2>&1)
fresh_fingerprint_rc=$?
set -e
[ "$fresh_fingerprint_rc" -eq 0 ] &&
    [ "$(tail -n 1 <<<"$fresh_fingerprint_out" | jq -r '.status // empty')" = fingerprint ] ||
    fail "fingerprint on a current checkout should succeed: $fresh_fingerprint_out"

echo "==> stale fingerprint returns the same content identity as a current checkout"
git -C "$fresh_repo" checkout -q "$fresh_checkout_head"
printf '%s\n' "$fresh_integrate_base" >"${fixtures}/asset-base"
rm -f "${fixtures}/pr-view-count"
set +e
stale_fingerprint_out=$("$fresh_gate" fingerprint --repo example/repo --pr 493 2>&1)
stale_fingerprint_rc=$?
set -e
[ "$stale_fingerprint_rc" -eq 0 ] &&
    [ "$(tail -n 1 <<<"$stale_fingerprint_out" | jq -r '.status // empty')" = fingerprint ] ||
    fail "fingerprint on a stale checkout should succeed: $stale_fingerprint_out"
# The stale fixture only appends "# freshness fixture change" to the gate.
# Equal output is not general for stale gate bytes.
[ "$stale_fingerprint_out" = "$fresh_fingerprint_out" ] ||
    fail "stale fingerprint differs from the current-checkout identity: fresh=$fresh_fingerprint_out stale=$stale_fingerprint_out"
write_defaults

echo "==> readiness freshness covers the sibling dev-flow-support asset directory"
git -C "$fresh_repo" checkout -q "$fresh_checkout_head"
printf '\n# freshness support fixture change\n' >>"$fresh_support_assets/tier-inputs.mjs"
git -C "$fresh_repo" add dev-flow-support/assets/tier-inputs.mjs
git -C "$fresh_repo" commit -q -m "test: advance dev-flow-support fixture asset"
fresh_support_base=$(git -C "$fresh_repo" rev-parse HEAD)
git -C "$fresh_repo" checkout -q "$fresh_checkout_head"
printf '%s\n' "$fresh_support_base" >"${fixtures}/asset-base"
set +e
freshness_out=$("$fresh_gate" behind --repo example/repo --pr 493 2>&1)
freshness_rc=$?
set -e
[ "$freshness_rc" -eq 2 ] ||
    fail "stale readiness support ancestor should exit 2, got $freshness_rc: $freshness_out"
[ "$(tail -n 1 <<<"$freshness_out" | jq -r '.status // empty')" = indeterminate ] &&
    [ "$(tail -n 1 <<<"$freshness_out" | jq -r '.condition // empty')" = asset-freshness-unknown ] ||
    fail "stale readiness support ancestor did not report asset-freshness-unknown: $freshness_out"
[[ "$freshness_out" == *"checkout HEAD $fresh_checkout_head"* &&
    "$freshness_out" == *"PR base $fresh_support_base"* ]] ||
    fail "stale readiness support refusal did not name both SHAs: $freshness_out"

echo "==> readiness asset freshness treats an unavailable base as indeterminate"
missing_base_sha=ffffffffffffffffffffffffffffffffffffffff
printf '%s\n' "$missing_base_sha" >"${fixtures}/asset-base"
set +e
freshness_out=$("$fresh_gate" behind --repo example/repo --pr 493 2>&1)
freshness_rc=$?
set -e
[ "$freshness_rc" -eq 2 ] ||
    fail "unavailable readiness base should exit 2, got $freshness_rc: $freshness_out"
freshness_status=$(tail -n 1 <<<"$freshness_out" | jq -r '.status // empty')
freshness_condition=$(tail -n 1 <<<"$freshness_out" | jq -r '.condition // empty')
[ "$freshness_status" = indeterminate ] &&
    [ "$freshness_condition" = asset-freshness-unknown ] ||
    fail "unavailable readiness base did not report asset-freshness-unknown: $freshness_out"
[[ "$freshness_out" == *"checkout HEAD $fresh_checkout_head"* &&
    "$freshness_out" == *"PR base $missing_base_sha"* &&
    "$freshness_out" == *"fetching the PR base from its base repository if it is unavailable locally"* ]] ||
    fail "unavailable readiness base did not name the remedy and both SHAs: $freshness_out"

echo "==> readiness accepts a diverged lane checkout when the base moved an asset"
git -C "$fresh_repo" checkout -q -b freshness-lane "$fresh_checkout_head"
printf '\n# freshness diverged lane fixture\n' >>"${fresh_repo}/integrate/assets/trusted-registry.sh"
git -C "$fresh_repo" add integrate/assets/trusted-registry.sh
git -C "$fresh_repo" commit -q -m "test: advance diverged readiness lane asset"
fresh_diverged_head=$(git -C "$fresh_repo" rev-parse HEAD)
if git -C "$fresh_repo" merge-base --is-ancestor "$fresh_diverged_head" "$fresh_support_base"; then
    fail "diverged readiness fixture HEAD unexpectedly is an ancestor of the PR base"
fi
write_defaults
rm -f "${fixtures}/pr-view-count" "${fixtures}/pr-view-second.json" \
    "${fixtures}/pr-view-third.json"
jq --arg base "$fresh_support_base" '.baseRefOid = $base' \
    "${fixtures}/pr-view.json" >"${fixtures}/pr-view.next"
mv "${fixtures}/pr-view.next" "${fixtures}/pr-view.json"
jq --arg base "$fresh_support_base" '.base_commit.sha = $base' \
    "${fixtures}/compare.json" >"${fixtures}/compare.next"
mv "${fixtures}/compare.next" "${fixtures}/compare.json"
jq -cn --arg base "$fresh_support_base" '{object:{sha:$base}}' >"${fixtures}/live-base.json"
printf '%s\n' "$fresh_support_base" >"${fixtures}/asset-base"
set +e
freshness_out=$("$fresh_gate" behind --repo example/repo --pr 493 2>&1)
freshness_rc=$?
set -e
[ "$freshness_rc" -eq 0 ] ||
    fail "diverged readiness checkout should be accepted, got $freshness_rc: $freshness_out"
[ "$(tail -n 1 <<<"$freshness_out" | jq -r '.status // empty')" = level ] ||
    fail "diverged readiness checkout did not continue through the gate: $freshness_out"

echo "==> readiness asset freshness accepts a current fixture checkout"
git -C "$fresh_repo" checkout -q "$fresh_support_base"
write_defaults
rm -f "${fixtures}/pr-view-count" "${fixtures}/pr-view-second.json" \
    "${fixtures}/pr-view-third.json"
jq --arg base "$fresh_support_base" '.baseRefOid = $base' \
    "${fixtures}/pr-view.json" >"${fixtures}/pr-view.next"
mv "${fixtures}/pr-view.next" "${fixtures}/pr-view.json"
jq --arg base "$fresh_support_base" '.base_commit.sha = $base' \
    "${fixtures}/compare.json" >"${fixtures}/compare.next"
mv "${fixtures}/compare.next" "${fixtures}/compare.json"
jq -cn --arg base "$fresh_support_base" '{object:{sha:$base}}' >"${fixtures}/live-base.json"
printf '%s\n' "$fresh_support_base" >"${fixtures}/asset-base"
set +e
freshness_out=$("$fresh_gate" behind --repo example/repo --pr 493 2>&1)
freshness_rc=$?
set -e
[ "$freshness_rc" -eq 0 ] ||
    fail "current readiness checkout should be accepted, got $freshness_rc: $freshness_out"
freshness_status=$(tail -n 1 <<<"$freshness_out" | jq -r '.status // empty')
[ "$freshness_status" = level ] ||
    fail "current readiness checkout did not continue through the gate: $freshness_out"
printf '%s\n' "$asset_base_sha" >"${fixtures}/asset-base"

# #1409: the promotion transaction is tested separately from the read-only gate.
# A copied package supplies a controlled gate and writer; gh remains stubbed.
(
    unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX
    promote_fixture="$test_tmp/promote"
    promote_assets="$promote_fixture/repo/skills/integrate/assets"
    promote_support="$promote_fixture/repo/skills/dev-flow-support/assets"
    mkdir -p "$promote_assets" "$promote_support" "$promote_fixture/bin"
    cp "$assets/promote.sh" "$promote_assets/promote.sh"
    mkdir -p "$promote_fixture/repo/skills/orchestrate/assets" "$promote_fixture/repo/skills/track-work/assets"
    cp "$repo_root/ai/skills/universal/orchestrate/assets/dev-flow-monitor.sh" "$promote_fixture/repo/skills/orchestrate/assets/"
    cp "$repo_root/ai/skills/universal/track-work/assets/lifecycle-labels.sh" \
        "$repo_root/ai/skills/universal/track-work/assets/clear-stage-integration.sh" \
        "$repo_root/ai/skills/universal/track-work/assets/release-claim.sh" \
        "$promote_fixture/repo/skills/track-work/assets/"
    chmod +x "$promote_fixture/repo/skills/track-work/assets/"*.sh
    git init -q -b main "$promote_fixture/repo"
    cd "$promote_fixture/repo"
    printf 'source:\n  ref: v1\n' >.skills-sync.yaml
    git add .skills-sync.yaml skills
    git -c user.name=test -c user.email=test@example.test commit -qm 'old pin'
    stale_tools_head="$(git rev-parse HEAD)"
    printf 'source:\n  ref: v2\n' >.skills-sync.yaml
    git -c user.name=test -c user.email=test@example.test commit -qam 'current pin'
    current_tools_head="$(git rev-parse HEAD)"
    git update-ref refs/remotes/origin/main "$current_tools_head"
    git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
    export PROMOTE_LOG="$promote_fixture/calls" PROMOTE_STATE="$promote_fixture/state"
    export PROMOTE_WRITER_ARGS="$promote_fixture/writer-args.jsonl"
    promote_normal_bash="$(command -v bash)"
    export PROMOTE_HELPER_SHELL="$promote_normal_bash"
    export PROMOTE_LABELS="$promote_fixture/labels.json"
    export PROMOTE_RECORD="$promote_fixture/repo/.git/dev-flow-v2/runs/run-promote"
    export PROMOTE_HEAD=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
    mkdir -p "$PROMOTE_RECORD"
    cat >"$promote_assets/readiness-gate.sh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$PROMOTE_LOG"
if [ "$1" = fingerprint ]; then
    [ "$PROMOTE_CASE" != fingerprint-error ] || exit 2
    fp=fp
    case "$PROMOTE_CASE" in fingerprint-mismatch | undo-error) fp=changed ;; esac
    jq -n --arg fp "$fp" '{status:"fingerprint",fingerprint:$fp}'
    exit
fi
if [ "$1" = promoted ]; then
    pcount=0
    [ ! -f "$PROMOTE_STATE.promoted_count" ] || pcount="$(cat "$PROMOTE_STATE.promoted_count")"
    pcount=$((pcount + 1))
    printf '%s\n' "$pcount" >"$PROMOTE_STATE.promoted_count"
    if [ "$PROMOTE_CASE" = promoted-behind ] && [ "$pcount" -eq 1 ]; then
        printf '{"condition":"behind-base"}\n'
        exit 1
    fi
    if [ "$pcount" -ge 2 ]; then
        case "$PROMOTE_CASE" in
        closed-after-label) printf '{"condition":"pr-not-open"}\n'; exit 1 ;;
        draft-after-label) printf '{"condition":"pr-draft"}\n'; exit 1 ;;
        head-after-label) printf '{"condition":"head-mismatch"}\n'; exit 1 ;;
        esac
    fi
    jq -n --arg head "$PROMOTE_HEAD" '{status:"pass",condition:"promoted",head:$head,fingerprint:"fp"}'
    exit
fi
case "$PROMOTE_CASE" in
fail | remediation) printf '{"condition":"remediation-capped"}\n'; exit 1 ;;
checks-failing) printf '{"condition":"checks-failing"}\n'; exit 1 ;;
changes-requested) printf '{"condition":"changes-requested"}\n'; exit 1 ;;
indeterminate | unrecorded) printf '{"condition":"integration-exit-indeterminate"}\n'; exit 2 ;;
already | already-recorded | already-other-head) printf '{"condition":"pr-not-draft"}\n'; exit 1 ;;
malformed) printf '{"status":"pass"}\n'; exit 0 ;;
esac
jq -n --arg head "$PROMOTE_HEAD" '{status:"pass",condition:"ready",head:$head,fingerprint:"fp"}'
STUB
    # harmon-devkit#2103: one predicate decides which stubbed gh call hangs.
    # The gh stub hangs on it and the timeout stub below gives only those
    # calls the short test window, so a live call delayed by host load keeps
    # the production window and is never killed.
    export PROMOTE_WOULD_HANG="$promote_fixture/would-hang" PROMOTE_BOUNDED_LOG="$promote_fixture/bounded"
    # Calls that reach the gh stub without the timeout stub's marker went
    # around run_gh; the bounded cases below require there are none.
    export PROMOTE_UNWRAPPED_LOG="$promote_fixture/unwrapped"
    unset PROMOTE_VIA_TIMEOUT # only the timeout stub sets it, for its own child
    cat >"$PROMOTE_WOULD_HANG" <<'STUB'
#!/usr/bin/env bash
cross=false
[[ " $* " != *"isCrossRepository"* ]] || cross=true
case "$PROMOTE_CASE:${1:-} ${2:-}" in
'all-hang:pr ready') exit 0 ;;
'all-hang:pr view') [ "$cross" = true ] || exit 0 ;;
'hang-precheck:label list') exit 0 ;;
'hung-read:pr view') [ "$cross" = true ] || [ "$(cat "$PROMOTE_STATE")" != ready ] || exit 0 ;;
esac
exit 1
STUB
    chmod +x "$PROMOTE_WOULD_HANG"
    cat >"$promote_fixture/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
[ -n "${PROMOTE_VIA_TIMEOUT:-}" ] || printf '%s\n' "$*" >>"$PROMOTE_UNWRAPPED_LOG"
case "$1 $2" in
'pr ready')
    printf '%s\n' "$*" >>"$PROMOTE_LOG" ;;
'pr view')
    [[ " $* " == *"isCrossRepository"* ]] || printf '%s\n' "$*" >>"$PROMOTE_LOG" ;;
esac
# exec avoids leaving a child behind when the timeout expires.
! "$PROMOTE_WOULD_HANG" "$@" || exec /bin/sleep 120
# An injected delay stands in for a loaded host on every call that answers.
[ -z "${PROMOTE_GH_DELAY:-}" ] || /bin/sleep "$PROMOTE_GH_DELAY"
case "$1 $2" in
'label list')
    printf '[{"name":"merge-ready"},{"name":"parked"},{"name":"stage:integration"},{"name":"claim:claude"}]\n'
    exit 0 ;;
'issue view')
    jq -c '.issue' "$PROMOTE_LABELS"
    exit 0 ;;
'issue edit')
    shift 3
    while [ "$#" -gt 0 ]; do
        case "$1" in
        --add-label)
            jq --arg l "$2" '.issue.labels = ((.issue.labels + [{name:$l}]) | unique_by(.name))' "$PROMOTE_LABELS" >"$PROMOTE_LABELS.next"
            mv "$PROMOTE_LABELS.next" "$PROMOTE_LABELS"
            shift 2 ;;
        --remove-label)
            jq --arg l "$2" '.issue.labels |= map(select(.name != $l))' "$PROMOTE_LABELS" >"$PROMOTE_LABELS.next"
            mv "$PROMOTE_LABELS.next" "$PROMOTE_LABELS"
            shift 2 ;;
        *) shift ;;
        esac
    done
    exit 0 ;;
'pr list')
    head_filter=""
    shift 2
    while [ "$#" -gt 0 ]; do
        case "$1" in
        --head) head_filter="${2:-}"; shift 2 ;;
        *) shift ;;
        esac
    done
    jq -c --arg head "$head_filter" \
        '[.prs[] | select(.state == "OPEN" and ($head == "" or .headRefName == $head)) | {number,headRefName,isCrossRepository}]' \
        "$PROMOTE_LABELS"
    exit 0 ;;
'pr edit')
    pr_num="$3"
    shift 3
    while [ "$#" -gt 0 ]; do
        case "$1" in
        --add-label)
            jq --arg p "$pr_num" --arg l "$2" '.prs[$p].labels = ((.prs[$p].labels + [{name:$l}]) | unique_by(.name))' "$PROMOTE_LABELS" >"$PROMOTE_LABELS.next"
            mv "$PROMOTE_LABELS.next" "$PROMOTE_LABELS"
            [ "$PROMOTE_CASE" != label-fail-after-apply ] || [ "$2" != merge-ready ] || exit 1
            shift 2 ;;
        --remove-label)
            jq --arg p "$pr_num" --arg l "$2" '.prs[$p].labels |= map(select(.name != $l))' "$PROMOTE_LABELS" >"$PROMOTE_LABELS.next"
            mv "$PROMOTE_LABELS.next" "$PROMOTE_LABELS"
            shift 2 ;;
        *) shift ;;
        esac
    done
    exit 0 ;;
'pr ready')
    if [ "$3" = --undo ]; then
        printf 'draft\n' >"$PROMOTE_STATE"
        [ "$PROMOTE_CASE" != undo-error ] || exit 1
    else
        printf 'ready\n' >"$PROMOTE_STATE"
        [ "$PROMOTE_CASE" != ready-error ] || exit 1
    fi ;;
'pr view')
    # lifecycle-labels.sh asks for number,state,isDraft,isCrossRepository,headRefName,headRefOid,labels.
    # promote.sh scalar reads ask for state,isDraft,headRefOid.
    if [[ " $* " == *"isCrossRepository"* ]]; then
        pr_num="$3"
        draft=false; head=$PROMOTE_HEAD; state=OPEN
        [ "$(cat "$PROMOTE_STATE")" != draft ] || draft=true
        jq -c --arg p "$pr_num" --argjson draft "$draft" --arg head "$head" \
            '.prs[$p] + (if $p == "493" then {isDraft:$draft,headRefOid:$head} else {} end)' "$PROMOTE_LABELS"
        exit 0
    fi
    count=0
    [ ! -f "$PROMOTE_STATE.count" ] || count="$(cat "$PROMOTE_STATE.count")"
    count=$((count + 1)); printf '%s\n' "$count" >"$PROMOTE_STATE.count"
    [ "$PROMOTE_CASE" != unknown ] || exit 1
    [ "$PROMOTE_CASE" != malformed-read ] || { echo '{}'; exit; }
    if [ "$PROMOTE_CASE" = transient-read ] && [ "$count" -eq 1 ]; then exit 1; fi
    draft=false; head=$PROMOTE_HEAD; state=OPEN
    if [ "$(cat "$PROMOTE_STATE")" = draft ]; then
        draft=true
    else
        case "$PROMOTE_CASE" in
        still-draft) draft=true ;;
        head-mismatch) head=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb ;;
        head-after-fingerprint) [ "$count" -lt 2 ] || head=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb ;;
        closed) state=CLOSED ;;
        esac
    fi
    jq -n --argjson draft "$draft" --arg head "$head" --arg state "$state" \
        '{state:$state,isDraft:$draft,headRefOid:$head}' ;;
'api '*)
    shift
    slurp=0
    jq_filter=""
    endpoint=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
        --slurp) slurp=1; shift ;;
        --jq) jq_filter="${2:-}"; shift 2 ;;
        --paginate|-X|--method|-H|-f|-F)
            case "$1" in
            --paginate) shift ;;
            *) shift 2 ;;
            esac ;;
        -*) shift ;;
        *) endpoint="$1"; shift ;;
        esac
    done
    case "$endpoint" in
    user)
        payload='{"login":"alice","id":1}' ;;
    */comments|*/timeline)
        if [ "$slurp" -eq 1 ]; then payload='[[]]'; else payload='[]'; fi ;;
    repos/*/issues/*)
        payload=$(jq -c '{state:"open",labels:.issue.labels,assignees:.issue.assignees}' "$PROMOTE_LABELS") ;;
    *)
        payload='{}' ;;
    esac
    if [ -n "$jq_filter" ]; then
        printf '%s\n' "$payload" | jq -r "$jq_filter"
    else
        printf '%s\n' "$payload"
    fi ;;
*) exit 99 ;;
esac
STUB
    # No real sleeps in retry tests; the command's number of read attempts is
    # still observable in the gh log and the suite retains its watchdog.
    printf '#!/usr/bin/env bash\nexit 0\n' >"$promote_fixture/bin/sleep"
    cat >"$promote_support/run-record.mjs" <<'STUB'
import { appendFileSync, readFileSync, writeFileSync } from 'node:fs'
const a = process.argv.slice(2)
const value = key => a[a.indexOf(key) + 1]
const slateIndex = a.indexOf('--slate')
if (slateIndex < 0) throw new Error('writer args omitted --slate boundary')
appendFileSync(process.env.PROMOTE_WRITER_ARGS, `${JSON.stringify(a.slice(0, slateIndex))}\n`)
if (!a.includes('--gate')) throw new Error('missing readiness pass document')
const gate = JSON.parse(readFileSync(value('--gate'), 'utf8'))
if (gate.status !== 'pass' || gate.condition !== 'ready' ||
    gate.head !== value('--head') || gate.fingerprint !== value('--fingerprint')) {
  throw new Error('writer did not receive the same complete readiness verdict')
}
if (a.includes('--check')) {
  appendFileSync(process.env.PROMOTE_LOG, 'promotion precheck\n')
  process.exit(['stale-token', 'foreign-owned', 'ended-run'].includes(process.env.PROMOTE_CASE) ? 1 : 0)
}
appendFileSync(process.env.PROMOTE_LOG, `record ${a[0]}\n`)
if (process.env.PROMOTE_CASE === 'writer-refused') process.exit(1)
if (['lost-response', 'lost-wrong-time'].includes(process.env.PROMOTE_CASE)) {
  writeFileSync(`${process.env.PROMOTE_RECORD}/run.json`, JSON.stringify({
    outcome: 'ready-for-review', promotion: {
      head: value('--head'), gate_fingerprint: value('--fingerprint'),
      promoted_at: process.env.PROMOTE_CASE === 'lost-wrong-time' ? '2000-01-01T00:00:00Z' : value('--at'),
    },
  }))
  process.exit(1)
}
if (process.env.PROMOTE_CASE === 'retirement-warning') console.error('active pointer retirement reported incomplete')
STUB
    chmod +x "$promote_assets/"*.sh "$promote_fixture/bin/"*
    export PATH="$promote_fixture/bin:$PATH"
    promote_call() {
        local run_id="${1:-run-promote}" record="${2:-$PROMOTE_RECORD}"
        if [ "${3:-}" = takeover ]; then
            "$watchdog_bin" "$watchdog_sec" "$PROMOTE_HELPER_SHELL" "$promote_assets/promote.sh" \
                --repo example/repo --pr 493 --head "$PROMOTE_HEAD" --record "$record" \
                --issue 493 --branch 493-l \
                --integration-cap 5 --remediation-cap 5 --codex-recheck checker.json \
                --integration-exempt-cap 5 --allow-edited-root 12 --codex-repo-dir "$PWD" \
                --slate s-promote --session alice --owner-token fixture-token --run-id "$run_id" --takeover
        else
            "$watchdog_bin" "$watchdog_sec" "$PROMOTE_HELPER_SHELL" "$promote_assets/promote.sh" \
                --repo example/repo --pr 493 --head "$PROMOTE_HEAD" --record "$record" \
                --issue 493 --branch 493-l \
                --integration-cap 5 --remediation-cap 5 --codex-recheck checker.json \
                --integration-exempt-cap 5 --allow-edited-root 12 --codex-repo-dir "$PWD" \
                --slate s-promote --session alice --owner-token fixture-token --run-id "$run_id"
        fi
    }
    reset_promote_labels() {
        cat >"$PROMOTE_LABELS" <<'JSON'
{"issue":{"state":"OPEN","labels":[{"name":"parked"}],"assignees":[],"closedByPullRequestsReferences":[]},"prs":{"493":{"number":493,"state":"OPEN","isDraft":true,"isCrossRepository":false,"headRefName":"493-l","labels":[{"name":"parked"}]}}}
JSON
    }
    reset_promote_labels
    # #1722: stale promotion is refused before gate, gh or writer runs.
    git checkout -q --detach "$stale_tools_head"
    : >"$PROMOTE_LOG"
    stale_rc=0
    stale_output="$(promote_call 2>&1)" || stale_rc=$?
    [ "$stale_rc" -eq 11 ] && [ ! -s "$PROMOTE_LOG" ] || fail "stale promotion touched external state: $stale_output"
    for expected in BLOCKER "$stale_tools_head" "$current_tools_head" v1 v2 'fetch origin' 'merge --ff-only origin/main'; do
        [[ "$stale_output" == *"$expected"* ]] || fail "stale promotion omitted $expected: $stale_output"
    done
    git checkout -q --detach "$current_tools_head"

    promotion_case() {
        local label=$1 expected=$2 rc=0 takeover_arg=
        export PROMOTE_CASE=$label
        : >"$PROMOTE_LOG"
        rm -f "$PROMOTE_STATE.count" "$PROMOTE_STATE.promoted_count"
        printf 'draft\n' >"$PROMOTE_STATE"
        reset_promote_labels
        printf '{"run_id":"run-promote"}\n' >"$PROMOTE_RECORD/run.json"
        if [ "$label" = takeover-success ]; then
            printf '{"run_id":"run-promote","pr":{"number":493,"url":"https://github.com/example/repo/pull/493"}}\n' \
                >"$PROMOTE_RECORD/run.json"
            takeover_arg=takeover
        fi
        case "$label" in already*) printf 'ready\n' >"$PROMOTE_STATE" ;; esac
        case "$label" in
        already-recorded)
            jq --arg h "$PROMOTE_HEAD" '.promotion={head:$h}' "$PROMOTE_RECORD/run.json" >"$promote_fixture/run.next"
            mv "$promote_fixture/run.next" "$PROMOTE_RECORD/run.json"
            ;;
        already-other-head)
            jq '.promotion={head:"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}' "$PROMOTE_RECORD/run.json" >"$promote_fixture/run.next"
            mv "$promote_fixture/run.next" "$PROMOTE_RECORD/run.json"
            ;;
        esac
        promotion_output="$(promote_call run-promote "$PROMOTE_RECORD" "$takeover_arg" 2>&1)" || rc=$?
        check_watchdog "$rc" "promote $label" "$promotion_output"
        [ "$rc" -eq "$expected" ] || fail "promote $label: expected $expected got $rc: $promotion_output"
        # The owner token must never be persisted by the command or logged.
        ! grep -qF fixture-token "$PROMOTE_LOG" || fail 'promote logged owner token'
    }
    for case_name in fail remediation indeterminate unrecorded already already-recorded already-other-head malformed; do
        expected=11
        case "$case_name" in fail | remediation) expected=10 ;; already | already-other-head) expected=17 ;; already-recorded) expected=12 ;; esac
        promotion_case "$case_name" "$expected"
        [ "$(wc -l <"$PROMOTE_LOG" | tr -d ' ')" = 1 ] || fail "promote $case_name mutated after gate refusal"
        if [ "$case_name" = remediation ]; then
            [[ "$promotion_output" = *remediation-capped* ]] || fail 'gate remediation token lost'
        fi
    done
    dotted_run_id='run-promote.v2'
    dotted_record="$promote_fixture/repo/.git/dev-flow-v2/runs/$dotted_run_id"
    mkdir -p "$dotted_record"
    printf '{"run_id":"%s"}\n' "$dotted_run_id" >"$dotted_record/run.json"
    export PROMOTE_CASE=fail
    : >"$PROMOTE_LOG"
    dotted_rc=0
    dotted_output="$(promote_call "$dotted_run_id" "$dotted_record" 2>&1)" || dotted_rc=$?
    [ "$dotted_rc" -eq 10 ] || fail "dotted run id did not reach the ordinary gate: $dotted_output"
    grep -q '^check ' "$PROMOTE_LOG" || fail 'dotted run id did not invoke the readiness gate'
    for unsafe_run_id in . ..; do
        : >"$PROMOTE_LOG"
        unsafe_rc=0
        unsafe_output="$(promote_call "$unsafe_run_id" "$PROMOTE_RECORD" 2>&1)" || unsafe_rc=$?
        [ "$unsafe_rc" -eq 11 ] || fail "unsafe run id $unsafe_run_id was not refused: $unsafe_output"
        [[ "$unsafe_output" = *'Usage: promote.sh'* ]] || fail "unsafe run id $unsafe_run_id did not report usage: $unsafe_output"
        [ ! -s "$PROMOTE_LOG" ] || fail "unsafe run id $unsafe_run_id reached the readiness gate"
    done
    for case_name in success retirement-warning lost-response; do
        promotion_case "$case_name" 0
        [ "$(grep -c '^pr ready 493 ' "$PROMOTE_LOG")" = 1 ] || fail 'promote must mutate ready once'
        ! grep -q -- --undo "$PROMOTE_LOG" || fail "promote $case_name unexpectedly undid"
    done
    # Under set -u, Bash 3.2 rejects expanding an unset-as-empty array. Exercise
    # both real writer call sites and assert argument boundaries at the Node
    # boundary: the ordinary path has no writer args, while takeover forwards
    # its URL as one value to both precheck and final write.
    for PROMOTE_HELPER_SHELL in /bin/bash "$promote_normal_bash"; do
        : >"$PROMOTE_WRITER_ARGS"
        promotion_case success 0
        jq -se 'length == 2 and
          .[0] == ["promote","--check"] and .[1] == ["promote"]' "$PROMOTE_WRITER_ARGS" >/dev/null ||
            fail "ordinary promotion writer argv changed or contains an empty arg: $(cat "$PROMOTE_WRITER_ARGS")"

        printf '{"run_id":"run-promote","pr":{"number":493,"url":"https://github.com/example/repo/pull/493"}}\n' \
            >"$PROMOTE_RECORD/run.json"
        : >"$PROMOTE_WRITER_ARGS"
        promotion_case takeover-success 0
        jq -se 'length == 2 and
          .[0][0] == "takeover-promote" and .[0][1] == "--number" and .[0][2] == "493" and
          .[0][3] == "--url" and .[0][4] == "https://github.com/example/repo/pull/493" and .[0][5] == "--check" and
          .[1][0] == "takeover-promote" and .[1][1] == "--number" and .[1][2] == "493" and
          .[1][3] == "--url" and .[1][4] == "https://github.com/example/repo/pull/493" and
          (.[0] | length) == 6 and (.[1] | length) == 5' \
            "$PROMOTE_WRITER_ARGS" >/dev/null ||
            fail "takeover promotion writer argv lost argument boundaries: $(cat "$PROMOTE_WRITER_ARGS")"
    done
    promotion_case success 0
    # Exact order includes the head read AFTER the content fingerprint.
    sed -E 's/^(check|promoted|fingerprint) .*/\1/; s/^pr ready .*/ready/; s/^pr view .*/scalar/' \
        "$PROMOTE_LOG" >"$promote_fixture/order"
    printf 'check\npromotion precheck\nready\nscalar\nfingerprint\nscalar\nrecord promote\npromoted\npromoted\n' >"$promote_fixture/expected"
    cmp -s "$promote_fixture/order" "$promote_fixture/expected" || fail 'promote call order changed'
    grep -qF -- '--integration-exempt-cap 5 --allow-edited-root 12 --codex-repo-dir' "$PROMOTE_LOG" || fail 'gate inputs not forwarded'
    for case_name in transient-read still-draft head-mismatch head-after-fingerprint fingerprint-mismatch fingerprint-error closed writer-refused lost-wrong-time undo-error ready-error; do
        expected=13
        [ "$case_name" != ready-error ] || expected=15
        promotion_case "$case_name" "$expected"
        [ "$(grep -c '^pr ready 493 ' "$PROMOTE_LOG")" = 1 ] || fail "promote $case_name retried ready"
        [ "$(grep -c '^pr ready --undo ' "$PROMOTE_LOG")" = 1 ] || fail "promote $case_name did not undo once"
        [[ "$promotion_output" = *'confirmed draft'* ]] || fail "promote $case_name did not confirm draft"
        case "$case_name" in
        writer-refused | lost-wrong-time) ;;
        *) ! grep -q '^record ' "$PROMOTE_LOG" || fail "promote $case_name recorded a mismatch" ;;
        esac
    done
    for case_name in unknown malformed-read; do
        promotion_case "$case_name" 14
        [ "$(grep -c '^pr ready --undo ' "$PROMOTE_LOG")" = 1 ] || fail 'unknown state caused a second undo'
        ! grep -q '^record ' "$PROMOTE_LOG" || fail 'unknown state recorded promotion'
        [[ "$promotion_output" = *'remote state indeterminate'* ]] || fail 'missing unknown-state blocker'
    done

    promotion_case stale-token 16
    ! grep -q '^pr ready ' "$PROMOTE_LOG" || fail 'stale token notified reviewers'
    ! grep -q '^pr ready --undo ' "$PROMOTE_LOG" || fail 'stale token attempted undo without mutation'
    for case_name in foreign-owned ended-run; do
        promotion_case "$case_name" 16
        ! grep -q '^pr ready ' "$PROMOTE_LOG" || fail "promote $case_name notified reviewers"
        ! grep -q '^pr ready --undo ' "$PROMOTE_LOG" || fail "promote $case_name attempted undo without mutation"
    done
    # Simulate interruption after ready by starting a subsequent call against
    # a non-draft PR with no record: it must route to reconciliation, not 12.
    promotion_case already 17
    [[ "$promotion_output" = *'unrecorded promotion'* ]] || fail 'unrecorded interruption was called complete'
    [ "$(cat "$PROMOTE_STATE")" = ready ] || fail 'unrecorded promotion was mutated during reconciliation routing'

    # Exercise the real timeout utility with a short test-only duration while
    # asserting the production wrapper always requests -k 1 60. No process is
    # explicitly terminated by the test; the timeout utility owns its child.
    # Only a call the hang predicate names gets the short window; every live
    # call keeps the 60 s it asked for, and each call is logged as hung or live.
    real_timeout="$(command -v "$watchdog_bin")"
    cat >"$promote_fixture/bin/timeout" <<STUB
#!/usr/bin/env bash
set -euo pipefail
if [ "\${1:-}" = -k ]; then
    [ "\$1 \$2 \$3" = '-k 1 60' ] || exit 98
    shift 3
    # Marks the wrapped child, so a gh call that bypassed run_gh is visible.
    export PROMOTE_VIA_TIMEOUT=1
    if "\$PROMOTE_WOULD_HANG" "\${@:2}"; then
        printf 'hung %s\n' "\${*:2}" >>"\$PROMOTE_BOUNDED_LOG"
        exec "$real_timeout" -k 1 1 "\$@"
    fi
    printf 'live %s\n' "\${*:2}" >>"\$PROMOTE_BOUNDED_LOG"
    exec "$real_timeout" -k 1 60 "\$@"
fi
exec "$real_timeout" "\$@"
STUB
    chmod +x "$promote_fixture/bin/timeout"
    # The bounded budget is counted, not timed (harmon-devkit#2103): how many
    # GitHub calls ran and how many hit the short window. Host load changes
    # neither, where the old elapsed-seconds bound failed on a busy host.
    bounded_case() {
        local label=$1 expected=$2 hung=$3 most=$4 hung_seen calls_seen
        : >"$PROMOTE_BOUNDED_LOG"
        : >"$PROMOTE_UNWRAPPED_LOG"
        promotion_case "$label" "$expected"
        # The wrapper-log counts only see wrapped calls; a retry made with a
        # direct gh call must still fail here.
        [ ! -s "$PROMOTE_UNWRAPPED_LOG" ] ||
            fail "promote $label: gh called outside the timeout wrapper: $(cat "$PROMOTE_UNWRAPPED_LOG")"
        hung_seen="$(grep -c '^hung ' "$PROMOTE_BOUNDED_LOG" || true)"
        calls_seen="$(grep -c '' "$PROMOTE_BOUNDED_LOG" || true)"
        [ "$hung_seen" = "$hung" ] && [ "$calls_seen" -le "$most" ] ||
            fail "promote $label (gh delay ${PROMOTE_GH_DELAY:-none}): expected $hung hung and at most $most bounded calls: $(cat "$PROMOTE_BOUNDED_LOG")"
    }
    # The second pass delays every call that answers by longer than the old
    # one-second window gave it, standing in for a loaded host.
    for PROMOTE_GH_DELAY in '' 1.5; do
        export PROMOTE_GH_DELAY
        bounded_case hung-read 13 1 10
        [ "$(grep -c '^pr ready --undo ' "$PROMOTE_LOG")" = 1 ] || fail 'hung read did not undo once'
        # pr ready and pr view hang: four short windows inside the ten-call
        # network budget.
        bounded_case all-hang 14 4 10
        # Count the attempts from the wrapper's log, written before the short
        # window starts: a hung child starved of that window may never log.
        [ "$(grep -c '^hung pr ready --undo ' "$PROMOTE_BOUNDED_LOG")" = 1 ] || fail 'all-hang retried undo'
        [ "$(grep -E '^(hung|live) pr view ' "$PROMOTE_BOUNDED_LOG" | grep -vc isCrossRepository)" = 2 ] ||
            fail 'all-hang retried reads'
        bounded_case hang-precheck 16 1 10
        ! grep -q '^pr ready ' "$PROMOTE_LOG" || fail 'hang-precheck reached ready'
    done
    unset PROMOTE_GH_DELAY
    rm "$promote_fixture/bin/timeout"

    mv "$promote_support" "$promote_fixture/support.saved"
    promotion_case success 11
    [[ "$promotion_output" = *'missing sibling dev-flow-support'* ]] || fail 'missing sibling lacked diagnostic'
    [ ! -s "$PROMOTE_LOG" ] || fail 'missing sibling reached GitHub'
    mv "$promote_fixture/support.saved" "$promote_support"

    # One success runs the actual run-record.mjs and strict validator in a
    # temporary Git repo, proving promotion/outcome/chain are written together.
    rm -rf "$promote_support"
    ln -s "$repo_root/ai/skills/universal/dev-flow-support/assets" "$promote_support"
    real_writer="$promote_support/run-record.mjs"
    state="$PWD/.git/dev-flow-v2"
    mkdir -p "$state/slates/s-promote"
    WRITER="$real_writer" node --input-type=module >"$state/slates/s-promote/plan.json" <<'JS'
const { chainDigest } = await import(process.env.WRITER)
const policy = {
  rigor:'deep',rigor_source:'default',
  caps:{challenge:1,review:1,integration:1,remediation:1,min_rounds:1,wall_clock_min:60},
  breadth:{max_agent_runs:20,max_parallel_agents:1},strategy:'plan',strategy_source:'default',
  role_tiers:{orchestrator:'apex',implementer:'frontier',challenger:'apex',reviewer:'frontier',integrator:'economy'},operator_pins:[],
}
const plan = {
  base_sha:'a'.repeat(40),policy,dispatcher:{kind:'interactive',parallel_cap:1,foreman_max_parallel:null},
  issues:[{number:493,title:'Promotion',url:'https://example.test/issues/493',verdict:'valid',candidate_files:['f.txt'],blocked_by:[]}],
  overlaps:[],waves:[{number:1,issues:[493]}],
  lanes:[{lane:'l493',issue:493,wave:1,branch:'493-l',run_id:'run-promote',fence:[{path:'f.txt'}],expansions:[]}],
}
const at='2026-01-01T00:00:00Z',reason='fixture'
console.log(JSON.stringify({schema:1,slate_id:'s-promote',revisions:[{seq:0,prev_digest:'genesis',digest:chainDigest({seq:0,plan,at,reason},'genesis'),at,reason,plan}]}))
JS
    jq -n '{schema:2,run_id:"run-promote",initiated_by:"human",started_at:"2026-01-01T00:00:00Z",
      stage_transitions:[{stage:"kickoff",entered_at:"2026-01-01T00:00:00Z"}],interventions:[],outcome:null,pr:null,
      evidence_comments:[],evidence_registrations:[],pr_bindings:[],outcome_transitions:[],settlements:[],promotion:null,receipts:[]}' \
        >"$PROMOTE_RECORD/run.json"
    token="$(node "$real_writer" lock acquire --slate s-promote --session alice --issues 493)"
    # Leaving challenge is a bound stage advance (harmon-devkit#958): bind the
    # run to its lane branch at generation 1 for that one transition, then
    # remove the binding so the rest of the fixture is unchanged.
    promote_pointer="$(bash "$repo_root/ai/skills/universal/orchestrate/assets/dev-flow-monitor.sh" active-path --branch 493-l --repo-root "$PWD")"
    promote_bound=()
    for stage in claim implement verify challenge security integration; do
        if [ "$stage" = security ]; then
            printf '{"branch":"493-l"}\n' >"$PROMOTE_RECORD/branch.json"
            mkdir -p "$(dirname "$promote_pointer")"
            printf '{"version":1,"run_id":"run-promote","branch":"493-l","generation":1}\n' >"$promote_pointer"
            promote_bound=(--from-stage challenge --generation 1 --record-digest "sha256:$(node -e 'process.stdout.write(require("crypto").createHash("sha256").update(require("fs").readFileSync(process.argv[1])).digest("hex"))' "$PROMOTE_RECORD/run.json")")
        fi
        node "$real_writer" transition --slate s-promote --session alice --owner-token "$token" \
            --run-id run-promote --stage "$stage" --exit fixture --at 2026-01-01T00:01:00Z ${promote_bound[@]+"${promote_bound[@]}"} >/dev/null
        if [ "$stage" = security ]; then rm "$PROMOTE_RECORD/branch.json" "$promote_pointer"; fi
        promote_bound=()
    done
    node "$real_writer" bind-pr --slate s-promote --session alice --owner-token "$token" \
        --run-id run-promote --number 493 --url https://example.test/pr/493 --at 2026-01-01T00:02:00Z >/dev/null
    cp "$state/locks/s-promote.json" "$promote_fixture/lock.before"
    node "$real_writer" lock check --slate s-promote --session alice --owner-token "$token" >/dev/null
    cmp -s "$state/locks/s-promote.json" "$promote_fixture/lock.before" || fail 'lock check wrote state'
    if node "$real_writer" lock check --slate s-promote --session alice --owner-token stale 2>/dev/null; then
        fail 'real owner validation accepted stale token'
    fi
    export PROMOTE_CASE=success
    : >"$PROMOTE_LOG"
    stale_rc=0
    stale_output="$(promote_call 2>&1)" || stale_rc=$?
    [ "$stale_rc" -eq 16 ] || fail "real stale owner must refuse pre-mutation: $stale_output"
    ! grep -q '^pr ready ' "$PROMOTE_LOG" || fail 'real stale owner reached ready'
    cmp -s "$state/locks/s-promote.json" "$promote_fixture/lock.before" || fail 'refused owner check wrote lock'
    cp -R "$state" "$promote_fixture/state-before-precheck"
    jq -n --arg head "$PROMOTE_HEAD" '{status:"pass",condition:"ready",head:$head,fingerprint:"fp"}' >"$promote_fixture/pass.json"
    node "$real_writer" promote --check --slate s-promote --session alice --owner-token "$token" \
        --run-id run-promote --head "$PROMOTE_HEAD" --fingerprint fp --gate "$promote_fixture/pass.json" --at 2026-01-01T00:03:00Z >/dev/null
    diff -r "$state" "$promote_fixture/state-before-precheck" >/dev/null ||
        fail 'successful promotion precheck changed durable state'
    cp "$PROMOTE_RECORD/owner-slate" "$promote_fixture/owner-before-foreign-precheck"
    printf 'other-slate\n' >"$PROMOTE_RECORD/owner-slate"
    : >"$PROMOTE_LOG"
    foreign_rc=0
    foreign_output="$("$promote_assets/promote.sh" --repo example/repo --pr 493 --head "$PROMOTE_HEAD" \
        --record "$PROMOTE_RECORD" --integration-cap 1 --remediation-cap 1 --codex-recheck checker.json \
        --slate s-promote --session alice --owner-token "$token" --run-id run-promote 2>&1)" || foreign_rc=$?
    [ "$foreign_rc" -eq 16 ] || fail "real foreign owner must refuse pre-mutation: $foreign_output"
    ! grep -q '^pr ready ' "$PROMOTE_LOG" || fail 'real foreign owner reached ready'
    ! grep -q '^pr ready --undo ' "$PROMOTE_LOG" || fail 'real foreign owner attempted undo'
    cp "$promote_fixture/owner-before-foreign-precheck" "$PROMOTE_RECORD/owner-slate"
    export PROMOTE_CASE=success
    printf 'draft\n' >"$PROMOTE_STATE"
    rm -f "$PROMOTE_STATE.count"
    reset_promote_labels
    : >"$PROMOTE_LOG"
    real_rc=0
    real_output="$("$promote_assets/promote.sh" --repo example/repo --pr 493 --head "$PROMOTE_HEAD" \
        --record "$PROMOTE_RECORD" --integration-cap 1 --remediation-cap 1 --codex-recheck checker.json \
        --slate s-promote --session alice --owner-token "$token" --run-id run-promote 2>&1)" || real_rc=$?
    [ "$real_rc" -eq 0 ] || fail "real promotion writer failed: $real_output"
    jq -e 'any(.issue.labels[]; .name == "merge-ready") and all(.issue.labels[]; .name != "parked") and any(.prs["493"].labels[]; .name == "merge-ready") and all(.prs["493"].labels[]; .name != "parked")' \
        "$PROMOTE_LABELS" >/dev/null || fail "promote.sh did not apply merge-ready via lifecycle-labels.sh: $(cat "$PROMOTE_LABELS")"
    jq -e --arg head "$PROMOTE_HEAD" '.outcome == "ready-for-review" and .promotion.head == $head and
        .promotion.gate_fingerprint == "fp" and (.outcome_transitions | length) == 1' \
        "$PROMOTE_RECORD/run.json" >/dev/null || fail 'real promote omitted promotion/outcome/chain'
    node "$validator" run "$PROMOTE_RECORD/run.json" --receipts "$PROMOTE_RECORD/run.json" --no-adjudications >/dev/null ||
        fail 'real promote produced invalid run record'
    # A valid ended record is refused by the real precheck before either GitHub
    # mutation, even when the gate still reports a draft PR as ready.
    printf 'draft\n' >"$PROMOTE_STATE"
    rm -f "$PROMOTE_STATE.count"
    reset_promote_labels
    : >"$PROMOTE_LOG"
    ended_rc=0
    ended_output="$("$promote_assets/promote.sh" --repo example/repo --pr 493 --head "$PROMOTE_HEAD" \
        --record "$PROMOTE_RECORD" --integration-cap 1 --remediation-cap 1 --codex-recheck checker.json \
        --slate s-promote --session alice --owner-token "$token" --run-id run-promote 2>&1)" || ended_rc=$?
    [ "$ended_rc" -eq 16 ] || fail "real ended run must refuse pre-mutation: $ended_output"
    ! grep -q '^pr ready ' "$PROMOTE_LOG" || fail 'real ended run reached ready'
    ! grep -q '^pr ready --undo ' "$PROMOTE_LOG" || fail 'real ended run attempted undo'

    # #1952 AC2 / Ruling (3): promote.sh refuses (exit 16, before gh pr ready) when claim:*
    # remains on the issue, the delivery PR, or a sibling delivery PR. Integration stage is allowed.
    # Also verify promote.sh fires unpromote when the gate fails on red CI or late review.
    for blocker_case in issue-claim pr-claim sibling-claim issue-stage pr-stage; do
        printf 'draft\n' >"$PROMOTE_STATE"
        rm -f "$PROMOTE_STATE.count"
        : >"$PROMOTE_LOG"
        export PROMOTE_CASE=success
        case "$blocker_case" in
        issue-claim)
            cat >"$PROMOTE_LABELS" <<'JSON'
{"issue":{"state":"OPEN","labels":[{"name":"claim:claude"}],"assignees":[],"closedByPullRequestsReferences":[]},"prs":{"493":{"number":493,"state":"OPEN","isDraft":true,"isCrossRepository":false,"headRefName":"493-l","labels":[]}}}
JSON
            ;;
        pr-claim)
            cat >"$PROMOTE_LABELS" <<'JSON'
{"issue":{"state":"OPEN","labels":[],"assignees":[],"closedByPullRequestsReferences":[]},"prs":{"493":{"number":493,"state":"OPEN","isDraft":true,"isCrossRepository":false,"headRefName":"493-l","labels":[{"name":"claim:claude"}]}}}
JSON
            ;;
        sibling-claim)
            cat >"$PROMOTE_LABELS" <<'JSON'
{"issue":{"state":"OPEN","labels":[],"assignees":[],"closedByPullRequestsReferences":[]},"prs":{"493":{"number":493,"state":"OPEN","isDraft":true,"isCrossRepository":false,"headRefName":"493-l","labels":[]},"494":{"number":494,"state":"OPEN","isDraft":true,"isCrossRepository":false,"headRefName":"493-l","labels":[{"name":"claim:claude"}]}}}
JSON
            ;;
        issue-stage)
            cat >"$PROMOTE_LABELS" <<'JSON'
{"issue":{"state":"OPEN","labels":[{"name":"stage:integration"}],"assignees":[],"closedByPullRequestsReferences":[]},"prs":{"493":{"number":493,"state":"OPEN","isDraft":true,"isCrossRepository":false,"headRefName":"493-l","labels":[]}}}
JSON
            ;;
        pr-stage)
            cat >"$PROMOTE_LABELS" <<'JSON'
{"issue":{"state":"OPEN","labels":[],"assignees":[],"closedByPullRequestsReferences":[]},"prs":{"493":{"number":493,"state":"OPEN","isDraft":true,"isCrossRepository":false,"headRefName":"493-l","labels":[{"name":"stage:integration"}]}}}
JSON
            ;;
        esac
        # Re-open run.json as non-terminal for precheck rehearsal to reach label check.
        jq '.outcome = null | .promotion = null | .outcome_transitions = []' "$PROMOTE_RECORD/run.json" >"$promote_fixture/run.reopen"
        mv "$promote_fixture/run.reopen" "$PROMOTE_RECORD/run.json"
        b_rc=0
        b_out="$("$promote_assets/promote.sh" --repo example/repo --pr 493 --head "$PROMOTE_HEAD" \
            --record "$PROMOTE_RECORD" --integration-cap 1 --remediation-cap 1 --codex-recheck checker.json \
            --slate s-promote --session alice --owner-token "$token" --run-id run-promote 2>&1)" || b_rc=$?
        if [[ "$blocker_case" = *-stage ]]; then
            [ "$b_rc" -eq 0 ] || fail "integration stage must not block promotion: $b_out"
        else
            [ "$b_rc" -eq 16 ] || fail "promote.sh ($blocker_case) must exit 16 (got $b_rc): $b_out"
            ! grep -q '^pr ready ' "$PROMOTE_LOG" || fail "promote.sh ($blocker_case) must not call gh pr ready"
        fi
    done

    for gate_fail in checks-failing changes-requested; do
        export PROMOTE_CASE="$gate_fail"
        printf 'draft\n' >"$PROMOTE_STATE"
        rm -f "$PROMOTE_STATE.count"
        : >"$PROMOTE_LOG"
        cat >"$PROMOTE_LABELS" <<'JSON'
{"issue":{"state":"OPEN","labels":[{"name":"merge-ready"}],"assignees":[],"closedByPullRequestsReferences":[]},"prs":{"493":{"number":493,"state":"OPEN","isDraft":true,"isCrossRepository":false,"headRefName":"493-l","labels":[{"name":"merge-ready"}]}}}
JSON
        gf_rc=0
        gf_out="$(promote_call 2>&1)" || gf_rc=$?
        [ "$gf_rc" -eq 10 ] || fail "promote.sh ($gate_fail) must exit 10 (got $gf_rc): $gf_out"
        jq -e 'all(.issue.labels[]; .name != "merge-ready") and all(.prs["493"].labels[]; .name != "merge-ready")' \
            "$PROMOTE_LABELS" >/dev/null || fail "promote.sh ($gate_fail) did not unpromote stale merge-ready: $(cat "$PROMOTE_LABELS")"
    done

    # F1: base advance after ready flip causes fresh promoted gate check to fail -> merge-ready withheld, exit 11.
    export PROMOTE_CASE=promoted-behind
    printf 'draft\n' >"$PROMOTE_STATE"
    rm -f "$PROMOTE_STATE.count" "$PROMOTE_STATE.promoted_count"
    reset_promote_labels
    : >"$PROMOTE_LOG"
    jq '.outcome = null | .promotion = null | .outcome_transitions = []' "$PROMOTE_RECORD/run.json" >"$promote_fixture/run.reopen"
    mv "$promote_fixture/run.reopen" "$PROMOTE_RECORD/run.json"
    pb_rc=0
    pb_out="$("$promote_assets/promote.sh" --repo example/repo --pr 493 --head "$PROMOTE_HEAD" \
        --record "$PROMOTE_RECORD" --integration-cap 1 --remediation-cap 1 --codex-recheck checker.json \
        --slate s-promote --session alice --owner-token "$token" --run-id run-promote 2>&1)" || pb_rc=$?
    [ "$pb_rc" -eq 11 ] || fail "promote.sh (promoted-behind) must exit 11 (got $pb_rc): $pb_out"
    [[ "$pb_out" == *BLOCKER* ]] && [[ "$pb_out" == *behind-base* ]] ||
        fail "promote.sh (promoted-behind) must report BLOCKER naming behind-base: $pb_out"
    jq -e '.outcome == "ready-for-review"' "$PROMOTE_RECORD/run.json" >/dev/null ||
        fail "promote.sh (promoted-behind) should keep promotion recorded"
    jq -e 'all(.issue.labels[]; .name != "merge-ready") and all(.prs["493"].labels[]; .name != "merge-ready")' \
        "$PROMOTE_LABELS" >/dev/null || fail "promote.sh (promoted-behind) must withhold merge-ready: $(cat "$PROMOTE_LABELS")"

    # K2: PR/issue already carry merge-ready (e.g. manual demotion without cleanup) and first promoted check fails -> withdraw merge-ready and exit 11.
    export PROMOTE_CASE=promoted-behind
    printf 'draft\n' >"$PROMOTE_STATE"
    rm -f "$PROMOTE_STATE.count" "$PROMOTE_STATE.promoted_count"
    cat >"$PROMOTE_LABELS" <<'JSON'
{"issue":{"state":"OPEN","labels":[{"name":"merge-ready"}],"assignees":[],"closedByPullRequestsReferences":[]},"prs":{"493":{"number":493,"state":"OPEN","isDraft":true,"isCrossRepository":false,"headRefName":"493-l","labels":[{"name":"merge-ready"}]}}}
JSON
    : >"$PROMOTE_LOG"
    jq '.outcome = null | .promotion = null | .outcome_transitions = []' "$PROMOTE_RECORD/run.json" >"$promote_fixture/run.reopen"
    mv "$promote_fixture/run.reopen" "$PROMOTE_RECORD/run.json"
    k2_rc=0
    k2_out="$("$promote_assets/promote.sh" --repo example/repo --pr 493 --head "$PROMOTE_HEAD" \
        --record "$PROMOTE_RECORD" --integration-cap 1 --remediation-cap 1 --codex-recheck checker.json \
        --slate s-promote --session alice --owner-token "$token" --run-id run-promote 2>&1)" || k2_rc=$?
    [ "$k2_rc" -eq 11 ] || fail "promote.sh (K2 promoted-behind with pre-existing merge-ready) must exit 11 (got $k2_rc): $k2_out"
    [[ "$k2_out" == *BLOCKER* ]] && [[ "$k2_out" == *'fresh promoted gate check failed (behind-base)'* ]] && [[ "$k2_out" == *'readiness withdrawn'* ]] ||
        fail "promote.sh (K2) must report BLOCKER naming fresh promoted gate check failed (behind-base) and readiness withdrawn: $k2_out"
    jq -e '.outcome == "ready-for-review"' "$PROMOTE_RECORD/run.json" >/dev/null ||
        fail "promote.sh (K2) should keep promotion recorded"
    jq -e 'all(.issue.labels[]; .name != "merge-ready") and all(.prs["493"].labels[]; .name != "merge-ready")' \
        "$PROMOTE_LABELS" >/dev/null || fail "promote.sh (K2) must withdraw pre-existing merge-ready on issue and PR: $(cat "$PROMOTE_LABELS")"

    # H1: post-label promoted gate failure (PR closed, returned to draft, or head drifted) -> unpromote + exit 11.
    for post_case in closed-after-label draft-after-label head-after-label; do
        expected_cond=head-mismatch
        case "$post_case" in
        closed-after-label) expected_cond=pr-not-open ;;
        draft-after-label) expected_cond=pr-draft ;;
        esac
        export PROMOTE_CASE="$post_case"
        printf 'draft\n' >"$PROMOTE_STATE"
        rm -f "$PROMOTE_STATE.count" "$PROMOTE_STATE.promoted_count"
        reset_promote_labels
        : >"$PROMOTE_LOG"
        jq '.outcome = null | .promotion = null | .outcome_transitions = []' "$PROMOTE_RECORD/run.json" >"$promote_fixture/run.reopen"
        mv "$promote_fixture/run.reopen" "$PROMOTE_RECORD/run.json"
        pc_rc=0
        pc_out="$("$promote_assets/promote.sh" --repo example/repo --pr 493 --head "$PROMOTE_HEAD" \
            --record "$PROMOTE_RECORD" --integration-cap 1 --remediation-cap 1 --codex-recheck checker.json \
            --slate s-promote --session alice --owner-token "$token" --run-id run-promote 2>&1)" || pc_rc=$?
        [ "$pc_rc" -eq 11 ] || fail "promote.sh ($post_case) must exit 11 (got $pc_rc): $pc_out"
        [[ "$pc_out" == *BLOCKER* ]] && [[ "$pc_out" == *"$expected_cond"* ]] && [[ "$pc_out" == *'readiness withdrawn'* ]] ||
            fail "promote.sh ($post_case) must report BLOCKER naming $expected_cond and readiness withdrawn: $pc_out"
        jq -e '.outcome == "ready-for-review"' "$PROMOTE_RECORD/run.json" >/dev/null ||
            fail "promote.sh ($post_case) should keep promotion recorded"
        jq -e 'all(.issue.labels[]; .name != "merge-ready") and all(.prs["493"].labels[]; .name != "merge-ready")' \
            "$PROMOTE_LABELS" >/dev/null || fail "promote.sh ($post_case) must withdraw merge-ready: $(cat "$PROMOTE_LABELS")"
    done

    # J1: promote.sh on a cross-repository PR reaches gh pr ready and exits 0 without applying merge-ready.
    export PROMOTE_CASE=success
    printf 'draft\n' >"$PROMOTE_STATE"
    rm -f "$PROMOTE_STATE.count" "$PROMOTE_STATE.promoted_count"
    cat >"$PROMOTE_LABELS" <<'JSON'
{"issue":{"state":"OPEN","labels":[],"assignees":[],"closedByPullRequestsReferences":[]},"prs":{"493":{"number":493,"state":"OPEN","isDraft":true,"isCrossRepository":true,"headRefName":"493-l","labels":[]}}}
JSON
    : >"$PROMOTE_LOG"
    jq '.outcome = null | .promotion = null | .outcome_transitions = []' "$PROMOTE_RECORD/run.json" >"$promote_fixture/run.reopen"
    mv "$promote_fixture/run.reopen" "$PROMOTE_RECORD/run.json"
    j1_rc=0
    j1_out="$("$promote_assets/promote.sh" --repo example/repo --pr 493 --head "$PROMOTE_HEAD" \
        --record "$PROMOTE_RECORD" --integration-cap 1 --remediation-cap 1 --codex-recheck checker.json \
        --slate s-promote --session alice --owner-token "$token" --run-id run-promote 2>&1)" || j1_rc=$?
    [ "$j1_rc" -eq 0 ] || fail "promote.sh (cross-repository J1) must exit 0 (got $j1_rc): $j1_out"
    [ "$(grep -c '^pr ready 493 ' "$PROMOTE_LOG")" = 1 ] || fail "promote.sh (cross-repository J1) did not call gh pr ready"
    jq -e '.outcome == "ready-for-review"' "$PROMOTE_RECORD/run.json" >/dev/null || fail "promote.sh (J1) did not record promotion"
    jq -e 'all(.issue.labels[]; .name != "merge-ready") and all(.prs["493"].labels[]; .name != "merge-ready")' \
        "$PROMOTE_LABELS" >/dev/null || fail "promote.sh (J1) must not add merge-ready for cross-repo PR: $(cat "$PROMOTE_LABELS")"

    # J2: lifecycle-labels.sh promote fails after applying merge-ready -> abort_post_record_readiness withdraws merge-ready and exits 11.
    export PROMOTE_CASE=label-fail-after-apply
    printf 'draft\n' >"$PROMOTE_STATE"
    rm -f "$PROMOTE_STATE.count" "$PROMOTE_STATE.promoted_count"
    reset_promote_labels
    : >"$PROMOTE_LOG"
    jq '.outcome = null | .promotion = null | .outcome_transitions = []' "$PROMOTE_RECORD/run.json" >"$promote_fixture/run.reopen"
    mv "$promote_fixture/run.reopen" "$PROMOTE_RECORD/run.json"
    j2_rc=0
    j2_out="$("$promote_assets/promote.sh" --repo example/repo --pr 493 --head "$PROMOTE_HEAD" \
        --record "$PROMOTE_RECORD" --integration-cap 1 --remediation-cap 1 --codex-recheck checker.json \
        --slate s-promote --session alice --owner-token "$token" --run-id run-promote 2>&1)" || j2_rc=$?
    [ "$j2_rc" -eq 11 ] || fail "promote.sh (J2 label-fail-after-apply) must exit 11 (got $j2_rc): $j2_out"
    [[ "$j2_out" == *BLOCKER* ]] && [[ "$j2_out" == *'readiness withdrawn'* ]] ||
        fail "promote.sh (J2 label-fail-after-apply) must report BLOCKER + readiness withdrawn: $j2_out"
    jq -e '.outcome == "ready-for-review"' "$PROMOTE_RECORD/run.json" >/dev/null || fail "promote.sh (J2) should keep promotion recorded"
    jq -e 'all(.issue.labels[]; .name != "merge-ready") and all(.prs["493"].labels[]; .name != "merge-ready")' \
        "$PROMOTE_LABELS" >/dev/null || fail "promote.sh (J2) must withdraw merge-ready after promote helper failure: $(cat "$PROMOTE_LABELS")"
)

echo "integration readiness gate + gh-ro + gh-write-broker + promote: PASS"
