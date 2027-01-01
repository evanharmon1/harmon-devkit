#!/usr/bin/env bash
# Hermetic regression tests for the integrator's Codex cloud-review classifier
# (formerly the shepherd stage's; renamed with the stage, see specs/dev-flow-v2.md).

set -euo pipefail

unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE \
    GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
helper="${repo_root}/ai/skills/universal/integrate/assets/check-codex-cloud-review.sh"
driver_source="${repo_root}/ai/skills/universal/integrate/assets/drive-codex-cycle.sh"
test_tmp="$(mktemp -d -t integrate-codex-test-XXXXXX)"
trap 'rm -rf "$test_tmp"' EXIT

# Every optional timeout array expansion must be guarded for bash 3.2 with set -u.
python3 - "$driver_source" <<'PYARRAY'
import re
import sys
from pathlib import Path

source = Path(sys.argv[1]).read_text()
for name in ('timeout_args', 'reserve_timeout_args'):
    guarded = '${' + name + '[@]+"${' + name + '[@]}"}'
    assert guarded in source, f'{name}: no guarded expansion found'
    assert not re.search(r'\$\{' + name + r'\[@\]\}', source.replace(guarded, '')), f'{name}: unguarded expansion'
PYARRAY

# #1471: bash 3.2 scans quoted heredocs inside command substitutions for
# backquotes. Keep every such checker heredoc backquote-free, including comments.
python3 - "$helper" <<'PYGUARD'
from pathlib import Path
import re
import sys

source = Path(sys.argv[1]).read_text()
blocks = re.findall(r"\$\(\s*\n\s*cat <<'([^']+)'\n(.*?)\n\1\n\)", source, re.S)
assert blocks, "checker command-substitution heredoc guard matched no blocks"
for delimiter, body in blocks:
    assert chr(96) not in body, f"{delimiter}: backquote breaks bash 3.2 parsing"
PYGUARD
if /bin/bash -c '[[ $BASH_VERSION == 3.2* ]]'; then
    /bin/bash -n "$helper"
fi

# Exercise the owner driver before the classifier fixtures replace PATH/cwd.
# Use the real checker for timing, invalid-state carry and the budget cases.
# The trigger broker and GitHub are always offline doubles.
driver_tests() (
    unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE \
        GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX
    driver_tmp="$test_tmp/driver"
    mkdir -p "$driver_tmp/assets/integrate/assets" "$driver_tmp/assets/dev-flow-support/assets" "$driver_tmp/bin"
    cp "$repo_root/ai/skills/universal/integrate/assets/drive-codex-cycle.sh" "$driver_tmp/assets/integrate/assets/"
    driver="$driver_tmp/assets/integrate/assets/drive-codex-cycle.sh"
    driver_clone="$driver_tmp/target"
    git init -q "$driver_clone"
    common="$driver_clone/.git"
    mkdir -p "$common/dev-flow-v2/runs/run-test"
    export DRIVER_LOG="$driver_tmp/steps" DRIVER_HEAD=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
    export DRIVER_STATE="$common/integrate-codex/another/project/37.json" DRIVER_CASE=clean
    export DRIVER_CHECKER="$helper"
    export DRIVER_NODE="$(command -v node)" DRIVER_TIMEOUT="$(command -v timeout || command -v gtimeout)"
    export DRIVER_DATE="$(command -v date)" DRIVER_SLEEP="$(command -v sleep)" DRIVER_CLOCK="$driver_tmp/clock"
    export DRIVER_BROKER="$repo_root/ai/skills/universal/integrate/assets/gh-write-broker.sh"
    ln -s "$repo_root/ai/skills/universal/dev-flow-support/assets/run-record.mjs" \
        "$driver_tmp/assets/dev-flow-support/assets/run-record.mjs"
    mkdir -p "$common/dev-flow-v2/locks"
    "$DRIVER_NODE" --input-type=module - "$common/dev-flow-v2/locks/slate-test.json" <<'JS'
import { createHash } from 'node:crypto';
import { writeFileSync } from 'node:fs';
writeFileSync(process.argv[2], JSON.stringify({ schema: 1, slate_id: 'slate-test', session: 'owner',
  milestone: null, issues: [37], acquired_at: '2026-01-01T00:00:00Z',
  owner_token_digest: createHash('sha256').update('test-token').digest('hex') }));
JS
    cp "$common/dev-flow-v2/locks/slate-test.json" "$driver_tmp/lock.json"
    cat >"$driver_tmp/assets/integrate/assets/check-codex-cloud-review.sh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
step=$1
shift
printf '%s\n' "$step" >>"$DRIVER_LOG"
case "$step" in
trigger-timing)
    exec "$DRIVER_CHECKER" trigger-timing "$@" ;;
carry)
    if [ ! -e "$DRIVER_STATE" ] || [ "$DRIVER_CASE" = invalid-state ]; then
        exec "$DRIVER_CHECKER" carry "$@"
    fi
    case "$DRIVER_CASE" in carry | parent-carry | fresh | identity) exit 0 ;; esac
    exit 17 ;;
reserve)
    case "$DRIVER_CASE" in real-*) exec "$DRIVER_CHECKER" reserve "$@" ;; esac
    [ "$DRIVER_CASE" != failed-reserve ] || exit 8
    supplied_attempt=1
    supplied_cap=
    supplied_exempt_cap=
    supplied_timeout=
    while [ "$#" -gt 0 ]; do
        case "$1" in
        --attempt) supplied_attempt=$2 ;;
        --integration-cap) supplied_cap=$2 ;;
        --integration-exempt-cap) supplied_exempt_cap=$2 ;;
        --timeout-min) supplied_timeout=$2 ;;
        esac
        shift
    done
    printf '%s\n' "$supplied_timeout" >"$DRIVER_LOG.timeout"
    if [ "$DRIVER_CASE" = retry-timeout ]; then
        persisted=$(jq -r '.timeout_min' "$DRIVER_STATE")
        [ -z "$supplied_timeout" ] || [ "$supplied_timeout" = "$persisted" ] || exit 89
        supplied_timeout=$persisted
    fi
    printf '%s:%s\n' "$supplied_cap" "$supplied_exempt_cap" >"$DRIVER_LOG.caps"
    if [ "$DRIVER_CASE" = released ]; then
        jq -e '.phase == "released" and .first_trigger_comment_id == 42' "$DRIVER_STATE" >/dev/null || exit 94
    fi
    mkdir -p "$(dirname "$DRIVER_STATE")"
    printf '{"head":"%s","run_id":"run-test","attempt":%s,"phase":"reserved","timeout_min":%s}\n' "$DRIVER_HEAD" "$supplied_attempt" "${supplied_timeout:-15}" >"$DRIVER_STATE"
    if [ "$DRIVER_CASE" = moved-reserve ]; then touch "$DRIVER_LOG.moved"; fi
    case "$DRIVER_CASE" in lagging-reserve | c-lag-fresh | c-lag-prior-head) touch "$DRIVER_LOG.synced" ;; esac ;;
check)
    supplied_actor=
    supplied_timeout=
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --actor-id ]; then supplied_actor=$2; fi
        if [ "$1" = --timeout-min ]; then supplied_timeout=$2; fi
        shift
    done
    [ "$supplied_actor" = 199175422 ] || exit 93
    if [ "$DRIVER_CASE" = retry-timeout ]; then
        persisted=$(jq -r '.timeout_min' "$DRIVER_STATE")
        [ "$persisted" = 10 ] && { [ -z "$supplied_timeout" ] || [ "$supplied_timeout" = "$persisted" ]; } || exit 89
    fi
    case "$DRIVER_CASE" in
    slow-ci)
        polls=$(cat "$DRIVER_LOG.polled" 2>/dev/null || echo 0)
        if [ "$polls" -lt 2 ]; then echo "$((polls + 1))" >"$DRIVER_LOG.polled"; exit 11; fi ;;
    hung-poll-head)
        sleep 1
        touch "$DRIVER_LOG.hang"
        exit 11 ;;
    pending)
        if [ ! -f "$DRIVER_LOG.polled" ]; then touch "$DRIVER_LOG.polled"; exit 11; fi ;;
    indeterminate) exit 2 ;;
    expired) exit 11 ;;
    polling-expired)
        sleep 4
        exit 11 ;;
    moved-check) touch "$DRIVER_LOG.moved" ;;
    findings) exit 10 ;;
    retry) exit 12 ;;
    esac ;;
*) exit 99 ;;
esac
STUB
    cat >"$driver_tmp/assets/integrate/assets/readiness-gate.sh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' ci >>"$DRIVER_LOG"
[ "$*" = "checks --repo another/project --pr 37 --head $DRIVER_HEAD" ] || exit 95
case "$DRIVER_CASE" in
failed-ci) exit 7 ;;
slow-ci) sleep 3 ;;
required-failed)
    echo '{"status":"fail","condition":"checks-failing"}'
    exit 1 ;;
checks-indeterminate | checks-missing | checks-empty | checks-pending | head-lag)
    if { [ "$DRIVER_CASE" != checks-pending ] && [ "$DRIVER_CASE" != head-lag ]; } || [ "$(cat "$DRIVER_CLOCK")" = 1700000000 ]; then
        printf '{"status":"indeterminate","condition":"%s","head":"%s"}\n' "$DRIVER_CASE" "$DRIVER_HEAD"
        exit 2
    fi ;;
malformed-ci) echo '{}'; exit 0 ;;
advisory-ci)
    printf '{"status":"pass","condition":"checks-passed","head":"%s","reportable_checks":{"failing":["macos-bash-compat"],"total":1}}\n' "$DRIVER_HEAD"
    exit 0 ;;
esac
printf '{"status":"pass","condition":"checks-passed","head":"%s","reportable_checks":{"failing":[],"total":0}}\n' "$DRIVER_HEAD"
STUB
    cat >"$driver_tmp/assets/integrate/assets/gh-write-broker.sh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [ "${BASH_SOURCE[0]}" != "$0" ]; then
    . "$DRIVER_BROKER"
    return 0
fi
printf '%s\n' trigger >>"$DRIVER_LOG"
[ "$*" = 'trigger --repo another/project --pr 37 --common-state' ] || exit 98
[ -f "$DRIVER_LOG.reserved" ] || exit 97
[ "$DRIVER_CASE" != failed-trigger ] || exit 6
STUB
    cat >"$driver_tmp/bin/node" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [ "$1" = --input-type=module ]; then
    printf '%s\n' owner-check >>"$DRIVER_LOG"
    exec "$DRIVER_NODE" "$@"
fi
case "$1" in */lib/*.mjs) exec "$DRIVER_NODE" "$@" ;; esac
kind= parent=
while [ "$#" -gt 0 ]; do
    case "$1" in
    --authority-kind) kind=$2; shift 2 ;;
    --parent-authority-digest) parent=$2; shift 2 ;;
    *) shift ;;
    esac
done
case "$DRIVER_CASE" in
parent-attach | parent-carry | parent-retry-attach | parent-retry-terminal)
    [ "$parent" = "$DRIVER_PARENT" ] || exit 92
    printf '%s %s\n' "$kind" "$parent" >>"$DRIVER_LOG.parents" ;;
parent-retry | parent-retry-reserved)
    # A retry reserve selects its attempt-1 attachment; attach must select
    # the new reservation instead. The real helper rejects the old digest.
    jq -e '.attempt == 2' "$DRIVER_STATE" >/dev/null || exit 90
    case "$kind" in
    reserve) [ "$parent" = "$DRIVER_PARENT" ] || exit 92 ;;
    attach) [ -z "$parent" ] || exit 91 ;;
    *) exit 95 ;;
    esac
    printf '%s %s\n' "$kind" "$parent" >>"$DRIVER_LOG.parents" ;;
*) [ -z "$parent" ] || exit 91 ;;
esac
printf 'capture-%s\n' "$kind" >>"$DRIVER_LOG"
case "$kind" in
reserve)
    [ "$DRIVER_CASE" != failed-capture ] || exit 9
    touch "$DRIVER_LOG.reserved" ;;
attach)
    grep -Fx check "$DRIVER_LOG" >/dev/null || exit 96
    [ "$DRIVER_CASE" != failed-attach ] || exit 5 ;;
carry) ;;
*) exit 95 ;;
esac
STUB
    cat >"$driver_tmp/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [ "$DRIVER_CASE" = hung-head ] || [ -f "$DRIVER_LOG.hang" ]; then exec "$DRIVER_SLEEP" 30; fi
if [[ "$*" == *baseRefOid* ]]; then
    exec git -C "$(dirname "$DRIVER_CHECKER")" rev-parse HEAD
fi
if [ "${1:-}" = api ]; then
    case "$*" in
    *'/issues/37/comments?'*) echo '[[]]'; exit 0 ;;
    *'/pulls/37') echo '{"base":{"ref":"main","sha":"3333333333333333333333333333333333333333"}}'; exit 0 ;;
    *'/compare/1111'*)
        echo compare >>"$DRIVER_LOG"
        case "$DRIVER_CASE" in
        real-failed-compare) exit 1 ;;
        real-exempt) echo '{"status":"ahead","files":[{"filename":"other"}]}'; exit 0 ;;
        esac ;;
    esac
    case "$DRIVER_CASE" in
    real-*) echo '{"status":"ahead","files":[{"filename":"reviewed"}]}'; exit 0 ;;
    c-superseded)
        printf '{"status":"diverged"}\n'
        exit 0
        ;;
    c-compare-unreadable) exit 1 ;;
    *)
        printf '{"status":"ahead"}\n'
        exit 0
        ;;
    esac
fi
head=$DRIVER_HEAD
state=OPEN
is_draft=true
case "$DRIVER_CASE" in
non-draft-carry | non-draft-new) is_draft=false ;;
closed-carry) state=CLOSED ;;
lagging-resumed | c-superseded | c-compare-unreadable)
    head=9999999999999999999999999999999999999999
    ;;
lagging-reserve | c-lag-fresh | c-lag-prior-head)
    if [ ! -f "$DRIVER_LOG.synced" ]; then
        head=9999999999999999999999999999999999999999
    fi
    ;;
esac
if [ -f "$DRIVER_LOG.moved" ]; then head=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb; fi
jq -cn --arg state "$state" --argjson isDraft "$is_draft" --arg head "$head" \
    '{state:$state,isDraft:$isDraft,headRefOid:$head}'
STUB
    # harmon-devkit#1705: the driver's budgets read a fixture clock, not the
    # wall clock. `date -u +%s` reads it and `sleep N` advances it without
    # waiting, so host load cannot spend a budget. The hanging gh above keeps a
    # real sleep, so a real timeout still has to kill it (exit 124).
    cat >"$driver_tmp/bin/date" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [ "$*" = '-u +%s' ]; then exec cat "$DRIVER_CLOCK"; fi
exec "$DRIVER_DATE" "$@"
STUB
    cat >"$driver_tmp/bin/sleep" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$(($(cat "$DRIVER_CLOCK") + $1))" >"$DRIVER_CLOCK"
STUB
    cat >"$driver_tmp/bin/timeout" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$3" >>"$DRIVER_LOG.timeouts"
exec "$DRIVER_TIMEOUT" "$@"
STUB
    chmod +x "$driver_tmp/bin/"* "$driver_tmp/assets/"*/assets/*.sh
    export PATH="$driver_tmp/bin:$PATH"
    run_driver_case() {
        DRIVER_CASE=$1
        export DRIVER_CASE
        rm -f "$DRIVER_STATE" "$DRIVER_LOG" "$DRIVER_LOG.reserved" "$DRIVER_LOG.moved" "$DRIVER_LOG.synced" "$DRIVER_LOG.caps" "$DRIVER_LOG.timeout" "$DRIVER_LOG.polled" "$DRIVER_LOG.hang" "$DRIVER_LOG.timeouts" "$DRIVER_LOG.parents"
        printf '%s\n' 1700000000 >"$DRIVER_CLOCK"
        cp "$driver_tmp/lock.json" "$common/dev-flow-v2/locks/slate-test.json"
        printf '%s\n' slate-test >"$common/dev-flow-v2/runs/run-test/owner-slate"
        driver_token=test-token
        case "$DRIVER_CASE" in
        wrong-token | wrong-token-carry) driver_token=invalid ;;
        wrong-run-owner) printf '%s\n' another-slate >"$common/dev-flow-v2/runs/run-test/owner-slate" ;;
        unlocked) rm "$common/dev-flow-v2/locks/slate-test.json" ;;
        esac
        trigger=after-ci
        if [ "$DRIVER_CASE" = with-push ]; then trigger=with-push; fi
        int_cap="${DRIVER_INT_CAP:-5}"
        exempt_cap="${DRIVER_EXEMPT_CAP:-5}"
        printf '{"rounds":{"integration":%s,"integration_exempt":%s},"stages":{"integration":{"review_trigger":"%s"}}}\n' \
            "$int_cap" "$exempt_cap" "$trigger" >"$common/dev-flow-v2/runs/run-test/policy.json"
        case "$DRIVER_CASE" in
        retry-timeout)
            mkdir -p "$(dirname "$DRIVER_STATE")"
            printf '{"head":"%s","run_id":"run-test","attempt":1,"phase":"attached","timeout_min":10}\n' "$DRIVER_HEAD" >"$DRIVER_STATE"
            ;;
        fresh | identity)
            jq --arg carry "$DRIVER_CASE" '.stages.integration.finder = [
              {id:"another-finder", carry:"fresh"}, {id:"codex-cloud", carry:$carry}]' \
                "$common/dev-flow-v2/runs/run-test/policy.json" >"$driver_tmp/policy.next"
            mv "$driver_tmp/policy.next" "$common/dev-flow-v2/runs/run-test/policy.json"
            ;;
        esac
        if [ -n "${DRIVER_FINDER_JSON:-}" ]; then
            jq --argjson finder "$DRIVER_FINDER_JSON" '.stages.integration.finder = $finder' \
                "$common/dev-flow-v2/runs/run-test/policy.json" >"$driver_tmp/policy.next"
            mv "$driver_tmp/policy.next" "$common/dev-flow-v2/runs/run-test/policy.json"
        fi
        extra_args=()
        export DRIVER_PARENT=dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd
        case "$DRIVER_CASE" in
        retry-timeout)
            extra_args=(--attempt 2)
            if [ -n "${DRIVER_RETRY_TIMEOUT:-}" ]; then extra_args+=(--timeout-min "$DRIVER_RETRY_TIMEOUT"); fi
            ;;
        parent-attach | parent-carry) extra_args=(--parent-authority-digest "$DRIVER_PARENT") ;;
        parent-retry | parent-retry-reserved | parent-retry-attach | parent-retry-terminal)
            extra_args=(--attempt 2 --parent-authority-digest "$DRIVER_PARENT")
            ;;
        invalid-parent) extra_args=(--parent-authority-digest invalid) ;;
        esac
        case "$DRIVER_CASE" in
        carry | not-carried | invalid-state | wrong-token-carry | wrong-run-owner | parent-carry | identity)
            mkdir -p "$(dirname "$DRIVER_STATE")"
            printf '%s\n' '{}' >"$DRIVER_STATE"
            ;;
        released)
            printf '{"head":"%s","run_id":"run-test","attempt":1,"phase":"released","first_trigger_comment_id":42}\n' \
                "$DRIVER_HEAD" >"$DRIVER_STATE"
            ;;
        parent-attach | fresh)
            mkdir -p "$(dirname "$DRIVER_STATE")"
            state_head=$DRIVER_HEAD
            if [ "$DRIVER_CASE" = fresh ]; then state_head=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb; fi
            printf '{"head":"%s","run_id":"run-test","attempt":1,"phase":"attached"}\n' \
                "$state_head" >"$DRIVER_STATE"
            ;;
        parent-retry-reserved | parent-retry-attach | parent-retry-terminal)
            mkdir -p "$(dirname "$DRIVER_STATE")"
            case "$DRIVER_CASE" in
            parent-retry-reserved) state_phase=reserved ;;
            parent-retry-attach) state_phase=attached ;;
            parent-retry-terminal) state_phase=terminal ;;
            esac
            printf '{"head":"%s","run_id":"run-test","attempt":2,"phase":"%s"}\n' \
                "$DRIVER_HEAD" "$state_phase" >"$DRIVER_STATE"
            ;;
        esac
        case "${DRIVER_SEED_STATE:-none}" in
        carry)
            mkdir -p "$(dirname "$DRIVER_STATE")"
            printf '%s\n' '{}' >"$DRIVER_STATE"
            ;;
        attached)
            mkdir -p "$(dirname "$DRIVER_STATE")"
            printf '{"head":"%s","run_id":"run-test","attempt":1,"phase":"attached"}\n' \
                "$DRIVER_HEAD" >"$DRIVER_STATE"
            ;;
        prior-head)
            mkdir -p "$(dirname "$DRIVER_STATE")"
            printf '{"head":"cccccccccccccccccccccccccccccccccccccccc","run_id":"run-test","attempt":1,"phase":"attached"}\n' \
                >"$DRIVER_STATE"
            ;;
        esac
        case "$DRIVER_CASE" in
        real-*)
            mkdir -p "$(dirname "$DRIVER_STATE")"
            cp "$driver_tmp/seed.json" "$DRIVER_STATE"
            rm -f "${DRIVER_STATE%.json}.spend.json"
            if [[ "$DRIVER_CASE" == real-retry* ]]; then extra_args=(--attempt 2); fi
            ;;
        esac
        if "$driver" --repo another/project --pr 37 --head "$DRIVER_HEAD" \
            --repo-dir "$driver_clone" --slate slate-test --session owner --owner-token "$driver_token" \
            --run-id run-test --wait-seconds 4 --interval-seconds 1 \
            ${extra_args[@]+"${extra_args[@]}"} >"$driver_tmp/output" 2>&1; then
            driver_rc=0
        else
            driver_rc=$?
        fi
    }
    assert_driver() {
        [ "$driver_rc" -eq "$1" ] || {
            cat "$driver_tmp/output" >&2
            echo "driver $DRIVER_CASE: expected $1, got $driver_rc" >&2
            exit 1
        }
        actual=$(cat "$DRIVER_LOG")
        expected=owner-check
        if [ -n "$2" ]; then expected+=$'\n'"$2"; fi
        [ "$actual" = "$expected" ] || {
            printf 'driver %s: unexpected steps\n%s\n' "$DRIVER_CASE" "$actual" >&2
            exit 1
        }
    }
    clean_steps=$'trigger-timing\nci\nreserve\ncapture-reserve\ntrigger\ncheck\ncapture-attach'
    for owner_case in wrong-token wrong-token-carry wrong-run-owner unlocked; do
        run_driver_case "$owner_case"
        assert_driver 1 ''
        if [ -f "$DRIVER_STATE" ]; then
            [ "$(cat "$DRIVER_STATE")" = '{}' ] || exit 1
        fi
    done
    run_driver_case clean
    assert_driver 0 "$clean_steps"
    [ "$(cat "$DRIVER_LOG.timeout")" = 15 ] || {
        echo 'attempt 1 omitted its default timeout' >&2; exit 1
    }
    [ -f "$DRIVER_STATE" ] || exit 1
    # Track-work is not staged beside integrate here (the subshell below stages
    # it), so the driver takes its designed fallback: say why, then trigger.
    grep -Fq 'stage:integration not added: missing ' "$driver_tmp/output" || exit 1
    run_driver_case retry-timeout
    assert_driver 0 $'trigger-timing\ncarry\nci\nreserve\ncapture-reserve\ntrigger\ncheck\ncapture-attach'
    DRIVER_RETRY_TIMEOUT=10 run_driver_case retry-timeout
    assert_driver 0 $'trigger-timing\ncarry\nci\nreserve\ncapture-reserve\ntrigger\ncheck\ncapture-attach'
    DRIVER_RETRY_TIMEOUT=11 run_driver_case retry-timeout
    assert_driver 89 $'trigger-timing\ncarry\nci\nreserve'
    DRIVER_FINDER_JSON='[{"id":"codex-cloud","budget":1}]' run_driver_case carry
    assert_driver 0 $'trigger-timing\ncarry\ncapture-carry\ncheck'
    run_driver_case identity
    assert_driver 0 $'trigger-timing\ncarry\ncapture-carry\ncheck'
    run_driver_case fresh
    assert_driver 0 "$clean_steps"
    run_driver_case parent-attach
    assert_driver 0 $'trigger-timing\ncarry\ncheck\ncapture-attach'
    [ "$(cat "$DRIVER_LOG.parents")" = "attach $DRIVER_PARENT" ] || exit 1
    run_driver_case parent-carry
    assert_driver 0 $'trigger-timing\ncarry\ncapture-carry\ncheck'
    [ "$(cat "$DRIVER_LOG.parents")" = "carry $DRIVER_PARENT" ] || exit 1
    run_driver_case parent-retry
    assert_driver 0 "$clean_steps"
    [ "$(cat "$DRIVER_LOG.parents")" = "reserve $DRIVER_PARENT"$'\nattach ' ] || exit 1
    run_driver_case parent-retry-reserved
    assert_driver 0 $'trigger-timing\ncarry\ncapture-reserve\ntrigger\ncheck\ncapture-attach'
    [ "$(cat "$DRIVER_LOG.parents")" = "reserve $DRIVER_PARENT"$'\nattach ' ] || exit 1
    for resume_case in parent-retry-attach parent-retry-terminal; do
        run_driver_case "$resume_case"
        assert_driver 0 $'trigger-timing\ncarry\ncheck\ncapture-attach'
        [ "$(cat "$DRIVER_LOG.parents")" = "attach $DRIVER_PARENT" ] || exit 1
    done
    run_driver_case invalid-parent
    [ "$driver_rc" -eq 2 ] && [ ! -e "$DRIVER_LOG" ] || exit 1
    run_driver_case not-carried
    assert_driver 0 $'trigger-timing\ncarry\nci\nreserve\ncapture-reserve\ntrigger\ncheck\ncapture-attach'
    run_driver_case released
    assert_driver 0 $'trigger-timing\ncarry\nci\nreserve\ncapture-reserve\ntrigger\ncheck\ncapture-attach'
    run_driver_case invalid-state
    assert_driver 2 $'trigger-timing\ncarry'
    grep -F 'does not understand' "$driver_tmp/output" >/dev/null || exit 1
    run_driver_case failed-trigger
    assert_driver 6 $'trigger-timing\nci\nreserve\ncapture-reserve\ntrigger'
    run_driver_case failed-capture
    assert_driver 9 $'trigger-timing\nci\nreserve\ncapture-reserve'
    run_driver_case failed-reserve
    assert_driver 8 $'trigger-timing\nci\nreserve'
    run_driver_case failed-ci
    assert_driver 7 $'trigger-timing\nci'
    run_driver_case advisory-ci
    assert_driver 0 "$clean_steps"
    grep -Fq 'macos-bash-compat' "$driver_tmp/output" || exit 1
    run_driver_case required-failed
    assert_driver 1 $'trigger-timing\nci'
    for refusal in checks-indeterminate malformed-ci; do
        run_driver_case "$refusal"
        assert_driver 2 $'trigger-timing\nci'
    done
    for absence in checks-empty checks-missing; do
        run_driver_case "$absence"
        assert_driver 4 $'trigger-timing\nci\nci\nci\nci'
    done
    for transient in checks-pending head-lag; do
        run_driver_case "$transient"
        assert_driver 0 $'trigger-timing\nci\nci\nreserve\ncapture-reserve\ntrigger\ncheck\ncapture-attach'
    done
    run_driver_case moved-reserve
    assert_driver 2 $'trigger-timing\nci\nreserve'
    run_driver_case indeterminate
    assert_driver 2 $'trigger-timing\nci\nreserve\ncapture-reserve\ntrigger\ncheck'
    run_driver_case moved-check
    assert_driver 2 $'trigger-timing\nci\nreserve\ncapture-reserve\ntrigger\ncheck'
    run_driver_case expired
    [ "$driver_rc" -eq 13 ] || exit 1
    grep -Fq 'wait budget expired (deadline 1700000004, remaining 0s)' "$driver_tmp/output" || exit 1
    if grep -Fx capture-attach "$DRIVER_LOG" >/dev/null; then
        echo 'driver captured an attachment without a terminal observation' >&2
        exit 1
    fi
    # A check that spends the whole review budget leaves nothing to poll with,
    # so the polling bound (not the head read) is what expires.
    run_driver_case polling-expired
    assert_driver 13 $'trigger-timing\nci\nreserve\ncapture-reserve\ntrigger\ncheck'
    grep -Fq 'polling bound expired (deadline 1700000004, remaining 0s)' "$driver_tmp/output" || exit 1
    run_driver_case failed-attach
    assert_driver 5 "$clean_steps"
    run_driver_case findings
    assert_driver 10 "$clean_steps"
    run_driver_case retry
    assert_driver 12 "$clean_steps"
    run_driver_case pending
    assert_driver 0 $'trigger-timing\nci\nreserve\ncapture-reserve\ntrigger\ncheck\ncheck\ncapture-attach'
    # CI uses most of its four-second allowance, then the review needs two
    # more polls. A shared CI/review deadline expires; independent waits pass.
    run_driver_case slow-ci
    assert_driver 0 $'trigger-timing\nci\nreserve\ncapture-reserve\ntrigger\ncheck\ncheck\ncheck\ncapture-attach'
    run_driver_case with-push
    assert_driver 0 $'trigger-timing\nreserve\ncapture-reserve\ntrigger\ncheck\ncapture-attach'
    run_driver_case hung-head
    assert_driver 124 trigger-timing
    [ "$(cat "$DRIVER_LOG.timeouts")" = 4 ] || exit 1
    run_driver_case hung-poll-head
    assert_driver 124 $'trigger-timing\nci\nreserve\ncapture-reserve\ntrigger\ncheck'
    [ "$(tail -1 "$DRIVER_LOG.timeouts")" = 2 ] || exit 1
    # #683: the real reserve must decide before any capture or trigger. With
    # cap 2 and a grant for charge 3, only a separate budget can block it.
    (
        export DRIVER_INT_CAP=2 DRIVER_EXEMPT_CAP=2
        echo "==> #683: Codex reservation enforces the explicit budget after classification"
        record="$common/dev-flow-v2/runs/run-test"
        jq -n '{run_id:"run-test",cap_authorizations:[{stage:"integration",round:3,
          actor:"maintainer",instruction:"run charge 3",at:"2026-10-16T00:00:00Z"}]}' >"$record/run.json"
        seed="$driver_tmp/seed.json"
        jq -n --arg head 1111111111111111111111111111111111111111 '{
          version:2,repo:"another/project",pr:37,run_id:"run-test",attempt:1,
          head:$head,phase:"attached",requested_at:"2020-01-01T00:00:00Z",trigger_comment_id:42,
          last_reviewed_head:$head,last_reviewed_base_sha:"3333333333333333333333333333333333333333",
          charge:"charged",charged_cycles:2,exempt_cycles:0,integration_exempt_cap:2
        }' >"$driver_tmp/prior.json"
        cp "$driver_tmp/prior.json" "$seed"
        compare_steps=$'trigger-timing\nci\nreserve\ncompare'
        posted=$'\ncapture-reserve\ntrigger\ncheck\ncapture-attach'
        refused_budget() {
            run_driver_case "$1"
            assert_driver 2 "$2"
            grep -Fq 'finder budget' "$driver_tmp/output" || exit 1
            cmp "$DRIVER_STATE" "$seed"
            [ ! -e "${DRIVER_STATE%.json}.spend.json" ] || exit 1
        }
        DRIVER_FINDER_JSON='[{"id":"codex-cloud","carry":"fresh"}]'
        run_driver_case real-omitted
        assert_driver 0 "$compare_steps$posted"
        jq -e '.charged_cycles == 3 and .integration_exempt_cap == 2' "$DRIVER_STATE" >/dev/null
        cp "$DRIVER_STATE" "$driver_tmp/granted.json"
        DRIVER_FINDER_JSON='[{"id":"codex-cloud","carry":"fresh","budget":2}]'
        refused_budget real-equal "$compare_steps"
        refused_budget real-failed-compare "$compare_steps"
        # An already reserved over-budget trigger from an older driver is unsafe too.
        cp "$driver_tmp/granted.json" "$seed"
        refused_budget real-resume trigger-timing
        jq --arg head "$DRIVER_HEAD" '.head=$head' "$driver_tmp/prior.json" >"$seed"
        run_driver_case real-retry
        assert_driver 0 "$clean_steps"
        jq -e '.attempt == 2 and .charged_cycles == 2' "$DRIVER_STATE" >/dev/null
        cp "$DRIVER_STATE" "$seed"
        run_driver_case real-retry-resume
        assert_driver 0 "trigger-timing$posted"
        cmp "$seed" "$DRIVER_STATE"
        # A smaller charged budget leaves both exempt slots intact.
        DRIVER_FINDER_JSON='[{"id":"codex-cloud","carry":"fresh","budget":1}]'
        jq '.charged_cycles=1 | .exempt_cycles=1' "$driver_tmp/prior.json" >"$seed"
        refused_budget real-lower "$compare_steps"
        run_driver_case real-exempt
        assert_driver 0 "$compare_steps$posted"
        jq -e '.charge == "exempt" and .charged_cycles == 1 and .exempt_cycles == 2 and
          .integration_exempt_cap == 2' "$DRIVER_STATE" >/dev/null
    )
    # Pre-reservation hardening matrix (#1851): closed exit 14, non-draft refusal,
    # head comparison (superseded/unreadable exit 2, proven predecessor lag delegating
    # through carry -> reserve on new phases and assert_head exit 2 on resumed phases),
    # and preservation of the stage ceilings for every finder budget.
    hardening_table=(
        'non-draft-carry|5|5||carry|2|trigger-timing||PR is not an open draft'
        'closed-carry|5|5||carry|14|trigger-timing||pr-not-open'
        'non-draft-new|5|5||none|2|trigger-timing||PR is not an open draft'
        'c-superseded|5|5||carry|2|trigger-timing||rewritten or superseded'
        'c-compare-unreadable|5|5||carry|2|trigger-timing||ancestry to'
        'c-lag-prior-head|5|5||prior-head|0|trigger-timing,carry,ci,reserve,capture-reserve,trigger,check,capture-attach|5:5|'
        'c-lag-fresh|5|5|[{"id":"codex-cloud","carry":"fresh"}]|prior-head|0|trigger-timing,ci,reserve,capture-reserve,trigger,check,capture-attach|5:5|'
        'lagging-reserve|5|5||none|0|trigger-timing,ci,reserve,capture-reserve,trigger,check,capture-attach|5:5|'
        'lagging-resumed|5|5||attached|2|trigger-timing,carry||PR is not an open draft on the captured head'
        'budget-0|5|5|[{"id":"codex-cloud","budget":0,"gates":true}]|carry|2|||zero budget'
        'budget-0-ungated|5|5|[{"id":"codex-cloud","budget":0,"gates":false}]|none|2|||zero budget'
        'budget-lower|5|5|[{"id":"codex-cloud","budget":2}]|none|0|trigger-timing,ci,reserve,capture-reserve,trigger,check,capture-attach|5:5|'
        'budget-lower-exempt0|5|0|[{"id":"codex-cloud","budget":2}]|none|0|trigger-timing,ci,reserve,capture-reserve,trigger,check,capture-attach|5:0|'
        'budget-lower-ungated|5|5|[{"id":"codex-cloud","budget":2,"gates":false}]|none|0|trigger-timing,ci,reserve,capture-reserve,trigger,check,capture-attach|5:5|'
        'budget-above-cap|3|3|[{"id":"codex-cloud","budget":5}]|none|0|trigger-timing,ci,reserve,capture-reserve,trigger,check,capture-attach|3:3|'
        'budget-null|4|4|[{"id":"codex-cloud","budget":null}]|none|0|trigger-timing,ci,reserve,capture-reserve,trigger,check,capture-attach|4:4|'
    )
    for row in "${hardening_table[@]}"; do
        IFS='|' read -r t_case t_int t_exempt t_finder t_seed t_rc t_steps_csv t_caps t_msg <<<"$row"
        t_steps="${t_steps_csv//,/$'\n'}"
        DRIVER_INT_CAP="$t_int" DRIVER_EXEMPT_CAP="$t_exempt" \
            DRIVER_FINDER_JSON="$t_finder" DRIVER_SEED_STATE="$t_seed" \
            run_driver_case "$t_case"
        assert_driver "$t_rc" "$t_steps"
        if [ -n "$t_caps" ]; then
            [ "$(cat "$DRIVER_LOG.caps")" = "$t_caps" ] || {
                echo "driver $t_case: expected caps $t_caps, got $(cat "$DRIVER_LOG.caps" 2>/dev/null || true)" >&2
                exit 1
            }
        else
            [ ! -e "$DRIVER_LOG.caps" ] || {
                echo "driver $t_case: expected no reserve invocation, got caps $(cat "$DRIVER_LOG.caps")" >&2
                exit 1
            }
        fi
        if [ -n "$t_msg" ]; then
            grep -Fq "$t_msg" "$driver_tmp/output" || {
                cat "$driver_tmp/output" >&2
                echo "driver $t_case: missing message $t_msg" >&2
                exit 1
            }
        fi
    done
    (
        mkdir -p "$driver_tmp/assets/track-work/assets"
        cp "$repo_root/ai/skills/universal/track-work/assets/lifecycle-labels.sh" \
            "$repo_root/ai/skills/universal/track-work/assets/clear-stage-integration.sh" \
            "$repo_root/ai/skills/universal/track-work/assets/release-claim.sh" \
            "$driver_tmp/assets/track-work/assets/"
        chmod +x "$driver_tmp/assets/track-work/assets/"*.sh
        mkdir -p "$common/dev-flow-v2/slates/slate-test"
        RE_WRITER="$repo_root/ai/skills/universal/dev-flow-support/assets/run-record.mjs" \
            "$DRIVER_NODE" --input-type=module >"$common/dev-flow-v2/slates/slate-test/plan.json" <<'JS'
import { pathToFileURL } from 'node:url';
const { chainDigest } = await import(pathToFileURL(process.env.RE_WRITER).href);
const policy = {
  rigor: 'deep', rigor_source: 'default',
  caps: { challenge: 1, review: 1, integration: 5, remediation: 5, min_rounds: 1, wall_clock_min: 60 },
  breadth: { max_agent_runs: 20, max_parallel_agents: 1 }, strategy: 'plan', strategy_source: 'default',
  role_tiers: { orchestrator: 'apex', implementer: 'frontier', challenger: 'apex', reviewer: 'frontier', integrator: 'economy' },
  operator_pins: [],
};
const plan = {
  base_sha: 'a'.repeat(40), policy,
  dispatcher: { kind: 'interactive', parallel_cap: 1, foreman_max_parallel: null },
  issues: [{ number: 37, title: 'Review entry', url: 'https://example.test/issues/37', verdict: 'valid', candidate_files: ['f.txt'], blocked_by: [] }],
  overlaps: [], waves: [{ number: 1, issues: [37] }],
  lanes: [{ lane: 'l37', issue: 37, wave: 1, branch: '37-fix', run_id: 'run-test', fence: [{ path: 'f.txt' }], expansions: [] }],
};
const at = '2026-01-01T00:00:00Z', reason = 'fixture';
console.log(JSON.stringify({
  schema: 1, slate_id: 'slate-test',
  revisions: [{ seq: 0, prev_digest: 'genesis', digest: chainDigest({ seq: 0, plan, at, reason }, 'genesis'), at, reason, plan }],
}));
JS
        re_state="$driver_tmp/re-gh-state.json"
        re_bin="$driver_tmp/re-bin"
        mkdir -p "$re_bin"
        cat >"$re_bin/gh" <<'PYGH'
#!/usr/bin/env python3
import json, os, sys
st_path = os.environ["RE_GH_STATE"]
argv = sys.argv[1:]
with open(st_path, "r", encoding="utf-8") as fh:
    st = json.load(fh)
def flag_val(args, name):
    for i, t in enumerate(args):
        if t == name and i + 1 < len(args): return args[i + 1]
    return None
def flag_vals(args, name):
    return [args[i + 1] for i, t in enumerate(args) if t == name and i + 1 < len(args)]
if argv[:2] == ["label", "list"]:
    if os.environ.get("RE_FAIL_LABEL_LIST") == "1":
        sys.exit(1)
    print(json.dumps([{"name": n} for n in st["repo_labels"]]))
elif argv[:2] == ["issue", "view"]:
    print(json.dumps(st["issue"]))
elif argv[:2] == ["issue", "edit"]:
    if os.environ.get("RE_FAIL_ISSUE_EDIT") == "1":
        sys.exit(1)
    for l in flag_vals(argv, "--add-label"):
        if not any(x["name"].lower() == l.lower() for x in st["issue"]["labels"]):
            st["issue"]["labels"].append({"name": l})
    for l in flag_vals(argv, "--remove-label"):
        st["issue"]["labels"] = [x for x in st["issue"]["labels"] if x["name"].lower() != l.lower()]
    with open(st_path, "w", encoding="utf-8") as fh: json.dump(st, fh)
elif argv[:2] == ["pr", "list"]:
    print(json.dumps([{"number": 37, "headRefName": "37-fix", "isCrossRepository": False}]))
elif argv[:2] == ["pr", "view"]:
    print(json.dumps(st["pr"]))
elif argv[:2] == ["pr", "edit"]:
    for l in flag_vals(argv, "--add-label"):
        if not any(x["name"].lower() == l.lower() for x in st["pr"]["labels"]):
            st["pr"]["labels"].append({"name": l})
    for l in flag_vals(argv, "--remove-label"):
        st["pr"]["labels"] = [x for x in st["pr"]["labels"] if x["name"].lower() != l.lower()]
    with open(st_path, "w", encoding="utf-8") as fh: json.dump(st, fh)
else:
    sys.exit(1)
PYGH
        chmod +x "$re_bin/gh"
        PATH="$re_bin:$PATH"
        export PATH RE_GH_STATE="$re_state"
        init_re_state() {
            cat >"$re_state" <<JSON
{"repo_labels":$1,"issue":{"state":"OPEN","labels":[{"name":"parked"}],"assignees":[{"login":"evanharmon1"}],"closedByPullRequestsReferences":[]},"pr":{"number":37,"state":"OPEN","isDraft":true,"isCrossRepository":false,"headRefName":"37-fix","headRefOid":"$DRIVER_HEAD","labels":[{"name":"merge-ready"}]}}
JSON
        }
        # 1. Triggering review fires review-entry: clears parked/merge-ready and adds stage:integration on issue and PR.
        init_re_state '["stage:integration","parked","merge-ready"]'
        run_driver_case clean
        assert_driver 0 "$clean_steps"
        jq -e 'any(.issue.labels[]; .name == "stage:integration") and all(.issue.labels[]; .name != "parked") and any(.pr.labels[]; .name == "stage:integration") and all(.pr.labels[]; .name != "merge-ready")' "$re_state" >/dev/null || exit 1
        # 2. Carry does NOT fire review-entry.
        init_re_state '["stage:integration","parked","merge-ready"]'
        run_driver_case carry
        assert_driver 0 $'trigger-timing\ncarry\ncapture-carry\ncheck'
        jq -e 'all(.issue.labels[]; .name != "stage:integration") and any(.issue.labels[]; .name == "parked") and all(.pr.labels[]; .name != "stage:integration") and any(.pr.labels[]; .name == "merge-ready")' "$re_state" >/dev/null || exit 1
        # 3. Unprovisioned stage:integration logs diagnostic and continues without failing the cycle.
        init_re_state '["parked","merge-ready"]'
        run_driver_case clean
        assert_driver 0 "$clean_steps"
        grep -Fq 'stage:integration not added:' "$driver_tmp/output" || exit 1
        # 4. H4: unverifiable label provisioning (gh label list failure) logs diagnostic and continues without failing the cycle.
        init_re_state '["stage:integration","parked","merge-ready"]'
        RE_FAIL_LABEL_LIST=1 run_driver_case clean
        assert_driver 0 "$clean_steps"
        grep -Fq 'stage:integration not added: lifecycle-labels: could not verify repository label provisioning' "$driver_tmp/output" || exit 1
        # 5. Provisioned label write failure still fails fatal (exit 1).
        init_re_state '["stage:integration","parked","merge-ready"]'
        RE_FAIL_ISSUE_EDIT=1 run_driver_case clean
        assert_driver 1 $'trigger-timing\nci\nreserve\ncapture-reserve'
        # 6. J1: cross-repository PR emits NOTE from --skip-cross-repository and posts its trigger (exit 0).
        init_re_state '["stage:integration","parked","merge-ready"]'
        jq '.pr.isCrossRepository = true' "$re_state" >"$re_state.j1" && mv "$re_state.j1" "$re_state"
        run_driver_case clean
        assert_driver 0 "$clean_steps"
        grep -Fq 'NOTE:' "$driver_tmp/output" || exit 1
    )
    echo 'run-owner Codex cycle driver: PASS'
)

bin_dir="${test_tmp}/bin"
fixtures="${test_tmp}/fixtures"
state="${test_tmp}/state.json"
log="${test_tmp}/gh.log"
test_repo="${test_tmp}/repo"
mkdir -p "$bin_dir" "$fixtures"
git init -q "$test_repo"
git -C "$test_repo" config user.name "Shepherd Test"
git -C "$test_repo" config user.email "shepherd-test@example.invalid"
fixture_asset_dir="$test_repo/ai/skills/universal/integrate/assets"
fixture_support_dir="$test_repo/ai/skills/universal/dev-flow-support"
fixture_support_assets="$fixture_support_dir/assets"
mkdir -p "$fixture_asset_dir" "$fixture_support_assets"
cp "$helper" "$fixture_asset_dir/check-codex-cloud-review.sh"
cp "${repo_root}/ai/skills/universal/integrate/assets/asset-freshness.sh" \
    "$fixture_asset_dir/asset-freshness.sh"
cp "${repo_root}/ai/skills/universal/integrate/assets/gh-write-broker.sh" \
    "$fixture_asset_dir/gh-write-broker.sh"
cp "${repo_root}/ai/skills/universal/integrate/assets/gh-ro.sh" \
    "$fixture_asset_dir/gh-ro.sh"
cp "${repo_root}/ai/skills/universal/integrate/assets/trusted-registry.sh" \
    "$fixture_asset_dir/trusted-registry.sh"
cp -R "${repo_root}/ai/skills/universal/dev-flow-support/assets/lib" \
    "$fixture_support_assets/"
printf '%s\n' '# freshness support fixture' >"$fixture_support_assets/fixture-support.sh"
helper="$fixture_asset_dir/check-codex-cloud-review.sh"
git -C "$test_repo" add ai/skills/universal/integrate/assets \
    ai/skills/universal/dev-flow-support/assets
git -C "$test_repo" commit -q -m "test: seed checker fixture assets"
git -C "$test_repo" commit -q --allow-empty -m "previous head"
git -C "$test_repo" commit -q --allow-empty -m "current head"
driver_tests
cd "$test_repo"

fail() {
    # shell-robustness: ok — always exits, so its status is never read
    echo "FAIL: $*" >&2
    exit 1
}

# Resolve the REAL system timeout/gtimeout absolute paths before bin_dir
# (below) goes on PATH, so the timeout-args shim has something real to exec
# into instead of recursing into itself. Whichever of these exists is exactly
# what the helper's own `timeout_bin` resolution (same command -v probe,
# same two names) would have found on this machine — macOS ships only
# `gtimeout` (coreutils), Linux ships `timeout`.
real_timeout_bin="$(command -v timeout 2>/dev/null || true)"
real_gtimeout_bin="$(command -v gtimeout 2>/dev/null || true)"
real_mkdir_bin="$(command -v mkdir 2>/dev/null || true)"

# Watchdog for run_check/run_reap below (not a budget assertion — see those
# functions). Resolved the same way the helper itself resolves it, since the
# helper already requires GNU timeout to exist wherever this suite runs.
watchdog_bin=
if [ -n "$real_timeout_bin" ]; then
    watchdog_bin=timeout
elif [ -n "$real_gtimeout_bin" ]; then
    watchdog_bin=gtimeout
else
    fail "GNU timeout is required for the test suite's own hang watchdog (coreutils; gtimeout on macOS)"
fi
watchdog_sec=300

# A watchdog kill (rc 124, or 137 if -k's SIGKILL grace was needed) means the
# helper invocation itself never returned within a very generous window. That
# is a distinct failure mode from any budget/behavioral assertion below: it
# means the process is genuinely hung or the machine is pathologically
# starved, not that a case's expected values didn't match.
check_watchdog() {
    rc=$1
    label=$2
    output=$3
    [ "$rc" -ne 124 ] && [ "$rc" -ne 137 ] ||
        fail "$label: watchdog fired after ${watchdog_sec}s — genuinely hung or" \
            "pathologically starved, not a budget assertion: $output"
}

cat >"${bin_dir}/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$GH_LOG"

if [ "${1:-}" = pr ] && [ "${2:-}" = view ]; then
    # PR state defaults to OPEN, so every classifier fixture behaves exactly as
    # it did before reaping existed. `reap` needs per-PR control, so a
    # pr-state-<n> file overrides one PR and fail-pr-<n> makes it unreadable.
    pr_number="${3:-}"
    if [[ "$*" == *baseRefOid* ]]; then
        if [ -f "$GH_FIXTURES/fail-base-read-once" ]; then
            rm -f "$GH_FIXTURES/fail-base-read-once"
            base_read_error="$(cat "$GH_FIXTURES/base-read-error" 2>/dev/null || echo timeout124)"
            case "$base_read_error" in
                http404)
                    echo 'GraphQL: Could not resolve to a PullRequest with the number of 493. (repository.pullRequest)' >&2
                    exit 1
                    ;;
                http403)
                    echo 'HTTP 403: Resource not accessible by integration' >&2
                    exit 1
                    ;;
                http403ratelimit)
                    echo 'HTTP 403: You have exceeded a secondary rate limit. Please wait a few minutes.' >&2
                    exit 1
                    ;;
                http429)
                    echo 'HTTP 429: Too Many Requests' >&2
                    exit 1
                    ;;
                graphqlratelimit)
                    echo 'GraphQL: API rate limit exceeded for user ID 1.' >&2
                    exit 1
                    ;;
                graphqlratelimitalready)
                    echo 'GraphQL: API rate limit already exceeded' >&2
                    exit 1
                    ;;
                auth4)
                    echo 'To get started with GitHub CLI, please run:  gh auth login' >&2
                    exit 4
                    ;;
                timeout124) exit 124 ;;
                http502)
                    echo 'HTTP 502: Bad Gateway' >&2
                    exit 1
                    ;;
                network)
                    echo 'Post https://api.github.com/graphql: dial tcp: connection refused' >&2
                    exit 1
                    ;;
                *)
                    echo "unexpected base read failure fixture: $base_read_error" >&2
                    exit 94
                    ;;
            esac
        fi
        if [ -n "${GH_DEBUG:-}" ]; then
            echo 'GH_DEBUG: GET https://api.github.com/repos/example/repo/pulls/493' >&2
        fi
        cat "$GH_FIXTURES/base-head"
        exit 0
    fi
    [ ! -f "$GH_FIXTURES/fail-pr-$pr_number" ] || exit 94
    # review-r1 finding -6, site :1946: the SECOND PR head fetch is
    # unreachable by `fail-pr-<n>`, which trips the first one and exits before
    # the second can run. `fail-pr-after-<n>` holds a call count: calls up to
    # and including it succeed, every later one fails, so the post-evidence
    # re-fetch can be failed on its own.
    if [ -f "$GH_FIXTURES/fail-pr-after-$pr_number" ]; then
        pr_calls=0
        [ ! -f "$GH_FIXTURES/pr-call-count-$pr_number" ] ||
            pr_calls="$(cat "$GH_FIXTURES/pr-call-count-$pr_number")"
        pr_calls=$((pr_calls + 1))
        printf '%s' "$pr_calls" >"$GH_FIXTURES/pr-call-count-$pr_number"
        [ "$pr_calls" -le "$(cat "$GH_FIXTURES/fail-pr-after-$pr_number")" ] ||
            exit 94
    fi
    # `slow-sec` overrides the 5-second sleep of both slow fixtures.
    [ ! -f "$GH_FIXTURES/slow-pr" ] ||
        sleep "$(cat "$GH_FIXTURES/slow-sec" 2>/dev/null || echo 5)"
    pr_state=OPEN
    if [ -f "$GH_FIXTURES/pr-state-$pr_number" ]; then
        pr_state="$(cat "$GH_FIXTURES/pr-state-$pr_number")"
    fi
    # harmon-devkit#1189: `head-stale-calls` holds a call count. Up to and
    # including it the PR reports `head-stale` — GitHub still lagging a push —
    # and every later call reports `head`, so a case can put the catch-up
    # inside `reserve`'s bounded wait. `head-stale-calls` of a large number
    # keeps it lagging for the whole bound.
    reported_head="$(cat "$GH_FIXTURES/head")"
    if [ -f "$GH_FIXTURES/head-stale-calls" ]; then
        stale_calls=0
        [ ! -f "$GH_FIXTURES/head-stale-count" ] ||
            stale_calls="$(cat "$GH_FIXTURES/head-stale-count")"
        stale_calls=$((stale_calls + 1))
        printf '%s' "$stale_calls" >"$GH_FIXTURES/head-stale-count"
        [ "$stale_calls" -gt "$(cat "$GH_FIXTURES/head-stale-calls")" ] ||
            reported_head="$(cat "$GH_FIXTURES/head-stale")"
    fi
    jq -cn --arg head "$reported_head" --arg state "$pr_state" \
        '{headRefOid:$head,state:$state,isDraft:true}'
    exit 0
fi

[ "${1:-}" = api ] || exit 90
shift
if [ "${1:-}" = user ] && [ "${2:-}" = --jq ] && [ "${3:-}" = .id ]; then
    if [ -f "$GH_FIXTURES/bad-actor-id" ]; then
        printf '%s\n' 'not-an-id'
        exit 0
    fi
    echo 37220977
    exit 0
fi
if [[ "$*" == *"-f body=@codex review"* ]]; then
    echo 'attempted trigger POST' >>"$GH_FIXTURES/post-attempts"
    if [ -f "$GH_FIXTURES/race-post" ]; then
        echo 123
        exit 0
    fi
    if [ -f "$GH_FIXTURES/hang-post" ]; then
        sleep 65
        exit 95
    fi
    if [ -f "$GH_FIXTURES/finder-lock-state" ]; then
        lock_probe_rc=0
        "$(cat "$GH_FIXTURES/finder-lock-helper")" release \
            --state "$(cat "$GH_FIXTURES/finder-lock-state")" \
            --note 'release while finder POST holds lock' \
            --now '2030-01-01T00:00:00Z' >"$GH_FIXTURES/finder-lock-result" 2>&1 || lock_probe_rc=$?
        printf '%s\n' "$lock_probe_rc" >"$GH_FIXTURES/finder-lock-rc"
        echo 9001
        exit 0
    fi
    echo 'unexpected end of JSON input' >&2
    exit 1
fi
if [[ "$*" == repos/*/contents/agent-registry.json?ref=* ]]; then
    cat "$GH_FIXTURES/registry.b64"
    exit 0
fi
endpoint=
for arg in "$@"; do
    case "$arg" in --paginate | --slurp) ;; *) endpoint=$arg ;; esac
done
[ -n "$endpoint" ] || exit 91

if [ -n "${TEST_RO_DIR:-}" ] && [[ "$endpoint" == */issues/493/comments?* ]]; then
    chmod 500 "$TEST_RO_DIR"
    : >"$GH_FIXTURES/readonly-write-hit"
fi
if [ -f "$GH_FIXTURES/fail-endpoint" ] &&
    grep -Fq "$(cat "$GH_FIXTURES/fail-endpoint")" <<<"$endpoint"; then
    exit 92
fi
# Exact match, for the endpoints whose path is a PREFIX of others: failing
# `repos/<o>/<r>/pulls/<n>` by substring would also fail its `/reviews` and
# `/comments` children and trip an earlier read (review-r1 finding -6).
if [ -f "$GH_FIXTURES/fail-endpoint-exact" ] &&
    [ "$endpoint" = "$(cat "$GH_FIXTURES/fail-endpoint-exact")" ]; then
    exit 92
fi
if [ "$endpoint" = repos/example/repo/pulls/493 ] &&
    [ -f "$GH_FIXTURES/fail-pull-api-at" ]; then
    pull_api_count=0
    [ ! -f "$GH_FIXTURES/pull-api-count" ] ||
        pull_api_count="$(cat "$GH_FIXTURES/pull-api-count")"
    pull_api_count=$((pull_api_count + 1))
    printf '%s\n' "$pull_api_count" >"$GH_FIXTURES/pull-api-count"
    [ "$pull_api_count" -ne "$(cat "$GH_FIXTURES/fail-pull-api-at")" ] || exit 92
fi
if [ -f "$GH_FIXTURES/slow-endpoint" ] &&
    grep -Fq "$(cat "$GH_FIXTURES/slow-endpoint")" <<<"$endpoint"; then
    sleep "$(cat "$GH_FIXTURES/slow-sec" 2>/dev/null || echo 5)"
fi

case "$endpoint" in
user)
    if [[ " $* " == *" --jq .id "* ]]; then
        if [ -f "$GH_FIXTURES/bad-actor-id" ]; then
            printf '%s\n' 'not-an-id'
        else
            printf '%s\n' 37220977
        fi
    elif [ -f "$GH_FIXTURES/bad-actor-id" ]; then
        printf '%s\n' '{"id":"not-an-id"}'
    elif [ -f "$GH_FIXTURES/checker-actor-id" ]; then
        printf '{"id":%s}\n' "$(cat "$GH_FIXTURES/checker-actor-id")"
    else
        printf '%s\n' '{"id":37220977}'
    fi
    exit 0
    ;;
users/*) file=actor.json ;;
*/reactions?per_page=100)
    reaction_id="${endpoint%/reactions?per_page=100}"
    reaction_id="${reaction_id##*/}"
    file="reactions-${reaction_id}.pages.json"
    [ -f "$GH_FIXTURES/$file" ] || file=reactions.pages.json
    ;;
# `settle` fetches one comment or one review by ID. A per-ID fixture answers
# it when the case under test wrote one; otherwise this stays the trigger
# comment, exactly as before settlement existed. `settle` against an ID with
# no fixture is the missing-target case and must fail the way GitHub would.
repos/*/issues/comments/*)
    # A `missing-<id>` marker makes that one comment 404 the way GitHub would.
    [ ! -f "$GH_FIXTURES/missing-${endpoint##*/}" ] || exit 95
    file="comment-${endpoint##*/}.json"
    [ -f "$GH_FIXTURES/$file" ] || file=trigger.json
    ;;
repos/*/issues/*/comments | repos/*/issues/*/comments?per_page=100) file=comments.pages.json ;;
# harmon-devkit#1173: the base events recorded between the reviewed-base
# samples. Empty by default, so a corroborated base is recorded as before.
repos/*/issues/*/timeline?per_page=100)
    file=timeline.pages.json
    # A retarget that lands right after the timeline is read: the next PR
    # read reports this base instead.
    if [ -f "$GH_FIXTURES/base-after-timeline" ]; then
        jq --arg b "$(cat "$GH_FIXTURES/base-after-timeline")" '.base.sha = $b' \
            "$GH_FIXTURES/pr.json" >"$GH_FIXTURES/pr.json.tmp" &&
            mv "$GH_FIXTURES/pr.json.tmp" "$GH_FIXTURES/pr.json"
    fi
    ;;
repos/*/pulls/*/reviews?per_page=100) file=reviews.pages.json ;;
repos/*/pulls/*/reviews/*)
    file="review-${endpoint##*/}.json"
    [ -f "$GH_FIXTURES/$file" ] || exit 95
    ;;
repos/*/pulls/*/comments?per_page=100) file=inline.pages.json ;;
# The PR object, fetched only for its author identity when the head carries
# inline findings. It must sort AFTER the sub-resource patterns above, which it
# would otherwise shadow.
#
# harmon-init#752 round 4: `pr-json-after` holds a call count. Up to and
# including it the ordinary `pr.json` is served; every later call gets
# `pr-late.json`. That is what lets a case put a base retarget INSIDE a check
# rather than before it — the distinction a reviewer caught this suite failing
# to make.
repos/*/pulls/*)
    file=pr.json
    if [ -f "$GH_FIXTURES/pr-json-after" ]; then
        pulls_calls=0
        [ ! -f "$GH_FIXTURES/pulls-call-count" ] ||
            pulls_calls="$(cat "$GH_FIXTURES/pulls-call-count")"
        pulls_calls=$((pulls_calls + 1))
        printf '%s' "$pulls_calls" >"$GH_FIXTURES/pulls-call-count"
        [ "$pulls_calls" -le "$(cat "$GH_FIXTURES/pr-json-after")" ] || file=pr-late.json
    fi
    ;;
# harmon-init#1326: the exemption classifier compares three ref pairs — the
# moved range, and the reviewed patch at each end. Key the fixture by the ref
# pair so one case can answer all three differently; fall back to a single
# compare.json for cases that do not care which is which.
repos/*/compare/*)
    pair="${endpoint##*/compare/}"
    file="compare-$(printf '%s' "$pair" | tr './' '__').json"
    [ -f "$GH_FIXTURES/$file" ] || file=compare.json
    ;;
# Must sort before the bare-commit pattern below, which its trailing `*`
# would otherwise also match.
repos/*/commits/*/check-suites*)
    if [ -f "$GH_FIXTURES/check-suites-error" ]; then
        cat "$GH_FIXTURES/check-suites-error" >&2
        exit 1
    fi
    file=check-suites.pages.json
    ;;
# harmon-devkit#1406: the workflow runs for a head SHA, read only when a
# with-push / after-ci-first `check` settles its cycle's charge. The query
# must name the expected head (`actions-runs-head`, else the PR head); any
# other is recorded in `runs-head-mismatch`, which run_ci_check fails on — a
# refused read alone would only read as "charged" and hide the wrong query.
repos/*/actions/runs*)
    runs_expected="$(cat "$GH_FIXTURES/actions-runs-head" 2>/dev/null || cat "$GH_FIXTURES/head")"
    runs_queried="${endpoint#*head_sha=}"
    runs_queried="${runs_queried%%&*}"
    if [ "$endpoint" = "$runs_queried" ] || [ "$runs_queried" != "$runs_expected" ]; then
        printf 'queried %s, expected head_sha=%s\n' "$endpoint" "$runs_expected" \
            >>"$GH_FIXTURES/runs-head-mismatch"
        echo "gh stub: actions/runs queried for the wrong head: $endpoint" >&2
        exit 96
    fi
    file=actions-runs.pages.json
    ;;
repos/*/commits/*)
    jq -cn \
        --arg sha "$(cat "$GH_FIXTURES/resolved-head")" \
        --arg authored "$(cat "$GH_FIXTURES/head-authored-at")" \
        --arg committed "$(cat "$GH_FIXTURES/head-committed-at")" \
        '{sha:$sha,commit:{author:{date:$authored},committer:{date:$committed}}}'
    exit 0
    ;;
*) exit 93 ;;
esac
cat "$GH_FIXTURES/$file"
STUB
chmod +x "${bin_dir}/gh"

# Timeout-args shim, same idiom as the `gh` stub above: intercept the binary
# on PATH, record what the caller invoked it with, then behave exactly like
# the real thing. This gives a couple of cases a deterministic, non-wall-clock
# way to observe the numeric budget the helper actually computed for a call
# (see the "recorded budget" assertions below), instead of inferring it from
# elapsed time.
#
# Shimmed by NAME, not by "whichever the helper would pick": the helper
# resolves `timeout_bin` with the identical command -v probe this harness just
# ran, so shimming every name that actually resolved to a real binary here
# reproduces the helper's own resolution exactly, on both platforms, without
# this harness needing to guess which one the helper will choose — a name
# that doesn't exist on this machine (e.g. `timeout` on a stock macOS) simply
# gets no shim and stays absent, matching the real environment. Each shim
# execs the one real absolute path resolved above (captured before bin_dir
# went on PATH), never a PATH-based lookup of its own name, so there is no
# risk of a shim invoking itself.
#
# harmon-devkit#1705: while a case runs a fixture `clock`, a bounded gh call
# (`timeout -k 1 <budget> gh …`) spends its whole budget of that clock. The
# shim advances it after the call returns, outside the process the timeout
# kills, so no kill can skip the step; the write is a temp file plus mv, so a
# reader never sees a partial clock.
write_timeout_shim() {
    cat >"${bin_dir}/$1" <<SHIM
#!/usr/bin/env bash
if [ -n "\${TIMEOUT_ARGS_LOG:-}" ]; then
    printf '%s\n' "\$*" >>"\$TIMEOUT_ARGS_LOG"
fi
if [ -f "\${GH_FIXTURES:-}/clock" ] && [ "\${4:-}" = gh ]; then
    "$2" "\$@"
    rc=\$?
    printf '%s\n' "\$((\$(cat "\$GH_FIXTURES/clock") + \$3))" >"\$GH_FIXTURES/clock.tmp.\$\$"
    mv "\$GH_FIXTURES/clock.tmp.\$\$" "\$GH_FIXTURES/clock"
    exit "\$rc"
fi
exec "$2" "\$@"
SHIM
    chmod +x "${bin_dir}/$1"
}
[ -z "$real_timeout_bin" ] || write_timeout_shim timeout "$real_timeout_bin"
[ -z "$real_gtimeout_bin" ] || write_timeout_shim gtimeout "$real_gtimeout_bin"

write_mkdir_shim() {
    cat >"${bin_dir}/mkdir" <<SHIM
#!/usr/bin/env bash
real_mkdir="$real_mkdir_bin"
if [ -n "\${STUB_MKDIR_FAIL_LOCK_ONCE:-}" ]; then
	for arg in "\$@"; do
		case "\$arg" in
		*.lock)
			marker="\${STUB_MKDIR_FAIL_LOCK_ONCE_MARKER:-${test_tmp}/mkdir_lock_failed}"
			if [ ! -f "\$marker" ]; then
				touch "\$marker"
				echo "mkdir: cannot create directory '\$arg': Device or resource busy" >&2
				exit 1
			fi
			;;
		esac
	done
fi
if [ -n "\${STUB_MKDIR_FAIL_PATH:-}" ]; then
	for arg in "\$@"; do
		if [ "\$arg" = "\$STUB_MKDIR_FAIL_PATH" ]; then
			echo "mkdir: cannot create directory '\$arg': Operation not permitted" >&2
			exit 1
		fi
	done
fi
exec "\$real_mkdir" "\$@"
SHIM
    chmod +x "${bin_dir}/mkdir"
}

export PATH="${bin_dir}:$PATH"
export GH_FIXTURES="$fixtures"
export GH_LOG="$log"
# harmon-devkit#1189: `reserve` waits up to 30s for a lagging PR head. No case
# here waits unless it asks to — a case that does sets these around its call.
export CODEX_RESERVE_HEAD_WAIT_SEC=0
export CODEX_RESERVE_HEAD_POLL_SEC=0
# Where a recorded-budget assertion writes/reads if it opts in below by
# exporting TIMEOUT_ARGS_LOG=$timeout_args_log around its one run_check/
# run_reap call. Unexported and unset otherwise, so the shims above are a
# silent passthrough (no logging, no extra file I/O) for every other case in
# this suite — scoped to the couple of cases that are actually the point.
timeout_args_log="${test_tmp}/timeout-args.log"

head_sha="$(git rev-parse HEAD)"
actor_id=199175422
actor_login='chatgpt-codex-connector[bot]'
trusted_trigger_actor_id=37220977
request_time='2026-07-31T08:00:00Z'
trigger_id=123
# The PR author, and a bystander who is neither the author nor an
# OWNER/MEMBER/COLLABORATOR — the two identities the adjudication partition
# has to tell apart.
pr_author_id=4242
# A repository OWNER who is NOT the PR author, so the association branch of the
# trust rule is pinned on its own rather than passing via the authorship
# fallback as well.
owner_id=6060
outsider_id=5150

write_defaults() {
    printf '%s\n' "$head_sha" >"${fixtures}/head"
    printf '%s\n' "$head_sha" >"${fixtures}/base-head"
    printf '%s\n' "$head_sha" >"${fixtures}/resolved-head"
    printf '%s\n' '2026-07-31T07:59:00Z' \
        >"${fixtures}/head-authored-at"
    printf '%s\n' '2026-07-31T07:59:00Z' \
        >"${fixtures}/head-committed-at"
    # Zero check suites by default, so every existing fixture keeps
    # exercising the unchanged commit-date fallback boundary
    # (harmon-devkit#1014 ruling 1) unless a case explicitly overrides this
    # file.
    printf '%s\n' '[{"total_count":0,"check_suites":[]}]' \
        >"${fixtures}/check-suites.pages.json"
    printf '%s\n' '[{"total_count":0,"workflow_runs":[]}]' \
        >"${fixtures}/actions-runs.pages.json"
    rm -f "${fixtures}/check-suites-error" "${fixtures}/post-attempts"
    rm -f "${fixtures}/actions-runs-head" "${fixtures}/runs-head-mismatch"
    jq -cn --argjson id "$trusted_trigger_actor_id" \
        '{finders:[],trusted_orchestrator_actor_ids:[$id]}' |
        base64 | tr -d '\n' >"${fixtures}/registry.b64"
    jq -cn \
        --argjson id "$actor_id" \
        --arg login "$actor_login" \
        '{id:$id,login:$login,type:"Bot"}' >"${fixtures}/actor.json"
    jq -cn \
        --argjson id "$trigger_id" \
        --argjson author "$trusted_trigger_actor_id" \
        --arg created "$request_time" \
        '{
          id:$id,user:{id:$author,login:"trusted-trigger"},
          body:"@codex review",created_at:$created,
          issue_url:"https://api.github.com/repos/example/repo/issues/493"
        }' >"${fixtures}/trigger.json"
    printf '%s\n' '[[]]' >"${fixtures}/reactions.pages.json"
    printf '%s\n' '[[]]' >"${fixtures}/comments.pages.json"
    printf '%s\n' '[[]]' >"${fixtures}/reviews.pages.json"
    printf '%s\n' '[[]]' >"${fixtures}/inline.pages.json"
    printf '%s\n' '[[]]' >"${fixtures}/timeline.pages.json"
    rm -f "${fixtures}/head-stale" "${fixtures}/head-stale-calls" \
        "${fixtures}/head-stale-count"
    jq -cn --argjson author "$pr_author_id" --arg head "$head_sha" \
        '{number:493,user:{id:$author,login:"pr-author"},head:{sha:$head},
          base:{ref:"main",sha:"3333333333333333333333333333333333333333"}}' \
        >"${fixtures}/pr.json"
    rm -f "${fixtures}/pr-json-after" "${fixtures}/pulls-call-count" "${fixtures}/base-after-timeline" \
        "${fixtures}/pr-late.json"
    rm -f "${fixtures}/fail-endpoint"
    rm -f "${fixtures}/fail-endpoint-exact"
    rm -f "${fixtures}/fail-pull-api-at" "${fixtures}/pull-api-count"
    rm -f "${fixtures}"/fail-pr-after-* "${fixtures}"/pr-call-count-*
    rm -f "${fixtures}/slow-endpoint"
    rm -f "${fixtures}"/pr-state-* "${fixtures}"/fail-pr-*
    rm -f "${fixtures}/slow-pr" "${fixtures}/slow-sec"
    rm -f "${fixtures}/fail-base-read-once"
    rm -f "${fixtures}"/comment-*.json "${fixtures}"/review-*.json
    rm -f "${fixtures}"/reactions-*.pages.json
    rm -f "${fixtures}"/missing-*
    : >"$log"
}

new_cycle() {
    local timeout_args=()
    [ -z "${1:-}" ] || timeout_args=(--timeout-min "$1")
    write_defaults
    rm -f "$state" "${state%.json}.spend.json"
    "$helper" reserve \
        --state "$state" --repo example/repo --pr 493 \
        --head "$head_sha" --attempt 1 "${timeout_args[@]}" >/dev/null
    jq --arg reserved "$request_time" '.reserved_at = $reserved' \
        "$state" >"${state}.next"
    mv "${state}.next" "$state"
    "$helper" attach --state "$state" --trigger-id "$trigger_id" >/dev/null
}

run_check() {
    set +e
    check_out="$("$watchdog_bin" -k 5 "$watchdog_sec" "$helper" check \
        --state "$state" --actor-id "$actor_id" \
        --actor-login "$actor_login" --timeout-min 15 \
        --now "$1" 2>&1)"
    check_rc=$?
    set -e
    check_watchdog "$check_rc" run_check "$check_out"
}

# Same as run_check but keeps stderr apart in $check_err, so a case can assert
# on a diagnostic line while $check_out stays the parseable JSON result
# (harmon-devkit#1173: an unset base proof names its reason on stderr).
run_check_split() {
    check_err_file="$(mktemp "${test_tmp}/check-err.XXXXXX")"
    set +e
    check_out="$("$watchdog_bin" -k 5 "$watchdog_sec" "$helper" check \
        --state "$state" --actor-id "$actor_id" \
        --actor-login "$actor_login" --timeout-min 15 \
        --now "$1" 2>"$check_err_file")"
    check_rc=$?
    set -e
    check_err="$(cat "$check_err_file")"
    rm -f "$check_err_file"
    check_watchdog "$check_rc" run_check_split "$check_out $check_err"
}

# Same as run_check but omits --timeout-min entirely, for cases that need to
# exercise the flagless default/adoption path rather than an explicit 15
# that happens to equal the default (harmon-devkit#223 challenge round 2).
run_check_no_timeout_flag() {
    set +e
    check_out="$("$helper" check \
        --state "$state" --actor-id "$actor_id" \
        --actor-login "$actor_login" \
        --now "$1" 2>&1)"
    check_rc=$?
    set -e
}

assert_status() {
    expected_rc=$1
    expected_status=$2
    [ "$check_rc" -eq "$expected_rc" ] ||
        fail "expected rc $expected_rc, got $check_rc: $check_out"
    actual="$(printf '%s' "$check_out" | jq -r '.status' 2>/dev/null || true)"
    [ "$actual" = "$expected_status" ] ||
        fail "expected status $expected_status, got '$actual': $check_out"
}

# harmon-devkit#639 gauntlet challenge round 4 (orchestrator-authorized): a
# clean/findings result must expose which review/comment/reaction was
# accepted, so result.integrator's schema-required accepted.{surface,id,
# reviewed_commit} can actually be built from it.
assert_accepted() {
    expected_surface=$1
    expected_id=$2
    actual_surface="$(printf '%s' "$check_out" | jq -r '.accepted.surface // empty')"
    [ "$actual_surface" = "$expected_surface" ] ||
        fail "expected accepted.surface $expected_surface, got '$actual_surface': $check_out"
    actual_id="$(printf '%s' "$check_out" | jq -r '.accepted.id // empty')"
    [ "$actual_id" = "$expected_id" ] ||
        fail "expected accepted.id $expected_id, got '$actual_id': $check_out"
    actual_reviewed_commit="$(printf '%s' "$check_out" | jq -r '.accepted.reviewed_commit // empty')"
    [ "$actual_reviewed_commit" = "$head_sha" ] ||
        fail "expected accepted.reviewed_commit $head_sha, got '$actual_reviewed_commit': $check_out"
}

assert_no_attempt_machinery() {
    printf '%s' "$check_out" |
        jq -e '. as $result |
          ["acked", "results", "terminal_condition", "result_attempt"] as $keys |
          all($keys[]; . as $key | $result | has($key) | not)' >/dev/null ||
        fail "check output retained attempt accounting machinery: $check_out"
    printf '%s' "$check_out" |
        jq -e '(.accepted? // {}) | has("attempt") | not' >/dev/null ||
        fail "accepted evidence retained result-to-attempt attribution: $check_out"
}

echo "==> exact-trigger current-request +1 is clean"
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    '[[
      {
        id:9001,user:{id:$id,login:$login,type:"User"},
        content:"+1",created_at:"2026-07-31T08:00:00Z"
      }
    ]]' >"${fixtures}/reactions.pages.json"
# The driver reserves legacy finder-null state and must pass the Codex actor
# on both check paths. Exercise the real checker's requirement before proving
# that the same state becomes clean with the supplied actor below.
[ "$(jq -r '.finder' "$state")" = null ] || fail 'expected finder-null reservation'
actorless_rc=0
actorless_out="$("$helper" check --state "$state" --now '2026-07-31T08:01:00Z' 2>&1)" || actorless_rc=$?
[ "$actorless_rc" -eq 2 ] && [[ "$actorless_out" == *'no actor identity'* ]] ||
    fail "real checker unexpectedly accepted missing actor identity: $actorless_out"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean
assert_accepted reaction 9001

echo "==> stale +1 and PR-level reactions cannot satisfy the cycle"
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    '[[
      {
        user:{id:$id,login:$login},
        content:"+1",created_at:"2026-07-31T07:59:59Z"
      }
    ]]' >"${fixtures}/reactions.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 11 pending
if grep -Fq 'issues/493/reactions' "$log"; then
    fail "classifier queried PR-level reactions"
fi

echo "==> paginated current-head clean top-level comment is clean"
new_cycle
prefix="${head_sha:0:10}"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "$prefix" \
    '[[],[
      {
        id:77,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:02Z",
        body:("Codex Review: Didn\u0027t find any major issues.\n\n**Reviewed commit:** `" + $prefix + "`")
      }
    ]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean
assert_accepted comment 77

# #1504: both legacy and registry-reserved cycles share the same clean-body
# normalization. Keep the registry phrase unchanged; the marker is a wrapper,
# not a second terminal signal or a new head-binding mechanism.
for receipt_mode in legacy finder; do
    for receipt_case in clean blank-lines old wrong-head badge nonleading unknown-version finding trailing-prose untrusted; do
        echo "==> receipt $receipt_mode / $receipt_case"
        new_cycle
        if [ "$receipt_mode" = finder ]; then
            base64 <"${repo_root}/agent-registry.json" >"${fixtures}/registry.b64"
            rm -f "$state" "${state%.json}.spend.json"
            "$helper" reserve --state "$state" --repo example/repo --pr 493 \
                --head "$head_sha" --attempt 1 --finder codex-cloud >/dev/null
            jq --arg reserved "$request_time" '.reserved_at = $reserved' "$state" >"${state}.next"
            mv "${state}.next" "$state"
            "$helper" attach --state "$state" --trigger-id "$trigger_id" >/dev/null
        fi
        jq -cn --argjson id "$actor_id" --arg login "$actor_login" \
            --arg head "$head_sha" --arg case "$receipt_case" '
          "<!-- codex-review-receipt:v1 -->" as $marker |
          "Codex Review: Didn\u0027t find any major issues. Keep them coming!" as $phrase |
          (if $case == "wrong-head" then "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee" else $head end) as $reviewed |
          ($marker + "\n\n" + $phrase) as $receipt |
          (if $case == "blank-lines" then "\n\n" + $receipt
           elif $case == "old" then $phrase
           elif $case == "badge" then $receipt + "\n\n**P1** A race remains."
           elif $case == "nonleading" then "Context\n" + $receipt
           elif $case == "unknown-version" then "<!-- codex-review-receipt:v2 -->\n\n" + $phrase
           elif $case == "finding" then $marker + "\n\nA race remains."
           elif $case == "trailing-prose" then $receipt + "\n\nA race remains."
           else $receipt end) as $body |
          [[{id:8400,user:{id:(if $case == "untrusted" then 5150 else $id end),login:$login,type:"Bot"},
             created_at:"2026-07-31T08:00:02Z",
             body:($body + "\n\n**Reviewed commit:** `" + $reviewed + "`\n\n" +
               "<details>\n<summary>About Codex</summary>\nMention @codex for help.\n</details>")}]]
          ' >"${fixtures}/comments.pages.json"
        run_check '2026-07-31T08:01:00Z'
        case "$receipt_case" in
        clean | blank-lines | old)
            assert_status 0 clean
            assert_accepted comment 8400
            ;;
        wrong-head) assert_status 11 pending ;;
        untrusted) assert_status 2 indeterminate ;;
        trailing-prose) assert_status 2 indeterminate ;;
        *) assert_status 10 findings ;;
        esac
    done
done

# Codex does not emit the bare sentence — it appends a praise clause, and the
# clause varies. "Keep it up!" (#239), "Nice work!" (#225) and "Chef's kiss."
# (#239, a later run) are all verbatim from this repo's own history. The
# fixture above uses the bare form, so on its own it pinned a phrasing Codex
# has never actually produced: the classifier compared for equality, every real
# clean verdict fell through to "findings", and the cloud gate could not go
# green for any PR.
#
# Every clause below was observed in the wild, and together they show why no
# list and no pattern could have held: they run from a bare emoji shortcode
# (":+1:") to a 41-character sentence, and three of the eight turned up inside
# twenty-five minutes.
#
# They are pinned as regression fixtures, NOT as an allowlist. The classifier
# consults neither a list nor a shape — it does not read the tail at all — so a
# clause absent from here passes just the same. What these guard is that the
# tail stays out of the decision.
for suffix in "Keep it up!" "Nice work!" "Chef's kiss." "Bravo." "Swish!" \
    "You're on a roll." ":+1:" "Already looking forward to the next diff."; do
    echo "==> a clean verdict with the trailing '${suffix}' is still clean"
    new_cycle
    prefix="${head_sha:0:10}"
    jq -cn \
        --argjson id "$actor_id" \
        --arg login "$actor_login" \
        --arg prefix "$prefix" \
        --arg suffix "$suffix" \
        '[[],[
      {
        id:78,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:02Z",
        body:("Codex Review: Didn\u0027t find any major issues. " + $suffix +
          "\n\n**Reviewed commit:** `" + $prefix + "`")
      }
    ]]' >"${fixtures}/comments.pages.json"
    run_check '2026-07-31T08:01:00Z'
    assert_status 0 clean
done

# An UNOBSERVED clause is clean. That is the point of the change: the allowlist
# could not converge — eight clauses, three of them inside twenty-five minutes —
# so every unlisted one was a false blocker on a clean review, and one
# deadlocked the very PR that was fixing it.
echo "==> an UNOBSERVED trailing clause is clean"
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" \
    '[[
      {
        id:104,user:{id:$id,login:$login},
        submitted_at:"2026-07-31T08:00:04Z",
        commit_id:$head,
        body:"Codex Review: Didn\u0027t find any major issues. Great job everyone!"
      }
    ]]' >"${fixtures}/reviews.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean
assert_accepted review 104

# The tail is NOT consulted. Everything above the "Reviewed commit" line after
# the verdict sentence is stripped, so no corpus of caveat phrasings belongs
# here any more — three revisions of that corpus each passed while the
# classifier they guarded was fail-open, which is what retired the approach.
#
# What replaces it is the ACCEPTED RESIDUAL, pinned deliberately below so it is
# visible rather than discovered: an unbadged concern appended to the verdict
# sentence classifies clean. That is the known cost of not parsing the tail.
echo "==> ACCEPTED RESIDUAL: an unbadged concern on the verdict line is clean"
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" \
    '[[
      {
        id:104,user:{id:$id,login:$login},
        submitted_at:"2026-07-31T08:00:04Z",
        commit_id:$head,
        body:"Codex Review: Didn\u0027t find any major issues. But a race remains."
      }
    ]]' >"${fixtures}/reviews.pages.json"
run_check '2026-07-31T08:01:00Z'
# Deliberate. Codex has never posted an unbadged concern — every finding it has
# made in this repo carried a severity badge, including an observed P3 — and
# this would require it to contradict itself inside one sentence. The gate
# promotes a draft to ready-for-review rather than merging, so a human still
# reads the PR.
# If this ever fires in the wild, do NOT resume parsing the clause: raise it
# with the maintainer, because the assumption behind the design has broken.
assert_status 0 clean

# GitHub auto-creates a body-less COMMENTED review shell to carry inline
# comments, and Codex posts one before its inline findings land. An empty body
# is no evidence: jq's `"" | split("\n")` is `[]`, so before the guard this
# crashed the classifier with jq's own exit 5 (harmon-devkit#392, hit live on
# harmon-init#766) — and classifying it instead would read the shell as
# `findings` and hard-block a cycle whose real review has not arrived.
echo "==> an empty-body review shell is no evidence, not a crash"
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" \
    '[[
      {
        id:104,user:{id:$id,login:$login},
        submitted_at:"2026-07-31T08:00:04Z",
        commit_id:$head,
        body:""
      }
    ]]' >"${fixtures}/reviews.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 11 pending

echo "==> an empty-body shell does not mask a clean review on the same head"
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" \
    '[[
      {
        id:104,user:{id:$id,login:$login},
        submitted_at:"2026-07-31T08:00:04Z",
        commit_id:$head,
        body:""
      },
      {
        id:105,user:{id:$id,login:$login},
        submitted_at:"2026-07-31T08:00:05Z",
        commit_id:$head,
        body:"Codex Review: Didn\u0027t find any major issues."
      }
    ]]' >"${fixtures}/reviews.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean

# The inverse ordering is the race (devkit#392 challenge round 1): Codex posts
# the shell BEFORE its verdict or findings, so a shell NEWER than the clean
# evidence means the next review is already in flight and the older clean
# result cannot vouch for it. Time-ordered deliberately — a dangling shell
# older than the clean evidence (the previous case) ages out rather than
# deadlocking the cycle.
echo "==> a dangling shell newer than the clean evidence keeps the cycle pending"
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" \
    '[[
      {
        id:104,user:{id:$id,login:$login},
        submitted_at:"2026-07-31T08:00:04Z",
        commit_id:$head,
        body:"Codex Review: Didn\u0027t find any major issues."
      },
      {
        id:105,user:{id:$id,login:$login},
        submitted_at:"2026-07-31T08:00:06Z",
        commit_id:$head,
        body:""
      }
    ]]' >"${fixtures}/reviews.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 11 pending

echo "==> a dangling shell newer than the trigger thumbs-up keeps the cycle pending"
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" \
    '[[
      {
        id:105,user:{id:$id,login:$login},
        submitted_at:"2026-07-31T08:00:06Z",
        commit_id:$head,
        body:""
      }
    ]]' >"${fixtures}/reviews.pages.json"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    '[[
      {
        user:{id:$id,login:$login},
        content:"+1",
        created_at:"2026-07-31T08:00:05Z"
      }
    ]]' >"${fixtures}/reactions.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 11 pending

# A concern on its OWN line is still caught, by the boilerplate rule — the tail
# exemption is confined to the verdict line and does not extend down the body.
echo "==> a concern on its own line is still indeterminate"
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" \
    '[[
      {
        id:104,user:{id:$id,login:$login},
        submitted_at:"2026-07-31T08:00:04Z",
        commit_id:$head,
        body:"Codex Review: Didn\u0027t find any major issues.\n\nBut a race remains.\n\n**Reviewed commit:** `abc1234`"
      }
    ]]' >"${fixtures}/reviews.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 2 indeterminate

echo "==> a clean-shaped review body with a praise clause is clean"
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" \
    '[[
      {
        id:101,user:{id:$id,login:$login},
        submitted_at:"2026-07-31T08:00:04Z",
        commit_id:$head,
        body:"Codex Review: Didn\u0027t find any major issues. Keep it up!"
      }
    ]]' >"${fixtures}/reviews.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean

echo "==> a newer valid clean review supersedes an older unrecognized review body"
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" '
    [[
      {
        id:201,user:{id:$id,login:$login},
        submitted_at:"2026-07-31T08:00:04Z",commit_id:$head,
        body:"Codex Review: Didn\u0027t find any major issues.\n\nBut a race remains."
      },
      {
        id:202,user:{id:$id,login:$login},
        submitted_at:"2026-07-31T08:00:05Z",commit_id:$head,
        body:"Codex Review: Didn\u0027t find any major issues. Keep it up!"
      }
    ]]' >"${fixtures}/reviews.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean
assert_accepted review 202

echo "==> a newer valid clean review supersedes an older unrecognized top-level result"
new_cycle
prefix="${head_sha:0:10}"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "$prefix" '
    [[{
      id:203,user:{id:$id,login:$login},
      created_at:"2026-07-31T08:00:04Z",
      body:("Codex Review: Didn\u0027t find any major issues.\n\nBut a race remains.\n\n**Reviewed commit:** `" + $prefix + "`")
    }]]' >"${fixtures}/comments.pages.json"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" '
    [[{
      id:204,user:{id:$id,login:$login},
      submitted_at:"2026-07-31T08:00:05Z",commit_id:$head,
      body:"Codex Review: Didn\u0027t find any major issues. Keep it up!"
    }]]' >"${fixtures}/reviews.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean
assert_accepted review 204

echo "==> a newer clean top-level result supersedes an older unrecognized review after the window"
new_cycle
jq '.requires_full_window = true' "$state" >"${state}.next"
mv "${state}.next" "$state"
prefix="${head_sha:0:10}"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" '
    [[{
      id:205,user:{id:$id,login:$login},
      submitted_at:"2026-07-31T08:00:04Z",commit_id:$head,
      body:"Codex Review: Didn\u0027t find any major issues.\n\nBut a race remains."
    }]]' >"${fixtures}/reviews.pages.json"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "$prefix" '
    [[{
      id:206,user:{id:$id,login:$login},
      created_at:"2026-07-31T08:00:05Z",
      body:("Codex Review: Didn\u0027t find any major issues. Keep it up!\n\n**Reviewed commit:** `" + $prefix + "`")
    }]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 11 pending
run_check '2026-07-31T08:15:00Z'
assert_status 0 clean
assert_accepted comment 206

echo "==> a higher-id unrecognized top-level result wins a same-second tie"
new_cycle
prefix="${head_sha:0:10}"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "$prefix" '
    [[
      {
        id:201,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:05Z",
        body:("Codex Review: Didn\u0027t find any major issues. Keep it up!\n\n**Reviewed commit:** `" + $prefix + "`")
      },
      {
        id:202,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:05Z",
        body:("Codex Review: Didn\u0027t find any major issues.\n\nBut a race remains.\n\n**Reviewed commit:** `" + $prefix + "`")
      }
    ]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 2 indeterminate

# A severity marker anywhere in the body is a finding outright, whatever the
# verdict line says. This is the protection that still covers the verdict
# line's own tail: the classifier does not parse that tail, so a badge is what
# catches a finding parked there. An UNBADGED qualifier on that line is the
# residual documented above `verdict_class` and tracked as evanharmon1/harmon-devkit#285.
for tail in "P1: the retry path is unguarded" "P0: data loss on rollback" \
    "P3: newline-filename parsing fails" "P10: a future severity"; do
    echo "==> a verdict line carrying '${tail}' is a finding"
    new_cycle
    jq -cn \
        --argjson id "$actor_id" \
        --arg login "$actor_login" \
        --arg head "$head_sha" \
        --arg tail "$tail" \
        '[[
      {
        id:103,user:{id:$id,login:$login},
        submitted_at:"2026-07-31T08:00:04Z",
        commit_id:$head,
        body:("Codex Review: Didn\u0027t find any major issues. " + $tail)
      }
    ]]' >"${fixtures}/reviews.pages.json"
    run_check '2026-07-31T08:01:00Z'
    assert_status 10 findings
    assert_accepted review 103
done

# The "trailing clause that does not read as praise" corpus that used to live
# here — "However a race remains", "See item 3", "However, 2 concerns:" — is
# gone with the parser it guarded. All of those now classify clean, which is
# the same accepted residual pinned above, and repeating it per phrasing would
# only imply the tail is being inspected when it is not.
#
# The protections that do NOT depend on the tail are exercised above and below:
# a severity badge anywhere in the body, a non-clean verdict sentence, any
# non-boilerplate line, and inline comments on the current head.

echo "==> a concern parked on a LATER line is not clean"
# The verdict line can read perfectly clean while a warning sits further down,
# where no badge marks it. Only the first line was ever constrained, so nothing
# else would catch this.
new_cycle
prefix="${head_sha:0:10}"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "$prefix" \
    '[[],[
      {
        id:106,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:02Z",
        body:("Codex Review: Didn\u0027t find any major issues. Keep it up!\n\n" +
          "However a race remains.\n\n**Reviewed commit:** `" + $prefix + "`")
      }
    ]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 2 indeterminate

echo "==> a concern appended AFTER the About block is not clean"
# Cutting the body at the first "<details" validates only what precedes it, so
# anything after the closing tag was invisible.
new_cycle
prefix="${head_sha:0:10}"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "$prefix" \
    '[[],[
      {
        id:108,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:02Z",
        body:("Codex Review: Didn\u0027t find any major issues. Keep it up!\n\n" +
          "**Reviewed commit:** `" + $prefix + "`\n\n" +
          "<details> <summary>About Codex in GitHub</summary>\nblah\n</details>\n\n" +
          "However a race remains.")
      }
    ]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 2 indeterminate

echo "==> a concern appended to the Reviewed commit LINE is not clean"
# startswith on the label accepted trailing text — the same hole the verdict
# line had, one line lower.
new_cycle
prefix="${head_sha:0:10}"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "$prefix" \
    '[[],[
      {
        id:110,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:02Z",
        body:("Codex Review: Didn\u0027t find any major issues. Keep it up!\n\n" +
          "**Reviewed commit:** `" + $prefix + "` However a race remains.")
      }
    ]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 2 indeterminate

echo "==> a concern hidden in a NON-About collapsed block is not clean"
# Removal is anchored on the summary, so an arbitrary <details> is not a
# hiding place.
new_cycle
prefix="${head_sha:0:10}"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "$prefix" \
    '[[],[
      {
        id:111,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:02Z",
        body:("Codex Review: Didn\u0027t find any major issues. Keep it up!\n\n" +
          "**Reviewed commit:** `" + $prefix + "`\n\n" +
          "<details><summary>Notes</summary>\nHowever a race remains.\n</details>")
      }
    ]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 2 indeterminate

echo "==> an unterminated About block fails closed"
new_cycle
prefix="${head_sha:0:10}"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "$prefix" \
    '[[],[
      {
        id:109,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:02Z",
        body:("Codex Review: Didn\u0027t find any major issues. Keep it up!\n\n" +
          "**Reviewed commit:** `" + $prefix + "`\n\n" +
          "<details> never closed\nHowever a race remains.")
      }
    ]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 2 indeterminate

echo "==> the real clean layout — verdict, Reviewed commit, About block — is clean"
new_cycle
prefix="${head_sha:0:10}"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "$prefix" \
    '[[],[
      {
        id:107,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:02Z",
        body:("Codex Review: Didn\u0027t find any major issues. Keep it up!\n\n" +
          "**Reviewed commit:** `" + $prefix + "`\n\n" +
          "<details> <summary>About Codex in GitHub</summary>\n" +
          "Reviews are triggered when you open a pull request.\n</details>")
      }
    ]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean

echo "==> a finding whose body merely CONTAINS the verdict is still a finding"
# The guard on prefix matching: the sentence has to START the line. Without
# this, relaxing equality to a prefix could be relaxed further by accident.
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" \
    '[[
      {
        id:102,user:{id:$id,login:$login},
        submitted_at:"2026-07-31T08:00:04Z",
        commit_id:$head,
        body:"Unlike the clean case, Codex Review: Didn\u0027t find any major issues. is quoted here as P1 evidence."
      }
    ]]' >"${fixtures}/reviews.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings
assert_accepted review 102

echo "==> exact-head evidence from before a new request does not satisfy that cycle"
new_cycle
prefix="${head_sha:0:10}"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "$prefix" \
    '[[
      {
        id:76,user:{id:$id,login:$login},
        created_at:"2026-07-31T07:00:00Z",
        body:("Codex Review: Didn\u0027t find any major issues.\n\n**Reviewed commit:** `" +
          $prefix + "`")
      }
    ]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 11 pending

echo "==> recreated state keeps an earlier current-head finding in the adjudication set"
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" \
    '[[
      {
        id:77,user:{id:$id,login:$login},
        submitted_at:"2026-07-31T07:00:00Z",
        commit_id:$head,
        body:"P1: unresolved finding from the earlier local cycle"
      }
    ]]' >"${fixtures}/reviews.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings
assert_accepted review 77

echo "==> a malformed current-head review timestamp is indeterminate"
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" \
    '[[
      {
        id:78,user:{id:$id,login:$login},submitted_at:"zz",
        commit_id:$head,body:"Codex Review: Didn\u0027t find any major issues."
      }
    ]]' >"${fixtures}/reviews.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 2 indeterminate
grep -Fq "malformed submitted_at timestamp" <<<"$check_out" ||
    fail "malformed review timestamp did not name the field: $check_out"

echo "==> paginated current-head inline comment is a finding"
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" \
    '[[],[
      {
        id:88,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:03Z",
        commit_id:$head,original_commit_id:$head,
        body:"P1: confirmed issue"
      }
    ]]' >"${fixtures}/inline.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings

echo "==> a remapped previous-head inline comment stays stale"
new_cycle
previous_head="$(git rev-parse HEAD^)"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" \
    --arg previous "$previous_head" \
    '[[
      {
        id:89,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:03Z",
        commit_id:$head,original_commit_id:$previous,
        body:"P1: fixed on a previous head"
      }
    ]]' >"${fixtures}/inline.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 11 pending

# ── adjudicated current-head findings (evanharmon1/harmon-devkit#275) ───────
#
# Counting current-head inline comments made the two-attempt contract
# unfinishable for a head carrying a declined P2: the settled finding
# re-blocked every later check until a new commit moved the head. The
# partition below is a strict relaxation — a finding is settled by a trusted
# in-thread reply, and by nothing else.

# The findings review that accompanies real inline findings. Codex posts both:
# a review body and the findings themselves as inline comments.
#
# The body is the REAL observed payload from evanharmon1/harmon-devkit#355 and
# #273, LEADING BLANK LINE INCLUDED: "\n### 💡 Codex Review\n\n…". That blank
# is load-bearing — a heading test anchored on the literal first line matches
# no genuine findings review at all, which makes the whole settlement path
# inert. A heading-first body is pinned separately below.
#
# Suppressing this review once its inline comments are adjudicated is the other
# half of the fix — without it the same settled findings block from the other
# side. So the body is CARRIER-ONLY: the heading, the boilerplate sentence
# observed on #355, and the Reviewed-commit metadata. It carries no severity
# badge, because the badges live on the inline comments it points at. A badged
# body, and an unbadged concern in the body, are each a finding attribution
# cannot reach; both are pinned separately below.
codex_findings_review() {
    jq -cn \
        --argjson id "$actor_id" \
        --arg login "$actor_login" \
        --arg head "$head_sha" \
        '[[
          {
            id:120,user:{id:$id,login:$login},
            submitted_at:"2026-07-31T08:00:04Z",
            commit_id:$head,
            body:("\n### \ud83d\udca1 Codex Review\n\nHere are some automated review suggestions for this pull request.\n\n**Reviewed commit:** `" + ($head[0:10]) + "`")
          }
        ]]' >"${fixtures}/reviews.pages.json"
}

echo "==> a trusted in-thread reply adjudicates a current-head inline finding"
# The replier is an OWNER who is NOT the PR author, so this pins the
# association branch of the trust rule by itself. The authorship branch is
# pinned separately by the CONTRIBUTOR case below.
new_cycle
codex_findings_review
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --argjson owner "$owner_id" \
    --arg head "$head_sha" \
    '[[
      {
        id:88,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:03Z",updated_at:"2026-07-31T08:00:03Z",
        commit_id:$head,original_commit_id:$head,pull_request_review_id:120,
        body:"P2: consider hardening the retry path"
      },
      {
        id:89,user:{id:$owner,login:"repo-owner"},
        created_at:"2026-07-31T08:00:30Z",updated_at:"2026-07-31T08:00:30Z",
        author_association:"OWNER",in_reply_to_id:88,
        body:"Declined: the retry path is bounded by the attempt deadline."
      }
    ]]' >"${fixtures}/inline.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean
assert_accepted review 120
# The detail must distinguish this from a verdict Codex itself posted: only
# here did a human write the rationale that now stands on the PR.
printf '%s' "$check_out" | jq -e '.detail | test("adjudicated")' >/dev/null ||
    fail "adjudicated-clean did not report a distinct detail: $check_out"

carrier_inline=$(cat "${fixtures}/inline.pages.json")
for carrier_case in settled unresolved badge prose other-comment wrong-case indented after-blank after-heading inside-about unmarked-inside-about repeated-marker; do
    echo "==> receipt marker in a findings carrier: $carrier_case"
    new_cycle
    codex_findings_review
    carrier_reviews=$(cat "${fixtures}/reviews.pages.json")
    jq --arg case "$carrier_case" '
      "<!-- codex-review-receipt:v1 -->" as $marker |
      "\n\n<details><summary>About Codex</summary>\nBoilerplate\n" as $about |
      .[0][0].body |= (
        ltrimstr("\n") as $carrier |
        (if $case == "other-comment" then "<!-- unrelated -->\n" + $carrier
         elif $case == "wrong-case" then ($marker | ascii_upcase) + "\n" + $carrier
         elif $case == "indented" then " " + $marker + "\n" + $carrier
         elif $case == "after-blank" then "\n" + $marker + "\n" + $carrier
         elif $case == "after-heading" then ($carrier | sub("\n"; "\n" + $marker + "\n"))
         elif $case == "unmarked-inside-about" then $carrier
         elif $case == "repeated-marker" then $marker + "\n" + $marker + "\n" + $carrier
         else $marker + "\n" + $carrier end) +
        (if $case == "badge" then "\n\nP2: Review body finding."
         elif $case == "prose" then "\n\nReview body concern."
         else "" end) +
        $about + (if $case == "inside-about" or $case == "unmarked-inside-about"
                  then $marker + "\n" else "" end) + "</details>")
    ' <<<"$carrier_reviews" >"${fixtures}/reviews.pages.json"
    jq --arg case "$carrier_case" 'if $case == "unresolved" then .[0] |= .[0:1] else . end' \
        <<<"$carrier_inline" >"${fixtures}/inline.pages.json"
    run_check '2026-07-31T08:01:00Z'
    if [[ $carrier_case == settled ]]; then
        assert_status 0 clean
        assert_accepted review 120
    else
        assert_status 10 findings
    fi
done

echo "==> an attributed empty-body review with answered inline findings is clean after the window"
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" '
    [[{
      id:120,user:{id:$id,login:$login},
      submitted_at:"2026-07-31T08:00:04Z",commit_id:$head,body:""
    }]]' >"${fixtures}/reviews.pages.json"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --argjson owner "$owner_id" \
    --arg head "$head_sha" '
    [[
      {
        id:88,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:03Z",updated_at:"2026-07-31T08:00:03Z",
        commit_id:$head,original_commit_id:$head,pull_request_review_id:120,
        body:"P2: consider hardening the retry path"
      },
      {
        id:89,user:{id:$owner,login:"repo-owner"},
        created_at:"2026-07-31T08:00:30Z",updated_at:"2026-07-31T08:00:30Z",
        author_association:"OWNER",in_reply_to_id:88,
        body:"Declined: the retry path is bounded by the attempt deadline."
      }
    ]]' >"${fixtures}/inline.pages.json"
run_check '2026-07-31T08:16:00Z'
assert_status 0 clean
assert_accepted review 120

# The dangling-shell barrier at the adjudicated-clean exit reads ONLY the
# adjudication evidence — the bot's current-head findings and the in-thread
# replies to them (devkit#392 challenge round 2). An unrelated inline comment
# newer than the shell must not clear the barrier, or an in-flight review is
# vouched for by activity that adjudicated nothing.
echo "==> an unrelated inline comment does not clear the dangling-shell barrier"
new_cycle
codex_findings_review
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" \
    '[[
      {
        id:120,user:{id:$id,login:$login},
        submitted_at:"2026-07-31T08:00:04Z",
        commit_id:$head,
        body:("\n### 💡 Codex Review\n\nHere are some automated review suggestions for this pull request.\n\n**Reviewed commit:** `" + ($head[0:10]) + "`")
      },
      {
        id:121,user:{id:$id,login:$login},
        submitted_at:"2026-07-31T08:00:40Z",
        commit_id:$head,
        body:""
      }
    ]]' >"${fixtures}/reviews.pages.json"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --argjson owner "$owner_id" \
    --arg head "$head_sha" \
    '[[
      {
        id:88,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:03Z",updated_at:"2026-07-31T08:00:03Z",
        commit_id:$head,original_commit_id:$head,pull_request_review_id:120,
        body:"P2: consider hardening the retry path"
      },
      {
        id:89,user:{id:$owner,login:"repo-owner"},
        created_at:"2026-07-31T08:00:30Z",updated_at:"2026-07-31T08:00:30Z",
        author_association:"OWNER",in_reply_to_id:88,
        body:"Declined: the retry path is bounded by the attempt deadline."
      },
      {
        id:90,user:{id:$owner,login:"repo-owner"},
        created_at:"2026-07-31T08:00:50Z",updated_at:"2026-07-31T08:00:50Z",
        author_association:"OWNER",
        body:"Unrelated note on another thread."
      }
    ]]' >"${fixtures}/inline.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 11 pending

# At the adjudicated-clean exit the shell barrier is UNCONDITIONAL — no
# timestamp comparison (devkit#392 challenge round 3). A shell still dangling
# once the clean-verdict paths above have all declined is a review in flight
# or an abandoned one, and both are pending; time-ordering it against inline
# activity was fail-open twice, because a shell is opaque and other threads'
# timestamps cannot be correlated against it. Bounded: the attempt machinery
# re-triggers and Codex posts strictly newer evidence that resolves the cycle.
echo "==> a dangling shell holds the adjudicated-clean exit at pending regardless of age"
new_cycle
codex_findings_review
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" \
    '[[
      {
        id:120,user:{id:$id,login:$login},
        submitted_at:"2026-07-31T08:00:04Z",
        commit_id:$head,
        body:("\n### 💡 Codex Review\n\nHere are some automated review suggestions for this pull request.\n\n**Reviewed commit:** `" + ($head[0:10]) + "`")
      },
      {
        id:121,user:{id:$id,login:$login},
        submitted_at:"2026-07-31T08:00:10Z",
        commit_id:$head,
        body:""
      }
    ]]' >"${fixtures}/reviews.pages.json"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --argjson owner "$owner_id" \
    --arg head "$head_sha" \
    '[[
      {
        id:88,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:03Z",updated_at:"2026-07-31T08:00:03Z",
        commit_id:$head,original_commit_id:$head,pull_request_review_id:120,
        body:"P2: consider hardening the retry path"
      },
      {
        id:89,user:{id:$owner,login:"repo-owner"},
        created_at:"2026-07-31T08:00:30Z",updated_at:"2026-07-31T08:00:30Z",
        author_association:"OWNER",in_reply_to_id:88,
        body:"Declined: the retry path is bounded by the attempt deadline."
      }
    ]]' >"${fixtures}/inline.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 11 pending

# GitHub timestamps to whole seconds, so a shell and the clean verdict can
# tie. A tie is undecidable — the verdict may belong to the shell's review or
# predate one now in flight — and the strict `>` reads it as pending: fail
# closed, self-healing via the attempt machinery's strictly newer evidence
# (devkit#392 challenge round 3).
echo "==> a clean verdict tying the shell's second stays pending, not clean"
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" \
    '[[
      {
        id:104,user:{id:$id,login:$login},
        submitted_at:"2026-07-31T08:00:06Z",
        commit_id:$head,
        body:"Codex Review: Didn\u0027t find any major issues."
      },
      {
        id:105,user:{id:$id,login:$login},
        submitted_at:"2026-07-31T08:00:06Z",
        commit_id:$head,
        body:""
      }
    ]]' >"${fixtures}/reviews.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 11 pending

echo "==> a reply trusted only by PR authorship adjudicates the finding"
# A shepherd driving a fork PR replies as the PR author with association
# CONTRIBUTOR. Refusing that would leave the contract unfinishable for exactly
# the sessions this helper exists to serve.
new_cycle
codex_findings_review
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --argjson author "$pr_author_id" \
    --arg head "$head_sha" \
    '[[
      {
        id:88,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:03Z",updated_at:"2026-07-31T08:00:03Z",
        commit_id:$head,original_commit_id:$head,pull_request_review_id:120,
        body:"P2: consider hardening the retry path"
      },
      {
        id:89,user:{id:$author,login:"pr-author"},
        created_at:"2026-07-31T08:00:30Z",updated_at:"2026-07-31T08:00:30Z",
        author_association:"CONTRIBUTOR",in_reply_to_id:88,
        body:"Fixed in a follow-up commit on this branch."
      }
    ]]' >"${fixtures}/inline.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean
printf '%s' "$check_out" | jq -e '.detail | test("adjudicated")' >/dev/null ||
    fail "PR-author reply did not report adjudicated-clean: $check_out"

echo "==> an untrusted bystander reply does not adjudicate a finding"
new_cycle
codex_findings_review
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --argjson outsider "$outsider_id" \
    --arg head "$head_sha" \
    '[[
      {
        id:88,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:03Z",updated_at:"2026-07-31T08:00:03Z",
        commit_id:$head,original_commit_id:$head,pull_request_review_id:120,
        body:"P1: confirmed issue"
      },
      {
        id:90,user:{id:$outsider,login:"passer-by"},
        created_at:"2026-07-31T08:00:30Z",updated_at:"2026-07-31T08:00:30Z",
        author_association:"NONE",in_reply_to_id:88,
        body:"Looks fine to me."
      }
    ]]' >"${fixtures}/inline.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings

echo "==> the bot cannot adjudicate its own finding"
new_cycle
codex_findings_review
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" \
    '[[
      {
        id:88,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:03Z",updated_at:"2026-07-31T08:00:03Z",
        commit_id:$head,original_commit_id:$head,pull_request_review_id:120,
        body:"P1: confirmed issue"
      },
      {
        id:91,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:30Z",updated_at:"2026-07-31T08:00:30Z",
        author_association:"COLLABORATOR",in_reply_to_id:88,
        body:"Following up on my own comment."
      }
    ]]' >"${fixtures}/inline.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings

echo "==> a finding edited after its reply is unresolved again"
# Codex revises a finding in place, so a reply that predates the edit answered
# different text.
new_cycle
codex_findings_review
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --argjson author "$pr_author_id" \
    --arg head "$head_sha" \
    '[[
      {
        id:88,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:03Z",updated_at:"2026-07-31T08:00:45Z",
        commit_id:$head,original_commit_id:$head,pull_request_review_id:120,
        body:"P1: revised — the retry path is unguarded on the second attempt"
      },
      {
        id:89,user:{id:$author,login:"pr-author"},
        created_at:"2026-07-31T08:00:30Z",updated_at:"2026-07-31T08:00:30Z",
        author_association:"OWNER",in_reply_to_id:88,
        body:"Declined: answered the pre-edit text."
      }
    ]]' >"${fixtures}/inline.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings

echo "==> a reply in the SAME second as the edit does not adjudicate"
# GitHub timestamps are second-precision, so a tie cannot prove the reply came
# after the edit — and resolving it in the reply's favour would adjudicate text
# the replier may never have seen.
new_cycle
codex_findings_review
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --argjson author "$pr_author_id" \
    --arg head "$head_sha" \
    '[[
      {
        id:88,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:03Z",updated_at:"2026-07-31T08:00:30Z",
        commit_id:$head,original_commit_id:$head,pull_request_review_id:120,
        body:"P1: revised in the same second the reply landed"
      },
      {
        id:89,user:{id:$author,login:"pr-author"},
        created_at:"2026-07-31T08:00:30Z",updated_at:"2026-07-31T08:00:30Z",
        author_association:"OWNER",in_reply_to_id:88,
        body:"Declined: may have answered the pre-edit text."
      }
    ]]' >"${fixtures}/inline.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings

echo "==> one adjudicated finding does not settle its unanswered sibling"
new_cycle
codex_findings_review
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --argjson author "$pr_author_id" \
    --arg head "$head_sha" \
    '[[
      {
        id:88,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:03Z",updated_at:"2026-07-31T08:00:03Z",
        commit_id:$head,original_commit_id:$head,pull_request_review_id:120,
        body:"P2: consider hardening the retry path"
      },
      {
        id:89,user:{id:$author,login:"pr-author"},
        created_at:"2026-07-31T08:00:30Z",updated_at:"2026-07-31T08:00:30Z",
        author_association:"OWNER",in_reply_to_id:88,
        body:"Declined: bounded by the attempt deadline."
      },
      {
        id:92,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:05Z",updated_at:"2026-07-31T08:00:05Z",
        commit_id:$head,original_commit_id:$head,pull_request_review_id:120,
        body:"P1: data loss on rollback"
      }
    ]]' >"${fixtures}/inline.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings
assert_accepted review 120

echo "==> a findings review with no current-head inline comments still gates"
# Suppression is per review and requires at least one attributed current-head
# inline finding. A findings review standing alone has nothing attributed to
# it, so it keeps its old behaviour.
new_cycle
codex_findings_review
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings
assert_accepted review 120

echo "==> a second findings review is not settled by the first review's findings"
# The two-attempt contract makes two findings reviews on one head routine. When
# the second states its finding in the review BODY and has no inline comments
# of its own, a global "something was adjudicated" flag would suppress it too
# and report adjudicated-clean over an unanswered finding. Attribution by
# `pull_request_review_id` is what keeps them apart.
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" \
    '[[
      {
        id:120,user:{id:$id,login:$login},
        submitted_at:"2026-07-31T08:00:04Z",
        commit_id:$head,
        body:("\n### \ud83d\udca1 Codex Review\n\nHere are some automated review suggestions for this pull request.\n\n**Reviewed commit:** `" + ($head[0:10]) + "`")
      },
      {
        id:121,user:{id:$id,login:$login},
        submitted_at:"2026-07-31T08:00:40Z",
        commit_id:$head,
        body:"### Codex Review\n\nP1: the second attempt still loses data on rollback."
      }
    ]]' >"${fixtures}/reviews.pages.json"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --argjson author "$pr_author_id" \
    --arg head "$head_sha" \
    '[[
      {
        id:88,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:03Z",updated_at:"2026-07-31T08:00:03Z",
        commit_id:$head,original_commit_id:$head,pull_request_review_id:120,
        body:"P2: consider hardening the retry path"
      },
      {
        id:89,user:{id:$author,login:"pr-author"},
        created_at:"2026-07-31T08:00:30Z",updated_at:"2026-07-31T08:00:30Z",
        author_association:"OWNER",in_reply_to_id:88,
        body:"Declined: bounded by the attempt deadline."
      }
    ]]' >"${fixtures}/inline.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings

echo "==> a badged review body is not settled by its adjudicated inline findings"
# Codex states some findings in the review body itself, where attribution
# cannot reach them — there is no inline comment to reply to. Settling the
# review on the strength of its attributed comments would discard the badged
# one in silence. The test is the ABSENCE of a stable badge, not a reading of
# the prose.
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" \
    '[[
      {
        id:120,user:{id:$id,login:$login},
        submitted_at:"2026-07-31T08:00:04Z",
        commit_id:$head,
        body:"\n### \ud83d\udca1 Codex Review\n\nP1: the rollback path also loses data.\n\nMore in the inline comments."
      }
    ]]' >"${fixtures}/reviews.pages.json"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --argjson author "$pr_author_id" \
    --arg head "$head_sha" \
    '[[
      {
        id:88,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:03Z",updated_at:"2026-07-31T08:00:03Z",
        commit_id:$head,original_commit_id:$head,pull_request_review_id:120,
        body:"P2: consider hardening the retry path"
      },
      {
        id:89,user:{id:$author,login:"pr-author"},
        created_at:"2026-07-31T08:00:30Z",updated_at:"2026-07-31T08:00:30Z",
        author_association:"OWNER",in_reply_to_id:88,
        body:"Declined: bounded by the attempt deadline."
      }
    ]]' >"${fixtures}/inline.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings

echo "==> an unbadged concern in a settled review's body survives adjudication"
# The badge test cannot see this one — an unbadged concern carries no marker —
# so the settled path also requires a CARRIER-ONLY body. Without that, the
# concern rides through on the strength of the adjudicated inline comment.
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" \
    '[[
      {
        id:120,user:{id:$id,login:$login},
        submitted_at:"2026-07-31T08:00:04Z",
        commit_id:$head,
        body:("\n### \ud83d\udca1 Codex Review\n\nHere are some automated review suggestions for this pull request.\n\nHowever, consider the race in the retry path.\n\n**Reviewed commit:** `" + ($head[0:10]) + "`")
      }
    ]]' >"${fixtures}/reviews.pages.json"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --argjson author "$pr_author_id" \
    --arg head "$head_sha" \
    '[[
      {
        id:88,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:03Z",updated_at:"2026-07-31T08:00:03Z",
        commit_id:$head,original_commit_id:$head,pull_request_review_id:120,
        body:"P2: consider hardening the retry path"
      },
      {
        id:89,user:{id:$author,login:"pr-author"},
        created_at:"2026-07-31T08:00:30Z",updated_at:"2026-07-31T08:00:30Z",
        author_association:"OWNER",in_reply_to_id:88,
        body:"Declined: bounded by the attempt deadline."
      }
    ]]' >"${fixtures}/inline.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings

echo "==> a heading-first body with no leading blank still settles"
# Every other adjudication fixture runs the REAL shape through the shared
# helper: a leading blank line then "### 💡 Codex Review". This pins the other
# shape, so neither the leading-blank normalisation nor the loose heading match
# can be tightened into rejecting the plain heading Codex also emits.
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" \
    '[[
      {
        id:120,user:{id:$id,login:$login},
        submitted_at:"2026-07-31T08:00:04Z",
        commit_id:$head,
        body:("### Codex Review\n\nHere are some automated review suggestions for this pull request.\n\n**Reviewed commit:** `" + ($head[0:10]) + "`")
      }
    ]]' >"${fixtures}/reviews.pages.json"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --argjson author "$pr_author_id" \
    --arg head "$head_sha" \
    '[[
      {
        id:88,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:03Z",updated_at:"2026-07-31T08:00:03Z",
        commit_id:$head,original_commit_id:$head,pull_request_review_id:120,
        body:"P2: consider hardening the retry path"
      },
      {
        id:89,user:{id:$author,login:"pr-author"},
        created_at:"2026-07-31T08:00:30Z",updated_at:"2026-07-31T08:00:30Z",
        author_association:"OWNER",in_reply_to_id:88,
        body:"Declined: bounded by the attempt deadline."
      }
    ]]' >"${fixtures}/inline.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean

echo "==> an adjudicated finding naming an unfetched review is indeterminate"
# The inline comment attributes itself to review 120, but no such current-head
# bot review came back from the reviews endpoint. The two endpoints disagree,
# which is neither "the finding is open" nor "the finding is settled".
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --argjson author "$pr_author_id" \
    --arg head "$head_sha" \
    '[[
      {
        id:88,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:03Z",updated_at:"2026-07-31T08:00:03Z",
        commit_id:$head,original_commit_id:$head,pull_request_review_id:120,
        body:"P2: consider hardening the retry path"
      },
      {
        id:89,user:{id:$author,login:"pr-author"},
        created_at:"2026-07-31T08:00:30Z",updated_at:"2026-07-31T08:00:30Z",
        author_association:"OWNER",in_reply_to_id:88,
        body:"Declined: bounded by the attempt deadline."
      }
    ]]' >"${fixtures}/inline.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 2 indeterminate

echo "==> an inline finding attributed to no review settles nothing"
# Without a numeric `pull_request_review_id` the finding cannot be attributed,
# so it must not be counted toward any review's settlement.
new_cycle
codex_findings_review
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --argjson author "$pr_author_id" \
    --arg head "$head_sha" \
    '[[
      {
        id:88,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:03Z",updated_at:"2026-07-31T08:00:03Z",
        commit_id:$head,original_commit_id:$head,
        body:"P2: consider hardening the retry path"
      },
      {
        id:89,user:{id:$author,login:"pr-author"},
        created_at:"2026-07-31T08:00:30Z",updated_at:"2026-07-31T08:00:30Z",
        author_association:"OWNER",in_reply_to_id:88,
        body:"Declined: bounded by the attempt deadline."
      }
    ]]' >"${fixtures}/inline.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings

echo "==> a head that moved under the author fetch invalidates the snapshot"
# The author fetch lands after the evidence snapshot and after the head check
# that closes it, so its payload's own head.sha is the last chance to notice a
# push that arrived in between.
new_cycle
codex_findings_review
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --argjson author "$pr_author_id" \
    --arg head "$head_sha" \
    '[[
      {
        id:88,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:03Z",updated_at:"2026-07-31T08:00:03Z",
        commit_id:$head,original_commit_id:$head,pull_request_review_id:120,
        body:"P2: consider hardening the retry path"
      },
      {
        id:89,user:{id:$author,login:"pr-author"},
        created_at:"2026-07-31T08:00:30Z",updated_at:"2026-07-31T08:00:30Z",
        author_association:"OWNER",in_reply_to_id:88,
        body:"Declined: bounded by the attempt deadline."
      }
    ]]' >"${fixtures}/inline.pages.json"
# `head` still reports the state head, so only the PR payload disagrees.
jq -cn --argjson author "$pr_author_id" --arg moved "$(git rev-parse HEAD^)" \
    '{number:493,user:{id:$author,login:"pr-author"},head:{sha:$moved}}' \
    >"${fixtures}/pr.json"
run_check '2026-07-31T08:01:00Z'
assert_status 2 head-changed

echo "==> current-head review with findings remains non-clean"
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" \
    '[[
      {
        id:99,user:{id:$id,login:$login},
        submitted_at:"2026-07-31T08:00:04Z",
        commit_id:$head,body:"Automated review suggestions"
      }
    ]]' >"${fixtures}/reviews.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings

echo "==> a finding that quotes clean-result text remains a finding"
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" \
    '[[
      {
        id:100,user:{id:$id,login:$login},
        submitted_at:"2026-07-31T08:00:04Z",
        commit_id:$head,
        body:"P1: code can emit Codex Review: Didn\u0027t find any major issues."
      }
    ]]' >"${fixtures}/reviews.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings

echo "==> incomplete attempt retries once, then escalates"
new_cycle
# No reaction at all: the trigger was never even acknowledged, so the elapsed
# window is the only evidence and it means the reviewer is absent.
#
# This case used to seed a LIVE `eyes` reaction here and still expect `retry`,
# which is exactly the harmon-devkit#655 defect it was inadvertently pinning:
# `check` classified 👀 as pending (correct) while the window stayed a fixed
# 15 minutes from `requested_at` regardless, so a slow-but-live review became
# a retry, a redundant trigger, and — if the second attempt was also slow — an
# escalation for a reviewer that was never absent. The three cases below now
# pin the extended-window rule, and this one keeps its original subject:
# genuine absence.
printf '%s\n' '[[]]' >"${fixtures}/reactions.pages.json"
run_check '2026-07-31T08:16:00Z'
assert_status 12 retry
assert_no_attempt_machinery

echo "==> harmon-devkit#655: a live pending reaction past the base window extends it"
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    '[[
      {
        id:9301,user:{id:$id,login:$login},
        content:"eyes",created_at:"2026-07-31T08:00:01Z"
      }
    ]]' >"${fixtures}/reactions.pages.json"
run_check '2026-07-31T08:16:00Z'
assert_status 11 pending
grep -Fq 'pending reaction is still live' <<<"$check_out" ||
    fail "extended window did not name the pending reaction: $check_out"
assert_no_attempt_machinery

echo "==> harmon-devkit#655: past the 30-minute ceiling a live pending reaction still retries"
run_check '2026-07-31T08:30:01Z'
assert_status 12 retry

echo "==> harmon-devkit#655: a pending reaction that vanished without a result retries"
printf '%s\n' '[[]]' >"${fixtures}/reactions.pages.json"
run_check '2026-07-31T08:16:00Z'
assert_status 12 retry

echo "==> harmon-devkit#655: the extension never shortens a window longer than the ceiling"
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    '[[
      {
        id:9302,user:{id:$id,login:$login},
        content:"eyes",created_at:"2026-07-31T08:00:01Z"
      }
    ]]' >"${fixtures}/reactions.pages.json"
set +e
long_window_out="$("$watchdog_bin" -k 5 "$watchdog_sec" "$helper" check \
    --state "$state" --actor-id "$actor_id" --actor-login "$actor_login" \
    --timeout-min 45 --now '2026-07-31T08:40:00Z' 2>&1)"
long_window_rc=$?
set -e
check_watchdog "$long_window_rc" long_window "$long_window_out"
[ "$long_window_rc" -eq 11 ] ||
    fail "a 45-minute window must still be pending at 40 minutes: $long_window_out"
! grep -Fq 'pending reaction is still live' <<<"$long_window_out" ||
    fail "the ceiling must not extend a window that is already longer: $long_window_out"

echo "==> attempt 2 cannot be reserved before attempt 1 expires"
request_time="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
new_cycle
set +e
early_retry_out="$("$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 2 2>&1)"
early_retry_rc=$?
set -e
[ "$early_retry_rc" -eq 2 ] ||
    fail "early attempt-2 reservation should fail closed: $early_retry_out"

trigger_id=123
request_time='2026-07-31T08:00:00Z'
new_cycle
trigger_id=124
request_time='2026-07-31T08:16:01Z'
jq -cn \
    --argjson id "$trigger_id" \
    --arg created "$request_time" \
    '{
      id:$id,body:"@codex review",created_at:$created,
      issue_url:"https://api.github.com/repos/example/repo/issues/493"
    }' >"${fixtures}/trigger.json"
"$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 2 >/dev/null
jq --arg reserved '2026-07-31T08:15:00Z' '.reserved_at = $reserved' \
    "$state" >"${state}.next"
mv "${state}.next" "$state"
"$helper" attach --state "$state" --trigger-id "$trigger_id" >/dev/null
if ! jq -e '. as $state |
    ["acknowledgements", "cycle_requested_at"] as $keys |
    all($keys[]; . as $key | $state | has($key) | not)' "$state" >/dev/null; then
    fail "attempt state retained deleted attribution machinery: $(jq -c . "$state")"
fi
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" '
    {
      id:78,user:{id:$id,login:$login},
      submitted_at:"2026-07-31T08:16:10Z",commit_id:$head,
      body:"Codex Review: Didn\u0027t find any major issues."
    }' >"${fixtures}/review-78.json"
jq -c '[[.]]' "${fixtures}/review-78.json" >"${fixtures}/reviews.pages.json"
run_check '2026-07-31T08:17:00Z'
assert_status 11 pending
assert_no_attempt_machinery

echo "==> exact latest-trigger +1 terminates a re-trigger immediately"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" '
    [[{
      id:9124,user:{id:$id,login:$login},content:"+1",
      created_at:"2026-07-31T08:16:11Z"
    }]]' >"${fixtures}/reactions.pages.json"
run_check '2026-07-31T08:17:00Z'
assert_status 0 clean
assert_accepted reaction 9124

echo "==> newest clean result terminates only after the latest full window"
printf '%s\n' '[[]]' >"${fixtures}/reactions.pages.json"
run_check '2026-07-31T08:30:30Z'
assert_status 11 pending
printf '%s\n' '/reviews' >"${fixtures}/slow-endpoint"
run_check '2026-07-31T08:31:01Z'
rm -f "${fixtures}/slow-endpoint"
assert_status 0 clean
assert_accepted review 78
assert_no_attempt_machinery

echo "==> a newer current-head finding is surfaced during the re-trigger window"
codex_findings_review
jq '.[][] | .submitted_at = "2026-07-31T08:16:30Z"' \
    "${fixtures}/reviews.pages.json" | jq -s '[.]' >"${fixtures}/reviews.next.json"
mv "${fixtures}/reviews.next.json" "${fixtures}/reviews.pages.json"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" '
    [[{
        id:188,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:16:31Z",updated_at:"2026-07-31T08:16:31Z",
        commit_id:$head,original_commit_id:$head,pull_request_review_id:120,
        body:"P1: newer finding observed during the latest window"
      }]]' >"${fixtures}/inline.pages.json"
run_check '2026-07-31T08:17:00Z'
assert_status 10 findings

echo "==> attached head refuses uncontrolled duplicate reservation"
set +e
duplicate_out="$("$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 2 2>&1)"
duplicate_rc=$?
set -e
[ "$duplicate_rc" -eq 2 ] ||
    fail "duplicate reservation should fail closed: $duplicate_out"

echo "==> reserved head refuses an ambiguous resumed write"
new_cycle
jq '.phase = "reserved" | .trigger_comment_id = null | .requested_at = null' \
    "$state" >"${state}.next"
mv "${state}.next" "$state"
set +e
reserved_out="$("$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 2>&1)"
reserved_rc=$?
set -e
[ "$reserved_rc" -eq 2 ] ||
    fail "ambiguous reserved attempt should fail closed: $reserved_out"

echo "==> a head change cannot overwrite an unresolved reservation"
old_recorded_head="$(jq -r '.head' "$state")"
new_live_head="$(printf '%040d' 0)"
printf '%s\n' "$new_live_head" >"${fixtures}/head"
set +e
changed_reserve_out="$("$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$new_live_head" --attempt 1 2>&1)"
changed_reserve_rc=$?
set -e
[ "$changed_reserve_rc" -eq 2 ] ||
    fail "head-change reservation should fail closed: $changed_reserve_out"
[ "$(jq -r '.head' "$state")" = "$old_recorded_head" ] ||
    fail "head-change reservation overwrote unresolved state"

echo "==> retry preserves a pre-existing short timeout"
write_defaults
rm -f "$state" "${state%.json}.spend.json"
"$helper" reserve --state "$state" --repo example/repo --pr 493 --head "$head_sha" --attempt 1 >/dev/null
jq -e '.trigger_floor == null' "$state" >/dev/null || fail 'first reservation unexpectedly acquired a floor'
new_cycle
jq '.requested_at = "2026-01-01T00:00:00Z"' "$state" >"${state}.next"
mv "${state}.next" "$state"
jq '[[.]]' "${fixtures}/trigger.json" >"${fixtures}/comments.pages.json"
"$helper" reserve --state "$state" --repo example/repo --pr 493 --head "$head_sha" --attempt 2 >/dev/null || fail 'retry with trigger floor failed'
jq -e --argjson id "$trigger_id" '.trigger_floor == $id and .previous_trigger_comment_id == $id' "$state" >/dev/null || fail 'retry did not advance the trigger floor'
new_cycle
jq '[[.]]' "${fixtures}/trigger.json" >"${fixtures}/comments.pages.json"
printf '%s\n' "$new_live_head" >"${fixtures}/head"
"$helper" reserve --state "$state" --repo example/repo --pr 493 --head "$new_live_head" --attempt 1 >/dev/null || fail 'new-head reservation without settlement failed'
jq -e --argjson id "$trigger_id" '.trigger_floor == $id and .previous_head_trigger_comment_id == $id' "$state" >/dev/null || fail 'new head omitted its prior trigger floor'
new_cycle
jq '.timeout_min = 5 | .run_id = "legacy-short" | .requested_at = "2026-07-31T07:00:00Z"' "$state" >"${state}.next"
mv "${state}.next" "$state"
"$helper" reserve --state "$state" --repo example/repo --pr 493 --head "$head_sha" \
    --attempt 2 --run-id legacy-short --timeout-min 5 >/dev/null || fail 'retry rejected persisted short timeout'
[ "$(jq -r .timeout_min "$state")" = 5 ] || fail 'retry changed persisted timeout'
new_cycle
jq '.phase="reserved" | .trigger_comment_id=null | .requested_at=null' "$state" >"${state}.next"
mv "${state}.next" "$state"
printf '%s\n' "$new_live_head" >"${fixtures}/head"

echo "==> release refuses legacy reservations without a POST marker"
jq 'del(.post_intent)' "$state" >"${state}.next"
mv "${state}.next" "$state"
cp "$state" "${test_tmp}/legacy-before.json"
if "$helper" release --state "$state" --note 'legacy state' >"${test_tmp}/legacy-release.out" 2>&1; then
    fail 'legacy reservation was refunded without POST evidence'
fi
cmp "$state" "${test_tmp}/legacy-before.json" || fail 'legacy refusal changed state'
jq '.post_intent = false' "$state" >"${state}.next"
mv "${state}.next" "$state"

echo "==> release refuses a recorded POST intent even when the comment scan is empty"
jq '.post_intent = true' "$state" >"${state}.next"
mv "${state}.next" "$state"
cp "$state" "${test_tmp}/intent-before.json"
if "$helper" release --state "$state" --note 'uncertain POST' >"${test_tmp}/intent-release.out" 2>&1; then
    fail 'release refunded a reservation with a POST intent'
fi
cmp "$state" "${test_tmp}/intent-before.json" || fail 'intent refusal changed state'

echo "==> settlement refuses non-Codex finder reservations without changing state"
for non_codex_finder in requested-reviewer other-comment; do
    case "$non_codex_finder" in
    requested-reviewer) finder_json='{"slug":"other","trigger_mechanism":"requested-reviewer"}' ;;
    other-comment) finder_json='{"slug":"other","trigger_mechanism":"review-comment","trigger_body":"other trigger"}' ;;
    esac
    jq --argjson finder "$finder_json" '.finder = $finder' "${test_tmp}/intent-before.json" >"$state"
    cp "$state" "${test_tmp}/finder-settle-before.json"
    if "$helper" settle-reservation --state "$state" --note 'wrong finder' >"${test_tmp}/finder-settle.out" 2>&1; then
        fail "settlement accepted $non_codex_finder"
    fi
    grep -Fq 'only an untriggered Codex reservation can be settled' "${test_tmp}/finder-settle.out" ||
        fail "settlement gave wrong refusal for $non_codex_finder"
    cmp "$state" "${test_tmp}/finder-settle-before.json" || fail "settlement changed $non_codex_finder state"
    jq '.post_intent = false' "$state" >"${state}.next"
    mv "${state}.next" "$state"
    if "$helper" release --state "$state" --note 'wrong finder' >"${test_tmp}/finder-release.out" 2>&1; then
        fail "release accepted $non_codex_finder"
    fi
    grep -Fq 'only an untriggered Codex reservation can be released' "${test_tmp}/finder-release.out" ||
        fail "release gave wrong refusal for $non_codex_finder"
done
cp "${test_tmp}/intent-before.json" "$state"

echo "==> settlement independently refuses each missing guard"
for settle_case in no-intent wrong-phase trigger-id; do
    case "$settle_case" in
    no-intent) settle_edit='.post_intent = false' ;;
    wrong-phase) settle_edit='.phase = "attached"' ;;
    trigger-id) settle_edit='.trigger_comment_id = 123' ;;
    esac
    jq "$settle_edit" "${test_tmp}/intent-before.json" >"$state"
    cp "$state" "${test_tmp}/settle-guard-before.json"
    if "$helper" settle-reservation --state "$state" --note "$settle_case" >"${test_tmp}/settle-guard.out" 2>&1; then
        fail "settlement accepted $settle_case"
    fi
    cmp "$state" "${test_tmp}/settle-guard-before.json" || fail "settlement changed $settle_case"
done
cp "${test_tmp}/intent-before.json" "$state"

echo "==> uncertain POST settlement keeps spend and refuses the old head"
printf '%s\n' "$head_sha" >"${fixtures}/head"
if "$helper" settle-reservation --state "$state" --note 'uncertain POST' >"${test_tmp}/settle-reservation.out" 2>&1; then
    fail 'settled a reservation on the current head'
fi
cmp "$state" "${test_tmp}/intent-before.json" || fail 'same-head refusal changed state'
printf '%s\n' "$new_live_head" >"${fixtures}/head"
jq --argjson actor "$trusted_trigger_actor_id" --argjson other "$outsider_id" \
    '[[. | .user.id = $actor | .id = 123 | .created_at = "2099-01-01T00:00:00Z", (. | .user.id = $other | .id = 999)]]' \
    "${fixtures}/trigger.json" >"${fixtures}/comments.pages.json"
jq '.finder = {slug:"named-codex",trigger_mechanism:"review-comment",trigger_body:"@codex review"}' "$state" >"${state}.next"
mv "${state}.next" "$state"
: >"$log"
if [ -f "${fixtures}/post-attempts" ]; then
    cp "${fixtures}/post-attempts" "${test_tmp}/posts-before-settlement"
else
    : >"${test_tmp}/posts-before-settlement"
fi
"$helper" settle-reservation --state "$state" --note 'uncertain POST' >"${test_tmp}/settle-reservation.out" || fail 'moved-head settlement failed'
if [ -f "${fixtures}/post-attempts" ]; then
    cmp "${test_tmp}/posts-before-settlement" "${fixtures}/post-attempts" || fail 'settlement posted a trigger'
else
    [ ! -s "${test_tmp}/posts-before-settlement" ] || fail 'settlement removed trigger POST evidence'
fi
if grep -Eq -- '(^| )(-X|--method) POST( |$)' "$log"; then
    fail 'settlement posted a trigger'
fi
jq -e --slurpfile before "${test_tmp}/intent-before.json" '
    .phase == "spent" and .charged_cycles == $before[0].charged_cycles and
    .exempt_cycles == $before[0].exempt_cycles and
    .trigger_floor == 999 and
    .spent_reservations[-1].head == $before[0].head and
    .spent_reservations[-1].attempt == $before[0].attempt
' "$state" >/dev/null || fail 'settlement refunded or lost the reservation'
cp "$state" "${test_tmp}/spent-with-floor.json"
spent_check_rc=0
"$helper" check --state "$state" >"${test_tmp}/spent-check.out" 2>&1 || spent_check_rc=$?
[ "$spent_check_rc" -eq 2 ] && grep -Fq 'head was spent by a settled reservation' "${test_tmp}/spent-check.out" || fail 'spent check gave wrong status or message'
jq '.trigger_floor = 1001' "${test_tmp}/intent-before.json" >"$state"
"$helper" settle-reservation --state "$state" --note 'preserve carried floor' >/dev/null || fail 'settlement with carried floor failed'
jq -e '.trigger_floor == 1001' "$state" >/dev/null || fail 'settlement lowered its carried floor'
cp "${test_tmp}/spent-with-floor.json" "$state"
jq 'del(.trigger_floor)' "$state" >"${state}.next"
mv "${state}.next" "$state"
cp "$state" "${test_tmp}/spent-no-floor.json"
if "$helper" reserve --state "$state" --repo example/repo --pr 493 --head "$new_live_head" --attempt 1 >"${test_tmp}/spent-no-floor.out" 2>&1; then
    fail 'replacement accepted a spent reservation without a floor'
fi
grep -Fq 'settled reservation has no valid trigger floor' "${test_tmp}/spent-no-floor.out" || fail 'spent floor refusal gave wrong reason'
cmp "$state" "${test_tmp}/spent-no-floor.json" || fail 'spent floor refusal changed state'
cp "${test_tmp}/spent-with-floor.json" "$state"
cp "$state" "${test_tmp}/reserve-floor-before.json"
printf '%s\n' 'issues/493/comments' >"${fixtures}/fail-endpoint"
floor_read_rc=0
"$helper" reserve --state "$state" --repo example/repo --pr 493 --head "$new_live_head" --attempt 1 >"${test_tmp}/reserve-floor-failure.out" 2>&1 || floor_read_rc=$?
rm -f "${fixtures}/fail-endpoint"
[ "$floor_read_rc" -eq 2 ] || fail "reserve comments read returned $floor_read_rc"
grep -Fq 'cannot read existing triggers' "${test_tmp}/reserve-floor-failure.out" || fail 'reserve comments refusal lacks diagnostic'
cmp "$state" "${test_tmp}/reserve-floor-before.json" || fail 'reserve comments failure changed state'
printf '%s\n' '[[]]' >"${fixtures}/comments.pages.json"
"$helper" reserve --state "$state" --repo example/repo --pr 493 --head "$new_live_head" --attempt 1 >/dev/null || fail 'replacement after settlement failed'
jq -e '.trigger_floor == 999' "$state" >/dev/null || fail 'replacement lost trigger floor'
printf '%s\n' '[[]]' >"${fixtures}/comments.pages.json"
echo "==> a later head excludes the replacement's attached trigger"
broker_state="$(git rev-parse --git-path integrate-codex/example/repo/493.json)"
mkdir -p "$(dirname "$broker_state")"
jq '.phase = "attached" | .trigger_comment_id = 200 | .trigger_floor = 123 |
    .requested_at = "2026-01-01T00:00:00Z"' "$state" >"$broker_state"
later_head="$(printf '%040d' 7)"
printf '%s\n' "$later_head" >"${fixtures}/head"
jq --argjson actor "$trusted_trigger_actor_id" '[[. | .user.id = $actor | .id = 301 | .created_at = "2026-01-01T00:00:00Z"]]' "${fixtures}/trigger.json" >"${fixtures}/comments.pages.json"
printf '%s\n' "$outsider_id" >"${fixtures}/checker-actor-id"
"$helper" reserve --state "$broker_state" --repo example/repo --pr 493 --head "$later_head" --attempt 1 >/dev/null || fail 'later-head reservation failed'
rm -f "${fixtures}/checker-actor-id"
: >"${fixtures}/post-attempts"
if "$fixture_asset_dir/gh-write-broker.sh" trigger --repo example/repo --pr 493 >"${test_tmp}/later-floor.out" 2>&1; then
    fail 'later head adopted the earlier trigger'
fi
[ -s "${fixtures}/post-attempts" ] || fail 'later head did not attempt a fresh trigger'
jq -e '.trigger_floor == 301 and .previous_head_trigger_comment_id == 200' "$broker_state" >/dev/null || fail 'later head retained a stale floor'
jq '.id = 302 | .created_at = "2026-01-01T00:00:01Z"' "${fixtures}/trigger.json" >"${fixtures}/trigger.next"
mv "${fixtures}/trigger.next" "${fixtures}/trigger.json"
jq --argjson actor "$trusted_trigger_actor_id" '[[. | .user.id = $actor | .id = 301, (. | .id = 302)]]' "${fixtures}/trigger.json" >"${fixtures}/comments.pages.json"
printf '%s\n' "$later_head" >"${fixtures}/resolved-head"
"$fixture_asset_dir/gh-write-broker.sh" trigger --repo example/repo --pr 493 >"${test_tmp}/later-adopt.out" 2>&1 || fail "later trigger was not adopted: $(cat "${test_tmp}/later-adopt.out")"
jq -e '.phase == "attached" and .trigger_comment_id == 302' "$broker_state" >/dev/null || fail 'replacement did not attach the post-reserve trigger'
printf '%s\n' "$head_sha" >"${fixtures}/resolved-head"
rm -f "$broker_state" "${broker_state%.json}.spend.json"
printf '%s\n' '[[]]' >"${fixtures}/comments.pages.json"
jq '.phase = "attached"' "$state" >"${state}.next"
mv "${state}.next" "$state"
printf '%s\n' "$head_sha" >"${fixtures}/head"
if "$helper" reserve --state "$state" --repo example/repo --pr 493 --head "$head_sha" --attempt 1 >"${test_tmp}/settle-reservation.out" 2>&1; then
    fail 'settled head was reserved again'
fi
cp "${test_tmp}/intent-before.json" "$state"
printf '%s\n' "$new_live_head" >"${fixtures}/head"
jq '.post_intent = false' "$state" >"${state}.next"
mv "${state}.next" "$state"

echo "==> sidecar preparation failure leaves the reservation unchanged"
jq '.run_id = "bad-sidecar" | .post_intent = false' "$state" >"${state}.next"
mv "${state}.next" "$state"
printf '%s\n' 'invalid json' >"${state%.json}.spend.json"
cp "$state" "${test_tmp}/sidecar-before.json"
if "$helper" release --state "$state" --note 'bad sidecar' >"${test_tmp}/sidecar-release.out" 2>&1; then
    fail 'release accepted an invalid sidecar'
fi
cmp "$state" "${test_tmp}/sidecar-before.json" || fail 'sidecar failure changed reservation state'
rm -f "${state%.json}.spend.json"

echo "==> a sidecar temp-file write failure leaves reservation bytes unchanged"
jq '.run_id = "sidecar-write" | .post_intent = false' "$state" >"${state}.next"
mv "${state}.next" "$state"
printf '%s\n' '{"sidecar-write":{"charged":1,"exempt":0}}' >"${state%.json}.spend.json"
mkdir "${state%.json}.spend.json.next"
cp "$state" "${test_tmp}/sidecar-write-before.json"
if "$helper" release --state "$state" --note 'sidecar write failure' >"${test_tmp}/sidecar-write.out" 2>&1; then
    fail 'release accepted a sidecar temp-file write failure'
fi
cmp "$state" "${test_tmp}/sidecar-write-before.json" || fail 'sidecar temp-file failure changed reservation state'
rmdir "${state%.json}.spend.json.next"
rm -f "${state%.json}.spend.json"

echo "==> release refunds only its untriggered charge and preserves history"
jq '.charged_cycles = 2 | .exempt_cycles = 1 | .run_id = "recovery"' \
    "$state" >"${state}.next"
mv "${state}.next" "$state"
printf '%s\n' '{"recovery":{"charged":2,"exempt":1}}' >"${state%.json}.spend.json"
cp "${state%.json}.spend.json" "${test_tmp}/spend-before.json"
"$helper" release --state "$state" --note 'head moved before trigger' >/dev/null
jq -e --arg old "$old_recorded_head" '
    .phase == "released" and .charged_cycles == 1 and .exempt_cycles == 1 and
    .superseded_reservations[-1].head == $old and
    .superseded_reservations[-1].reserved_at == .reserved_at and
    .superseded_reservations[-1].reason == "head moved before trigger"
' "$state" >/dev/null || fail 'release lost state or accounting'
jq -e '.recovery == {charged:1,exempt:1}' "${state%.json}.spend.json" >/dev/null || fail 'release did not restore durable spend'
"$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$new_live_head" --attempt 1 --timeout-min 15 --run-id recovery \
    --integration-cap 6 --integration-exempt-cap 6 >/dev/null
jq -e '.charged_cycles == 2 and .exempt_cycles == 1 and
    (.superseded_reservations | length) == 1' "$state" >/dev/null || fail 'reserve lost release history/counters'
jq -e '.recovery == {charged:2,exempt:1}' "${state%.json}.spend.json" >/dev/null || fail 'new reserve lost spend'

echo "==> release refunds exempt attempt 1 but never the triggered first attempt of a retry"
for release_attempt in 1 2; do
    new_cycle
    jq --argjson attempt "$release_attempt" '.phase="reserved" | .trigger_comment_id=null | .requested_at=null |
      .attempt=$attempt | .charge="exempt" | .charged_cycles=1 | .exempt_cycles=1 | .run_id="refund"' \
        "$state" >"${state}.next"
    mv "${state}.next" "$state"
    printf '%s\n' '{"refund":{"charged":1,"exempt":1},"other":{"charged":7,"exempt":0}}' >"${state%.json}.spend.json"
    "$helper" release --state "$state" --note 'unused reservation' >/dev/null
    expected_exempt=0
    [ "$release_attempt" = 1 ] || expected_exempt=1
    jq -e --argjson e "$expected_exempt" '.charged_cycles == 1 and .exempt_cycles == $e' "$state" >/dev/null || fail 'wrong exempt refund'
    jq -e --argjson e "$expected_exempt" '.refund == {charged:1,exempt:$e} and .other.charged == 7' "${state%.json}.spend.json" >/dev/null || fail 'wrong durable refund'
done

echo "==> release refuses a zero refund counter without changing state or spend"
for refund_charge in charged exempt; do
    new_cycle
    jq --arg charge "$refund_charge" '.phase="reserved" | .trigger_comment_id=null |
      .requested_at=null | .attempt=1 | .charge=$charge | .charged_cycles=0 |
      .exempt_cycles=0 | .run_id="refund"' "$state" >"${state}.next"
    mv "${state}.next" "$state"
    printf '%s\n' '{"refund":{"charged":0,"exempt":0}}' >"${state%.json}.spend.json"
    cp "$state" "${test_tmp}/zero-refund-state.json"
    cp "${state%.json}.spend.json" "${test_tmp}/zero-refund-spend.json"
    if "$helper" release --state "$state" --note 'zero refund counter' >"${test_tmp}/zero-refund.out" 2>&1; then
        fail 'release refunded a zero counter'
    fi
    grep -Fq 'reservation charge cannot be restored' "${test_tmp}/zero-refund.out" || fail 'zero refund missed jq refusal'
    cmp "$state" "${test_tmp}/zero-refund-state.json" || fail 'zero refund changed state'
    cmp "${state%.json}.spend.json" "${test_tmp}/zero-refund-spend.json" || fail 'zero refund changed spend'
done

echo "==> run-id-only reserve requires a timeout before creating or replacing state"
for owner_existing in absent present; do
    if [ "$owner_existing" = absent ]; then
        rm -f "$state" "${state%.json}.spend.json"
    else
        new_cycle
        cp "$state" "${test_tmp}/owner-before.json"
        printf '%s\n' '{"run-a":{"charged":3,"exempt":1}}' >"${state%.json}.spend.json"
        cp "${state%.json}.spend.json" "${test_tmp}/owner-spend-before.json"
    fi
    if "$helper" reserve --state "$state" --repo example/repo --pr 493 --head "$head_sha" \
        --attempt 1 --run-id run-a >"${test_tmp}/owner-window.out" 2>&1; then
        fail 'run-id-only reserve admitted missing timeout'
    fi
    grep -Fq 'requires explicit --timeout-min' "${test_tmp}/owner-window.out" || fail 'run-id refusal has no remedy'
    if [ "$owner_existing" = absent ]; then
        [ ! -e "$state" ] && [ ! -e "${state%.json}.spend.json" ] || fail 'run-id refusal created accounting'
    else
        cmp "$state" "${test_tmp}/owner-before.json" || fail 'run-id refusal changed state'
        cmp "${state%.json}.spend.json" "${test_tmp}/owner-spend-before.json" || fail 'run-id refusal changed spend'
    fi
done

echo "==> owner reserve refuses an omitted timeout before any mutation"
write_defaults
rm -f "$state" "${state%.json}.spend.json"
if "$helper" reserve --state "$state" --repo example/repo --pr 493 --head "$head_sha" \
    --attempt 1 --run-id run-a --record "${test_tmp}/unused-record" >"${test_tmp}/owner-window.out" 2>&1; then
    fail 'owner reserve admitted missing explicit timeout'
fi
grep -Fq 'requires explicit --timeout-min' "${test_tmp}/owner-window.out" || fail 'owner timeout refusal has no remedy'
[ ! -e "$state" ] && [ ! -e "${state%.json}.spend.json" ] || fail 'missing owner timeout mutated accounting'
if "$helper" reserve --state "$state" --repo example/repo --pr 493 --head "$head_sha" \
    --attempt 1 --run-id run-a --record "${test_tmp}/unused-record" --timeout-min 5 >"${test_tmp}/owner-window.out" 2>&1; then
    fail 'owner reserve admitted a window its capture cannot accept'
fi
grep -Fq 'at least 10' "${test_tmp}/owner-window.out" || fail 'short owner window refusal has no remedy'
[ ! -e "$state" ] || fail 'short owner timeout wrote a reservation'

echo "==> release waits ten minutes and scans backward for skewed trigger clocks"
new_cycle
jq '.phase = "reserved" | .trigger_comment_id = null | .requested_at = null |
    .reserved_at = "2026-07-31T08:00:00Z"' "$state" >"${state}.next"
mv "${state}.next" "$state"
cp "$state" "${test_tmp}/release-before.json"
if "$helper" release --state "$state" --note 'too young' --now '2026-07-31T08:09:59Z' \
    >"${test_tmp}/release.out" 2>&1; then
    fail 'young reservation released'
fi
grep -qF 'wait 10 minutes' "${test_tmp}/release.out" || fail 'young refusal does not name wait'
cmp "$state" "${test_tmp}/release-before.json" || fail 'young refusal mutated state'
jq '[[. | .created_at = "2026-07-31T07:59:55Z"]]' "${fixtures}/trigger.json" \
    >"${fixtures}/comments.pages.json"
if "$helper" release --state "$state" --note 'skewed trigger' --now '2026-07-31T08:10:00Z' \
    >"${test_tmp}/release.out" 2>&1; then
    fail 'release ignored a trigger five seconds before reservation'
fi
grep -qF 'matching trigger exists' "${test_tmp}/release.out" || fail 'skew refusal missed trigger'
cmp "$state" "${test_tmp}/release-before.json" || fail 'skew refusal mutated state'
printf '%s\n' '[[]]' >"${fixtures}/comments.pages.json"
"$helper" release --state "$state" --note 'old and trigger-free' --now '2026-07-31T08:10:00Z' >/dev/null
[ "$(jq -r .phase "$state")" = released ] || fail 'old trigger-free reservation did not release'

echo "==> post-window release tolerates slow reads and deleted comment authors"
new_cycle
jq '.phase = "reserved" | .trigger_comment_id = null | .requested_at = null' \
    "$state" >"${state}.next"
mv "${state}.next" "$state"
jq '[[. | .user = null]]' "${fixtures}/trigger.json" >"${fixtures}/comments.pages.json"
if "$helper" release --state "$state" --note 'deleted trigger author' --now '2026-07-31T09:00:00Z' \
    >"${test_tmp}/release.out" 2>&1; then
    fail 'deleted-author trigger did not block release'
fi
grep -qF 'matching trigger exists' "${test_tmp}/release.out" || fail 'deleted author rejected as malformed'
jq '.[0][0].body = "ordinary comment"' "${fixtures}/comments.pages.json" >"${fixtures}/comments.next"
mv "${fixtures}/comments.next" "${fixtures}/comments.pages.json"
printf '%s\n' 'issues/493/comments' >"${fixtures}/slow-endpoint"
printf '%s\n' 2 >"${fixtures}/slow-sec"
: >"$timeout_args_log"
TIMEOUT_ARGS_LOG="$timeout_args_log" "$helper" release --state "$state" \
    --note 'slow post-window recovery' --now '2026-07-31T09:00:00Z' >/dev/null
[ "$(jq -r .phase "$state")" = released ] || fail 'slow release failed'
# The shared freshness probe has its own bounded `bash -c` timeout, whose
# multi-line script body is logged as multiple records. Only inspect `gh`
# invocations here: every API read must retain its independent 60s budget.
awk '
    $4 == "gh" {
        gh_calls++
        if ($3 != 60) {
            printf "unexpected GitHub timeout: %s\n", $0 > "/dev/stderr"
            bad = 1
        }
    }
    END {
        if (gh_calls == 0 || bad) exit 1
    }
' "$timeout_args_log" || fail 'release budget is not independent'

echo "==> release never removes an attached trigger, including corrupt reserved phase"
new_cycle
for release_phase in attached reserved; do
    jq --arg phase "$release_phase" '.phase = $phase' "$state" >"${state}.next"
    mv "${state}.next" "$state"
    cp "$state" "${test_tmp}/release-before.json"
    if "$helper" release --state "$state" --note 'must refuse' >"${test_tmp}/release.out" 2>&1; then
        fail 'release accepted a recorded trigger'
    fi
    cmp "$state" "${test_tmp}/release-before.json" || fail 'refused release mutated state'
done

echo "==> release refuses live unrecorded triggers from any actor and indeterminate reads"
jq '.trigger_comment_id = null | .requested_at = null' "$state" >"${state}.next"
mv "${state}.next" "$state"
for release_case in own-trigger other-trigger unreadable malformed invalid-page; do
    printf '%s\n' '[[]]' >"${fixtures}/comments.pages.json"
    rm -f "${fixtures}/fail-endpoint"
    case "$release_case" in
    own-trigger | other-trigger)
        release_actor=$trusted_trigger_actor_id
        [ "$release_case" != other-trigger ] || release_actor=$outsider_id
        jq --argjson actor "$release_actor" '[[. | .user.id = $actor]]' \
            "${fixtures}/trigger.json" >"${fixtures}/comments.pages.json"
        ;;
    unreadable) printf '%s\n' 'issues/493/comments' >"${fixtures}/fail-endpoint" ;;
    malformed) printf '%s\n' 'not json' >"${fixtures}/comments.pages.json" ;;
    invalid-page) printf '%s\n' '[{}]' >"${fixtures}/comments.pages.json" ;;
    esac
    cp "$state" "${test_tmp}/release-before.json"
    if "$helper" release --state "$state" --note "$release_case" >"${test_tmp}/release.out" 2>&1; then
        fail "release accepted $release_case"
    fi
    cmp "$state" "${test_tmp}/release-before.json" || fail "release mutated state for $release_case"
done

echo "==> a late broker attach cannot bind a trigger to a replacement reservation"
trigger_id=123
write_defaults
broker_state="$(git rev-parse --git-path integrate-codex/example/repo/493.json)"
rm -f "$broker_state" "${broker_state%.json}.spend.json"
"$helper" reserve --state "$broker_state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 >/dev/null
printf '%s\n' "$broker_state" >"${fixtures}/race-state"
printf '%s\n' "$helper" >"${fixtures}/race-helper"
printf '%s\n' "$new_live_head" >"${fixtures}/race-head"
: >"${fixtures}/race-post"
real_rmdir="$(command -v rmdir)"
cat >"${bin_dir}/rmdir" <<'RACE_SHIM'
#!/usr/bin/env bash
set -euo pipefail
"$RACE_REAL_RMDIR" "$@"
if [ -f "$GH_FIXTURES/race-state" ] && [ "${1:-}" = "$(cat "$GH_FIXTURES/race-state").lock" ]; then
    state=$(cat "$GH_FIXTURES/race-state")
    helper=$(cat "$GH_FIXTURES/race-helper")
    head=$(cat "$GH_FIXTURES/race-head")
    rm "$GH_FIXTURES/race-state"
    printf '%s\n' "$head" >"$GH_FIXTURES/head"
    printf '%s\n' "$head" >"$GH_FIXTURES/resolved-head"
    "$helper" settle-reservation --state "$state" --note 'race fixture' >/dev/null
    "$helper" reserve --state "$state" --repo example/repo --pr 493 --head "$head" --attempt 1 >/dev/null
fi
RACE_SHIM
chmod +x "${bin_dir}/rmdir"
broker_race_rc=0
RACE_REAL_RMDIR="$real_rmdir" "$fixture_asset_dir/gh-write-broker.sh" \
    trigger --repo example/repo --pr 493 >"${test_tmp}/broker-race.out" 2>&1 || broker_race_rc=$?
rm -f "${bin_dir}/rmdir" "${fixtures}/race-post"
[ "$broker_race_rc" -eq 3 ] || fail "late attach was not refused: rc=$broker_race_rc $(cat "${test_tmp}/broker-race.out")"
grep -q 'reservation changed' "${test_tmp}/broker-race.out" || fail "late attach failed for another reason: $(cat "${test_tmp}/broker-race.out")"
jq -e --arg head "$new_live_head" '.head == $head and .phase == "reserved" and .trigger_comment_id == null' "$broker_state" >/dev/null ||
    fail 'late attach changed the replacement reservation'
legacy_reservation_id=$(jq -r '.reservation_id' "$broker_state")
jq 'del(.reservation_id)' "$broker_state" >"${broker_state}.next"
mv "${broker_state}.next" "$broker_state"
cp "$broker_state" "${test_tmp}/legacy-attach-before.json"
if "$helper" attach --state "$broker_state" --trigger-id 123 --reservation-id "$legacy_reservation_id" >"${test_tmp}/legacy-attach.out" 2>&1; then
    fail 'identity-bound attach accepted a legacy reservation'
fi
grep -q 'reservation changed' "${test_tmp}/legacy-attach.out" || fail 'legacy identity refusal gave the wrong reason'
cmp "$broker_state" "${test_tmp}/legacy-attach-before.json" || fail 'legacy identity refusal changed state'
"$helper" attach --state "$broker_state" --trigger-id 123 >/dev/null || fail 'manual legacy attachment failed'
rm -f "$broker_state" "${broker_state%.json}.spend.json"

echo "==> a failed broker POST refuses to refund the uncertain reservation"
write_defaults
broker_state="$(git rev-parse --git-path integrate-codex/example/repo/493.json)"
"$helper" reserve --state "$broker_state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 --timeout-min 15 --run-id failed-post >/dev/null
if "${repo_root}/ai/skills/universal/integrate/assets/gh-write-broker.sh" trigger \
    --repo example/repo --pr 493 --common-state >"${test_tmp}/broker.out" 2>&1; then
    fail 'broker unexpectedly succeeded with failed POST'
fi
[ -s "${fixtures}/post-attempts" ] || fail "broker never attempted POST: $(cat "${test_tmp}/broker.out")"
[ ! -d "${broker_state}.lock" ] || fail 'failed POST leaked the broker lock'
broker_release_now=$(jq -r '.reserved_at | fromdateiso8601 + 600 | todateiso8601' "$broker_state")
if "$helper" release --state "$broker_state" --note 'uncertain POST' --now "$broker_release_now" >/dev/null 2>&1; then
    fail 'uncertain broker POST was refunded'
fi
jq -e '.post_intent == true and .phase == "reserved"' "$broker_state" >/dev/null || fail 'POST intent not retained'
portable_mode() {
    stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"
}
broker_mode=$(portable_mode "$broker_state")
[ "$broker_mode" = 600 ] || fail 'broker state permissions are not 0600'
bsd_mode=$(
    stat() {
        [ "$1" = -f ] && [ "$2" = %Lp ] && [ "$3" = "$broker_state" ] || return 1
        printf '%s\n' 600
    }
    portable_mode "$broker_state"
)
[ "$bsd_mode" = 600 ] || fail 'portable mode read did not use the BSD fallback'
(
    . "$fixture_asset_dir/gh-write-broker.sh"
    mktemp() {
        local path
        path=$(command mktemp "$@") || return 1
        chmod 666 "$path"
        printf '%s\n' "$path"
    }
    write_state "${test_tmp}/mode-state.json" '{}'
)
written_mode=$(portable_mode "${test_tmp}/mode-state.json")
[ "$written_mode" = 600 ] || fail 'state writer did not restrict a loose temporary file'
! grep -En '^[[:space:]]*write_state[[:space:]]+[^|]*$' "$helper" || fail 'checker has an unguarded state write'
if [ "$(id -u)" -ne 0 ]; then
    echo "==> checker commands report state-write failures from a read-only directory"
    readonly_state_dir="${test_tmp}/readonly-state"
    mkdir "$readonly_state_dir"
    readonly_state="${readonly_state_dir}/state.json"
    for write_case in settle-reservation reserve release; do
        new_cycle
        case "$write_case" in
        settle-reservation)
            jq '.phase="reserved" | .trigger_comment_id=null | .requested_at=null | .post_intent=true' "$state" >"$readonly_state"
            printf '%s\n' "$new_live_head" >"${fixtures}/head"
            write_args=(settle-reservation --state "$readonly_state" --note 'write test')
            ;;
        reserve)
            cp "$state" "$readonly_state"
            printf '%s\n' "$new_live_head" >"${fixtures}/head"
            write_args=(reserve --state "$readonly_state" --repo example/repo --pr 493 --head "$new_live_head" --attempt 1)
            ;;
        release)
            jq '.phase="reserved" | .trigger_comment_id=null | .requested_at=null | .post_intent=false | .reserved_at="2026-01-01T00:00:00Z"' "$state" >"$readonly_state"
            write_args=(release --state "$readonly_state" --note 'write test' --now '2030-01-01T00:00:00Z')
            ;;
        esac
        cp "$readonly_state" "${test_tmp}/readonly-before.json"
        rm -f "${fixtures}/readonly-write-hit"
        checker_write_rc=0
        TEST_RO_DIR="$readonly_state_dir" "$helper" "${write_args[@]}" >"${test_tmp}/checker-write.out" 2>&1 || checker_write_rc=$?
        chmod 700 "$readonly_state_dir"
        rm -rf "${readonly_state}.lock"
        [ -f "${fixtures}/readonly-write-hit" ] || fail "$write_case did not reach the locked comments read"
        [ "$checker_write_rc" -eq 2 ] || fail "$write_case write failure returned $checker_write_rc instead of 2"
        grep -Fq 'cannot write' "${test_tmp}/checker-write.out" && grep -Fq "$readonly_state" "${test_tmp}/checker-write.out" ||
            fail "$write_case write failure omitted the state path"
        cmp "$readonly_state" "${test_tmp}/readonly-before.json" || fail "$write_case write failure changed state"
    done
else
    echo "==> skip read-only state-write tests as root"
fi
if (
    . "$fixture_asset_dir/gh-write-broker.sh"
    mv() { return 1; } # shell-robustness: ok — inject a rename failure
    write_state "${test_tmp}/failed-write.json" '{}'
); then
    fail 'state writer accepted a failed rename'
fi
if compgen -G "${test_tmp}/failed-write.json.tmp.*" >/dev/null; then
    fail 'state writer leaked a temporary file after failed rename'
fi

echo "==> a resumed legacy reservation is refused without rewriting authority"
jq 'del(.reservation_id)' "$broker_state" >"${broker_state}.next"
mv "${broker_state}.next" "$broker_state"
cp "$broker_state" "${test_tmp}/legacy-broker-before.json"
if "$fixture_asset_dir/gh-write-broker.sh" trigger --repo example/repo --pr 493 >"${test_tmp}/legacy-broker.out" 2>&1; then
    fail 'broker resumed a legacy reservation without an identity'
fi
grep -Fq 'legacy reservation has no identity' "${test_tmp}/legacy-broker.out" || fail 'legacy refusal lacks a clear message'
cmp "$broker_state" "${test_tmp}/legacy-broker-before.json" || fail 'legacy refusal changed authority'
jq --arg id 0123456789abcdef0123456789abcdef '.reservation_id = $id' "$broker_state" >"${broker_state}.next"
mv "${broker_state}.next" "$broker_state"

echo "==> replacement ignores an old trigger despite a later server timestamp"
jq '.trigger_floor = 123 | .reserved_at = "2026-07-31T08:00:00Z"' "$broker_state" >"${broker_state}.next"
mv "${broker_state}.next" "$broker_state"
jq --argjson actor "$trusted_trigger_actor_id" '[[. | .user.id = $actor | .id = 123 | .created_at = "2099-01-01T00:00:00Z"]]' \
    "${fixtures}/trigger.json" >"${fixtures}/comments.pages.json"
: >"${fixtures}/post-attempts"
if "$fixture_asset_dir/gh-write-broker.sh" trigger --repo example/repo --pr 493 >"${test_tmp}/floor-broker.out" 2>&1; then
    fail 'failed POST unexpectedly succeeded'
fi
[ -s "${fixtures}/post-attempts" ] || fail 'broker adopted the old trigger instead of posting'
jq -e '.phase == "reserved" and .trigger_comment_id == null' "$broker_state" >/dev/null || fail 'old trigger was attached'
printf '%s\n' '[[]]' >"${fixtures}/comments.pages.json"

echo "==> timed-out broker POST releases its lock and reports no trigger id"
: >"${fixtures}/hang-post"
: >"$timeout_args_log"
broker_timeout_rc=0
TIMEOUT_ARGS_LOG="$timeout_args_log" "${repo_root}/ai/skills/universal/integrate/assets/gh-write-broker.sh" \
    trigger --repo example/repo --pr 493 >"${test_tmp}/broker-timeout.out" 2>&1 || broker_timeout_rc=$?
rm -f "${fixtures}/hang-post"
[ "$broker_timeout_rc" -eq 124 ] || fail "broker did not time out: $broker_timeout_rc"
[ ! -d "${broker_state}.lock" ] || fail 'timed-out POST leaked lock'
[ ! -s "${test_tmp}/broker-timeout.out" ] || fail 'timed-out POST reported a trigger id'
jq -e '.phase == "reserved" and .trigger_comment_id == null' "$broker_state" >/dev/null || fail 'timeout changed reservation'
awk '$3 != 60 {exit 1} END {if (NR < 4) exit 1}' "$timeout_args_log" || fail 'broker network calls lack normal timeouts'

echo "==> release and same-head reserve preserve deleted-first-trigger anchors"
trigger_id=123
request_time='2026-07-31T08:00:00Z'
new_cycle
"$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 2 >/dev/null
release_now=$(jq -r '.reserved_at | fromdateiso8601 + 600 | todateiso8601' "$state")
"$helper" release --state "$state" --note 'second trigger never posted' --now "$release_now" >/dev/null
"$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 >/dev/null
jq -e '.first_trigger_comment_id == 123 and .previous_trigger_comment_id == 123' "$state" >/dev/null ||
    fail 'same-head release/re-reserve lost trigger anchors'
# The first trigger is absent from the live comments; only the local anchor
# can keep the earlier unbound badge visible after attaching trigger 200.
jq '.id = 200 | .created_at = "2026-07-31T08:20:00Z"' "${fixtures}/trigger.json" >"${fixtures}/trigger.next"
mv "${fixtures}/trigger.next" "${fixtures}/trigger.json"
jq -cn --argjson actor "$actor_id" --arg login "$actor_login" --arg prefix "${head_sha:0:10}" '
    [[{id:150,user:{id:$actor,login:$login},created_at:"2026-07-31T08:10:00Z",
       updated_at:"2026-07-31T08:10:00Z",body:"**P0** answered the deleted first trigger."},
      {id:8400,user:{id:$actor,login:$login},created_at:"2026-07-31T08:21:00Z",
       body:("Codex Review: Didn\u0027t find any major issues.\n\n**Reviewed commit:** `" + $prefix + "`")}]]
' >"${fixtures}/comments.pages.json"
"$helper" attach --state "$state" --trigger-id 200 >/dev/null
run_check '2026-07-31T08:40:00Z'
assert_status 10 findings
assert_accepted comment 150

# A moved head has no entitlement to the previous head's trigger anchors.
jq '.phase = "reserved" | .trigger_comment_id = null' "$state" >"${state}.next"
mv "${state}.next" "$state"
printf '%s\n' '[[]]' >"${fixtures}/comments.pages.json"
release_now=$(jq -r '.reserved_at | fromdateiso8601 + 600 | todateiso8601' "$state")
"$helper" release --state "$state" --note 'head moved' --now "$release_now" >/dev/null
printf '%s\n' "$new_live_head" >"${fixtures}/head"
"$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$new_live_head" --attempt 1 >/dev/null
jq -e '.first_trigger_comment_id == null and .previous_trigger_comment_id == null' "$state" >/dev/null ||
    fail 'moved-head reserve inherited stale anchors'

echo "==> finder trigger holds the checker lock through its POST"
write_defaults
echo "==> named finder replacement needs neither actor nor comment reads"
base64 <"${repo_root}/agent-registry.json" >"${fixtures}/registry.b64"
named_floor_state="${test_tmp}/named-floor.json"
"$helper" reserve --state "$named_floor_state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 --finder codex-cloud >/dev/null
jq '.phase = "attached" | .trigger_comment_id = 123 | .requested_at = "2026-01-01T00:00:00Z"' "$named_floor_state" >"${test_tmp}/named-floor-before.json"
printf '%s\n' "$new_live_head" >"${fixtures}/head"
for unavailable in user 'repos/example/repo/issues/493/comments?per_page=100'; do
    cp "${test_tmp}/named-floor-before.json" "$named_floor_state"
    printf '%s\n' "$unavailable" >"${fixtures}/fail-endpoint-exact"
    "$helper" reserve --state "$named_floor_state" --repo example/repo --pr 493 \
        --head "$new_live_head" --attempt 1 --finder codex-cloud >/dev/null || fail "named replacement required $unavailable"
    jq -e '.finder.slug == "codex-cloud" and .trigger_floor == null' "$named_floor_state" >/dev/null || fail 'named replacement wrote a trigger floor'
done
rm -f "${fixtures}/fail-endpoint-exact" "$named_floor_state" "${named_floor_state%.json}.spend.json"
printf '%s\n' "$head_sha" >"${fixtures}/head"
finder_state="$(git rev-parse --git-path integrate-codex-cloud/example/repo/493.json)"
"$helper" reserve --state "$finder_state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 >/dev/null
jq -cn '{finders:[{slug:"codex-cloud",trusted_actor_id:"199175422",
    trusted_actor_login:"chatgpt-codex-connector[bot]",collection:{protocol:"codex-cloud",
      trigger:{mechanism:"review-comment",body:"@codex review"}}}]}' |
    base64 | tr -d '\n' >"${fixtures}/registry.b64"
printf '%s\n' "$test_repo/$finder_state" >"${fixtures}/finder-lock-state"
printf '%s\n' "$helper" >"${fixtures}/finder-lock-helper"
cp "$finder_state" "${test_tmp}/finder-state-before.json"
"${repo_root}/ai/skills/universal/integrate/assets/gh-write-broker.sh" trigger \
    --finder codex-cloud --repo example/repo --pr 493 >"${test_tmp}/finder-broker.out"
[ "$(cat "${test_tmp}/finder-broker.out")" = 9001 ] || fail 'finder did not post'
[ "$(cat "${fixtures}/finder-lock-rc")" = 2 ] || fail 'release acquired finder POST lock'
grep -qF lock-held "${fixtures}/finder-lock-result" || fail 'finder release refused for wrong reason'
jq -e '.post_intent == true' "$finder_state" >/dev/null || fail 'named finder POST did not persist intent'
jq '.post_intent = true' "${test_tmp}/finder-state-before.json" >"${test_tmp}/finder-intent-expected.json"
cmp "$finder_state" "${test_tmp}/finder-intent-expected.json" || fail 'finder changed unrelated reservation fields'
[ ! -d "${finder_state}.lock" ] || fail 'finder broker leaked its lock'
rm -f "${fixtures}/finder-lock-state" "${fixtures}/finder-lock-helper"

echo "==> finder trigger refuses released, mismatched, or moved-head reservations"
for finder_filter in '.phase = "released"' '.repo = "other/repo"' '.pr = 494' '.head = "different"'; do
    jq "$finder_filter" "${test_tmp}/finder-state-before.json" >"$finder_state"
    if "${repo_root}/ai/skills/universal/integrate/assets/gh-write-broker.sh" trigger \
        --finder codex-cloud --repo example/repo --pr 493 >"${test_tmp}/finder-broker.out" 2>&1; then
        fail "finder accepted invalid reservation: $finder_filter"
    fi
    [ "$(wc -l <"${fixtures}/post-attempts" | tr -d ' ')" = 1 ] || fail 'invalid finder reservation posted'
    [ ! -d "${finder_state}.lock" ] || fail 'finder refusal leaked its lock'
done

echo "==> #1913: write broker distinguishes held lock from inaccessible lock directory"
write_defaults
cp "${test_tmp}/finder-state-before.json" "$finder_state"
mkdir "${finder_state}.lock"
printf '%s\n' 77777777 >"${finder_state}.lock/pid"
set +e
broker_held_out="$("${repo_root}/ai/skills/universal/integrate/assets/gh-write-broker.sh" trigger \
    --finder codex-cloud --repo example/repo --pr 493 2>&1)"
broker_held_rc=$?
set -e
rm -f "${finder_state}.lock/pid"
rmdir "${finder_state}.lock"
[ "$broker_held_rc" -eq 2 ] || fail "broker held lock should fail closed: $broker_held_out"
grep -Fq "cycle state lock-held: holder_pid=77777777 age=" <<<"$broker_held_out" ||
    fail "broker held lock did not report holder and age: $broker_held_out"
grep -Fq "inspect and remove manually only when safe" <<<"$broker_held_out" ||
    fail "broker held lock did not print escalation guidance: $broker_held_out"

echo "==> #1913: broker trigger handles lock release during contention without leaking lock"
write_defaults
cp "${test_tmp}/finder-state-before.json" "$finder_state"
rm -f "${test_tmp}/mkdir_lock_failed"
write_mkdir_shim
set +e
export STUB_MKDIR_FAIL_LOCK_ONCE=1
export STUB_MKDIR_FAIL_LOCK_ONCE_MARKER="${test_tmp}/mkdir_lock_failed"
broker_contention_out="$("${repo_root}/ai/skills/universal/integrate/assets/gh-write-broker.sh" trigger \
    --finder codex-cloud --repo example/repo --pr 493 2>&1)"
broker_contention_rc=$?
unset STUB_MKDIR_FAIL_LOCK_ONCE STUB_MKDIR_FAIL_LOCK_ONCE_MARKER
set -e
rm -f "${bin_dir}/mkdir" "${test_tmp}/mkdir_lock_failed"
[ "$broker_contention_rc" -eq 2 ] || fail "broker contention should fail closed: $broker_contention_out"
[ ! -d "${finder_state}.lock" ] || fail "broker contention leaked lock directory: $broker_contention_out"
grep -Fq "cycle state lock-inaccessible: path=${finder_state}.lock error_class=unknown" <<<"$broker_contention_out" ||
    fail "broker contention did not report lock-inaccessible error_class=unknown: $broker_contention_out"
grep -Fq "inspect path and permissions" <<<"$broker_contention_out" ||
    fail "broker contention did not print escalation guidance: $broker_contention_out"

echo "==> #1913: broker trigger reports not-a-directory for regular file at lock path"
touch "${finder_state}.lock"
set +e
broker_notadir_out="$("${repo_root}/ai/skills/universal/integrate/assets/gh-write-broker.sh" trigger \
    --finder codex-cloud --repo example/repo --pr 493 2>&1)"
broker_notadir_rc=$?
set -e
rm -f "${finder_state}.lock"
[ "$broker_notadir_rc" -eq 2 ] || fail "broker not-a-directory should fail closed: $broker_notadir_out"
grep -Fq "cycle state lock-inaccessible: path=${finder_state}.lock error_class=not-a-directory" <<<"$broker_notadir_out" ||
    fail "broker did not report not-a-directory: $broker_notadir_out"

echo "==> #1913: broker trigger path containing 'permission' does not misclassify"
perm_broker_state="$(git rev-parse --git-path integrate-codex/permission-broker-service/repo/493.json)"
mkdir -p "$(dirname "$perm_broker_state")"
cp "${test_tmp}/finder-state-before.json" "$perm_broker_state"
touch "${perm_broker_state}.lock"
set +e
broker_permpath_out="$("${repo_root}/ai/skills/universal/integrate/assets/gh-write-broker.sh" trigger \
    --repo permission-broker-service/repo --pr 493 2>&1)"
broker_permpath_rc=$?
set -e
rm -f "${perm_broker_state}.lock" "$perm_broker_state"
rm -rf "$(dirname "$perm_broker_state")"
[ "$broker_permpath_rc" -eq 2 ] || fail "broker permission-path should fail closed: $broker_permpath_out"
grep -Fq "cycle state lock-inaccessible: path=${perm_broker_state}.lock error_class=not-a-directory" <<<"$broker_permpath_out" ||
    fail "broker permission-path misclassified: $broker_permpath_out"
! grep -Fq "error_class=permission" <<<"$broker_permpath_out" ||
    fail "broker permission-path reported error_class=permission: $broker_permpath_out"

if [ "$(id -u)" -ne 0 ]; then
    echo "==> #1913: broker trigger reports not-writable for unwritable parent directory"
    finder_dir="$(dirname "$finder_state")"
    chmod 0555 "$finder_dir"
    set +e
    broker_inacc_out="$("${repo_root}/ai/skills/universal/integrate/assets/gh-write-broker.sh" trigger \
        --finder codex-cloud --repo example/repo --pr 493 2>&1)"
    broker_inacc_rc=$?
    set -e
    chmod 0755 "$finder_dir"
    [ "$broker_inacc_rc" -eq 2 ] || fail "broker inaccessible lock should fail closed: $broker_inacc_out"
    grep -Fq "cycle state lock-inaccessible: path=${finder_state}.lock error_class=not-writable" <<<"$broker_inacc_out" ||
        fail "broker inaccessible lock did not report lock-inaccessible with not-writable: $broker_inacc_out"
    grep -Fq "inspect path and permissions" <<<"$broker_inacc_out" ||
        fail "broker inaccessible lock did not print escalation guidance: $broker_inacc_out"
    ! grep -Fq "lock-held" <<<"$broker_inacc_out" ||
        fail "broker inaccessible lock reported lock-held: $broker_inacc_out"
fi

echo "==> attach clamps in-window reads and gives post-window retries independent budgets"
trigger_id=123
request_time='2026-07-31T08:00:00Z'
for attach_now in '2026-07-31T08:14:30Z' '2026-07-31T09:00:00Z'; do
    new_cycle
    jq '.phase = "reserved" | .trigger_comment_id = null | .requested_at = null' \
        "$state" >"${state}.next"
    mv "${state}.next" "$state"
    : >"$timeout_args_log"
    TIMEOUT_ARGS_LOG="$timeout_args_log" "$helper" attach --state "$state" \
        --trigger-id "$trigger_id" --now "$attach_now" >/dev/null
    attach_expected_budget=60
    [ "$attach_now" != '2026-07-31T08:14:30Z' ] || attach_expected_budget=30
    awk -v expected="$attach_expected_budget" '
        $4 != "gh" {next}
        {
            gh_calls++
            if (/baseRefOid/) {
                if ($3 != 60) bad = 1
                next
            }
            if ($3 != expected) bad = 1
        }
        END {if (gh_calls != 6 || bad) exit 1}
    ' "$timeout_args_log" ||
        fail "attach did not receive its expected ${attach_expected_budget}s read budgets: $(cat "$timeout_args_log")"
done

echo "==> denied check-suite boundaries attach conservatively; other errors refuse"
for suite_status in 403 404 500 network malformed bad-shape; do
    new_cycle
    jq '.phase = "reserved" | .trigger_comment_id = null | .requested_at = null' \
        "$state" >"${state}.next"
    mv "${state}.next" "$state"
    case "$suite_status" in
    403 | 404 | 500) printf 'gh: Resource inaccessible (HTTP %s)\n' "$suite_status" >"${fixtures}/check-suites-error" ;;
    network) printf '%s\n' 'network timeout' >"${fixtures}/check-suites-error" ;;
    malformed) printf '%s\n' 'bad json' >"${fixtures}/check-suites.pages.json" ;;
    bad-shape) printf '%s\n' '[{}]' >"${fixtures}/check-suites.pages.json" ;;
    esac
    if "$helper" attach --state "$state" --trigger-id "$trigger_id" >"${test_tmp}/suites.out" 2>&1; then
        case "$suite_status" in 403 | 404) ;; *) fail "attach accepted $suite_status suites" ;; esac
        jq -e --arg reason "HTTP $suite_status" '
            .phase == "attached" and .requires_full_window == true and
            .check_suite_boundary == null and .check_suite_boundary_reason == $reason and
            .boundary_source == "unavailable"
        ' "$state" >/dev/null || fail 'denied boundary did not persist fail-safe'
        jq -cn --argjson actor "$actor_id" --arg login "$actor_login" --arg head "$head_sha" '
            [[{id:166,user:{id:$actor,login:$login},
              submitted_at:"2026-07-31T08:00:04Z",commit_id:$head,
              body:"Codex Review: Didn\u0027t find any major issues."}]]
        ' >"${fixtures}/reviews.pages.json"
        run_check '2026-07-31T08:01:00Z'
        assert_status 11 pending
        run_check '2026-07-31T08:15:01Z'
        assert_status 0 clean
    else
        case "$suite_status" in 403 | 404) fail "denied suites blocked attach: $(cat "${test_tmp}/suites.out")" ;; esac
        [ "$(jq -r .phase "$state")" = reserved ] || fail 'failed attach changed phase'
    fi
done

echo "==> denied suites retain a live trusted same-head retry anchor"
write_defaults
rm -f "$state" "${state%.json}.spend.json"
"$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 >/dev/null
"$helper" attach --state "$state" --trigger-id 123 >/dev/null
"$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 2 >/dev/null
jq -e '.phase == "reserved" and .attempt == 2 and
    .previous_trigger_comment_id == 123 and .first_trigger_comment_id == 123' \
    "$state" >/dev/null || fail 'same-head retry did not carry its first trigger'
cp "$state" "${test_tmp}/same-head-retry-reserved.json"
jq '.id = 200 | .created_at = "2026-07-31T08:20:00Z"' \
    "${fixtures}/trigger.json" >"${fixtures}/trigger.next"
mv "${fixtures}/trigger.next" "${fixtures}/trigger.json"
jq -cn --argjson trusted "$trusted_trigger_actor_id" '
    [[
      {id:123,user:{id:$trusted,login:"trusted-trigger"},body:"@codex review",
       created_at:"2026-07-31T08:00:00Z",
       issue_url:"https://api.github.com/repos/example/repo/issues/493"},
      {id:200,user:{id:$trusted,login:"trusted-trigger"},body:"@codex review",
       created_at:"2026-07-31T08:20:00Z",
       issue_url:"https://api.github.com/repos/example/repo/issues/493"}
    ]]' >"${fixtures}/comments.pages.json"
printf '%s\n' 'gh: Resource inaccessible (HTTP 403)' >"${fixtures}/check-suites-error"
"$helper" attach --state "$state" --trigger-id 200 >/dev/null
jq -e '.phase == "attached" and .first_trigger_comment_id == 123 and
    .previous_trigger_comment_id == 123 and .requires_full_window == true and
    .boundary_source == "unavailable"' "$state" >/dev/null ||
    fail 'denied suites did not accept the authenticated same-head retry'

# The persisted fallback must remain a live exact trigger.  When the first
# trigger was deleted, the candidate list is empty; that must not bypass the
# same-head retry authentication and attach must leave the reservation intact.
cp "${test_tmp}/same-head-retry-reserved.json" "$state"
jq -cn --argjson trusted "$trusted_trigger_actor_id" '
    [[
      {id:200,user:{id:$trusted,login:"trusted-trigger"},body:"@codex review",
       created_at:"2026-07-31T08:20:00Z",
       issue_url:"https://api.github.com/repos/example/repo/issues/493"}
    ]]' >"${fixtures}/comments.pages.json"
cp "$state" "${test_tmp}/same-head-retry-before-missing-refusal.json"
if "$helper" attach --state "$state" --trigger-id 200 >"${test_tmp}/suites.out" 2>&1; then
    fail 'denied suites accepted a deleted persisted same-head trigger'
fi
grep -qF 'persisted same-head trigger is not a live trusted review request' \
    "${test_tmp}/suites.out" ||
    fail "missing same-head trigger refusal was not actionable: $(cat "${test_tmp}/suites.out")"
cmp "$state" "${test_tmp}/same-head-retry-before-missing-refusal.json" ||
    fail 'missing same-head trigger refusal changed the reserved state'

# Editing the first request away from the exact trigger contract has the same
# effect as deletion: it must fail closed before attach writes state.
cp "${test_tmp}/same-head-retry-reserved.json" "$state"
jq -cn --argjson trusted "$trusted_trigger_actor_id" '
    [[
      {id:123,user:{id:$trusted,login:"trusted-trigger"},body:"edited away",
       created_at:"2026-07-31T08:00:00Z",
       issue_url:"https://api.github.com/repos/example/repo/issues/493"},
      {id:200,user:{id:$trusted,login:"trusted-trigger"},body:"@codex review",
       created_at:"2026-07-31T08:20:00Z",
       issue_url:"https://api.github.com/repos/example/repo/issues/493"}
    ]]' >"${fixtures}/comments.pages.json"
cp "$state" "${test_tmp}/same-head-retry-before-edited-refusal.json"
if "$helper" attach --state "$state" --trigger-id 200 >"${test_tmp}/suites.out" 2>&1; then
    fail 'denied suites accepted an edited-away persisted same-head trigger'
fi
grep -qF 'persisted same-head trigger is not a live trusted review request' \
    "${test_tmp}/suites.out" ||
    fail "edited same-head trigger refusal was not actionable: $(cat "${test_tmp}/suites.out")"
cmp "$state" "${test_tmp}/same-head-retry-before-edited-refusal.json" ||
    fail 'edited same-head trigger refusal changed the reserved state'

# A carried id is not authority by itself: the exact persisted first trigger
# must still be a live request by a trusted orchestrator.  This keeps a
# hand-edited state from turning arbitrary historical comments into current
# head evidence while preserving the retry above.
cp "${test_tmp}/same-head-retry-reserved.json" "$state"
jq -cn --argjson outsider "$outsider_id" --argjson trusted "$trusted_trigger_actor_id" '
    [[
      {id:123,user:{id:$outsider,login:"outsider"},body:"@codex review",
       created_at:"2026-07-31T08:00:00Z",
       issue_url:"https://api.github.com/repos/example/repo/issues/493"},
      {id:200,user:{id:$trusted,login:"trusted-trigger"},body:"@codex review",
       created_at:"2026-07-31T08:20:00Z",
       issue_url:"https://api.github.com/repos/example/repo/issues/493"}
    ]]' >"${fixtures}/comments.pages.json"
cp "$state" "${test_tmp}/same-head-retry-before-refusal.json"
if "$helper" attach --state "$state" --trigger-id 200 >"${test_tmp}/suites.out" 2>&1; then
    fail 'denied suites accepted an untrusted persisted same-head trigger'
fi
grep -qF 'persisted same-head trigger is not a live trusted review request' \
    "${test_tmp}/suites.out" ||
    fail "same-head trust refusal was not actionable: $(cat "${test_tmp}/suites.out")"
cmp "$state" "${test_tmp}/same-head-retry-before-refusal.json" ||
    fail 'same-head trust refusal changed the reserved state'

echo "==> denied suites exclude previous-head history and refuse unknown boundaries"
new_cycle
printf '%s\n' "$new_live_head" >"${fixtures}/head"
printf '%s\n' "$new_live_head" >"${fixtures}/resolved-head"
jq --arg head "$new_live_head" '.head.sha = $head' "${fixtures}/pr.json" >"${fixtures}/pr.next"
mv "${fixtures}/pr.next" "${fixtures}/pr.json"
"$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$new_live_head" --attempt 1 >/dev/null
jq -e '.previous_head_trigger_comment_id == 123' "$state" >/dev/null || fail 'moved head lost exclusive anchor'
jq '.reserved_at = "2026-07-31T08:29:00Z"' "$state" >"${state}.next"
mv "${state}.next" "$state"
jq '[[.]]' "${fixtures}/trigger.json" >"${fixtures}/comments.pages.json"
jq '.id = 200 | .created_at = "2026-07-31T08:30:00Z"' "${fixtures}/trigger.json" >"${fixtures}/trigger.next"
mv "${fixtures}/trigger.next" "${fixtures}/trigger.json"
jq --argjson actor "$actor_id" --arg login "$actor_login" --arg head "$new_live_head" '
    .[0] += [{id:150,user:{id:$actor,login:$login},created_at:"2026-07-31T08:01:00Z",
        updated_at:"2026-07-31T08:01:00Z",body:"**P1** old-head unbound finding"},
      {id:250,user:{id:$actor,login:$login},created_at:"2026-07-31T08:31:00Z",
        body:("Codex Review: Didn\u0027t find any major issues.\n\n**Reviewed commit:** `" + $head + "`")}]
' "${fixtures}/comments.pages.json" >"${fixtures}/comments.next"
mv "${fixtures}/comments.next" "${fixtures}/comments.pages.json"
printf '%s\n' 'gh: Resource inaccessible (HTTP 403)' >"${fixtures}/check-suites-error"
cp "$state" "${test_tmp}/anchored-reservation.json"
jq 'del(.previous_head_trigger_comment_id)' "$state" >"${state}.next"
mv "${state}.next" "$state"
if "$helper" attach --state "$state" --trigger-id 200 >"${test_tmp}/suites.out" 2>&1; then
    fail 'denied suites accepted earlier triggers without a previous-head anchor'
fi
grep -qF 'earlier triggers lack a previous-head anchor' "${test_tmp}/suites.out" || fail "ambiguous history refusal not actionable: $(cat "${test_tmp}/suites.out")"
cp "${test_tmp}/anchored-reservation.json" "$state"
"$helper" attach --state "$state" --trigger-id 200 >/dev/null
jq -e '.first_trigger_comment_id == 200 and .requires_full_window == true' "$state" >/dev/null || fail 'old head lowered first trigger'
run_check '2026-07-31T09:00:00Z'
assert_status 0 clean

echo "==> reconstructed state around a pre-existing trusted trigger uses the full window"
trigger_id=123
request_time='2026-07-31T08:00:00Z'
write_defaults
rm -f "$state" "${state%.json}.spend.json"
"$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 >/dev/null
jq '.reserved_at = "2026-07-31T08:01:01Z"' "$state" >"${state}.next"
mv "${state}.next" "$state"
"$helper" attach \
    --state "$state" --trigger-id "$trigger_id" >/dev/null
[ "$(jq -r '.trigger_comment_id' "$state")" = "$trigger_id" ] ||
    fail "pre-existing trusted trigger was not attached"
[ "$(jq -r '.requires_full_window' "$state")" = true ] ||
    fail "pre-existing trusted trigger did not enable the full-window rule"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" '
    [[{
      id:166,user:{id:$id,login:$login},
      submitted_at:"2026-07-31T08:00:04Z",commit_id:$head,
      body:"Codex Review: Didn\u0027t find any major issues."
    }]]' >"${fixtures}/reviews.pages.json"
run_check '2026-07-31T08:01:02Z'
assert_status 11 pending
run_check '2026-07-31T08:15:00Z'
assert_status 0 clean
assert_accepted review 166

echo "==> reconstructed state detects a distinct trusted same-head trigger before attachment"
trigger_id=124
request_time='2026-07-31T08:02:00Z'
write_defaults
rm -f "$state" "${state%.json}.spend.json"
printf '%s\n' '2026-07-31T08:00:00Z' \
    >"${fixtures}/head-authored-at"
printf '%s\n' '2026-07-31T08:01:00Z' \
    >"${fixtures}/head-committed-at"
jq -cn \
    --argjson trusted "$trusted_trigger_actor_id" '
    [[
      {
        id:122,user:{id:$trusted,login:"trusted-trigger"},
        body:"@codex review",created_at:"2026-07-31T07:58:00Z"
      },
      {
        id:123,user:{id:$trusted,login:"trusted-trigger"},
        body:"@codex review",created_at:"2026-07-31T08:00:00Z"
      },
      {
        id:125,user:{id:5150,login:"passer-by"},
        body:"@codex review",created_at:"2026-07-31T08:01:00Z"
      }
    ]]' >"${fixtures}/comments.pages.json"
"$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 >/dev/null
jq '.reserved_at = "2026-07-31T08:01:30Z"' "$state" >"${state}.next"
mv "${state}.next" "$state"
"$helper" attach --state "$state" --trigger-id "$trigger_id" >/dev/null
[ "$(jq -r '.requires_full_window' "$state")" = true ] ||
    fail "distinct trusted same-head trigger did not enable the full-window rule"
[ "$(jq -r '.previous_trigger_comment_id' "$state")" = 123 ] ||
    fail "distinct trusted same-head trigger was not recorded: $(jq -c . "$state")"
[ "$(grep -Fc 'issues/493/comments?per_page=100' "$log")" -eq 1 ] ||
    fail "attachment did not read the PR issue comments exactly once: $(cat "$log")"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" '
    [[{
      id:167,user:{id:$id,login:$login},
      submitted_at:"2026-07-31T08:02:04Z",commit_id:$head,
      body:"Codex Review: Didn\u0027t find any major issues."
    }]]' >"${fixtures}/reviews.pages.json"
run_check '2026-07-31T08:03:00Z'
assert_status 11 pending
run_check '2026-07-31T08:17:00Z'
assert_status 0 clean
assert_accepted review 167

# --------------------------------------------------------------------------
# harmon-devkit#1014 — one regression per item: two hardening items from the
# original issue (rulings 1-2), plus four more filed from Codex cycle-1
# findings on PR #1013 (rulings 3-6). Each case below is traced against the
# pre-fix behavior in the PR description, not just against the fixed code.
# --------------------------------------------------------------------------

echo "==> a check suite's server creation time bounds prior-trigger reconstruction, not the client-controlled commit date (harmon-devkit#1014 ruling 1)"
trigger_id=150
request_time='2026-07-31T08:10:00Z'
write_defaults
rm -f "$state" "${state%.json}.spend.json"
# A commit date backdated AFTER the real prior trigger below: the old
# commit-date boundary would exclude that trigger from reconstruction
# entirely, hiding real same-head history behind a client-controlled clock.
printf '%s\n' '2026-07-31T08:05:00Z' >"${fixtures}/head-authored-at"
printf '%s\n' '2026-07-31T08:05:00Z' >"${fixtures}/head-committed-at"
jq -cn '[{total_count:1,check_suites:[{created_at:"2026-07-31T07:00:00Z"}]}]' \
    >"${fixtures}/check-suites.pages.json"
jq -cn \
    --argjson trusted "$trusted_trigger_actor_id" '
    [[
      {
        id:145,user:{id:$trusted,login:"trusted-trigger"},
        body:"@codex review",created_at:"2026-07-31T07:50:00Z"
      }
    ]]' >"${fixtures}/comments.pages.json"
"$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 >/dev/null
jq '.reserved_at = "2026-07-31T07:00:00Z"' "$state" >"${state}.next"
mv "${state}.next" "$state"
"$helper" attach --state "$state" --trigger-id "$trigger_id" >/dev/null
[ "$(jq -r '.requires_full_window' "$state")" = true ] ||
    fail "a client-backdated commit date must not hide a real prior trigger behind the check-suite boundary: $(jq -c . "$state")"
[ "$(jq -r '.previous_trigger_comment_id' "$state")" = 145 ] ||
    fail "the check-suite-bounded prior trigger was not recorded: $(jq -c . "$state")"
[ "$(jq -r '.boundary_source' "$state")" = "check-suite" ] ||
    fail "the state did not record the check-suite boundary source: $(jq -c . "$state")"

echo "==> a trigger posted before any check starts is not hidden by a later check-suite boundary (harmon-devkit#1014 challenge round 1, finding challenge-r1-codex-adversarial-1)"
trigger_id=161
request_time='2026-07-31T08:10:00Z'
write_defaults
rm -f "$state" "${state%.json}.spend.json"
# The commit's own dates are genuinely early (not spoofed) -- the check
# suite just hasn't been created yet when the real trigger below was
# posted, which is ordinary CI/webhook latency, not an attack.
# Unconditionally preferring the later check-suite boundary (the
# pre-round-1 shape of this fix, when it still read check-run start times)
# would hide this real trigger; min(commit-date, check-suite) must not.
printf '%s\n' '2026-07-31T07:55:00Z' >"${fixtures}/head-authored-at"
printf '%s\n' '2026-07-31T07:55:00Z' >"${fixtures}/head-committed-at"
jq -cn '[{total_count:1,check_suites:[{created_at:"2026-07-31T08:05:00Z"}]}]' \
    >"${fixtures}/check-suites.pages.json"
jq -cn \
    --argjson trusted "$trusted_trigger_actor_id" '
    [[
      {
        id:160,user:{id:$trusted,login:"trusted-trigger"},
        body:"@codex review",created_at:"2026-07-31T07:58:00Z"
      }
    ]]' >"${fixtures}/comments.pages.json"
"$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 >/dev/null
jq '.reserved_at = "2026-07-31T07:56:00Z"' "$state" >"${state}.next"
mv "${state}.next" "$state"
"$helper" attach --state "$state" --trigger-id "$trigger_id" >/dev/null
[ "$(jq -r '.requires_full_window' "$state")" = true ] ||
    fail "a check-suite creation later than a genuine prior trigger must not hide it: $(jq -c . "$state")"
[ "$(jq -r '.previous_trigger_comment_id' "$state")" = 160 ] ||
    fail "the pre-check-suite prior trigger was not recorded: $(jq -c . "$state")"
[ "$(jq -r '.boundary_source' "$state")" = "commit-date" ] ||
    fail "the earlier commit-date boundary should have won the comparison: $(jq -c . "$state")"
[ "$(jq -r '.check_suite_boundary' "$state")" = "2026-07-31T08:05:00Z" ] ||
    fail "the check-suite boundary was not recorded even though it lost the comparison: $(jq -c . "$state")"

echo "==> the earliest of several check suites bounds reconstruction, not just the newest (harmon-devkit#1014 challenge round 1, finding challenge-r1-codex-adversarial-1)"
trigger_id=171
request_time='2026-07-31T08:40:00Z'
write_defaults
rm -f "$state" "${state%.json}.spend.json"
# Commit dates are deliberately late so the check-suite boundary must win
# this comparison on its own -- isolates the multi-suite handling from the
# previous case's commit-date-vs-check-suite comparison. Two check suites
# (a commit can have more than one, e.g. one per CI app) simulate that: the
# fixture lists the LATER one first, so a bug trusting array order rather
# than sorting would miss the true (earlier) boundary.
printf '%s\n' '2026-07-31T09:00:00Z' >"${fixtures}/head-authored-at"
printf '%s\n' '2026-07-31T09:00:00Z' >"${fixtures}/head-committed-at"
jq -cn '[{total_count:2,check_suites:[
    {created_at:"2026-07-31T08:30:00Z"},
    {created_at:"2026-07-31T07:00:00Z"}
  ]}]' >"${fixtures}/check-suites.pages.json"
jq -cn \
    --argjson trusted "$trusted_trigger_actor_id" '
    [[
      {
        id:170,user:{id:$trusted,login:"trusted-trigger"},
        body:"@codex review",created_at:"2026-07-31T07:15:00Z"
      }
    ]]' >"${fixtures}/comments.pages.json"
"$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 >/dev/null
jq '.reserved_at = "2026-07-31T07:10:00Z"' "$state" >"${state}.next"
mv "${state}.next" "$state"
"$helper" attach --state "$state" --trigger-id "$trigger_id" >/dev/null
[ "$(jq -r '.requires_full_window' "$state")" = true ] ||
    fail "the earliest of several check suites must bound reconstruction, not the latest: $(jq -c . "$state")"
[ "$(jq -r '.previous_trigger_comment_id' "$state")" = 170 ] ||
    fail "a prior trigger after the earliest (but before the latest) check suite was not recorded: $(jq -c . "$state")"
[ "$(jq -r '.boundary_source' "$state")" = "check-suite" ] ||
    fail "the earlier check-suite boundary should have won the comparison: $(jq -c . "$state")"
[ "$(jq -r '.check_suite_boundary' "$state")" = "2026-07-31T07:00:00Z" ] ||
    fail "the earliest check suite's creation time was not recorded: $(jq -c . "$state")"

# --------------------------------------------------------------------------
# harmon-devkit#1014 integration remediation 1 (2026-09-14): three more
# findings from the Codex cloud review cycle on commit a5bc99a (challenge
# and review rounds' own local codex-adversarial/codex-verification passes
# had already converged clean; these came from the separate PR-side cloud
# review that runs during integration). One regression per finding.
# --------------------------------------------------------------------------

echo "==> a trigger that predates the check suite itself is a known, documented gap, not silently mis-fixed (harmon-devkit#1014 integration remediation 2, finding 4010671547, filed as harmon-devkit#1030)"
trigger_id=180
request_time='2026-07-31T08:10:00Z'
write_defaults
rm -f "$state" "${state%.json}.spend.json"
# Commit dates are future-dated (spoofed later than reality), and -- unlike
# the remediation-1 version of this test, which Codex cycle 2 correctly
# found was not adversarial (its suite predated its own trigger) -- the
# check suite here is created AFTER the real prior trigger. This is the
# genuine "trigger precedes every server-side signal" case: the check-suite
# refinement still wins over the wildly spoofed commit date
# (boundary_source stays "check-suite"), but that boundary (08:05) itself
# postdates the real trigger (07:58), so the trigger is filtered out of
# prior_trigger_candidates and every field below stays at its no-prior-
# trigger default. No timestamp comparison can close this gap; this
# asserts the CURRENT, documented behaviour (see the KNOWN RESIDUAL comment
# beside `boundary_source` in `attach`) rather than a false claim that it
# is caught -- harmon-devkit#1030 tracks the structural fix.
printf '%s\n' '2026-07-31T23:00:00Z' >"${fixtures}/head-authored-at"
printf '%s\n' '2026-07-31T23:00:00Z' >"${fixtures}/head-committed-at"
jq -cn '[{total_count:1,check_suites:[{created_at:"2026-07-31T08:05:00Z"}]}]' \
    >"${fixtures}/check-suites.pages.json"
jq -cn \
    --argjson trusted "$trusted_trigger_actor_id" '
    [[
      {
        id:179,user:{id:$trusted,login:"trusted-trigger"},
        body:"@codex review",created_at:"2026-07-31T07:58:00Z"
      }
    ]]' >"${fixtures}/comments.pages.json"
"$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 >/dev/null
jq '.reserved_at = "2026-07-31T07:56:00Z"' "$state" >"${state}.next"
mv "${state}.next" "$state"
"$helper" attach --state "$state" --trigger-id "$trigger_id" >/dev/null
[ "$(jq -r '.boundary_source' "$state")" = "check-suite" ] ||
    fail "the check-suite boundary should still win over the future-dated commit: $(jq -c . "$state")"
[ "$(jq -r '.requires_full_window' "$state")" = false ] ||
    fail "a trigger predating the check suite is a documented gap (harmon-devkit#1030), not something this boundary catches: $(jq -c . "$state")"
[ "$(jq -r '.previous_trigger_comment_id' "$state")" = null ] ||
    fail "no prior trigger should be recorded when it predates every available server-side boundary: $(jq -c . "$state")"

echo "==> a cross-surface tie with an actionable finding is classified, not left indeterminate (harmon-devkit#1014 integration remediation 1, finding 4010207991)"
trigger_id=123
request_time='2026-07-31T08:00:00Z'
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" '
    [[{
      id:200,user:{id:$id,login:$login},
      submitted_at:"2026-07-31T08:05:00Z",commit_id:$head,
      body:"Codex Review: Didn\u0027t find any major issues."
    }]]' >"${fixtures}/reviews.pages.json"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" '
    {
      id:201,user:{id:$id,login:$login},
      created_at:"2026-07-31T08:05:00Z",updated_at:"2026-07-31T08:05:00Z",
      issue_url:"https://api.github.com/repos/example/repo/issues/493",
      body:("**<sub><sub>![P1 Badge](https://img.shields.io/badge/P1-orange?style=flat)</sub></sub>  the rollback path loses data**\n\n**Reviewed commit:** `" + ($head[0:10]) + "`")
    }' >"${fixtures}/comment-201.json"
jq -c '[[.]]' "${fixtures}/comment-201.json" >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:16:00Z'
assert_status 10 findings
assert_accepted comment 201
# Inlined rather than calling the run_settle() helper, which is not defined
# until later in this file.
set +e
settle_out="$("$helper" settle --state "$state" --actor-id "$actor_id" \
    --surface comment --id 201 --disposition declined \
    --note "the tie's actionable side was addressed" 2>&1)"
settle_rc=$?
set -e
[ "$settle_rc" -eq 0 ] || fail "settle should have recorded: $settle_out"
run_check '2026-07-31T08:16:00Z'
assert_status 0 clean
assert_accepted review 200

echo "==> a fractional or non-positive comment id is rejected as unusable evidence (harmon-devkit#1014 integration remediation 1, finding 4010207997; status updated to indeterminate by remediation 2, finding 4010671551 -- the malformed scan below now applies the same is_positive_integer predicate, so a solitary malformed-id comment is caught there instead of silently falling through to retry)"
trigger_id=123
request_time='2026-07-31T08:00:00Z'
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" '
    [[{
      id:1.5,user:{id:$id,login:$login},
      created_at:"2026-07-31T08:05:00Z",
      body:("Codex Review: Didn\u0027t find any major issues.\n\n**Reviewed commit:** `" + ($head[0:10]) + "`")
    }]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:16:00Z'
assert_status 2 indeterminate

echo "==> a newer malformed top-level id is not masked by an older clean result (harmon-devkit#1014 integration remediation 2, finding 4010671551)"
trigger_id=123
request_time='2026-07-31T08:00:00Z'
new_cycle
prefix="${head_sha:0:10}"
# An older, well-formed clean comment sits at the same head alongside a
# newer one whose id is fractional. Before this fix, the malformed scan
# only rejected non-"number"-typed ids, so 1.5 (JSON type "number") slid
# past it while `is_positive_integer` correctly excluded it from
# `newest_result_record`'s own candidates -- leaving the OLDER clean
# comment 77 as the only remaining candidate and reporting a stale clean
# verdict instead of failing closed on the newer, unclassifiable comment.
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "$prefix" '
    [[
      {
        id:77,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:05:00Z",
        body:("Codex Review: Didn\u0027t find any major issues.\n\n**Reviewed commit:** `" + $prefix + "`")
      },
      {
        id:1.5,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:06:00Z",
        body:("Codex Review: Didn\u0027t find any major issues.\n\n**Reviewed commit:** `" + $prefix + "`")
      }
    ]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:16:00Z'
assert_status 2 indeterminate

echo "==> re-reserving attempt 2 carries the replaced trigger id forward (harmon-devkit#1014 ruling 2)"
trigger_id=123
request_time='2026-07-31T08:00:00Z'
new_cycle
"$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 2 >/dev/null
[ "$(jq -r '.previous_trigger_comment_id' "$state")" = 123 ] ||
    fail "re-reserving attempt 2 must carry the replaced attempt-1 trigger id forward: $(jq -c . "$state")"
[ "$(jq -r '.phase' "$state")" = "reserved" ] ||
    fail "re-reserve did not move the state back to reserved: $(jq -c . "$state")"

echo "==> a same-second prior trigger counts when its id precedes the attached trigger's (harmon-devkit#1014 ruling 3)"
trigger_id=134
request_time='2026-07-31T08:02:00Z'
write_defaults
rm -f "$state" "${state%.json}.spend.json"
printf '%s\n' '2026-07-31T08:00:00Z' >"${fixtures}/head-authored-at"
printf '%s\n' '2026-07-31T08:01:00Z' >"${fixtures}/head-committed-at"
jq -cn \
    --argjson trusted "$trusted_trigger_actor_id" '
    [[
      {
        id:133,user:{id:$trusted,login:"trusted-trigger"},
        body:"@codex review",created_at:"2026-07-31T08:02:00Z"
      }
    ]]' >"${fixtures}/comments.pages.json"
"$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 >/dev/null
jq '.reserved_at = "2026-07-31T08:01:30Z"' "$state" >"${state}.next"
mv "${state}.next" "$state"
"$helper" attach --state "$state" --trigger-id "$trigger_id" >/dev/null
[ "$(jq -r '.requires_full_window' "$state")" = true ] ||
    fail "a same-second prior trigger with a lower id must enable the full-window rule: $(jq -c . "$state")"
[ "$(jq -r '.previous_trigger_comment_id' "$state")" = 133 ] ||
    fail "a same-second prior trigger with a lower id was not recorded: $(jq -c . "$state")"

echo "==> a cross-surface same-second tie is indeterminate, not id-tie-broken (harmon-devkit#1014 ruling 4)"
trigger_id=123
request_time='2026-07-31T08:00:00Z'
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" '
    [[{
      id:140,user:{id:$id,login:$login},
      submitted_at:"2026-07-31T08:05:00Z",commit_id:$head,
      body:"Codex Review: Didn\u0027t find any major issues."
    }]]' >"${fixtures}/reviews.pages.json"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" '
    [[{
      id:141,user:{id:$id,login:$login},
      created_at:"2026-07-31T08:05:00Z",
      body:("Codex Review: Didn\u0027t find any major issues.\n\n**Reviewed commit:** `" + ($head[0:10]) + "`")
    }]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:16:00Z'
assert_status 2 indeterminate

echo "==> a newer adjudicated empty-body review is not blocked by an older clean review (harmon-devkit#1014 ruling 5)"
trigger_id=123
request_time='2026-07-31T08:00:00Z'
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" '
    [[
      {
        id:119,user:{id:$id,login:$login},
        submitted_at:"2026-07-31T08:00:02Z",commit_id:$head,
        body:"Codex Review: Didn\u0027t find any major issues."
      },
      {
        id:120,user:{id:$id,login:$login},
        submitted_at:"2026-07-31T08:00:04Z",commit_id:$head,body:""
      }
    ]]' >"${fixtures}/reviews.pages.json"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --argjson owner "$owner_id" \
    --arg head "$head_sha" '
    [[
      {
        id:88,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:03Z",updated_at:"2026-07-31T08:00:03Z",
        commit_id:$head,original_commit_id:$head,pull_request_review_id:120,
        body:"P2: consider hardening the retry path"
      },
      {
        id:89,user:{id:$owner,login:"repo-owner"},
        created_at:"2026-07-31T08:00:30Z",updated_at:"2026-07-31T08:00:30Z",
        author_association:"OWNER",in_reply_to_id:88,
        body:"Declined: the retry path is bounded by the attempt deadline."
      }
    ]]' >"${fixtures}/inline.pages.json"
run_check '2026-07-31T08:16:00Z'
assert_status 0 clean
assert_accepted review 120

echo "==> a Reviewed-commit top-level comment without a numeric id fails closed (harmon-devkit#1014 ruling 6)"
trigger_id=123
request_time='2026-07-31T08:00:00Z'
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" '
    [[{
      user:{id:$id,login:$login},
      created_at:"2026-07-31T08:05:00Z",
      body:("Codex Review: Didn\u0027t find any major issues.\n\n**Reviewed commit:** `" + ($head[0:10]) + "`")
    }]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:16:00Z'
assert_status 2 indeterminate

echo "==> pending window uses the attached request clock"
request_time='2026-07-31T08:01:01Z'
write_defaults
rm -f "$state" "${state%.json}.spend.json"
"$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 >/dev/null
jq '.reserved_at = "2026-07-31T08:00:00Z"' "$state" >"${state}.next"
mv "${state}.next" "$state"
"$helper" attach --state "$state" --trigger-id "$trigger_id" >/dev/null
run_check '2026-07-31T08:01:02Z'
assert_status 11 pending

echo "==> an existing state lock serializes reservations"
write_defaults
rm -f "$state" "${state%.json}.spend.json"
mkdir "${state}.lock"
printf '%s\n' "$$" >"${state}.lock/pid"
set +e
locked_out="$("$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 2>&1)"
locked_rc=$?
set -e
rm -f "${state}.lock/pid"
rmdir "${state}.lock"
[ "$locked_rc" -eq 2 ] ||
    fail "locked reservation should fail closed: $locked_out"
grep -Fq "lock-held: holder_pid=$$ age=" <<<"$locked_out" ||
    fail "live-lock refusal did not identify its holder: $locked_out"

echo "==> every existing lock is held and never auto-reclaimed"
write_defaults
rm -f "$state" "${state%.json}.spend.json"
mkdir "${state}.lock"
printf '%s\n' 99999999 >"${state}.lock/pid"
set +e
held_out="$("$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 2>&1)"
held_rc=$?
set -e
[ "$held_rc" -eq 2 ] ||
    fail "existing lock should fail closed: $held_out"
grep -Fq "lock-held: holder_pid=99999999 age=" <<<"$held_out" ||
    fail "held lock did not report its PID and age: $held_out"
[ -f "${state}.lock/pid" ] ||
    fail "held lock was modified by an automatic recovery path"

echo "==> --break-lock is not an accepted option"
set +e
break_out="$("$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 --break-lock 2>&1)"
break_rc=$?
set -e
[ "$break_rc" -eq 2 ] || fail "deleted --break-lock option was accepted: $break_out"
[ -f "${state}.lock/pid" ] || fail "unknown option changed the held lock"
rm -f "${state}.lock/pid"
rmdir "${state}.lock"

echo "==> state lock serializes checks with reservations"
new_cycle
mkdir "${state}.lock"
printf '%s\n' "$$" >"${state}.lock/pid"
set +e
locked_check_out="$("$helper" check \
    --state "$state" --actor-id "$actor_id" \
    --actor-login "$actor_login" --timeout-min 15 \
    --now '2026-07-31T08:01:00Z' 2>&1)"
locked_check_rc=$?
set -e
rm -f "${state}.lock/pid"
rmdir "${state}.lock"
[ "$locked_check_rc" -eq 2 ] ||
    fail "locked check should fail closed: $locked_check_out"

echo "==> #1913: checker reserve handles lock release during contention without leaking lock"
write_defaults
contention_state="${test_tmp}/contention_state.json"
rm -f "${test_tmp}/mkdir_lock_failed"
write_mkdir_shim
set +e
export STUB_MKDIR_FAIL_LOCK_ONCE=1
export STUB_MKDIR_FAIL_LOCK_ONCE_MARKER="${test_tmp}/mkdir_lock_failed"
inacc_contention_out="$("$helper" reserve \
    --state "$contention_state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 2>&1)"
inacc_contention_rc=$?
unset STUB_MKDIR_FAIL_LOCK_ONCE STUB_MKDIR_FAIL_LOCK_ONCE_MARKER
set -e
rm -f "${bin_dir}/mkdir" "${test_tmp}/mkdir_lock_failed"
[ "$inacc_contention_rc" -eq 2 ] || fail "checker contention should fail closed: $inacc_contention_out"
[ ! -d "${contention_state}.lock" ] || fail "checker contention leaked lock directory: $inacc_contention_out"
grep -Fq "lock-inaccessible: path=${contention_state}.lock error_class=unknown" <<<"$inacc_contention_out" ||
    fail "checker contention did not report lock-inaccessible error_class=unknown: $inacc_contention_out"
grep -Fq "inspect path and permissions" <<<"$inacc_contention_out" ||
    fail "checker contention did not print escalation guidance: $inacc_contention_out"

echo "==> #1913: checker reserve reports not-a-directory for regular file at lock path"
notadir_state="${test_tmp}/notadir_state.json"
touch "${notadir_state}.lock"
set +e
inacc_notadir_out="$("$helper" reserve \
    --state "$notadir_state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 2>&1)"
inacc_notadir_rc=$?
set -e
rm -f "${notadir_state}.lock"
[ "$inacc_notadir_rc" -eq 2 ] || fail "checker not-a-directory should fail closed: $inacc_notadir_out"
grep -Fq "lock-inaccessible: path=${notadir_state}.lock error_class=not-a-directory" <<<"$inacc_notadir_out" ||
    fail "checker did not report not-a-directory: $inacc_notadir_out"
grep -Fq "inspect path and permissions" <<<"$inacc_notadir_out" ||
    fail "checker did not print escalation guidance: $inacc_notadir_out"

echo "==> #1913: checker reserve path containing 'permission' does not misclassify"
perm_checker_dir="${test_tmp}/permission-checker-service"
mkdir -p "$perm_checker_dir"
perm_checker_state="${perm_checker_dir}/state.json"
touch "${perm_checker_state}.lock"
set +e
inacc_permpath_out="$("$helper" reserve \
    --state "$perm_checker_state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 2>&1)"
inacc_permpath_rc=$?
set -e
rm -f "${perm_checker_state}.lock"
rm -rf "$perm_checker_dir"
[ "$inacc_permpath_rc" -eq 2 ] || fail "checker permission-path should fail closed: $inacc_permpath_out"
grep -Fq "lock-inaccessible: path=${perm_checker_state}.lock error_class=not-a-directory" <<<"$inacc_permpath_out" ||
    fail "checker permission-path misclassified: $inacc_permpath_out"
! grep -Fq "error_class=permission" <<<"$inacc_permpath_out" ||
    fail "checker permission-path reported error_class=permission: $inacc_permpath_out"

if [ "$(id -u)" -ne 0 ]; then
    echo "==> #1913: checker reserve path containing 'read-only' does not misclassify"
    ro_checker_dir="${test_tmp}/read-only-mirror"
    mkdir -p "$ro_checker_dir"
    ro_checker_state="${ro_checker_dir}/state.json"
    chmod 0555 "$ro_checker_dir"
    set +e
    inacc_ropath_out="$("$helper" reserve \
        --state "$ro_checker_state" --repo example/repo --pr 493 \
        --head "$head_sha" --attempt 1 2>&1)"
    inacc_ropath_rc=$?
    set -e
    chmod 0755 "$ro_checker_dir"
    rm -rf "$ro_checker_dir"
    [ "$inacc_ropath_rc" -eq 2 ] || fail "checker read-only-path should fail closed: $inacc_ropath_out"
    grep -Fq "lock-inaccessible: path=${ro_checker_state}.lock error_class=not-writable" <<<"$inacc_ropath_out" ||
        fail "checker read-only-path misclassified: $inacc_ropath_out"
    ! grep -Fq "error_class=read-only" <<<"$inacc_ropath_out" ||
        fail "checker read-only-path reported error_class=read-only: $inacc_ropath_out"

    echo "==> #1913: inaccessible state lock directory reports lock-inaccessible with not-writable"
    unwritable_dir="${test_tmp}/unwritable_parent"
    mkdir -p "$unwritable_dir"
    unwritable_state="${unwritable_dir}/state.json"
    chmod 0555 "$unwritable_dir"
    set +e
    inacc_perm_out="$("$helper" reserve \
        --state "$unwritable_state" --repo example/repo --pr 493 \
        --head "$head_sha" --attempt 1 2>&1)"
    inacc_perm_rc=$?
    set -e
    chmod 0755 "$unwritable_dir"
    rm -rf "$unwritable_dir"
    [ "$inacc_perm_rc" -eq 2 ] || fail "inaccessible lock (not-writable) should fail closed: $inacc_perm_out"
    grep -Fq "lock-inaccessible: path=${unwritable_state}.lock error_class=not-writable" <<<"$inacc_perm_out" ||
        fail "unwritable parent did not report lock-inaccessible with not-writable: $inacc_perm_out"
    grep -Fq "inspect path and permissions" <<<"$inacc_perm_out" ||
        fail "lock-inaccessible did not print escalation guidance: $inacc_perm_out"
    ! grep -Fq "lock-held" <<<"$inacc_perm_out" ||
        fail "inaccessible lock reported lock-held: $inacc_perm_out"
fi

echo "==> #1913: missing-parent reports error_class=missing-parent and keeps parent creation error"
missing_parent_base="${test_tmp}/missing_parent_target"
mkdir -p "$missing_parent_base"
missing_parent_dir="${missing_parent_base}/child_state_dir"
missing_parent_state="${missing_parent_dir}/state.json"
write_mkdir_shim
set +e
export STUB_MKDIR_FAIL_PATH="$missing_parent_dir"
inacc_missing_out="$("$helper" reserve \
    --state "$missing_parent_state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 2>&1)"
inacc_missing_rc=$?
unset STUB_MKDIR_FAIL_PATH
set -e
rm -f "${bin_dir}/mkdir"
rm -rf "$missing_parent_base"
[ "$inacc_missing_rc" -eq 2 ] || fail "inaccessible lock (missing-parent) should fail closed: $inacc_missing_out"
grep -Fq "lock-inaccessible: path=${missing_parent_state}.lock error_class=missing-parent" <<<"$inacc_missing_out" ||
    fail "missing parent did not report lock-inaccessible with missing-parent: $inacc_missing_out"
grep -Fq "Operation not permitted" <<<"$inacc_missing_out" ||
    fail "missing parent did not preserve parent creation error: $inacc_missing_out"
grep -Fq "inspect path and permissions" <<<"$inacc_missing_out" ||
    fail "lock-inaccessible did not print escalation guidance: $inacc_missing_out"
! grep -Fq "lock-held" <<<"$inacc_missing_out" ||
    fail "inaccessible lock reported lock-held: $inacc_missing_out"

echo "==> harmon-devkit#508: a transient evidence-read failure is its own result, inside or outside the window"
trigger_id=123
request_time='2026-07-31T08:00:00Z'
new_cycle
printf '%s\n' '/reviews' >"${fixtures}/fail-endpoint"
# This case previously expected `pending` then `retry`, which is precisely the
# conflation harmon-devkit#508 reported: a failed READ said nothing about the
# reviewer, yet once `now - requested_at` exceeded the window — always true for
# a gate re-checking a long-settled cycle — one flaky GitHub read turned an
# adjudicated-clean cycle into a hard `codex-not-clean`. The read failure is
# now its own status and exit code, and it is deliberately NOT bounded by the
# attempt window: the same answer before and after it elapses, because the
# window measures the reviewer and this result is not about the reviewer.
run_check '2026-07-31T08:01:00Z'
assert_status 16 transient-read
grep -Fq 'cannot fetch paginated PR reviews' <<<"$check_out" ||
    fail "the transient read failure did not name what it could not read: $check_out"
run_check '2026-07-31T08:16:00Z'
assert_status 16 transient-read
printf '%s' "$check_out" | jq -e '.detail | test("window elapsed") | not' >/dev/null ||
    fail "a read failure must never be reported as an elapsed reviewer window: $check_out"

echo "==> harmon-devkit#508: an adjudicated-clean cycle plus one failing read past the window is not a retry"
# The exact scenario from the issue: state that a direct `check` reports clean,
# re-checked well after the window by a gate, with one endpoint failing. Before
# the fix this returned 12 (retry) and the gate rendered it `codex-not-clean`.
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    '[[
      {
        id:9411,user:{id:$id,login:$login},
        content:"+1",created_at:"2026-07-31T08:00:30Z"
      }
    ]]' >"${fixtures}/reactions.pages.json"
run_check '2026-07-31T09:30:00Z'
assert_status 0 clean
assert_accepted reaction 9411
printf '%s\n' '/pulls/493/comments' >"${fixtures}/fail-endpoint"
run_check '2026-07-31T09:30:00Z'
assert_status 16 transient-read
rm -f "${fixtures}/fail-endpoint"

echo "==> a post-window evidence fetch keeps an independent normal request budget"
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    '[[
      {
        id:9300,
        user:{id:$id,login:$login},
        content:"+1",created_at:"2026-07-31T08:00:01Z"
      }
    ]]' >"${fixtures}/reactions.pages.json"
printf '%s\n' '/reviews' >"${fixtures}/slow-endpoint"
: >"$timeout_args_log"
export TIMEOUT_ARGS_LOG="$timeout_args_log"
run_check '2026-07-31T08:01:00Z'
unset TIMEOUT_ARGS_LOG
assert_status 0 clean
assert_accepted reaction 9300
reviews_budget="$(grep 'reviews?per_page=100' "$timeout_args_log" | awk '{print $3}')"
[ "$reviews_budget" = "60" ] ||
    fail "post-window reviews fetch did not receive its independent normal budget: '$reviews_budget' ($timeout_args_log: $(cat "$timeout_args_log"))"

echo "==> API budget uses the attached request clock"
local_time="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
request_time=$local_time
new_cycle
printf '%s\n' '/reviews' >"${fixtures}/slow-endpoint"
start_seconds=$SECONDS
run_check "$local_time"
elapsed_seconds=$((SECONDS - start_seconds))
assert_status 11 pending
# Behavioral signal, not timing: here the reservation clock is "now", so
# `remaining` stays large and call_timeout is the flat 60s ceiling — this
# call is meant to run the /reviews sleep-5 fixture to completion rather than
# being cut short. When it does, `fetch_evidence` falls all the way through
# empty reactions/comments/reviews/inline to the terminal
# `bounded_wait "no terminal current-head evidence yet"`. If the local vs.
# GitHub-clock precedence regressed and the budget was wrongly shortened
# instead (as in the case above), the reviews fetch would be killed early and
# emit `bounded_wait "cannot fetch paginated PR reviews"` — same `pending`
# status (11), but a different, checkable detail. Assert on that directly:
# it is immune to scheduler noise in a way wall-clock timing is not.
detail="$(printf '%s' "$check_out" | jq -r '.detail' 2>/dev/null || true)"
[ "$detail" = "no terminal current-head evidence yet" ] ||
    fail "reviews fetch did not run to completion under the local budget: $check_out"
# Lower bound: proves the sleep-5 fixture actually took real time rather than
# being short-circuited by a clock bug that mistakes GitHub's returned time
# for the local reservation clock (which would yield a ~1s call_timeout as in
# the case above and return almost instantly). Load only ever makes this
# slower, never faster, so contention cannot produce a false failure here —
# it is load-immune and needs no widening. Kept alongside the detail
# assertion above as a second, independent confirmation of the same "the
# call actually ran" fact.
[ "$elapsed_seconds" -ge 4 ] ||
    fail "GitHub time incorrectly shortened the local API budget (${elapsed_seconds}s)"
# Deliberately NO post-return upper bound here (or anywhere in this file):
# in this fixture the /reviews call can never take longer than its hardcoded
# 5s sleep regardless of whether call_timeout is computed correctly,
# generously, or even unboundedly large — so no regression in this helper
# can make elapsed here differ behaviorally; a "runs forever" bug is simply
# not representable by a fixture that always returns after 5s. A wall-clock
# ceiling here can only ever measure how long the PARENT shell (this test
# script) went unscheduled, not the helper's own budget: the child process
# can complete correctly, on time, under its own 1s/60s limits, while the
# calling shell itself sits off-CPU past any ceiling we'd pick, and
# `$SECONDS` counts that time too. That is the literal devkit#308 failure —
# two `task verify` invocations racing for CPU pushed elapsed to 938s while
# the call was correctly bounded the entire time — and it recurred at the
# previous 60s ceiling for the identical reason a wider number can't fix: the
# parent-scheduling gap has no finite bound in principle. The behavioral
# detail assertion above (regression signal) plus the `-ge 4` lower bound
# (load-immune, "the call actually ran") already prove everything a
# wall-clock check could, without ever being able to false-fail on scheduler
# noise. Real hang protection is the watchdog wrapped around run_check itself
# (see its definition): it bounds the whole invocation, including any
# parent-scheduling delay, and fails loudly with its own message instead of
# silently blowing a per-case budget.
request_time='2026-07-31T08:00:00Z'

echo "==> unexpected actor identity is indeterminate"
new_cycle
jq -cn \
    --arg login "$actor_login" \
    '[[
      {
        user:{id:999,login:$login},
        content:"+1",created_at:"2026-07-31T08:00:01Z"
      }
    ]]' >"${fixtures}/reactions.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 2 indeterminate

echo "==> malformed paginated evidence is indeterminate"
new_cycle
printf '%s\n' '{"not":"pages"}' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 2 indeterminate

echo "==> changed head invalidates all evidence"
new_cycle
printf '%040d\n' 0 >"${fixtures}/head"
run_check '2026-07-31T08:01:00Z'
assert_status 2 head-changed

# ── externally closed/merged PRs are terminal, not transient ───────────────
# (harmon-devkit#389)
#
# provider_head used to pipe the fetch into `jq 'select(.state == "OPEN")'`,
# so "the PR merged mid-cycle" exited identically to "the fetch failed" and
# `check` routed a dead PR to bounded_wait — polling out the remaining window
# on a PR that no longer needed shepherding.

echo "==> an externally merged PR is terminal for check, not a bounded wait"
new_cycle
printf '%s\n' MERGED >"${fixtures}/pr-state-493"
run_check '2026-07-31T08:01:00Z'
assert_status 14 pr-not-open
detail="$(printf '%s' "$check_out" | jq -r '.detail' 2>/dev/null || true)"
case "$detail" in
*MERGED*) ;;
*) fail "pr-not-open detail should name the reported PR state: $check_out" ;;
esac

echo "==> an externally closed PR is terminal for check"
new_cycle
printf '%s\n' CLOSED >"${fixtures}/pr-state-493"
run_check '2026-07-31T08:01:00Z'
assert_status 14 pr-not-open

echo "==> a PR-view fetch failure is a transient read, never the PR-not-open terminal"
# The regression guard for the other half of the harmon-devkit#389 split: a
# fetch that FAILS (rather than answering with a non-open state) must never
# surface as exit 14, which is terminal for the whole stage. It used to be
# reported as `pending` inside the window; harmon-devkit#508 moved every
# evidence-read failure to its own status and exit, so the guard now asserts
# that — still emphatically not 14, which is what this case exists to protect.
new_cycle
: >"${fixtures}/fail-pr-493"
run_check '2026-07-31T08:01:00Z'
assert_status 16 transient-read
[ "$check_rc" -ne 14 ] ||
    fail "a failed PR fetch must never be the PR-not-open terminal: $check_out"
rm -f "${fixtures}/fail-pr-493"

echo "==> reserve refuses a PR that is no longer open, naming the state"
write_defaults
rm -f "$state" "${state%.json}.spend.json"
printf '%s\n' MERGED >"${fixtures}/pr-state-493"
set +e
closed_reserve_out="$("$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 2>&1)"
closed_reserve_rc=$?
set -e
[ "$closed_reserve_rc" -eq 2 ] ||
    fail "reserve on a merged PR should fail closed: $closed_reserve_out"
case "$closed_reserve_out" in
*MERGED*) ;;
*) fail "reserve's refusal should name the PR state, not a generic fetch failure: $closed_reserve_out" ;;
esac
[ ! -f "$state" ] ||
    fail "reserve on a merged PR must not create state"

echo "==> attach refuses a PR that closed after reservation, naming the state"
write_defaults
rm -f "$state" "${state%.json}.spend.json"
"$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 >/dev/null
printf '%s\n' CLOSED >"${fixtures}/pr-state-493"
set +e
closed_attach_out="$("$helper" attach \
    --state "$state" --trigger-id "$trigger_id" 2>&1)"
closed_attach_rc=$?
set -e
[ "$closed_attach_rc" -eq 2 ] ||
    fail "attach on a closed PR should fail closed: $closed_attach_out"
case "$closed_attach_out" in
*CLOSED*) ;;
*) fail "attach's refusal should name the PR state, not a generic fetch failure: $closed_attach_out" ;;
esac
[ "$(jq -r '.phase' "$state")" = "reserved" ] ||
    fail "a refused attach must not mutate the reservation: $(jq -c . "$state")"

echo "==> a resumed attach refuses a PR that closed after attachment"
# The attached fast path used to answer from local state before the liveness
# re-check ran, so a resumed attach on a dead PR reported success. The fast
# path may only answer for a PR still open on the reserved head.
write_defaults
rm -f "$state" "${fixtures}/pr-state-493"
"$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 >/dev/null
"$helper" attach --state "$state" --trigger-id "$trigger_id" >/dev/null
printf '%s\n' MERGED >"${fixtures}/pr-state-493"
set +e
resumed_attach_out="$("$helper" attach \
    --state "$state" --trigger-id "$trigger_id" 2>&1)"
resumed_attach_rc=$?
set -e
[ "$resumed_attach_rc" -eq 2 ] ||
    fail "a resumed attach on a merged PR must fail closed: $resumed_attach_out"
case "$resumed_attach_out" in
*MERGED*) ;;
*) fail "the resumed refusal should name the PR state: $resumed_attach_out" ;;
esac
[ "$(jq -r '.phase' "$state")" = "attached" ] ||
    fail "a refused resumed attach must not mutate attached state: $(jq -c . "$state")"

echo "==> a resumed attach on a still-open PR stays idempotent"
rm -f "${fixtures}/pr-state-493"
"$helper" attach --state "$state" --trigger-id "$trigger_id" >/dev/null ||
    fail "an idempotent re-attach on an open PR must still succeed"
[ "$(jq -r '.trigger_comment_id' "$state")" = "$trigger_id" ] ||
    fail "idempotent re-attach must keep the trigger id"

echo "==> a delayed previous-head Reviewed commit is ignored"
new_cycle
old_head="$(git rev-parse HEAD^)"
bad_prefix="${old_head:0:10}"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "$bad_prefix" \
    '[[
      {
        id:101,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:02Z",
        body:("Codex Review: no major issues\n\n**Reviewed commit:** `" + $prefix + "`")
      }
    ]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 11 pending

echo "==> an unresolvable clearly stale Reviewed commit prefix is ignored"
new_cycle
bad_prefix=deadbeef00
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "$bad_prefix" \
    '[[
      {
        id:102,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:02Z",
        body:("Codex Review: no major issues\n\n**Reviewed commit:** `" + $prefix + "`")
      }
    ]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 11 pending

echo "==> GitHub must resolve a matching prefix to the current head"
new_cycle
prefix="${head_sha:0:10}"
old_head="$(git rev-parse HEAD^)"
printf '%s\n' "$old_head" >"${fixtures}/resolved-head"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "$prefix" \
    '[[
      {
        id:103,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:02Z",
        body:("Codex Review: Didn\u0027t find any major issues.\n\n**Reviewed commit:** `" +
          $prefix + "`")
      }
    ]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 2 indeterminate

# ── reap: the other half of the state lifecycle ────────────────────────────
#
# `reserve` is the only thing that creates state and, until `reap`, nothing
# removed it. A shepherded PR is still open when its session stops, so a cycle
# can never reap its own state — every case below is therefore a LATER sweep
# observing a PR that has since closed, which is the only way state is ever
# collected.

reap_root="${test_tmp}/reap-root"
reap_out=

seed_state() {
    seed_slug=$1
    seed_pr=$2
    rm -f "${fixtures}/pr-state-${seed_pr}" "${fixtures}/fail-pr-${seed_pr}"
    "$helper" reserve \
        --state "${reap_root}/${seed_slug}/${seed_pr}.json" \
        --repo "$seed_slug" --pr "$seed_pr" \
        --head "$head_sha" --attempt 1 >/dev/null
}

run_reap() {
    reap_target=$1
    shift
    set +e
    reap_out="$("$watchdog_bin" -k 5 "$watchdog_sec" "$helper" reap \
        --root "$reap_target" "$@" 2>&1)"
    reap_rc=$?
    set -e
    check_watchdog "$reap_rc" run_reap "$reap_out"
}

assert_reap() {
    reap_actual="$(printf '%s' "$reap_out" | jq -r "$1" 2>/dev/null || true)"
    [ "$reap_actual" = "$2" ] ||
        fail "reap: expected ($1) = '$2', got '$reap_actual': $reap_out"
}

echo "==> reap collects merged and closed PRs and keeps open ones"
write_defaults
rm -rf "$reap_root"
seed_state example/alpha 11
seed_state example/beta 22
seed_state example/gamma 33
printf '%s\n' MERGED >"${fixtures}/pr-state-11"
printf '%s\n' CLOSED >"${fixtures}/pr-state-22"
run_reap "$reap_root"
[ "$reap_rc" -eq 0 ] || fail "reap exited $reap_rc: $reap_out"
assert_reap '.status' swept
assert_reap '.scanned' 3
assert_reap '.reaped' 2
assert_reap '.kept' 1
assert_reap '.skipped' 0
[ ! -f "${reap_root}/example/alpha/11.json" ] || fail "merged state survived"
[ ! -f "${reap_root}/example/beta/22.json" ] || fail "closed state survived"
[ -f "${reap_root}/example/gamma/33.json" ] || fail "open state was reaped"
assert_reap '[.entries[] | select(.pr == 33) | .action] | first' kept
# The emptied directory is left in place on purpose. Pruning it raced
# `acquire_state_lock`, whose `mkdir -p "$parent"` and `mkdir "$lock_dir"` are
# not atomic — an rmdir between them fails a concurrent reservation for a
# DIFFERENT PR with a "locked by another shepherd" error naming no real lock.
[ -d "${reap_root}/example/alpha" ] ||
    fail "reap pruned an emptied directory — that races a concurrent reserve"

echo "==> a reservation still works in a directory the sweep just emptied"
write_defaults
rm -rf "$reap_root"
seed_state example/alpha 11
printf '%s\n' MERGED >"${fixtures}/pr-state-11"
run_reap "$reap_root"
assert_reap '.reaped' 1
# The concurrent case this guards cannot be scheduled deterministically, so pin
# the property instead: the repo directory outlives the sweep, and reserving a
# DIFFERENT PR in it succeeds. When reap pruned the directory, an interleaved
# reserve died with "state is locked by another shepherd" over a lock that
# never existed.
"$helper" reserve --state "${reap_root}/example/alpha/44.json" \
    --repo example/alpha --pr 44 --head "$head_sha" --attempt 1 >/dev/null ||
    fail "reserve failed in a directory the sweep had emptied"
[ -f "${reap_root}/example/alpha/44.json" ] ||
    fail "reserve wrote no state after a sweep emptied its directory"

echo "==> an unreadable PR state keeps its file rather than deleting it"
write_defaults
rm -rf "$reap_root"
seed_state example/alpha 11
: >"${fixtures}/fail-pr-11"
run_reap "$reap_root"
[ "$reap_rc" -eq 0 ] || fail "reap exited $reap_rc: $reap_out"
assert_reap '.reaped' 0
assert_reap '.kept' 1
assert_reap '[.entries[] | .detail] | first' "PR state is unreadable"
[ -f "${reap_root}/example/alpha/11.json" ] ||
    fail "unreadable PR state was deleted — it must be kept"

echo "==> reap keeps an unreadable entry when the local PR base is unavailable"
write_defaults
rm -rf "$reap_root"
seed_state example/alpha 11
printf '%s\n' ffffffffffffffffffffffffffffffffffffffff >"${fixtures}/base-head"
: >"${fixtures}/fail-pr-11"
run_reap "$reap_root"
[ "$reap_rc" -eq 0 ] ||
    fail "an unavailable base aborted reap with exit $reap_rc: $reap_out"
assert_reap '.reaped' 0
assert_reap '.kept' 1
assert_reap '[.entries[] | .detail] | first' "PR state is unreadable"
[ -f "${reap_root}/example/alpha/11.json" ] ||
    fail "reap deleted the entry it could not read"

echo "==> an unrecognized PR state keeps its file"
write_defaults
rm -rf "$reap_root"
seed_state example/alpha 11
printf '%s\n' WITHDRAWN >"${fixtures}/pr-state-11"
run_reap "$reap_root"
assert_reap '.reaped' 0
assert_reap '.kept' 1
[ -f "${reap_root}/example/alpha/11.json" ] ||
    fail "an unrecognized PR state was treated as closed"

echo "==> a file reap cannot identify is skipped, never deleted"
write_defaults
rm -rf "$reap_root"
mkdir -p "${reap_root}/example/alpha"
printf '%s\n' 'not json at all' >"${reap_root}/example/alpha/11.json"
run_reap "$reap_root"
[ "$reap_rc" -eq 0 ] || fail "reap exited $reap_rc: $reap_out"
assert_reap '.skipped' 1
assert_reap '.reaped' 0
[ -f "${reap_root}/example/alpha/11.json" ] ||
    fail "an unidentifiable file was deleted"
if grep -Fq 'pr view' "$log"; then
    fail "reap queried GitHub for a file it could not identify"
fi

echo "==> state whose contents disagree with its path is skipped"
write_defaults
rm -rf "$reap_root"
seed_state example/alpha 11
printf '%s\n' MERGED >"${fixtures}/pr-state-11"
mkdir -p "${reap_root}/example/impostor"
mv "${reap_root}/example/alpha/11.json" "${reap_root}/example/impostor/11.json"
run_reap "$reap_root"
assert_reap '.skipped' 1
assert_reap '.reaped' 0
[ -f "${reap_root}/example/impostor/11.json" ] ||
    fail "a relocated state file was deleted on the strength of its contents"

echo "==> state naming a malformed repo is skipped without querying GitHub"
write_defaults
rm -rf "$reap_root"
seed_state example/alpha 11
# Schema-valid — .repo is still a string — but not a repository slug. The
# schema check cannot catch this, and both fields become `gh` arguments.
jq '.repo = "not-a-slug"' "${reap_root}/example/alpha/11.json" \
    >"${reap_root}/example/alpha/11.json.next"
mv "${reap_root}/example/alpha/11.json.next" "${reap_root}/example/alpha/11.json"
: >"$log"
run_reap "$reap_root"
[ "$reap_rc" -eq 0 ] || fail "reap exited $reap_rc: $reap_out"
assert_reap '.skipped' 1
assert_reap '.reaped' 0
[ -f "${reap_root}/example/alpha/11.json" ] || fail "a malformed slug was deleted"
if grep -Fq 'pr view' "$log"; then
    fail "reap queried GitHub with a malformed repository slug"
fi

echo "==> an open PR's lock is never taken, so a live cycle is not disturbed"
write_defaults
rm -rf "$reap_root"
seed_state example/alpha 11
# PR 11 stays OPEN and a live shepherd holds its lock. Reaping must not contend
# for that lock at all: `acquire_state_lock` is a bare `mkdir` that dies on
# contention with no retry, so a sweep holding it across a `gh pr view` sends a
# correct session for a DIFFERENT PR to maintainer reconciliation on exit 2.
# The discriminator is `kept`, not `skipped` — skipped would mean the sweep
# tried the lock and lost, which is the behaviour being fixed.
mkdir "${reap_root}/example/alpha/11.json.lock"
run_reap "$reap_root"
[ "$reap_rc" -eq 0 ] || fail "reap exited $reap_rc: $reap_out"
assert_reap '.kept' 1
assert_reap '.skipped' 0
assert_reap '[.entries[] | .detail] | first' "PR is still open"
[ -d "${reap_root}/example/alpha/11.json.lock" ] ||
    fail "reap released a lock it does not own"
rmdir "${reap_root}/example/alpha/11.json.lock"

echo "==> a locked state file is skipped and does not abort the sweep"
write_defaults
rm -rf "$reap_root"
seed_state example/alpha 11
seed_state example/beta 22
printf '%s\n' MERGED >"${fixtures}/pr-state-11"
printf '%s\n' MERGED >"${fixtures}/pr-state-22"
mkdir "${reap_root}/example/alpha/11.json.lock"
run_reap "$reap_root"
[ "$reap_rc" -eq 0 ] || fail "a locked entry aborted the sweep: $reap_out"
assert_reap '.skipped' 1
assert_reap '.reaped' 1
[ -f "${reap_root}/example/alpha/11.json" ] ||
    fail "state locked by a live shepherd was deleted"
[ ! -f "${reap_root}/example/beta/22.json" ] ||
    fail "one locked entry stopped the rest of the sweep"
assert_reap '[.entries[] | select(.repo == "example/alpha") | .detail] | first | test("^lock-held: holder_pid=")' "true"
rmdir "${reap_root}/example/alpha/11.json.lock"

echo "==> #1913: reap distinguishes held lock from inaccessible lock directory"
write_defaults
rm -rf "$reap_root"
seed_state example/alpha 11
printf '%s\n' MERGED >"${fixtures}/pr-state-11"
touch "${reap_root}/example/alpha/11.json.lock"
run_reap "$reap_root"
[ "$reap_rc" -eq 0 ] || fail "reap with inaccessible lock exited $reap_rc: $reap_out"
assert_reap '.skipped' 1
assert_reap '.reaped' 0
! grep -Fq "state is locked by another shepherd" <<<"$reap_out" ||
    fail "reap reported 'state is locked by another shepherd' for inaccessible lock: $reap_out"
grep -Fq "lock-inaccessible: path=${reap_root}/example/alpha/11.json.lock error_class=not-a-directory" <<<"$reap_out" ||
    fail "reap did not report lock-inaccessible diagnosis: $reap_out"
grep -Fq "inspect path and permissions" <<<"$reap_out" ||
    fail "reap did not print escalation guidance: $reap_out"
rm -f "${reap_root}/example/alpha/11.json.lock"

echo "==> non-state siblings are left alone"
write_defaults
rm -rf "$reap_root"
seed_state example/alpha 11
printf '%s\n' MERGED >"${fixtures}/pr-state-11"
printf '%s\n' 'leftover' >"${reap_root}/example/alpha/11.json.tmp.abcdef"
run_reap "$reap_root"
assert_reap '.scanned' 1
assert_reap '.reaped' 1
[ -f "${reap_root}/example/alpha/11.json.tmp.abcdef" ] ||
    fail "reap deleted a file outside the layout reserve writes"

echo "==> a stalled sweep is bounded and keeps what it never examined"
write_defaults
rm -rf "$reap_root"
seed_state example/alpha 11
seed_state example/beta 22
printf '%s\n' MERGED >"${fixtures}/pr-state-11"
printf '%s\n' MERGED >"${fixtures}/pr-state-22"
# Every pr view now stalls past the whole-sweep budget. Reaping runs ahead of
# the work that matters, so it must give up rather than spend one timeout per
# entry — and giving up means KEEPING, never deleting on an answer it lacks.
: >"${fixtures}/slow-pr"
# harmon-devkit#1705: the sweep's `date -u +%s` reads a fixture clock that
# only a bounded gh call advances (by its budget, in the timeout shim), so
# which deadline fires first is decided by the fixture, not by scheduling:
# the first entry is examined at the start (a 1s call budget, really killed),
# and that call leaves the second past the deadline. Any other date format is
# the real one.
real_date_bin="$(command -v date)"
printf '%s\n' 1700000000 >"${fixtures}/clock"
cat >"${bin_dir}/date" <<SHIM
#!/usr/bin/env bash
if [ "\$*" = '-u +%s' ] && [ -f "\$GH_FIXTURES/clock" ]; then exec cat "\$GH_FIXTURES/clock"; fi
exec "$real_date_bin" "\$@"
SHIM
chmod +x "${bin_dir}/date"
run_reap "$reap_root" --budget-sec 1
reap_clock="$(cat "${fixtures}/clock")"
rm -f "${bin_dir}/date" "${fixtures}/clock"
# Exactly one bounded call, of a 1s budget: a clock that never advanced would
# leave the second entry examined instead of cut off.
[ "$reap_clock" = 1700000001 ] ||
    fail "the stalled sweep's fixture clock read '$reap_clock', expected one 1s call: $reap_out"
[ "$reap_rc" -eq 0 ] || fail "a stalled sweep exited $reap_rc: $reap_out"
assert_reap '.scanned' 2
# These are the regression signal, not a wall-clock bound. With
# --budget-sec 1 the whole-sweep deadline expires almost immediately, so only
# the first entry's pr-view call is even attempted (at a ~1s call_timeout)
# before the second is fast-pathed as "kept" without a call at all. If that
# per-entry budget regressed back to the flat 60s ceiling instead, BOTH
# stalled pr-view calls (each fixture-capped at 5s, well under 60s) would
# complete normally and return their real MERGED state — and a completed
# MERGED lookup gets REAPED, not kept. A regressed budget therefore flips
# `.reaped`/`.kept` and deletes the state files below; a wall-clock bound
# adds nothing that these don't already prove deterministically, at any
# speed. The "budget exhausted" detail is the same signal from a different
# angle: it can only appear on an entry the budget check actually cut off.
assert_reap '.reaped' 0
assert_reap '.kept' 2
[ -f "${reap_root}/example/alpha/11.json" ] || fail "a stalled sweep deleted state"
[ -f "${reap_root}/example/beta/22.json" ] || fail "a stalled sweep deleted state"
printf '%s' "$reap_out" | jq -e \
    '[.entries[] | select(.detail | test("budget exhausted"))] | length == 1' \
    >/dev/null || fail "not exactly one entry reported the exhausted budget: $reap_out"
# No post-return wall-clock bound: it was never load-sensitive by accident,
# it was redundant with the assertions above from the start, and — same as
# the API-budget case — any real "ran forever" regression is not
# representable by a fixture whose pr-view stall is hardcoded to 5s anyway.
# The suite's own hang protection is the watchdog wrapped around run_reap
# itself (see its definition).

echo "==> reap rejects a non-numeric budget"
set +e
"$helper" reap --root "$reap_root" --budget-sec zero >/dev/null 2>&1
reap_rc=$?
set -e
[ "$reap_rc" -eq 2 ] || fail "a bad budget should exit 2, got $reap_rc"

echo "==> a checkout that has never shepherded sweeps cleanly"
write_defaults
run_reap "${test_tmp}/never-shepherded"
[ "$reap_rc" -eq 0 ] || fail "a missing state root is not a failure"
assert_reap '.scanned' 0
assert_reap '.reaped' 0

echo "==> reap requires a root"
set +e
"$helper" reap >/dev/null 2>&1
reap_rc=$?
set -e
[ "$reap_rc" -eq 2 ] || fail "reap without --root should exit 2, got $reap_rc"

echo "==> a persisted non-default timeout governs attempt 2's window (harmon-devkit#223)"
# `reserve`'s attempt-1-window check has no --now: it always compares against
# the real wall clock (see the existing "attempt 2 cannot be reserved before
# attempt 1 expires" case above), so this test has to use real relative
# timestamps rather than the fixture's fixed 2026-07-31 dates. jq's
# to/fromdateiso8601 keep the epoch math portable across BSD and GNU date.
epoch_now="$(date -u '+%s')"
iso_from_offset() { jq -nr --argjson e "$((epoch_now + $1))" '$e | todateiso8601'; }

trigger_id=123
request_time="$(iso_from_offset -300)"
write_defaults
rm -f "$state" "${state%.json}.spend.json"
"$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 --timeout-min 10 >/dev/null
[ "$(jq -r '.timeout_min' "$state")" = "10" ] ||
    fail "reserve did not persist a non-default --timeout-min"

# 5 minutes into a 10-minute persisted window: still short of either window,
# so attempt 2 must be refused regardless of which timeout is in force.
jq --arg reserved "$(iso_from_offset -300)" '.reserved_at = $reserved' \
    "$state" >"${state}.next"
mv "${state}.next" "$state"
"$helper" attach --state "$state" --trigger-id "$trigger_id" >/dev/null
set +e
early_attempt2_out="$("$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 2 2>&1)"
early_attempt2_rc=$?
set -e
[ "$early_attempt2_rc" -eq 2 ] ||
    fail "attempt 2 should still be refused before either window elapses: $early_attempt2_out"

# 11 minutes into a 10-minute persisted window: past the persisted timeout but
# short of the script's unmodified 15-minute default. Only a reserve that
# reads the persisted 10 minutes back out of state allows this — a reserve
# still enforcing the hardcoded default would refuse it for another 4 minutes,
# reproducing the #223 defect.
jq --arg requested "$(iso_from_offset -660)" '.requested_at = $requested' \
    "$state" >"${state}.next"
mv "${state}.next" "$state"
trigger_id=124
request_time="$(iso_from_offset 1)"
jq -cn \
    --argjson id "$trigger_id" \
    --arg created "$request_time" \
    '{
      id:$id,body:"@codex review",created_at:$created,
      issue_url:"https://api.github.com/repos/example/repo/issues/493"
    }' >"${fixtures}/trigger.json"
"$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 2 >/dev/null
[ "$(jq -r '.timeout_min' "$state")" = "10" ] ||
    fail "attempt-2 reservation did not carry the persisted timeout forward"
jq --arg reserved "$request_time" '.reserved_at = $reserved' \
    "$state" >"${state}.next"
mv "${state}.next" "$state"
"$helper" attach --state "$state" --trigger-id "$trigger_id" >/dev/null
printf '%s\n' '[[]]' >"${fixtures}/reactions.pages.json"
printf '%s\n' '[[]]' >"${fixtures}/comments.pages.json"
# `check` itself must also use the persisted 10-minute window (not the
# --now flag's proximity to the script's 15-minute default): 11 minutes after
# this attempt-2 reservation is past the persisted timeout.
check_now_epoch="$(jq -nr --arg t "$request_time" '$t | fromdateiso8601 + 660')"
run_check_no_timeout_flag "$(jq -nr --argjson e "$check_now_epoch" '$e | todateiso8601')"
assert_status 13 escalate

echo "==> check rejects an explicit --timeout-min that conflicts with the persisted value"
trigger_id=123
request_time='2026-07-31T08:00:00Z'
write_defaults
rm -f "$state" "${state%.json}.spend.json"
"$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 --timeout-min 10 >/dev/null
jq --arg reserved "$request_time" '.reserved_at = $reserved' \
    "$state" >"${state}.next"
mv "${state}.next" "$state"
"$helper" attach --state "$state" --trigger-id "$trigger_id" >/dev/null
set +e
conflicting_out="$("$helper" check \
    --state "$state" --actor-id "$actor_id" \
    --actor-login "$actor_login" --timeout-min 15 \
    --now '2026-07-31T08:01:00Z' 2>&1)"
conflicting_rc=$?
set -e
[ "$conflicting_rc" -eq 2 ] ||
    fail "a conflicting --timeout-min should fail closed: $conflicting_out"
grep -Fq '10' <<<"$conflicting_out" ||
    fail "conflict message did not name the persisted value: $conflicting_out"
grep -Fq '15' <<<"$conflicting_out" ||
    fail "conflict message did not name the requested value: $conflicting_out"

echo "==> a legacy state without timeout_min keeps the 15-minute default (no --timeout-min flag)"
trigger_id=123
request_time='2026-07-31T08:00:00Z'
new_cycle
# Simulate state written before harmon-devkit#223: no timeout_min field at all.
jq 'del(.timeout_min)' "$state" >"${state}.next"
mv "${state}.next" "$state"
# Deliberately flagless: run_check always passes --timeout-min 15, which
# would exercise explicit adoption (an explicit 15 that happens to match the
# default) rather than the true no-flag default-fallback path this test is
# named for. run_check_no_timeout_flag omits the flag entirely.
run_check_no_timeout_flag '2026-07-31T08:14:00Z'
assert_status 11 pending
run_check_no_timeout_flag '2026-07-31T08:16:00Z'
assert_status 12 retry
[ "$(jq -r '.timeout_min' "$state")" = "null" ] ||
    fail "the flagless default path must not persist a choice: $(jq -c . "$state")"

echo "==> the documented convention — bare reserve, then check --timeout-min N — adopts and persists N (harmon-devkit#223 challenge round 1)"
# `reserve` with no --timeout-min leaves the cycle's timeout undecided
# (timeout_min: null): no command has chosen one yet. The FIRST explicit
# --timeout-min any later command supplies for that undecided cycle adopts —
# this is the pre-existing documented convention (reserve, then `check
# --timeout-min N`), and it must keep working, not be read as a conflict
# against an implicit 15-minute default that was never actually chosen.
epoch_now="$(date -u '+%s')"
iso_from_offset() { jq -nr --argjson e "$((epoch_now + $1))" '$e | todateiso8601'; }

trigger_id=123
request_time="$(iso_from_offset 0)"
write_defaults
rm -f "$state" "${state%.json}.spend.json"
"$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 >/dev/null
[ "$(jq -r '.timeout_min' "$state")" = "null" ] ||
    fail "a bare reserve should leave timeout_min undecided (null), got: $(jq -c . "$state")"
jq --arg reserved "$request_time" '.reserved_at = $reserved' \
    "$state" >"${state}.next"
mv "${state}.next" "$state"
"$helper" attach --state "$state" --trigger-id "$trigger_id" >/dev/null

run_check_with_timeout_flag() {
    set +e
    check_out="$("$helper" check \
        --state "$state" --actor-id "$actor_id" \
        --actor-login "$actor_login" --timeout-min "$1" \
        --now "$2" 2>&1)"
    check_rc=$?
    set -e
}
# 9 minutes elapsed — short of the 10-minute window this check adopts, so it
# must be pending, not retry (which the unmodified 15-minute default would
# also report as pending, so this alone isn't the differentiator — the
# persisted-field assertion right after it is).
run_check_with_timeout_flag 10 "$(iso_from_offset 540)"
assert_status 11 pending
[ "$(jq -r '.timeout_min' "$state")" = "10" ] ||
    fail "check --timeout-min 10 did not adopt and persist the timeout: $(jq -c . "$state")"

# A second check with NO flag must keep using the now-persisted 10 minutes:
# 11 minutes elapsed is past the adopted window.
run_check_no_timeout_flag "$(iso_from_offset 660)"
assert_status 12 retry

# attempt 2's window with no --timeout-min of its own must honor the adopted
# 10 minutes, not the unmodified 15-minute default. Uses real relative
# timestamps, like the reserve-window test above, since attempt-2 `reserve`
# has no --now and always compares to the real wall clock.
jq --arg requested "$(iso_from_offset -660)" '.requested_at = $requested' \
    "$state" >"${state}.next"
mv "${state}.next" "$state"
trigger_id=124
request_time="$(iso_from_offset 1)"
jq -cn \
    --argjson id "$trigger_id" \
    --arg created "$request_time" \
    '{
      id:$id,body:"@codex review",created_at:$created,
      issue_url:"https://api.github.com/repos/example/repo/issues/493"
    }' >"${fixtures}/trigger.json"
"$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 2 >/dev/null
[ "$(jq -r '.timeout_min' "$state")" = "10" ] ||
    fail "attempt-2 reservation dropped the adopted timeout: $(jq -c . "$state")"

echo "==> attach's GitHub calls are budgeted by the persisted timeout, not the default (harmon-devkit#223 challenge round 1)"
# `run_gh`'s per-call timeout budget is driven by \$timeout_min for every
# command, including attach — not just the commands that reference the flag
# by name. Persist a non-default 5-minute timeout, leave only ~5s of that
# window, and stall attach's trigger-comment fetch for 60s (via slow-sec,
# harmon-devkit#1387). If attach threads the persisted 5 minutes through,
# run_gh's timeout wrapper cuts the stalled call off after ~5s. If it fell
# back to the unmodified 15-minute default (the #223 bug applied to attach),
# the remaining budget would be minutes wide, so the call would run an order
# of magnitude longer (~60s) and the assertion below would fail; the 15s
# threshold must stay well below run_gh's per-call limit in
# check-codex-cloud-review.sh, or an unbounded attach could also finish
# under it.
trigger_id=123
request_time="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
write_defaults
rm -f "$state" "${state%.json}.spend.json"
"$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 --timeout-min 5 >/dev/null
near_deadline_epoch=$(($(date -u '+%s') - (5 * 60 - 5)))
near_deadline="$(jq -nr --argjson e "$near_deadline_epoch" '$e | todateiso8601')"
jq --arg reserved "$near_deadline" '.reserved_at = $reserved' \
    "$state" >"${state}.next"
mv "${state}.next" "$state"
printf '%s\n' 'issues/comments' >"${fixtures}/slow-endpoint"
printf '%s\n' 60 >"${fixtures}/slow-sec"
set +e
start_seconds=$SECONDS
"$helper" attach --state "$state" --trigger-id "$trigger_id" >/dev/null 2>&1
attach_rc=$?
elapsed_seconds=$((SECONDS - start_seconds))
set -e
rm -f "${fixtures}/slow-endpoint" "${fixtures}/slow-sec"
grep -Fq "issues/comments/${trigger_id}" "$log" ||
    fail "attach never reached the trigger fetch it is meant to bound (rc=$attach_rc)"
[ "$elapsed_seconds" -lt 15 ] ||
    fail "attach did not bound its call to the persisted 5-minute window (${elapsed_seconds}s, rc=$attach_rc)"

echo "==> a corrupted persisted timeout_min fails closed rather than blowing up shell arithmetic (harmon-devkit#223 challenge round 1)"
new_cycle
jq '.timeout_min = 0' "$state" >"${state}.next"
mv "${state}.next" "$state"
set +e
zero_out="$("$helper" check \
    --state "$state" --actor-id "$actor_id" \
    --actor-login "$actor_login" \
    --now '2026-07-31T08:01:00Z' 2>&1)"
zero_rc=$?
set -e
[ "$zero_rc" -eq 2 ] ||
    fail "a zero persisted timeout should fail closed, got rc=$zero_rc: $zero_out"
grep -Fq 'timeout_min' <<<"$zero_out" ||
    fail "corrupt timeout_min error did not name the field: $zero_out"

new_cycle
jq '.timeout_min = "abc"' "$state" >"${state}.next"
mv "${state}.next" "$state"
set +e
nonnumeric_out="$("$helper" check \
    --state "$state" --actor-id "$actor_id" \
    --actor-login "$actor_login" \
    --now '2026-07-31T08:01:00Z' 2>&1)"
nonnumeric_rc=$?
set -e
[ "$nonnumeric_rc" -eq 2 ] ||
    fail "a non-numeric persisted timeout should fail closed, got rc=$nonnumeric_rc: $nonnumeric_out"

echo "==> attach rejects a zero --timeout-min instead of adopting and bricking the cycle (harmon-devkit#223 challenge round 2)"
# Unlike reserve/check, attach had no valid_uint guard on the flag before
# resolve_timeout_min — an explicit --timeout-min 0 would adopt and persist
# 0, and every later check would then die on the corrupted-state path
# instead of the usage failing closed right where the bad input was given.
trigger_id=123
request_time='2026-07-31T08:00:00Z'
write_defaults
rm -f "$state" "${state%.json}.spend.json"
"$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 >/dev/null
jq --arg reserved "$request_time" '.reserved_at = $reserved' \
    "$state" >"${state}.next"
mv "${state}.next" "$state"
set +e
zero_attach_out="$("$helper" attach \
    --state "$state" --trigger-id "$trigger_id" --timeout-min 0 2>&1)"
zero_attach_rc=$?
set -e
[ "$zero_attach_rc" -eq 2 ] ||
    fail "attach --timeout-min 0 should fail closed, got rc=$zero_attach_rc: $zero_attach_out"
[ "$(jq -r '.timeout_min' "$state")" = "null" ] ||
    fail "a rejected --timeout-min 0 must not be persisted: $(jq -c . "$state")"
[ "$(jq -r '.phase' "$state")" = "reserved" ] ||
    fail "a rejected attach must not attach: $(jq -c . "$state")"

echo "==> an early attempt-2 refusal still persists the timeout it adopted (harmon-devkit#223 challenge round 3)"
# resolve_timeout_min flags an adoption before the attempt-1 window check
# runs, but the window check can `die` and exit the process. If the
# reservation persists the adoption only on the SUCCESS path, an early
# attempt-2 that supplies the cycle's first explicit --timeout-min loses that
# choice on refusal — a later flagless retry would then fall back to the
# 15-minute default and get refused again, for a window nobody actually
# chose. Uses real relative timestamps: attempt-2 reserve compares against
# the real wall clock, not --now.
epoch_now="$(date -u '+%s')"
iso_from_offset() { jq -nr --argjson e "$((epoch_now + $1))" '$e | todateiso8601'; }

trigger_id=123
request_time="$(iso_from_offset 0)"
write_defaults
rm -f "$state" "${state%.json}.spend.json"
"$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 >/dev/null
jq --arg reserved "$request_time" '.reserved_at = $reserved' \
    "$state" >"${state}.next"
mv "${state}.next" "$state"
"$helper" attach --state "$state" --trigger-id "$trigger_id" >/dev/null

# Attempt 1 was reserved moments ago — an attempt-2 reservation now is well
# inside any window and must be refused, whether the persisted timeout is 10
# minutes or the 15-minute default.
set +e
early_out="$("$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 2 --timeout-min 10 2>&1)"
early_rc=$?
set -e
[ "$early_rc" -eq 2 ] ||
    fail "an early attempt-2 reservation should still fail closed: $early_out"
[ "$(jq -r '.timeout_min' "$state")" = "10" ] ||
    fail "a refused attempt-2 reservation must still persist the timeout it adopted: $(jq -c . "$state")"
[ "$(jq -r '.phase' "$state")" = "attached" ] ||
    fail "a refused attempt-2 reservation must not otherwise mutate the state: $(jq -c . "$state")"

# 11 minutes after the ORIGINAL attempt-1 reservation, past the persisted
# 10-minute window (adopted above) but short of the unmodified 15-minute
# default. A flagless attempt-2 must now succeed — proving the adoption
# survived the earlier refusal instead of reverting to "undecided".
jq --arg requested "$(iso_from_offset -660)" '.requested_at = $requested' \
    "$state" >"${state}.next"
mv "${state}.next" "$state"
"$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 2 >/dev/null
[ "$(jq -r '.timeout_min' "$state")" = "10" ] ||
    fail "the flagless attempt-2 reservation dropped the earlier-adopted timeout: $(jq -c . "$state")"

echo "==> reserve rejects a leading-zero --timeout-min outright (harmon-devkit#223 challenge round 3)"
# valid_uint's [1-9][0-9]* pattern forbids a leading zero on the explicit
# flag, so this never reaches the persisted-value comparison at all — the
# comparison's own base-10 canonicalization (guarding against bash
# reinterpreting a leading zero as OCTAL, e.g. \`[ 010 -eq 8 ]\`) is defense
# in depth for a value that cannot arrive this way today, not a fix for a
# reachable false conflict. This test pins that first gate in place.
trigger_id=123
write_defaults
rm -f "$state" "${state%.json}.spend.json"
set +e
leading_zero_out="$("$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 --timeout-min 010 2>&1)"
leading_zero_rc=$?
set -e
[ "$leading_zero_rc" -eq 2 ] ||
    fail "a leading-zero --timeout-min should fail closed, got rc=$leading_zero_rc: $leading_zero_out"
[ ! -f "$state" ] ||
    fail "a rejected leading-zero --timeout-min must not create state"

# --------------------------------------------------------------------------
# `settle` — dispositions for badged findings that live outside inline threads
# (harmon-devkit#391). Fixtures are built ONCE per case and the listing is
# derived from the single object with `[[.]]`, so the body and edit timestamp
# `settle` fingerprints are byte-identical to the ones `check` re-reads. A
# hand-written second copy would make a fingerprint mismatch look like a bug
# in the code under test.
# --------------------------------------------------------------------------

# The timeout cases above leave the harness clock wherever they needed it;
# everything below runs on the fixed 08:00 cycle clock again.
request_time='2026-07-31T08:00:00Z'
trigger_id=123

run_settle() {
    set +e
    settle_out="$("$helper" settle --state "$state" --actor-id "$actor_id" \
        "$@" 2>&1)"
    settle_rc=$?
    set -e
}

# A badged top-level conversation comment: a finding with no thread to reply
# to, which is the whole reason `settle` exists.
write_badged_comment() {
    comment_prefix=${2:-${head_sha:0:10}}
    jq -cn \
        --argjson id "$1" \
        --argjson actor "$actor_id" \
        --arg login "$actor_login" \
        --arg prefix "$comment_prefix" \
        --arg severity "${4:-P1}" \
        --arg updated "${3:-2026-07-31T08:00:02Z}" \
        '{
          id:$id,user:{id:$actor,login:$login},
          created_at:"2026-07-31T08:00:02Z",updated_at:$updated,
          issue_url:"https://api.github.com/repos/example/repo/issues/493",
          body:("**<sub><sub>![" + $severity + " Badge](https://img.shields.io/badge/" + $severity + "-orange?style=flat)</sub></sub>  the rollback path loses data**\n\n**Reviewed commit:** `" +
            $prefix + "`")
        }' >"${fixtures}/comment-${1}.json"
    jq -c '[[.]]' "${fixtures}/comment-${1}.json" \
        >"${fixtures}/comments.pages.json"
}

# A badged review BODY: the other unreachable surface — its finding is stated
# in the body itself, where no inline comment exists to carry a reply.
write_badged_review() {
    jq -cn \
        --argjson id "$1" \
        --argjson actor "$actor_id" \
        --arg login "$actor_login" \
        --arg head "${2:-$head_sha}" \
        '{
          id:$id,user:{id:$actor,login:$login},
          submitted_at:"2026-07-31T08:00:04Z",
          commit_id:$head,
          body:"### Codex Review\n\n**<sub><sub>![P1 Badge](https://img.shields.io/badge/P1-orange?style=flat)</sub></sub>  the rollback path also loses data**"
        }' >"${fixtures}/review-${1}.json"
    jq -c '[[.]]' "${fixtures}/review-${1}.json" \
        >"${fixtures}/reviews.pages.json"
}

echo "==> a settled top-level finding stops blocking the cycle"
new_cycle
write_badged_comment 77
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings
assert_accepted comment 77
run_settle --surface comment --id 77 --disposition declined \
    --note "bounded by the attempt deadline; reasoning posted on the PR"
[ "$settle_rc" -eq 0 ] || fail "settle should have recorded: $settle_out"
[ "$(jq -r '[.settled[] | select(.surface == "comment" and .id == 77)] | length' \
    "$state")" = "1" ] ||
    fail "the disposition was not recorded: $(jq -c .settled "$state")"
[ "$(jq -r '.settled[0].disposition' "$state")" = "declined" ] ||
    fail "the disposition was not preserved: $(jq -c .settled "$state")"
[ -n "$(jq -r '.settled[0].content_fingerprint // empty' "$state")" ] ||
    fail "the disposition carries no fingerprint: $(jq -c .settled "$state")"
# Terminal-clean on the strength of the disposition ALONE. Reported with its
# own detail because a human wrote the reasoning, exactly as with the inline
# adjudicated path. Before PR #410's shepherd round this fell through to the
# bounded wait and escalated, which is the deadlock `settle` exists to end.
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean
assert_accepted comment 77
# The detail names the disposition that was APPLIED, not merely that one
# existed: "declined" and "filed" mean different things to whoever reads this
# result (PR #424 shepherd round 4).
printf '%s' "$check_out" | jq -e '.detail | test("settled: declined")' >/dev/null ||
    fail "a disposition-clean must name the disposition applied: $check_out"

echo "==> an earlier settled finding cannot make a re-trigger clean without new evidence"
trigger_id=124
request_time='2026-07-31T08:16:01Z'
jq -cn \
    --argjson id "$trigger_id" \
    --arg created "$request_time" '
    {
      id:$id,body:"@codex review",created_at:$created,
      issue_url:"https://api.github.com/repos/example/repo/issues/493"
    }' >"${fixtures}/trigger.json"
"$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 2 >/dev/null
jq --arg reserved "$request_time" '.reserved_at = $reserved' \
    "$state" >"${state}.next"
mv "${state}.next" "$state"
"$helper" attach --state "$state" --trigger-id "$trigger_id" >/dev/null
run_check '2026-07-31T08:17:00Z'
assert_status 11 pending
run_check '2026-07-31T08:31:01Z'
assert_status 13 escalate

trigger_id=123
request_time='2026-07-31T08:00:00Z'
echo "==> a rendered P3 badge is a finding and can be settled"
new_cycle
write_badged_comment 77 "" "" P3
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings
run_settle --surface comment --id 77 --disposition declined --note "P3 is cosmetic"
[ "$settle_rc" -eq 0 ] ||
    fail "a rendered P3 badge must settle: $settle_out"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean

echo "==> a future rendered severity is a finding and can be settled"
new_cycle
write_badged_comment 77 "" "" P10
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings
run_settle --surface comment --id 77 --disposition declined --note "P10 is future-proof coverage"
[ "$settle_rc" -eq 0 ] ||
    fail "a rendered P10 badge must settle: $settle_out"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean

echo "==> a plain P3 marker is a finding and can be settled"
new_cycle
prefix="${head_sha:0:10}"
jq -cn \
    --argjson id 77 \
    --argjson actor "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "$prefix" \
    '{
      id:$id,user:{id:$actor,login:$login},
      created_at:"2026-07-31T08:00:02Z",updated_at:"2026-07-31T08:00:02Z",
      issue_url:"https://api.github.com/repos/example/repo/issues/493",
      body:("P3: cosmetic wording\n\n**Reviewed commit:** `" + $prefix + "`")
    }' >"${fixtures}/comment-77.json"
jq -c '[[.]]' "${fixtures}/comment-77.json" >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings
run_settle --surface comment --id 77 --disposition declined --note "P3 is cosmetic"
[ "$settle_rc" -eq 0 ] ||
    fail "a plain P3 marker must settle: $settle_out"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean

echo "==> a settled review body stops blocking the cycle"
new_cycle
write_badged_review 120
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings
run_settle --surface review --id 120 --disposition filed \
    --note "filed as follow-up example/repo#900"
[ "$settle_rc" -eq 0 ] || fail "settle should have recorded: $settle_out"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean
assert_accepted review 120
# The 👍 proves the settled body is out of the way of a real clean verdict,
# not merely that the review stopped reporting findings.
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    '[[
      {
        user:{id:$id,login:$login},
        content:"+1",created_at:"2026-07-31T08:00:30Z"
      }
    ]]' >"${fixtures}/reactions.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean

# A disposition settles the finding it was recorded against, and nothing more:
# the review body stops reporting findings, and the cycle is terminal on the
# disposition alone.
echo "==> settling a finding edited since the disposition blocks again"
# Codex edits a finding in place when it revises it. The disposition answered
# the earlier text, so it stops applying — and the entry is kept, not deleted,
# because what was decided about that text is still a record worth having.
new_cycle
write_badged_comment 77
run_settle --surface comment --id 77 --disposition declined --note "declined"
[ "$settle_rc" -eq 0 ] || fail "settle should have recorded: $settle_out"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean
# Both fixtures move together: the single-comment endpoint is what `settle`
# re-fetches, the list is what `check` classifies, and GitHub would of course
# report one edit on both.
jq -c '.updated_at = "2026-07-31T08:00:45Z"' \
    "${fixtures}/comment-77.json" >"${fixtures}/comment-77.next"
mv "${fixtures}/comment-77.next" "${fixtures}/comment-77.json"
jq -c '[[.]]' "${fixtures}/comment-77.json" >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings
[ "$(jq -r '.settled | length' "$state")" = "1" ] ||
    fail "an invalidated disposition must be kept, not deleted: $(jq -c .settled "$state")"
# Re-settling against the new text keeps the superseded entry too: the record
# of what was decided about the old text survives, and only the entry whose
# fingerprint matches the body as it stands now is honoured
# (PR #424 shepherd round 3).
run_settle --surface comment --id 77 --disposition declined \
    --note "declined again, against the revised text"
[ "$settle_rc" -eq 0 ] || fail "re-settling should have recorded: $settle_out"
[ "$(jq -r '.settled | length' "$state")" = "2" ] ||
    fail "re-settling must keep the superseded entry: $(jq -c .settled "$state")"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean

echo "==> a settled review body does not settle its own inline findings"
# The two sets compose. Settling the body says nothing about the inline
# comments hanging off the same review, which keep the reply-based path.
new_cycle
write_badged_review 120
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" \
    '[[
      {
        id:88,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:03Z",updated_at:"2026-07-31T08:00:03Z",
        commit_id:$head,original_commit_id:$head,pull_request_review_id:120,
        body:"P2: consider hardening the retry path"
      }
    ]]' >"${fixtures}/inline.pages.json"
run_settle --surface review --id 120 --disposition declined --note "declined"
[ "$settle_rc" -eq 0 ] || fail "settle should have recorded: $settle_out"
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings

echo "==> settle refuses a finding about another head"
new_cycle
previous_head="$(git rev-parse HEAD~1)"
write_badged_comment 77 "${previous_head:0:10}"
run_settle --surface comment --id 77 --disposition declined --note "declined"
[ "$settle_rc" -eq 2 ] ||
    fail "a wrong-head disposition should fail closed, got rc=$settle_rc: $settle_out"
new_cycle
write_badged_review 120 "$previous_head"
run_settle --surface review --id 120 --disposition declined --note "declined"
[ "$settle_rc" -eq 2 ] ||
    fail "a wrong-head review disposition should fail closed, got rc=$settle_rc: $settle_out"

echo "==> settle refuses an unbadged target"
# Without a badge there is no finding to dispose of, and settling whatever
# else the surface carries would suppress a verdict rather than answer one.
new_cycle
jq -cn \
    --argjson actor "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "${head_sha:0:10}" \
    '{
      id:77,user:{id:$actor,login:$login},
      created_at:"2026-07-31T08:00:02Z",updated_at:"2026-07-31T08:00:02Z",
      issue_url:"https://api.github.com/repos/example/repo/issues/493",
      body:("Codex Review: Didn\u0027t find any major issues.\n\n**Reviewed commit:** `" + $prefix + "`")
    }' >"${fixtures}/comment-77.json"
run_settle --surface comment --id 77 --disposition declined --note "declined"
[ "$settle_rc" -eq 2 ] ||
    fail "an unbadged disposition should fail closed, got rc=$settle_rc: $settle_out"

echo "==> settle refuses a target the pinned actor did not write"
new_cycle
jq -cn \
    --argjson outsider "$outsider_id" \
    --arg prefix "${head_sha:0:10}" \
    '{
      id:77,user:{id:$outsider,login:"bystander"},
      created_at:"2026-07-31T08:00:02Z",updated_at:"2026-07-31T08:00:02Z",
      issue_url:"https://api.github.com/repos/example/repo/issues/493",
      body:("**<sub><sub>![P1 Badge](https://img.shields.io/badge/P1-orange?style=flat)</sub></sub>  the rollback path loses data**\n\n**Reviewed commit:** `" + $prefix + "`")
    }' >"${fixtures}/comment-77.json"
run_settle --surface comment --id 77 --disposition declined --note "declined"
[ "$settle_rc" -eq 2 ] ||
    fail "a foreign-author disposition should fail closed, got rc=$settle_rc: $settle_out"

echo "==> settle refuses a target that does not exist"
new_cycle
: >"${fixtures}/missing-77"
run_settle --surface comment --id 77 --disposition declined --note "declined"
[ "$settle_rc" -eq 2 ] ||
    fail "a missing comment should fail closed, got rc=$settle_rc: $settle_out"
rm -f "${fixtures}/missing-77"
new_cycle
run_settle --surface review --id 999 --disposition declined --note "declined"
[ "$settle_rc" -eq 2 ] ||
    fail "a missing review should fail closed, got rc=$settle_rc: $settle_out"

echo "==> settle rejects an unknown surface or disposition"
new_cycle
write_badged_comment 77
run_settle --surface issue --id 77 --disposition declined --note "declined"
[ "$settle_rc" -eq 2 ] ||
    fail "an unknown surface should fail closed, got rc=$settle_rc: $settle_out"
run_settle --surface comment --id 77 --disposition ignored --note "declined"
[ "$settle_rc" -eq 2 ] ||
    fail "an unknown disposition should fail closed, got rc=$settle_rc: $settle_out"

echo "==> a version-1 state is read and rewritten as version 2"
new_cycle
[ "$(jq -r .version "$state")" = "2" ] ||
    fail "reserve must write version 2: $(jq -c . "$state")"
write_badged_comment 77
jq 'del(.settled) | .version = 1' "$state" >"${state}.next"
mv "${state}.next" "$state"
# Read-compatibility first: a v1 state still drives a full classification.
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings
run_settle --surface comment --id 77 --disposition declined --note "declined"
[ "$settle_rc" -eq 0 ] || fail "settle should have recorded: $settle_out"
[ "$(jq -r .version "$state")" = "2" ] ||
    fail "a write must upgrade the state to version 2: $(jq -c . "$state")"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean

echo "==> a state version this helper does not understand fails closed"
new_cycle
jq '.version = 3' "$state" >"${state}.next"
mv "${state}.next" "$state"
set +e
future_out="$("$helper" show --state "$state" 2>&1)"
future_rc=$?
set -e
[ "$future_rc" -eq 2 ] ||
    fail "a version-3 state should fail closed, got rc=$future_rc: $future_out"
set +e
"$helper" check --state "$state" --actor-id "$actor_id" \
    --now '2026-07-31T08:01:00Z' >/dev/null 2>&1
future_check_rc=$?
set -e
[ "$future_check_rc" -eq 2 ] ||
    fail "check on a version-3 state should fail closed, got rc=$future_check_rc"

# A scalar where an object belongs must fail closed with the documented exit 2,
# not kill jq mid-classification with its own exit 5 (PR #410 shepherd round 3).
echo "==> a malformed settled entry fails closed rather than crashing"
new_cycle
jq '.settled = [1]' "$state" >"${state}.next"
mv "${state}.next" "$state"
run_check '2026-07-31T08:01:00Z'
[ "$check_rc" -eq 2 ] ||
    fail "a scalar settled entry must exit 2, got rc=$check_rc: $check_out"

# A target can hold more than one finding, and the entry is keyed by object ID:
# settling one would otherwise mark the whole body answered. `--covers` makes
# the whole-body claim explicit (devkit settle challenge round 1).
echo "==> settling a multi-finding target requires an explicit coverage count"
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "$prefix" \
    '[[
      {
        id:78,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:02Z",updated_at:"2026-07-31T08:00:02Z",
        issue_url:"https://api.github.com/repos/example/repo/issues/493",
        body:("**Reviewed commit:** `" + $prefix + "`\n\n**<sub><sub>![P1 Badge](https://img.shields.io/badge/P1-orange?style=flat)</sub></sub>  the first finding**\n\n**<sub><sub>![P2 Badge](https://img.shields.io/badge/P2-yellow?style=flat)</sub></sub>  the second finding**")
      }
    ]]' >"${fixtures}/comments.pages.json"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "$prefix" \
    '{
      id:78,user:{id:$id,login:$login},
      created_at:"2026-07-31T08:00:02Z",updated_at:"2026-07-31T08:00:02Z",
      issue_url:"https://api.github.com/repos/example/repo/issues/493",
      body:("**Reviewed commit:** `" + $prefix + "`\n\n**<sub><sub>![P1 Badge](https://img.shields.io/badge/P1-orange?style=flat)</sub></sub>  the first finding**\n\n**<sub><sub>![P2 Badge](https://img.shields.io/badge/P2-yellow?style=flat)</sub></sub>  the second finding**")
    }' >"${fixtures}/comment-78.json"
run_settle --surface comment --id 78 --disposition declined --note "answered"
[ "$settle_rc" -eq 2 ] ||
    fail "a multi-finding target must demand --covers, got rc=$settle_rc: $settle_out"
grep -Fq -- "--covers" <<<"$settle_out" ||
    fail "the refusal must name the flag and the count: $settle_out"

echo "==> a wrong coverage count is refused"
run_settle --surface comment --id 78 --disposition declined --note "answered" \
    --covers 1
[ "$settle_rc" -eq 2 ] ||
    fail "a mismatched --covers must refuse, got rc=$settle_rc: $settle_out"

echo "==> the matching coverage count settles the whole body"
run_settle --surface comment --id 78 --disposition declined --note "both answered" \
    --covers 2
[ "$settle_rc" -eq 0 ] || fail "a matching --covers should settle: $settle_out"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean

# A settlement is the record that a human adjudicated a finding: an entry
# missing its disposition or note is no record at all, and honouring one would
# let `check` report clean with nothing behind it (PR #424 shepherd round 1).
echo "==> a settled entry missing its disposition fails closed"
new_cycle
write_badged_comment 77
run_settle --surface comment --id 77 --disposition declined --note "declined"
[ "$settle_rc" -eq 0 ] || fail "settle should have recorded: $settle_out"
jq 'del(.settled[0].disposition)' "$state" >"${state}.next"
mv "${state}.next" "$state"
run_check '2026-07-31T08:01:00Z'
[ "$check_rc" -eq 2 ] ||
    fail "a dispositionless entry must exit 2, got rc=$check_rc: $check_out"

echo "==> a settled entry with an empty note fails closed"
new_cycle
write_badged_comment 77
run_settle --surface comment --id 77 --disposition declined --note "declined"
[ "$settle_rc" -eq 0 ] || fail "settle should have recorded: $settle_out"
jq '.settled[0].note = ""' "$state" >"${state}.next"
mv "${state}.next" "$state"
run_check '2026-07-31T08:01:00Z'
[ "$check_rc" -eq 2 ] ||
    fail "an empty-note entry must exit 2, got rc=$check_rc: $check_out"

echo "==> a settled entry with an unknown surface fails closed"
new_cycle
write_badged_comment 77
run_settle --surface comment --id 77 --disposition declined --note "declined"
[ "$settle_rc" -eq 0 ] || fail "settle should have recorded: $settle_out"
jq '.settled[0].surface = "elsewhere"' "$state" >"${state}.next"
mv "${state}.next" "$state"
run_check '2026-07-31T08:01:00Z'
[ "$check_rc" -eq 2 ] ||
    fail "an unknown-surface entry must exit 2, got rc=$check_rc: $check_out"

# The rendered badge Codex actually posts carries the severity TWICE — alt text
# and URL — so a token scan reported two findings for one and demanded
# `--covers 2` for the ordinary single-finding case (PR #424 shepherd round 2).
echo "==> one rendered badge counts as one finding, no --covers needed"
new_cycle
write_badged_comment 77
run_settle --surface comment --id 77 --disposition declined --note "answered"
[ "$settle_rc" -eq 0 ] ||
    fail "a single rendered badge must settle without --covers: $settle_out"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean

# A retry against UNCHANGED text — after a first invocation whose result was
# lost — must replace rather than accumulate: two entries with the same
# fingerprint would be two contradictory current decisions, and repeated
# retries would grow the state forever (PR #424 shepherd round 4).
echo "==> re-settling unchanged text replaces rather than accumulates"
new_cycle
write_badged_comment 77
run_settle --surface comment --id 77 --disposition declined --note "first"
[ "$settle_rc" -eq 0 ] || fail "settle should have recorded: $settle_out"
run_settle --surface comment --id 77 --disposition filed --note "filed as example/repo#901"
[ "$settle_rc" -eq 0 ] || fail "re-settling should have recorded: $settle_out"
[ "$(jq -r '.settled | length' "$state")" = "1" ] ||
    fail "unchanged text must not accumulate entries: $(jq -c .settled "$state")"
[ "$(jq -r '.settled[0].disposition' "$state")" = "filed" ] ||
    fail "the retry's disposition must win: $(jq -c .settled "$state")"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean
printf '%s' "$check_out" | jq -e '.detail | test("settled: filed")' >/dev/null ||
    fail "the detail must name the surviving disposition: $check_out"
# ---------------------------------------------------------------------------
# harmon-init#752: carrying a clean verdict across a base catch-up push.
#
# The mechanism is LOCAL git — a digest of the PR's own three-dot diff, taken
# twice from immutable commit SHAs — so these cases build real history in their
# own repository and let the helper read it, rather than stubbing an identity
# the code under test would then be trusted to compute. Nothing here asserts a
# hash VALUE: a fixture pinning one would pass against a helper that returned
# the same wrong hash twice. What they assert is which pairs must differ.
#
# The governing invariant is the one harmon-init#1326 established and this
# inherits: a carry needs positive proof, and every other outcome runs the
# ordinary cycle. So most of these cases assert NOT CARRIED — that is the safe
# direction, and the one a regression leaves silently.
carry_repo="${test_tmp}/carry-repo"
git init -q "$carry_repo"
git -C "$carry_repo" config user.name "Carry Test"
git -C "$carry_repo" config user.email "carry-test@example.invalid"
git -C "$carry_repo" config commit.gpgsign false
printf 'alpha\nbravo\n' >"${carry_repo}/f.txt"
printf 'untouched\n' >"${carry_repo}/g.txt"
# Two byte-identical stanzas, for the relocated-hunk collision below.
{ for _ in 1 2; do printf 'ctx1\nctx2\nctx3\nANCHOR\nctx4\nctx5\nctx6\n'; done; } \
    >"${carry_repo}/repeated.txt"
git -C "$carry_repo" add -A
git -C "$carry_repo" commit -q -m "base one"
carry_base_one="$(git -C "$carry_repo" rev-parse HEAD)"
carry_trunk="$(git -C "$carry_repo" symbolic-ref --short HEAD)"

# The reviewed change: one edit to f.txt.
git -C "$carry_repo" checkout -q -b pr-branch
printf 'alpha\nCHARLIE\n' >"${carry_repo}/f.txt"
git -C "$carry_repo" commit -q -am "the reviewed change"
carry_origin_head="$(git -C "$carry_repo" rev-parse HEAD)"

# The base moves under it, touching only a file the PR does not.
git -C "$carry_repo" checkout -q "$carry_trunk"
printf 'untouched\nplus a base-only line\n' >"${carry_repo}/g.txt"
git -C "$carry_repo" commit -q -am "base two"
carry_base_two="$(git -C "$carry_repo" rev-parse HEAD)"

# The catch-up merge. Same change, new head.
git -C "$carry_repo" checkout -q pr-branch
git -C "$carry_repo" merge -q --no-edit "$carry_base_two"
carry_merged_head="$(git -C "$carry_repo" rev-parse HEAD)"

# One byte more, on top of the merge.
git -C "$carry_repo" checkout -q -b pr-branch-moved
printf 'alpha\nCHARLIf\n' >"${carry_repo}/f.txt"
git -C "$carry_repo" commit -q -am "one byte of the reviewed change"
carry_moved_head="$(git -C "$carry_repo" rev-parse HEAD)"

# The same change with one trailing space — invisible to `git patch-id`'s
# whitespace-blind hash, and to `--verbatim` only because of the flag.
git -C "$carry_repo" checkout -q -b pr-branch-whitespace "$carry_merged_head"
printf 'alpha\nCHARLIE \n' >"${carry_repo}/f.txt"
git -C "$carry_repo" commit -q -am "reformat the reviewed hunk"
carry_whitespace_head="$(git -C "$carry_repo" rev-parse HEAD)"

# The identical change replayed on the new base as a fresh commit: same change
# identity, but the reviewed head is NOT in its history. A rebase or a
# force-push looks exactly like this, and the carve-out is a base CATCH-UP.
git -C "$carry_repo" checkout -q -b pr-branch-rebased "$carry_base_two"
printf 'alpha\nCHARLIE\n' >"${carry_repo}/f.txt"
git -C "$carry_repo" commit -q -am "the reviewed change, replayed"
carry_rebased_head="$(git -C "$carry_repo" rev-parse HEAD)"

# A SECOND, distinct merge of the same base into the reviewed head. It descends
# from the reviewed head and has the identical diff, but the first merge is not
# in its history at all — which is what a force-push over an already-attested
# head looks like.
git -C "$carry_repo" checkout -q -b pr-branch-rewritten "$carry_origin_head"
git -C "$carry_repo" merge -q --no-edit -m "a different merge of the same base" "$carry_base_two"
carry_rewritten_head="$(git -C "$carry_repo" rev-parse HEAD)"

# A reviewed head whose three-dot diff is EMPTY, and a real catch-up descending
# from it that is still empty. Review round 2, finding
# `review-r2-codex-verification-4` (confirmed P2): the first version branched
# from the base and was compared against a NON-empty reviewed head, so ancestry
# refused it before the empty-identity check ran — removing that refusal left
# the case green. Both ends have to be empty and the ancestry has to hold, or
# the case tests something else.
git -C "$carry_repo" checkout -q -b pr-branch-empty "$carry_base_one"
git -C "$carry_repo" commit -q --allow-empty -m "no change at all"
carry_empty_head="$(git -C "$carry_repo" rev-parse HEAD)"
git -C "$carry_repo" merge -q --no-edit "$carry_base_two"
carry_empty_merged="$(git -C "$carry_repo" rev-parse HEAD)"

# The relocated-hunk pair. Challenge round 1, finding
# `challenge-r1-codex-adversarial-1` (confirmed P1, REPRODUCED): these two
# heads leave DIFFERENT trees, and `git patch-id` — the mechanism the issue
# proposed and the first draft of this implemented — returns the SAME id for
# both, because it discards hunk offsets and the two stanzas have identical
# context. A conflict resolution that relocates a reviewed edit is exactly this
# shape. This pair is the regression test for the identity itself.
# Review round 2, finding `review-r2-codex-verification-3` (confirmed P2): the
# first version branched both heads from the base, so they were SIBLINGS — the
# ancestry guard refused the second before `change_identity` ever ran, and the
# suite would have stayed green against a regression to `git patch-id`. The
# collision test has to be a real CATCH-UP whose conflict resolution moved the
# edit: the reviewed head is an ancestor, every other refusal passes, and the
# identity comparison is the only thing left to refuse it.
git -C "$carry_repo" checkout -q -b pr-relocate-a "$carry_base_one"
awk 'NR==4{sub(/ANCHOR/,"EDITED")}1' "${carry_repo}/repeated.txt" >"${carry_repo}/repeated.new"
mv "${carry_repo}/repeated.new" "${carry_repo}/repeated.txt"
git -C "$carry_repo" commit -q -am "edit the first stanza"
carry_relocate_a="$(git -C "$carry_repo" rev-parse HEAD)"
# A base catch-up merge whose resolution relocates the reviewed edit from the
# first stanza to the second — a descendant of the reviewed head, different
# tree, same patch id.
git -C "$carry_repo" merge -q --no-commit --no-ff "$carry_base_two" 2>/dev/null || true
awk 'NR==4{sub(/EDITED/,"ANCHOR")} NR==11{sub(/ANCHOR/,"EDITED")}1' \
    "${carry_repo}/repeated.txt" >"${carry_repo}/repeated.new"
mv "${carry_repo}/repeated.new" "${carry_repo}/repeated.txt"
git -C "$carry_repo" add -A
git -C "$carry_repo" commit -q -m "catch-up merge whose resolution moved the edit"
carry_relocate_b="$(git -C "$carry_repo" rev-parse HEAD)"
# Three premises, each asserted, because this case guards the single most
# important finding of the change and a silent regression in any of them would
# make it prove nothing.
git -C "$carry_repo" --no-replace-objects merge-base --is-ancestor \
    "$carry_relocate_a" "$carry_relocate_b" ||
    fail "the relocation fixture must be a DESCENDANT of the reviewed head, or ancestry refuses it before the identity is ever compared"
[ "$(git -C "$carry_repo" rev-parse "${carry_relocate_a}^{tree}")" != \
    "$(git -C "$carry_repo" rev-parse "${carry_relocate_b}^{tree}")" ] ||
    fail "the relocated-hunk fixture must leave DIFFERENT trees, or it proves nothing"
[ "$(git -C "$carry_repo" diff --full-index -U3 "${carry_base_one}...${carry_relocate_a}" |
    git patch-id --verbatim | cut -d' ' -f1)" = \
    "$(git -C "$carry_repo" diff --full-index -U3 "${carry_base_two}...${carry_relocate_b}" |
        git patch-id --verbatim | cut -d' ' -f1)" ] ||
    fail "the relocated-hunk fixture must COLLIDE under git patch-id, or it is not testing the finding"

# $1 live head, $2 live base sha, $3 the head a clean verdict names
carry_fixtures() {
    write_defaults
    printf '%s' "$1" >"${fixtures}/head"
    printf '%s' "${3:-$1}" >"${fixtures}/resolved-head"
    jq -cn --argjson author "$pr_author_id" --arg head "$1" --arg base "$2" \
        '{number:493,user:{id:$author,login:"pr-author"},head:{sha:$head},
          base:{ref:"main",sha:$base}}' >"${fixtures}/pr.json"
    # The clean top-level comment the origin cycle was cleared by. It stays on
    # the PR, which is what makes re-checking that cycle meaningful rather than
    # a second reading of a local record.
    jq -cn --argjson id "$actor_id" --arg login "$actor_login" \
        --arg prefix "${3:-$1}" \
        '[[{id:77,user:{id:$id,login:$login},
            created_at:"2026-07-31T08:00:02Z",
            body:("Codex Review: Didn\u0027t find any major issues.\n\n**Reviewed commit:** `" + $prefix[0:10] + "`")}]]' \
        >"${fixtures}/comments.pages.json"
}

# Drives a REAL origin cycle to a terminal clean verdict, so the state the
# carry rests on is one the helper produced rather than one this file wrote.
seed_origin_cycle() {
    carry_fixtures "$carry_origin_head" "$carry_base_one"
    rm -f "$state" "${state%.json}.spend.json"
    "$helper" reserve --state "$state" --repo example/repo --pr 493 \
        --head "$carry_origin_head" --attempt 1 --timeout-min 15 --run-id run-a >/dev/null
    jq --arg reserved "$request_time" '.reserved_at = $reserved' "$state" >"${state}.next"
    mv "${state}.next" "$state"
    "$helper" attach --state "$state" --trigger-id "$trigger_id" >/dev/null
    "$helper" check --state "$state" --actor-id "$actor_id" \
        --actor-login "$actor_login" --timeout-min 15 --run-id run-a \
        --now '2026-07-31T08:01:00Z' >/dev/null
    [ "$(jq -r '.last_reviewed_verdict' "$state")" = clean ] ||
        fail "the seeded origin cycle must reach a terminal CLEAN verdict: $(cat "$state")"
    [ "$(jq -r '.last_reviewed_head' "$state")" = "$carry_origin_head" ] ||
        fail "the seeded origin cycle must record its own head as reviewed: $(cat "$state")"
}

# $1 state head, $2 last reviewed head, $3 last reviewed base, $4 verdict,
# $5 run id — for the refusal cases, which never reach a re-check.
seed_reviewed_state() {
    jq -cn --arg head "$1" --arg reviewed "$2" --arg base "$3" \
        --arg verdict "$4" --arg run "$5" '{
          version:2, repo:"example/repo", pr:493, head:$head, attempt:1,
          phase:"attached", reserved_at:"2026-07-31T08:00:00Z",
          requested_at:"2026-07-31T08:00:00Z", trigger_comment_id:4242,
          previous_trigger_comment_id:null, first_trigger_comment_id:4242,
          requires_full_window:false, timeout_min:null, settled:[], finder:null,
          charge:"charged", charge_reason:"seeded", charged_cycles:2,
          exempt_cycles:1, run_id:$run, base_sha:$base,
          last_reviewed_head:(if $reviewed == "" then null else $reviewed end),
          last_reviewed_base_sha:(if $base == "" then null else $base end),
          last_reviewed_verdict:(if $verdict == "" then null else $verdict end)
        }' >"$state"
}

run_carry() {
    set +e
    carry_out="$("$watchdog_bin" -k 5 "$watchdog_sec" "$helper" carry \
        --state "$state" --head "$1" --run-id "${2:-run-a}" \
        --repo-dir "$carry_repo" 2>&1)"
    carry_rc=$?
    set -e
    check_watchdog "$carry_rc" run_carry "$carry_out"
}

run_check_in_carry_repo() {
    set +e
    check_out="$("$watchdog_bin" -k 5 "$watchdog_sec" "$helper" check \
        --state "$state" --actor-id "$actor_id" \
        --actor-login "$actor_login" --timeout-min 15 --run-id run-a \
        --repo-dir "$carry_repo" --now "$1" 2>&1)"
    check_rc=$?
    set -e
    check_watchdog "$check_rc" run_check_in_carry_repo "$check_out"
}

assert_carry() {
    [ "$carry_rc" -eq "$1" ] ||
        fail "$3: expected rc $1, got $carry_rc: $carry_out"
    carry_status="$(printf '%s' "$carry_out" | jq -r '.status' 2>/dev/null || true)"
    [ "$carry_status" = "$2" ] ||
        fail "$3: expected status $2, got '$carry_status': $carry_out"
}

echo "==> an unchanged reviewed change carries the clean verdict across a base merge"
seed_origin_cycle
carry_fixtures "$carry_merged_head" "$carry_base_two" "$carry_origin_head"
run_carry "$carry_merged_head"
assert_carry 0 carried "base-merge carry"
# Challenge round 2 deleted the moving head and the origin snapshot: a carry
# records that THIS cycle also attests a later head, and changes nothing else.
# Everything `settle` and the evidence scan key off therefore stays put, which
# is the whole reason the deletion was the right remedy.
[ "$(jq -r '.head' "$state")" = "$carry_origin_head" ] ||
    fail "a carry must not move the cycle: $(cat "$state")"
[ "$(jq -r '.phase' "$state")" = attached ] ||
    fail "a carry must not change the cycle's phase: $(cat "$state")"
[ "$(jq -r '.trigger_comment_id' "$state")" = "$trigger_id" ] ||
    fail "a carry must leave the cycle's own trigger in place: $(cat "$state")"
[ "$(jq -r '.requested_at' "$state")" != null ] ||
    fail "a carry must leave the request time settle binds to: $(cat "$state")"
[ "$(jq -r '.carry.attests_head' "$state")" = "$carry_merged_head" ] ||
    fail "the carry record must name the head it attests: $(cat "$state")"
[ "$(jq -r '.carry.generation' "$state")" = 1 ] ||
    fail "the first carry is generation 1: $(cat "$state")"
# The whole point: no cycle was reserved, so neither ceiling moved.
[ "$(jq -r '.charged_cycles' "$state")" = 1 ] && [ "$(jq -r '.exempt_cycles' "$state")" = 0 ] ||
    fail "a carry must spend neither ceiling: $(cat "$state")"
[ "$(jq -r '.last_reviewed_head' "$state")" = "$carry_origin_head" ] ||
    fail "a carry must not disturb the reviewed-head record: $(cat "$state")"

echo "==> #1780: uncaptured clean, carry, unused reservation release, then real cycle 2"
cp "$state" "${test_tmp}/sequence-carried.json"
cp "${state%.json}.spend.json" "${test_tmp}/sequence-spend.json"
"$helper" reserve --state "$state" --repo example/repo --pr 493 --head "$carry_merged_head" \
    --attempt 1 --timeout-min 15 --run-id run-a --integration-cap 6 --integration-exempt-cap 6 >/dev/null
sequence_release_at=$(jq -r '.reserved_at | fromdateiso8601 + 600 | todateiso8601' "$state")
"$helper" release --state "$state" --note 'unused catch-up reservation' --now "$sequence_release_at" >/dev/null
jq -e '.charged_cycles == 1 and .exempt_cycles == 0' "$state" >/dev/null || fail '#1780 release left phantom spend'
carry_fixtures "$carry_merged_head" "$carry_base_two"
"$helper" reserve --state "$state" --repo example/repo --pr 493 --head "$carry_merged_head" \
    --attempt 1 --timeout-min 15 --run-id run-a --integration-cap 6 --integration-exempt-cap 6 >/dev/null
sequence_trigger=$((trigger_id + 1))
jq --argjson id "$sequence_trigger" '.id=$id | .created_at="2026-07-31T08:30:00Z"' "${fixtures}/trigger.json" >"${fixtures}/trigger.next"
mv "${fixtures}/trigger.next" "${fixtures}/trigger.json"
jq '.reserved_at="2026-07-31T08:29:00Z"' "$state" >"${state}.next"
mv "${state}.next" "$state"
"$helper" attach --state "$state" --trigger-id "$sequence_trigger" >/dev/null
# A new head's clean comment must post after the latest request.
jq '.[0][0].created_at="2026-07-31T08:30:02Z"' "${fixtures}/comments.pages.json" >"${fixtures}/comments.next"
mv "${fixtures}/comments.next" "${fixtures}/comments.pages.json"
run_check_in_carry_repo '2026-07-31T08:31:00Z'
assert_status 0 clean
jq -e '.charged_cycles == 2 and .exempt_cycles == 0' "$state" >/dev/null || fail '#1780 final cycle ordinal is not 2'
sequence_record="${test_tmp}/sequence-record"
mkdir -p "$sequence_record"
printf '%s\n' '{"run_id":"run-a","pr_bindings":[{"number":493,"url":"https://github.com/example/repo/pull/493"}],"receipts":[]}' >"$sequence_record/run.json"
if node "$fixture_support_assets/lib/integrator-review-authority.mjs" require-receipt "$sequence_record" "$state" >"${test_tmp}/sequence.out" 2>&1; then
    fail '#1780 incomplete history was silently accepted'
fi
grep -Fq 'integration-receipt-required' "${test_tmp}/sequence.out" || fail '#1780 history refusal has no recovery step'
# Leave the surrounding carry properties on their original immutable cycle.
cp "${test_tmp}/sequence-carried.json" "$state"
cp "${test_tmp}/sequence-spend.json" "${state%.json}.spend.json"
carry_fixtures "$carry_merged_head" "$carry_base_two" "$carry_origin_head"

echo "==> carrying again for the same head re-proves it without rewriting the record"
carry_generation_before="$(jq -r '.carry.generation' "$state")"
carry_from_before="$(jq -r '.carry.from_head' "$state")"
run_carry "$carry_merged_head"
assert_carry 0 carried "idempotent carry"
[ "$(jq -r '.carry.generation' "$state")" = "$carry_generation_before" ] &&
    [ "$(jq -r '.carry.from_head' "$state")" = "$carry_from_before" ] ||
    fail "re-carrying a head it already carries must not rewrite its provenance: $(cat "$state")"

echo "==> re-carrying a head whose record no longer matches the proof refuses"
# Integration cycle 5 (claude), finding `integration-r5-claude-4` (P3): the
# idempotent path compared the two fresh identities to each other and never
# to the RECORDED one, so it answered "the proof still holds" while
# re-presenting a record that said something else.
carry_recorded_before="$(jq -r '.carry.change_id' "$state")"
jq '.carry.change_id = "0000000000000000000000000000000000000001"' "$state" >"${state}.next"
mv "${state}.next" "$state"
run_carry "$carry_merged_head"
assert_carry 17 not-carried "re-carry against a record that no longer matches"
case "$carry_out" in
*"no longer describes this head"*) ;;
*) fail "the refusal must name the record/proof mismatch: $carry_out" ;;
esac
jq --arg id "$carry_recorded_before" '.carry.change_id = $id' "$state" >"${state}.next"
mv "${state}.next" "$state"

echo "==> check re-derives what the cycle attests, then runs the ordinary scan"
run_check_in_carry_repo '2026-07-31T08:05:00Z'
assert_status 0 clean
[ "$(printf '%s' "$check_out" | jq -r '.carried.attests_head')" = "$carry_merged_head" ] ||
    fail "a carrying cycle must disclose what it attests: $check_out"
# `head` stays the CYCLE's head, and so does the receipt: this is the ordinary
# scan of the ordinary cycle, which is exactly what makes the receipt honest.
[ "$(printf '%s' "$check_out" | jq -r '.head')" = "$carry_origin_head" ] ||
    fail "a carrying cycle still reports its own head: $check_out"
[ "$(printf '%s' "$check_out" | jq -r '.accepted.reviewed_commit')" = "$carry_origin_head" ] ||
    fail "the receipt must name the commit the reviewer actually read: $check_out"
[ "$(printf '%s' "$check_out" | jq -r '.accepted.id')" = 77 ] ||
    fail "the receipt must be the cycle's own evidence: $check_out"
[ "$(jq -r '.last_reviewed_base_sha' "$state")" = "$carry_base_one" ] ||
    fail "re-checking must not re-corroborate the reviewed base against the moved one: $(cat "$state")"

echo "==> diff display preferences in the re-deriving checkout cannot move the identity"
# Integration cycle 3 (claude), finding `integration-r3-claude-1` (confirmed
# P2, REPRODUCED): the carry recorded its identity above under a default
# config. Every key below changed the hashed text when unpinned; the re-check
# must still derive the SAME identity, or an unchanged change is reported as
# moved. One case for all five, so a key dropped from the pin list fails it.
carry_knobs="diff.srcPrefix=i/ diff.dstPrefix=w/ diff.interHunkContext=10 diff.suppressBlankEmpty=true"
printf 'g.txt\nf.txt\n' >"${test_tmp}/carry-order"
for carry_kv in $carry_knobs "diff.orderFile=${test_tmp}/carry-order"; do
    git -C "$carry_repo" config "${carry_kv%%=*}" "${carry_kv#*=}"
done
run_check_in_carry_repo '2026-07-31T08:05:00Z'
for carry_kv in $carry_knobs diff.orderFile=; do
    git -C "$carry_repo" config --unset "${carry_kv%%=*}"
done
assert_status 0 clean

echo "==> attributes in the re-deriving checkout cannot move the identity"
# Integration cycle 5 (claude), finding `integration-r5-claude-1` (confirmed
# P2, REPRODUCED): attributes are read from the WORKING TREE and from
# core.attributesFile, not from the commits diffed, and `-diff` turns the text
# hunk into a binary patch. Premise first: unpinned, this attribute really
# does change the hashed text — or the case proves nothing.
printf 'f.txt -diff\n' >"${carry_repo}/.gitattributes"
printf 'f.txt -diff\n' >"${test_tmp}/carry-global-attributes"
carry_unpinned_attr="$(git -C "$carry_repo" diff --no-color --full-index \
    "${carry_base_one}...${carry_origin_head}" | git -C "$carry_repo" hash-object -t blob --stdin)"
rm -f "${carry_repo}/.gitattributes"
carry_unpinned_plain="$(git -C "$carry_repo" diff --no-color --full-index \
    "${carry_base_one}...${carry_origin_head}" | git -C "$carry_repo" hash-object -t blob --stdin)"
[ "$carry_unpinned_attr" != "$carry_unpinned_plain" ] ||
    fail "a -diff attribute must change the UNPINNED diff text, or this case cannot catch the drift"
printf 'f.txt -diff\n' >"${carry_repo}/.gitattributes"
git -C "$carry_repo" config core.attributesFile "${test_tmp}/carry-global-attributes"
run_check_in_carry_repo '2026-07-31T08:05:00Z'
rm -f "${carry_repo}/.gitattributes"
git -C "$carry_repo" config --unset core.attributesFile
assert_status 0 clean

echo "==> a local info/attributes override is refused, like a graft"
carry_info_attributes="$(git -C "$carry_repo" rev-parse --path-format=absolute --git-path info/attributes)"
mkdir -p "$(dirname "$carry_info_attributes")"
printf 'f.txt -diff\n' >"$carry_info_attributes"
run_carry "$carry_merged_head"
rm -f "$carry_info_attributes"
assert_carry 17 not-carried "local info/attributes override"
case "$carry_out" in
*"info/attributes"*) ;;
*) fail "the refusal must name info/attributes as the reason: $carry_out" ;;
esac

echo "==> a finding that lands on the reviewed head AFTER the carry still blocks"
# The case the carry must not create: the reviewed head is never looked at
# again, so a late finding is invisible and promotion passes. Because the cycle
# never moved, this is not a special path at all — it is the ordinary scan
# finding an ordinary finding, and `settle` can answer it on this same state.
jq -cn --argjson id "$actor_id" --arg login "$actor_login" \
    --arg prefix "$carry_origin_head" \
    '[[{id:77,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:02Z",
        body:("Codex Review: Didn\u0027t find any major issues.\n\n**Reviewed commit:** `" + $prefix[0:10] + "`")},
       {id:78,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:03:00Z",
        body:("**P1** a real defect found late\n\n**Reviewed commit:** `" + $prefix[0:10] + "`")}]]' \
    >"${fixtures}/comments.pages.json"
run_check_in_carry_repo '2026-07-31T08:05:00Z'
[ "$check_rc" -eq 10 ] ||
    fail "a late finding on the reviewed head must block the carried head, got rc $check_rc: $check_out"

echo "==> a late finding makes a FURTHER carry refuse, not cite the stale clean"
# Integration cycle 2, finding `integration-r2-claude-2` (confirmed P2): the
# carry guard in `mark_terminally_reviewed` suppressed the whole marker, so the
# `findings` verdict from the case above never reached
# `last_reviewed_verdict`. A second carry then read `clean`, passed every other
# guard, and reported "the clean verdict for <O> attests <H2> with no cycle
# spent" for a cycle whose live verdict was findings.
#
# The state here is the one the previous case left: carried, and re-checked
# into findings by the late P1 still sitting in the comments fixture.
[ "$(jq -r '.last_reviewed_verdict' "$state")" = findings ] ||
    fail "the late finding must have been recorded as the verdict class, got $(jq -r '.last_reviewed_verdict' "$state")"
[ "$(jq -r '.last_reviewed_base_sha' "$state")" = "$carry_base_one" ] ||
    fail "recording the verdict must NOT re-corroborate the reviewed base against the moved one: $(jq -r '.last_reviewed_base_sha' "$state")"
carry_fixtures "$carry_moved_head" "$carry_base_two" "$carry_origin_head"
run_carry "$carry_moved_head"
assert_carry 17 not-carried "further carry after a late finding"
case "$carry_out" in
*"last recorded verdict: findings"*) ;;
*) fail "the refusal must cite the findings verdict, not something else: $carry_out" ;;
esac

echo "==> a settled late finding is judged on a carried cycle exactly as on an ordinary one"
# Integration cycle 4, finding `integration-r4-codex-cloud-1` (confirmed P1):
# the case above records `findings`, and `check`'s pre-scan guard demanded a
# CLEAN recorded verdict — so once a late finding landed, every later `check`
# exited 2 before it could see a settlement, and the documented settle path
# for a carried cycle could never converge.
#
# The property is PARITY, not a particular verdict: what a settled finding
# means for the cycle is the ordinary checker's rule, and a carry must neither
# strand the cycle outside that rule nor change its outcome. So the same
# evidence and the same settlement are judged twice — once on the carried
# cycle, once on an ordinary one at the same head — and must agree.
write_late_finding_fixtures() {
    jq -cn --argjson id "$actor_id" --arg login "$actor_login" \
        --arg prefix "$carry_origin_head" \
        '[[{id:77,user:{id:$id,login:$login},
            created_at:"2026-07-31T08:00:02Z",
            body:("Codex Review: Didn\u0027t find any major issues.\n\n**Reviewed commit:** `" + $prefix[0:10] + "`")},
           {id:78,user:{id:$id,login:$login},
            created_at:"2026-07-31T08:03:00Z",updated_at:"2026-07-31T08:03:00Z",
            issue_url:"https://api.github.com/repos/example/repo/issues/493",
            body:("**P1** a real defect found late\n\n**Reviewed commit:** `" + $prefix[0:10] + "`")}]]' \
        >"${fixtures}/comments.pages.json"
    # `settle` reads the one comment by ID; the list `check` classifies must
    # carry the SAME object, edit timestamp included.
    jq -c '.[0][1]' "${fixtures}/comments.pages.json" >"${fixtures}/comment-78.json"
}
settle_late_finding() {
    set +e
    settle_out="$("$helper" settle --state "$state" --actor-id "$actor_id" \
        --surface comment --id 78 --disposition declined \
        --note "verified against the code: not reproducible" --now '2026-07-31T08:04:00Z' 2>&1)"
    settle_rc=$?
    set -e
    [ "$settle_rc" -eq 0 ] || fail "settling the late finding must succeed, got rc $settle_rc: $settle_out"
}
carry_fixtures "$carry_merged_head" "$carry_base_two" "$carry_origin_head"
write_late_finding_fixtures
[ "$(jq -r '.carry.attests_head' "$state")" = "$carry_merged_head" ] ||
    fail "this case needs the state the late-finding case left: still carrying $carry_merged_head"
settle_late_finding
run_check_in_carry_repo '2026-07-31T08:05:00Z'
carried_rc=$check_rc carried_out=$check_out
[ "$carried_rc" -ne 2 ] ||
    fail "a settled late finding must not strand a carried cycle as indeterminate: $carried_out"
# The ordinary twin: the same cycle, never carried, at the reviewed head.
seed_origin_cycle
carry_fixtures "$carry_origin_head" "$carry_base_one"
write_late_finding_fixtures
settle_late_finding
run_check '2026-07-31T08:05:00Z'
[ "$check_rc" -eq "$carried_rc" ] ||
    fail "a carried cycle must judge a settled finding as an ordinary one does: carried rc $carried_rc ($carried_out), ordinary rc $check_rc ($check_out)"
[ "$(printf '%s' "$carried_out" | jq -r '.status')" = "$(printf '%s' "$check_out" | jq -r '.status')" ] ||
    fail "carried and ordinary cycles must reach the same status: $carried_out vs $check_out"
rm -f "${fixtures}/comment-78.json"

echo "==> hunk-header funcname context cannot move the identity"
# Integration cycle 5 (codex-cloud, attempt 2), finding
# `integration-r5-codex-cloud-1` (confirmed P2, REPRODUCED): the text after a
# hunk header's closing `@@` is chosen by `diff.<driver>.xfuncname`, and a
# file with NO driver attribute still uses the built-in default, which
# `diff.default.xfuncname` rewrites. The carry fixtures above all edit near
# the top of a file, where no header carries funcname text, so this builds its
# own: an edit far enough down that git fills the header in.
xf_commit() { # $1 tree-ish to start from, $2 path, $3 content file, $4.. parents
    xf_src=$1 xf_path=$2 xf_file=$3
    shift 3
    xf_parents=
    for xf_p in "$@"; do xf_parents="$xf_parents -p $xf_p"; done
    GIT_INDEX_FILE="${test_tmp}/xf-index" git -C "$carry_repo" read-tree "$xf_src"
    xf_blob="$(git -C "$carry_repo" hash-object -w "$xf_file")"
    GIT_INDEX_FILE="${test_tmp}/xf-index" git -C "$carry_repo" update-index --add \
        --cacheinfo "100644,${xf_blob},${xf_path}"
    xf_tree="$(GIT_INDEX_FILE="${test_tmp}/xf-index" git -C "$carry_repo" write-tree)"
    # shellcheck disable=SC2086 # the parent flags are deliberately split
    git -C "$carry_repo" commit-tree "$xf_tree" $xf_parents -m "funcname fixture"
}
{
    for xf_i in 1 2 3 4 5 6; do printf 'line%s\n' "$xf_i"; done
    printf 'FUNC main\n'
    for xf_i in 1 2 3 4 5 6; do printf 'body%s\n' "$xf_i"; done
} >"${test_tmp}/xf-long"
sed 's/^body5$/BODY5/' "${test_tmp}/xf-long" >"${test_tmp}/xf-long-edited"
printf 'base-only\n' >"${test_tmp}/xf-other"
xf_base_one="$(xf_commit "$carry_base_one" long.txt "${test_tmp}/xf-long" "$carry_base_one")"
xf_origin="$(xf_commit "$xf_base_one" long.txt "${test_tmp}/xf-long-edited" "$xf_base_one")"
xf_base_two="$(xf_commit "$xf_base_one" other.txt "${test_tmp}/xf-other" "$xf_base_one")"
xf_merged="$(xf_commit "$xf_base_two" long.txt "${test_tmp}/xf-long-edited" "$xf_origin" "$xf_base_two")"
# Premise: unpinned, the config really does change the header text.
xf_plain="$(git -C "$carry_repo" diff --no-color "${xf_base_one}...${xf_origin}" | grep '^@@')"
xf_config="$(git -C "$carry_repo" -c 'diff.default.xfuncname=^FUNC.*' diff --no-color \
    "${xf_base_one}...${xf_origin}" | grep '^@@')"
[ "$xf_plain" != "$xf_config" ] ||
    fail "diff.default.xfuncname must change the UNPINNED hunk header, or this case proves nothing: $xf_plain"
seed_reviewed_state "$xf_origin" "$xf_origin" "$xf_base_one" clean run-a
carry_fixtures "$xf_merged" "$xf_base_two" "$xf_origin"
run_carry "$xf_merged"
assert_carry 0 carried "funcname fixture carry"
# Re-carrying the same head re-derives BOTH identities and compares them with
# the recorded one — so a config that moved the bytes would refuse here.
git -C "$carry_repo" config diff.default.xfuncname '^FUNC.*'
run_carry "$xf_merged"
git -C "$carry_repo" config --unset diff.default.xfuncname
assert_carry 0 carried "funcname context under a different xfuncname"

echo "==> a carried proof cannot be re-derived from a checkout without the history"
seed_origin_cycle
carry_fixtures "$carry_merged_head" "$carry_base_two" "$carry_origin_head"
run_carry "$carry_merged_head"
assert_carry 0 carried "foreign-checkout setup"
run_check "$request_time"
assert_status 2 indeterminate

echo "==> check refuses a carry record missing the identity it proved"
# The record is the whole claim, so one missing field is not a weaker proof —
# it is no proof, and `read_state` rejects it as malformed rather than letting
# `check` reach a softer verdict on it.
jq 'del(.carry.change_id)' "$state" >"${state}.next"
mv "${state}.next" "$state"
run_check_in_carry_repo '2026-07-31T08:05:00Z'
[ "$check_rc" -eq 2 ] ||
    fail "a carry record with no identity must be refused, got rc $check_rc: $check_out"
case "$check_out" in
*"malformed state file"*) ;;
*) fail "an incomplete carry record must be named as malformed: $check_out" ;;
esac

echo "==> check refuses a carry record whose identity no longer holds"
seed_origin_cycle
carry_fixtures "$carry_merged_head" "$carry_base_two" "$carry_origin_head"
run_carry "$carry_merged_head"
assert_carry 0 carried "tampered-identity setup"
jq '.carry.change_id = "4444444444444444444444444444444444444444"' "$state" >"${state}.next"
mv "${state}.next" "$state"
run_check_in_carry_repo '2026-07-31T08:05:00Z'
assert_status 2 indeterminate

echo "==> a relocated identical hunk is a DIFFERENT change, though patch-id collides"
carry_fixtures "$carry_relocate_b" "$carry_base_two" "$carry_relocate_a"
seed_reviewed_state "$carry_relocate_a" "$carry_relocate_a" "$carry_base_one" clean run-a
run_carry "$carry_relocate_b"
assert_carry 17 not-carried "relocated hunk"
# The refusal must be the IDENTITY, not ancestry or anything earlier — that is
# the difference between testing the finding and testing the fixture.
case "$carry_out" in
*"the change moved"*) ;;
*) fail "the relocated hunk must be refused on identity, not on an earlier guard: $carry_out" ;;
esac

echo "==> a submodule display preference cannot abbreviate a gitlink into a collision"
# Integration cycle 3, finding `integration-r3-codex-cloud-3` (confirmed P2,
# REPRODUCED): `diff.submodule=log` is a checkout preference `--full-index`
# does not override, and it renders a pointer move as
# `Submodule sub 1111111...2222222` — seven hex digits of each side. Two
# DIFFERENT pointer transitions sharing those prefixes then hash identically.
# Gitlinks need not name objects that exist, so the collision is built
# directly: the reviewed change moves the pointer 1111111a… → 2222222a…, and
# a real catch-up merge (reviewed head an ancestor, every other guard passing)
# resolves it to 1111111b… → 2222222b….
sm_commit() { # $1 parent tree-ish, $2 gitlink sha, $3.. parents
    sm_tree_src=$1 sm_link=$2
    shift 2
    sm_parents=
    for sm_p in "$@"; do sm_parents="$sm_parents -p $sm_p"; done
    GIT_INDEX_FILE="${test_tmp}/sm-index" git -C "$carry_repo" read-tree "$sm_tree_src"
    GIT_INDEX_FILE="${test_tmp}/sm-index" git -C "$carry_repo" update-index --add \
        --cacheinfo "160000,${sm_link},sub"
    sm_new_tree="$(GIT_INDEX_FILE="${test_tmp}/sm-index" git -C "$carry_repo" write-tree)"
    # shellcheck disable=SC2086 # the parent flags are deliberately split
    git -C "$carry_repo" commit-tree "$sm_new_tree" $sm_parents -m "submodule pointer"
}
sm_a1=1111111aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
sm_a2=2222222aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
sm_b1=1111111bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
sm_b2=2222222bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
sm_base_one="$(sm_commit "$carry_base_one" "$sm_a1" "$carry_base_one")"
sm_origin="$(sm_commit "$sm_base_one" "$sm_a2" "$sm_base_one")"
sm_base_two="$(sm_commit "$sm_base_one" "$sm_b1" "$sm_base_one")"
sm_merged="$(sm_commit "$sm_base_two" "$sm_b2" "$sm_origin" "$sm_base_two")"
git -C "$carry_repo" config diff.submodule log
# Premise: under the preference, the two DIFFERENT changes really do render
# identically — or this case is not testing the finding.
[ "$(git -C "$carry_repo" diff --no-ext-diff --full-index "${sm_base_one}...${sm_origin}" |
    git -C "$carry_repo" hash-object -t blob --stdin)" = \
    "$(git -C "$carry_repo" diff --no-ext-diff --full-index "${sm_base_two}...${sm_merged}" |
        git -C "$carry_repo" hash-object -t blob --stdin)" ] ||
    fail "the submodule fixture must COLLIDE under diff.submodule=log, or it proves nothing"
git -C "$carry_repo" --no-replace-objects merge-base --is-ancestor "$sm_origin" "$sm_merged" ||
    fail "the submodule fixture must be a catch-up DESCENDANT, or ancestry refuses it first"
carry_fixtures "$sm_merged" "$sm_base_two" "$sm_origin"
seed_reviewed_state "$sm_origin" "$sm_origin" "$sm_base_one" clean run-a
run_carry "$sm_merged"
git -C "$carry_repo" config --unset diff.submodule
assert_carry 17 not-carried "abbreviated submodule pointer"
case "$carry_out" in
*"the change moved"*) ;;
*) fail "the submodule pointer move must be refused on identity, not on an earlier guard: $carry_out" ;;
esac

echo "==> one byte of the reviewed change forces a fresh cycle"
carry_fixtures "$carry_moved_head" "$carry_base_two" "$carry_origin_head"
seed_reviewed_state "$carry_origin_head" "$carry_origin_head" "$carry_base_one" clean run-a
run_carry "$carry_moved_head"
assert_carry 17 not-carried "one byte changed"
[ "$(jq -r '.phase' "$state")" = attached ] ||
    fail "a refused carry must leave the state untouched: $(cat "$state")"
[ "$(jq -r '.head' "$state")" = "$carry_origin_head" ] ||
    fail "a refused carry must not move the head: $(cat "$state")"

echo "==> a whitespace-only reformat of the reviewed hunk forces a fresh cycle"
carry_fixtures "$carry_whitespace_head" "$carry_base_two" "$carry_origin_head"
seed_reviewed_state "$carry_origin_head" "$carry_origin_head" "$carry_base_one" clean run-a
run_carry "$carry_whitespace_head"
assert_carry 17 not-carried "whitespace-only change"

echo "==> an identical patch on rewritten history is not a base catch-up"
carry_fixtures "$carry_rebased_head" "$carry_base_two" "$carry_origin_head"
seed_reviewed_state "$carry_origin_head" "$carry_origin_head" "$carry_base_one" clean run-a
run_carry "$carry_rebased_head"
assert_carry 17 not-carried "rebased head"
case "$carry_out" in
*"is not an ancestor"*) ;;
*) fail "a rebased head must be refused for ancestry, not for identity: $carry_out" ;;
esac

echo "==> an empty reviewed change has no identity to carry"
# Both premises asserted: the reviewed head really is empty against its base,
# and the catch-up really descends from it — otherwise an earlier guard, not
# the empty-identity refusal, is what this case measures.
[ -z "$(git -C "$carry_repo" diff "${carry_base_one}...${carry_empty_head}")" ] ||
    fail "the empty-diff fixture is not empty, so this case cannot reach the empty-identity refusal"
git -C "$carry_repo" --no-replace-objects merge-base --is-ancestor \
    "$carry_empty_head" "$carry_empty_merged" ||
    fail "the empty-diff catch-up must descend from the reviewed head, or ancestry refuses it first"
carry_fixtures "$carry_empty_merged" "$carry_base_two" "$carry_empty_head"
seed_reviewed_state "$carry_empty_head" "$carry_empty_head" "$carry_base_one" clean run-a
run_carry "$carry_empty_merged"
assert_carry 17 not-carried "empty diff"
case "$carry_out" in
*"is empty"*) ;;
*) fail "an empty change must be refused for HAVING NO IDENTITY, not by an earlier guard: $carry_out" ;;
esac

echo "==> a force-push over an already-attested head is a rewrite, not a catch-up"
# Challenge round 3, finding `challenge-r3-codex-adversarial-2` (confirmed P1):
# the reviewed head is an ancestor of BOTH merges, so anchoring ancestry only
# there let a chain launder a rewrite — and then record `from_head` naming a
# commit no longer in the branch's history, provenance the gate promotes byte
# for byte. Every hop is anchored to the head it last attested as well.
seed_origin_cycle
carry_fixtures "$carry_merged_head" "$carry_base_two" "$carry_origin_head"
run_carry "$carry_merged_head"
assert_carry 0 carried "chain setup"
[ "$(git -C "$carry_repo" merge-base --is-ancestor "$carry_origin_head" "$carry_rewritten_head" &&
    echo yes)" = yes ] ||
    fail "the rewrite fixture must still descend from the reviewed head, or it proves nothing"
git -C "$carry_repo" merge-base --is-ancestor "$carry_merged_head" "$carry_rewritten_head" 2>/dev/null &&
    fail "the rewrite fixture must NOT descend from the already-attested head, or it proves nothing"
carry_fixtures "$carry_rewritten_head" "$carry_base_two" "$carry_origin_head"
run_carry "$carry_rewritten_head"
assert_carry 17 not-carried "force-push over an attested head"
case "$carry_out" in
*"$carry_merged_head is not an ancestor"*) ;;
*) fail "the refusal must name the attested head that was rewritten away: $carry_out" ;;
esac

echo "==> a base retargeted DURING the check invalidates the attestation"
# Challenge round 3, finding `challenge-r3-codex-adversarial-1`, and round 4's
# `challenge-r4-codex-adversarial-1` which showed the first version of THIS
# CASE was vacuous: the identity is a function of (base, head) and every
# liveness check compares the head alone, so a retarget under an unchanged head
# changes the three-dot diff. Retargeting before the check would be caught by
# any implementation that looked once, anywhere; the defect is the INTERVAL
# between looking and emitting, so the retarget has to land inside it.
#
# Constructing the interval takes a little care, and the care is the point.
# An inline finding on the reviewed head makes `check` fetch the PR once for
# its author BEFORE it reaches a verdict, so `pr-json-after 1` gives that first
# read the honest payload and the retargeted one to every read after it. The
# verification's own read is therefore strictly later than a read the check has
# already taken — which is exactly the shape a cached or early-derived value
# would get wrong, and exactly what the previous version of this case failed to
# construct.
seed_origin_cycle
carry_fixtures "$carry_merged_head" "$carry_base_two" "$carry_origin_head"
run_carry "$carry_merged_head"
assert_carry 0 carried "retarget setup"
jq -cn --argjson id "$actor_id" --arg login "$actor_login" \
    --arg head "$carry_origin_head" \
    '[[{id:88,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:03Z",
        commit_id:$head,original_commit_id:$head,
        body:"P1: a finding, so the PR is fetched before any verdict"}]]' \
    >"${fixtures}/inline.pages.json"
jq --arg base "$carry_base_one" '.base.sha = $base' "${fixtures}/pr.json" \
    >"${fixtures}/pr-late.json"
printf '1' >"${fixtures}/pr-json-after"
rm -f "${fixtures}/pulls-call-count"
run_check_in_carry_repo '2026-07-31T08:05:00Z'
assert_status 2 indeterminate
case "$check_out" in
*"no longer attests"*) ;;
*) fail "a mid-check retarget must be named as the attestation failing: $check_out" ;;
esac
# Two reads happened, and the verification took the SECOND one. A single early
# read would have seen only the honest payload and reported findings.
[ "$(cat "${fixtures}/pulls-call-count")" -ge 2 ] ||
    fail "the interval was never constructed: only $(cat "${fixtures}/pulls-call-count") PR read(s) happened, so this case cannot distinguish an early derivation from a late one"
rm -f "${fixtures}/pr-json-after" "${fixtures}/pulls-call-count" "${fixtures}/pr-late.json"

echo "==> a repaired carry record whose immediate hop was rewritten is refused"
# Review round 2, finding `review-r2-codex-verification-1` (confirmed P2):
# `carry` anchors every hop to the head it last attested AND to the reviewed
# one; `check` was only re-proving the reviewed one. State that is repaired or
# restored could therefore pass `check` on a rewrite `carry` itself refuses.
#
# This state cannot be reached through `carry` — that is the point — so it is
# constructed directly, the way the fractional-generation case is. The recorded
# `from_head` is a commit the attested head does not descend from, while the
# REVIEWED head still does, so only the second anchor can produce the refusal.
seed_origin_cycle
carry_fixtures "$carry_merged_head" "$carry_base_two" "$carry_origin_head"
run_carry "$carry_merged_head"
assert_carry 0 carried "rewritten-hop setup"
git -C "$carry_repo" --no-replace-objects merge-base --is-ancestor \
    "$carry_origin_head" "$carry_merged_head" ||
    fail "the reviewed head must still be an ancestor, or the FIRST anchor refuses and this case proves nothing"
git -C "$carry_repo" --no-replace-objects merge-base --is-ancestor \
    "$carry_rewritten_head" "$carry_merged_head" 2>/dev/null &&
    fail "the substituted from_head must NOT be an ancestor, or there is nothing for the second anchor to catch"
jq --arg h "$carry_rewritten_head" '.carry.from_head = $h' "$state" >"${state}.next"
mv "${state}.next" "$state"
run_check_in_carry_repo '2026-07-31T08:05:00Z'
assert_status 2 indeterminate
case "$check_out" in
*"$carry_rewritten_head is no longer an ancestor"*) ;;
*) fail "the refusal must name the rewritten hop, not the reviewed head: $check_out" ;;
esac

echo "==> a head that moves DURING the re-derivation is not published as a verdict"
# Review round 2, finding `review-r2-codex-verification-2` (confirmed P2): the
# pair was read once and then hashed, so a retarget during the hashing itself
# would have been published. The verifier now re-reads afterwards and requires
# both unchanged — and because nothing is derived after that read, only
# compared, this is the END of the interval rather than one more step along it.
#
# `pr-json-after 1` gives the verifier's FIRST read the honest payload and its
# SECOND — the post-hash confirmation — the moved one, which is precisely the
# window the finding describes.
seed_origin_cycle
carry_fixtures "$carry_merged_head" "$carry_base_two" "$carry_origin_head"
run_carry "$carry_merged_head"
assert_carry 0 carried "mid-derivation move setup"
jq --arg h "$carry_moved_head" '.head.sha = $h' "${fixtures}/pr.json" \
    >"${fixtures}/pr-late.json"
printf '1' >"${fixtures}/pr-json-after"
rm -f "${fixtures}/pulls-call-count"
run_check_in_carry_repo '2026-07-31T08:05:00Z'
assert_status 2 indeterminate
case "$check_out" in
*"moved while this cycle's attestation was being re-derived"*) ;;
*) fail "a move during the re-derivation must be named as such: $check_out" ;;
esac
[ "$(cat "${fixtures}/pulls-call-count")" -ge 2 ] ||
    fail "the verifier must read the pair TWICE, or the post-hash confirmation does not exist"
rm -f "${fixtures}/pr-json-after" "${fixtures}/pulls-call-count" "${fixtures}/pr-late.json"

echo "==> a quota-exhausted cycle cannot be carried"
# Challenge round 4, finding `challenge-r4-codex-adversarial-2` (confirmed P1):
# a cycle recorded clean can LATER receive a usage-limit reply, which exit 15
# persists while leaving the clean verdict in place. Carrying it skips the
# fresh trigger and replays that terminal on the new head, so the documented
# recovery — push a new commit — cannot recover: the new commit is carried
# rather than reserved, and the run is stuck at a terminal it can never clear.
carry_fixtures "$carry_merged_head" "$carry_base_two" "$carry_origin_head"
seed_reviewed_state "$carry_origin_head" "$carry_origin_head" "$carry_base_one" clean run-a
jq '.quota_exhausted_at = "2026-07-31T08:04:00Z"' "$state" >"${state}.next"
mv "${state}.next" "$state"
run_carry "$carry_merged_head"
assert_carry 17 not-carried "quota-exhausted cycle"
case "$carry_out" in
*"exhausted usage limit"*) ;;
*) fail "the refusal must name the usage limit: $carry_out" ;;
esac

echo "==> a carry recorded under another identity algorithm is malformed state"
# gemini-code-assist review of d3656eeb (inline, medium): the state reader did
# not check `.carry.algorithm`. A check was added in 920157fe, but no case
# exercised it, so deleting it left the suite green. A record from a different
# identity scheme would otherwise be compared as if its change_id meant the
# same thing this helper's does.
seed_origin_cycle
carry_fixtures "$carry_merged_head" "$carry_base_two" "$carry_origin_head"
run_carry "$carry_merged_head"
assert_carry 0 carried "foreign-algorithm setup"
jq '.carry.algorithm = "git-patch-id-verbatim/three-dot"' "$state" >"${state}.next"
mv "${state}.next" "$state"
run_check_in_carry_repo '2026-07-31T08:05:00Z'
[ "$check_rc" -eq 2 ] ||
    fail "a carry under another identity algorithm must be refused as malformed, got rc $check_rc: $check_out"
case "$check_out" in
*"malformed state file"*) ;;
*) fail "a foreign identity algorithm must be named as malformed: $check_out" ;;
esac

echo "==> a fractional carry generation is malformed state, not a budget"
# Challenge round 4, finding `challenge-r4-codex-adversarial-3` (confirmed P2):
# jq's `number` admits 1.5, which then reaches shell integer arithmetic and
# aborts outside the documented exit-17 path, and would disclose a record the
# result schema rejects.
seed_origin_cycle
carry_fixtures "$carry_merged_head" "$carry_base_two" "$carry_origin_head"
run_carry "$carry_merged_head"
assert_carry 0 carried "fractional-generation setup"
jq '.carry.generation = 1.5' "$state" >"${state}.next"
mv "${state}.next" "$state"
run_check_in_carry_repo '2026-07-31T08:05:00Z'
[ "$check_rc" -eq 2 ] ||
    fail "a fractional generation must be refused as malformed, got rc $check_rc: $check_out"
case "$check_out" in
*"malformed state file"*) ;;
*) fail "a fractional generation must be named as malformed: $check_out" ;;
esac

echo "==> a cycle still in flight has nothing to carry"
# `reserved` is the write-ahead record taken before a trigger is posted, and an
# `attached` head with no verdict is a live cycle. Neither has produced a
# verdict, so neither can attest anything.
# Review round 1, finding `review-r1-codex-verification-1` (confirmed P2): the
# first version of this case ALSO moved `.head`, so the head mismatch fired
# first and the phase was never the reason for the refusal. Isolate it — change
# the phase and nothing else, so only the phase check can produce the failure.
carry_fixtures "$carry_merged_head" "$carry_base_two" "$carry_origin_head"
seed_reviewed_state "$carry_origin_head" "$carry_origin_head" "$carry_base_one" clean run-a
jq '.phase = "reserved"' "$state" >"${state}.next"
mv "${state}.next" "$state"
[ "$(jq -r '.last_reviewed_head' "$state")" = "$(jq -r '.head' "$state")" ] ||
    fail "this case must leave the verdict marker INTACT, or it is testing the head check again"
run_carry "$carry_merged_head"
assert_carry 17 not-carried "in-flight reserved cycle"
case "$carry_out" in
*"phase reserved"*) ;;
*) fail "the refusal must name the reserved phase, not something else: $carry_out" ;;
esac

echo "==> a diff driver cannot decide what the change is"
# Not determinism — a trust boundary. The `diff=` attribute is branch content,
# so without `--no-ext-diff` the branch under review would have a say in what
# its own diff looks like. Measured on this fixture: an UNPINNED `git diff`
# dies on the driver and hashes to the EMPTY blob, which would make every head
# digest identically and therefore every pair carry. Two independent guards
# stop it — the flag, and the empty-diff refusal behind it.
carry_fixtures "$carry_merged_head" "$carry_base_two" "$carry_origin_head"
seed_reviewed_state "$carry_origin_head" "$carry_origin_head" "$carry_base_one" clean run-a
git -C "$carry_repo" config diff.evil.command /nonexistent/diff-driver
printf 'f.txt diff=evil\n' >"${carry_repo}/.gitattributes"
# The unpinned diff DIES on the driver, so its failure is tolerated here on
# purpose: what is being measured is the bytes a naive implementation would
# have hashed, which is exactly nothing.
unpinned="$({ git -C "$carry_repo" diff "${carry_base_one}...${carry_origin_head}" 2>/dev/null || true; } |
    git -C "$carry_repo" hash-object -t blob --stdin)"
[ "$unpinned" = e69de29bb2d1d6434b8b29ae775ad8c2e48c5391 ] ||
    fail "the hostile-driver fixture must make an UNPINNED diff collapse to the empty blob, or it proves nothing (got $unpinned)"
run_carry "$carry_merged_head"
assert_carry 0 carried "hostile diff driver"
rm -f "${carry_repo}/.gitattributes"
git -C "$carry_repo" config --unset diff.evil.command

echo "==> a replace ref cannot redefine the history the identity is taken from"
# Review round 1, finding `review-r1-codex-verification-2` (confirmed P2): the
# case below claims to cover replacement objects AND grafts, and only ever
# created `info/grafts` — so `--no-replace-objects` could be removed with the
# suite staying green, leaving the documented behaviour unprotected.
#
# `refs/replace` is the live half and it works differently from grafts: git
# APPLIES it transparently, so the right assertion is not a refusal but that
# the identity is computed from the REAL objects. The replacement here points
# the reviewed head at a commit whose diff differs, so honouring it would
# change the identity and refuse the carry. The carry must still succeed.
carry_fixtures "$carry_merged_head" "$carry_base_two" "$carry_origin_head"
seed_reviewed_state "$carry_origin_head" "$carry_origin_head" "$carry_base_one" clean run-a
git -C "$carry_repo" replace --force "$carry_origin_head" "$carry_moved_head"
[ -n "$(git -C "$carry_repo" replace -l)" ] ||
    fail "the replace-ref fixture was not created, so this case proves nothing"
# Prove the replacement WOULD change the answer if it were honoured.
# Ambient GIT_NO_REPLACE_OBJECTS would neutralise the replace ref and make both
# diffs match, so unset it locally for this case and restore it afterward.
orig_no_replace="${GIT_NO_REPLACE_OBJECTS+set}"
orig_no_replace_val="${GIT_NO_REPLACE_OBJECTS-}"
unset GIT_NO_REPLACE_OBJECTS
replaced_id="$(git -C "$carry_repo" diff --full-index -U3 \
    "${carry_base_one}...${carry_origin_head}" | git -C "$carry_repo" hash-object -t blob --stdin)"
true_id="$(git -C "$carry_repo" --no-replace-objects diff --full-index -U3 \
    "${carry_base_one}...${carry_origin_head}" | git -C "$carry_repo" hash-object -t blob --stdin)"
[ "$replaced_id" != "$true_id" ] ||
    fail "the replace ref does not change the diff, so this case cannot detect a missing --no-replace-objects"
run_carry "$carry_merged_head"
assert_carry 0 carried "replace ref ignored"
git -C "$carry_repo" replace -d "$carry_origin_head"
if [ "$orig_no_replace" = "set" ]; then
    export GIT_NO_REPLACE_OBJECTS="$orig_no_replace_val"
fi

echo "==> a graft in a PLAIN repo is caught when --repo-dir is not the cwd"
# Integration cycle 2, finding `integration-r2-claude-1` (confirmed P1,
# REPRODUCED): `--git-path` prints a path RELATIVE to the git process's cwd,
# and in a plain repository that is `.git/info/grafts` — while the `[ -e ]`
# that follows is evaluated by the shell, whose cwd is elsewhere. The graft was
# therefore missed for every plain-repo carry, which is the configuration
# `--codex-repo-dir` exists for and the one THIS SUITE uses: it `cd`s to
# `$test_repo` while the carry fixtures live in `$carry_repo`.
#
# The linked-worktree case below cannot catch it — that path comes back
# absolute — so this case drives the plain repo explicitly, and asserts the
# premise that makes it meaningful: that the suite's cwd is a DIFFERENT
# repository from the one under test.
[ "$(git rev-parse --show-toplevel)" != "$(git -C "$carry_repo" rev-parse --show-toplevel)" ] ||
    fail "this case needs the caller cwd to be a different repo from --repo-dir, or it cannot detect a relative path"
carry_fixtures "$carry_merged_head" "$carry_base_two" "$carry_origin_head"
seed_reviewed_state "$carry_origin_head" "$carry_origin_head" "$carry_base_one" clean run-a
carry_plain_git="$(git -C "$carry_repo" rev-parse --path-format=absolute --git-dir)"
# Integration cycle 3 (claude), finding `integration-r3-claude-4` (P3): a
# foreign cwd only makes a RELATIVE path harmful, so the case must also prove
# git really returns one here — otherwise it passes with
# `--path-format=absolute` deleted, for a reason that does not generalize.
case "$(git -C "$carry_repo" rev-parse --git-path info/grafts)" in
/*) fail "this case needs --git-path to return a RELATIVE path for a plain repo, or it cannot catch the bug it guards" ;;
esac
mkdir -p "${carry_plain_git}/info"
printf '%s\n' "$carry_origin_head" >"${carry_plain_git}/info/grafts"
run_carry "$carry_merged_head"
assert_carry 17 not-carried "graft in a plain repo, driven from a foreign cwd"
case "$carry_out" in
*grafts*) ;;
*) fail "a grafts file must be named as the reason: $carry_out" ;;
esac
rm -f "${carry_plain_git}/info/grafts"

echo "==> a graft in the COMMON git dir is caught from a linked worktree"
# Integration cycle 1, finding `integration-r1-codex-cloud-2` (confirmed P2):
# the check built its path from `--git-dir`, which in a linked worktree is
# `.git/worktrees/<name>` — while grafts live in the COMMON directory and git
# honours them from there. Every agent worktree in this repo is a linked one,
# so the check looked in the one place the file never is.
#
# The original fixture could not have caught that: it ran in a PLAIN repo,
# where the two paths are the same. Run it where the bug lives — from a linked
# worktree, with the graft in the common directory — so the case tests the
# environment the code actually runs in.
carry_linked="${test_tmp}/carry-linked"
git -C "$carry_repo" worktree add -q --detach "$carry_linked" "$carry_merged_head"
[ "$(git -C "$carry_linked" rev-parse --git-dir)" != \
    "$(git -C "$carry_linked" rev-parse --git-common-dir)" ] ||
    fail "the linked-worktree fixture is not linked, so it cannot reproduce the finding"
carry_common_dir="$(git -C "$carry_linked" rev-parse --path-format=absolute --git-common-dir)"
carry_fixtures "$carry_merged_head" "$carry_base_two" "$carry_origin_head"
seed_reviewed_state "$carry_origin_head" "$carry_origin_head" "$carry_base_one" clean run-a
mkdir -p "${carry_common_dir}/info"
printf '%s\n' "$carry_origin_head" >"${carry_common_dir}/info/grafts"
set +e
carry_out="$("$helper" carry --state "$state" --head "$carry_merged_head" \
    --run-id run-a --repo-dir "$carry_linked" 2>&1)"
carry_rc=$?
set -e
assert_carry 17 not-carried "graft in the common dir, seen from a linked worktree"
case "$carry_out" in
*grafts*) ;;
*) fail "a grafts file must be named as the reason: $carry_out" ;;
esac
rm -f "${carry_common_dir}/info/grafts"
git -C "$carry_repo" worktree remove --force "$carry_linked"

echo "==> a findings verdict is never carried"
carry_fixtures "$carry_merged_head" "$carry_base_two" "$carry_origin_head"
seed_reviewed_state "$carry_origin_head" "$carry_origin_head" "$carry_base_one" findings run-a
run_carry "$carry_merged_head"
assert_carry 17 not-carried "findings verdict"

echo "==> an unrecorded reviewed base leaves the reviewed change with no identity"
carry_fixtures "$carry_merged_head" "$carry_base_two" "$carry_origin_head"
seed_reviewed_state "$carry_origin_head" "$carry_origin_head" "" clean run-a
run_carry "$carry_merged_head"
assert_carry 17 not-carried "no recorded base"

echo "==> another run's clean verdict cannot be carried into this one"
carry_fixtures "$carry_merged_head" "$carry_base_two" "$carry_origin_head"
seed_reviewed_state "$carry_origin_head" "$carry_origin_head" "$carry_base_one" clean run-b
run_carry "$carry_merged_head" run-a
assert_carry 17 not-carried "foreign run"

echo "==> a carried head can still be given the ordinary cycle it skipped"
seed_origin_cycle
carry_fixtures "$carry_merged_head" "$carry_base_two" "$carry_origin_head"
run_carry "$carry_merged_head"
assert_carry 0 carried "escape-hatch setup"
rm -f "${state%.json}.spend.json"
set +e
reserve_out="$("$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$carry_merged_head" --attempt 2 --timeout-min 15 --run-id run-a 2>&1)"
reserve_rc=$?
set -e
[ "$reserve_rc" -ne 0 ] ||
    fail "a head that ran no attempt 1 has nothing to re-trigger: $reserve_out"
# The replacement is an ordinary cycle, so it is classified the ordinary way —
# and on this history harmon-init#1326 reaches the same conclusion the carry
# did, one layer down: the merge touched no file under review. The two
# mechanisms compose rather than contradict, and the cycle lands on the exempt
# ceiling rather than the charged one.
printf '%s' '{"status":"ahead","files":[{"filename":"g.txt"}]}' \
    >"${fixtures}/compare-${carry_origin_head}___${carry_merged_head}.json"
printf '%s' '{"files":[{"filename":"f.txt"}]}' \
    >"${fixtures}/compare-${carry_base_one}___${carry_origin_head}.json"
printf '%s' '{"files":[{"filename":"f.txt"}]}' \
    >"${fixtures}/compare-${carry_base_two}___${carry_merged_head}.json"
"$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$carry_merged_head" --attempt 1 --timeout-min 15 --run-id run-a \
    --integration-cap 4 --integration-exempt-cap 4 >/dev/null ||
    fail "a carried head must accept a fresh attempt-1 reservation"
[ "$(jq -r '.phase' "$state")" = reserved ] ||
    fail "the replacement reservation must leave an ordinary reserved cycle: $(cat "$state")"
[ "$(jq -r '.charge' "$state")" = exempt ] ||
    fail "the replacement cycle re-reads identical code and must be exempt: $(jq -r '.charge_reason' "$state")"

write_defaults
rm -f "$state" "${state%.json}.spend.json"
# harmon-init#752, challenge round 4: a carried attestation is verified inside
# `emit` itself, on the `clean | findings` arm. Rounds 3 and 4 each moved the
# call one step later and each time a reviewer found a remaining interval, so
# the fix was to stop choosing a point: a verdict cannot be emitted without the
# verification, by construction.
#
# That is a structural property of `emit`, and structure is what regresses
# silently — someone "tidies" the case arm, or adds a third verdict status that
# skips it. Assert it.
#
# `pending`, `transient-read`, `indeterminate` and `pr-not-open` are
# deliberately NOT covered: none can promote, so reaching one unverified costs
# nothing. Only `clean` and `findings` are verdicts a gate acts on.
echo "==> emit verifies the carried attestation before any verdict"
emit_body="$(awk '/^emit\(\) \{/{inside=1} inside{print} inside && /^\}/{exit}' "$helper")"
[ -n "$emit_body" ] || fail "could not extract emit()'s body from $helper"
verdict_arm="$(printf '%s\n' "$emit_body" |
    awk '/clean \| findings\)/{inside=1} inside{print} inside && /;;/{exit}')"
[ -n "$verdict_arm" ] ||
    fail "emit() has no clean|findings arm — the verification has nowhere to be"
# Challenge round 5, finding `challenge-r5-codex-adversarial-2` (confirmed P2):
# the first version matched the raw arm, which CONTAINS the identifier in its
# own explanatory comment — so commenting the call out left the assertion
# passing. A structural test that reads comments is not reading the structure.
# Strip them and match executable text only.
verdict_arm_code="$(printf '%s\n' "$verdict_arm" | sed 's/#.*//')"
case "$verdict_arm_code" in
*verify_carried_attestation*) ;;
*)
    fail "emit()'s clean|findings arm does not CALL verify_carried_attestation (mentioning it in a comment is not calling it), so a verdict can be emitted on a stale identity:
$verdict_arm"
    ;;
esac

# harmon-init#1326, challenge round 3, P1 (confirmed): every documented flag
# must actually PARSE. This script's argument handling is two nested `case`
# blocks — an outer one that allowlists the flag NAMES and an inner one that
# assigns their values — and a flag added to only the inner block is silently
# dead: it falls through the outer `*)` to `usage` and exits 2, so a caller
# following the documented invocation gets a usage error instead of the
# behavior. Both flags this change added were dead exactly that way, and the
# identical mistake was made in readiness-gate.sh's own allowlist the same
# day. Assert the property rather than the two instances, so the next flag
# added to one block and not the other fails here instead of in production.
echo "==> every flag named in the usage text is actually parsed"
# Scope the extraction to the SYNOPSIS — the block from "Usage:" to the first
# blank line — not the whole help text. The prose below it cites other tools'
# flags (`git rev-parse --git-path ...`), and a sweep over everything reports
# those as unparsed flags of this script: a property test that cries wolf gets
# muted, which is worse than not having it.
usage_text="$("$helper" --help 2>&1 || true)"
documented_flags="$(printf '%s\n' "$usage_text" |
    awk '/^Usage:/{inblock=1; next} inblock && /^[[:space:]]*$/{exit} inblock' |
    grep -oE -- '--[a-z][a-z-]*' | sort -u)"
[ -n "$documented_flags" ] || fail "could not extract any flag from the usage text"
while IFS= read -r flag; do
    [ -n "$flag" ] || continue
    case "$flag" in
    --help) continue ;;
    esac
    # A parsed flag consumes its value and moves on, so the command fails on
    # something LATER (a missing state file, a bad repo) — never by printing
    # usage. An unparsed one prints the usage block and exits 2 immediately.
    # `--read-only` (harmon-devkit#1406) is the one switch that takes no value.
    probe_value=probe
    [ "$flag" != --read-only ] || probe_value=
    # shellcheck disable=SC2086 # an empty probe value must vanish, not be ""
    probe_out="$("$helper" show --state /nonexistent/state.json "$flag" $probe_value 2>&1 || true)"
    case "$probe_out" in
    *"Usage:"*)
        fail "flag $flag appears in the usage text but is not parsed (missing from the outer allowlist?)"
        ;;
    esac
done <<EOF
$documented_flags
EOF

# harmon-init#1326: the exemption classifier had no behavioral coverage at all
# — the gate's handling of the counters was tested while the thing that
# PRODUCES them was not. These cases drive `reserve` across a head change with
# stubbed compare responses and assert the decision each path must reach.
# The governing invariant is that exemption needs positive proof, so four of
# the five cases assert CHARGED: that is the safe direction, and the one a
# regression would silently leave.
classifier_prev=1111111111111111111111111111111111111111
classifier_new=2222222222222222222222222222222222222222
classifier_base=3333333333333333333333333333333333333333

# $1 label, $2 moved-range JSON, $3 patch-at-prev JSON, $4 patch-at-head JSON
classify_reserve() {
    write_defaults
    # Each case models a FRESH run, and run spend now deliberately outlives any
    # one cycle's state — so the run-keyed sidecar has to go with it, or case N
    # inherits case N-1's counters.
    rm -f "$state" "${state%.json}.spend.json"
    printf '%s' "$classifier_prev" >"${fixtures}/head"
    "$helper" reserve --state "$state" --repo example/repo --pr 493 \
        --head "$classifier_prev" --attempt 1 --timeout-min 15 --run-id run-a >/dev/null
    # A reservation must be reconciled before its head may be replaced, which
    # is the real flow (reserve -> attach -> check -> next head). Move the
    # prior cycle out of `reserved` the way an attach would.
    # A prior cycle is only a "previously reviewed head" once it reached a
    # terminal verdict, which is what `emit clean|findings` records. Model that
    # here rather than leaving merely-attached state, which now charges.
    jq --arg base "$classifier_base" '.phase = "attached" | .trigger_comment_id = 4242 |
        .requested_at = .reserved_at |
        .last_reviewed_head = .head | .last_reviewed_base_sha = $base' "$state" >"${state}.next"
    mv "${state}.next" "$state"
    printf '%s' "$2" >"${fixtures}/compare-${classifier_prev}___${classifier_new}.json"
    printf '%s' "$3" >"${fixtures}/compare-${classifier_base}___${classifier_prev}.json"
    printf '%s' "$4" >"${fixtures}/compare-${classifier_base}___${classifier_new}.json"
    printf '%s' "$classifier_new" >"${fixtures}/head"
    # A ceiling must be DECLARED for a cycle to be exempt: an undeclared one is
    # an unknown ceiling, and unknown charges.
    "$helper" reserve --state "$state" --repo example/repo --pr 493 \
        --head "$classifier_new" --attempt 1 --timeout-min 15 --run-id run-a \
        --integration-cap 4 --integration-exempt-cap 4 >/dev/null
}

assert_charge() {
    actual="$(jq -r '.charge' "$state")"
    [ "$actual" = "$1" ] ||
        fail "$2: expected charge $1, got $actual ($(jq -r '.charge_reason' "$state"))"
    [ "$(jq -r '.charged_cycles' "$state")" = "$3" ] ||
        fail "$2: expected charged_cycles $3, got $(jq -r '.charged_cycles' "$state")"
    [ "$(jq -r '.exempt_cycles' "$state")" = "$4" ] ||
        fail "$2: expected exempt_cycles $4, got $(jq -r '.exempt_cycles' "$state")"
}

echo "==> a base merge touching no reviewed file is exempt"
classify_reserve exempt \
    '{"status":"ahead","files":[{"filename":"docs/unrelated.md"}]}' \
    '{"files":[{"filename":"src/a.js"}]}' \
    '{"files":[{"filename":"src/a.js"}]}'
assert_charge exempt "clean base merge" 1 1

echo "==> a large compare payload still classifies (no ARG_MAX failure)"
# Self-found on this PR's own cycle 2: the payloads used to ride the argument
# vector, so a sizeable PR produced "Argument list too long", the intersection
# always failed, and the classifier could never grant an exemption — inert on
# exactly the PRs big enough to want one. 250 files stays under the 300-entry
# truncation rule while being far past ARG_MAX for three such payloads.
big_unrelated="$(jq -cn '{status:"ahead", files:[range(250) | {filename:("vendor/pkg\(.)/a-fairly-long-path-component/file.txt")}]}')"
big_reviewed="$(jq -cn '{files:[range(250) | {filename:("src/module\(.)/another-long-path-component/impl.ts")}]}')"
classify_reserve exempt "$big_unrelated" "$big_reviewed" "$big_reviewed"
assert_charge exempt "large payloads" 1 1

echo "==> a prior head that never got a verdict cannot license an exemption"
# Codex cloud cycle 3, P1: a cycle that ended pending/transient/quota-blocked/
# escalated still left its head in state, and classification read that as "the
# last reviewed head" — so the first cycle that would actually produce a review
# could be exempt. This PR demonstrated it: two cycles escalated on a 👀 alone.
write_defaults
rm -f "$state" "${state%.json}.spend.json"
printf '%s' "$classifier_prev" >"${fixtures}/head"
"$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$classifier_prev" --attempt 1 --timeout-min 15 --run-id run-a >/dev/null
# Attached, but NO terminal verdict — so no last_reviewed_head is recorded.
# The recorded BASE is present and every compare fixture below describes a
# clean, disjoint base merge, so the ONLY thing standing between this cycle and
# an exemption is the missing terminal-review marker. Without that isolation
# the case charges for a mundane reason (an unreadable patch) and proves
# nothing — which is exactly how its first draft passed while the marker read
# was mutated away.
jq --arg base "$classifier_base" '.phase = "attached" | .trigger_comment_id = 4242 |
    .requested_at = .reserved_at | .last_reviewed_base_sha = $base' "$state" >"${state}.next"
mv "${state}.next" "$state"
printf '%s' '{"status":"ahead","files":[{"filename":"docs/unrelated.md"}]}' \
    >"${fixtures}/compare-${classifier_prev}___${classifier_new}.json"
printf '%s' '{"files":[{"filename":"src/a.js"}]}' \
    >"${fixtures}/compare-${classifier_base}___${classifier_prev}.json"
printf '%s' '{"files":[{"filename":"src/a.js"}]}' \
    >"${fixtures}/compare-${classifier_base}___${classifier_new}.json"
printf '%s' "$classifier_new" >"${fixtures}/head"
"$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$classifier_new" --attempt 1 --timeout-min 15 --run-id run-a >/dev/null
[ "$(jq -r '.charge' "$state")" = "charged" ] ||
    fail "an unreviewed prior head must charge: $(jq -r '.charge_reason' "$state")"

echo "==> a reviewed head with no recorded base charges"
# The prior patch must be compared against the base it was ACTUALLY reviewed
# against; without that SHA there is nothing to compare and the cycle charges.
write_defaults
rm -f "$state" "${state%.json}.spend.json"
printf '%s' "$classifier_prev" >"${fixtures}/head"
"$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$classifier_prev" --attempt 1 --timeout-min 15 --run-id run-a >/dev/null
jq '.phase = "attached" | .trigger_comment_id = 4242 |
    .requested_at = .reserved_at |
    .last_reviewed_head = .head | .last_reviewed_base_sha = null' "$state" >"${state}.next"
mv "${state}.next" "$state"
printf '%s' '{"status":"ahead","files":[{"filename":"docs/unrelated.md"}]}' \
    >"${fixtures}/compare-${classifier_prev}___${classifier_new}.json"
printf '%s' "$classifier_new" >"${fixtures}/head"
"$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$classifier_new" --attempt 1 --timeout-min 15 --run-id run-a >/dev/null
[ "$(jq -r '.charge' "$state")" = "charged" ] ||
    fail "a missing historical base must charge: $(jq -r '.charge_reason' "$state")"

echo "==> run spend survives the documented state reset"
# The documented quota-recovery path removes the cycle state. The totals bound
# a RUN, so they must outlive any one cycle's state or an operator following
# that procedure silently forgets the spend and can exceed the ceiling.
write_defaults
rm -f "$state" "${state%.json}.spend.json"
"$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 --timeout-min 15 --run-id run-a >/dev/null
[ "$(jq -r '.charged_cycles' "$state")" = "1" ] ||
    fail "fixture: expected one charged cycle"
rm -f "$state"
"$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 --timeout-min 15 --run-id run-a >/dev/null
[ "$(jq -r '.charged_cycles' "$state")" = "2" ] ||
    fail "spend must survive the reset, got $(jq -r '.charged_cycles' "$state")"
# A DIFFERENT run still starts clean.
rm -f "$state"
"$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 --timeout-min 15 --run-id run-b >/dev/null
[ "$(jq -r '.charged_cycles' "$state")" = "1" ] ||
    fail "a new run must not inherit spend, got $(jq -r '.charged_cycles' "$state")"

echo "==> an unusable run-spend sidecar refuses rather than resetting spend"
# Codex cloud cycle 4, P1: recovery treated unreadable evidence as zero, so a
# truncated sidecar silently reset the run's spend. ABSENT means nothing spent;
# PRESENT BUT UNUSABLE means unknown spend, which is never room to spend more.
write_defaults
rm -f "$state" "${state%.json}.spend.json"
"$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 --timeout-min 15 --run-id run-a >/dev/null
rm -f "$state"
printf '%s' '{"run-a": {"charged": ' >"${state%.json}.spend.json"
set +e
corrupt_out="$("$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 --timeout-min 15 --run-id run-a 2>&1)"
corrupt_rc=$?
set -e
[ "$corrupt_rc" -ne 0 ] ||
    fail "an unreadable sidecar must refuse, not reset: $corrupt_out"
case "$corrupt_out" in
*"unreadable"*) ;;
*) fail "the refusal must name the unreadable sidecar: $corrupt_out" ;;
esac

echo "==> an impossible exempt/charged cap pair is refused before any trigger"
# The resolver produces only 0 or a ceiling equal to the charged cap, so any
# other pair describes a policy that cannot exist — and would let cycles beyond
# the real cap be approved as exempt.
write_defaults
rm -f "$state" "${state%.json}.spend.json"
set +e
badcap_out="$("$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 --timeout-min 15 --run-id run-a \
    --integration-cap 4 --integration-exempt-cap 99 2>&1)"
badcap_rc=$?
set -e
[ "$badcap_rc" -ne 0 ] ||
    fail "an impossible cap pair must be refused: $badcap_out"
# The two legitimate shapes still work.
rm -f "$state" "${state%.json}.spend.json"
"$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 --timeout-min 15 --run-id run-a \
    --integration-cap 4 --integration-exempt-cap 4 >/dev/null ||
    fail "an equal pair must be accepted"
rm -f "$state" "${state%.json}.spend.json"
"$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 --timeout-min 15 --run-id run-a \
    --integration-cap 4 --integration-exempt-cap 0 >/dev/null ||
    fail "a zero exempt ceiling must be accepted"

echo "==> a returning run recovers its spend even when foreign state exists"
# Claude cloud reviewer, P1: recovery was gated on the state file being ABSENT,
# so the foreign/unowned branch reset the counters to 0 without consulting the
# sidecar. Run A reserves, run B replaces the state, run A returns — and used
# to get a fresh full cap. The gate could not catch it either: after the reset
# the state and the reported split agree with each other.
write_defaults
rm -f "$state" "${state%.json}.spend.json"
"$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 --timeout-min 15 --run-id run-a >/dev/null
rm -f "$state"
"$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 --timeout-min 15 --run-id run-a >/dev/null
[ "$(jq -r '.charged_cycles' "$state")" = "2" ] ||
    fail "fixture: run-a should have spent 2, got $(jq -r '.charged_cycles' "$state")"
# Run B takes the state over on the same head.
jq '.phase = "attached" | .trigger_comment_id = 4242 |
    .requested_at = .reserved_at' "$state" >"${state}.next"
mv "${state}.next" "$state"
"$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 --timeout-min 15 --run-id run-b >/dev/null
[ "$(jq -r '.run_id' "$state")" = "run-b" ] ||
    fail "fixture: run-b should own the state"
# Run A returns: the state exists but is B's, so A's own spend must come from
# the sidecar rather than restarting at zero.
jq '.phase = "attached" | .trigger_comment_id = 4243 |
    .requested_at = .reserved_at' "$state" >"${state}.next"
mv "${state}.next" "$state"
"$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 --timeout-min 15 --run-id run-a >/dev/null
[ "$(jq -r '.charged_cycles' "$state")" = "3" ] ||
    fail "a returning run must recover its own spend, got $(jq -r '.charged_cycles' "$state")"

echo "==> an undeclared exempt ceiling charges rather than exempting"
# An undeclared ceiling is an UNKNOWN ceiling, and unknown charges — otherwise
# reserve spends without bound while the gate refuses the run afterwards.
classify_reserve_nocap() {
    write_defaults
    rm -f "$state" "${state%.json}.spend.json"
    printf '%s' "$classifier_prev" >"${fixtures}/head"
    "$helper" reserve --state "$state" --repo example/repo --pr 493 \
        --head "$classifier_prev" --attempt 1 --timeout-min 15 --run-id run-a >/dev/null
    jq --arg base "$classifier_base" '.phase = "attached" | .trigger_comment_id = 4242 |
        .requested_at = .reserved_at |
        .last_reviewed_head = .head | .last_reviewed_base_sha = $base' "$state" >"${state}.next"
    mv "${state}.next" "$state"
    printf '%s' '{"status":"ahead","files":[{"filename":"docs/unrelated.md"}]}' \
        >"${fixtures}/compare-${classifier_prev}___${classifier_new}.json"
    printf '%s' '{"files":[{"filename":"src/a.js"}]}' \
        >"${fixtures}/compare-${classifier_base}___${classifier_prev}.json"
    printf '%s' '{"files":[{"filename":"src/a.js"}]}' \
        >"${fixtures}/compare-${classifier_base}___${classifier_new}.json"
    printf '%s' "$classifier_new" >"${fixtures}/head"
    # Deliberately no --integration-exempt-cap.
    "$helper" reserve --state "$state" --repo example/repo --pr 493 \
        --head "$classifier_new" --attempt 1 --timeout-min 15 --run-id run-a >/dev/null
}
classify_reserve_nocap
[ "$(jq -r '.charge' "$state")" = "charged" ] ||
    fail "an undeclared ceiling must charge: $(jq -r '.charge_reason' "$state")"
case "$(jq -r '.charge_reason' "$state")" in
*"no exempt ceiling was declared"*) ;;
*) fail "the reason must name the undeclared ceiling: $(jq -r '.charge_reason' "$state")" ;;
esac

echo "==> a reviewed file leaving the patch charges even when the trees agree"
# Codex, P1: restoring F to the previous patch does not restore it to the MOVED
# set. When the base independently lands the same final contents for reviewed
# file F, merging it makes F leave the PR patch while both head trees still
# agree on F — so the net previous...head comparison omits F entirely and the
# intersection comes back empty. The symmetric difference of the two patch file
# sets is what catches it.
classify_reserve charged \
    '{"status":"ahead","files":[{"filename":"docs/unrelated.md"}]}' \
    '{"files":[{"filename":"src/a.js"},{"filename":"src/leaving.js"}]}' \
    '{"files":[{"filename":"src/a.js"}]}'
assert_charge charged "reviewed file left the patch" 2 0

echo "==> a base that moved between reservation and verdict records no proof"
# Codex and Greptile pushed this from opposite sides: the reservation sample can
# be too OLD, the verdict sample too NEW, and GitHub exposes no field naming the
# base a review actually covered. So the two samples corroborate each other —
# equal means that IS the reviewed base; different means it is unknown, and
# unknown leaves the proof unset so the next cycle charges.
new_cycle
reserved_base="$(jq -r '.base_sha' "$state")"
[ "$reserved_base" = "3333333333333333333333333333333333333333" ] ||
    fail "fixture: expected the stub's base sha, got $reserved_base"
# Move the base under the cycle, then let a terminal verdict be recorded.
jq '.base.sha = "4444444444444444444444444444444444444444"' "${fixtures}/pr.json" \
    >"${fixtures}/pr.json.next"
mv "${fixtures}/pr.json.next" "${fixtures}/pr.json"
jq -cn --argjson id "$actor_id" --arg login "$actor_login" \
    '[[{id:9101,user:{id:$id,login:$login,type:"User"},
        content:"+1",created_at:"2026-07-31T08:00:30Z"}]]' \
    >"${fixtures}/reactions.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean
[ "$(jq -r '.last_reviewed_head // "unset"' "$state")" = "$head_sha" ] ||
    fail "a terminal verdict must record the reviewed head"
[ "$(jq -r '.last_reviewed_base_sha // "unset"' "$state")" = "unset" ] ||
    fail "a base that moved must leave no proof, got $(jq -r '.last_reviewed_base_sha' "$state")"

# The positive half, without which the assertion above passes trivially for any
# reason the base is unset — including the fetch simply not working.
new_cycle
jq -cn --argjson id "$actor_id" --arg login "$actor_login" \
    '[[{id:9102,user:{id:$id,login:$login,type:"User"},
        content:"+1",created_at:"2026-07-31T08:00:30Z"}]]' \
    >"${fixtures}/reactions.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean
[ "$(jq -r '.last_reviewed_base_sha // "unset"' "$state")" = "3333333333333333333333333333333333333333" ] ||
    fail "an unmoved base must be recorded as the reviewed base, got $(jq -r '.last_reviewed_base_sha // "unset"' "$state")"

# harmon-devkit#1173: equal samples at both ends of the window cannot see a
# retarget that went out and came back inside it. The timeline can, and any
# base event at or after the trigger leaves the proof unset.
assert_base_proof() {
    expected=$1
    label=$2
    actual="$(jq -r '.last_reviewed_base_sha // "unset"' "$state")"
    [ "$actual" = "$expected" ] ||
        fail "$label: expected last_reviewed_base_sha $expected, got $actual"
}

base_event_verdict_with() {
    base_event_verdict_timeline=$1
    new_cycle
    cp "$base_event_verdict_timeline" "${fixtures}/timeline.pages.json"
    jq -cn --argjson id "$actor_id" --arg login "$actor_login" \
        '[[{id:9103,user:{id:$id,login:$login,type:"User"},
            content:"+1",created_at:"2026-07-31T08:00:30Z"}]]' \
        >"${fixtures}/reactions.pages.json"
    run_check_split '2026-07-31T08:01:00Z'
    assert_status 0 clean
}

echo "==> a base retarget A→B→A inside the review window records no proof"
printf '%s\n' '[[
  {"event":"commented","created_at":"2026-07-31T08:00:05Z"},
  {"event":"base_ref_changed","created_at":"2026-07-31T08:00:10Z"},
  {"event":"base_ref_changed","created_at":"2026-07-31T08:00:20Z"}
]]' >"${test_tmp}/retarget-timeline.json"
base_event_verdict_with "${test_tmp}/retarget-timeline.json"
# Both samples still read the same base, so only the timeline can tell.
[ "$(jq -r '.base_sha' "$state")" = "3333333333333333333333333333333333333333" ] ||
    fail "fixture: the reserved base must equal the verdict-time base"
grep -Fq 'issues/493/timeline' "$log" ||
    fail "recording a verdict must read the PR timeline: $(cat "$log")"
assert_base_proof unset "A→B→A retarget"
[ "$(jq -r '.last_reviewed_head // "unset"' "$state")" = "$head_sha" ] ||
    fail "a retarget must not suppress the reviewed-head marker"

echo "==> a retarget after the timeline read, before the proof is saved, records no proof"
new_cycle
# Created after new_cycle, whose defaults reset would otherwise remove it.
printf '%s\n' 4444444444444444444444444444444444444444 >"${fixtures}/base-after-timeline"
jq -cn --argjson id "$actor_id" --arg login "$actor_login" \
    '[[{id:9104,user:{id:$id,login:$login,type:"User"},
        content:"+1",created_at:"2026-07-31T08:00:30Z"}]]' \
    >"${fixtures}/reactions.pages.json"
run_check_split '2026-07-31T08:01:00Z'
assert_status 0 clean
rm -f "${fixtures}/base-after-timeline"
assert_base_proof unset "retarget after the timeline read"
grep -Fq 'after the timeline read' <<<"$check_err" ||
    fail "the unset proof must name the late retarget: $check_err"

echo "==> a base force-push inside the review window records no proof"
printf '%s\n' '[[{"event":"base_ref_force_pushed","created_at":"2026-07-31T08:00:00Z"}]]' \
    >"${test_tmp}/force-push-timeline.json"
base_event_verdict_with "${test_tmp}/force-push-timeline.json"
assert_base_proof unset "base force-push at the trigger instant"

echo "==> a base event with no readable time records no proof"
printf '%s\n' '[[{"event":"base_ref_changed"}]]' >"${test_tmp}/untimed-timeline.json"
base_event_verdict_with "${test_tmp}/untimed-timeline.json"
assert_base_proof unset "untimed base event"

echo "==> a retarget settled before the trigger still records the base"
# What the reviewer read is the base after that change, and both samples
# corroborate it — the positive half that keeps the cases above honest. It
# sits outside the clock-skew margin (BASE_EVENT_SKEW_SEC, 300s) too.
printf '%s\n' '[[{"event":"base_ref_changed","created_at":"2026-07-31T07:54:59Z"}]]' \
    >"${test_tmp}/early-timeline.json"
base_event_verdict_with "${test_tmp}/early-timeline.json"
assert_base_proof 3333333333333333333333333333333333333333 "retarget before the trigger"

echo "==> a retarget just before the trigger, inside the skew margin, records no proof"
# `requested_at` may be the local host's clock, so an event GitHub stamped a
# little before it can still be inside the review window on GitHub's clock.
printf '%s\n' '[[{"event":"base_ref_changed","created_at":"2026-07-31T07:57:00Z"}]]' \
    >"${test_tmp}/margin-timeline.json"
base_event_verdict_with "${test_tmp}/margin-timeline.json"
assert_base_proof unset "retarget inside the skew margin"
grep -Fq 'reviewed base left unset' <<<"$check_err" ||
    fail "an unset base proof must say why on stderr: $check_err"

echo "==> the window opens at the earlier of requested_at and reserved_at"
new_cycle
jq '.reserved_at = "2026-07-31T07:50:00Z"' "$state" >"${state}.next"
mv "${state}.next" "$state"
printf '%s\n' '[[{"event":"base_ref_changed","created_at":"2026-07-31T07:46:00Z"}]]' \
    >"${fixtures}/timeline.pages.json"
jq -cn --argjson id "$actor_id" --arg login "$actor_login" \
    '[[{id:9105,user:{id:$id,login:$login,type:"User"},
        content:"+1",created_at:"2026-07-31T08:00:30Z"}]]' \
    >"${fixtures}/reactions.pages.json"
run_check_split '2026-07-31T08:01:00Z'
assert_status 0 clean
assert_base_proof unset "event inside the margin before an earlier reservation"

echo "==> a base event with a non-canonical time records no proof"
# Only the canonical form compares correctly as a string: this one is later
# than the trigger yet sorts before it.
printf '%s\n' '[[{"event":"base_ref_changed","created_at":"2026-07-31 08:00:10Z"}]]' \
    >"${test_tmp}/noncanonical-timeline.json"
base_event_verdict_with "${test_tmp}/noncanonical-timeline.json"
assert_base_proof unset "non-canonical base event time"

echo "==> an automatic base change inside the review window records no proof"
printf '%s\n' '[[{"event":"automatic_base_change_succeeded","created_at":"2026-07-31T08:00:10Z"}]]' \
    >"${test_tmp}/automatic-timeline.json"
base_event_verdict_with "${test_tmp}/automatic-timeline.json"
assert_base_proof unset "automatic base change"

echo "==> an unrecognised base_ref_ event inside the review window records no proof"
printf '%s\n' '[[{"event":"base_ref_deleted","created_at":"2026-07-31T08:00:10Z"}]]' \
    >"${test_tmp}/prefixed-timeline.json"
base_event_verdict_with "${test_tmp}/prefixed-timeline.json"
assert_base_proof unset "base_ref_ prefixed event"

echo "==> a failed timeline read is transient, never a terminal clean result"
new_cycle
printf '%s\n' '/timeline' >"${fixtures}/fail-endpoint"
jq -cn --argjson id "$actor_id" --arg login "$actor_login" \
    '[[{id:9104,user:{id:$id,login:$login,type:"User"},
        content:"+1",created_at:"2026-07-31T08:00:30Z"}]]' \
    >"${fixtures}/reactions.pages.json"
run_check_split '2026-07-31T08:01:00Z'
assert_status 16 transient-read
grep -Fq 'cannot read the PR timeline while recording the terminal review result' <<<"$check_out" ||
    fail "a failed timeline read must be a transient-read result: $check_out"
[ "$(jq -r '.last_reviewed_head // "unset"' "$state")" = unset ] ||
    fail "a failed timeline read must not record a terminal reviewed head"

echo "==> a failed base read while recording the verdict is transient"
new_cycle
jq -cn --argjson id "$actor_id" --arg login "$actor_login" \
    '[[{id:9107,user:{id:$id,login:$login,type:"User"},
        content:"+1",created_at:"2026-07-31T08:00:30Z"}]]' \
    >"${fixtures}/reactions.pages.json"
printf '%s\n' 1 >"${fixtures}/fail-pull-api-at"
run_check_split '2026-07-31T08:01:00Z'
assert_status 16 transient-read
grep -Fq 'cannot read the PR base while recording the terminal review result' <<<"$check_out" ||
    fail "a failed verdict-time base read must be transient: $check_out"
[ "$(jq -r '.last_reviewed_head // "unset"' "$state")" = unset ] ||
    fail "a failed verdict-time base read must not record a terminal reviewed head"

echo "==> a failed base resample after the timeline is transient"
new_cycle
jq -cn --argjson id "$actor_id" --arg login "$actor_login" \
    '[[{id:9108,user:{id:$id,login:$login,type:"User"},
        content:"+1",created_at:"2026-07-31T08:00:30Z"}]]' \
    >"${fixtures}/reactions.pages.json"
printf '%s\n' 2 >"${fixtures}/fail-pull-api-at"
run_check_split '2026-07-31T08:01:00Z'
assert_status 16 transient-read
grep -Fq 'cannot re-read the PR base after the timeline read' <<<"$check_out" ||
    fail "a failed post-timeline base read must be transient: $check_out"
[ "$(jq -r '.last_reviewed_head // "unset"' "$state")" = unset ] ||
    fail "a failed post-timeline base read must not record a terminal reviewed head"

echo "==> a truncated timeline page is indeterminate, never terminal clean"
printf '%s\n' '[[{"event":"commented","created_at":"2026-07-31T08:00:05Z"}],{"message":"truncated"}]' \
    >"${test_tmp}/truncated-timeline.json"
new_cycle
cp "${test_tmp}/truncated-timeline.json" "${fixtures}/timeline.pages.json"
jq -cn --argjson id "$actor_id" --arg login "$actor_login" \
    '[[{id:9106,user:{id:$id,login:$login,type:"User"},
        content:"+1",created_at:"2026-07-31T08:00:30Z"}]]' \
    >"${fixtures}/reactions.pages.json"
run_check_split '2026-07-31T08:01:00Z'
assert_status 2 indeterminate
grep -Fq 'PR timeline payload is malformed' <<<"$check_out" ||
    fail "a malformed timeline page must be indeterminate: $check_out"
[ "$(jq -r '.last_reviewed_head // "unset"' "$state")" = unset ] ||
    fail "a malformed timeline page must not record a terminal reviewed head"

echo "==> a merge that changes a reviewed file charges"
classify_reserve charged \
    '{"status":"ahead","files":[{"filename":"src/a.js"}]}' \
    '{"files":[{"filename":"src/a.js"}]}' \
    '{"files":[{"filename":"src/a.js"}]}'
assert_charge charged "conflict resolution" 2 0

echo "==> a renamed reviewed file charges on either spelling"
# The reviewed file was under review as src/old.js and the merge renamed it,
# so the moved entry names src/new.js with src/old.js as previous_filename —
# and it has LEFT the current patch entirely. Matching only .filename then
# compares ["src/new.js"] against ["src/old.js"], finds nothing, and exempts a
# cycle in which a reviewed file was renamed out from under the review. The
# head patch must NOT also carry the new name, or the intersection hits for
# the wrong reason and the case proves nothing (this fixture's first version
# did exactly that, and the mutation run caught it).
classify_reserve charged \
    '{"status":"ahead","files":[{"filename":"src/new.js","previous_filename":"src/old.js"}]}' \
    '{"files":[{"filename":"src/old.js"}]}' \
    '{"files":[{"filename":"docs/other.md"}]}'
assert_charge charged "rename" 2 0

echo "==> a compare file list at the API cap charges rather than exempting"
capped_files="$(jq -cn '{status:"ahead", files:[range(300) | {filename:("f\(.)/x.txt")}]}')"
classify_reserve charged "$capped_files" \
    '{"files":[{"filename":"src/a.js"}]}' \
    '{"files":[{"filename":"src/a.js"}]}'
assert_charge charged "truncated compare" 2 0

echo "==> a diverged compare charges rather than exempting"
classify_reserve charged \
    '{"status":"diverged","files":[{"filename":"docs/unrelated.md"}]}' \
    '{"files":[{"filename":"src/a.js"}]}' \
    '{"files":[{"filename":"src/a.js"}]}'
assert_charge charged "diverged history" 2 0

echo "==> check refuses to resume another run's cycle state"
# Review round 2, P1: a new run starting on the SAME head finds the prior run's
# attached state and resumes it, skipping `reserve` and its run-scope reset. The
# guard has to live on the resume path because that is where the resume happens.
new_cycle
"$helper" attach --state "$state" --trigger-id 555 >/dev/null 2>&1 || true
jq '.run_id = "run-a"' "$state" >"${state}.next"
mv "${state}.next" "$state"
set +e
foreign_out="$("$helper" check --state "$state" --actor-id "$actor_id" \
    --actor-login "$actor_login" --timeout-min 15 --run-id run-b \
    --now '2026-07-31T08:01:00Z' 2>&1)"
foreign_rc=$?
set -e
[ "$foreign_rc" -eq 2 ] ||
    fail "check must refuse another run's state, got rc $foreign_rc: $foreign_out"
case "$foreign_out" in
*"belongs to run run-a"*) ;;
*) fail "the refusal must name the owning run: $foreign_out" ;;
esac
# The same state under its OWN run id must not be refused for this reason.
set +e
own_out="$("$helper" check --state "$state" --actor-id "$actor_id" \
    --actor-login "$actor_login" --timeout-min 15 --run-id run-a \
    --now '2026-07-31T08:01:00Z' 2>&1)"
set -e
case "$own_out" in
*"belongs to run"*) fail "a matching run id must not be refused: $own_out" ;;
esac

echo "==> a new run can reserve over another run's state on the same head"
# Review round 3, P1: `check` refuses to resume a foreign run's state and says
# to reserve fresh — so `reserve` must actually allow that. Before this, the
# same head was refused as a duplicate trigger and the caller had no move left.
new_cycle
"$helper" attach --state "$state" --trigger-id 556 >/dev/null 2>&1 || true
jq '.run_id = "run-a" | .charged_cycles = 3 | .exempt_cycles = 2' "$state" >"${state}.next"
mv "${state}.next" "$state"
set +e
fresh_out="$("$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 --timeout-min 15 --run-id run-b 2>&1)"
fresh_rc=$?
set -e
[ "$fresh_rc" -eq 0 ] ||
    fail "a new run must be able to reserve over a foreign run's state: $fresh_out"
[ "$(jq -r '.run_id' "$state")" = "run-b" ] ||
    fail "the reservation must take the new run id: $(jq -r '.run_id' "$state")"
# The prior run's spend must not follow it across.
[ "$(jq -r '.charged_cycles' "$state")" = "1" ] ||
    fail "the new run starts its own count, got $(jq -r '.charged_cycles' "$state")"
[ "$(jq -r '.exempt_cycles' "$state")" = "0" ] ||
    fail "the prior run's exempt spend must not carry over: $(jq -r '.exempt_cycles' "$state")"

echo "==> check refuses state that records no owning run when a run is named"
# Review round 5, P1: a caller that names a run is asking for EXACT ownership.
# Unowned state is not this run's — treating it as mine is the same mistake as
# treating a foreign owner as mine, it just fails silently instead of loudly.
new_cycle
"$helper" attach --state "$state" --trigger-id 557 >/dev/null 2>&1 || true
jq 'del(.run_id)' "$state" >"${state}.next"
mv "${state}.next" "$state"
set +e
unowned_out="$("$helper" check --state "$state" --actor-id "$actor_id" \
    --actor-login "$actor_login" --timeout-min 15 --run-id run-a \
    --now '2026-07-31T08:01:00Z' 2>&1)"
unowned_rc=$?
set -e
[ "$unowned_rc" -eq 2 ] ||
    fail "unowned state must not pass a scoped call, got rc $unowned_rc: $unowned_out"
case "$unowned_out" in
*"records no owning run"*) ;;
*) fail "the refusal must say the state is unowned: $unowned_out" ;;
esac
# An UNSCOPED call keeps the old behavior — this is not a blanket new
# requirement on every caller, only on one that asked to be scoped.
set +e
unscoped_out="$("$helper" check --state "$state" --actor-id "$actor_id" \
    --actor-login "$actor_login" --timeout-min 15 \
    --now '2026-07-31T08:01:00Z' 2>&1)"
set -e
case "$unscoped_out" in
*"records no owning run"*) fail "an unscoped call must not require an owner: $unscoped_out" ;;
esac

echo "==> another run's UNRESOLVED reservation stays blocked"
# `reserved` is the write-ahead record taken before the trigger is posted, so
# a foreign run sitting in it may already have a live @codex review out.
# Replacing it loses the only reconciliation for that trigger. Foreign
# ATTACHED state is replaceable (the case above); foreign RESERVED is not.
write_defaults
rm -f "$state" "${state%.json}.spend.json"
"$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 --timeout-min 15 --run-id run-a >/dev/null
[ "$(jq -r '.phase' "$state")" = "reserved" ] ||
    fail "fixture setup: expected a reserved phase"
set +e
blocked_out="$("$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 --timeout-min 15 --run-id run-b 2>&1)"
blocked_rc=$?
set -e
[ "$blocked_rc" -ne 0 ] ||
    fail "a foreign unresolved reservation must stay blocked: $blocked_out"
case "$blocked_out" in
*"unresolved reservation"*) ;;
*) fail "the refusal must name the unresolved reservation: $blocked_out" ;;
esac
[ "$(jq -r '.run_id' "$state")" = "run-a" ] ||
    fail "the blocked reservation must not have overwritten the owner"

echo "==> reserve refuses a charged cycle once the integration cap is spent"
# Review round 1, P1: the trigger is posted immediately after the reservation,
# so a ceiling enforced only by the readiness gate is enforced after the review
# has already run. Refusal must happen here, at the last preventable point.
write_defaults
rm -f "$state" "${state%.json}.spend.json"
printf '%s' "$classifier_prev" >"${fixtures}/head"
"$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$classifier_prev" --attempt 1 --timeout-min 15 --run-id run-a \
    --integration-cap 1 --integration-exempt-cap 1 >/dev/null
jq '.phase = "attached" | .trigger_comment_id = 4242 |
    .requested_at = .reserved_at' "$state" >"${state}.next"
mv "${state}.next" "$state"
printf '%s' '{"status":"ahead","files":[{"filename":"src/a.js"}]}' \
    >"${fixtures}/compare-${classifier_prev}___${classifier_new}.json"
printf '%s' '{"files":[{"filename":"src/a.js"}]}' \
    >"${fixtures}/compare-${classifier_base}___${classifier_prev}.json"
printf '%s' '{"files":[{"filename":"src/a.js"}]}' \
    >"${fixtures}/compare-${classifier_base}___${classifier_new}.json"
printf '%s' "$classifier_new" >"${fixtures}/head"
set +e
overcap_out="$("$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$classifier_new" --attempt 1 --timeout-min 15 --run-id run-a \
    --integration-cap 1 --integration-exempt-cap 1 2>&1)"
overcap_rc=$?
set -e
[ "$overcap_rc" -ne 0 ] ||
    fail "reserve must refuse a charged cycle past the cap: $overcap_out"
case "$overcap_out" in
*"integration cap"*) ;;
*) fail "the refusal must name the spent cap: $overcap_out" ;;
esac
# The refused reservation must not have spent anything either.
[ "$(jq -r '.charged_cycles' "$state")" = "1" ] ||
    fail "a refused reservation must not increment: $(jq -r '.charged_cycles' "$state")"

echo "==> integration authorization admits exactly charged cycle C+1 and its retry"
auth_record="${test_tmp}/cap-authorization"
mkdir -p "$auth_record"
jq -n '{run_id:"run-a",cap_authorizations:[{stage:"integration",round:2,actor:"maintainer",instruction:"run charged cycle 2",at:"2026-10-16T00:00:00Z"}]}' >"$auth_record/run.json"
cp "$auth_record/run.json" "$auth_record/valid.json"
cp "$state" "$auth_record/state-before.json"
for invalid_authorization in \
    '.cap_authorizations += [(.cap_authorizations[0] | .round=0)]' \
    '.cap_authorizations += [(.cap_authorizations[0] | .instruction="another instruction")]' \
    '.cap_authorizations += [(.cap_authorizations[0] | .stage="remediation")]' \
    '.cap_authorizations += [(.cap_authorizations[0] | del(.actor))]' \
    '.cap_authorizations = {}'; do
    echo "==> reserve rejects an invalid authorization collection: $invalid_authorization"
    jq "$invalid_authorization" "$auth_record/valid.json" >"$auth_record/run.json"
    if invalid_auth_out="$("$helper" reserve --state "$state" --repo example/repo --pr 493 \
        --head "$classifier_new" --attempt 1 --run-id run-a --record "$auth_record" --timeout-min 15 \
        --integration-cap 1 --integration-exempt-cap 1 2>&1)"; then
        fail "invalid authorization collection must not reserve: $invalid_authorization"
    fi
    grep -Fq 'cap_authorizations' <<<"$invalid_auth_out" ||
        fail "refusal must identify the invalid collection: $invalid_auth_out"
    cmp -s "$state" "$auth_record/state-before.json" || fail "invalid collection changed the reserved state"
done
cp "$auth_record/valid.json" "$auth_record/run.json"
echo "==> reserve cannot treat a missing resolved policy as an omitted Codex budget"
if missing_policy_out="$("$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$classifier_new" --attempt 1 --run-id run-a --record "$auth_record" --timeout-min 15 \
    --integration-cap 1 --integration-exempt-cap 1 2>&1)"; then
    fail "missing policy must not admit an extra charge"
fi
grep -Fq 'finder budget' <<<"$missing_policy_out" || fail "unexpected refusal: $missing_policy_out"
cmp -s "$state" "$auth_record/state-before.json" || fail "missing policy changed the reserved state"
echo '{"stages":{"integration":{"finders":["codex-cloud"]}}}' >"$auth_record/policy.json"
"$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$classifier_new" --attempt 1 --run-id run-a --record "$auth_record" --timeout-min 15 \
    --integration-cap 1 --integration-exempt-cap 1 >/dev/null || fail "authorized cycle must reserve"
[ "$(jq -r '.charged_cycles' "$state")" = 2 ] || fail "authorization must charge exactly cycle 2"
jq '.phase="attached" | .trigger_comment_id=4242 | .requested_at="2020-01-01T00:00:00Z"' "$state" >"${state}.next"
mv "${state}.next" "$state"
"$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$classifier_new" --attempt 2 --run-id run-a --record "$auth_record" --timeout-min 15 \
    --integration-cap 1 --integration-exempt-cap 1 >/dev/null || fail "retry must retain authorized cycle"
[ "$(jq -r '.charged_cycles' "$state")" = 2 ] || fail "retry spent another charged cycle"
jq '.phase="attached" | .trigger_comment_id=4243 | .requested_at=.reserved_at' "$state" >"${state}.next"
mv "${state}.next" "$state"
printf '%s' "$classifier_prev" >"${fixtures}/head"
if "$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$classifier_prev" --attempt 1 --run-id run-a --record "$auth_record" --timeout-min 15 \
    --integration-cap 1 --integration-exempt-cap 1 >/dev/null 2>&1; then
    fail "one authorization cannot reserve charged cycle C+2"
fi
[ "$(jq -r '.charged_cycles' "$state")" = 2 ] || fail "refusal changed spend"
jq '.run_id="another-run"' "$auth_record/run.json" >"$auth_record/foreign.json"
mv "$auth_record/foreign.json" "$auth_record/run.json"
if "$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$classifier_prev" --attempt 1 --run-id run-a --record "$auth_record" --timeout-min 15 \
    --integration-cap 1 --integration-exempt-cap 1 >/dev/null 2>&1; then
    fail "foreign run authorization must be refused"
fi

echo "==> state from a different run cannot license an exemption"
write_defaults
rm -f "$state" "${state%.json}.spend.json"
printf '%s' "$classifier_prev" >"${fixtures}/head"
"$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$classifier_prev" --attempt 1 --timeout-min 15 --run-id run-a >/dev/null
jq '.phase = "attached" | .trigger_comment_id = 4242 |
    .requested_at = .reserved_at' "$state" >"${state}.next"
mv "${state}.next" "$state"
printf '%s' '{"status":"ahead","files":[{"filename":"docs/unrelated.md"}]}' \
    >"${fixtures}/compare-${classifier_prev}___${classifier_new}.json"
printf '%s' '{"files":[{"filename":"src/a.js"}]}' \
    >"${fixtures}/compare-${classifier_base}___${classifier_prev}.json"
printf '%s' '{"files":[{"filename":"src/a.js"}]}' \
    >"${fixtures}/compare-${classifier_base}___${classifier_new}.json"
printf '%s' "$classifier_new" >"${fixtures}/head"
# Same evidence as the exempt case above — only the run differs.
"$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$classifier_new" --attempt 1 --timeout-min 15 --run-id run-b >/dev/null
[ "$(jq -r '.charge' "$state")" = "charged" ] ||
    fail "cross-run state must charge: $(jq -r '.charge_reason' "$state")"
[ "$(jq -r '.charged_cycles' "$state")" = "1" ] ||
    fail "a new run restarts the totals, got $(jq -r '.charged_cycles' "$state")"

write_defaults
# --------------------------------------------------------------------------
# harmon-devkit#1050: the reply shapes this classifier has met in practice.
# Every body below is verbatim from the run the child issue recorded, so a
# reworded fixture cannot make a case pass that the real reply would fail.
# --------------------------------------------------------------------------
trigger_id=123
request_time='2026-07-31T08:00:00Z'

# The usage-limit reply exactly as the connector posted it on
# evanharmon1/harmon-init#1020 (comment 5380551548, 2026-08-22T13:01:57Z).
quota_reply_body='You have reached your Codex usage limits for code reviews. You can see your limits in the [Codex usage dashboard](https://chatgpt.com/codex/cloud/settings/usage).'

write_quota_reply() {
    jq -cn \
        --argjson id "$actor_id" \
        --arg login "$actor_login" \
        --arg body "${2:-$quota_reply_body}" \
        --arg created "$1" \
        '[[
          {
            id:5380551548,user:{id:$id,login:$login},
            created_at:$created,body:$body
          }
        ]]' >"${fixtures}/comments.pages.json"
}

echo "==> harmon-devkit#573: the usage-limit reply is terminal within one check, not pending"
new_cycle
write_quota_reply '2026-07-31T08:00:03Z'
# One minute in: the old behaviour held this at `pending` for the whole window
# and then spent attempt 2 on the same answer — ~30 minutes to learn something
# the bot said in five seconds. The reply is an ANSWER, so it terminates now.
run_check '2026-07-31T08:01:00Z'
assert_status 15 quota-exhausted
printf '%s' "$check_out" | jq -e '.detail | test("usage limit is exhausted")' >/dev/null ||
    fail "the quota result must name the exhausted limit: $check_out"
printf '%s' "$check_out" | jq -e '.detail | test("named no reset time")' >/dev/null ||
    fail "a reply with no reset time must say so rather than imply one: $check_out"
printf '%s' "$check_out" | jq -e 'has("accepted") | not' >/dev/null ||
    fail "a quota result is not accepted evidence: $check_out"

echo "==> harmon-devkit#573: the quota answer stays terminal past the window, never retry or escalate"
# Challenge round 3, finding `challenge-r3-codex-adversarial-15` (P3): this
# slot used to run no command at all — it re-tested the PREVIOUS case's
# `$check_rc`, which that case had already asserted, so it could never fail
# and it inflated the suite's advertised count.
#
# It drives its own cycle now and pins a property the case above does not: the
# quota answer is terminal for the HEAD, not merely early. Before the window
# elapses it is 15, and after the window elapses it is still 15 — never 12 or
# 13. If the quota reply were consulted only as an early exit, the second
# assertion would come back `retry`.
new_cycle
write_quota_reply '2026-07-31T08:00:03Z'
run_check '2026-07-31T08:01:00Z'
assert_status 15 quota-exhausted
run_check '2026-07-31T08:31:00Z'
assert_status 15 quota-exhausted
[ "$check_rc" -ne 12 ] && [ "$check_rc" -ne 13 ] ||
    fail "a quota answer must never degrade into a retry or an escalation: $check_out"

echo "==> harmon-devkit#573: a reset time in the reply is parsed and reported"
new_cycle
write_quota_reply '2026-07-31T08:00:03Z' \
    'You have reached your Codex usage limits for code reviews. Limits reset at 2026-07-31T14:00:00Z.'
run_check '2026-07-31T08:01:00Z'
assert_status 15 quota-exhausted
printf '%s' "$check_out" | jq -e '.detail | test("resets at 2026-07-31T14:00:00Z")' >/dev/null ||
    fail "the parsed reset time must reach the detail: $check_out"

echo "==> harmon-devkit#573: reserve --attempt 2 is refused with the quota reason"
# The state now carries the recorded answer, so the one bounded re-trigger
# cannot be spent on a reviewer that already said no.
[ "$(jq -r '.quota_exhausted_at // empty' "$state")" = "2026-07-31T08:00:03Z" ] ||
    fail "check must record the usage-limit answer on the cycle state: $(jq -c . "$state")"
set +e
quota_reserve_out="$("$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 2 2>&1)"
quota_reserve_rc=$?
set -e
[ "$quota_reserve_rc" -eq 2 ] ||
    fail "attempt 2 after a quota answer must be refused: $quota_reserve_out"
grep -Fq 'exhausted code-review usage limit' <<<"$quota_reserve_out" ||
    fail "the refusal must name the quota reason: $quota_reserve_out"
grep -Fq 'resets at 2026-07-31T14:00:00Z' <<<"$quota_reserve_out" ||
    fail "the refusal must carry the reset time when one is known: $quota_reserve_out"

echo "==> harmon-devkit#573: an unrecognised reply keeps the previous pending behaviour"
new_cycle
write_quota_reply '2026-07-31T08:00:03Z' 'Something else entirely happened.'
run_check '2026-07-31T08:01:00Z'
assert_status 11 pending

echo "==> harmon-devkit#573: a usage-limit reply predating the trigger is not this cycle's answer"
new_cycle
write_quota_reply '2026-07-31T07:59:59Z'
run_check '2026-07-31T08:01:00Z'
assert_status 11 pending

echo "==> harmon-devkit#675: a top-level self-fix summary is informational, not a finding"
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "${head_sha:0:7}" \
    '[[
      {
        id:5504087486,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:03Z",
        body:(
          "### Summary\n\n" +
          "* Reviewed commit `" + $prefix + "` and found no additional code changes necessary.\n" +
          "* Confirmed the implement workflow now invokes the review stage through the Skill tool.\n\n" +
          "**Testing**\n\n* ✅ `git diff --check`\n"
        )
      }
    ]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:01:00Z'
# Before the fix this exited 10 ("current-head conversation finding requires
# adjudication") and `settle` then refused it for carrying no badge, so the
# cycle could never report clean for that head whatever the real review said.
assert_status 11 pending
[ "$check_rc" -ne 10 ] ||
    fail "an unbadged self-report must not be a finding: $check_out"

echo "==> harmon-devkit#675: a self-fix summary does not shadow a genuine clean verdict"
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "${head_sha:0:10}" \
    '[[
      {
        id:5505183082,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:02Z",
        body:("Codex Review: Didn\u0027t find any major issues. Nice work!\n\n**Reviewed commit:** `" + $prefix + "`")
      },
      {
        id:5504087486,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:30Z",
        body:("### Summary\n\n* Reviewed commit `" + $prefix + "` and found no additional code changes necessary.\n")
      }
    ]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean
assert_accepted comment 5505183082

echo "==> harmon-devkit#675: a BADGED bot follow-up shape is still a finding"
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "${head_sha:0:7}" \
    '[[
      {
        id:5504087487,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:03Z",
        body:(
          "### Summary\n\n" +
          "**![P1 Badge](https://img.shields.io/badge/P1-orange?style=flat) Authorize a writer for the Codex trigger**\n\n" +
          "Reviewed commit `" + $prefix + "` and the write boundary still has no executable path.\n"
        )
      }
    ]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings

echo "==> harmon-devkit#737: findings from two reviews on one head are all enumerated"
new_cycle
# Two bot reviews on the same head, 18 minutes apart, as observed on
# harmon-devkit#720: the first review's finding is answered, the second's two
# are not. `check` must enumerate every unanswered thread, from both reviews —
# one accepted review id cannot name findings that came from two.
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" '
    [[
      {
        id:5090131900,user:{id:$id,login:$login},
        submitted_at:"2026-07-31T08:00:04Z",commit_id:$head,
        body:("\n### 💡 Codex Review\n\nHere are some automated review suggestions for this pull request.\n\n**Reviewed commit:** `" + ($head[0:10]) + "`")
      },
      {
        id:5090131921,user:{id:$id,login:$login},
        submitted_at:"2026-07-31T08:18:04Z",commit_id:$head,
        body:("\n### 💡 Codex Review\n\nHere are some automated review suggestions for this pull request.\n\n**Reviewed commit:** `" + ($head[0:10]) + "`")
      }
    ]]' >"${fixtures}/reviews.pages.json"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --argjson owner "$owner_id" \
    --arg head "$head_sha" '
    [[
      {
        id:701,user:{id:$id,login:$login},path:"a.sh",
        pull_request_review_id:5090131900,
        original_commit_id:$head,created_at:"2026-07-31T08:00:05Z",
        body:"**P1** first review finding"
      },
      {
        id:702,user:{id:$owner,login:"owner"},path:"a.sh",
        in_reply_to_id:701,author_association:"OWNER",
        original_commit_id:$head,created_at:"2026-07-31T08:05:00Z",
        body:"Adjudicated and fixed."
      },
      {
        id:703,user:{id:$id,login:$login},path:"b.sh",
        pull_request_review_id:5090131921,
        original_commit_id:$head,created_at:"2026-07-31T08:18:05Z",
        body:"**P1** second review finding"
      },
      {
        id:704,user:{id:$id,login:$login},path:"c.sh",
        pull_request_review_id:5090131921,
        original_commit_id:$head,created_at:"2026-07-31T08:18:06Z",
        body:"**P2** another second-review finding"
      }
    ]]' >"${fixtures}/inline.pages.json"
run_check '2026-07-31T08:19:00Z'
assert_status 10 findings
printf '%s' "$check_out" |
    jq -e '[.unanswered[].comment_id] | sort == [703, 704]' >/dev/null ||
    fail "every unanswered thread on the head must be enumerated: $check_out"
printf '%s' "$check_out" |
    jq -e '[.unanswered[].review_id] | unique == [5090131921]' >/dev/null ||
    fail "each unanswered thread must name the review it came from: $check_out"
printf '%s' "$check_out" |
    jq -e '[.unanswered[].path] | sort == ["b.sh", "c.sh"]' >/dev/null ||
    fail "each unanswered thread must name its file: $check_out"

echo "==> harmon-devkit#737: a later bot review returns a clean cycle to findings"
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" '
    [[
      {
        id:5090131900,user:{id:$id,login:$login},
        submitted_at:"2026-07-31T08:00:04Z",commit_id:$head,
        body:("Codex Review: Didn\u0027t find any major issues. Nice work!\n\n**Reviewed commit:** `" + ($head[0:10]) + "`")
      },
      {
        id:5090131921,user:{id:$id,login:$login},
        submitted_at:"2026-07-31T08:18:04Z",commit_id:$head,
        body:("\n### 💡 Codex Review\n\n**P1** a finding stated in the review body.\n\n**Reviewed commit:** `" + ($head[0:10]) + "`")
      }
    ]]' >"${fixtures}/reviews.pages.json"
run_check '2026-07-31T08:19:00Z'
assert_status 10 findings
assert_accepted review 5090131921

echo "==> harmon-devkit#737: the fetch budget honours --now instead of decaying on wall clock"
# Exercised through `attach`, not `check`. Challenge round 3, finding
# `challenge-r3-codex-adversarial-9`, removed the clamp for `check` entirely
# (it starved the final evidence sweep in the last minute of the window, the
# same failure the post-window carve-out exists to prevent), so `check` is no
# longer a surface where the clock can move the budget at all. `attach` still
# clamps, so it is where the injected clock is still observable.
#
# Reserved at 08:00:00 with a 15-minute window and attached at 08:14:30 by the
# INJECTED clock: 30 seconds remain, so each call is clamped to 30. Real wall
# clock is years past this fixture and would land in the post-window branch
# with a budget of 1 — so 30 is derivable only from `--now`, which is what
# makes this discriminating rather than agreeing with both clocks.
write_defaults
rm -f "$state" "${state%.json}.spend.json"
"$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 >/dev/null
jq --arg reserved "$request_time" '.reserved_at = $reserved' \
    "$state" >"${state}.next"
mv "${state}.next" "$state"
: >"$timeout_args_log"
TIMEOUT_ARGS_LOG="$timeout_args_log" "$helper" attach \
    --state "$state" --trigger-id "$trigger_id" \
    --now '2026-07-31T08:14:30Z' >/dev/null
injected_budget="$(grep 'issues/comments' "$timeout_args_log" | awk '{print $3}' | head -1)"
[ "$injected_budget" = "30" ] ||
    fail "the injected clock must govern the fetch budget (expected 30, got '$injected_budget')"

echo "==> challenge-r3-codex-adversarial-9: check keeps its full budget on BOTH sides of the window boundary"
# The defect: the post-window carve-out gave `check` its flat 60 only once
# `remaining <= 0`, so a check landing inside the final 59 seconds clamped
# every read to a sub-second budget and reported readable evidence absent —
# one minute before the carve-out would have saved it.
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    '[[
      {
        id:9500,user:{id:$id,login:$login},
        content:"+1",created_at:"2026-07-31T08:00:30Z"
      }
    ]]' >"${fixtures}/reactions.pages.json"
for boundary in '2026-07-31T08:14:59Z' '2026-07-31T08:15:01Z'; do
    : >"$timeout_args_log"
    export TIMEOUT_ARGS_LOG="$timeout_args_log"
    run_check "$boundary"
    unset TIMEOUT_ARGS_LOG
    assert_status 0 clean
    boundary_budget="$(grep 'reviews?per_page=100' "$timeout_args_log" | awk '{print $3}')"
    [ "$boundary_budget" = "60" ] ||
        fail "check must keep its full budget at $boundary, got '$boundary_budget'"
done

# --------------------------------------------------------------------------
# harmon-devkit#1050 challenge round 1/5 — adjudicated findings and the two
# challenger-observed items. Each case is the attack the finder (or the
# challenger) actually reproduced, so a regression re-opens the exact hole.
# --------------------------------------------------------------------------
trigger_id=123
request_time='2026-07-31T08:00:00Z'

echo "==> challenge-r1-codex-adversarial-1: an unbadged concern under a bare Summary heading is a finding, not informational"
# The reproduced fail-open: an older clean verdict plus a NEWER unbadged
# top-level comment stating a real concern under `### Summary`. The first
# version of `is_self_report` accepted the heading alone, classified this
# `informational`, dropped it from all three blocking scans, and accepted the
# older clean result — exit 0 over an unanswered defect.
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "${head_sha:0:10}" \
    '[[
      {
        id:5505183082,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:02Z",
        body:("Codex Review: Didn\u0027t find any major issues. Nice work!\n\n**Reviewed commit:** `" + $prefix + "`")
      },
      {
        id:5504087486,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:30Z",
        body:("### Summary\n\nThe authorization check on the trigger broker is missing; any caller can post it.\n\nReviewed commit `" + $prefix + "`")
      }
    ]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings
[ "$check_rc" -ne 0 ] ||
    fail "an unbadged concern must never be dropped as informational: $check_out"

echo "==> challenge-r1-codex-adversarial-1: a genuine self-fix report still needs a self-work marker, not just the heading"
# Both observed self-report bodies carry one: harmon-devkit#710 says "Reviewed
# commit ... and found no additional code changes necessary", harmon-devkit#665
# says "Committed the change on `<branch>` as `<sha>`" and "A pull request
# could not be created". Each must still classify informational.
for marker in \
    'Reviewed commit `SHA` and found no additional code changes necessary.' \
    'Committed the change on `codex/name-review-trigger-broker` as `77379cf`.' \
    'A pull request could not be created because the required tool is unavailable.'; do
    new_cycle
    jq -cn \
        --argjson id "$actor_id" \
        --arg login "$actor_login" \
        --arg prefix "${head_sha:0:10}" \
        --arg marker "${marker//SHA/${head_sha:0:7}}" \
        '[[
          {
            id:5505183082,user:{id:$id,login:$login},
            created_at:"2026-07-31T08:00:02Z",
            body:("Codex Review: Didn\u0027t find any major issues. Nice work!\n\n**Reviewed commit:** `" + $prefix + "`")
          },
          {
            id:5504087486,user:{id:$id,login:$login},
            created_at:"2026-07-31T08:00:30Z",
            body:("### Summary\n\n* " + $marker + "\n\n**Reviewed commit:** `" + $prefix + "`")
          }
        ]]' >"${fixtures}/comments.pages.json"
    run_check '2026-07-31T08:01:00Z'
    assert_status 0 clean
    assert_accepted comment 5505183082
done

echo "==> challenge-r1-codex-adversarial-1: a finding footer defeats the self-report shape"
# "Useful? React with 👍 / 👎." is the machine-emitted line Codex appends to a
# finding — the same class of signal as the badge, and it wins over the shape.
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "${head_sha:0:10}" \
    '[[
      {
        id:5504087486,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:30Z",
        body:("### Summary\n\n* Committed the change on `codex/x` as `77379cf`.\n\nThe rollback path still drops the lock.\n\nReviewed commit `" + $prefix + "`\n\nUseful? React with 👍 / 👎.")
      }
    ]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings

echo "==> item A: an invalid --now is a usage error, never a transient read"
# `clock_epoch` used to `die` inside a command substitution, so a malformed
# flag surfaced as exit 16 — the one class the gate repeats and the integrator
# poll loop never escalates.
new_cycle
set +e
bad_now_out="$("$helper" check --state "$state" --actor-id "$actor_id" \
    --actor-login "$actor_login" --now 'not-a-timestamp' 2>&1)"
bad_now_rc=$?
set -e
[ "$bad_now_rc" -eq 2 ] ||
    fail "an invalid --now must be a usage error (exit 2), got $bad_now_rc: $bad_now_out"
grep -Fq 'ISO-8601' <<<"$bad_now_out" ||
    fail "the usage error must name what is wrong with --now: $bad_now_out"
grep -Fq 'transient-read' <<<"$bad_now_out" &&
    fail "a usage error must never render as a transient read: $bad_now_out"

# Challenge round 2, findings `challenge-r2-codex-adversarial-5` and `-6`
# (both confirmed P2, disposition DELETE): round 1's item-B carve-out is gone,
# so its two cases go with it rather than being left asserting behaviour the
# code no longer has. The concern it addressed — a quota-exhausted head with no
# recovery route — is carried in #1115. The case below is what remains true and
# is the behaviour #1115 will change: a quota answer refuses a fresh same-head
# cycle outright.
echo "==> harmon-devkit#573: after a quota answer, a fresh same-head cycle is refused (recovery carried in #1115)"
new_cycle
write_quota_reply '2026-07-31T08:00:03Z' \
    'You have reached your Codex usage limits for code reviews. Limits reset at 2026-07-31T09:00:00Z.'
run_check '2026-07-31T08:01:00Z'
assert_status 15 quota-exhausted
set +e
requota_out="$("$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 --now '2026-07-31T09:00:01Z' 2>&1)"
requota_rc=$?
set -e
[ "$requota_rc" -eq 2 ] ||
    fail "a fresh same-head cycle must be refused after a quota answer: $requota_out"
grep -Fq 'uncontrolled duplicate trigger' <<<"$requota_out" ||
    fail "the refusal must be the single same-head reservation guard: $requota_out"

# --------------------------------------------------------------------------
# harmon-devkit#1050 challenge round 2/5 — the two invariants round 1's
# remediation was restructured to, plus the one original-provenance defect.
# --------------------------------------------------------------------------
trigger_id=123
request_time='2026-07-31T08:00:00Z'

echo "==> challenge-r2-codex-adversarial-1: a self-work marker beside a separate concern is NOT informational"
# Round 1 asked only whether a marker appeared anywhere, so a body could
# describe the bot's own work in one line and state an unanswered concern in
# the next and still be dropped from every blocking scan. The invariant:
# informational means the body states nothing but the bot's own work.
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "${head_sha:0:10}" \
    '[[
      {
        id:5505183082,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:02Z",
        body:("Codex Review: Didn\u0027t find any major issues. Nice work!\n\n**Reviewed commit:** `" + $prefix + "`")
      },
      {
        id:5504087486,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:30Z",
        body:("### Summary\n\n* Committed the change on `codex/x` as `abc1234`.\n\nThe authorization check on the trigger broker is missing.\n\nReviewed commit `" + $prefix + "`")
      }
    ]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings
[ "$check_rc" -ne 0 ] ||
    fail "a concern beside a work report must not be dropped: $check_out"

echo "==> challenge-r2-codex-adversarial-1: a report that states only the bot's own work is still informational"
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "${head_sha:0:10}" \
    '[[
      {
        id:5505183082,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:02Z",
        body:("Codex Review: Didn\u0027t find any major issues. Nice work!\n\n**Reviewed commit:** `" + $prefix + "`")
      },
      {
        id:5504087486,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:30Z",
        body:("### Summary\n\n* Committed the change on `codex/x` as `abc1234`.\n* A pull request could not be created because the tool is unavailable.\n\n**Testing**\n\n* ✅ `git diff --check`\n")
      }
    ]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean
assert_accepted comment 5505183082

echo "==> challenge-r2-codex-adversarial-3: settle can answer an unbadged comment the checker blocks on"
# The other half of the same invariant: no bot comment may strand a head. A
# self-report phrased outside the recognized shapes is `findings`, and that is
# only safe because it can now be settled.
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "${head_sha:0:10}" \
    '[[
      {
        id:5504087490,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:30Z",
        issue_url:"https://api.github.com/repos/example/repo/issues/493",
        body:("I went ahead and tidied the rollback path for you.\n\nReviewed commit `" + $prefix + "`")
      }
    ]]' >"${fixtures}/comments.pages.json"
jq -c '.[0][0]' "${fixtures}/comments.pages.json" >"${fixtures}/comment-5504087490.json"
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings
run_settle --surface comment --id 5504087490 --disposition declined \
    --note "adjudicated: the bot is describing its own work, no change owed"
[ "$settle_rc" -eq 0 ] ||
    fail "an unbadged comment the checker blocks on must be settleable: $settle_out"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean

echo "==> challenge-r2-codex-adversarial-3: settle still refuses what the checker does NOT block on"
# The domain widened to `findings`, not to everything: a clean verdict comment
# is not a finding and must stay unsettleable.
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "${head_sha:0:10}" \
    '[[
      {
        id:5505183083,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:02Z",
        issue_url:"https://api.github.com/repos/example/repo/issues/493",
        body:("Codex Review: Didn\u0027t find any major issues. Nice work!\n\n**Reviewed commit:** `" + $prefix + "`")
      }
    ]]' >"${fixtures}/comments.pages.json"
jq -c '.[0][0]' "${fixtures}/comments.pages.json" >"${fixtures}/comment-5505183083.json"
run_settle --surface comment --id 5505183083 --disposition declined --note "nope"
[ "$settle_rc" -ne 0 ] ||
    fail "a clean verdict must not be settleable: $settle_out"
grep -Fq 'not a finding this checker blocks on' <<<"$settle_out" ||
    fail "the refusal must name the widened domain: $settle_out"

# --------------------------------------------------------------------------
# harmon-devkit#1050 challenge round 3/5 — the SPLIT (#718's summary-table
# verdict surface is carried in #1117) and the rejection form replacing it,
# plus the original-change defects round 3 found.
# --------------------------------------------------------------------------
trigger_id=123
request_time='2026-07-31T08:00:00Z'

echo "==> challenge-r3 split: a badged comment that names no reviewed commit BLOCKS instead of vanishing"
# Rounds 1-3 each tried to bind such a comment by parsing its body, and each
# attempt lost the badge. Nothing is parsed now: it blocks, answerable by id.
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "${head_sha:0:10}" \
    '[[
      {
        id:5505183082,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:02Z",
        body:("Codex Review: Didn\u0027t find any major issues. Nice work!\n\n**Reviewed commit:** `" + $prefix + "`")
      },
      {
        id:5503087620,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:30Z",
        issue_url:"https://api.github.com/repos/example/repo/issues/493",
        body:"<!-- codex-pull-request-review-summary -->\n\n## Codex Review Summary\n\n| **Review** | **Status** | **Commit** |\n| --- | --- | --- |\n| Code Review | Completed | `deadbee` |\n\n**P1** the rollback path drops the lock."
      }
    ]]' >"${fixtures}/comments.pages.json"
jq -c '.[0][1]' "${fixtures}/comments.pages.json" >"${fixtures}/comment-5503087620.json"
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings
assert_accepted comment 5503087620

echo "==> challenge-r3 split: settle answers it by comment id, with no head in the body"
run_settle --surface comment --id 5503087620 --disposition declined \
    --note "adjudicated P2: the lock is released by the trap"
[ "$settle_rc" -eq 0 ] ||
    fail "an unbound badged finding must be settleable by id: $settle_out"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean

echo "==> challenge-r3 split: a badged comment naming this head keeps the ordinary bound path"
new_cycle
write_badged_comment 77
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings
assert_accepted comment 77

echo "==> challenge-r3-codex-adversarial-1: a benign <details> above the About block cannot hide a concern"
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "${head_sha:0:10}" \
    '[[
      {
        id:88,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:02Z",
        body:("Codex Review: Didn\u0027t find any major issues. Nice work!\n\n<details><summary>Notes</summary>context</details>\n\nThe rollback path drops the lock.\n\n**Reviewed commit:** `" + $prefix + "`\n\n<details> <summary>About Codex in GitHub</summary>\nblurb\n</details>")
      }
    ]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 2 indeterminate
[ "$check_rc" -ne 0 ] ||
    fail "a concern hidden behind a benign details block must never read clean: $check_out"

echo "==> challenge-r3-codex-adversarial-1: the genuine About block is still stripped and the verdict is clean"
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "${head_sha:0:10}" \
    '[[
      {
        id:89,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:02Z",
        body:("Codex Review: Didn\u0027t find any major issues. Nice work!\n\n**Reviewed commit:** `" + $prefix + "`\n\n<details> <summary>ℹ️ About Codex in GitHub</summary>\n<br/>\nReviews are triggered when you open a pull request.\n</details>")
      }
    ]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean
assert_accepted comment 89

echo "==> challenge-r3-codex-adversarial-8: a bot comment posted INTO a thread is adjudicated by that thread's reply"
new_cycle
codex_findings_review
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --argjson owner "$owner_id" \
    --arg head "$head_sha" '
    [[
      {
        id:900,user:{id:$owner,login:"owner"},path:"a.sh",
        author_association:"OWNER",
        original_commit_id:$head,created_at:"2026-07-31T08:00:04Z",
        body:"starting a thread"
      },
      {
        id:901,user:{id:$id,login:$login},path:"a.sh",
        in_reply_to_id:900,pull_request_review_id:120,
        original_commit_id:$head,created_at:"2026-07-31T08:00:05Z",
        body:"**P1** the rollback path drops the lock"
      },
      {
        id:902,user:{id:$owner,login:"owner"},path:"a.sh",
        in_reply_to_id:900,author_association:"OWNER",
        original_commit_id:$head,created_at:"2026-07-31T08:05:00Z",
        body:"Adjudicated P2 and fixed."
      }
    ]]' >"${fixtures}/inline.pages.json"
run_check '2026-07-31T08:06:00Z'
assert_status 0 clean

echo "==> challenge-r3-codex-adversarial-8: an unanswered in-thread bot comment still blocks"
new_cycle
codex_findings_review
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --argjson owner "$owner_id" \
    --arg head "$head_sha" '
    [[
      {
        id:900,user:{id:$owner,login:"owner"},path:"a.sh",
        author_association:"OWNER",
        original_commit_id:$head,created_at:"2026-07-31T08:00:04Z",
        body:"starting a thread"
      },
      {
        id:901,user:{id:$id,login:$login},path:"a.sh",
        in_reply_to_id:900,pull_request_review_id:120,
        original_commit_id:$head,created_at:"2026-07-31T08:05:05Z",
        body:"**P1** the rollback path drops the lock"
      },
      {
        id:902,user:{id:$owner,login:"owner"},path:"a.sh",
        in_reply_to_id:900,author_association:"OWNER",
        original_commit_id:$head,created_at:"2026-07-31T08:00:30Z",
        body:"an earlier reply, before the finding"
      }
    ]]' >"${fixtures}/inline.pages.json"
run_check '2026-07-31T08:06:00Z'
assert_status 10 findings

echo "==> challenge-r3-codex-adversarial-7: an inline finding with no citable review still reports findings, citing the comment"
new_cycle
printf '%s\n' '[[]]' >"${fixtures}/reviews.pages.json"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" '
    [[
      {
        id:955,user:{id:$id,login:$login},path:"a.sh",
        original_commit_id:$head,created_at:"2026-07-31T08:00:05Z",
        body:"**P1** an inline finding with no review behind it"
      }
    ]]' >"${fixtures}/inline.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings
assert_accepted comment 955
printf '%s' "$check_out" | jq -e '.accepted.reviewed_commit != null' >/dev/null ||
    fail "exit 10 must always carry complete accepted evidence: $check_out"

# --------------------------------------------------------------------------
# harmon-devkit#1050 challenge round 4/5 — the deletion round's two P1s, both
# in the unbound-badged blocking scan that replaced the split-out parser.
# --------------------------------------------------------------------------
trigger_id=123
request_time='2026-07-31T08:00:00Z'

echo "==> challenge-r4-codex-adversarial-1: settling the NEWEST unbound badge does not clear an older one"
# The scan used to keep only `last`, so the disposed check tested a single id:
# settle the newest and every older undisposed badge became invisible. Both
# must block, and the OLDEST is cited so repeated settling walks the list.
new_cycle
# A genuine clean verdict rides along so the cycle has terminal evidence of
# its own once the badges are answered. Settling an unbound badge REMOVES a
# block; it is not itself positive evidence (see the lane report's round-4
# decision request — that gap is with the orchestrator, not assumed here).
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "${head_sha:0:10}" \
    '[[
      {
        id:6001,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:10Z",
        issue_url:"https://api.github.com/repos/example/repo/issues/493",
        body:"**P0** the rollback path drops the lock."
      },
      {
        id:6002,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:20Z",
        issue_url:"https://api.github.com/repos/example/repo/issues/493",
        body:"**P1** a second, newer unbound finding."
      },
      {
        id:6009,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:40Z",
        body:("Codex Review: Didn\u0027t find any major issues. Nice work!\n\n**Reviewed commit:** `" + $prefix + "`")
      }
    ]]' >"${fixtures}/comments.pages.json"
jq -c '.[0][0]' "${fixtures}/comments.pages.json" >"${fixtures}/comment-6001.json"
jq -c '.[0][1]' "${fixtures}/comments.pages.json" >"${fixtures}/comment-6002.json"
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings
# The OLDEST is cited, not the newest.
assert_accepted comment 6001
printf '%s' "$check_out" | jq -e '[.unbound_badged[]] == [6001, 6002]' >/dev/null ||
    fail "every undisposed unbound badge must be enumerated, oldest first: $check_out"
# Settle the NEWEST: the older one must still block.
run_settle --surface comment --id 6002 --disposition declined --note "adjudicated: not a defect"
[ "$settle_rc" -eq 0 ] || fail "settling the newer badge should succeed: $settle_out"
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings
assert_accepted comment 6001
[ "$check_rc" -ne 0 ] ||
    fail "an older undisposed badge must still block after the newest is settled: $check_out"
# Settle the older one too: now the cycle can proceed.
run_settle --surface comment --id 6001 --disposition declined --note "adjudicated: released by the trap"
[ "$settle_rc" -eq 0 ] || fail "settling the older badge should succeed: $settle_out"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean
assert_accepted comment 6009

echo "==> challenge-r4-codex-adversarial-2 / review-r4 boundary: an edit cannot move a pre-trigger id"
# RESHAPED, `review-r5-codex-verification-3` (confirmed P2). This slot was
# titled "a badge EDITED IN after the trigger still blocks" and carried a
# comment created at 07:55 -- before the trigger -- with id 6003 against
# trigger 123. GitHub ids are monotonic, so that payload cannot exist, and
# under id ordering the case passed only because 6003 > 123. It therefore
# asserted that the documented boundary BLOCKS, ten lines above the case that
# asserts the same shape is clean.
#
# Both halves of the boundary are stated here instead, on ids that could
# actually occur. The original defect the r4-2 fixture was written for -- the
# blocking scan reading a narrower stamp than the guard it replaced -- is moot:
# there is no stamp.
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "${head_sha:0:10}" \
    '[[
      {
        id:6,user:{id:$id,login:$login},
        created_at:"2026-07-31T07:55:00Z",
        updated_at:"2026-07-31T08:00:30Z",
        issue_url:"https://api.github.com/repos/example/repo/issues/493",
        body:"**P0** a badge edited in after the trigger, on a pre-trigger id."
      },
      {
        id:6009,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:40Z",
        body:("Codex Review: Didn\u0027t find any major issues. Nice work!\n\n**Reviewed commit:** `" + $prefix + "`")
      }
    ]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean
assert_accepted comment 6009
printf '%s' "$check_out" | jq -e 'has("unbound_badged") | not' >/dev/null ||
    fail "an edit cannot lift a pre-trigger id over the boundary: $check_out"

echo "==> challenge-r4-codex-adversarial-2 / review-r4 boundary: a POST-trigger id blocks, edited or not"
# The other half, and the half that carries the r4-2 scenario: a badge that
# arrived after the trigger blocks whether or not it was edited afterwards.
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    '[[
      {
        id:6003,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:10Z",
        updated_at:"2026-07-31T08:00:30Z",
        issue_url:"https://api.github.com/repos/example/repo/issues/493",
        body:"**P0** a finding added by a later edit."
      }
    ]]' >"${fixtures}/comments.pages.json"
jq -c '.[0][0]' "${fixtures}/comments.pages.json" >"${fixtures}/comment-6003.json"
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings
assert_accepted comment 6003

echo "==> challenge-r4-codex-adversarial-2: a badge from before the trigger does not block"
# The inverse, so the invariant is an ordering and not "always block".
#
# Review round 4 (maintainer ruling): the ordering is the COMMENT ID now, so
# this fixture carries an id below the trigger id as a real pre-trigger comment
# would -- GitHub ids are monotonic. It used to carry id 6004 against trigger
# 123 and rely on its timestamps, which is a shape the API cannot produce.
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "${head_sha:0:10}" \
    '[[
      {
        id:110,user:{id:$id,login:$login},
        created_at:"2026-07-31T07:55:00Z",
        updated_at:"2026-07-31T07:55:00Z",
        body:"**P1** a finding from before this trigger."
      },
      {
        id:6005,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:02Z",
        body:("Codex Review: Didn\u0027t find any major issues. Nice work!\n\n**Reviewed commit:** `" + $prefix + "`")
      }
    ]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean
assert_accepted comment 6005

# --------------------------------------------------------------------------
# harmon-devkit#1050 challenge round 5/5 — the capped final round. `-7` proved
# by mutation that 188 green cases could not fail when the predicate family
# every badge-dropping bug lived in was removed. These cases kill the two
# surviving mutants and exercise the conjuncts that killed nothing.
# --------------------------------------------------------------------------
trigger_id=123
request_time='2026-07-31T08:00:00Z'

echo "==> challenge-r5-codex-adversarial-4: a badge in the TRIGGERS OWN SECOND is not dropped"
# Reproduced fail-open: the blocking scan was strict `>` while the
# clean-by-reaction path is inclusive `>=`, so one second decided between
# `exit 0 clean` and a live P0. Inclusive bound plus the monotonic comment-id
# tiebreak this file already uses for trigger reconstruction.
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    '[[
      {
        id:8001,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:00Z",
        issue_url:"https://api.github.com/repos/example/repo/issues/493",
        body:"**P0** the migration drops rows on rollback."
      }
    ]]' >"${fixtures}/comments.pages.json"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    '[[
      {
        id:9001,user:{id:$id,login:$login},
        content:"+1",created_at:"2026-07-31T08:00:05Z"
      }
    ]]' >"${fixtures}/reactions.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings
assert_accepted comment 8001
printf '%s' "$check_out" | jq -e '[.unbound_badged[]] == [8001]' >/dev/null ||
    fail "a same-second badge must be enumerated, not dropped: $check_out"

echo "==> review-r4 ruling: the id ordering blocks and settle answers it"
# THE MOOTED CLOCK FAMILY, in one case. This slot used to pin a same-second
# tiebreak, then an edit-provenance split, then an inclusive `>=` bound, then a
# reservation anchor -- five consecutive rounds, each closing one leak in one
# timestamp seam and each leaving another (`challenge-r5-codex-adversarial-4`,
# `review-r1-codex-verification-1`, `review-r2-codex-verification-2`,
# `review-r3-codex-verification-1`, `review-r4-codex-verification-1` and `-2`).
#
# The clock is gone. A badge blocks when its comment id exceeds the heads FIRST
# trigger id, and this case pins the other half of that trade: the block is
# always answerable by comment id, so erring closed costs one disposition.
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "${head_sha:0:10}" \
    '[[
      {
        id:8099,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:00Z",
        updated_at:"2026-07-31T08:00:00Z",
        issue_url:"https://api.github.com/repos/example/repo/issues/493",
        body:"**P0** a badge whose id outranks the first trigger."
      },
      {
        id:8002,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:30Z",
        body:("Codex Review: Didn\u0027t find any major issues. Nice work!\n\n**Reviewed commit:** `" + $prefix + "`")
      }
    ]]' >"${fixtures}/comments.pages.json"
jq -c '.[0][0]' "${fixtures}/comments.pages.json" >"${fixtures}/comment-8099.json"
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings
assert_accepted comment 8099
printf '%s' "$check_out" | jq -e '[.unbound_badged[]] == [8099]' >/dev/null ||
    fail "an id-ordered badge must be enumerated: $check_out"
run_settle --surface comment --id 8099 --disposition declined --note "adjudicated: belongs to an earlier cycle"
[ "$settle_rc" -eq 0 ] || fail "an id-ordered badge must be settleable: $settle_out"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean
assert_accepted comment 8002

echo "==> challenge-r5-codex-adversarial-4: a badge beats the clean-by-reaction race"
# The reproduced false clean this family started from: the reaction path is
# inclusive, so while the blocking scan dropped a badge stamped in the triggers
# own second a 👍 in the same cycle certified the head clean over a live P0.
#
# The scenario is carried; its mechanism is not. The badge outranks the trigger
# id, so no clock decides it and the race is settled by ordering.
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    '[[
      {
        id:8098,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:00Z",
        updated_at:"2026-07-31T08:00:00Z",
        issue_url:"https://api.github.com/repos/example/repo/issues/493",
        body:"**P0** posted after the trigger, racing a positive reaction."
      }
    ]]' >"${fixtures}/comments.pages.json"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    '[[
      {
        id:9099,user:{id:$id,login:$login},
        content:"+1",created_at:"2026-07-31T08:00:05Z"
      }
    ]]' >"${fixtures}/reactions.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings
assert_accepted comment 8098

echo "==> challenge-r5-codex-adversarial-4: a same-second usage-limit reply is terminal, not a retry"
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg body "$quota_reply_body" \
    '[[
      {
        id:8003,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:00Z",body:$body
      }
    ]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:16:00Z'
assert_status 15 quota-exhausted

echo "==> review-r3-codex-verification-1: a badge posted BETWEEN the two triggers still blocks"
# THE REPRODUCED FALSE CLEAN. `attach` rebases `requested_at` to each new
# trigger, so bounding the unbound scan on the request time made the lower
# bound the LATEST trigger: the connector answered attempt 1 late, the operator
# took its one sanctioned re-trigger, and the badge fell BELOW the new bound.
# No other scan can see it -- `comment_candidates` and `malformed_top_level`
# both need a `Reviewed commit` prefix an unbound badge does not have -- so the
# clean verdict on trigger 2 exited 0 over a live undisposed P0.
#
# The ordering is the head FIRST TRIGGER ID now (review round 4 ruling): it is
# written once at the first `attach`, carried across a re-reservation, and never
# rebased by the second `attach`. So this case pins all three -- the record, the
# carry, the refusal to rebase -- plus the scan that reads it. Round 3 anchored
# this on the reservation timestamp instead, which starved `attach` own fetch
# budget (`review-r4-codex-verification-1`); an id cannot expire.
trigger_id=123
request_time='2026-07-31T08:00:00Z'
new_cycle
attempt1_first_trigger="$(jq -r '.first_trigger_comment_id' "$state")"
[ "$attempt1_first_trigger" = "123" ] ||
    fail "attach must record the head first trigger id: $(jq -c . "$state")"
trigger_id=200
request_time='2026-07-31T08:15:30Z'
jq -cn \
    --argjson id "$trigger_id" \
    --argjson author "$trusted_trigger_actor_id" \
    --arg created "$request_time" \
    '{
      id:$id,user:{id:$author,login:"trusted-trigger"},
      body:"@codex review",created_at:$created,
      issue_url:"https://api.github.com/repos/example/repo/issues/493"
    }' >"${fixtures}/trigger.json"
"$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 2 >/dev/null
[ "$(jq -r '.first_trigger_comment_id' "$state")" = "$attempt1_first_trigger" ] ||
    fail "re-reserving attempt 2 must keep the head first trigger id: $(jq -c . "$state")"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "${head_sha:0:10}" \
    '[[
      {
        id:150,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:15:10Z",
        updated_at:"2026-07-31T08:15:10Z",
        issue_url:"https://api.github.com/repos/example/repo/issues/493",
        body:"**P0** the late answer to attempt 1, naming no reviewed commit."
      },
      {
        id:8400,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:16:00Z",
        body:("Codex Review: Didn\u0027t find any major issues. Nice work!\n\n**Reviewed commit:** `" + $prefix + "`")
      }
    ]]' >"${fixtures}/comments.pages.json"
jq -c '.[0][0]' "${fixtures}/comments.pages.json" >"${fixtures}/comment-150.json"
"$helper" attach --state "$state" --trigger-id 200 >/dev/null
[ "$(jq -r '.requested_at' "$state")" = "2026-07-31T08:15:30Z" ] ||
    fail "attach must still rebase requested_at to the new trigger: $(jq -c . "$state")"
[ "$(jq -r '.trigger_comment_id' "$state")" = "200" ] ||
    fail "attach must attach the new trigger: $(jq -c . "$state")"
[ "$(jq -r '.first_trigger_comment_id' "$state")" = "$attempt1_first_trigger" ] ||
    fail "attach must NOT rebase the head first trigger id: $(jq -c . "$state")"
# The window is deliberately elapsed: the clean half of this case rides the
# ordinary clean-comment path, which owes `require_latest_window_elapsed`.
# Blocking does not -- an unbound badge blocks whatever the clock says.
run_check '2026-07-31T08:31:00Z'
assert_status 10 findings
assert_accepted comment 150
printf '%s' "$check_out" | jq -e '[.unbound_badged[]] == [150]' >/dev/null ||
    fail "a badge between the two triggers must be enumerated: $check_out"
# And it is answerable, so erring closed costs one disposition.
run_settle --surface comment --id 150 --disposition declined --note "adjudicated: answered on the re-review"
[ "$settle_rc" -eq 0 ] || fail "a between-triggers badge must be settleable: $settle_out"
run_check '2026-07-31T08:31:00Z'
assert_status 0 clean
assert_accepted comment 8400
trigger_id=123
request_time='2026-07-31T08:00:00Z'

echo "==> review-r4-codex-verification-3: an unusable comment ID is indeterminate, and the ids are named"
# `review-r4-codex-verification-3` (fail-OPEN) and `-4` (fail-CLOSED) were one
# defect: the scan computed its two keys from different filter sets. A badge
# whose id was unusable matched neither and was silently dropped, while a
# head-bound, pre-trigger or already-disposed comment could land in the
# unusable key and block a head forever with no settle route.
#
# One domain (actor, badged, unbound, undisposed), answered exhaustively:
# unusable, prior, blocking -- and `check` verifies the three add up rather
# than trusting them. An id that is not a positive integer can be ordered
# against nothing and named in no `settle` call, so it is REPORTED.
# `review-r4-codex-verification-5`: with the ids, not just "the comment".
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    '[[
      {
        id:"not-a-number",user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:20Z",
        issue_url:"https://api.github.com/repos/example/repo/issues/493",
        body:"**P0** a badge whose id cannot be ordered or settled."
      }
    ]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 2 indeterminate
printf '%s' "$check_out" | jq -e '[.unbound_unusable[]] == ["not-a-number"]' >/dev/null ||
    fail "the indeterminate must name the unusable ids, not just the comment: $check_out"

echo "==> review-r4-codex-verification-4: a DISPOSED badge with an odd payload does not block forever"
# The fail-closed half. `unusable` used to apply none of the scan filters, so a
# disposed comment with an odd payload forced exit 2 on every later read, and
# no settle route existed because it was already settled. It is out of the
# domain now.
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "${head_sha:0:10}" \
    '[[
      {
        id:8150,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:20Z",
        issue_url:"https://api.github.com/repos/example/repo/issues/493",
        body:"**P0** a badge that will be settled."
      },
      {
        id:8151,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:40Z",
        body:("Codex Review: Didn\u0027t find any major issues. Nice work!\n\n**Reviewed commit:** `" + $prefix + "`")
      }
    ]]' >"${fixtures}/comments.pages.json"
jq -c '.[0][0]' "${fixtures}/comments.pages.json" >"${fixtures}/comment-8150.json"
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings
run_settle --surface comment --id 8150 --disposition declined --note "adjudicated: not a defect"
[ "$settle_rc" -eq 0 ] || fail "settling the badge must succeed: $settle_out"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean
assert_accepted comment 8151

echo "==> review-r3-codex-verification-3: a comment with only an update stamp is still settleable"
# `settle` read a comment result time as `.created_at` alone, so a shape
# `check` blocked on could be unanswerable. It reads
# `(.updated_at // .created_at)` now.
#
# The scan itself no longer looks at timestamps at all after the review round 4
# ruling, so this case pins `settle` rather than the ordering: a badge the id
# ordering admits must still be nameable in a disposition.
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "${head_sha:0:10}" \
    '[[
      {
        id:161,user:{id:$id,login:$login},
        updated_at:"2026-07-31T08:00:20Z",
        issue_url:"https://api.github.com/repos/example/repo/issues/493",
        body:"**P0** a badge carrying only an update stamp."
      },
      {
        id:8500,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:40Z",
        body:("Codex Review: Didn\u0027t find any major issues. Nice work!\n\n**Reviewed commit:** `" + $prefix + "`")
      }
    ]]' >"${fixtures}/comments.pages.json"
jq -c '.[0][0]' "${fixtures}/comments.pages.json" >"${fixtures}/comment-161.json"
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings
assert_accepted comment 161
run_settle --surface comment --id 161 --disposition declined --note "adjudicated: not a defect"
[ "$settle_rc" -eq 0 ] ||
    fail "a comment the scan admits must be settleable, not refused for its timestamp: $settle_out"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean
assert_accepted comment 8500

echo "==> challenge-r5-codex-adversarial-5: an in-thread bot self-fix summary is owed no reply"
# AGENTS.md: a self-fix summary "in a thread or as a top-level comment" is
# informational. The top-level half had three cases; the thread half had none,
# which is how the checker and the gate diverged unnoticed.
new_cycle
codex_findings_review
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --argjson owner "$owner_id" \
    --arg head "$head_sha" '
    [[
      {
        id:88,user:{id:$id,login:$login},path:"a.sh",
        pull_request_review_id:120,
        original_commit_id:$head,created_at:"2026-07-31T08:00:03Z",
        body:"**P1** the retry path is unguarded"
      },
      {
        id:89,user:{id:$owner,login:"owner"},path:"a.sh",
        in_reply_to_id:88,author_association:"OWNER",
        original_commit_id:$head,created_at:"2026-07-31T08:00:10Z",
        body:"Adjudicated P2 and fixed in `abc1234`."
      },
      {
        id:90,user:{id:$id,login:$login},path:"a.sh",
        in_reply_to_id:88,pull_request_review_id:120,
        original_commit_id:$head,created_at:"2026-07-31T08:00:20Z",
        body:"## Summary\n\n* Committed the change on `codex/x` as `abc1234`.\n\n**Testing**\n\n* ✅ `git diff --check`\n"
      }
    ]]' >"${fixtures}/inline.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean

echo "==> challenge-r5-codex-adversarial-5: a BADGED in-thread bot follow-up still blocks"
new_cycle
codex_findings_review
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --argjson owner "$owner_id" \
    --arg head "$head_sha" '
    [[
      {
        id:88,user:{id:$id,login:$login},path:"a.sh",
        pull_request_review_id:120,
        original_commit_id:$head,created_at:"2026-07-31T08:00:03Z",
        body:"**P1** the retry path is unguarded"
      },
      {
        id:89,user:{id:$owner,login:"owner"},path:"a.sh",
        in_reply_to_id:88,author_association:"OWNER",
        original_commit_id:$head,created_at:"2026-07-31T08:00:10Z",
        body:"Adjudicated P2 and fixed in `abc1234`."
      },
      {
        id:90,user:{id:$id,login:$login},path:"a.sh",
        in_reply_to_id:88,pull_request_review_id:120,
        original_commit_id:$head,created_at:"2026-07-31T08:00:20Z",
        body:"## Summary\n\n**P1** and the rollback path still drops the lock.\n\n* Committed the change on `codex/x` as `abc1234`.\n"
      }
    ]]' >"${fixtures}/inline.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings

echo "==> review-r2-codex-verification-1: a self-report-only inline set is pending, not a human hand-off"
# Challenge round 5 taught the inline partition to exempt a self-fix summary
# and left the COUNT that guards it unfiltered, so a head whose only actor
# inline comment was informational counted 1, produced an empty bot set, and
# tripped the attribution assertion that requires at least one attributed
# review — exit 2, a hand-off to a human over a state AGENTS.md calls
# informational. Reproduced as the asymmetry below: same substantive state,
# and before the fix these two cases answered 2 and 11.
new_cycle
printf '%s\n' '[[]]' >"${fixtures}/reviews.pages.json"
printf '%s\n' '[[]]' >"${fixtures}/comments.pages.json"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" '
    [[
      {
        id:90,user:{id:$id,login:$login},path:"a.sh",
        pull_request_review_id:120,
        original_commit_id:$head,created_at:"2026-07-31T08:00:20Z",
        body:"## Summary\n\n* Committed the change on `codex/x` as `abc1234`.\n\n**Testing**\n\n* PASS `git diff --check`\n"
      }
    ]]' >"${fixtures}/inline.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 11 pending

echo "==> review-r2-codex-verification-1: the zero-inline control answers identically"
# The comparison that makes the case above a defect rather than a preference:
# with no actor inline comments at all the same head reaches the same pending
# path, so one informational comment must not change the answer.
new_cycle
printf '%s\n' '[[]]' >"${fixtures}/reviews.pages.json"
printf '%s\n' '[[]]' >"${fixtures}/comments.pages.json"
printf '%s\n' '[[]]' >"${fixtures}/inline.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 11 pending

echo "==> challenge-r5-codex-adversarial-6: unanswered[] carries the THREAD ROOT"
# integrator.md feeds this into `unanswered_thread_roots`, which the schema
# defines as thread ids; the per-comment id is not one for an in-thread reply.
new_cycle
codex_findings_review
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --argjson owner "$owner_id" \
    --arg head "$head_sha" '
    [[
      {
        id:700,user:{id:$owner,login:"owner"},path:"a.sh",
        author_association:"OWNER",
        original_commit_id:$head,created_at:"2026-07-31T08:00:01Z",
        body:"opening the thread"
      },
      {
        id:701,user:{id:$id,login:$login},path:"a.sh",
        in_reply_to_id:700,pull_request_review_id:120,
        original_commit_id:$head,created_at:"2026-07-31T08:00:05Z",
        body:"**P1** an unanswered finding posted into the thread"
      }
    ]]' >"${fixtures}/inline.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings
printf '%s' "$check_out" | jq -e '[.unanswered[].thread_root] == [700]' >/dev/null ||
    fail "unanswered[] must carry the thread root, not the comment id: $check_out"
printf '%s' "$check_out" | jq -e '[.unanswered[].comment_id] == [701]' >/dev/null ||
    fail "the comment id stays alongside the root: $check_out"

echo "==> challenge-r5-codex-adversarial-7: the Reviewed-commit exclusion is load-bearing (mutant 1)"
# Removing `select(... test("Reviewed commit...")) | not)` from the unbound scan
# survived all 188 cases. A BOUND badged comment must go down the ordinary
# verdict path and be cited as a bound finding, never enumerated as unbound.
new_cycle
write_badged_comment 77
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings
assert_accepted comment 77
printf '%s' "$check_out" | jq -e 'has("unbound_badged") | not' >/dev/null ||
    fail "a comment naming this head is BOUND and must not be reported unbound: $check_out"

echo "==> challenge-r5-codex-adversarial-7: the no-badge conjunct of is_self_report is load-bearing (mutant 2)"
# Dropping `(has_severity_marker | not)` from `is_self_report` survived all 188
# cases, while the round-2 safety argument leans on it: a BADGED body must
# never reach `informational`, whatever else it looks like.
#
# THE BODY IS SHAPED TO ISOLATE ONE CONJUNCT, which is the whole point of `-7`.
# A first attempt at this case ended with a bare `Reviewed commit ...` line,
# so `states_only_own_work` rejected the body first and the case passed with
# the badge conjunct removed — a case that cannot fail, which is exactly the
# defect `-7` reported. Every line here is a valid self-report line (heading,
# bullet, the whole-line metadata form), so the badge is the ONLY thing
# standing between this body and `informational`.
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "${head_sha:0:10}" \
    '[[
      {
        id:7701,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:02Z",
        body:("Codex Review: Didn\u0027t find any major issues. Nice work!\n\n**Reviewed commit:** `" + $prefix + "`")
      },
      {
        id:7702,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:30Z",
        body:("### Summary\n\n* **P1** Committed the change on `codex/x` as `abc1234`.\n\n**Reviewed commit:** `" + $prefix + "`")
      }
    ]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings
[ "$check_rc" -ne 0 ] ||
    fail "a badged body must never classify informational: $check_out"

echo "==> challenge-r5-codex-adversarial-7: the finding-footer conjunct of is_self_report is load-bearing"
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "${head_sha:0:10}" \
    '[[
      {
        id:7703,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:02Z",
        body:("Codex Review: Didn\u0027t find any major issues. Nice work!\n\n**Reviewed commit:** `" + $prefix + "`")
      },
      {
        id:7704,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:30Z",
        body:("### Summary\n\n* Committed the change on `codex/x` as `abc1234`.\n* Useful? React with 👍 / 👎.\n\n**Reviewed commit:** `" + $prefix + "`")
      }
    ]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings

echo "==> challenge-r5-codex-adversarial-7: the summary-heading conjunct of is_self_report is load-bearing"
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "${head_sha:0:10}" \
    '[[
      {
        id:7705,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:02Z",
        body:("Codex Review: Didn\u0027t find any major issues. Nice work!\n\n**Reviewed commit:** `" + $prefix + "`")
      },
      {
        id:7706,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:30Z",
        body:("* Committed the change on `codex/x` as `abc1234`.\n\n**Reviewed commit:** `" + $prefix + "`")
      }
    ]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings

echo "==> challenge-r5-codex-adversarial-8: a window longer than the ceiling is still bounded by its own timeout"
# The deleted clamp claimed to protect this. It still holds without it.
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    '[[
      {
        id:9302,user:{id:$id,login:$login},
        content:"eyes",created_at:"2026-07-31T08:00:01Z"
      }
    ]]' >"${fixtures}/reactions.pages.json"
set +e
long_out="$("$watchdog_bin" -k 5 "$watchdog_sec" "$helper" check \
    --state "$state" --actor-id "$actor_id" --actor-login "$actor_login" \
    --timeout-min 45 --now '2026-07-31T08:40:00Z' 2>&1)"
long_rc=$?
set -e
check_watchdog "$long_rc" long_window "$long_out"
[ "$long_rc" -eq 11 ] ||
    fail "a 45-minute window must still be pending at 40 minutes: $long_out"

# --------------------------------------------------------------------------
# harmon-devkit#1050 review round 1/5. `-6` found five exit-16 call sites no
# case reached; `-5` found five more surviving mutants in the predicate family
# challenge round 5 fixed at two sites. One discriminating case each.
# --------------------------------------------------------------------------
trigger_id=123
request_time='2026-07-31T08:00:00Z'

echo "==> review-r4 ruling: the documented boundary — a pre-trigger comment EDITED to add a badge is not covered"
# RETIRED AND REVERSED, deliberately. This slot used to be
# `review-r1-codex-verification-1`, which pinned the opposite: a comment
# created before the trigger and edited inside the triggers own second had to
# BLOCK, via a stamp split by edit provenance. That predicate and the four
# others in its family each produced a fresh false clean the next round found,
# so the maintainer ruling replaced the whole seam with comment-id ordering.
#
# Ids cannot see an edit. So this shape is OUT OF SCOPE now, and it is stated
# here as an executable statement of the boundary rather than left to be
# rediscovered: the trade is that the reviewer would have to edit an older
# comment instead of posting a new one, against five rounds of demonstrated
# clock leaks. Same sentence in `docs/glossary.md` and
# `docs/guides/codex-review.md`.
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "${head_sha:0:10}" \
    '[[
      {
        id:5,user:{id:$id,login:$login},
        created_at:"2026-07-31T07:50:00Z",
        updated_at:"2026-07-31T08:00:00Z",
        issue_url:"https://api.github.com/repos/example/repo/issues/493",
        body:"**P0** a finding added by an edit in the triggers own second."
      },
      {
        id:8300,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:30Z",
        body:("Codex Review: Didn\u0027t find any major issues. Nice work!\n\n**Reviewed commit:** `" + $prefix + "`")
      }
    ]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean
assert_accepted comment 8300
printf '%s' "$check_out" | jq -e 'has("unbound_badged") | not' >/dev/null ||
    fail "a pre-trigger id is outside the boundary and must not be enumerated: $check_out"

echo "==> review-r4 ruling: an id AT the first trigger does not block"
# The boundary inverse, adjacent to it rather than far from it, so the
# comparison is pinned as strictly-greater and not as something looser. This
# slot used to pin a one-second-before-the-request timestamp; the clock is gone
# and the adjacent value is the trigger id itself.
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --argjson trigger "$trigger_id" \
    --arg prefix "${head_sha:0:10}" \
    '[[
      {
        id:$trigger,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:00Z",
        updated_at:"2026-07-31T08:00:00Z",
        body:"**P0** a badge whose id IS the first trigger id."
      },
      {
        id:8301,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:30Z",
        body:("Codex Review: Didn\u0027t find any major issues. Nice work!\n\n**Reviewed commit:** `" + $prefix + "`")
      }
    ]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean
assert_accepted comment 8301

echo "==> review-r4-codex-verification-2: a RECONSTRUCTED reservation cannot hide a badge"
# `attach` supports a trigger that predates the local reservation (state
# recovery), so `reserved_at > requested_at` is a supported state -- and while
# the scan bounded on the reservation, every badge in that gap was dropped
# while `like_evidence` still bounded on the request time and exited 0. The
# same false clean the whole family kept producing, reached from the other
# side.
#
# Ids do not care which of the two timestamps is larger. The reconstruction
# keeps the id of the trigger it was rebuilt around, and a badge above it
# blocks.
trigger_id=300
request_time='2026-07-31T08:00:00Z'
write_defaults
rm -f "$state" "${state%.json}.spend.json"
"$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 >/dev/null
# A reservation stamped AFTER its own trigger: the recovery shape.
jq '.reserved_at = "2026-07-31T08:10:00Z"' "$state" >"${state}.next"
mv "${state}.next" "$state"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --argjson trusted "$trusted_trigger_actor_id" \
    --arg prefix "${head_sha:0:10}" \
    '[[
      {
        id:301,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:05:00Z",
        updated_at:"2026-07-31T08:05:00Z",
        issue_url:"https://api.github.com/repos/example/repo/issues/493",
        body:"**P0** posted between the trigger and the reconstructed reservation."
      },
      {
        id:8600,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:12:00Z",
        body:("Codex Review: Didn\u0027t find any major issues. Nice work!\n\n**Reviewed commit:** `" + $prefix + "`")
      }
    ]]' >"${fixtures}/comments.pages.json"
"$helper" attach --state "$state" --trigger-id 300 >/dev/null
[ "$(jq -r '.first_trigger_comment_id' "$state")" = "300" ] ||
    fail "attach must record the head first trigger id: $(jq -c . "$state")"
run_check '2026-07-31T08:20:00Z'
assert_status 10 findings
assert_accepted comment 301
printf '%s' "$check_out" | jq -e '[.unbound_badged[]] == [301]' >/dev/null ||
    fail "a badge above the first trigger id must block whatever the reservation says: $check_out"
trigger_id=123
request_time='2026-07-31T08:00:00Z'

echo "==> review-r4-codex-verification-6: settle reads get a FLAT per-call budget"
# `settle` claimed a flat budget by leaving `state_reserved` unset, but
# `window_anchor` is `${state_requested:-${state_reserved:-}}` and `settle`
# read `state_requested` five lines above the comment -- so the anchor never
# reached the fallback and every settlement read ran on the one-second clamp.
# Settlement is a human act that lands long after the window closes, so the
# clamp applied always, not rarely.
#
# The slow endpoint sleeps 5 seconds. Under the clamp the fetch is killed at
# one and `settle` dies; with a flat budget it completes.
trigger_id=123
# jq, not `date -d`: GNU-only relative dates stop the suite on macOS (#1136).
request_time="$(jq -nr 'now - 1200 | floor | todateiso8601')"
write_defaults
rm -f "$state" "${state%.json}.spend.json"
"$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 >/dev/null
jq --arg t "$request_time" '.reserved_at = $t' "$state" >"${state}.next"
mv "${state}.next" "$state"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    '[[
      {
        id:8700,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:20Z",
        issue_url:"https://api.github.com/repos/example/repo/issues/493",
        body:"**P0** a badge to settle through a slow endpoint."
      }
    ]]' >"${fixtures}/comments.pages.json"
jq -c '.[0][0]' "${fixtures}/comments.pages.json" >"${fixtures}/comment-8700.json"
"$helper" attach --state "$state" --trigger-id "$trigger_id" >/dev/null
printf '%s\n' 'issues/comments/8700' >"${fixtures}/slow-endpoint"
settle_start_seconds=$SECONDS
run_settle --surface comment --id 8700 --disposition declined --note "adjudicated: not a defect"
settle_elapsed_seconds=$((SECONDS - settle_start_seconds))
rm -f "${fixtures}/slow-endpoint"
[ "$settle_rc" -eq 0 ] ||
    fail "settle must read on a flat budget long after the window closed (rc=$settle_rc, ${settle_elapsed_seconds}s): $settle_out"
[ "$settle_elapsed_seconds" -ge 5 ] ||
    fail "the slow endpoint must actually have been waited out, not clamped (${settle_elapsed_seconds}s)"
trigger_id=123
request_time='2026-07-31T08:00:00Z'

echo "==> review-r5-codex-verification-1: a reconstruction anchors on the EARLIEST same-head trigger"
# THE REPRODUCED FALSE CLEAN AT THE CAP. `attach` already fetches and
# trust-authenticates the head earlier triggers to build
# `previous_trigger_comment_id` -- which deliberately takes the NEWEST of them
# -- and the boundary used to be filled with the trigger in hand instead. So a
# reconstruction over two same-head triggers anchored on the SECOND, and every
# badge that answered the first fell below the boundary: `rc=0 clean` with no
# `unbound_badged` key at all, over a live undisposed P0.
#
# The anchor is the MINIMUM id among the same-head triggers this attach can
# see, from the candidate set it has already authenticated -- no extra fetch --
# and it can only ever move down.
trigger_id=1100
request_time='2026-07-31T08:20:00Z'
write_defaults
rm -f "$state" "${state%.json}.spend.json"
printf '%s\n' '2026-07-31T07:50:00Z' >"${fixtures}/head-authored-at"
printf '%s\n' '2026-07-31T07:50:00Z' >"${fixtures}/head-committed-at"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --argjson trusted "$trusted_trigger_actor_id" \
    --arg prefix "${head_sha:0:10}" \
    '[[
      {
        id:1000,user:{id:$trusted,login:"trusted-trigger"},
        body:"@codex review",created_at:"2026-07-31T08:00:00Z",
        issue_url:"https://api.github.com/repos/example/repo/issues/493"
      },
      {
        id:1050,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:10:00Z",
        updated_at:"2026-07-31T08:10:00Z",
        issue_url:"https://api.github.com/repos/example/repo/issues/493",
        body:"**P0** posted while the FIRST trigger was still waiting."
      },
      {
        id:1100,user:{id:$trusted,login:"trusted-trigger"},
        body:"@codex review",created_at:"2026-07-31T08:20:00Z",
        issue_url:"https://api.github.com/repos/example/repo/issues/493"
      },
      {
        id:1200,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:25:00Z",
        body:("Codex Review: Didn\u0027t find any major issues. Nice work!\n\n**Reviewed commit:** `" + $prefix + "`")
      }
    ]]' >"${fixtures}/comments.pages.json"
jq -c '.[0][1]' "${fixtures}/comments.pages.json" >"${fixtures}/comment-1050.json"
"$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 >/dev/null
jq '.reserved_at = "2026-07-31T08:19:00Z"' "$state" >"${state}.next"
mv "${state}.next" "$state"
"$helper" attach --state "$state" --trigger-id 1100 >/dev/null
# The NEWEST prior trigger is what `previous_trigger_comment_id` means; the
# boundary takes the EARLIEST. Both are asserted so neither can drift into the
# other.
[ "$(jq -r '.previous_trigger_comment_id' "$state")" = "1000" ] ||
    fail "the prior-trigger record must keep its own meaning: $(jq -c . "$state")"
[ "$(jq -r '.first_trigger_comment_id' "$state")" = "1000" ] ||
    fail "the boundary must be the EARLIEST same-head trigger, not the attached one: $(jq -c . "$state")"
run_check '2026-07-31T08:40:00Z'
assert_status 10 findings
assert_accepted comment 1050
printf '%s' "$check_out" | jq -e '[.unbound_badged[]] == [1050]' >/dev/null ||
    fail "a badge answering the FIRST trigger must block: $check_out"
# Answerable, as every block from this scan must be.
run_settle --surface comment --id 1050 --disposition declined --note "adjudicated: answered on the re-review"
[ "$settle_rc" -eq 0 ] || fail "the badge must be settleable: $settle_out"
run_check '2026-07-31T08:40:00Z'
assert_status 0 clean
assert_accepted comment 1200
trigger_id=123
request_time='2026-07-31T08:00:00Z'

echo "==> review-r5-codex-verification-2: a pre-field state keeps its anchor across the re-trigger"
# `check` degrades a state written before `first_trigger_comment_id` existed by
# falling back to `trigger_comment_id`; `reserve` carry did not, so the anchor
# was lost at the re-reservation and `attach` filled the null with the SECOND
# trigger. A badge answering the first then fell below the boundary. Same
# fallback in both places now.
trigger_id=2000
request_time='2026-07-31T08:00:00Z'
new_cycle
# Simulate the upgrade window: strip the field a pre-field attach never wrote.
jq 'del(.first_trigger_comment_id)' "$state" >"${state}.next"
mv "${state}.next" "$state"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --argjson trusted "$trusted_trigger_actor_id" \
    --arg prefix "${head_sha:0:10}" \
    '[[
      {
        id:2050,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:10:00Z",
        updated_at:"2026-07-31T08:10:00Z",
        issue_url:"https://api.github.com/repos/example/repo/issues/493",
        body:"**P0** answered the first trigger, which the old state recorded."
      },
      {
        id:2100,user:{id:$trusted,login:"trusted-trigger"},
        body:"@codex review",created_at:"2026-07-31T08:20:00Z",
        issue_url:"https://api.github.com/repos/example/repo/issues/493"
      }
    ]]' >"${fixtures}/comments.pages.json"
jq -cn \
    --argjson id 2100 \
    --argjson author "$trusted_trigger_actor_id" \
    '{
      id:$id,user:{id:$author,login:"trusted-trigger"},
      body:"@codex review",created_at:"2026-07-31T08:20:00Z",
      issue_url:"https://api.github.com/repos/example/repo/issues/493"
    }' >"${fixtures}/trigger.json"
"$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 2 >/dev/null
[ "$(jq -r '.first_trigger_comment_id' "$state")" = "2000" ] ||
    fail "reserve must carry a pre-field anchor forward from trigger_comment_id: $(jq -c . "$state")"
"$helper" attach --state "$state" --trigger-id 2100 >/dev/null
[ "$(jq -r '.first_trigger_comment_id' "$state")" = "2000" ] ||
    fail "the carried anchor must survive the second attach: $(jq -c . "$state")"
run_check '2026-07-31T08:40:00Z'
assert_status 10 findings
assert_accepted comment 2050
trigger_id=123
request_time='2026-07-31T08:00:00Z'

echo "==> review-r5-codex-verification-1: the anchor can only ever move DOWN"
# The boundary is monotone decreasing: an attach that authenticates a same-head
# trigger EARLIER than the recorded anchor lowers it, so no later attach can
# hide a badge an earlier trigger had already drawn. Without that, an anchor
# recorded too high stays too high for the life of the head.
trigger_id=3100
request_time='2026-07-31T08:20:00Z'
write_defaults
rm -f "$state" "${state%.json}.spend.json"
printf '%s\n' '2026-07-31T07:50:00Z' >"${fixtures}/head-authored-at"
printf '%s\n' '2026-07-31T07:50:00Z' >"${fixtures}/head-committed-at"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --argjson trusted "$trusted_trigger_actor_id" \
    '[[
      {
        id:3000,user:{id:$trusted,login:"trusted-trigger"},
        body:"@codex review",created_at:"2026-07-31T08:00:00Z",
        issue_url:"https://api.github.com/repos/example/repo/issues/493"
      },
      {
        id:3050,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:10:00Z",
        updated_at:"2026-07-31T08:10:00Z",
        issue_url:"https://api.github.com/repos/example/repo/issues/493",
        body:"**P0** drawn by the trigger the anchor had skipped."
      },
      {
        id:3100,user:{id:$trusted,login:"trusted-trigger"},
        body:"@codex review",created_at:"2026-07-31T08:20:00Z",
        issue_url:"https://api.github.com/repos/example/repo/issues/493"
      }
    ]]' >"${fixtures}/comments.pages.json"
"$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 >/dev/null
# An anchor already recorded ABOVE an authenticable earlier trigger.
jq '.reserved_at = "2026-07-31T08:19:00Z" | .first_trigger_comment_id = 3100' \
    "$state" >"${state}.next"
mv "${state}.next" "$state"
"$helper" attach --state "$state" --trigger-id 3100 >/dev/null
[ "$(jq -r '.first_trigger_comment_id' "$state")" = "3000" ] ||
    fail "an authenticated earlier trigger must LOWER the anchor: $(jq -c . "$state")"
run_check '2026-07-31T08:40:00Z'
assert_status 10 findings
assert_accepted comment 3050
trigger_id=123
request_time='2026-07-31T08:00:00Z'

echo "==> review-r5-codex-verification-4: no trigger comment id is INDETERMINATE, not boundary zero"
# `attach --requested-at` records when a reviewer was requested; there is no
# trigger comment, so neither `trigger_comment_id` nor
# `first_trigger_comment_id` is written. The boundary read then came back empty
# and degraded to 0, which blocks every badge the PR has ever carried -- while
# the comment above it claimed it degraded to the trigger in hand. Both
# available defaults are wrong, so this refuses instead.
#
# Driven from a hand-written state because no registry finder currently pairs
# `requested-reviewer` with the `comment` surface: the guard would otherwise be
# unreachable and therefore unprovable, which is the shape this stage has
# punished four times.
new_cycle
jq --argjson actor "$actor_id" '
      .trigger_comment_id = null |
      .first_trigger_comment_id = null |
      .previous_trigger_comment_id = null |
      .finder = {slug:"requested-reviewer-probe",actor_id:$actor,
                 trigger_mechanism:"requested-reviewer",
                 surfaces:["comment","review","inline"],
                 head_binding:"reviewed-commit-line"}' \
    "$state" >"${state}.next"
mv "${state}.next" "$state"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    '[[
      {
        id:4050,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:20Z",
        issue_url:"https://api.github.com/repos/example/repo/issues/493",
        body:"**P0** a badge with no trigger to be ordered against."
      }
    ]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 2 indeterminate
printf '%s' "$check_out" | jq -e '.detail | test("no trigger comment id")' >/dev/null ||
    fail "the refusal must say the cycle records no trigger comment id: $check_out"

echo "==> 4065974923: a usage-limit reply is terminal even when a thumbs-up says clean"
# The reply carries no `Reviewed commit` line, no verdict sentence and no badge,
# so it is invisible to every classifier -- but the classifiers are not
# invisible to it. Reporting it only from `bounded_wait` meant any branch that
# exits 0 first won, and a positive reaction on the trigger is exactly such a
# branch. The head was certified clean by a thumbs-up while the reviewer had
# already answered that it would not review it.
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg body "$quota_reply_body" \
    '[[
      {
        id:8800,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:20Z",body:$body
      }
    ]]' >"${fixtures}/comments.pages.json"
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    '[[
      {
        id:9800,user:{id:$id,login:$login},
        content:"+1",created_at:"2026-07-31T08:00:30Z"
      }
    ]]' >"${fixtures}/reactions.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 15 quota-exhausted
printf '%s' "$check_out" | jq -e '.detail | test("usage limit is exhausted")' >/dev/null ||
    fail "the terminal answer must name the exhausted limit: $check_out"
# The answer is recorded on the state whichever site reported it, so the one
# bounded re-trigger is refused rather than spent.
[ "$(jq -r '.quota_comment_id' "$state")" = "8800" ] ||
    fail "the usage-limit answer must be recorded on the state: $(jq -c . "$state")"

echo "==> 4065974923: a usage-limit reply is terminal even against a clean verdict comment"
# The same, against the other branch that exits 0 first.
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "${head_sha:0:10}" \
    --arg body "$quota_reply_body" \
    '[[
      {
        id:8801,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:20Z",body:$body
      },
      {
        id:8802,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:40Z",
        body:("Codex Review: Didn\u0027t find any major issues. Nice work!\n\n**Reviewed commit:** `" + $prefix + "`")
      }
    ]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 15 quota-exhausted

echo "==> review-r1-codex-verification-5a: self_work_marker is load-bearing"
# A Summary-headed, wholly structural, MARKER-LESS body must stay `findings`.
# Without the conjunct it becomes informational and vanishes from every scan.
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "${head_sha:0:10}" \
    '[[
      {
        id:7801,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:02Z",
        body:("Codex Review: Didn\u0027t find any major issues. Nice work!\n\n**Reviewed commit:** `" + $prefix + "`")
      },
      {
        id:7802,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:30Z",
        body:("### Summary\n\n* Looked over the change.\n\n**Reviewed commit:** `" + $prefix + "`")
      }
    ]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings

echo "==> review-r1-codex-verification-5b: the quota reply must come from the PINNED actor"
# Exit 15 is terminal for the HEAD, so an unpinned commenter must not be able
# to strand a commit with the usage-limit phrase.
new_cycle
jq -cn \
    --arg body "$quota_reply_body" \
    '[[
      {
        id:7803,user:{id:4242,login:"pr-author"},
        created_at:"2026-07-31T08:00:03Z",body:$body
      }
    ]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 11 pending
[ "$check_rc" -ne 15 ] ||
    fail "an unpinned actor must not be able to declare the quota exhausted: $check_out"

echo "==> review-r1-codex-verification-5c: the pending-reaction scan needs BOTH the actor and the content"
# Either conjunct alone kept the suite green, and this line governs #655's
# 30-minute window extension.
new_cycle
jq -cn \
    --arg login "$actor_login" \
    '[[
      {
        id:9701,user:{id:4242,login:"pr-author"},
        content:"eyes",created_at:"2026-07-31T08:00:01Z"
      }
    ]]' >"${fixtures}/reactions.pages.json"
run_check '2026-07-31T08:16:00Z'
assert_status 12 retry
[ "$check_rc" -ne 11 ] ||
    fail "a 👀 from an unpinned actor must not extend the window: $check_out"

new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    '[[
      {
        id:9702,user:{id:$id,login:$login},
        content:"confused",created_at:"2026-07-31T08:00:01Z"
      }
    ]]' >"${fixtures}/reactions.pages.json"
run_check '2026-07-31T08:16:00Z'
assert_status 12 retry
[ "$check_rc" -ne 11 ] ||
    fail "a non-pending reaction must not extend the window: $check_out"

echo "==> review-r1-codex-verification-5d: an informational body is excluded from the malformed-id scan"
# The same filter is pinned at two other sites and was unpinned here.
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg prefix "${head_sha:0:10}" \
    '[[
      {
        id:7804,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:02Z",
        body:("Codex Review: Didn\u0027t find any major issues. Nice work!\n\n**Reviewed commit:** `" + $prefix + "`")
      },
      {
        id:0,user:{id:$id,login:$login},
        created_at:"2026-07-31T08:00:30Z",
        body:("### Summary\n\n* Committed the change on `codex/x` as `abc1234`.\n\n**Reviewed commit:** `" + $prefix + "`")
      }
    ]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean
assert_accepted comment 7804

echo "==> review-r1-codex-verification-5e: a malformed creation time on the quota reply is indeterminate"
new_cycle
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg body "$quota_reply_body" \
    '[[
      {
        id:7805,user:{id:$id,login:$login},
        created_at:"not-a-timestamp",body:$body
      }
    ]]' >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 2 indeterminate

echo "==> review-r1-codex-verification-6: every transient-read call site returns 16, not a window-elapsed retry"
# Five of seven sites were reached by no case: the actor auth fetch, the
# trigger re-fetch, the SECOND head re-fetch, the PR-object author fetch and
# the reviewed-commit resolve. Each must be exit 16 even past the window.
new_cycle
printf '%s\n' 'users/' >"${fixtures}/fail-endpoint"
run_check '2026-07-31T08:16:00Z'
assert_status 16 transient-read
grep -Fq 'authenticate the configured finder actor' <<<"$check_out" ||
    fail "site :1879 (actor auth) must name itself: $check_out"

new_cycle
printf '%s\n' 'issues/comments/' >"${fixtures}/fail-endpoint"
run_check '2026-07-31T08:16:00Z'
assert_status 16 transient-read
grep -Fq 're-fetch the exact trigger comment' <<<"$check_out" ||
    fail "site :1896 (trigger re-fetch) must name itself: $check_out"

new_cycle
printf '%s\n' '1' >"${fixtures}/fail-pr-after-493"
run_check '2026-07-31T08:16:00Z'
assert_status 16 transient-read
grep -Fq 're-fetch the PR head before verdict' <<<"$check_out" ||
    fail "site :1946 (second head fetch) must name itself: $check_out"

new_cycle
codex_findings_review
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    --arg head "$head_sha" '
    [[
      {
        id:7810,user:{id:$id,login:$login},path:"a.sh",
        pull_request_review_id:120,
        original_commit_id:$head,created_at:"2026-07-31T08:00:05Z",
        body:"**P1** an inline finding"
      }
    ]]' >"${fixtures}/inline.pages.json"
printf '%s\n' 'repos/example/repo/pulls/493' >"${fixtures}/fail-endpoint-exact"
run_check '2026-07-31T08:16:00Z'
assert_status 16 transient-read
grep -Fq 'pull request author identity' <<<"$check_out" ||
    fail "site :2243 (PR object) must name itself: $check_out"

new_cycle
write_badged_comment 77
printf '%s\n' '/commits/' >"${fixtures}/fail-endpoint"
run_check '2026-07-31T08:16:00Z'
assert_status 16 transient-read
grep -Fq 'resolve a reviewed commit prefix' <<<"$check_out" ||
    fail "site :3189 (commit resolve) must name itself: $check_out"
# ── reserve waits out a lagging PR head (harmon-devkit#1189) ─────────────────
#
# GitHub reports the previous head for a few seconds after a push. A reserve
# taken inside that window must wait for the push to show up rather than refuse
# a benign race, and must still tell "GitHub is behind" (exit 18, retry
# reserve once) apart from "the PR moved past this head" (exit 2: post no
# trigger and never retry this head).
lag_prev_head="$(git rev-parse HEAD~1)"
lag_pair="$(printf '%s' "${lag_prev_head}...${head_sha}" | tr './' '__')"

run_reserve() {
    set +e
    reserve_out="$("$helper" reserve \
        --state "$state" --repo example/repo --pr 493 \
        --head "$head_sha" --attempt 1 2>&1)"
    reserve_rc=$?
    set -e
}

echo "==> reserve waits for a lagging PR head to catch up"
write_defaults
rm -f "$state" "${state%.json}.spend.json" "${fixtures}"/compare*.json
printf '%s\n' "$lag_prev_head" >"${fixtures}/head-stale"
printf '%s\n' 2 >"${fixtures}/head-stale-calls"
CODEX_RESERVE_HEAD_WAIT_SEC=30 run_reserve
[ "$reserve_rc" -eq 0 ] ||
    fail "a head GitHub reports within the bound must reserve: rc=$reserve_rc $reserve_out"
[ "$(jq -r '.head' "$state")" = "$head_sha" ] ||
    fail "the reservation must name the requested head"
[ "$(grep -c '^pr view 493' "$log")" -ge 3 ] ||
    fail "reserve must have polled past the two stale reads: $(cat "$log")"

echo "==> a head still lagging after the bound is exit 18, not a head change"
write_defaults
rm -f "$state" "${state%.json}.spend.json" "${fixtures}"/compare*.json
printf '%s\n' "$lag_prev_head" >"${fixtures}/head-stale"
printf '%s\n' 1000000 >"${fixtures}/head-stale-calls"
printf '%s\n' '{"status":"ahead","files":[]}' >"${fixtures}/compare-${lag_pair}.json"
run_reserve
[ "$reserve_rc" -eq 18 ] ||
    fail "GitHub still reporting a predecessor must exit 18: rc=$reserve_rc $reserve_out"
grep -Fq 'PR head lagging' <<<"$reserve_out" ||
    fail "the lagging refusal must say so: $reserve_out"
[ ! -f "$state" ] || fail "a lagging refusal must reserve nothing"
[ ! -d "${state}.lock" ] || fail "a lagging refusal must release the state lock"

# The poll interval is uncapped, so the wait bound is what bounds the lock
# hold: a poll longer than the wait must sleep only the remaining wait. The
# watchdog turns a regression (sleeping the full poll) into a failure here
# rather than a hung suite.
echo "==> a poll interval longer than the wait still returns within the wait"
write_defaults
rm -f "$state" "${state%.json}.spend.json" "${fixtures}"/compare*.json
printf '%s\n' "$lag_prev_head" >"${fixtures}/head-stale"
printf '%s\n' 1000000 >"${fixtures}/head-stale-calls"
printf '%s\n' '{"status":"ahead","files":[]}' >"${fixtures}/compare-${lag_pair}.json"
poll_started=$(date -u '+%s')
set +e
reserve_out="$(CODEX_RESERVE_HEAD_WAIT_SEC=2 CODEX_RESERVE_HEAD_POLL_SEC=999 \
    "$watchdog_bin" -k 5 30 "$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 2>&1)"
reserve_rc=$?
set -e
poll_elapsed=$(($(date -u '+%s') - poll_started))
if [ "$reserve_rc" -eq 124 ] || [ "$reserve_rc" -eq 137 ]; then
    rm -rf "${state}.lock"
    fail "a poll longer than the wait must not sleep past the wait bound (watchdog killed reserve after ${poll_elapsed}s)"
fi
[ "$reserve_rc" -eq 18 ] ||
    fail "a lag outlasting a short wait with a long poll must exit 18: rc=$reserve_rc $reserve_out"
[ "$poll_elapsed" -le 10 ] ||
    fail "reserve must return within about the wait bound, took ${poll_elapsed}s"
[ ! -f "$state" ] || fail "a lagging refusal must reserve nothing"
[ ! -d "${state}.lock" ] || fail "a lagging refusal must release the state lock"

echo "==> a newer push after the bound is exit 2, head changed"
write_defaults
rm -f "$state" "${state%.json}.spend.json" "${fixtures}"/compare*.json
printf '%s\n' "$lag_prev_head" >"${fixtures}/head-stale"
printf '%s\n' 1000000 >"${fixtures}/head-stale-calls"
# GitHub's head is AHEAD of the requested one: the requested head is behind.
printf '%s\n' '{"status":"behind","files":[]}' >"${fixtures}/compare-${lag_pair}.json"
run_reserve
[ "$reserve_rc" -eq 2 ] ||
    fail "a head that is not a predecessor must exit 2: rc=$reserve_rc $reserve_out"
grep -Fq 'PR head changed before reservation' <<<"$reserve_out" ||
    fail "the newer-push refusal must name a head change: $reserve_out"
grep -Fq 'head rewritten or superseded' <<<"$reserve_out" ||
    fail "the newer-push refusal must cover a rewrite and a newer push: $reserve_out"
[ ! -f "$state" ] || fail "a head-change refusal must reserve nothing"

echo "==> unreadable ancestry after the bound is a head change, never a retry"
write_defaults
rm -f "$state" "${state%.json}.spend.json" "${fixtures}"/compare*.json
printf '%s\n' "$lag_prev_head" >"${fixtures}/head-stale"
printf '%s\n' 1000000 >"${fixtures}/head-stale-calls"
run_reserve
[ "$reserve_rc" -eq 2 ] ||
    fail "unreadable ancestry must fail closed to exit 2: rc=$reserve_rc $reserve_out"
grep -Fq 'ancestry to' <<<"$reserve_out" ||
    fail "an unreadable-ancestry refusal must say the lag is unproven, not that the head was superseded: $reserve_out"

echo "==> attach keeps its own strict head check"
write_defaults
rm -f "$state" "${state%.json}.spend.json" "${fixtures}"/compare*.json
run_reserve
[ "$reserve_rc" -eq 0 ] || fail "fixture: reserve must succeed: $reserve_out"
printf '%040d\n' 0 >"${fixtures}/head"
set +e
attach_out="$(CODEX_RESERVE_HEAD_WAIT_SEC=30 "$helper" attach \
    --state "$state" --trigger-id "$trigger_id" 2>&1)"
attach_rc=$?
set -e
[ "$attach_rc" -eq 2 ] ||
    fail "attach must refuse a moved head: rc=$attach_rc $attach_out"
grep -Fq 'PR head changed before trigger attachment' <<<"$attach_out" ||
    fail "attach must name the head change: $attach_out"

echo "==> a malformed wait bound is a usage error"
write_defaults
rm -f "$state"
set +e
bad_wait_out="$(CODEX_RESERVE_HEAD_WAIT_SEC=soon "$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 2>&1)"
bad_wait_rc=$?
set -e
[ "$bad_wait_rc" -eq 2 ] ||
    fail "a malformed wait bound must exit 2: rc=$bad_wait_rc $bad_wait_out"

echo "==> a wait bound above the cap is a usage error, and takes no lock"
write_defaults
rm -f "$state"
set +e
long_wait_out="$(CODEX_RESERVE_HEAD_WAIT_SEC=121 "$helper" reserve \
    --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 2>&1)"
long_wait_rc=$?
set -e
[ "$long_wait_rc" -eq 2 ] ||
    fail "a wait bound above 120s must exit 2: rc=$long_wait_rc $long_wait_out"
grep -Fq 'at most 120' <<<"$long_wait_out" ||
    fail "the over-cap refusal must name the cap: $long_wait_out"
[ ! -f "$state" ] || fail "an over-cap wait bound must reserve nothing"
[ ! -d "${state}.lock" ] || fail "an over-cap wait bound must take no lock"

# Codex thread 4117865230: the wait holds the state lock, so a slow GitHub
# read must not overrun it by run_gh's flat 60s budget. Each read inside the
# wait, and the ancestry read after it, is capped at the wait left (floor 5s).
# The slow fixtures sleep 60s here, so without the clamp the 30s watchdog
# fires; with it reserve fails closed within the wait plus one short read.
run_slow_reserve() {
    slow_started=$(date -u '+%s')
    set +e
    reserve_out="$(CODEX_RESERVE_HEAD_WAIT_SEC=2 CODEX_RESERVE_HEAD_POLL_SEC=0 \
        "$watchdog_bin" -k 5 30 "$helper" reserve \
        --state "$state" --repo example/repo --pr 493 \
        --head "$head_sha" --attempt 1 2>&1)"
    reserve_rc=$?
    set -e
    slow_elapsed=$(($(date -u '+%s') - slow_started))
    if [ "$reserve_rc" -eq 124 ] || [ "$reserve_rc" -eq 137 ]; then
        rm -rf "${state}.lock"
        fail "$1: a slow read must be bounded by the wait (watchdog killed reserve after ${slow_elapsed}s)"
    fi
    [ "$slow_elapsed" -le 12 ] ||
        fail "$1: reserve must return within the wait plus one short read, took ${slow_elapsed}s"
    [ "$reserve_rc" -eq 2 ] ||
        fail "$1: a read killed at the wait bound must fail closed: rc=$reserve_rc $reserve_out"
    [ ! -f "$state" ] || fail "$1: a bounded-out read must reserve nothing"
    [ ! -d "${state}.lock" ] || fail "$1: a bounded-out read must release the state lock"
}

echo "==> a head read slower than the wait is cut at the wait bound"
write_defaults
rm -f "$state" "${state%.json}.spend.json" "${fixtures}"/compare*.json
printf '%s\n' "$lag_prev_head" >"${fixtures}/head-stale"
printf '%s\n' 1000000 >"${fixtures}/head-stale-calls"
: >"${fixtures}/slow-pr"
printf '%s\n' 60 >"${fixtures}/slow-sec"
run_slow_reserve "slow head read"
grep -Fq 'cannot confirm the open PR head' <<<"$reserve_out" ||
    fail "a timed-out head read must say the head is unconfirmed: $reserve_out"

echo "==> an ancestry read slower than the wait is cut, and is not a retry"
write_defaults
rm -f "$state" "${state%.json}.spend.json" "${fixtures}"/compare*.json
printf '%s\n' "$lag_prev_head" >"${fixtures}/head-stale"
printf '%s\n' 1000000 >"${fixtures}/head-stale-calls"
printf '%s\n' '{"status":"ahead","files":[]}' >"${fixtures}/compare-${lag_pair}.json"
printf '%s\n' '/compare/' >"${fixtures}/slow-endpoint"
printf '%s\n' 60 >"${fixtures}/slow-sec"
run_slow_reserve "slow ancestry read"
grep -Fq 'ancestry to' <<<"$reserve_out" ||
    fail "a timed-out ancestry read must be the unproven-lag refusal: $reserve_out"

# Codex thread 4117865234: a value past bash's integer range must be refused
# by its digit count before any numeric test, before the lock is taken. The
# head matches here, so a regression that let the value through reserves
# (rc 0 with state) instead of exiting 2.
for huge_var in CODEX_RESERVE_HEAD_WAIT_SEC CODEX_RESERVE_HEAD_POLL_SEC; do
    echo "==> an out-of-range $huge_var is a usage error, and takes no lock"
    write_defaults
    rm -f "$state" "${state%.json}.spend.json" "${fixtures}"/compare*.json
    set +e
    huge_out="$(env "$huge_var=999999999999999999999999999999" \
        "$watchdog_bin" -k 5 30 "$helper" reserve \
        --state "$state" --repo example/repo --pr 493 \
        --head "$head_sha" --attempt 1 2>&1)"
    huge_rc=$?
    set -e
    [ "$huge_rc" -eq 2 ] ||
        fail "$huge_var out of range must exit 2: rc=$huge_rc $huge_out"
    grep -Fq "$huge_var must be a non-negative integer of at most three digits" <<<"$huge_out" ||
        fail "$huge_var out of range must name the digit bound: $huge_out"
    ! grep -Fq 'integer expression expected' <<<"$huge_out" ||
        fail "$huge_var must be refused before any numeric test: $huge_out"
    [ ! -f "$state" ] || fail "$huge_var out of range must reserve nothing"
    [ ! -d "${state}.lock" ] || fail "$huge_var out of range must take no lock"
done

# harmon-devkit#1376: [stage.integration].review_trigger. `trigger-timing` is
# the one place the ordering each value implies is decided, for the PR's first
# head (no remediation push yet) and for a head a remediation push produced.
echo "==> trigger-timing orders each review_trigger value on the first head and after a remediation push"
for timing_case in \
    "after-ci 0 after-ci" "after-ci 1 after-ci" "after-ci 3 after-ci" \
    "with-push 0 with-push" "with-push 1 with-push" "with-push 3 with-push" \
    "after-ci-first 0 after-ci" "after-ci-first 1 with-push" "after-ci-first 3 with-push"; do
    set -- $timing_case
    timing_out="$("$helper" trigger-timing --review-trigger "$1" --remediation "$2")" ||
        fail "trigger-timing $1 after $2 remediation push(es) must succeed"
    [ "$(jq -r '.order' <<<"$timing_out")" = "$3" ] ||
        fail "trigger-timing $1 after $2 remediation push(es) must order $3: $timing_out"
done
for bad_timing in "parallel 0" "with-push -1" "with-push x"; do
    set -- $bad_timing
    if "$helper" trigger-timing --review-trigger "$1" --remediation "$2" >/dev/null 2>&1; then
        fail "trigger-timing must refuse --review-trigger $1 --remediation $2"
    fi
done
if "$helper" reserve --state "$state" --repo example/repo --pr 493 --head "$head_sha" \
    --attempt 1 --review-trigger parallel >/dev/null 2>&1; then
    fail "reserve must refuse an unknown --review-trigger"
fi

# review-r4-codex-verification-1: the integrator's own §3 snippet must stop —
# never fall through to a trigger — whenever the order cannot be known. It is
# extracted from the agent file and run as written, so the test fails if the
# documented recipe regresses to piping the helper into jq.
echo "==> the integrator's trigger-timing snippet stops on any unknown order"
integrator_md="$repo_root/ai/agents/integrator.md"
echo "==> every shipped reservation recipe forwards the run record, including retries"
node --input-type=module - "$integrator_md" "$repo_root/ai/skills/universal/integrate/SKILL.md" <<'NODE'
import assert from 'node:assert/strict';
import fs from 'node:fs';
const text = fs.readFileSync(process.argv[2], 'utf8');
const briefInputs = text.split('## 1. Read the brief before touching anything')[1]?.split('\n## 2.')[0];
assert.match(briefInputs ?? '', /\*\*run record directory\*\*[\s\S]*?--record/,
  'integrator required inputs must name the run record directory used by readiness');
const skill = fs.readFileSync(process.argv[3], 'utf8');
const dispatchInputs = skill.split('Hand the brief — every item')[1]?.split('\n  - `producer`')[0];
assert.match(dispatchInputs ?? '', /\*\*run record directory\*\*[\s\S]*?--record/,
  'dispatch checklist must hand over the run record directory itself');
const recipes = [...text.matchAll(/reserve_args=\(([\s\S]*?)\)/g)];
assert.ok(recipes.length >= 2, 'extract both codex-cloud and per-finder reservation recipes');
for (const [index, recipe] of recipes.entries()) {
  assert.match(recipe[1], /(?:^|\s)--record\s+"<record dir>"(?:\s|$)/,
    `reservation recipe ${index + 1} must forward the dispatch run record directory`);
  assert.match(recipe[1], /(?:^|\s)--timeout-min\s+15(?:\s|$)/,
    `reservation recipe ${index + 1} must supply the explicit owner window accepted by capture`);
}
NODE
timing_snippet="$(awk '
    /^```sh$/ { block = ""; inside = 1; next }
    /^```$/ && inside { if (block ~ /trigger-timing/) { printf "%s", block; exit } inside = 0; next }
    inside { block = block $0 "\n" }
' "$integrator_md")"
grep -Fq 'trigger-timing' <<<"$timing_snippet" ||
    fail "could not extract the trigger-timing snippet from $integrator_md"
! grep -Fq '| jq' <<<"$timing_snippet" ||
    fail "the snippet must not pipe the helper into jq: $timing_snippet"
# $1 the helper to run, $2 the review_trigger value, $3 remediation pushes.
# Prints what the snippet left behind, then TRIGGERED if it fell through.
run_timing_snippet() {
    snippet_run="${timing_snippet//<review_trigger>/$2}"
    snippet_run="${snippet_run//<remediation pushes so far>/$3}"
    helper="$1" bash -c "set -u
$snippet_run
echo \"ORDER=\$order\"
echo TRIGGERED" 2>&1
}
set +e
snippet_out="$(run_timing_snippet "$helper" with-push 0)"
snippet_rc=$?
set -e
[ "$snippet_rc" -eq 0 ] && grep -Fq 'ORDER=with-push' <<<"$snippet_out" &&
    grep -Fq TRIGGERED <<<"$snippet_out" ||
    fail "a valid trigger must reach the trigger with its order: rc=$snippet_rc $snippet_out"
snippet_out="$(run_timing_snippet "$helper" after-ci-first 0)" ||
    fail "after-ci-first on the first head must resolve: $snippet_out"
grep -Fq 'ORDER=after-ci' <<<"$snippet_out" ||
    fail "after-ci-first on the first head must order after-ci: $snippet_out"
# A malformed value makes the real helper fail; a stub stands in for a helper
# that answers garbage or an order outside the two it can print.
bad_timing_helper="${test_tmp}/bad-timing-helper"
for bad_case in "real|parallel" "real|with-push x" "garbage|with-push" "empty|with-push" \
    "unknown|with-push"; do
    bad_kind="${bad_case%%|*}"
    bad_value="${bad_case#*|}"
    case "$bad_kind" in
    real) bad_helper="$helper" ;;
    garbage) printf '#!/usr/bin/env bash\necho not-json\n' >"$bad_timing_helper" ;;
    empty) printf '#!/usr/bin/env bash\necho "{}"\n' >"$bad_timing_helper" ;;
    unknown) printf '#!/usr/bin/env bash\necho "{\\"order\\":\\"sometimes\\"}"\n' >"$bad_timing_helper" ;;
    esac
    [ "$bad_kind" = real ] || {
        chmod +x "$bad_timing_helper"
        bad_helper="$bad_timing_helper"
    }
    set +e
    snippet_out="$(run_timing_snippet "$bad_helper" "$bad_value" 0)"
    snippet_rc=$?
    set -e
    [ "$snippet_rc" -ne 0 ] ||
        fail "the snippet must stop on $bad_kind/$bad_value, got rc 0: $snippet_out"
    ! grep -Fq TRIGGERED <<<"$snippet_out" ||
        fail "the snippet must never reach the trigger on $bad_kind/$bad_value: $snippet_out"
done

integrate_md="$repo_root/ai/skills/universal/integrate/SKILL.md"

# Run the snapshot command with both versions of the Codex effort option.
echo "==> /integrate sets the requested Codex effort and captures stderr"
python3 - "$integrate_md" "$test_tmp" <<'PYEFFORT'
import os, re, subprocess, sys
from pathlib import Path

skill, tmp = map(Path, sys.argv[1:])
block, = (b for b in re.findall(r"^ *```sh\n(.*?)^ *```$", skill.read_text(), re.M | re.S)
          if "codex -a never exec -s read-only" in b)
raw = block
after = " ".join(skill.read_text().split(raw, 1)[1].split("Stamp `producer`", 1)[0].split())
for phrase in ("first `user` line", "exactly one level", "differs from the requested level", "discard the result", "record no receipt", "report the blocker",
               "the path of `<stderr-file>` and its error lines"):
    assert phrase in after, phrase
work = tmp / "snapshot"
work.mkdir()
(work / "brief").touch()
for key, value in {"checkout": "my checkout", "operator-chosen-model": "model",
                   "effort": "low", "result-file": "result", "snapshot-brief-file": "brief",
                   "stderr-file": "banner"}.items():
    block = block.replace(f"<{key}>", value)
stub = work / "codex"
stub.write_text("""#!/bin/sh
printf '%s\\n' "$@" >> args
if [ "$*" = 'exec --help' ]; then echo "$HELP"; exit 0; fi
echo 'reasoning effort: low' >&2
""")
stub.chmod(0o700)
for help_text, effort in [("--effort <LEVEL>", ["--effort", "low"]),
                          ("--model <MODEL>", ["-c", 'model_reasoning_effort="low"'])]:
    (work / "args").write_text("")
    (work / "banner").write_text("")
    subprocess.run(["sh", "-eu", "-c", block], cwd=work, check=True,
                   env={"PATH": f"{work}:{os.defpath}", "HELP": help_text})
    assert (work / "args").read_text().splitlines() == [
        "exec", "--help", "-a", "never", "exec", "-s", "read-only", "-C", "my checkout",
        "--model", "model", *effort, "-o", "result", "-"], help_text
    assert (work / "banner").read_text() == "reasoning effort: low\n", help_text
PYEFFORT

# integration-r1-codex-cloud-1: /integrate decides the timing BEFORE its checks
# watch, or every value inherits the watch's wait and behaves like after-ci.
# The skill's own §2 snippet is run as written for each value, and its place
# in the procedure is pinned ahead of the watch and the dispatch.
echo "==> /integrate resolves the review order before its checks watch, for each value"
skill_timing_snippet="$(awk '
    /^ *```sh$/ { block = ""; inside = 1; next }
    /^ *```$/ && inside { if (block ~ /trigger-timing/) { printf "%s", block; exit } inside = 0; next }
    inside { block = block $0 "\n" }
' "$integrate_md")"
grep -Fq 'trigger-timing' <<<"$skill_timing_snippet" ||
    fail "could not extract the trigger-timing snippet from $integrate_md"
! grep -Fq '| jq' <<<"$skill_timing_snippet" ||
    fail "the skill's snippet must not pipe the helper into jq: $skill_timing_snippet"
for skill_case in "after-ci 0 after-ci" "after-ci 1 after-ci" "with-push 0 with-push" \
    "with-push 1 with-push" "after-ci-first 0 after-ci" "after-ci-first 1 with-push"; do
    set -- $skill_case
    skill_run="${skill_timing_snippet//<review_trigger>/$1}"
    skill_run="${skill_run//<remediation pushes so far>/$2}"
    skill_out="$(skill_dir="$repo_root/ai/skills/universal/integrate" bash -c "set -u
$skill_run
echo \"ORDER=\$order\"" 2>&1)" ||
        fail "the skill's timing snippet must resolve $1 after $2 remediation push(es): $skill_out"
    grep -Fq "ORDER=$3" <<<"$skill_out" ||
        fail "$1 after $2 remediation push(es) must order $3 in /integrate: $skill_out"
done
skill_run="${skill_timing_snippet//<review_trigger>/parallel}"
skill_run="${skill_run//<remediation pushes so far>/0}"
set +e
skill_out="$(skill_dir="$repo_root/ai/skills/universal/integrate" bash -c "$skill_run
echo DISPATCHED" 2>&1)"
skill_rc=$?
set -e
[ "$skill_rc" -ne 0 ] && ! grep -Fq DISPATCHED <<<"$skill_out" ||
    fail "the skill's timing snippet must stop on an unknown review_trigger: rc=$skill_rc $skill_out"
# Position: §1 hands off to the timing decision, which is §2's first bullet,
# ahead of the checks watch and of the integrator dispatch that reads it.
watch_line="$(grep -n '^## 2\. Watch$' "$integrate_md" | cut -d: -f1)"
adjudicate_line="$(grep -n '^## 3\. ' "$integrate_md" | cut -d: -f1)"
timing_line="$(grep -n "^- \*\*Decide when this head's review is requested BEFORE the checks watch\*\*" \
    "$integrate_md" | cut -d: -f1)"
checks_line="$(grep -n '^- Checks (under a `with-push` order this runs alongside' "$integrate_md" | cut -d: -f1)"
dispatch_line="$(grep -n '^- \*\*For dispatched integration, retain the integrator agent' "$integrate_md" | cut -d: -f1)"
handoff_line="$(grep -n 'decide the review$' "$integrate_md" | cut -d: -f1)"
[ -n "$watch_line" ] && [ -n "$adjudicate_line" ] && [ -n "$timing_line" ] &&
    [ -n "$checks_line" ] && [ -n "$dispatch_line" ] && [ -n "$handoff_line" ] ||
    fail "the timing, watch and dispatch anchors must all exist in $integrate_md"
[ "$handoff_line" -lt "$watch_line" ] && [ "$timing_line" -eq "$((watch_line + 2))" ] &&
    [ "$timing_line" -lt "$checks_line" ] && [ "$checks_line" -lt "$dispatch_line" ] &&
    [ "$dispatch_line" -lt "$adjudicate_line" ] ||
    fail "the timing decision must open §2, ahead of the checks watch and the dispatch (lines $handoff_line/$watch_line/$timing_line/$checks_line/$dispatch_line/$adjudicate_line)"
timing_bullet="$(sed -n "${timing_line},$((checks_line - 1))p" "$integrate_md")"
grep -Fq '`order == after-ci` — today'"'"'s sequence, unchanged: run the checks watch' <<<"$timing_bullet" &&
    grep -Fq '`order == with-push` — dispatch the integrator for this head NOW,' <<<"$timing_bullet" &&
    grep -Fq 'alongside the checks watch, never after it' <<<"$timing_bullet" ||
    fail "the timing bullet must place after-ci after the watch and with-push alongside it"

# integration-r1-codex-cloud-2: under with-push every PR-side finder is
# triggered before any of them is polled.
echo "==> the integrator triggers every finder before polling under with-push"
trigger_all_line="$(grep -n 'Under a `with-push` order with more than one PR-side finder, trigger them' \
    "$integrator_md" | cut -d: -f1)"
poll_loop_line="$(grep -nF 'window_end=$((SECONDS + 900))' "$integrator_md" | cut -d: -f1)"
per_finder_line="$(grep -n '^### Per-finder cycles (#804)$' "$integrator_md" | cut -d: -f1)"
[ -n "$trigger_all_line" ] && [ -n "$poll_loop_line" ] && [ -n "$per_finder_line" ] &&
    [ "$trigger_all_line" -lt "$poll_loop_line" ] && [ "$poll_loop_line" -lt "$per_finder_line" ] ||
    fail "the trigger-all-first rule must precede the poll loop (lines $trigger_all_line/$poll_loop_line/$per_finder_line)"
per_finder_text="$(sed -n "${per_finder_line},\$p" "$integrator_md")"
grep -Fq 'these triggers are posted together with' <<<"$per_finder_text" ||
    fail "the per-finder section must point back to the trigger-all-first rule"

# harmon-devkit#1430: a refused reservation ends its own recipe only, so the
# other finder is still triggered. Both reservation blocks are taken from the
# agent file and each runs in its own shell, as the with-push paragraph says.
echo "==> with-push: one finder's refused reservation still leaves the other to trigger"
agent_bash_block() { # $1 a token only one ```bash block holds
    awk -v token="$1" '
        /^ *```bash$/ { block = ""; inside = 1; next }
        /^ *```$/ && inside { if (index(block, token)) { printf "%s", block; found++ } inside = 0; next }
        inside { block = block $0 "\n" }
        END { exit found != 1 }
    ' "$integrator_md"
}
codex_reserve_block="$(agent_bash_block 'release_after_margin() {')" ||
    fail "could not extract the codex-cloud reservation block from $integrator_md"
finder_reserve_block="$(agent_bash_block 'reserve_args=(--state "$state_finder"')" ||
    fail "could not extract the per-finder reservation block from $integrator_md"
finder_check_block="$(agent_bash_block 'check --state "$state_finder"')" ||
    fail "could not extract the per-finder check block from $integrator_md"
recipe_tmp="${test_tmp}/refused-finder"
recipe_assets="${recipe_tmp}/project/skills/integrate/assets"
recipe_log="${recipe_tmp}/reserved.log"
recipe_head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
mkdir -p "$recipe_assets" "${recipe_tmp}/bin"
git init -q "${recipe_tmp}/repo"
cat >"${recipe_assets}/check-codex-cloud-review.sh" <<'STUB'
#!/usr/bin/env bash
command=$1 finder=codex-cloud state=
while [ "$#" -gt 0 ]; do
    [ "$1" != --finder ] || finder="$2"
    [ "$1" != --state ] || state="$2"
    shift
done
if [ "$command" = check ]; then
    jq -e '.phase == "attached"' "$state" >/dev/null || exit 2
    echo "check $state" >>"$RECIPE_LOG"
    printf '%s\n' '{"detail":"a\nb"}'
    exit 10
fi
[ "$command" != release ] || exit 0
echo "reserve $finder" >>"$RECIPE_LOG"
[ "$finder" != "$REFUSE_FINDER" ] || exit 2
STUB
cat >"${recipe_tmp}/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "$RECIPE_PR"
STUB
cat >"${recipe_assets}/gh-write-broker.sh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$RECIPE_LOG"
STUB
chmod +x "${recipe_assets}/check-codex-cloud-review.sh" "${recipe_tmp}/bin/gh" \
    "${recipe_assets}/gh-write-broker.sh"
recipe_open_pr='{"state":"OPEN","isDraft":true,"headRefOid":"'"$recipe_head"'"}'
recipe_pr="$recipe_open_pr"
run_recipe() { # $1 the block, $2 the finder whose reservation is refused
    local run="$1"
    run="${run//<project-dir>\/<skills-dir>/${recipe_tmp}/project/skills}"
    run="${run//<installed integrate skill directory resolved in §2>/${recipe_tmp}/project/skills/integrate}"
    run="${run//<finder slug>/coderabbit-cloud}"
    run="${run//<owner\/repo>/example/repo}"
    run="${run//<n>/7}"
    run="${run//<head>/$recipe_head}"
    (cd "${recipe_tmp}/repo" &&
        PATH="${recipe_tmp}/bin:$PATH" RECIPE_LOG="$recipe_log" REFUSE_FINDER="$2" \
            RECIPE_PR="$recipe_pr" \
            bash -c "$run" 2>&1)
}
for refused in codex-cloud coderabbit-cloud; do
    : >"$recipe_log"
    codex_rc=0
    codex_out="$(run_recipe "$codex_reserve_block" "$refused")" || codex_rc=$?
    finder_rc=0
    finder_out="$(run_recipe "$finder_reserve_block" "$refused")" || finder_rc=$?
    if [ "$refused" = codex-cloud ]; then
        refused_rc=$codex_rc refused_out=$codex_out other_rc=$finder_rc other_out=$finder_out
        other_line="RESERVED coderabbit-cloud $recipe_head"
    else
        refused_rc=$finder_rc refused_out=$finder_out other_rc=$codex_rc other_out=$codex_out
        other_line="RESERVED $recipe_head"
    fi
    [ "$refused_rc" -eq 2 ] && ! grep -Fq RESERVED <<<"$refused_out" ||
        fail "a refused $refused reservation must end its recipe unreserved: rc=$refused_rc $refused_out"
    [ "$other_rc" -eq 0 ] && grep -Fxq "$other_line" <<<"$other_out" ||
        fail "the other finder must still reach its trigger when $refused is refused: rc=$other_rc $other_out"
    [ "$(sort "$recipe_log" | tr '\n' ' ')" = 'reserve coderabbit-cloud reserve codex-cloud ' ] ||
        fail "each recipe must reserve its own finder once: $(cat "$recipe_log")"
done
# Every later per-finder step is a tool call of its own too: nothing is left
# over from the reservation's shell. A second dispatch resumes a cycle this run
# attached on this head, so the check runs with no reservation before it.
finder_state="${recipe_tmp}/repo/.git/integrate-coderabbit-cloud/example/repo/7.json"
mkdir -p "$(dirname "$finder_state")"
printf '{"phase":"attached","head":"%s","run_id":"run-a"}\n' "$recipe_head" >"$finder_state"
: >"$recipe_log"
# xpg_echo stands in for a shell whose echo rewrites backslashes, as zsh's does.
check_block_out="$(run_recipe "shopt -s xpg_echo
$finder_check_block" '')"
[ "$(cat "$recipe_log")" = 'check .git/integrate-coderabbit-cloud/example/repo/7.json' ] ||
    fail "the per-finder check block must run alone against its finder's state: $(cat "$recipe_log")"
# codex-cloud keeps its state elsewhere, so no single path holds for every
# finder: its own block has to find a cycle attached there.
codex_check_block="$(agent_bash_block 'check --state "$state" --actor-id 199175422')" ||
    fail "could not extract the codex-cloud check block from $integrator_md"
codex_state="${recipe_tmp}/repo/.git/integrate-codex/example/repo/7.json"
mkdir -p "$(dirname "$codex_state")"
cp "$finder_state" "$codex_state"
: >"$recipe_log"
run_recipe "$codex_check_block" '' >/dev/null
[ "$(cat "$recipe_log")" = 'check .git/integrate-codex/example/repo/7.json' ] ||
    fail "the codex-cloud check block must find its attached cycle: $(cat "$recipe_log")"
grep -Fxq 'exit=10 {"detail":"a\nb"}' <<<"$check_block_out" ||
    fail "the per-finder check block must print the checker's exit code and answer: $check_block_out"
for kind_command in review-comment:trigger requested-reviewer:request-review; do
    trigger_command="$(sed -n "/^- \*\*\`${kind_command%:*}\` finders\*\*/,/^\$/p" "$integrator_md" |
        grep -o '`[^`]*gh-write-broker.sh [a-z-]* --finder [^`]*`' | tr -d '`')" || trigger_command=
    : >"$recipe_log"
    run_recipe "$trigger_command" '' >/dev/null
    [ "$(cat "$recipe_log")" = "${kind_command#*:} --finder coderabbit-cloud --repo example/repo --pr 7" ] ||
        fail "a ${kind_command%:*} finder must trigger with ${kind_command#*:} in a fresh shell: $(cat "$recipe_log")"
done
# A closed or promoted pull request, or a moved head, says so and reserves no
# line, in either block: the paragraph below stops further finders on it. The
# codex-cloud block releases a moved head's reservation first; an old
# reserved_at keeps that release from waiting.
recipe_state="${recipe_tmp}/repo/.git/integrate-codex/example/repo/7.json"
mkdir -p "$(dirname "$recipe_state")"
printf '{"reserved_at":"2000-01-01T00:00:00Z","head":"%s"}\n' "$recipe_head" >"$recipe_state"
for recipe_pr in "${recipe_open_pr/OPEN/CLOSED}" "${recipe_open_pr/true/false}" \
    "${recipe_open_pr/$recipe_head/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb}"; do
    for changed_block in "$finder_reserve_block" "$codex_reserve_block"; do
        changed_rc=0
        changed_out="$(run_recipe "$changed_block" '')" || changed_rc=$?
        [ "$changed_rc" -ne 0 ] && ! grep -Fq RESERVED <<<"$changed_out" &&
            grep -Fxq 'PR CHANGED: trigger nothing more' <<<"$changed_out" ||
            fail "a changed pull request must stop with its line ($recipe_pr): rc=$changed_rc $changed_out"
    done
    [ "$changed_rc" -eq 2 ] || fail "the codex-cloud mismatch must still exit 2: rc=$changed_rc $changed_out"
done
recipe_pr="$recipe_open_pr"
# What the agent does around those blocks is prose, so it is pinned: the order,
# the resume rule, what follows a refusal, and what stays as it was.
trigger_all_text="$(sed -n "${trigger_all_line},/^\$/p" "$integrator_md" | tr '\n' ' ')"
for required in "run every configured finder's reserve → read → trigger sequence first" \
    'and only then poll each one'"'"'s `check` to its own terminal result.' \
    'The state-file rule below ("Inspect the state file yourself") holds for every finder, on the state file its own block names: a cycle this run attached on this head is resumed, never reserved again.' \
    'as its own tool call: a non-zero exit ends that call only.' \
    'Trigger nothing for that finder, note its slug and exit code for §9' \
    "**run the next finder's block**, then poll every finder with a cycle on this head, triggered now or resumed;" \
    'a required finder with no cycle at all is missing: `status=blocked`, never verdict `clean`' \
    "After \`PR CHANGED\`, or a \`reserve\` exit 2 naming a closed PR or a moved head, run no further finder's block, but still poll those with a cycle." \
    'Exit 19 stops the pass.' \
    'With codex-cloud alone, or under an `after-ci` order, nothing changes'; do
    grep -Fq "$required" <<<"$trigger_all_text" ||
        fail "the with-push paragraph lost: '$required'"
done
! grep -Fq 'integrate-' <<<"$trigger_all_text" ||
    fail "the with-push paragraph must name no state path: codex-cloud's differs from every other finder's"
grep -Fq 'Under `with-push` CI is never a reason to skip: the review is requested with the push.' "$integrator_md" ||
    fail "a with-push review must never wait for CI"

# integration-r1-codex-cloud-3: attempt-1 state written before review_trigger
# existed records none; it ran today's serial order, so it reads as after-ci.
echo "==> an attempt-2 retry against pre-review_trigger state is accepted as after-ci"
write_defaults
rm -f "$state" "${state%.json}.spend.json"
"$helper" reserve --state "$state" --repo example/repo --pr 493 --head "$head_sha" \
    --attempt 1 --timeout-min 15 --run-id run-a >/dev/null
jq 'del(.review_trigger) | .phase = "attached" | .trigger_comment_id = 4242 |
    .requested_at = "2026-07-31T07:00:00Z"' "$state" >"${state}.next"
mv "${state}.next" "$state"
legacy_state="$(cat "$state")"
set +e
legacy_out="$("$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 2 --timeout-min 15 --run-id run-a --review-trigger with-push 2>&1)"
legacy_rc=$?
set -e
[ "$legacy_rc" -ne 0 ] && grep -Fq 'reserved under (after-ci)' <<<"$legacy_out" ||
    fail "a with-push retry against pre-field state must be refused as after-ci: rc=$legacy_rc $legacy_out"
[ "$(cat "$state")" = "$legacy_state" ] || fail "a refused retry must leave the state untouched"
"$helper" reserve --state "$state" --repo example/repo --pr 493 --head "$head_sha" \
    --attempt 2 --timeout-min 15 --run-id run-a --review-trigger after-ci >/dev/null ||
    fail "an after-ci retry against pre-field state must be accepted"
[ "$(jq -r '.attempt' "$state")/$(jq -r '.review_trigger' "$state")" = 2/after-ci ] ||
    fail "the retry must record attempt 2 under after-ci: $(jq -c '{attempt, review_trigger}' "$state")"

# `reserve` never reads CI: every new cycle is charged there under every value,
# and only a later terminal `check` can settle a CI-failed with-push /
# after-ci-first cycle to the exempt ceiling (harmon-devkit#1406, below).
ci_prev=4444444444444444444444444444444444444444
ci_new=5555555555555555555555555555555555555555
for timing_value in with-push after-ci-first after-ci; do
    echo "==> $timing_value: reserve charges every new cycle and reads no CI"
    write_defaults
    rm -f "$state" "${state%.json}.spend.json"
    printf '%s' "$ci_prev" >"${fixtures}/head"
    "$helper" reserve --state "$state" --repo example/repo --pr 493 --head "$ci_prev" \
        --attempt 1 --timeout-min 15 --run-id run-a --integration-cap 4 --integration-exempt-cap 4 \
        --review-trigger "$timing_value" >/dev/null
    jq '.phase = "attached" | .trigger_comment_id = 4242 | .requested_at = .reserved_at' \
        "$state" >"${state}.next"
    mv "${state}.next" "$state"
    printf '%s' "$ci_new" >"${fixtures}/head"
    "$helper" reserve --state "$state" --repo example/repo --pr 493 --head "$ci_new" \
        --attempt 1 --timeout-min 15 --run-id run-a --integration-cap 4 --integration-exempt-cap 4 \
        --review-trigger "$timing_value" >/dev/null
    [ "$(jq -r '.charged_cycles' "$state")/$(jq -r '.exempt_cycles' "$state")" = 2/0 ] ||
        fail "$timing_value: both cycles must charge integration, got $(jq -c '{charged_cycles, exempt_cycles}' "$state")"
    [ "$(jq -r '.review_trigger' "$state")" = "$timing_value" ] ||
        fail "$timing_value: the cycle must record its review trigger"
    ! grep -Eq 'actions/runs|check-runs|statuses' "$log" ||
        fail "$timing_value: reserve must read no CI to charge a cycle"
done

echo "==> attempt 2 keeps the review trigger its cycle was reserved under"
write_defaults
rm -f "$state" "${state%.json}.spend.json"
"$helper" reserve --state "$state" --repo example/repo --pr 493 --head "$head_sha" \
    --attempt 1 --timeout-min 15 --run-id run-a --review-trigger with-push >/dev/null
jq '.phase = "attached" | .trigger_comment_id = 4242 |
    .requested_at = "2026-07-31T07:00:00Z"' "$state" >"${state}.next"
mv "${state}.next" "$state"
set +e
retrigger_out="$("$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 2 --timeout-min 15 --run-id run-a --review-trigger after-ci 2>&1)"
retrigger_rc=$?
set -e
[ "$retrigger_rc" -ne 0 ] ||
    fail "attempt 2 must refuse a review trigger its cycle was not reserved under"
grep -Fq 'disagrees with the trigger attempt 1 was reserved under' <<<"$retrigger_out" ||
    fail "the refusal must name the disagreement: $retrigger_out"
"$helper" reserve --state "$state" --repo example/repo --pr 493 --head "$head_sha" \
    --attempt 2 --timeout-min 15 --run-id run-a >/dev/null ||
    fail "attempt 2 without a trigger must inherit attempt 1's"
[ "$(jq -r '.review_trigger' "$state")" = with-push ] ||
    fail "attempt 2 must keep with-push, got $(jq -r '.review_trigger' "$state")"
[ "$(jq -r '.charged_cycles' "$state")" = 1 ] ||
    fail "attempt 2 must not charge again"

echo "==> with-push: a CI infrastructure re-run never re-requests a review"
# A re-run is not a push: the head is unchanged, so no new cycle exists, and
# the only same-head route is the bounded attempt-2 re-trigger after an
# incomplete attempt 1. A fresh attempt-1 request for the same head — what a
# caller re-triggering on the re-run would need — is refused, and nothing is
# spent.
write_defaults
rm -f "$state" "${state%.json}.spend.json"
"$helper" reserve --state "$state" --repo example/repo --pr 493 --head "$head_sha" \
    --attempt 1 --timeout-min 15 --run-id run-a --integration-cap 4 --integration-exempt-cap 4 \
    --review-trigger with-push >/dev/null
jq '.phase = "attached" | .trigger_comment_id = 4242 | .requested_at = .reserved_at' \
    "$state" >"${state}.next"
mv "${state}.next" "$state"
rerun_before="$(cat "$state")"
set +e
rerun_out="$("$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 --timeout-min 15 --run-id run-a --integration-cap 4 \
    --integration-exempt-cap 4 --review-trigger with-push 2>&1)"
rerun_rc=$?
set -e
[ "$rerun_rc" -ne 0 ] ||
    fail "a CI re-run must never reserve a second review request for the same head"
grep -Fq 'refusing an uncontrolled duplicate trigger for this head' <<<"$rerun_out" ||
    fail "the refusal must be the duplicate-trigger guard: $rerun_out"
[ "$(cat "$state")" = "$rerun_before" ] ||
    fail "a refused re-run reservation must leave the cycle state untouched"

# harmon-devkit#1406: a terminal `check --run-id` settles a with-push /
# after-ci-first cycle's charge from the latest CI evidence on its head.
#
# $1 review trigger; $2 exempt ceiling ("" leaves it undeclared); $3 the
# remediation pushes so far (omitted: no --remediation). Leaves an attached
# run-a cycle whose finder has already reacted +1.
ci_cycle() {
    local timeout_args=()
    [ -z "${5:-}" ] || timeout_args=(--timeout-min "$5")
    write_defaults
    rm -f "$state" "${state%.json}.spend.json"
    ci_exempt_flag=
    [ -z "$2" ] || ci_exempt_flag="--integration-exempt-cap $2"
    [ -z "${3:-}" ] || ci_exempt_flag="$ci_exempt_flag --remediation $3"
    # shellcheck disable=SC2086 # optional flag pairs, deliberately split
    "$helper" reserve --state "$state" --repo example/repo --pr 493 --head "$head_sha" \
        --attempt 1 --timeout-min 15 --run-id "${4:-run-a}" --integration-cap 4 "${timeout_args[@]}" $ci_exempt_flag \
        --review-trigger "$1" >/dev/null
    jq --arg reserved "$request_time" '.reserved_at = $reserved' "$state" >"${state}.next"
    mv "${state}.next" "$state"
    "$helper" attach --state "$state" --trigger-id "$trigger_id" >/dev/null
    jq -cn --argjson id "$actor_id" --arg login "$actor_login" \
        '[[{id:9401,user:{id:$id,login:$login,type:"User"},
            content:"+1",created_at:"2026-07-31T08:00:30Z"}]]' \
        >"${fixtures}/reactions.pages.json"
}

# One workflow run of PR 493 at the head. $1 id, $2 workflow id, $3 status,
# $4 conclusion; $5 an optional jq edit applied to the run.
ci_run() {
    jq -cn --argjson id "$1" --argjson wf "$2" --arg status "$3" --arg conclusion "$4" \
        --arg head "$head_sha" '{
          id:$id, workflow_id:$wf, name:"CI", event:"pull_request", head_sha:$head,
          status:$status, conclusion:(if $conclusion == "" then null else $conclusion end),
          head_branch:"feature", head_repository:{full_name:"example/repo"},
          pull_requests:[{number:493, base:{repo:{url:"https://api.github.com/repos/example/repo"}}}]
        }' | jq -c "${5:-.}"
}

# The listing GitHub returns for the head: the runs given, one per argument.
ci_runs() {
    printf '%s\n' "$@" | jq -cs '[{total_count:length, workflow_runs:.}]' \
        >"${fixtures}/actions-runs.pages.json"
}

# check as the run that owns the state ($1 overrides the run id; "" omits it).
run_ci_check() {
    ci_run_flag="--run-id ${1-run-a}"
    [ -n "${1-run-a}" ] || ci_run_flag=
    set +e
    # shellcheck disable=SC2086 # one optional flag pair, deliberately split
    check_out="$("$helper" check --state "$state" --actor-id "$actor_id" \
        --actor-login "$actor_login" --timeout-min 15 --now '2026-07-31T08:01:00Z' \
        $ci_run_flag 2>/dev/null)"
    check_rc=$?
    set -e
    [ ! -f "${fixtures}/runs-head-mismatch" ] ||
        fail "the CI read queried the wrong head: $(cat "${fixtures}/runs-head-mismatch")"
}

# $1 expected charged/exempt split, $2 case label.
assert_ci_charge() {
    actual="$(jq -r '"\(.charged_cycles)/\(.exempt_cycles)"' "$state")"
    [ "$actual" = "$1" ] ||
        fail "$2: expected charged/exempt $1, got $actual ($(jq -r '.charge_reason' "$state"))"
    spend="$(jq -r '.["run-a"] | "\(.charged)/\(.exempt)"' "${state%.json}.spend.json")"
    [ "$spend" = "$1" ] || fail "$2: the run-spend sidecar must agree, got $spend"
}

ci_failed="$(ci_run 11 7 completed failure)"
ci_green="$(ci_run 11 7 completed success)"

# Thread 4260347189: what decides it is the cycle's EFFECTIVE order. with-push
# is with-push on every head; after-ci-first is after-ci on the PR's first head
# (and when --remediation was not supplied) and with-push after a remediation push.
for ci_order_case in "with-push||with-push" "with-push|0|with-push" "after-ci-first|1|with-push" \
    "after-ci-first|0|after-ci" "after-ci-first||after-ci"; do
    ci_trigger="${ci_order_case%%|*}"
    ci_rest="${ci_order_case#*|}"
    ci_remediation="${ci_rest%%|*}"
    ci_order="${ci_rest#*|}"
    echo "==> $ci_trigger after '${ci_remediation:-no}' remediation push(es) records order $ci_order"
    ci_cycle "$ci_trigger" 4 "$ci_remediation"
    [ "$(jq -r '.review_order' "$state")" = "$ci_order" ] ||
        fail "$ci_order_case: expected review_order $ci_order, got $(jq -r '.review_order' "$state")"
    ci_runs "$ci_failed" "$(ci_run 12 8 completed success)"
    run_ci_check
    assert_status 0 clean
    if [ "$ci_order" = with-push ]; then
        assert_ci_charge 0/1 "$ci_order_case CI-failed head"
        [ "$(jq -r '.charge' "$state")" = exempt ] &&
            [ "$(jq -c '.ci_exempt.failed_runs' "$state")" = '["CI #11"]' ] ||
            fail "$ci_order_case: the exempt charge must name the failed run: $(jq -c '{charge, ci_exempt}' "$state")"
    else
        assert_ci_charge 1/0 "$ci_order_case: an after-ci cycle never settles exempt"
    fi
done

echo "==> attempt 2 refuses a remediation count that changes the recorded order"
ci_cycle after-ci-first 4 0
jq '.requested_at = "2026-07-31T07:00:00Z"' "$state" >"${state}.next"
mv "${state}.next" "$state"
order_before="$(cat "$state")"
set +e
order_out="$("$helper" reserve --state "$state" --repo example/repo --pr 493 --head "$head_sha" \
    --attempt 2 --timeout-min 15 --run-id run-a --remediation 1 2>&1)"
order_rc=$?
set -e
[ "$order_rc" -ne 0 ] && grep -Fq 'but attempt 1 was reserved under after-ci' <<<"$order_out" ||
    fail "attempt 2 must refuse an order attempt 1 was not reserved under: rc=$order_rc $order_out"
[ "$(cat "$state")" = "$order_before" ] || fail "a refused retry must leave the state untouched"
"$helper" reserve --state "$state" --repo example/repo --pr 493 --head "$head_sha" \
    --attempt 2 --timeout-min 15 --run-id run-a --remediation 0 >/dev/null ||
    fail "attempt 2 restating the remediation count must succeed"
[ "$(jq -r '.review_order' "$state")" = after-ci ] || fail "attempt 2 must keep the recorded order"
# The cases below start from a settled with-push cycle.
ci_cycle with-push 4
ci_runs "$ci_failed"
run_ci_check
assert_ci_charge 0/1 "a settled with-push cycle"

echo "==> a settled charge is idempotent: unchanged evidence writes nothing"
settled_state="$(cat "$state")"
settled_spend="$(cat "${state%.json}.spend.json")"
run_ci_check
assert_status 0 clean
[ "$(cat "$state")" = "$settled_state" ] &&
    [ "$(cat "${state%.json}.spend.json")" = "$settled_spend" ] ||
    fail "a re-check on unchanged evidence must leave state and sidecar byte-identical"

echo "==> attempt 2 of a settled cycle keeps its settlement and its exempt ceiling"
jq '.requested_at = "2026-07-31T07:00:00Z"' "$state" >"${state}.next"
mv "${state}.next" "$state"
"$helper" reserve --state "$state" --repo example/repo --pr 493 --head "$head_sha" \
    --attempt 2 --timeout-min 15 --run-id run-a >/dev/null
[ "$(jq -c '[.charge, .integration_exempt_cap, (.ci_exempt != null), .charged_cycles, .exempt_cycles]' "$state")" = '["exempt",4,true,0,1]' ] ||
    fail "attempt 2 must keep the settled charge: $(jq -c '{charge, integration_exempt_cap, ci_exempt, charged_cycles, exempt_cycles}' "$state")"

# challenge-r2-codex-adversarial-1: attempt 2 may only restate the exempt
# ceiling attempt 1 recorded, exactly as it may only restate the trigger.
# $1 attempt 1's ceiling ("" = undeclared), $2 attempt 2's flag value ("" = omitted).
ci_retry() {
    ci_cycle with-push "$1"
    jq '.requested_at = "2026-07-31T07:00:00Z"' "$state" >"${state}.next"
    mv "${state}.next" "$state"
    retry_before="$(cat "$state")"
    retry_flag=
    [ -z "$2" ] || retry_flag="--integration-exempt-cap $2"
    set +e
    # shellcheck disable=SC2086 # one optional flag pair, deliberately split
    retry_out="$("$helper" reserve --state "$state" --repo example/repo --pr 493 \
        --head "$head_sha" --attempt 2 --timeout-min 15 --run-id run-a --integration-cap 4 $retry_flag 2>&1)"
    retry_rc=$?
    set -e
}
for retry_case in "4|0" "|4"; do
    echo "==> attempt 2 refuses an exempt ceiling attempt 1 was not reserved under (${retry_case})"
    ci_retry "${retry_case%%|*}" "${retry_case#*|}"
    [ "$retry_rc" -ne 0 ] &&
        grep -Fq 'disagrees with the exempt ceiling attempt 1 was reserved under' <<<"$retry_out" ||
        fail "attempt 2 must refuse a different exempt ceiling: rc=$retry_rc $retry_out"
    [ "$(cat "$state")" = "$retry_before" ] || fail "a refused retry must leave the state untouched"
done
for retry_flag_value in 4 ""; do
    echo "==> attempt 2 with the recorded exempt ceiling ${retry_flag_value:-omitted} keeps it"
    ci_retry 4 "$retry_flag_value"
    [ "$retry_rc" -eq 0 ] || fail "attempt 2 restating or omitting the ceiling must succeed: $retry_out"
    [ "$(jq -c '[.attempt, .integration_exempt_cap]' "$state")" = '[2,4]' ] ||
        fail "attempt 2 must keep the recorded ceiling: $(jq -c '{attempt, integration_exempt_cap}' "$state")"
done

echo "==> a flaky failure re-run to green moves the cycle back to charged"
ci_cycle with-push 4
reserved_reason="$(jq -r '.charge_reason' "$state")"
ci_runs "$ci_failed"
run_ci_check
assert_ci_charge 0/1 "before the re-run"
# The same run id, its latest attempt now green.
ci_runs "$(ci_run 11 7 completed success '.run_attempt = 2')"
run_ci_check
assert_status 0 clean
assert_ci_charge 1/0 "flake re-run to green"
[ "$(jq -r '.charge' "$state")/$(jq -r '.ci_exempt' "$state")" = charged/null ] &&
    [ "$(jq -r '.charge_reason' "$state")" = "$reserved_reason" ] ||
    fail "the revert must restore the reservation's charge: $(jq -c '{charge, charge_reason, ci_exempt}' "$state")"

echo "==> a CI-green head stays charged"
ci_cycle with-push 4
ci_runs "$ci_green"
run_ci_check
assert_status 0 clean
assert_ci_charge 1/0 "CI-green head"

# Indeterminate evidence charges: a run still pending beside the failure,
# conclusions that never prove a failure, an empty or incomplete listing, an
# unreadable one, and a failed run superseded by a newer run of its workflow.
for ci_case in pending cancelled timed_out action_required neutral skipped stale \
    no-runs incomplete unreadable superseded; do
    echo "==> indeterminate CI evidence ($ci_case) stays charged"
    ci_cycle with-push 4
    case "$ci_case" in
    pending) ci_runs "$ci_failed" "$(ci_run 12 8 in_progress '')" ;;
    no-runs) ci_runs ;;
    incomplete)
        ci_runs "$ci_failed"
        jq '.[0].total_count = 2' "${fixtures}/actions-runs.pages.json" \
            >"${fixtures}/actions-runs.pages.json.next"
        mv "${fixtures}/actions-runs.pages.json.next" "${fixtures}/actions-runs.pages.json"
        ;;
    unreadable)
        ci_runs "$ci_failed"
        printf '%s' 'actions/runs' >"${fixtures}/fail-endpoint"
        ;;
    superseded) ci_runs "$ci_failed" "$(ci_run 12 7 completed success)" ;;
    *) ci_runs "$(ci_run 11 7 completed "$ci_case")" ;;
    esac
    run_ci_check
    assert_status 0 clean
    assert_ci_charge 1/0 "$ci_case"
done

# integration-r1-codex-cloud-3: pending is read from the newest run of each
# workflow and event, exactly as failure is.
echo "==> an obsolete queued run superseded by a newer failed run settles exempt"
ci_cycle with-push 4
ci_runs "$(ci_run 11 7 queued '')" "$(ci_run 12 7 completed failure)"
run_ci_check
assert_status 0 clean
assert_ci_charge 0/1 "obsolete queued run, newer failed run"
echo "==> a newest run of the failed workflow still pending keeps the cycle charged"
ci_cycle with-push 4
ci_runs "$ci_failed" "$(ci_run 12 7 in_progress '')"
run_ci_check
assert_status 0 clean
assert_ci_charge 1/0 "older failed run, newer run still pending"

echo "==> a fork PR's same-named branch in the base repository is not evidence"
ci_cycle with-push 4
jq '.head.ref = "feature" | .head.repo = {full_name:"fork/repo"}' "${fixtures}/pr.json" \
    >"${fixtures}/pr.json.next"
mv "${fixtures}/pr.json.next" "${fixtures}/pr.json"
base_branch_failure="$(ci_run 11 7 completed failure '.event = "push" | .pull_requests = []')"
ci_runs "$base_branch_failure"
run_ci_check
assert_status 0 clean
assert_ci_charge 1/0 "base-repository branch named like the fork's"
# Positive control: the same run on the fork's own head repository is this PR's.
ci_cycle with-push 4
jq '.head.ref = "feature" | .head.repo = {full_name:"fork/repo"}' "${fixtures}/pr.json" \
    >"${fixtures}/pr.json.next"
mv "${fixtures}/pr.json.next" "${fixtures}/pr.json"
ci_runs "$(jq -c '.head_repository.full_name = "fork/repo"' <<<"$base_branch_failure")"
run_ci_check
assert_status 0 clean
assert_ci_charge 0/1 "the fork's own head-branch run"
# Nor does a pull_requests entry naming PR 493 of another repository count.
ci_cycle with-push 4
ci_runs "$(ci_run 11 7 completed failure '.head_branch = "other" |
    .pull_requests[0].base.repo.url = "https://api.github.com/repos/someone/else"')"
run_ci_check
assert_ci_charge 1/0 "another repository's PR 493"

# challenge-r1-codex-adversarial-1: two PRs from one branch share its head
# branch and head repository, so a run that names another PR must stay that
# PR's, even when it is the newer run of the same workflow and event.
echo "==> another PR's newer failed run on the same branch is not this PR's evidence"
ci_cycle with-push 4
jq '.head.ref = "feature" | .head.repo = {full_name:"example/repo"}' "${fixtures}/pr.json" \
    >"${fixtures}/pr.json.next"
mv "${fixtures}/pr.json.next" "${fixtures}/pr.json"
ci_runs "$ci_green" "$(ci_run 12 7 completed failure '.pull_requests[0].number = 494')"
run_ci_check
assert_status 0 clean
assert_ci_charge 1/0 "another PR's run on the same branch"

# challenge-r1-codex-adversarial-2: the state is written before the sidecar, and
# a sidecar write that fails restores the state, so the two never disagree.
echo "==> a sidecar write that fails leaves the settled state as it was"
ci_cycle with-push 4
ci_runs "$ci_green"
run_ci_check
assert_ci_charge 1/0 "before the failed sidecar write"
unsettled_state="$(cat "$state")"
rm -f "${state%.json}.spend.json"
mkdir "${state%.json}.spend.json"
ci_runs "$ci_failed"
run_ci_check
rmdir "${state%.json}.spend.json"
[ "$check_rc" -eq 2 ] || fail "a failed sidecar write must stop the verdict, got rc $check_rc: $check_out"
[ "$(cat "$state")" = "$unsettled_state" ] ||
    fail "a failed sidecar write must restore the state: $(jq -c '{charge, charged_cycles, exempt_cycles, ci_exempt}' "$state")"

# review-r1-codex-verification-1: the listing is trusted only for runs whose
# own head_sha is the cycle head, whatever the query asked for.
echo "==> a failed run whose head_sha is a different commit leaves the cycle charged"
ci_cycle with-push 4
ci_runs "$(ci_run 11 7 completed failure '.head_sha = "1111111111111111111111111111111111111111"')"
run_ci_check
assert_status 0 clean
assert_ci_charge 1/0 "a failed run on another commit"
# Positive control: the same listing with the cycle head's SHA settles exempt.
ci_cycle with-push 4
ci_runs "$ci_failed"
run_ci_check
assert_ci_charge 0/1 "the same failed run on the cycle head"

echo "==> the CI read queries the cycle head, and the mock fails loudly on any other"
ci_cycle with-push 4
ci_runs "$ci_failed"
printf '%s' 2222222222222222222222222222222222222222 >"${fixtures}/actions-runs-head"
set +e
mock_out="$(run_ci_check 2>&1)"
mock_rc=$?
set -e
[ "$mock_rc" -ne 0 ] && grep -Fq 'queried the wrong head' <<<"$mock_out" ||
    fail "the actions/runs mock must fail loudly on a head it was not told to expect: rc=$mock_rc $mock_out"
rm -f "${fixtures}/actions-runs-head" "${fixtures}/runs-head-mismatch"

# Thread 4260347198: a pull_request run naming this PR among others cannot be
# attributed, and its presence keeps the head charged — whether it failed or is
# still pending beside another run of this PR that failed.
echo "==> a run naming this PR among others never proves a failure"
ci_two_prs='.pull_requests += [{number:494, base:{repo:{url:"https://api.github.com/repos/example/repo"}}}]'
ci_cycle with-push 4
ci_runs "$(ci_run 11 7 completed failure "$ci_two_prs")"
run_ci_check
assert_status 0 clean
assert_ci_charge 1/0 "an ambiguous failed run"
ci_cycle with-push 4
ci_runs "$ci_failed" "$(ci_run 12 8 in_progress '' "$ci_two_prs")"
run_ci_check
assert_ci_charge 1/0 "an ambiguous pending run beside a failure"

# Thread 4260347206: pull_requests[] decides ownership only for pull_request
# events; any other event is this PR's only on its head branch and repository.
echo "==> a push run is scoped by branch and repository, never by pull_requests"
ci_cycle with-push 4
jq '.head.ref = "feature" | .head.repo = {full_name:"example/repo"}' "${fixtures}/pr.json" \
    >"${fixtures}/pr.json.next"
mv "${fixtures}/pr.json.next" "${fixtures}/pr.json"
ci_runs "$(ci_run 11 7 completed failure '.event = "push" | .pull_requests[0].number = 494')"
run_ci_check
assert_ci_charge 0/1 "a push run on this branch naming a sibling PR"
ci_cycle with-push 4
jq '.head.ref = "feature" | .head.repo = {full_name:"example/repo"}' "${fixtures}/pr.json" \
    >"${fixtures}/pr.json.next"
mv "${fixtures}/pr.json.next" "${fixtures}/pr.json"
ci_runs "$(ci_run 11 7 completed failure '.event = "push" | .head_branch = "other"')"
run_ci_check
assert_ci_charge 1/0 "a push run on another branch naming this PR"

# Thread 4260347217: a settlement interrupted after the state write leaves the
# sidecar stale; the next terminal check on unchanged evidence repairs it.
echo "==> unchanged evidence repairs a stale run-spend sidecar"
ci_cycle with-push 4
ci_runs "$ci_failed"
run_ci_check
assert_ci_charge 0/1 "settled before the sidecar goes stale"
repair_state="$(cat "$state")"
jq '.["run-a"] = {charged:1, exempt:0}' "${state%.json}.spend.json" >"${state}.spend.next"
mv "${state}.spend.next" "${state%.json}.spend.json"
run_ci_check
assert_status 0 clean
assert_ci_charge 0/1 "the repaired sidecar"
[ "$(cat "$state")" = "$repair_state" ] || fail "repairing the sidecar must leave the state as it was"

# Threads 4260347229/-240: the readiness gate's recheck is `check --read-only`,
# and `ci-split` reports the split CI implies; neither writes anything.
echo "==> check --read-only and ci-split write nothing, even when CI evidence changed"
ci_cycle with-push 4
ci_runs "$ci_failed"
ro_state="$(cat "$state")"
ro_spend="$(cat "${state%.json}.spend.json")"
set +e
check_out="$("$helper" check --state "$state" --actor-id "$actor_id" --actor-login "$actor_login" \
    --timeout-min 15 --now '2026-07-31T08:01:00Z' --run-id run-a --read-only 2>/dev/null)"
check_rc=$?
set -e
assert_status 0 clean
split_out="$("$helper" ci-split --state "$state" --run-id run-a)" ||
    fail "ci-split must answer for this run's state"
[ "$(jq -c '[.recorded, .settled]' <<<"$split_out")" = '[{"charged":1,"exempt":0},{"charged":0,"exempt":1}]' ] ||
    fail "ci-split must report the recorded and the CI-settled split: $split_out"
[ "$(cat "$state")" = "$ro_state" ] && [ "$(cat "${state%.json}.spend.json")" = "$ro_spend" ] ||
    fail "check --read-only and ci-split must leave the state and sidecar byte-identical"
[ ! -e "${state}.lock" ] || fail "a read-only check must release its advisory lock"
if "$helper" ci-split --state "$state" --run-id run-b >/dev/null 2>&1; then
    fail "ci-split must refuse another run's state"
fi
if "$helper" reserve --state "$state" --repo example/repo --pr 493 --head "$head_sha" \
    --attempt 1 --read-only >/dev/null 2>&1; then
    fail "--read-only must be refused outside check"
fi
[ "$(cat "$state")" = "$ro_state" ] || fail "a refused --read-only reserve must leave the state untouched"
# The ordinary check then settles it, and ci-split agrees with the state.
run_ci_check
assert_ci_charge 0/1 "the direct check after the read-only one"
[ "$("$helper" ci-split --state "$state" --run-id run-a | jq -c '.recorded == .settled')" = true ] ||
    fail "after settling, ci-split must report no difference"

echo "==> after-ci never settles a cycle exempt for a CI failure, and reads no CI"
ci_cycle after-ci 4
ci_runs "$ci_failed"
: >"$log"
run_ci_check
assert_status 0 clean
assert_ci_charge 1/0 "after-ci"
! grep -Fq 'actions/runs' "$log" || fail "after-ci must read no CI to settle a charge"

echo "==> no exempt ceiling — undeclared, 0, or spent — leaves the failed cycle charged"
for ci_cap in "" 0; do
    ci_cycle with-push "$ci_cap"
    ci_runs "$ci_failed"
    run_ci_check
    assert_ci_charge 1/0 "exempt ceiling '${ci_cap:-undeclared}'"
done
ci_cycle with-push 4
jq '.charged_cycles = 1 | .exempt_cycles = 4' "$state" >"${state}.next"
mv "${state}.next" "$state"
jq '.["run-a"] = {charged:1, exempt:4}' "${state%.json}.spend.json" >"${state}.spend.next"
mv "${state}.spend.next" "${state%.json}.spend.json"
ci_runs "$ci_failed"
run_ci_check
assert_ci_charge 1/4 "spent exempt ceiling"

echo "==> a base-merge exemption is never re-settled from CI"
ci_cycle with-push 4
jq '.charge = "exempt" | .charge_reason = "base merge touched no file under review" |
    .charged_cycles = 0 | .exempt_cycles = 1' "$state" >"${state}.next"
mv "${state}.next" "$state"
jq '.["run-a"] = {charged:0, exempt:1}' "${state%.json}.spend.json" >"${state}.spend.next"
mv "${state}.spend.next" "${state%.json}.spend.json"
ci_runs "$ci_green"
run_ci_check
assert_ci_charge 0/1 "base-merge exemption on a green head"
[ "$(jq -r '.ci_exempt' "$state")" = null ] || fail "a base-merge exemption must not gain a CI record"

echo "==> an unscoped check settles nothing, and another run's check touches nothing"
ci_cycle with-push 4
ci_runs "$ci_failed"
run_ci_check ""
assert_status 0 clean
assert_ci_charge 1/0 "unscoped check"
foreign_before="$(cat "$state")"
run_ci_check run-b
[ "$check_rc" -eq 2 ] || fail "another run's check must be refused, got rc $check_rc: $check_out"
[ "$(cat "$state")" = "$foreign_before" ] || fail "another run's check must leave the state untouched"
assert_ci_charge 1/0 "another run's check"

# Exercise the shipped snippets, including envelope-only consumption, so the
# draft-flip evidence survives a resumed orchestrator without the prose report.
echo "==> draft-flip builder carries typed evidence for envelope-only correlation"
node --input-type=module - "$repo_root" "$test_tmp" <<'NODE'
import assert from 'node:assert/strict'
import fs from 'node:fs'
import path from 'node:path'
import { spawnSync } from 'node:child_process'
const [repo, scratch] = process.argv.slice(2)
const agent = fs.readFileSync(path.join(repo, 'ai/agents/integrator.md'), 'utf8')
const procedure = fs.readFileSync(path.join(repo, 'ai/skills/universal/integrate/SKILL.md'), 'utf8')
function snippet(text, token) {
  const blocks = [...text.matchAll(/^ *```sh\n([\s\S]*?)^ *```/gm)]
  const matches = blocks.filter((block) => block[1].includes(token))
  assert.equal(matches.length, 1, `one executable snippet containing ${token}`)
  return matches[0][1]
}
const capture = snippet(agent, 'ready_event_id:')
assert.match(agent, /gh-ro\.sh --paginate --slurp\b/)
let builder = snippet(agent, "'{schema: 2, role:")
const fixture = JSON.parse(fs.readFileSync(path.join(repo,
  'ai/schemas/fixtures/result.integrator.schema/valid/blocked-unexplained-promotion.json'), 'utf8'))
const replacements = {
  '<head>': fixture.head,
  '<producer.harness from your brief>': fixture.producer.harness,
  '<producer.model from your brief>': fixture.producer.model,
  '<producer.tier from your brief>': fixture.producer.tier,
  '<run_id from your brief>': fixture.run.run_id,
  '<initiated_by from your brief>': fixture.run.initiated_by
}
for (const [from, to] of Object.entries(replacements)) builder = builder.replaceAll(from, to)
const consumer = snippet(procedure, '| .payload.blocker |')
function run(script, extraEnv = {}) {
  const result = spawnSync('bash', ['-eu', '-c', script], {
    encoding: 'utf8', env: { ...process.env, ...extraEnv }
  })
  assert.equal(result.status, 0, result.stderr || result.stdout)
  return result.stdout
}
const ready = fixture.payload.blocker
const event = { id: Number(ready.ready_event_id), event: 'ready_for_review',
  created_at: ready.ready_at, actor: { id: Number(ready.actor.id), login: ready.actor.login } }
const out = path.join(scratch, 'draft-flip-envelope.json')
const env = { observed_head: ready.observed_head,
  timeline_json: JSON.stringify([[{ ...event, id: event.id - 1 }, event,
    { id: event.id + 1, event: 'commented', created_at: ready.ready_at }].reverse()]),
  checks_json: '[]', codex_cycle_json_or_null: 'null', finder_cycles_json: '[]',
  integration_round: '1', findings_json: '[]', unanswered_json: '[]',
  verdict: 'pending', applied_dispositions_json: '[]', out_file: out,
  integrator_result: out }
run(`${capture}\n${builder}`, env)
const result = JSON.parse(fs.readFileSync(out, 'utf8'))
assert.equal(result.status, 'blocked')
assert.deepEqual(result.payload.blocker, ready)
const validation = spawnSync('node', [path.join(repo,
  'ai/skills/universal/dev-flow-support/assets/validate-result-schemas.mjs'),
  'envelope', out, '--schemas-dir', path.join(repo, 'ai/schemas')], { encoding: 'utf8' })
assert.equal(validation.status, 0, validation.stderr)
// Consumer gets only the immutable envelope, with no report or transcript.
const recovered = JSON.parse(run(`${consumer}\nprintf '%s' "$blocker_json"`, env))
assert.deepEqual(recovered, ready)
assert.equal(recovered.ready_event_id, String(event.id))
assert.equal(recovered.ready_at, event.created_at)
assert.equal(recovered.actor.id, String(event.actor.id))
// Each page has a ready event: emit one blocker for the global newest event,
// including when that event is not on the last page.
const pages = [[{ ...event, id: event.id - 1 }], [event,
  { id: event.id + 1, event: 'commented', created_at: ready.ready_at }]]
for (const pageOrder of [pages, [...pages].reverse()]) {
  run(`${capture}\n${builder}`, { ...env, timeline_json: JSON.stringify(pageOrder) })
  const multiPageResult = JSON.parse(fs.readFileSync(out, 'utf8'))
  assert.equal(multiPageResult.status, 'blocked')
  assert.deepEqual(multiPageResult.payload.blocker, ready)
  assert.deepEqual(JSON.parse(run(`${consumer}\nprintf '%s' "$blocker_json"`, env)), ready)
}
console.log('draft-flip multi-page timeline selects one global newest blocker: PASS')
// Unknown timeline evidence must not produce an invented event object.
for (const timeline_json of ['[]', 'unreadable', JSON.stringify([[{ ...event, actor: null }]])]) {
  run(`${capture}\n${builder}`, { ...env, timeline_json })
  assert.equal(Object.hasOwn(JSON.parse(fs.readFileSync(out, 'utf8')).payload, 'blocker'), false)
}
// Ordinary completed results retain their previous payload shape.
run(builder, { ...env, status: 'completed', blocker_json: 'null' })
assert.equal(Object.hasOwn(JSON.parse(fs.readFileSync(out, 'utf8')).payload, 'blocker'), false)
NODE

# harmon-devkit#1897: the integrator's collection step is run as written. It
# must reproduce every collection fixture from that fixture's own evidence,
# and a snapshot that does not bind must withdraw a clean verdict and hand the
# owner one bounded action. Row: label, edit of the clean stable-head evidence,
# trigger, final head ("same" = the envelope head), the two fingerprints, and
# the verdict, predicates and next-action kind expected.
echo "==> the integrator's collection step stamps a bounded record and never a false clean"
node --input-type=module - "$repo_root" "$test_tmp" <<'NODE'
import assert from 'node:assert/strict'
import fs from 'node:fs'
import path from 'node:path'
import { spawnSync } from 'node:child_process'
const [repo, scratch] = process.argv.slice(2)
const agent = fs.readFileSync(path.join(repo, 'ai/agents/integrator.md'), 'utf8')
const steps = [...agent.matchAll(/^ *```sh\n([\s\S]*?)^ *```/gm)].filter((block) => block[1].includes('.payload.collection = {'))
assert.equal(steps.length, 1, 'one executable collection step')
const valid = path.join(repo, 'ai/schemas/fixtures/result.integrator.schema/valid')
const validator = path.join(repo, 'ai/skills/universal/dev-flow-support/assets/validate-result-schemas.mjs')
const out = path.join(scratch, 'collection-step.json')
function stamp(doc, trigger, head, before, after) {
  fs.writeFileSync(out, JSON.stringify(doc))
  const run = spawnSync('bash', ['-euc', steps[0][1].replaceAll('<collection trigger from your brief>', trigger)], {
    encoding: 'utf8',
    env: { ...process.env, out_file: out, snapshot_head: head === 'same' ? doc.head : head, activity_before: before, activity_after: after },
  })
  assert.equal(run.status, 0, run.stderr || run.stdout)
  const validation = spawnSync(process.execPath, [validator, 'envelope', out], { encoding: 'utf8' })
  assert.equal(validation.status, 0, `${trigger}: ${validation.stdout}${validation.stderr}`)
  return JSON.parse(fs.readFileSync(out, 'utf8'))
}
const A = 'a'.repeat(64), B = 'b'.repeat(64), moved = 'c'.repeat(40)
const fixtures = fs.readdirSync(valid).filter((name) => /^collection-.*\.json$/.test(name))
assert.ok(fixtures.length >= 5, 'the collection fixtures exist')
for (const name of fixtures) {
  const fixture = JSON.parse(fs.readFileSync(path.join(valid, name), 'utf8'))
  const { collection, ...payload } = fixture.payload
  const stamped = stamp({ ...fixture, payload }, collection.trigger, collection.snapshot.head ?? '',
    collection.incomplete.includes('activity-moved') ? B : collection.snapshot.activity ?? A, collection.snapshot.activity ?? '')
  assert.deepEqual(stamped, fixture, `${name} is what the step produces from its own evidence`)
}
const clean = JSON.parse(fs.readFileSync(path.join(valid, 'collection-clean-stable-head.json'), 'utf8'))
delete clean.payload.collection
const nullCycle = (doc) => { doc.payload.codex_cycle = null }
const rows = [
  ['review activity moved during the final read', () => {}, 'stage-entry', 'same', A, B, 'pending', ['activity-moved'], 'retry'],
  ['a retry that fails again stops', () => {}, 'collection-retry', 'same', A, B, 'pending', ['activity-moved'], 'stop'],
  ['the head moved with no cycle to say so', nullCycle, 'stage-entry', moved, A, A, 'pending', ['head-moved'], 'stop'],
  // challenge-r4-codex-adversarial-3: a failed read follows the base exit-16
  // rule (bounded wait, re-dispatch) and never the retry-then-stop path, even
  // when the invocation is itself a retry.
  ['the final head read failed', () => {}, 'stage-entry', '', A, A, 'pending', ['read-failed'], 'wait'],
  ['a failed read inside a retry still waits', () => {}, 'collection-retry', '', A, A, 'pending', ['read-failed'], 'wait'],
  ['a transient cycle read waits', (doc) => {
    doc.payload.codex_cycle.exit_code = 16; delete doc.payload.codex_cycle.accepted
    doc.payload.verdict = 'pending'; delete doc.payload.applied_dispositions
  }, 'pending-result', 'same', A, A, 'pending', ['read-failed'], 'wait'],
  ['CI has not concluded', (doc) => {
    nullCycle(doc); doc.payload.checks[0].bucket = 'pending'; doc.payload.verdict = 'pending'; delete doc.payload.applied_dispositions
  }, 'stage-entry', 'same', A, A, 'pending', ['ci-pending'], 'wait'],
  ['a blocked pending result ends the stage', (doc) => {
    nullCycle(doc); doc.status = 'blocked'; doc.payload.verdict = 'pending'; delete doc.payload.applied_dispositions
  }, 'stage-entry', 'same', A, A, 'pending', ['read-failed'], 'stop'],
  // challenge-r5-codex-adversarial-1: blocked is stamped before the verdict.
  // review-r1-codex-verification-4: §5's fallback could not read thread
  // resolution, so the record is never complete even when every other read
  // succeeded.
  ['a blocked findings fallback ends the stage', (doc) => {
    doc.status = 'blocked'; doc.payload.verdict = 'findings'; delete doc.payload.applied_dispositions
    doc.payload.findings = [{ id: 'integration-r1-human-1', body: 'thread state unknown', source_id: 'thread-resolution-unavailable' }]
  }, 'stage-entry', 'same', A, A, 'findings', ['read-failed'], 'stop'],
  // review-r1-codex-verification-1: a pass blocked by three transient reads
  // stays blocked and stops, even if a later check came back clean.
  ['a blocked pass whose last check recovered stays blocked', (doc) => { doc.status = 'blocked' },
    'stage-entry', 'same', A, A, 'pending', ['read-failed'], 'stop'],
  // review-r1-codex-verification-2: an unfinished review or check waits,
  // whatever else moved, including inside a retry.
  ['a pending review beside moved activity waits', (doc) => {
    doc.payload.codex_cycle.exit_code = 11; delete doc.payload.codex_cycle.accepted
    doc.payload.verdict = 'pending'; delete doc.payload.applied_dispositions
  }, 'collection-retry', 'same', A, B, 'pending', ['review-pending', 'activity-moved'], 'wait'],
  ['a pending check beside moved activity waits', (doc) => {
    nullCycle(doc); doc.payload.checks[0].bucket = 'pending'; doc.payload.verdict = 'pending'; delete doc.payload.applied_dispositions
  }, 'stage-entry', 'same', A, B, 'pending', ['ci-pending', 'activity-moved'], 'wait'],
  // challenge-r5-codex-adversarial-2: a failed read waits whatever else moved.
  ['a failed read beside moved activity waits', () => {}, 'stage-entry', '', A, B, 'pending', ['activity-moved', 'read-failed'], 'wait'],
  ['a failed read beside a moved head waits', nullCycle, 'stage-entry', moved, A, '', 'pending', ['head-moved', 'read-failed'], 'wait'],
]
for (const [label, edit, trigger, head, before, after, verdict, incomplete, kind] of rows) {
  const doc = structuredClone(clean)
  edit(doc)
  const { payload } = stamp(doc, trigger, head, before, after)
  assert.equal(payload.verdict, verdict, `${label}: verdict`)
  assert.equal(payload.collection.complete, incomplete.length === 0, `${label}: complete exactly when no predicate is open`)
  assert.deepEqual(payload.collection.incomplete, incomplete, `${label}: predicates`)
  assert.equal(payload.collection.next_action.kind, kind, `${label}: next action`)
}
console.log(`collection step reproduces ${fixtures.length} fixtures and bounds ${rows.length} unbound snapshots: PASS`)
NODE

# harmon-devkit#1430: under with-push CI that was not green before the review is
# read again after it, so CI that turned green meanwhile reads clean. Which read
# counts is prose (pinned below); what that read then yields is run here, with
# the mapping and the collection step taken from the agent file.
echo "==> with-push: only a green second CI read replaces a first that was not green"
node --input-type=module - "$repo_root" "$test_tmp" <<'NODE'
import assert from 'node:assert/strict'
import fs from 'node:fs'
import path from 'node:path'
import { spawnSync } from 'node:child_process'
const [repo, scratch] = process.argv.slice(2)
const agent = fs.readFileSync(path.join(repo, 'ai/agents/integrator.md'), 'utf8')
const withPush = agent.split('- **`with-push`** — after the primary rollup probe succeeds')[1]
  ?.split('\n\n')[0].replace(/\s+/g, ' ')
for (const required of [
  'Only when that first read left `checks_ready` not `true`: after §4 and before §5,',
  'run the primary rollup read, classifier and mapping once more on this head, never the permission fallback, and wait for nothing.',
  'Only a classifier `pass` whose rollup was mapped replaces the first result, as a whole.',
  'After anything else (pending, `fail`, a failed read, a changed pull request) keep the first result and go on.',
]) assert.ok(withPush?.includes(required), `the with-push order must say: ${required}`)
assert.ok(agent.split('## 5. Find what still needs a reply\n\n')[1]
  ?.startsWith("Under `with-push`, section 3's second CI read, where section 3 asks for it, comes now, before anything below.\n"),
  '§5 must open by sending a with-push pass to the second CI read')

function snippet(token) {
  const matches = [...agent.matchAll(/^ *```sh\n([\s\S]*?)^ *```/gm)].filter((block) => block[1].includes(token))
  assert.equal(matches.length, 1, `one executable snippet containing ${token}`)
  return matches[0][1]
}
const mapping = snippet('checks_json="$(jq -ce')
const collect = snippet('.payload.collection = {')
const skillDir = path.join(scratch, 'ci-read-skill')
fs.mkdirSync(path.join(skillDir, 'assets'), { recursive: true })
fs.writeFileSync(path.join(skillDir, 'assets/gh-ro.sh'), `#!/usr/bin/env bash
case "$*" in
*check-runs*) echo '[{"check_runs":[{"id":11,"details_url":"job-url","html_url":"job-url"}]}]' ;;
*) echo '[[]]' ;;
esac
`, { mode: 0o755 })
const validator = path.join(repo, 'ai/skills/universal/dev-flow-support/assets/validate-result-schemas.mjs')
const fixture = JSON.parse(fs.readFileSync(path.join(repo,
  'ai/schemas/fixtures/result.integrator.schema/valid/collection-clean-stable-head.json'), 'utf8'))
delete fixture.payload.collection
const out = path.join(scratch, 'ci-read.json')

// One §3 read: the classifier's answer and the mapping's rows. A null bucket is
// a read that failed, which leaves neither.
function read(bucket, status) {
  const run = spawnSync('bash', ['-euc', `${mapping.replaceAll('<head>', fixture.head)}\nprintf '%s' "$checks_json"`], {
    encoding: 'utf8',
    env: {
      ...process.env, skill_dir: skillDir, repo: 'example/repo',
      checks: bucket === null ? '' : JSON.stringify([{ name: 'build', bucket, link: 'job-url' }]),
      classification: JSON.stringify({ status, required_contexts: ['build'], required_ids: ['11'] }),
    },
  })
  return { status, checks: run.status === 0 ? JSON.parse(run.stdout) : null }
}
// The replacement rule pinned above, for a first read that was not green.
const counted = (first, second) => second.status === 'pass' && second.checks ? second.checks : first.checks
const validate = () => spawnSync(process.execPath, [validator, 'envelope', out], { encoding: 'utf8' })
function collected(checks) {
  const doc = structuredClone(fixture)
  doc.payload.checks = checks
  fs.writeFileSync(out, JSON.stringify(doc))
  const run = spawnSync('bash', ['-euc', collect.replaceAll('<collection trigger from your brief>', 'stage-entry')], {
    encoding: 'utf8',
    env: { ...process.env, out_file: out, snapshot_head: doc.head, activity_before: 'a'.repeat(64), activity_after: 'a'.repeat(64) },
  })
  assert.equal(run.status, 0, run.stderr || run.stdout)
  const { payload } = JSON.parse(fs.readFileSync(out, 'utf8'))
  return [payload.verdict, payload.collection.incomplete, payload.collection.next_action.kind]
}

const pending = read('pending', 'indeterminate')
const red = read('fail', 'fail')
const green = read('pass', 'pass')
assert.deepEqual(green.checks, [{ name: 'build', bucket: 'pass', run_id: '11', required: true }])
for (const first of [pending, red]) {
  assert.deepEqual(collected(counted(first, green)), ['clean', [], 'continue'], `${first.status} then green reads clean`)
  assert.equal(validate().status, 0, validate().stdout)
}
const unmapped = read(null, 'indeterminate')
assert.equal(unmapped.checks, null, 'a failed rollup read maps nothing')
for (const [label, second] of [
  ['a required failure', red],
  ['a failed read', unmapped],
  ['a changed pull request', read('pass', 'indeterminate')],
  ['a pass that mapped no rollup', read(null, 'pass')],
]) {
  assert.deepEqual(collected(counted(pending, second)), ['pending', ['ci-pending'], 'wait'],
    `pending then ${label} keeps the first result`)
  assert.equal(validate().status, 0, validate().stdout)
}
console.log('with-push second CI read: clean once green, the first result kept otherwise: PASS')
NODE

echo "==> checker freshness refuses a stale ancestor for integrate assets"
freshness_checkout_head=$(git rev-parse HEAD)
freshness_state="${test_tmp}/freshness-state.json"
freshness_integrate_asset="$fixture_asset_dir/gh-write-broker.sh"
printf '\n# freshness integrate-asset fixture\n' >>"$freshness_integrate_asset"
git add ai/skills/universal/integrate/assets/gh-write-broker.sh
git commit -q -m "test: advance an integrate asset fixture"
freshness_integrate_base=$(git rev-parse HEAD)
git checkout -q "$freshness_checkout_head"
head_sha=$freshness_checkout_head
write_defaults
printf '%s\n' "$freshness_integrate_base" >"${fixtures}/base-head"
set +e
freshness_out=$("$helper" reserve --state "$freshness_state" \
    --repo example/repo --pr 493 --head "$head_sha" --attempt 1 2>&1)
freshness_rc=$?
set -e
[ "$freshness_rc" -eq 19 ] ||
    fail "stale checker ancestor should exit 19, got $freshness_rc: $freshness_out"
[[ "$freshness_out" == *"checkout HEAD $freshness_checkout_head"* &&
    "$freshness_out" == *"PR base $freshness_integrate_base"* ]] ||
    fail "stale checker refusal did not name both SHAs: $freshness_out"
[[ "$freshness_out" == *"update this checkout to the PR base or newer (fetch and fast-forward)"* ]] ||
    fail "stale checker refusal did not name the workable update remedy: $freshness_out"
[ ! -e "$freshness_state" ] ||
    fail "stale checker checkout wrote a reservation before refusing"

echo "==> checker freshness covers the sibling dev-flow-support asset directory"
printf '\n# freshness support-asset fixture\n' >>"$fixture_support_assets/fixture-support.sh"
git add ai/skills/universal/dev-flow-support/assets/fixture-support.sh
git commit -q -m "test: advance a dev-flow-support asset fixture"
freshness_support_base=$(git rev-parse HEAD)
git checkout -q "$freshness_checkout_head"
head_sha=$freshness_checkout_head
write_defaults
printf '%s\n' "$freshness_support_base" >"${fixtures}/base-head"
set +e
freshness_out=$("$helper" reserve --state "$freshness_state" \
    --repo example/repo --pr 493 --head "$head_sha" --attempt 1 2>&1)
freshness_rc=$?
set -e
[ "$freshness_rc" -eq 19 ] ||
    fail "stale checker support-asset ancestor should exit 19, got $freshness_rc: $freshness_out"
[[ "$freshness_out" == *"checkout HEAD $freshness_checkout_head"* &&
    "$freshness_out" == *"PR base $freshness_support_base"* ]] ||
    fail "stale checker support-asset refusal did not name both SHAs: $freshness_out"

echo "==> checker freshness accepts asset bytes changed and then reverted"
git checkout -q -b freshness-revert "$freshness_checkout_head"
printf '\n# temporary asset change\n' >>"$fixture_asset_dir/gh-write-broker.sh"
git add ai/skills/universal/integrate/assets/gh-write-broker.sh
git commit -q -m "test: change asset before revert fixture"
git checkout -q "$freshness_checkout_head" -- ai/skills/universal/integrate/assets/gh-write-broker.sh
git commit -q -m "test: restore asset bytes fixture"
freshness_reverted_base=$(git rev-parse HEAD)
git checkout -q "$freshness_checkout_head"
head_sha=$freshness_checkout_head
write_defaults
printf '%s\n' "$freshness_reverted_base" >"${fixtures}/base-head"
rm -f "$freshness_state" "${freshness_state}.lock"
set +e
freshness_out=$("$helper" reserve --state "$freshness_state" \
    --repo example/repo --pr 493 --head "$head_sha" --attempt 1 2>&1)
freshness_rc=$?
set -e
[ "$freshness_rc" -eq 0 ] ||
    fail "change-then-revert asset bytes should be current, got $freshness_rc: $freshness_out"
jq -e '.phase == "reserved" and .head == $head' \
    --arg head "$head_sha" "$freshness_state" >/dev/null ||
    fail "change-then-revert checkout did not reserve successfully: $freshness_out"

echo "==> checker freshness ignores refs/replace when proving staleness"
git replace --graft "$freshness_integrate_base"
if git merge-base --is-ancestor "$freshness_checkout_head" "$freshness_integrate_base"; then
    fail "replacement-ref fixture did not hide the real ancestor relationship"
fi
head_sha=$freshness_checkout_head
write_defaults
printf '%s\n' "$freshness_integrate_base" >"${fixtures}/base-head"
rm -f "$freshness_state" "${freshness_state}.lock"
set +e
freshness_out=$("$helper" reserve --state "$freshness_state" \
    --repo example/repo --pr 493 --head "$head_sha" --attempt 1 2>&1)
freshness_rc=$?
set -e
[ "$freshness_rc" -eq 19 ] ||
    fail "replacement ref must not make a stale checkout pass, got $freshness_rc: $freshness_out"
git replace -d "$freshness_integrate_base" >/dev/null

echo "==> checker freshness treats info/grafts as indeterminate"
printf '%s %s\n' "$freshness_checkout_head" "$freshness_integrate_base" >.git/info/grafts
set +e
freshness_out=$("$helper" reserve --state "$freshness_state" \
    --repo example/repo --pr 493 --head "$head_sha" --attempt 1 2>&1)
freshness_rc=$?
set -e
rm -f .git/info/grafts
[ "$freshness_rc" -eq 2 ] && [[ "$freshness_out" == *"info/grafts"* ]] ||
    fail "grafted checkout should be indeterminate, got $freshness_rc: $freshness_out"

echo "==> checker freshness treats a shallow stale checkout as indeterminate"
freshness_shallow_source_branch=freshness-shallow-source
freshness_shallow_repo="${test_tmp}/freshness-shallow"
git branch "$freshness_shallow_source_branch" "$freshness_support_base"
git clone -q --depth 1 --branch "$freshness_shallow_source_branch" \
    "file://${test_repo}" "$freshness_shallow_repo"
git -C "$freshness_shallow_repo" fetch -q --depth 1 origin "$freshness_checkout_head"
git -C "$freshness_shallow_repo" checkout -q "$freshness_checkout_head"
[ "$(git -C "$freshness_shallow_repo" rev-parse --is-shallow-repository)" = true ] ||
    fail "shallow fixture is not reported as shallow"
head_sha=$freshness_checkout_head
write_defaults
printf '%s\n' "$freshness_support_base" >"${fixtures}/base-head"
freshness_shallow_helper="${freshness_shallow_repo}/ai/skills/universal/integrate/assets/check-codex-cloud-review.sh"
freshness_shallow_state="${test_tmp}/freshness-shallow-state.json"
set +e
freshness_out=$("$freshness_shallow_helper" reserve --state "$freshness_shallow_state" \
    --repo example/repo --pr 493 --head "$head_sha" --attempt 1 2>&1)
freshness_rc=$?
set -e
[ "$freshness_rc" -eq 2 ] && [[ "$freshness_out" == *"shallow"* ]] ||
    fail "shallow stale checkout should be indeterminate, got $freshness_rc: $freshness_out"
[ ! -e "$freshness_shallow_state" ] ||
    fail "shallow stale checkout wrote a reservation before refusing"

echo "==> checker freshness names the remedy for an unavailable base"
missing_base_sha=ffffffffffffffffffffffffffffffffffffffff
printf '%s\n' "$missing_base_sha" >"${fixtures}/base-head"
set +e
freshness_out=$("$helper" reserve --state "$freshness_state" \
    --repo example/repo --pr 493 --head "$head_sha" --attempt 1 2>&1)
freshness_rc=$?
set -e
[ "$freshness_rc" -eq 2 ] ||
    fail "unavailable checker base should exit 2, got $freshness_rc: $freshness_out"
[[ "$freshness_out" == *"asset freshness indeterminate"* &&
    "$freshness_out" == *"checkout HEAD $freshness_checkout_head"* &&
    "$freshness_out" == *"PR base $missing_base_sha"* &&
    "$freshness_out" == *"fetching the PR base from its base repository if it is unavailable locally"* ]] ||
    fail "unavailable checker base did not name the remedy and both SHAs: $freshness_out"

echo "==> checker accepts a diverged lane checkout when the base moved an asset"
git checkout -q -b freshness-lane "$freshness_checkout_head"
printf '\n# freshness diverged lane fixture\n' >>"$fixture_asset_dir/trusted-registry.sh"
git add ai/skills/universal/integrate/assets/trusted-registry.sh
git commit -q -m "test: advance diverged lane asset fixture"
freshness_diverged_head=$(git rev-parse HEAD)
if git merge-base --is-ancestor "$freshness_diverged_head" "$freshness_support_base"; then
    fail "diverged fixture HEAD unexpectedly is an ancestor of the PR base"
fi
head_sha=$freshness_diverged_head
write_defaults
printf '%s\n' "$freshness_support_base" >"${fixtures}/base-head"
rm -f "$freshness_state" "${freshness_state}.lock"
set +e
freshness_out=$("$helper" reserve --state "$freshness_state" \
    --repo example/repo --pr 493 --head "$head_sha" --attempt 1 2>&1)
freshness_rc=$?
set -e
[ "$freshness_rc" -eq 0 ] ||
    fail "diverged checker checkout should be accepted, got $freshness_rc: $freshness_out"
jq -e '.phase == "reserved" and .head == $head' \
    --arg head "$head_sha" "$freshness_state" >/dev/null ||
    fail "diverged checker checkout did not reserve successfully: $freshness_out"

echo "==> checker freshness accepts a current fixture checkout"
git checkout -q "$freshness_support_base"
rm -f "$freshness_state" "${freshness_state}.lock"
head_sha=$freshness_support_base
write_defaults
GIT_TRACE=1 "$helper" reserve --state "$freshness_state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 >"${test_tmp}/freshness-reserve.json" 2>&1
jq -e '.phase == "reserved" and .head == $head' \
    --arg head "$head_sha" <(tail -n 1 "${test_tmp}/freshness-reserve.json") >/dev/null ||
    fail "current checker checkout did not reserve successfully"

echo "==> a successful base-SHA read ignores GH_DEBUG stderr"
freshness_debug_state="${test_tmp}/freshness-debug-base.json"
head_sha=$freshness_support_base
write_defaults
printf '%s\n' "$freshness_support_base" >"${fixtures}/base-head"
GH_DEBUG=api "$helper" reserve --state "$freshness_debug_state" \
    --repo example/repo --pr 493 --head "$head_sha" --attempt 1 \
    >"${test_tmp}/freshness-debug-base.out" 2>&1 ||
    fail "successful base-SHA read with GH_DEBUG stderr should reserve successfully: $(cat "${test_tmp}/freshness-debug-base.out")"
jq -e '.phase == "reserved" and .head == $head' \
    --arg head "$head_sha" "$freshness_debug_state" >/dev/null ||
    fail "GH_DEBUG stderr contaminated the successful base-SHA read"

echo "==> check treats a failed base-SHA read as transient and proceeds on the next poll"
saved_state=$state
state="${test_tmp}/freshness-transient-check.json"
head_sha=$freshness_support_base
new_cycle
: >"${fixtures}/fail-base-read-once"
run_check "$request_time"
assert_status 16 transient-read
[[ "$check_out" == *"cannot read PR base SHA"* ]] ||
    fail "transient base-SHA read did not preserve its diagnostic: $check_out"
run_check "$request_time"
assert_status 11 pending

echo "==> check distinguishes permanent and transient base-SHA read failures"
for base_read_error in http404 http403 http403ratelimit http429 graphqlratelimit graphqlratelimitalready auth4 timeout124 http502 network; do
    new_cycle
    printf '%s\n' "$base_read_error" >"${fixtures}/base-read-error"
    : >"${fixtures}/fail-base-read-once"
    run_check "$request_time"
    case "$base_read_error" in
    http404 | http403 | auth4) expected_freshness_rc=2 ;;
    http403ratelimit | http429 | graphqlratelimit | graphqlratelimitalready | timeout124 | http502 | network) expected_freshness_rc=16 ;;
    esac
    [ "$check_rc" -eq "$expected_freshness_rc" ] ||
        fail "$base_read_error base-SHA failure should exit $expected_freshness_rc, got $check_rc: $check_out"
    case "$base_read_error" in
    http404)
        [[ "$check_out" == *"HTTP 404"* && "$check_out" == *"Could not resolve to a PullRequest"* ]] ||
            fail "404 base-SHA diagnostic lost its status: $check_out"
        ;;
    http403)
        [[ "$check_out" == *"HTTP 403"* && "$check_out" == *"Resource not accessible"* ]] ||
            fail "403 base-SHA diagnostic lost its status: $check_out"
        ;;
    http403ratelimit)
        [[ "$check_out" == *"HTTP 403"* && "$check_out" == *"secondary rate limit"* ]] ||
            fail "403 secondary-rate-limit diagnostic lost its status: $check_out"
        ;;
    http429)
        [[ "$check_out" == *"HTTP 429"* && "$check_out" == *"Too Many Requests"* ]] ||
            fail "429 base-SHA diagnostic lost its status: $check_out"
        ;;
    graphqlratelimit)
        [[ "$check_out" == *"API rate limit exceeded"* ]] ||
            fail "GraphQL rate-limit diagnostic lost its detail: $check_out"
        ;;
    graphqlratelimitalready)
        [[ "$check_out" == *"API rate limit already exceeded"* ]] ||
            fail "GraphQL already-exceeded rate-limit diagnostic lost its detail: $check_out"
        ;;
    auth4)
        [[ "$check_out" == *"gh exit 4"* && "$check_out" == *"gh auth login"* ]] ||
            fail "gh auth base-SHA diagnostic lost its exit status: $check_out"
        ;;
    timeout124)
        [[ "$check_out" == *"gh exit 124"* ]] ||
            fail "timeout base-SHA diagnostic lost its exit status: $check_out"
        ;;
    http502)
        [[ "$check_out" == *"HTTP 502"* && "$check_out" == *"Bad Gateway"* ]] ||
            fail "502 base-SHA diagnostic lost its status: $check_out"
        ;;
    network)
        [[ "$check_out" == *"connection refused"* ]] ||
            fail "network base-SHA diagnostic lost its connection detail: $check_out"
        ;;
    esac
done
rm -f "${fixtures}/base-read-error"

echo "==> a transient base-SHA read failure under reserve remains indeterminate"
freshness_reserve_failure_state="${test_tmp}/freshness-transient-reserve.json"
printf '%s\n' http502 >"${fixtures}/base-read-error"
: >"${fixtures}/fail-base-read-once"
set +e
freshness_reserve_failure_out=$("$helper" reserve \
    --state "$freshness_reserve_failure_state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 2>&1)
freshness_reserve_failure_rc=$?
set -e
[ "$freshness_reserve_failure_rc" -eq 2 ] ||
    fail "transient base-SHA failure under reserve should exit 2, got $freshness_reserve_failure_rc: $freshness_reserve_failure_out"
[ ! -e "$freshness_reserve_failure_state" ] ||
    fail "reserve wrote state after a transient base-SHA failure"
[[ "$freshness_reserve_failure_out" == *"HTTP 502"* ]] ||
    fail "reserve failure did not preserve the transient read diagnostic: $freshness_reserve_failure_out"
rm -f "${fixtures}/base-read-error"

echo "==> check keeps malformed base-SHA data indeterminate"
new_cycle
printf '%s\n' 'not-a-sha' >"${fixtures}/base-head"
run_check "$request_time"
[ "$check_rc" -eq 2 ] ||
    fail "malformed base-SHA data should remain exit 2, got $check_rc: $check_out"
[[ "$check_out" == *"asset freshness indeterminate"* &&
    "$check_out" == *"PR base SHA"*"is malformed"* ]] ||
    fail "malformed base-SHA data did not keep its indeterminate diagnostic: $check_out"
state=$saved_state

echo "==> stale checker check and carry refuse without changing state"
state="${test_tmp}/freshness-clean-cycle.json"
git checkout -q "$freshness_support_base"
head_sha=$freshness_support_base
write_defaults
jq --arg base "$freshness_support_base" '.base.sha = $base' \
    "${fixtures}/pr.json" >"${fixtures}/pr.next"
mv "${fixtures}/pr.next" "${fixtures}/pr.json"
rm -f "$state" "${state%.json}.spend.json"
"$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 >/dev/null
"$helper" attach --state "$state" --trigger-id "$trigger_id" >/dev/null
jq -cn \
    --argjson id "$actor_id" \
    --arg login "$actor_login" \
    '[[{id:9001,user:{id:$id,login:$login,type:"User"},
        content:"+1",created_at:"2026-07-31T08:00:00Z"}]]' \
    >"${fixtures}/reactions.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean

git checkout -q -b freshness-carry-target "$freshness_support_base"
printf '%s\n' 'freshness carry target' >freshness-target.txt
git add freshness-target.txt
git commit -q -m "test: create a later head for stale carry"
freshness_carry_head=$(git rev-parse HEAD)
head_sha=$freshness_carry_head
write_defaults
printf '%s\n' "$freshness_support_base" >"${fixtures}/base-head"
jq --arg base "$freshness_support_base" '.base.sha = $base' \
    "${fixtures}/pr.json" >"${fixtures}/pr.next"
mv "${fixtures}/pr.next" "${fixtures}/pr.json"
git checkout -q "$freshness_checkout_head"

check_state="${test_tmp}/freshness-check-stale.json"
carry_state="${test_tmp}/freshness-carry-stale.json"
cp "$state" "$check_state"
cp "$state" "$carry_state"
cp "$check_state" "${check_state}.before"
cp "$carry_state" "${carry_state}.before"
set +e
stale_check_out=$("$helper" check --state "$check_state" --actor-id "$actor_id" \
    --actor-login "$actor_login" 2>&1)
stale_check_rc=$?
stale_carry_out=$("$helper" carry --state "$carry_state" \
    --head "$freshness_carry_head" 2>&1)
stale_carry_rc=$?
set -e
[ "$stale_check_rc" -eq 19 ] && [ "$stale_carry_rc" -eq 19 ] ||
    fail "stale check/carry should both exit 19 (check=$stale_check_rc: $stale_check_out; carry=$stale_carry_rc: $stale_carry_out)"
cmp -s "$check_state" "${check_state}.before" ||
    fail "stale check changed its state file"
cmp -s "$carry_state" "${carry_state}.before" ||
    fail "stale carry changed its state file"
state=$saved_state

# The receipt boundary must authenticate an integrator's claimed terminal
# Codex result against a FRESH run of this real checker, not against caller
# supplied accepted JSON.  Reuse this suite's GitHub transport stub and actual
# reserve/attach/check state so these assertions cover the production parser,
# all review surfaces, and its current-head binding together.
echo "==> strict integrator receipts authenticate against the real checker state"
auth_validator="${repo_root}/ai/skills/universal/dev-flow-support/assets/validate-result-schemas.mjs"
auth_dir="${test_repo}/.git/dev-flow-v2/runs/run-1159-checker-auth"
mkdir -p "$auth_dir"
auth_ids="$auth_dir/known-ids.json"
auth_record="$auth_dir/run.json"
auth_policy="$auth_dir/policy.json"
auth_receipt="$auth_dir/receipt.json"
printf '[]\n' >"$auth_ids"
auth_run='run-1159-checker-auth'

# new_cycle calls write_defaults, which derives the PR/head fixture from this
# global. Its copied checker therefore needs the actual fixture checkout HEAD;
# the production checker’s different source-checkout anchor is set below.
head_sha="$(git -C "$test_repo" rev-parse HEAD)"
new_cycle 15
jq -cn --argjson id "$actor_id" --arg login "$actor_login" \
    '[[{id:9001,user:{id:$id,login:$login,type:"User"},
        content:"+1",created_at:"2026-07-31T08:00:00Z"}]]' \
    >"${fixtures}/reactions.pages.json"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean
jq --arg run "$auth_run" '.run_id = $run' "$state" >"${state}.with-run"
mv "${state}.with-run" "$state"
jq -n --arg run "$auth_run" \
    '{run_id:$run,pr_bindings:[{number:493,url:"https://github.com/example/repo/pull/493"}],interventions:[]}' \
    >"$auth_record"
# Receipt authentication consumes the same complete resolved projection the
# writer records. Build it through the production reader: hand-authoring only
# the two fields this assertion happens to inspect would bypass its full
# policy/tier contract and drift as that projection grows.
node "${repo_root}/ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs" resolve \
    --policy "${repo_root}/.devflow.toml" --registry "${repo_root}/agent-registry.json" \
    --taskfile-dir "${repo_root}" --json >"$auth_policy"
jq --arg run "$auth_run" --arg head "$head_sha" \
    --argjson cycle "$(cat "$state")" --argjson checked "$check_out" '
  .run = {run_id:$run,initiated_by:"human"}
  | .head = $head
  | .payload.integration_round = 1
  | .payload.codex_cycle = {
      head:$head,
      cycle:($cycle.charged_cycles + $cycle.exempt_cycles),
      charged:$cycle.charged_cycles,
      exempt:$cycle.exempt_cycles,
      attempt:$checked.attempt,
      trigger_comment_id:($cycle.trigger_comment_id | tostring),
      exit_code:0,
      accepted:$checked.accepted
    }
' "${repo_root}/ai/schemas/fixtures/result.integrator.schema/valid/verdict-clean.json" >"$auth_receipt"

# The writer retains the parent-owned reserve and attach observations as
# immutable rulings. Receipt admission must use this chain rather than timing
# a mutable checker file or requiring a check-suite timestamp.
mkdir -p "$auth_dir/rulings"
auth_reserve="$auth_dir/reserve.json"
jq '{schema:1,kind:"reserve",captured_at:"2026-07-31T08:00:00Z",previous_authority_digest:null,
     snapshot:(. | .phase="reserved" | .trigger_comment_id=null)}' "$state" >"$auth_reserve"
auth_reserve_digest="$(shasum -a 256 "$auth_reserve" | awk '{print $1}')"
mv "$auth_reserve" "$auth_dir/rulings/$auth_reserve_digest"
auth_attach="$auth_dir/attach.json"
jq --arg previous "$auth_reserve_digest" '{schema:1,kind:"attach",captured_at:"2026-07-31T08:01:00Z",
     previous_authority_digest:$previous,snapshot:.}' "$state" >"$auth_attach"
auth_attach_digest="$(shasum -a 256 "$auth_attach" | awk '{print $1}')"
mv "$auth_attach" "$auth_dir/rulings/$auth_attach_digest"
jq --arg reserve "integration-review-authority v1 reserve sha256=$auth_reserve_digest [ruling dev-flow-v2/runs/$auth_run/rulings/$auth_reserve_digest sha256=$auth_reserve_digest]" \
    --arg attach "integration-review-authority v1 attach sha256=$auth_attach_digest [ruling dev-flow-v2/runs/$auth_run/rulings/$auth_attach_digest sha256=$auth_attach_digest]" \
    '.interventions=[{kind:"other",at:"2026-07-31T08:00:00Z",note:$reserve},{kind:"other",at:"2026-07-31T08:01:00Z",note:$attach}]' \
    "$auth_record" >"$auth_dir/run.next.json"
mv "$auth_dir/run.next.json" "$auth_record"

# Asset freshness resolves the physical checker checkout, independently of
# --codex-repo-dir. The validator invokes the production checker, so use that
# checkout's real HEAD while authenticating this hermetic cycle.
git -C "$repo_root" rev-parse HEAD >"${fixtures}/base-head"

auth_validate() {
    auth_state="${2:-$state}"
    # The checker fixture frequently replaces top-level comment pages for the
    # assertion it is about to make.  GitHub history still contains the
    # original trusted trigger, which receipt authentication must see while it
    # reconstructs the window.  Retain it without changing any fixture's
    # bot-evidence page or its intended assertion.
    jq --argjson trigger "$(cat "${fixtures}/trigger.json")" '
      if any(.[][]?; .id == $trigger.id) then . else [[$trigger]] + . end
    ' "${fixtures}/comments.pages.json" >"${fixtures}/comments.pages.next.json"
    mv "${fixtures}/comments.pages.next.json" "${fixtures}/comments.pages.json"
    set +e
    auth_out="$(node "$auth_validator" integrator "$1" --receipt \
        --run-id "$auth_run" --initiated-by human --known-ids "$auth_ids" \
        --integrator-record "$auth_record" --codex-state "$auth_state" \
        --codex-repo-dir "$test_repo" 2>&1)"
    auth_rc=$?
    set -e
}

# Finder-null legacy state is authenticated against the current trusted
# profile, so seed its real registry before the genuine default assertion.
base64 <"${repo_root}/agent-registry.json" >"${fixtures}/registry.b64"
# The authority capture, not suite timestamps, binds this cycle to its request.
jq -cn --argjson trigger "$(cat "${fixtures}/trigger.json")" '[[$trigger]]' \
    >"${fixtures}/comments.pages.json"
auth_validate "$auth_receipt"
[ "$auth_rc" -eq 0 ] || fail "authentic clean receipt was rejected: $auth_out"

# An initial legacy origin has no capture, but its conservative first-trigger
# boundary is still the one a first carry must replay.  A late unbound badge
# therefore remains a live finding; a mutable state cannot raise that boundary
# to hide it before the carry proof is re-derived.
jq -cn --argjson id "$actor_id" --arg login "$actor_login" \
    '[[{id:899,user:{id:$id,login:$login,type:"Bot"},created_at:"2026-07-31T08:01:00Z",
        body:"**P1** Legacy origin unbound finding"}]]' >"${fixtures}/comments.pages.json"
auth_validate "$auth_receipt"
[ "$auth_rc" -eq 1 ] && grep -Fq 'does not match the live checker process exit' <<<"$auth_out" ||
    fail "legacy conservative controls hid a late unbound badge: $auth_out"
printf '%s\n' '[[]]' >"${fixtures}/comments.pages.json"

# The live exact trigger alone is insufficient: a writable state must not be
# able to raise the first-trigger boundary and hide an older unbound review.
jq '.first_trigger_comment_id = "999999999"' "$state" >"$auth_dir/old-first-trigger-state.json"
auth_validate "$auth_receipt" "$auth_dir/old-first-trigger-state.json"
[ "$auth_rc" -eq 0 ] || fail "owner capture should ignore a mutable first-trigger floor: $auth_out"

jq '.payload.codex_cycle.accepted.id = "999999999"' "$auth_receipt" >"$auth_dir/accepted-id.json"
auth_validate "$auth_dir/accepted-id.json"
[ "$auth_rc" -eq 1 ] && grep -Fq 'does not match the freshly checked accepted evidence' <<<"$auth_out" ||
    fail "altered accepted ID was not refused by the fresh checker: $auth_out"

jq '.payload.codex_cycle.charged = 9' "$auth_receipt" >"$auth_dir/counters.json"
auth_validate "$auth_dir/counters.json"
[ "$auth_rc" -eq 1 ] && grep -Fq 'counters do not match checker state' <<<"$auth_out" ||
    fail "altered checker counters were not refused: $auth_out"

jq '.pr_bindings[0].number = 494' "$auth_record" >"$auth_dir/wrong-pr.json"
mv "$auth_dir/wrong-pr.json" "$auth_record"
auth_validate "$auth_receipt"
[ "$auth_rc" -eq 1 ] && grep -Fq 'trusted PR binding' <<<"$auth_out" ||
    fail "wrong trusted PR binding was not refused: $auth_out"
jq -n --arg run "$auth_run" \
    '{run_id:$run,pr_bindings:[{number:493,url:"https://github.com/example/repo/pull/493"}]}' \
    >"$auth_record"

# Legacy finder-null state is valid only while the trusted Codex profile
# remains byte-for-byte the checker’s fixed defaults. The actor may remain
# real while a narrowed terminal-surface set changes the evidence meaning.
jq '(.finders[] | select(.slug == "codex-cloud") | .collection.terminal_signals.surfaces) = ["review"]' \
    "${repo_root}/agent-registry.json" | base64 >"${fixtures}/registry.b64"
auth_validate "$auth_receipt"
[ "$auth_rc" -eq 1 ] && grep -Fq 'legacy checker defaults do not exactly match the trusted codex-cloud registry profile' <<<"$auth_out" ||
    fail "legacy null finder accepted a changed same-actor trusted profile: $auth_out"
base64 <"${repo_root}/agent-registry.json" >"${fixtures}/registry.b64"

# Every cycle requires the fixed Codex identity and both comment and review
# terminal surfaces. Construct the declared finder with the actual reserve
# path, so its profile exactly matches the altered trusted registry; this
# exercises the common condition rather than the declared-profile mismatch.
cp "$state" "$auth_dir/legacy-profile-state.json"
jq '(.finders[] | select(.slug == "codex-cloud") | .collection.terminal_signals.surfaces) = ["reaction", "review"]' \
    "${repo_root}/agent-registry.json" | base64 >"${fixtures}/registry.b64"
rm -f "$state" "${state%.json}.spend.json"
# This reserve uses the copied fixture checker, then validation switches back.
git -C "$test_repo" rev-parse HEAD >"${fixtures}/base-head"
"$helper" reserve --state "$state" --repo example/repo --pr 493 \
    --head "$head_sha" --attempt 1 --finder codex-cloud --timeout-min 15 --run-id "$auth_run" >/dev/null
jq --arg reserved "$request_time" '.reserved_at = $reserved' "$state" >"${state}.next"
mv "${state}.next" "$state"
"$helper" attach --state "$state" --trigger-id "$trigger_id" >/dev/null
git -C "$repo_root" rev-parse HEAD >"${fixtures}/base-head"
auth_validate "$auth_receipt"
[ "$auth_rc" -eq 1 ] && grep -Fq 'trusted codex-cloud registry profile must require the fixed Codex actor and comment/review terminal surfaces' <<<"$auth_out" ||
    fail "declared finder accepted a trusted profile without the comment surface: $auth_out"
cp "$auth_dir/legacy-profile-state.json" "$state"
base64 <"${repo_root}/agent-registry.json" >"${fixtures}/registry.b64"

# Registry-reserved cycles must keep the exact trusted actor and surface
# profile. A state that substitutes a different actor or terminal surface is
# refused before it can reinterpret the review evidence.
jq '.finder = {
      slug:"codex-cloud", actor_id:"5150", actor_login:"impostor",
      trigger_mechanism:"review-comment", trigger_body:"@codex review",
      reviewer_login:"impostor", surfaces:["reaction"],
      head_binding:"reviewed-commit-line", verdict_mode:"clean-sentence",
      clean_verdict:"clean", actionable_pattern:"P[0-9]+",
      severity_marker:"P", metadata_line:"Reviewed commit:",
      about_summary:"About Codex", heading:"Codex Review",
      carrier_sentence:"clean", success_reaction:"+1",
      pending_reaction:"eyes"
    }' "$state" >"$auth_dir/tampered-profile-state.json"
auth_validate "$auth_receipt" "$auth_dir/tampered-profile-state.json"
[ "$auth_rc" -eq 1 ] && grep -Fq 'does not exactly match the trusted codex-cloud registry profile' <<<"$auth_out" ||
    fail "tampered finder actor/surfaces were not refused: $auth_out"

# The validator snapshots state before invoking the checker. The background
# replacement waits until the child checker has entered its freshness read,
# which is necessarily after the validator opened the original state path.
# The replacement would make a non-snapshot checker accept reaction 9002 under
# a forged finder while retaining the original cycle's counters and binding.
cp "$state" "$auth_dir/legacy-state.json"
jq '.finder = {
      slug:"codex-cloud", actor_id:"5150", actor_login:"impostor",
      trigger_mechanism:"review-comment", trigger_body:"@codex review",
      reviewer_login:"impostor", surfaces:["reaction"],
      head_binding:"reviewed-commit-line", verdict_mode:"clean-sentence",
      clean_verdict:"clean", actionable_pattern:"P[0-9]+",
      severity_marker:"P", metadata_line:"Reviewed commit:",
      about_summary:"About Codex", heading:"Codex Review",
      carrier_sentence:"clean", success_reaction:"+1",
      pending_reaction:"eyes"
    }' "$state" >"$auth_dir/replacement-state.json"
jq -cn --argjson trusted "$actor_id" --arg trusted_login "$actor_login" \
    --argjson impostor "$outsider_id" '
      [[{id:9001,user:{id:$trusted,login:$trusted_login,type:"Bot"},content:"+1",created_at:"2026-07-31T08:00:00Z"},
        {id:9002,user:{id:$impostor,login:"impostor",type:"User"},content:"+1",created_at:"2026-07-31T08:00:00Z"}]]' \
    >"${fixtures}/reactions.pages.json"
jq '.payload.codex_cycle.accepted.id = "9002"' "$auth_receipt" >"$auth_dir/replaced-state-receipt.json"
: >"$log"
: >"${fixtures}/slow-pr"
printf '%s\n' 1 >"${fixtures}/slow-sec"
(
    for _ in $(seq 1 200); do
        if grep -Fq 'pr view 493' "$log"; then
            cp "$auth_dir/replacement-state.json" "${state}.replacement"
            mv "${state}.replacement" "$state"
            exit 0
        fi
        sleep 0.01
    done
    exit 1
) &
auth_race_pid=$!
auth_validate "$auth_dir/replaced-state-receipt.json"
wait "$auth_race_pid" || fail 'state replacement did not observe the checker freshness read'
rm -f "${fixtures}/slow-pr" "${fixtures}/slow-sec"
[ "$auth_rc" -eq 1 ] && grep -Fq 'does not match the freshly checked accepted evidence' <<<"$auth_out" ||
    fail "state replacement mixed checker generations instead of using its snapshot: $auth_out"
cp "$auth_dir/legacy-state.json" "$state"

# A later same-head finding invalidates an earlier clean observation. The
# receipt still claims the old clean exit, but the actual checker now returns
# findings against the exact same state and head.
jq -cn --argjson id "$actor_id" --arg login "$actor_login" --arg head "$head_sha" \
    '[[{id:9010,user:{id:$id,login:$login,type:"Bot"},
        created_at:"2026-07-31T08:01:00Z",
        body:("**P1** Same-head finding\\n\\n**Reviewed commit:** `" + ($head[0:10]) + "`")}]]' \
    >"${fixtures}/comments.pages.json"
auth_validate "$auth_receipt"
[ "$auth_rc" -eq 1 ] && grep -Fq 'does not match the live checker process exit' <<<"$auth_out" ||
    fail "a late same-head finding did not invalidate the clean receipt: $auth_out"
printf '%s\n' '[[]]' >"${fixtures}/comments.pages.json"

echo "==> receipt authentication accepts only independently retained non-thread settlements"
# `settle` is the supported checker-state writer.  Its local entry is useful
# only after the immutable integration pass records the same source/body and
# the retained orchestration record documents the matching disposition.  This
# keeps the regression on the real checker with its stubbed GitHub transport;
# it does not manufacture a state entry by editing JSON.
new_cycle 15
base64 <"${repo_root}/agent-registry.json" >"${fixtures}/registry.b64"
write_badged_comment 77
run_check '2026-07-31T08:01:00Z'
assert_status 10 findings
run_settle --surface comment --id 77 --disposition declined --note "declined in the retained adjudication"
[ "$settle_rc" -eq 0 ] || fail "the supported settlement writer refused the authentication fixture: $settle_out"
run_check '2026-07-31T08:01:00Z'
assert_status 0 clean
jq --arg run "$auth_run" '.run_id = $run' "$state" >"${state}.with-run"
mv "${state}.with-run" "$state"
# Rebuild the owner captures for this new settlement cycle.  Earlier tests
# deliberately exercise legacy finder-null admission, but receipt settlement
# must use the CURRENT retained controls so a mutable state cannot supply its
# own counters, request origin, or carry provenance.
auth_settle_reserve="$auth_dir/settlement-reserve.json"
jq '{schema:1,kind:"reserve",captured_at:"2026-07-31T08:00:00Z",previous_authority_digest:null,
     snapshot:(. | .phase="reserved" | .trigger_comment_id=null)}' "$state" >"$auth_settle_reserve"
auth_settle_reserve_digest="$(shasum -a 256 "$auth_settle_reserve" | awk '{print $1}')"
mv "$auth_settle_reserve" "$auth_dir/rulings/$auth_settle_reserve_digest"
auth_settle_attach="$auth_dir/settlement-attach.json"
jq --arg previous "$auth_settle_reserve_digest" '{schema:1,kind:"attach",captured_at:"2026-07-31T08:01:00Z",
     previous_authority_digest:$previous,snapshot:.}' "$state" >"$auth_settle_attach"
auth_settle_attach_digest="$(shasum -a 256 "$auth_settle_attach" | awk '{print $1}')"
mv "$auth_settle_attach" "$auth_dir/rulings/$auth_settle_attach_digest"
jq -n --arg run "$auth_run" \
    --arg reserve "integration-review-authority v1 reserve sha256=$auth_settle_reserve_digest [ruling dev-flow-v2/runs/$auth_run/rulings/$auth_settle_reserve_digest sha256=$auth_settle_reserve_digest]" \
    --arg attach "integration-review-authority v1 attach sha256=$auth_settle_attach_digest [ruling dev-flow-v2/runs/$auth_run/rulings/$auth_settle_attach_digest sha256=$auth_settle_attach_digest]" \
    '{run_id:$run,receipts:[{kind:"pass",file:"integration-r1-integrator"}],settlements:[],pr_bindings:[{number:493,url:"https://github.com/example/repo/pull/493"}],interventions:[{kind:"other",at:"2026-07-31T08:00:00Z",note:$reserve},{kind:"other",at:"2026-07-31T08:01:00Z",note:$attach}]}' \
    >"$auth_dir/settlement-record.json"
cp "$auth_dir/settlement-record.json" "$auth_record"
mkdir -p "$auth_dir/passes" "$auth_dir/adjudications"
jq -n --arg run "$auth_run" --arg head "$head_sha" --arg body "$(jq -r '.body' "${fixtures}/comment-77.json")" \
    '{schema:2,role:"integrator",status:"completed",head:$head,run:{run_id:$run,initiated_by:"human"},payload:{findings:[{id:"integration-r1-codex-cloud-1",body:$body,source_id:"77"}]}}' \
    >"$auth_dir/passes/integration-r1-integrator.json"
jq -n --arg run "$auth_run" \
    --arg head "$head_sha" \
    '{schema:2,run_id:$run,stage:"integration",round:1,reviewed_head:$head,adjudications:[{finding_id:"integration-r1-codex-cloud-1",disposition:"decline"}]}' \
    >"$auth_dir/adjudications/integration-r1.json"
jq --arg run "$auth_run" --arg head "$head_sha" --argjson cycle "$(cat "$state")" --argjson checked "$check_out" '
  .run = {run_id:$run,initiated_by:"human"}
  | .head = $head
  | .payload.integration_round = 1
  | .payload.codex_cycle = {
      head:$head,
      cycle:($cycle.charged_cycles + $cycle.exempt_cycles),
      charged:$cycle.charged_cycles,
      exempt:$cycle.exempt_cycles,
      attempt:$checked.attempt,
      trigger_comment_id:($cycle.trigger_comment_id | tostring),
      exit_code:0,
      accepted:$checked.accepted
    }
' "${repo_root}/ai/schemas/fixtures/result.integrator.schema/valid/verdict-clean.json" >"$auth_receipt"
git -C "$repo_root" rev-parse HEAD >"${fixtures}/base-head"

# Removing the retained authority leaves the exact same live settlement and
# source finding.  The checker must surface it again rather than letting the
# caller-writable state decide that it is declined.
jq 'del(.receipts)' "$auth_record" >"$auth_dir/forged-record.json"
mv "$auth_dir/forged-record.json" "$auth_record"
auth_validate "$auth_receipt"
[ "$auth_rc" -eq 1 ] && grep -Fq 'does not match the live checker process exit' <<<"$auth_out" ||
    fail "a forged local settlement was accepted without retained authority: $auth_out"

# The same supported settlement is accepted when its receipted source and
# adjudication are retained independently of checker state.
cp "$auth_dir/settlement-record.json" "$auth_record"
auth_validate "$auth_receipt"
[ "$auth_rc" -eq 0 ] || fail "a receipted/adjudicated settlement was rejected: $auth_out"

# The matching file name alone is not authority: its stage, round and reviewed
# head must bind it to the exact receipted integration pass.
for field in stage round reviewed_head; do
    case "$field" in
    stage) jq '.stage = "review"' "$auth_dir/adjudications/integration-r1.json" ;;
    round) jq '.round = 2' "$auth_dir/adjudications/integration-r1.json" ;;
    reviewed_head) jq '.reviewed_head = "0000000000000000000000000000000000000000"' "$auth_dir/adjudications/integration-r1.json" ;;
    esac >"$auth_dir/adjudications/integration-r1.next.json"
    mv "$auth_dir/adjudications/integration-r1.next.json" "$auth_dir/adjudications/integration-r1.json"
    auth_validate "$auth_receipt"
    [ "$auth_rc" -eq 1 ] && grep -Fq 'does not match the live checker process exit' <<<"$auth_out" ||
        fail "a $field-mismatched adjudication was accepted: $auth_out"
    jq -n --arg run "$auth_run" --arg head "$head_sha" \
        '{schema:2,run_id:$run,stage:"integration",round:1,reviewed_head:$head,adjudications:[{finding_id:"integration-r1-codex-cloud-1",disposition:"decline"}]}' \
        >"$auth_dir/adjudications/integration-r1.json"
done

# A source edited after its pass is a different finding.  Re-settle it through
# the supported writer so the live fingerprint is current, then prove the old
# retained body cannot authorize the new checker-state entry.
jq '.body += "\n\nEdited after adjudication" | .updated_at = "2026-07-31T08:00:45Z"' \
    "${fixtures}/comment-77.json" >"${fixtures}/comment-77.next"
mv "${fixtures}/comment-77.next" "${fixtures}/comment-77.json"
jq -c '[[.]]' "${fixtures}/comment-77.json" >"${fixtures}/comments.pages.json"
git -C "$test_repo" rev-parse HEAD >"${fixtures}/base-head"
run_settle --surface comment --id 77 --disposition declined --note "new text needs independent adjudication"
[ "$settle_rc" -eq 0 ] || fail "the supported writer could not settle the edited fixture: $settle_out"
git -C "$repo_root" rev-parse HEAD >"${fixtures}/base-head"
auth_validate "$auth_receipt"
[ "$auth_rc" -eq 1 ] && grep -Fq 'does not match the live checker process exit' <<<"$auth_out" ||
    fail "an edited source was accepted by an old retained pass: $auth_out"

echo "==> real-checker receipt authentication refuses altered accepted IDs, counters, PR bindings and late findings"

# Receipt admission reads the current CI-settled split, while request controls
# remain the owner snapshot captured before CI completed.  Exercise both a
# direct with-push cycle and after-ci-first after remediation (also with-push).
auth_ci_split_case() {
    local trigger="$1" remediation="$2" label="$3" reserve digest attach_digest
    base64 <"${repo_root}/agent-registry.json" >"${fixtures}/registry.b64"
    ci_cycle "$trigger" 4 "$remediation" "$auth_run" 15
    base64 <"${repo_root}/agent-registry.json" >"${fixtures}/registry.b64"
    git -C "$test_repo" rev-parse HEAD >"${fixtures}/base-head"
    reserve="$auth_dir/ci-${label}-reserve.json"
    jq '{schema:1,kind:"reserve",captured_at:"2026-07-31T08:00:00Z",previous_authority_digest:null,snapshot:(. | .phase="reserved" | .trigger_comment_id=null)}' "$state" >"$reserve"
    digest="$(shasum -a 256 "$reserve" | awk '{print $1}')"
    mv "$reserve" "$auth_dir/rulings/$digest"
    jq --arg previous "$digest" '{schema:1,kind:"attach",captured_at:"2026-07-31T08:01:00Z",previous_authority_digest:$previous,snapshot:.}' "$state" >"$auth_dir/ci-${label}-attach.json"
    attach_digest="$(shasum -a 256 "$auth_dir/ci-${label}-attach.json" | awk '{print $1}')"
    mv "$auth_dir/ci-${label}-attach.json" "$auth_dir/rulings/$attach_digest"
    jq -n --arg run "$auth_run" --arg r "integration-review-authority v1 reserve sha256=$digest [ruling dev-flow-v2/runs/$auth_run/rulings/$digest sha256=$digest]" --arg a "integration-review-authority v1 attach sha256=$attach_digest [ruling dev-flow-v2/runs/$auth_run/rulings/$attach_digest sha256=$attach_digest]" '{run_id:$run,pr_bindings:[{number:493,url:"https://github.com/example/repo/pull/493"}],interventions:[{kind:"other",note:$r},{kind:"other",note:$a}]}' >"$auth_record"
    ci_runs "$ci_failed"
    run_ci_check "$auth_run"
    git -C "$repo_root" rev-parse HEAD >"${fixtures}/base-head"
    jq --arg run "$auth_run" --arg head "$head_sha" --argjson cycle "$(cat "$state")" --argjson checked "$check_out" '.run={run_id:$run,initiated_by:"human"}|.head=$head|.payload.integration_round=1|.payload.codex_cycle={head:$head,cycle:($cycle.charged_cycles+$cycle.exempt_cycles),charged:$cycle.charged_cycles,exempt:$cycle.exempt_cycles,attempt:$checked.attempt,trigger_comment_id:($cycle.trigger_comment_id|tostring),exit_code:0,accepted:$checked.accepted}' "${repo_root}/ai/schemas/fixtures/result.integrator.schema/valid/verdict-clean.json" >"$auth_receipt"
    jq '.payload.verdict="findings" | .payload.findings=[{id:"integration-r1-ci-1",body:"required CI failed",source_id:"ci-11"}] | .payload.checks[0].bucket="fail"' "$auth_receipt" >"${auth_receipt}.next" && mv "${auth_receipt}.next" "$auth_receipt"
    auth_validate "$auth_receipt"
    [ "$auth_rc" -eq 0 ] || fail "$label: CI-failed truthful 0/1 receipt was rejected: $auth_out"
    jq '.payload.codex_cycle.charged=1|.payload.codex_cycle.exempt=0' "$auth_receipt" >"$auth_dir/ci-${label}-forged.json"
    auth_validate "$auth_dir/ci-${label}-forged.json"
    [ "$auth_rc" -eq 1 ] && grep -Fq 'counters do not match checker state' <<<"$auth_out" || fail "$label: forged frozen split was accepted"
    git -C "$test_repo" rev-parse HEAD >"${fixtures}/base-head"
    ci_runs "$(ci_run 11 7 completed success '.run_attempt=2')"
    run_ci_check "$auth_run"
    git -C "$repo_root" rev-parse HEAD >"${fixtures}/base-head"
    auth_validate "$auth_receipt"
    [ "$auth_rc" -eq 1 ] || fail "$label: stale exempt split survived green rerun"
    jq --arg run "$auth_run" --arg head "$head_sha" --argjson cycle "$(cat "$state")" --argjson checked "$check_out" '.run={run_id:$run,initiated_by:"human"}|.head=$head|.payload.integration_round=1|.payload.codex_cycle={head:$head,cycle:($cycle.charged_cycles+$cycle.exempt_cycles),charged:$cycle.charged_cycles,exempt:$cycle.exempt_cycles,attempt:$checked.attempt,trigger_comment_id:($cycle.trigger_comment_id|tostring),exit_code:0,accepted:$checked.accepted}' "${repo_root}/ai/schemas/fixtures/result.integrator.schema/valid/verdict-clean.json" >"$auth_receipt"
    auth_validate "$auth_receipt"
    [ "$auth_rc" -eq 0 ] || fail "$label: truthful green 1/0 receipt was rejected: $auth_out"
}
auth_ci_split_case with-push '' with-push
auth_ci_split_case after-ci-first 1 after-ci-first-remediation

# harmon-devkit#1927: Greptile answers a clean run with one top-level summary
# comment and no review. Under the registry's `commit-link` head binding that
# comment completes the cycle only when it carries the marker line, links
# exactly the cycle head, and was created or last edited after the trigger.
# The comment body is the #2015-shaped fixture beside the review fixture.
greptile_id=165735046
greptile_login='greptile-apps[bot]'
greptile_fixture="${repo_root}/ai/schemas/fixtures/finder-normalization/greptile/summary-comment.json"
greptile_summary_id="$(jq -r .id "$greptile_fixture")"
greptile_cycle() {
    write_defaults
    base64 <"${repo_root}/agent-registry.json" >"${fixtures}/registry.b64"
    jq -cn --argjson id "$greptile_id" --arg login "$greptile_login" \
        '{id:$id,login:$login,type:"Bot"}' >"${fixtures}/actor.json"
    jq '.body = "@greptileai"' "${fixtures}/trigger.json" >"${fixtures}/trigger.json.next"
    mv "${fixtures}/trigger.json.next" "${fixtures}/trigger.json"
    rm -f "$state" "${state%.json}.spend.json"
    "$helper" reserve --state "$state" --repo example/repo --pr 493 \
        --head "$head_sha" --attempt 1 --finder greptile >/dev/null
    jq --arg reserved "$request_time" '.reserved_at = $reserved' "$state" >"${state}.next"
    mv "${state}.next" "$state"
    "$helper" attach --state "$state" --trigger-id "$trigger_id" >/dev/null
    jq -e '.finder.slug == "greptile" and .finder.head_binding == "commit-link" and
           (.finder.surfaces | index("comment") != null)' "$state" >/dev/null ||
        fail "greptile cycle did not persist the commit-link profile: $(cat "$state")"
}
# $1 created_at, $2 updated_at, $3 jq filter applied to the fixture body.
greptile_summary() {
    jq -c --arg head "$head_sha" --arg created "$1" --arg updated "$2" "
        .created_at = \$created | .updated_at = \$updated |
        .issue_url = \"https://api.github.com/repos/example/repo/issues/493\" |
        .body |= (gsub(\"evanharmon1/harmon-init/commit/[0-9a-f]{40}\";
                       \"example/repo/commit/\" + \$head) | $3)
      " "$greptile_fixture"
}
greptile_inline() {
    jq -cn --argjson id "$greptile_id" --arg login "$greptile_login" --arg head "$head_sha" '
      {id:9601,user:{id:$id,login:$login},original_commit_id:$head,commit_id:$head,
       path:"scripts/x.sh",line:3,pull_request_review_id:9600,
       created_at:"2026-07-31T08:01:00Z",updated_at:"2026-07-31T08:01:00Z",
       body:"The fallback swallows the parse error."}'
}

echo "==> 1927: a #2015-shaped Greptile summary edited after the trigger on the current head is clean"
greptile_cycle
printf '[[%s]]\n' "$(greptile_summary 2026-07-31T07:58:00Z 2026-07-31T08:02:00Z .)" \
    >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:03:00Z'
assert_status 0 clean
assert_accepted comment "$greptile_summary_id"

echo "==> 1927: a summary first posted after the trigger is clean"
greptile_cycle
printf '[[%s]]\n' "$(greptile_summary 2026-07-31T08:01:00Z 2026-07-31T08:01:00Z .)" \
    >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:03:00Z'
assert_status 0 clean

for greptile_case in older-head incidental-path abbreviated-carrier label-link no-carrier two-carriers other-repo not-since-trigger same-second-edited no-marker short-link foreign-actor; do
    echo "==> 1927: a summary that is not this cycle's answer is not terminal ($greptile_case)"
    greptile_cycle
    case "$greptile_case" in
    older-head) summary="$(greptile_summary 2026-07-31T07:58:00Z 2026-07-31T08:02:00Z \
        'gsub("commit/[0-9a-f]{40}"; "commit/eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee")')" ;;
    # Challenge rounds 1-2 (P1): the carrier names an older head and the
    # current head appears only elsewhere in the body, so nothing binds it.
    incidental-path) summary="$(greptile_summary 2026-07-31T07:58:00Z 2026-07-31T08:02:00Z \
        'gsub("commit/[0-9a-f]{40}"; "commit/eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee") +
         "\nExample route: /commit/'"$head_sha"' and [head](https://github.com/example/repo/commit/'"$head_sha"')"')" ;;
    abbreviated-carrier) summary="$(greptile_summary 2026-07-31T07:58:00Z 2026-07-31T08:02:00Z \
        'gsub("commit/(?<s>[0-9a-f]{7})[0-9a-f]{33}"; "commit/\(.s)") +
         "\n[head](https://github.com/example/repo/commit/'"$head_sha"')"')" ;;
    # Challenge round 3 (P2): the link label embeds a head link while the
    # real destination names another commit -- ambiguous, so not terminal.
    label-link) summary="$(greptile_summary 2026-07-31T07:58:00Z 2026-07-31T08:02:00Z \
        'sub("\\[\"Merge branch"; "[\"x](https://github.com/example/repo/commit/'"$head_sha"') Merge branch") |
         gsub("example/repo/commit/'"$head_sha"'\\)(?<t> ·)"; "example/repo/commit/eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee)\(.t)")')" ;;
    no-carrier) summary="$(greptile_summary 2026-07-31T07:58:00Z 2026-07-31T08:02:00Z \
        'gsub("Last reviewed commit:"; "Reviewed:")')" ;;
    two-carriers) summary="$(greptile_summary 2026-07-31T07:58:00Z 2026-07-31T08:02:00Z \
        '. + "\nLast reviewed commit: [old](https://github.com/example/repo/commit/eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee)"')" ;;
    other-repo) summary="$(greptile_summary 2026-07-31T07:58:00Z 2026-07-31T08:02:00Z \
        'gsub("example/repo/commit/"; "someone/else/commit/")')" ;;
    # Challenge round 1 (P2): an edited comment touched in the trigger's own
    # second has no ordering proof against the trigger.
    same-second-edited) summary="$(greptile_summary 2026-07-31T07:58:00Z "$request_time" . |
        jq -c '.id = 999999999999')" ;;
    not-since-trigger) summary="$(greptile_summary 2026-07-31T07:50:00Z 2026-07-31T07:59:00Z .)" ;;
    no-marker) summary="$(greptile_summary 2026-07-31T07:58:00Z 2026-07-31T08:02:00Z \
        'sub("<!-- greptile_summary -->"; "")')" ;;
    short-link) summary="$(greptile_summary 2026-07-31T07:58:00Z 2026-07-31T08:02:00Z \
        'gsub("commit/(?<s>[0-9a-f]{7})[0-9a-f]{33}"; "commit/\(.s)")')" ;;
    foreign-actor) summary="$(greptile_summary 2026-07-31T07:58:00Z 2026-07-31T08:02:00Z . |
        jq -c --argjson o "$outsider_id" '.user = {id:$o,login:"outsider",type:"User"}')" ;;
    esac
    printf '[[%s]]\n' "$summary" >"${fixtures}/comments.pages.json"
    run_check '2026-07-31T08:03:00Z'
    assert_status 11 pending
done

echo "==> 1927: a never-edited summary posted in the trigger's own second is ordered by comment id"
greptile_cycle
printf '[[%s]]\n' "$(greptile_summary "$request_time" "$request_time" . | jq -c '.id = 999999999999')" \
    >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:03:00Z'
assert_status 0 clean
assert_accepted comment 999999999999

echo "==> 1927: a stale summary still times out the attempt rather than passing"
greptile_cycle
printf '[[%s]]\n' "$(greptile_summary 2026-07-31T07:50:00Z 2026-07-31T07:59:00Z .)" \
    >"${fixtures}/comments.pages.json"
run_check '2026-07-31T08:16:00Z'
assert_status 12 retry

echo "==> 1927: an unanswered current-head Greptile inline comment is a finding even beside a clean summary"
greptile_cycle
printf '[[%s]]\n' "$(greptile_summary 2026-07-31T07:58:00Z 2026-07-31T08:02:00Z .)" \
    >"${fixtures}/comments.pages.json"
printf '[[%s]]\n' "$(greptile_inline)" >"${fixtures}/inline.pages.json"
jq -cn --argjson id "$greptile_id" --arg login "$greptile_login" --arg head "$head_sha" \
    '[[{id:9600,user:{id:$id,login:$login},commit_id:$head,state:"COMMENTED",
        submitted_at:"2026-07-31T08:01:00Z",body:"Greptile found 1 issue."}]]' \
    >"${fixtures}/reviews.pages.json"
run_check '2026-07-31T08:03:00Z'
assert_status 10 findings

echo "==> 1927: the review path still completes a Greptile cycle with no summary comment"
greptile_cycle
jq -cn --argjson id "$greptile_id" --arg login "$greptile_login" --arg head "$head_sha" \
    '[[{id:9700,user:{id:$id,login:$login},commit_id:$head,state:"COMMENTED",
        submitted_at:"2026-07-31T08:01:00Z",body:"No issues found."}]]' \
    >"${fixtures}/reviews.pages.json"
run_check '2026-07-31T08:03:00Z'
assert_status 0 clean
assert_accepted review 9700

# Last line on purpose: every case above must have run for this to print.
echo "integrator Codex cloud-review classifier: PASS"
