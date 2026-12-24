#!/usr/bin/env bash
# test-gate-runner.sh — behavioral tests for gate-runner.mjs, the runner that
# admits a gate only when the machine has room for it (harmon-devkit#2312).
#
# Every case runs against a machine the test writes itself: a root directory
# with proc/meminfo, proc/loadavg and the control group files, held to one core
# by a CPU quota, so no case depends on the host's cores, memory or load.
# `task` is a stub on PATH. No case asserts on elapsed time: a case waits for
# an event (a line, a file) under a generous liveness bound.
#
# Not covered here: macOS, and one lock seen from two containers.
#
# Run by task test:gate-runner (part of task test).
set -euo pipefail

# The runner's own variables. A verify that itself runs under a runner would
# otherwise make every case here a nested gate in somebody else's directory.
unset DEVFLOW_GATE_DIR DEVFLOW_GATE_KEEP_FREE DEVFLOW_GATE_SLOT DEVFLOW_GATE_PROBE_ROOT

asset_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
runner="$asset_dir/gate-runner.mjs"
repo_root="$(git -C "$asset_dir" rev-parse --show-toplevel)"
fixtures="$repo_root/ai/schemas/fixtures/devflow-conformance"

fail() {
    # shell-robustness: ok — always exits, so its status is never read
    echo "TEST FAIL: $*" >&2
    exit 1
}

pass() {
    echo "  PASS: $1"
    return 0
}

for tool in node flock setsid jq git; do
    command -v "$tool" >/dev/null 2>&1 || fail "$tool is required"
done

tmp="$(mktemp -d "${TMPDIR:-/tmp}/gate-runner.XXXXXX")"
tmp="$(cd "$tmp" && pwd -P)"
started=()
cleanup() {
    local pid
    for pid in "${started[@]:-}"; do
        [ -z "$pid" ] || kill -KILL "$pid" 2>/dev/null || true
    done
    # A stub gate still running ends by itself once its directory is gone.
    rm -rf "$tmp"
}
trap cleanup EXIT

export HOME="$tmp/home"
export RUNNER="$runner"
machine_root="$tmp/machine"
gates="$tmp/gates"
mkdir -p "$HOME" "$tmp/bin" "$tmp/work-v2" "$tmp/work-v3" "$tmp/work-none" "$tmp/work-broken" "$tmp/work-two-roles"
cp "$fixtures/policy.toml" "$tmp/work-v2/.devflow.toml"
cp "$fixtures/v3/base.toml" "$tmp/work-v3/.devflow.toml"
sed 's/^round_docs .*/round_docs = "verify"/' "$fixtures/policy.toml" >"$tmp/work-two-roles/.devflow.toml"
printf 'schema_version = \n' >"$tmp/work-broken/.devflow.toml"
work="$tmp/work-v2"

# The stub gate. STUB_MODE picks what it does; every start is recorded.
cat >"$tmp/bin/task" <<'STUB'
#!/usr/bin/env bash
set -u
echo "ran $*" >>"$STUB_DIR/ran"
case "${STUB_MODE:-ok}" in
ok) echo "gate output $*" ;;
exit:*) exit "${STUB_MODE#exit:}" ;;
die:*)
    kill -s "${STUB_MODE#die:}" "$$"
    sleep 5
    ;;
hold)
    # Stays inside until released, and detects a second gate in the room itself.
    mkdir "$STUB_DIR/inside" 2>/dev/null || echo overlap >>"$STUB_DIR/overlap"
    : >"$STUB_DIR/entered.$$"
    while [ ! -e "$STUB_DIR/release" ] && [ -d "$STUB_DIR" ]; do sleep 0.05; done
    rmdir "$STUB_DIR/inside" 2>/dev/null || true
    ;;
signals)
    # One command of the gate, in the gate's process group.
    (
        trap 'echo "command TERM" >>"$STUB_DIR/signals"; exit 0' TERM
        : >"$STUB_DIR/command-ready"
        while [ -d "$STUB_DIR" ]; do sleep 0.05; done
    ) &
    command_pid=$!
    got=0
    note() {
        got=$((got + 1))
        echo "task $1" >>"$STUB_DIR/signals"
        return 0
    }
    trap 'note TERM' TERM
    trap 'note INT' INT
    ps -o pgid= -p "$$" | tr -d ' ' >"$STUB_DIR/gate-group"
    : >"$STUB_DIR/entered.$$"
    while [ "$got" -eq 0 ] && [ -d "$STUB_DIR" ]; do sleep 0.05; done
    # A clean stop takes a moment: a second copy of the signal would land here.
    sleep 0.5
    kill -KILL "$command_pid" 2>/dev/null
    wait
    exit 42
    ;;
nested) STUB_MODE=ok node "$RUNNER" run check --wait-max 0 ;;
esac
STUB
chmod +x "$tmp/bin/task"
export PATH="$tmp/bin:$PATH"

# A PATH without `task`, one without `flock`, and a `flock` that always succeeds.
mkdir "$tmp/no-task" "$tmp/no-flock" "$tmp/fake-flock"
ln -s "$(command -v node)" "$tmp/no-task/node"
ln -s "$(command -v flock)" "$tmp/no-task/flock"
ln -s "$(command -v node)" "$tmp/no-flock/node"
ln -s "$(command -v bash)" "$tmp/no-flock/bash"
ln -s "$tmp/bin/task" "$tmp/no-flock/task"
printf '#!/bin/sh\nexit 0\n' >"$tmp/fake-flock/flock"
chmod +x "$tmp/fake-flock/flock"

# machine <available MB> <load> [total MB] [cores]: by default one core and
# 8192 MB, of which the default share keeps 2048 MB free and leaves 6144 MB to
# count. A quota can only lower the host's cores, so every case but one uses
# one core.
machine() {
    mkdir -p "$machine_root/proc" "$machine_root/sys/fs/cgroup"
    rm -f "$machine_root/sys/fs/cgroup/memory.max" "$machine_root/sys/fs/cgroup/memory.current"
    printf '%d 100000\n' "$((${4:-1} * 100000))" >"$machine_root/sys/fs/cgroup/cpu.max"
    printf 'MemTotal:       %d kB\nMemFree:           1 kB\nMemAvailable:   %d kB\n' \
        "$((${3:-8192} * 1024))" "$(($1 * 1024))" >"$machine_root/meminfo.new"
    mv "$machine_root/meminfo.new" "$machine_root/proc/meminfo"
    printf '%s 0.00 0.00 1/100 1\n' "$2" >"$machine_root/loadavg.new"
    mv "$machine_root/loadavg.new" "$machine_root/proc/loadavg"
}

# fresh: a new stub directory, an empty machine directory, no leftover slots,
# and a machine with room.
case_number=0
fresh() {
    case_number=$((case_number + 1))
    [ -z "${STUB_DIR:-}" ] || rm -rf "$STUB_DIR"
    export STUB_DIR="$tmp/stub.$case_number"
    rm -rf "$gates" "$HOME/.local"
    mkdir -p "$STUB_DIR" "$gates/slots"
    machine 8000 0.00
    return 0
}

# gate <runner arguments>: run in the foreground; stdout and stderr are kept.
gate() {
    (cd "$work" && DEVFLOW_GATE_PROBE_ROOT="$machine_root" node "$runner" "$@") >"$tmp/out" 2>"$tmp/err"
}

# expect <status> <runner arguments>
expect() {
    local want=$1 got=0
    shift
    gate "$@" || got=$?
    [ "$got" -eq "$want" ] || fail "runner $* ended $got, expected $want: $(cat "$tmp/err")"
    return 0
}

# ending <runner arguments>: how the runner ended, a status or a signal name.
ending() {
    (cd "$work" && DEVFLOW_GATE_PROBE_ROOT="$machine_root" node -e '
const { spawnSync } = require("node:child_process");
const result = spawnSync(process.execPath, process.argv.slice(1), { stdio: "ignore" });
console.log(result.signal ?? result.status);' "$runner" "$@")
}

# launch <name> <runner arguments>: start in the background as the leader of
# its own process group. Its pid is in $launched, its output in <name>.out/.err.
launch() {
    local name=$1
    shift
    (cd "$work" && DEVFLOW_GATE_PROBE_ROOT="$machine_root" exec setsid node "$runner" "$@") >"$tmp/$name.out" 2>"$tmp/$name.err" &
    launched=$!
    started+=("$launched")
}

# ended <pid>: wait for it; its status is in $ended_status.
ended() {
    ended_status=0
    wait "$1" || ended_status=$?
}

# wait_for <what> <command>: poll until the command succeeds. The bound is a
# liveness limit, not an expectation about speed.
wait_for() {
    local what=$1 tries=0
    shift
    until "$@"; do
        tries=$((tries + 1))
        [ "$tries" -lt 2400 ] || fail "timed out waiting for $what"
        sleep 0.05
    done
    return 0
}

# said <file under $tmp> <text>
said() {
    grep -qF -- "$2" "$tmp/$1" 2>/dev/null
}

# entered <n>: exactly n stub gates have started holding.
entered() {
    [ "$(find "$STUB_DIR" -name 'entered.*' | wc -l)" -eq "$1" ]
}

slot_files() {
    find "$gates/slots" -name '*.json'
}

status_json() {
    (cd "$work" && DEVFLOW_GATE_PROBE_ROOT="$machine_root" node "$runner" status --json)
}

# hold_record <file> <content>: write a slot record and hold its lock, the way
# another runner would. The holder's pid is in $holder.
hold_record() {
    printf '%s\n' "$2" >"$1"
    (
        exec 9<"$1"
        flock -n 9 || exit 3
        : >"$1.held"
        exec sleep 600
    ) &
    holder=$!
    started+=("$holder")
    wait_for "the lock on $1" test -e "$1.held"
}

let_go() {
    kill "$holder" 2>/dev/null || true
    wait "$holder" 2>/dev/null || true
    rm -f "$gates"/slots/*.held
}

# ── Usage and settings ──────────────────────────────────────────────────────
fresh
expect 125
said err "usage: gate-runner.mjs run <gate>" || fail "no usage line without a command"
expect 125 run
expect 125 run "Bad Gate"
expect 125 run check --wait-max soon
expect 125 run check --poll 0
expect 125 run check extra
expect 125 status --nope
expect 125 run check --policy "$tmp/no-such-policy.toml"
[ ! -e "$STUB_DIR/ran" ] || fail "a refused invocation still ran the gate"
pass "a usage error ends 125 and runs nothing"

for share in 1 1.5 -0.1 25% abc ""; do
    DEVFLOW_GATE_KEEP_FREE="$share" expect 125 run check
    said err "DEVFLOW_GATE_KEEP_FREE" || fail "share '$share' was refused without naming the setting"
    json=0
    DEVFLOW_GATE_KEEP_FREE="$share" status_json >/dev/null 2>&1 || json=$?
    [ "$json" -eq 125 ] || fail "status accepted the share '$share'"
done
[ ! -e "$STUB_DIR/ran" ] || fail "a refused share still ran the gate"
DEVFLOW_GATE_KEEP_FREE=0 expect 0 run check
DEVFLOW_GATE_KEEP_FREE=.5 expect 0 run check
pass "a share that is no number from 0 up to 1 is refused, never replaced by the default"

# ── Exit status and signals ─────────────────────────────────────────────────
fresh
expect 0 run check -- --flag value
grep -qxF "ran check --flag value" "$STUB_DIR/ran" || fail "the task arguments did not reach the gate"
[ "$(cat "$tmp/out")" = "gate output check --flag value" ] || fail "stdout is not the gate's own: $(cat "$tmp/out")"
STUB_MODE=exit:7 expect 7 run check
STUB_MODE=exit:124 expect 124 run check
[ -z "$(find "$HOME/.local/state/dev-flow/gates/slots" -name '*.json')" ] || fail "a finished gate left its slot behind"
pass "the gate's exit status and output pass through unchanged, and its slot is freed"

[ "$(STUB_MODE=die:TERM ending run check)" = SIGTERM ] || fail "a gate killed by TERM did not end the runner by TERM"
[ "$(STUB_MODE=die:KILL ending run check)" = SIGKILL ] || fail "a gate killed by KILL did not end the runner by KILL"
# Node ignores SIGPIPE, so the runner cannot die by it: it must still not end 0.
[ "$(STUB_MODE=die:PIPE ending run check)" = 141 ] || fail "a gate killed by a signal the runner ignores did not end 141"
[ -z "$(find "$HOME/.local/state/dev-flow/gates/slots" -name '*.json')" ] || fail "a gate that died by a signal left its slot behind"
pass "a gate that dies by a signal ends the runner the same way, never green"

PATH="$tmp/no-task" expect 127 run check
pass "a missing task ends 127"

for route in runner group; do
    fresh
    STUB_MODE=signals launch signal run check
    wait_for "the gate to start" entered 1
    wait_for "the gate's command to start" test -e "$STUB_DIR/command-ready"
    # The runner leads the group it was launched in. The gate must be in
    # another one, or a signal to the runner's group would reach it twice:
    # once directly and once forwarded. Two copies sent that close together
    # can merge into one, so the count below alone could not show it.
    [ "$(cat "$STUB_DIR/gate-group")" != "$(ps -o pgid= -p "$launched" | tr -d ' ')" ] || fail "the gate runs in the runner's process group"
    if [ "$route" = runner ]; then
        kill -TERM "$launched"
    else
        kill -TERM -- "-$launched"
    fi
    ended "$launched"
    [ "$ended_status" -eq 42 ] || fail "TERM to the $route: the runner ended $ended_status, not the gate's 42"
    [ "$(grep -cxF 'task TERM' "$STUB_DIR/signals")" -eq 1 ] || fail "TERM to the $route reached the gate $(grep -cxF 'task TERM' "$STUB_DIR/signals") times"
    [ "$(grep -cxF 'command TERM' "$STUB_DIR/signals")" -eq 1 ] || fail "TERM to the $route did not reach the gate's command exactly once"
    [ -z "$(find "$HOME/.local/state/dev-flow/gates/slots" -name '*.json')" ] || fail "a stopped gate left its slot behind"
done
fresh
STUB_MODE=signals launch signal run check
wait_for "the gate to start" entered 1
kill -INT "$launched"
ended "$launched"
[ "$ended_status" -eq 42 ] || fail "INT: the runner ended $ended_status, not the gate's 42"
[ "$(grep -cxF 'task INT' "$STUB_DIR/signals")" -eq 1 ] || fail "INT did not reach the gate exactly once"
pass "a stop signal reaches the gate and its command once, sent to the runner alone or to its group"

# ── Criterion 1: wait without room, start with room ─────────────────────────
# `verify` is heavy: 4 cores and 8192 MB. With 16384 MB the machine keeps 4096
# MB free, so the gate needs 12288 MB available.
fresh
machine 10000 0.00 16384
launch memory run verify --poll 0.1
wait_for "the memory wait line" said memory.err "waiting for room to run verify (heavy): 10000 MB are available, the gate needs 8192 MB and 4096 MB stay free"
[ ! -e "$STUB_DIR/ran" ] || fail "the heavy gate started without the memory it needs"
machine 12288 0.00 16384
ended "$launched"
[ "$ended_status" -eq 0 ] || fail "the heavy gate did not run once memory was free: $(cat "$tmp/memory.err")"
grep -qxF "ran verify" "$STUB_DIR/ran" || fail "the heavy gate did not start once memory was free"
pass "a heavy gate waits while the machine lacks its memory and starts when it has room"

fresh
machine 16000 0.00 16384
hold_record "$gates/slots/busy.json" '{"format":1,"cores":1,"memory_mb":1024}'
DEVFLOW_GATE_DIR="$gates" launch cores run verify --poll 0.1
wait_for "the cores wait line" said cores.err "waiting for room to run verify (heavy): 1 held slot(s) take 1 of 1 core(s)"
[ ! -e "$STUB_DIR/ran" ] || fail "the heavy gate started although every core was taken"
let_go
ended "$launched"
[ "$ended_status" -eq 0 ] || fail "the heavy gate did not run once a core was free: $(cat "$tmp/cores.err")"
pass "a heavy gate waits while every core is taken and starts when one is free"

# The load check for a heavy gate needs a machine with four cores, and a quota
# can only lower what the host has. The light gate below runs the same check
# on every host.
if [ "$(nproc)" -ge 4 ]; then
    fresh
    machine 16000 0.50 16384 4
    launch load4 run verify --poll 0.1
    wait_for "the load wait line" said load4.err "waiting for room to run verify (heavy): the load is 0.5 on 4 core(s) and the gate needs 4"
    [ ! -e "$STUB_DIR/ran" ] || fail "the heavy gate started on a busy machine"
    machine 16000 0.00 16384 4
    ended "$launched"
    [ "$ended_status" -eq 0 ] || fail "the heavy gate did not run once the load fell"
    pass "a heavy gate waits on a busy four-core machine and starts when the load falls"
else
    echo "  SKIP: the load case for a heavy gate needs four processors on this host"
fi

# ── Criterion 3: best-effort mode is stated, and waits on machine load ──────
fresh
machine 8000 0.50
launch load run check --poll 0.1
wait_for "the load wait line" said load.err "waiting for room to run check (light): the load is 0.5 on 1 core(s) and the gate needs 1"
said load.err "best-effort mode (no machine directory is named in DEVFLOW_GATE_DIR)" || fail "the run did not state best-effort mode"
said load.err "admission reduces overload and does not rule it out" || fail "best-effort mode claimed more than it gives"
[ ! -e "$STUB_DIR/ran" ] || fail "the gate started on a busy machine"
machine 8000 0.00
ended "$launched"
[ "$ended_status" -eq 0 ] || fail "the gate did not run once the load fell"
json="$(status_json)"
jq -e --arg home "$HOME" '.mode == "best-effort" and .directory.named == false and (.directory.path | startswith($home))
    and (.statement | contains("best-effort mode")) and (.statement | contains("does not rule it out"))' <<<"$json" >/dev/null ||
    fail "status without a named directory: $json"
pass "without a named directory the runner states best-effort mode and waits on machine load"

# ── Criterion 4: the kept share, the deadline, and the mode report ──────────
fresh
machine 3000 0.00
expect 124 run check --wait-max 0
said err "check was not admitted within 0 s and did not start" || fail "a passed deadline was not reported"
[ ! -e "$STUB_DIR/ran" ] || fail "a gate started after its deadline"
DEVFLOW_GATE_KEEP_FREE=0.1 expect 0 run check --wait-max 0
DEVFLOW_GATE_KEEP_FREE=0.1 status_json | jq -e '.machine.keep_free == 0.1 and .machine.keep_mb == 820 and .machine.capacity.memory_mb == 7372' >/dev/null ||
    fail "the configured share is not the one reported"
expect 124 run check --wait-max 1 --poll 0.1
said err "check was not admitted within 1 s and did not start" || fail "a wait did not end at its deadline"
[ "$(wc -l <"$STUB_DIR/ran")" -eq 1 ] || fail "a gate started after its deadline"
# A runner that cannot get the admission lock decides nothing, and says so.
machine 8000 0.00
hold_record "$gates/admission.lock" ''
DEVFLOW_GATE_DIR="$gates" expect 124 run check --wait-max 0
said err "did not start: another runner is deciding" || fail "a busy admission lock was not reported"
let_go
rm -f "$gates/admission.lock.held"
pass "the configured share of memory stays free, and a wait ends at its deadline without starting the gate"

fresh
json="$(DEVFLOW_GATE_DIR="$gates" status_json)"
jq -e --arg dir "$gates" '.format == 1 and .mode == "reserved" and .directory == {path: $dir, named: true}
    and .machine.cores == 1 and .machine.memory_total_mb == 8192 and .machine.memory_available_mb == 8000
    and .machine.keep_free == 0.25 and .machine.capacity == {cores: 1, memory_mb: 6144} and .machine.unread == []
    and .classes.heavy == {cores: 4, memory_mb: 8192} and .slots == {held: [], blocked: []}
    and (.statement | startswith("gate runner: reserved mode in " + $dir))' <<<"$json" >/dev/null ||
    fail "status with a named directory: $json"
[ "$(cd "$work" && DEVFLOW_GATE_DIR="$gates" DEVFLOW_GATE_PROBE_ROOT="$machine_root" node "$runner" status)" = "$(jq -r .statement <<<"$json")" ] ||
    fail "status without --json is not the statement"
old_umask="$(umask)"
umask 077
STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch reserved run check
umask "$old_umask"
wait_for "the gate to start" entered 1
said reserved.err "reserved mode in $gates" || fail "the run did not state reserved mode"
jq -e '.format == 1 and .gate == "check" and .class == "light" and .cores == 1 and .memory_mb == 1024' "$(slot_files)" >/dev/null ||
    fail "the slot record: $(cat "$(slot_files)")"
[ "$(stat -c %a "$(slot_files)")" = 644 ] || fail "another user's runner could not open the slot record"
DEVFLOW_GATE_DIR="$gates" status_json | jq -e '.slots.held | length == 1 and .[0].gate == "check"' >/dev/null || fail "status does not list the held slot"
: >"$STUB_DIR/release"
ended "$launched"
[ "$ended_status" -eq 0 ] || fail "the held gate ended $ended_status"
[ -z "$(slot_files)" ] || fail "a finished gate left its slot in the named directory"
pass "status reports the mode, the machine and the held slots for the announcement"

fresh
: >"$tmp/a-file"
for bad in "$tmp/absent" relative/path "$tmp/a-file" ""; do
    json="$(DEVFLOW_GATE_DIR="$bad" status_json)"
    jq -e --arg home "$HOME" '.mode == "best-effort" and .directory.named == true and (.directory.path | startswith($home))
        and (.reason | contains("cannot be used"))' <<<"$json" >/dev/null || fail "an unusable named directory '$bad': $json"
    DEVFLOW_GATE_DIR="$bad" expect 0 run check
    said err "cannot be used" || fail "the run did not name why '$bad' is unusable"
    ! said err "reserved mode" || fail "an unusable named directory read as reserved"
done
[ ! -e "$tmp/absent" ] || fail "a missing named directory was created"
json="$(PATH="$tmp/fake-flock:$PATH" DEVFLOW_GATE_DIR="$gates" status_json)"
jq -e '.mode == "best-effort" and .directory.path == null and (.reason | contains("a lock there does not exclude a second one"))' <<<"$json" >/dev/null ||
    fail "a directory whose locks exclude nobody: $json"
PATH="$tmp/no-flock" DEVFLOW_GATE_DIR="$gates" expect 0 run check
said err "flock is not installed" || fail "a missing flock was not named"
said err "no slots are taken" || fail "a run without flock did not say that it takes no slots"
pass "a named directory that cannot be used never reads as reserved, and the reason is stated"

# ── Every unreadable reading ────────────────────────────────────────────────
unread() { # unread <jq array literal>: the mode is best-effort with no slots
    json="$(DEVFLOW_GATE_DIR="$gates" status_json)"
    jq -e --argjson unread "$1" '.mode == "best-effort" and .directory.path == null and .machine.unread == $unread' <<<"$json" >/dev/null ||
        fail "unread $1: $json"
}
fresh
rm "$machine_root/proc/meminfo"
unread '["memory"]'
STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch nomem run check
wait_for "the gate to start" entered 1
said nomem.err "memory cannot be read here, so no slots are taken" || fail "an unread value was not stated"
[ -z "$(slot_files)" ] || fail "a slot was taken although memory cannot be read"
: >"$STUB_DIR/release"
ended "$launched"
printf '0.50 0.00 0.00 1/100 1\n' >"$machine_root/proc/loadavg"
DEVFLOW_GATE_DIR="$gates" expect 124 run check --wait-max 0
said err "the load is 0.5" || fail "the load was not checked when memory cannot be read"
fresh
printf 'MemTotal:       8388608 kB\n' >"$machine_root/proc/meminfo"
unread '["memory"]'
fresh
rm "$machine_root/proc/loadavg"
unread '["load"]'
machine 3000 0.00
rm "$machine_root/proc/loadavg"
expect 124 run check --wait-max 0
said err "3000 MB are available" || fail "memory was not checked when the load cannot be read"
fresh
printf 'busy\n' >"$machine_root/proc/loadavg"
unread '["load"]'
rm "$machine_root/proc/meminfo"
unread '["memory","load"]'
expect 0 run check
pass "a value that cannot be read is reported unread: no slots, best-effort, the other value still checked"

fresh
printf '4294967296\n' >"$machine_root/sys/fs/cgroup/memory.max"
printf '1073741824\n' >"$machine_root/sys/fs/cgroup/memory.current"
status_json | jq -e '.machine.memory_total_mb == 4096 and .machine.memory_available_mb == 3072 and .machine.capacity.memory_mb == 3072' >/dev/null ||
    fail "a control group limit below the machine's memory was not applied"
printf 'max\n' >"$machine_root/sys/fs/cgroup/memory.max"
status_json | jq -e '.machine.memory_total_mb == 8192 and .machine.memory_available_mb == 8000' >/dev/null || fail "an unlimited control group changed the reading"
for quota in 'max 100000' 'lots' '250000 100000'; do
    printf '%s\n' "$quota" >"$machine_root/sys/fs/cgroup/cpu.max"
    status_json | jq -e '.machine.cores >= 1 and .machine.cores == (.machine.cores | floor)' >/dev/null || fail "CPU quota '$quota' gave no core count"
done
rm "$machine_root/sys/fs/cgroup/cpu.max"
status_json | jq -e '.machine.cores >= 1' >/dev/null || fail "no CPU quota gave no core count"
pass "the control group memory limit and CPU quota lower the machine, and an unlimited or unreadable one does not"

# ── Criterion 2: two runners never share a room ─────────────────────────────
race_start() {
    local i
    race_pids=()
    for i in 1 2 3 4 5 6; do
        STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch "race$i" run check --poll 0.1
        race_pids+=("$launched")
    done
}
race_finish() {
    local pid
    : >"$STUB_DIR/release"
    for pid in "${race_pids[@]}"; do
        ended "$pid"
        [ "$ended_status" -eq 0 ] || fail "a racing runner ended $ended_status"
    done
}
five_wait() {
    [ "$(grep -lF 'waiting for room to run check' "$tmp"/race?.err 2>/dev/null | wc -l)" -eq 5 ]
}
fresh
race_start
wait_for "one gate to be admitted" entered 1
wait_for "the other five runners to wait" five_wait
entered 1 || fail "more than one gate was admitted into room for one"
race_finish
[ "$(wc -l <"$STUB_DIR/ran")" -eq 6 ] || fail "not every racing gate ran"
[ ! -e "$STUB_DIR/overlap" ] || fail "two gates were inside the same room"
[ -z "$(slot_files)" ] || fail "the race left slots behind"
pass "six runners racing for one place are admitted one at a time"

# The same harness must report an overlap when the lock excludes nobody.
fresh
PATH="$tmp/fake-flock:$PATH" race_start
wait_for "all six gates to be inside at once" entered 6
race_finish
[ -s "$STUB_DIR/overlap" ] || fail "the harness did not report the overlap it was given"
pass "the same race reports an overlap when the lock always succeeds"

# ── A dead owner ────────────────────────────────────────────────────────────
fresh
STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch first run check
first=$launched
wait_for "the first gate to start" entered 1
dead_slot="$(slot_files)"
STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch second run check --poll 0.1
wait_for "the second runner to wait" said second.err "1 held slot(s) take 1 of 1 core(s)"
kill -KILL "$first"
wait "$first" 2>/dev/null || true
wait_for "the second gate to start" entered 2
[ ! -e "$dead_slot" ] || fail "the dead owner's slot file was not removed"
[ "$(slot_files | wc -l)" -eq 1 ] || fail "the survivor does not hold exactly one slot"
: >"$STUB_DIR/release"
ended "$launched"
[ "$ended_status" -eq 0 ] || fail "the second gate ended $ended_status"
pass "a holder killed with SIGKILL frees its room, and the next runner removes its slot"

# ── A damaged record and a newer record ─────────────────────────────────────
fresh
hold_record "$gates/slots/damaged.json" 'not json {'
DEVFLOW_GATE_DIR="$gates" expect 124 run check --wait-max 0
said err "a held slot record cannot be read: $gates/slots/damaged.json" || fail "a damaged held record was not named"
[ ! -e "$STUB_DIR/ran" ] || fail "a gate started beside a held record nobody can read"
[ "$(cat "$gates/slots/damaged.json")" = 'not json {' ] || fail "a damaged held record was rewritten"
DEVFLOW_GATE_DIR="$gates" status_json | jq -e --arg file "$gates/slots/damaged.json" '.slots.blocked == [$file]' >/dev/null || fail "status does not name the damaged record"
let_go
DEVFLOW_GATE_DIR="$gates" expect 0 run check
[ ! -e "$gates/slots/damaged.json" ] || fail "a record nobody holds was kept"
# A record this user cannot open may be held, so it blocks too. Root opens
# every file, so the case means nothing there.
if [ "$(id -u)" -ne 0 ]; then
    hold_record "$gates/slots/closed.json" '{"format":1,"cores":0,"memory_mb":0}'
    chmod 000 "$gates/slots/closed.json"
    DEVFLOW_GATE_DIR="$gates" expect 124 run check --wait-max 0
    said err "a held slot record cannot be read: $gates/slots/closed.json" || fail "a record that cannot be opened did not block"
    chmod 644 "$gates/slots/closed.json"
    let_go
fi
pass "a held record that cannot be read blocks, is named, and is neither rewritten nor deleted while held"

fresh
newer='{"format":7,"cores":0,"memory_mb":6000,"lease":{"ports":[1,2]}}'
hold_record "$gates/slots/newer.json" "$newer"
DEVFLOW_GATE_DIR="$gates" expect 124 run check --wait-max 0
said err "1 held slot(s) take 6000 of 6144 MB" || fail "a newer record's memory was not counted"
let_go
hold_record "$gates/slots/newer.json" '{"format":7,"cores":0,"memory_mb":5000,"lease":{"ports":[1,2]}}'
DEVFLOW_GATE_DIR="$gates" expect 0 run check
[ -e "$gates/slots/newer.json" ] || fail "a held newer record was deleted"
let_go
hold_record "$gates/slots/newer.json" '{"format":7,"cores":"four","memory_mb":1}'
DEVFLOW_GATE_DIR="$gates" expect 124 run check --wait-max 0
said err "a held slot record cannot be read: $gates/slots/newer.json" || fail "a newer record with unreadable amounts did not block"
let_go
pass "a newer record is counted when its cores and memory can be read, and blocks when they cannot"

# ── A gate that can never fit ───────────────────────────────────────────────
fresh
machine 100 0.90
STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch large run verify
wait_for "the oversized gate to start" entered 1
said large.err "verify is larger than this machine (1 core(s), 6144 MB usable): it runs alone" || fail "the oversized gate ran without its warning"
jq -e '.class == "heavy" and .cores == 1 and .memory_mb == 6144' "$(slot_files)" >/dev/null || fail "the oversized gate did not take the whole machine"
machine 8000 0.00
DEVFLOW_GATE_DIR="$gates" expect 124 run check --wait-max 0
said err "1 held slot(s) take 1 of 1 core(s)" || fail "a second gate joined a gate that runs alone"
: >"$STUB_DIR/release"
ended "$launched"
[ "$ended_status" -eq 0 ] || fail "the oversized gate ended $ended_status"
hold_record "$gates/slots/other.json" '{"format":1,"cores":0,"memory_mb":1}'
DEVFLOW_GATE_DIR="$gates" expect 124 run verify --wait-max 0
said err "1 held slot(s) take 1 of 6144 MB" || fail "an oversized gate started beside another holder"
let_go
pass "a gate larger than the machine runs alone, with the warning, and is never refused"

# ── Nested gates ────────────────────────────────────────────────────────────
fresh
STUB_MODE=nested DEVFLOW_GATE_DIR="$gates" expect 0 run check
[ "$(grep -cxF 'ran check' "$STUB_DIR/ran")" -eq 2 ] || fail "the nested gate did not run"
said err "check runs inside the slot $gates/slots/" || fail "the nested gate did not say that it is nested"
pass "a gate started inside a held slot does not wait for its own"

fresh
: >"$tmp/stale-slot.json"
hold_record "$gates/slots/full.json" '{"format":1,"cores":1,"memory_mb":1}'
DEVFLOW_GATE_SLOT="$tmp/stale-slot.json" DEVFLOW_GATE_DIR="$gates" expect 124 run check --wait-max 0
let_go
DEVFLOW_GATE_SLOT="$tmp/no-such-slot.json" DEVFLOW_GATE_DIR="$gates" expect 0 run check
said err "reserved mode in $gates" || fail "a stale variable skipped admission"
! said err "runs inside the slot" || fail "a stale variable read as a nested gate"
pass "a variable naming a file nobody holds is ignored"

# ── Both cost sources ───────────────────────────────────────────────────────
class_is() { # class_is <gate> <the class and source the run must state>
    expect 0 run "$1"
    said err "$1 is $2" || fail "$1 in $work: expected '$2', got: $(grep -F "$1 is " "$tmp/err")"
}
fresh
class_is check "light (built-in: [gates].round_docs)"
class_is verify "heavy (built-in: [gates].round_code)"
class_is security "medium (built-in: [gates].pre_pr)"
class_is security:secrets "light (built-in: [gates].secret_scan)"
class_is constructor "heavy (assumed: no [gates] role names it)"
work="$tmp/work-two-roles"
class_is verify "heavy (built-in: [gates].round_code)"
class_is check "heavy (assumed: no [gates] role names it)"
work="$tmp/work-v3"
class_is check "light (declared: [gates.cost])"
class_is verify "heavy (declared: [gates.cost])"
class_is security "medium (declared: [gates.cost])"
class_is security:secrets "heavy (assumed: [gates.cost] does not name it)"
class_is constructor "heavy (assumed: [gates.cost] does not name it)"
work="$tmp/work-none"
class_is check "heavy (assumed: no policy file)"
expect 0 run check --policy "$tmp/work-v3/.devflow.toml"
said err "check is light (declared: [gates.cost])" || fail "--policy was not read"
work="$tmp/work-broken"
class_is check "heavy (assumed: the policy could not be resolved"
work="$tmp/work-v2"
pass "the class comes from [gates.cost] or the [gates] roles by own keys, and an unnamed gate is heavy and assumed"

# ── Criterion 5: the guide ──────────────────────────────────────────────────
guide="$repo_root/docs/guides/gate-runner.md"
grep -qF "more than one container should mount one shared directory" "$guide" ||
    fail "the guide does not say that a host with more than one container should mount a shared directory"
grep -qF "DEVFLOW_GATE_DIR" "$guide" || fail "the guide does not name the setting for the shared directory"
pass "the guide says a host running orchestrations in more than one container should mount a shared directory"

echo "test-gate-runner: all cases passed"
