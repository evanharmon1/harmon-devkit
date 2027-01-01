#!/usr/bin/env bash
# test-gate-runner.sh — behavioral tests for gate-runner.mjs, the runner that
# admits a gate only when the machine has room for it (harmon-devkit#2312).
#
# Every case runs against a machine the test writes itself: a root directory
# with the files of /proc and /sys that the runner reads (memory, load,
# processors, the control group), so no case depends on the host's cores,
# memory or load. `task` is a stub on PATH. No case asserts on elapsed time: a
# case waits for an event (a line, a file) under a generous liveness bound.
#
# Not covered here: macOS, and one lock seen from two containers.
#
# Run by task test:gate-runner (part of task test).
set -euo pipefail

# The runner's own variables. A verify that itself runs under a runner would
# otherwise make every case here a nested gate in somebody else's directory.
unset DEVFLOW_GATE_DIR DEVFLOW_GATE_KEEP_FREE DEVFLOW_GATE_SLOT DEVFLOW_GATE_PROBE_ROOT DEVFLOW_GATE_COST_RUNS
unset TASK_CONCURRENCY DEVFLOW_GATE_WORKERS DEVFLOW_LEASED_PRE_PR DEVFLOW_LEASED_COMMAND
# The stub's directory starts from an empty value of this script's own: no
# directory named in the environment is ever deleted here.
STUB_DIR=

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

# The runner reads /proc and /sys and takes its slots through flock(1), and
# the cases start runners in process groups of their own. All of that is
# Linux. On any other system the file skips, whatever is installed there; on
# Linux a missing tool fails it.
if [ "$(uname -s)" != Linux ]; then
    echo "SKIP: test-gate-runner runs on Linux only"
    exit 0
fi
for tool in node jq git flock setsid; do
    command -v "$tool" >/dev/null 2>&1 || fail "$tool is required"
done

tmp="$(mktemp -d "${TMPDIR:-/tmp}/gate-runner.XXXXXX")"
tmp="$(cd "$tmp" && pwd -P)"
# A case may fail while it runs with a narrowed PATH; the clean-up needs the
# whole one.
whole_path="$PATH"
# Only processes that were started and not yet waited for.
started=()
cleanup() {
    local pid
    PATH="$whole_path"
    for pid in "${started[@]:-}"; do
        [ -z "$pid" ] || kill -KILL "$pid" 2>/dev/null || true
    done
    # A stub gate still running ends by itself once its directory is gone. A
    # case that failed half way may have left a directory it cannot list.
    chmod -R u+rwx "$tmp" 2>/dev/null || true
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
mkdir "$tmp/work-v4"
sed 's/^schema_version = 2$/schema_version = 4/' "$fixtures/policy.toml" >"$tmp/work-v4/.devflow.toml"
mkdir "$tmp/work-text" "$tmp/work-mixed"
sed 's/^schema_version = 2$/schema_version = "2"/' "$fixtures/policy.toml" >"$tmp/work-text/.devflow.toml"
{
    printf 'default_method = "solo"\n'
    cat "$fixtures/policy.toml"
} >"$tmp/work-mixed/.devflow.toml"
printf 'schema_version = \n' >"$tmp/work-broken/.devflow.toml"
work="$tmp/work-v2"

# The stub gate. STUB_MODE picks what it does; every start is recorded.
cat >"$tmp/bin/task" <<'STUB'
#!/usr/bin/env bash
set -u
echo "ran $*" >>"$STUB_DIR/ran"
echo "$1 ${TASK_CONCURRENCY-unset} ${DEVFLOW_GATE_WORKERS-unset}" >>"$STUB_DIR/workers"
case "${STUB_MODE:-ok}" in
measure) exec python3 "$STUB_DIR/work.py" ;;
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
    last=
    note() {
        got=$((got + 1))
        last=$1
        echo "task $1" >>"$STUB_DIR/signals"
        return 0
    }
    trap 'note TERM' TERM
    trap 'note INT' INT
    trap 'note HUP' HUP
    trap 'note QUIT' QUIT
    ps -o pgid= -p "$$" | tr -d ' ' >"$STUB_DIR/gate-group"
    : >"$STUB_DIR/entered.$$"
    while [ "$got" -eq 0 ] && [ -d "$STUB_DIR" ]; do sleep 0.05; done
    # A clean stop takes a moment: a second copy of the signal would land here.
    sleep 0.5
    # A TERM went to the command too, and the command ends by itself once it
    # has it, however slow the machine is. Only a command that the TERM never
    # reached is still there after a minute, and the case then says so. Any
    # other signal leaves the command running, and it is ended here.
    if [ "$last" = TERM ]; then
        waited=0
        while [ "$waited" -lt 1200 ]; do
            state="$(ps -o stat= -p "$command_pid" 2>/dev/null || true)"
            if [ -z "$state" ] || [ "${state#Z}" != "$state" ]; then break; fi
            waited=$((waited + 1))
            sleep 0.05
        done
    fi
    kill -KILL "$command_pid" 2>/dev/null
    wait
    exit 42
    ;;
nested) STUB_MODE=ok node "$RUNNER" run check --wait-max 0 ;;
nested-busy)
    # The machine gets busy once this gate runs, as it would from the gate's
    # own work. A gate started inside it must not wait for that.
    printf '9.00 0.00 0.00 1/100 1\n' >"$DEVFLOW_GATE_PROBE_ROOT/proc/loadavg"
    STUB_MODE=ok node "$RUNNER" run check --wait-max 0
    ;;
# A gate that leaves a file behind, one that moves the commit, and one that
# starts a counted gate inside itself (harmon-devkit#2541).
dirty) : >left-behind ;;
moved) git -c user.name=test -c user.email=test@example.invalid commit -q --allow-empty -m moved ;;
nested-counted)
    # NESTED_ARGS are the inner runner's arguments, split into words on purpose.
    STUB_MODE=ok node "$RUNNER" run verify --wait-max 0 $NESTED_ARGS
    ;;
esac
STUB
chmod +x "$tmp/bin/task"
export PATH="$tmp/bin:$PATH"

# A PATH without `task`, one without `flock`, a `flock` that always succeeds,
# a `flock` that holds its first call back until the test lets it go, and a
# `flock` that is slow only when a runner locks its own new slot: the owner
# has the slot file open for writing, and every other runner only reads it.
mkdir "$tmp/no-task" "$tmp/no-flock" "$tmp/fake-flock" "$tmp/slow-flock" "$tmp/slow-slot"
{
    printf '#!/usr/bin/env bash\n'
    printf 'target="$(readlink "/proc/$$/fd/3" 2>/dev/null || true)"\n'
    printf 'flags="$(sed -n "s/^flags:[[:space:]]*//p" "/proc/$$/fdinfo/3" 2>/dev/null || true)"\n'
    printf 'case "$target $flags" in\n'
    printf '*.slot.json\\ *1) sleep 0.5 ;;\n'
    printf 'esac\n'
    printf 'exec %q "$@"\n' "$(command -v flock)"
} >"$tmp/slow-slot/flock"
ln -s "$(command -v node)" "$tmp/no-task/node"
ln -s "$(command -v flock)" "$tmp/no-task/flock"
ln -s "$(command -v node)" "$tmp/no-flock/node"
ln -s "$(command -v bash)" "$tmp/no-flock/bash"
ln -s "$tmp/bin/task" "$tmp/no-flock/task"
printf '#!/bin/sh\nexit 0\n' >"$tmp/fake-flock/flock"
{
    printf '#!/usr/bin/env bash\n'
    printf 'if [ -e "$STUB_DIR/delay-flock" ]; then\n'
    printf '    rm -f "$STUB_DIR/delay-flock"\n'
    printf '    : >"$STUB_DIR/flock-waiting"\n'
    printf '    while [ ! -e "$STUB_DIR/flock-go" ] && [ -d "$STUB_DIR" ]; do sleep 0.05; done\n'
    printf 'fi\n'
    printf 'exec %q "$@"\n' "$(command -v flock)"
} >"$tmp/slow-flock/flock"
# And a `flock` that fails, for another reason than a conflict, on the
# admission lock only.
mkdir "$tmp/broken-flock"
{
    printf '#!/usr/bin/env bash\n'
    printf 'case "$(readlink "/proc/$$/fd/3" 2>/dev/null || true)" in\n'
    printf '*/admission.lock)\n'
    printf '    [ "${BROKEN_FLOCK:-status}" != signal ] || kill -KILL "$$"\n'
    printf '    exit 2\n'
    printf '    ;;\n'
    printf 'esac\n'
    printf 'exec %q "$@"\n' "$(command -v flock)"
} >"$tmp/broken-flock/flock"
# And a `flock` that notes every try at the admission lock before it makes it.
mkdir "$tmp/counted-flock"
{
    printf '#!/usr/bin/env bash\n'
    printf 'case "$(readlink "/proc/$$/fd/3" 2>/dev/null || true)" in\n'
    printf '*/admission.lock) echo try >>"$STUB_DIR/lock-tries" ;;\n'
    printf 'esac\n'
    printf 'exec %q "$@"\n' "$(command -v flock)"
} >"$tmp/counted-flock/flock"
chmod +x "$tmp/fake-flock/flock" "$tmp/slow-flock/flock" "$tmp/slow-slot/flock" "$tmp/broken-flock/flock" "$tmp/counted-flock/flock"

# machine <available MB> <load> [total MB] [processors]: by default one
# processor and 8192 MB, of which the default share keeps 2048 MB free and
# leaves 6144 MB to count. The control group has no limit and no quota.
machine() {
    local cgroup="$machine_root/sys/fs/cgroup" cpu="$machine_root/sys/devices/system/cpu"
    mkdir -p "$machine_root/proc" "$cgroup" "$cpu"
    rm -f "$cgroup/memory.max" "$cgroup/memory.current" "$cgroup/memory.stat" "$cgroup/cpu.max" "$cgroup/cpuset.cpus.effective"
    if [ "${4:-1}" -eq 1 ]; then printf '0\n' >"$cpu/online"; else printf '0-%d\n' "$((${4} - 1))" >"$cpu/online"; fi
    printf 'MemTotal:       %d kB\nMemFree:           1 kB\nMemAvailable:   %d kB\n' \
        "$((${3:-8192} * 1024))" "$(($1 * 1024))" >"$machine_root/meminfo.new"
    mv "$machine_root/meminfo.new" "$machine_root/proc/meminfo"
    printf '%s 0.00 0.00 1/100 1\n' "$2" >"$machine_root/loadavg.new"
    mv "$machine_root/loadavg.new" "$machine_root/proc/loadavg"
    return 0
}

# fresh: a new stub directory under $tmp, an empty machine directory, no
# leftover slots, and a machine with room.
case_number=0
fresh() {
    case_number=$((case_number + 1))
    [ -z "$STUB_DIR" ] || rm -rf "$STUB_DIR"
    STUB_DIR="$tmp/stub.$case_number"
    export STUB_DIR
    rm -rf "$gates" "$HOME/.local"
    mkdir -p "$STUB_DIR" "$gates/slots"
    machine 8000 0.00
    return 0
}

# in_work <command>: the command, in the case's work directory and against the
# written machine. It replaces the shell it runs in, so start it in the
# background only.
in_work() {
    cd "$work" && DEVFLOW_GATE_PROBE_ROOT="$machine_root" exec "$@"
}

# bounded <stdout file> <stderr file> <command>: run the command and wait for
# it under the liveness bound, so a runner that never ends fails its case and
# does not hang the file. Returns its status. The wait has the whole PATH,
# also when the command was given a narrowed one.
bounded() {
    local out=$1 err=$2 pid status=0
    shift 2
    "$@" >"$out" 2>"$err" &
    pid=$!
    started+=("$pid")
    local PATH="$whole_path"
    export PATH
    wait_for "process $pid to end" finished "$pid"
    wait "$pid" || status=$?
    reaped "$pid"
    return "$status"
}

# gate <runner arguments>: one run of the runner; stdout and stderr are kept.
gate() {
    bounded "$tmp/out" "$tmp/err" in_work node "$runner" "$@"
}

# expect <status> <runner arguments>
expect() {
    local want=$1 got=0
    shift
    gate "$@" || got=$?
    [ "$got" -eq "$want" ] || fail "runner $* ended $got, expected $want: $(<"$tmp/err")"
    return 0
}

# ending <runner arguments>: how the runner ended, a status or a signal name.
ending() {
    bounded "$tmp/ending" /dev/null in_work node -e '
const { spawnSync } = require("node:child_process");
const result = spawnSync(process.execPath, process.argv.slice(1), { stdio: "ignore" });
console.log(result.signal ?? result.status);' "$runner" "$@" || true
    cat "$tmp/ending"
}

# launch <name> <runner arguments>: start in the background as the leader of
# its own process group. Its pid is in $launched, its output in <name>.out/.err.
launch() {
    local name=$1
    shift
    # The files of an earlier launch under this name are emptied first, here
    # and not in the child: a case that waits for a line must not find the
    # earlier one. With the shell's own means, for a launch under a bare PATH.
    : >"$tmp/$name.out"
    : >"$tmp/$name.err"
    (cd "$work" && DEVFLOW_GATE_PROBE_ROOT="$machine_root" exec setsid node "$runner" "$@") >"$tmp/$name.out" 2>"$tmp/$name.err" &
    launched=$!
    started+=("$launched")
}

# reaped <pid>: it was waited for, so its number may belong to someone else now.
reaped() {
    local pid kept=()
    for pid in "${started[@]:-}"; do
        [ "$pid" = "$1" ] || kept+=("$pid")
    done
    started=("${kept[@]:-}")
    return 0
}

# ended <pid>: wait for it, under the liveness bound, so a runner that never
# ends fails its case and does not hang the file. Its status is in
# $ended_status.
finished() {
    local state
    state="$(ps -o stat= -p "$1" 2>/dev/null || true)"
    [ -z "$state" ] || [ "${state#Z}" != "$state" ]
}
ended() {
    wait_for "process $1 to end" finished "$1"
    ended_status=0
    wait "$1" || ended_status=$?
    reaped "$1"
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

# The slot files of a directory (default: the named one).
slot_files() {
    find "${1:-$gates}/slots" -name '*.slot.json'
}
own_gates="$HOME/.local/state/dev-flow/gates"

# status_json, status_text: what `status` prints, and its error text on stderr
# when it fails.
status_of() {
    local status=0
    bounded "$tmp/status.out" "$tmp/status.err" in_work node "$runner" status "$@" || status=$?
    cat "$tmp/status.out"
    [ "$status" -eq 0 ] || cat "$tmp/status.err" >&2
    return "$status"
}
status_json() {
    status_of --json
}

expect_slate_one() {
    local limit=$1 read_no snapshot
    for ((read_no = 1; read_no <= limit; read_no++)); do
        snapshot="$(status_json 2>&1)" || fail "status failed: $snapshot"
        if ! jq -se 'length == 1 and (.[0] | has("slots") and .slots == null)' <<<"$snapshot" >/dev/null; then
            jq -se 'length == 1 and (.[0].slots.held | length == 1 and .[0].slate == "one")' <<<"$snapshot" >/dev/null ||
                fail "status does not show the slate of the held slot: $snapshot"
            return 0
        fi
        [ "$read_no" -lt "$limit" ] || fail "admission lock stayed taken for $limit status reads"
        sleep 0.1
    done
}

status_text() {
    status_of
}

# slot <n>: a slot file name in the named directory, as a runner would give it.
slot() {
    printf '%s/slots/00000000-0000-4000-8000-%012d.slot.json\n' "$gates" "$1"
}

# hold_record <file> <content>: write a file and hold its lock, the way another
# runner would hold a slot. Several can be held at once.
holders=()
hold_record() {
    printf '%s\n' "$2" >"$1"
    (
        exec 9<"$1"
        flock -n 9 || exit 3
        : >"$1.held"
        exec sleep 600
    ) &
    holders+=("$!")
    started+=("$!")
    wait_for "the lock on $1" test -e "$1.held"
}

# let_go: every held record is released.
let_go() {
    local holder
    for holder in "${holders[@]:-}"; do
        [ -n "$holder" ] || continue
        kill "$holder" 2>/dev/null || true
        wait "$holder" 2>/dev/null || true
        reaped "$holder"
    done
    holders=()
    rm -f "$gates"/slots/*.held "$gates"/*.held
    return 0
}

# Read the actual environment of each task, including a nested invocation.
workers_are() {
    [ "$(<"$STUB_DIR/workers")" = "$(printf '%s\n' "$@")" ] ||
        fail "expected workers for $*, got $(<"$STUB_DIR/workers")"
}
# A simulated machine must ignore even valid settings in the caller's HOME.
fresh
machine 204800 0 262144 64
home_settings="$HOME/.config/dev-flow/machine.toml"
mkdir -p "$(dirname "$home_settings")"
printf 'keep_free = 0.8\n' >"$home_settings"
DEVFLOW_GATE_DIR="$gates" expect 0 run verify --wait-max 0
status_json | jq -e '.machine.keep_free == 0.25' >/dev/null || fail "simulation read HOME"
pass "simulated gates ignore the caller's memory reservation"

# A skills swap can remove the entry path after Node has loaded its source.
# A static dependency moves only this disposable copy before its body runs.
mkdir "$tmp/swap"
ln -s "$asset_dir/lib" "$tmp/swap/lib"
ln -s "$asset_dir/devflow-policy.mjs" "$tmp/swap/devflow-policy.mjs"
cp "$runner" "$tmp/swap/gate-runner.mjs"
echo "import './move.mjs'" >>"$tmp/swap/gate-runner.mjs"
echo 'import { renameSync } from "node:fs"; renameSync(process.argv[1], process.argv[1] + ".old")' >"$tmp/swap/move.mjs"
bounded "$tmp/out" "$tmp/err" in_work node "$tmp/swap/gate-runner.mjs" status --json
[ -s "$tmp/out" ] && [ -f "$tmp/swap/gate-runner.mjs.old" ] || fail "runner silently skipped CLI after a skills swap"
ln -s "$runner" "$tmp/linked-runner.mjs"
bounded "$tmp/out" "$tmp/err" in_work node "$tmp/linked-runner.mjs" status --json
[ -s "$tmp/out" ] || fail "runner skipped a symlinked CLI"
pass "the loaded runner remains the entry point across a skills swap or a symlink"

fresh
settings="$machine_root/.config/dev-flow/machine.toml"
mkdir -p "$(dirname "$settings")"
rm "$machine_root/sys/devices/system/cpu/online"
printf 'cores = 2\n' >"$settings"
status_json | jq -e '.machine.capacity.cores == null and .directory.path == null' >/dev/null ||
    fail "a worker cap invented CPU capacity"
expect 0 run verify --wait-max 0
TASK_CONCURRENCY=1 expect 0 run verify --wait-max 0
workers_are "verify 2 2" "verify 1 1"
rm "$settings"
pass "missing CPU probes leave slots unknown and preserve both worker limits"

# Exercise ordinary home lookup without depending on real /proc or /sys.
machine 204800 0 262144 64
cat >"$tmp/host.mjs" <<'HOST'
import fs from "node:fs";
import os from "node:os";
import { syncBuiltinESMExports } from "node:module";
const read = fs.readFileSync;
fs.readFileSync = (file, ...args) => read(/^\/(proc|sys)\//.test(file) ? process.env.FIXTURE + file : file, ...args);
if (process.env.NO_HOME_FIXTURE) os.homedir = () => {
  throw Object.assign(new Error("uv_os_homedir returned ENOENT"), { code: "ERR_SYSTEM_ERROR", info: { code: "ENOENT" } });
};
syncBuiltinESMExports();
HOST
host_runner() (
    cd "$work"
    DEVFLOW_GATE_DIR="$gates" FIXTURE="$machine_root" bounded "$tmp/out" "$tmp/err" node --import "$tmp/host.mjs" "$runner" "$@"
)
host_runner status --json
jq -e '.machine.keep_free == 0.8' "$tmp/out" >/dev/null || fail "ordinary status ignored HOME"
NO_HOME_FIXTURE=1 host_runner status --json
jq -e '.mode == "reserved" and .machine.keep_free == 0.25' "$tmp/out" >/dev/null || fail "reserved status needs HOME"
NO_HOME_FIXTURE=1 host_runner run verify --wait-max 0
rm "$home_settings"
mkdir -p "$work/.config/dev-flow"
printf 'cores = 1\n' >"$work/.config/dev-flow/machine.toml"
relative_exit=0
HOME=. host_runner status || relative_exit=$?
[ "$relative_exit" -eq 125 ] && said err "absolute" || fail "relative HOME allowed checkout settings"
rm "$work/.config/dev-flow/machine.toml"
pass "ordinary hosts read HOME and reserved mode works without a home"

fresh
machine 30000 0 32768 8
printf 'cores = 1\n' >"$work/machine.toml"
baseline="$(status_json)"
jq -e '.directory.named == false and .machine.capacity == {cores:8,memory_mb:24576}' <<<"$baseline" >/dev/null ||
    fail "detection without host settings"
rm "$work/machine.toml"
cat >"$settings" <<EOF
gate_dir = "$gates"
"cores" = 2
memory_mb = 4096
keep_free = 0.125
cost_runs = 3
EOF
status_json | jq -e --arg dir "$gates" '.mode == "reserved" and .directory.path == $dir and
    .machine.keep_mb == 4096 and .machine.capacity == {cores:2,memory_mb:4096}' >/dev/null ||
    fail "host settings missing from status"
DEVFLOW_GATE_PROBE_ROOT="$machine_root" node --input-type=module - "$runner" "$gates" <<'JS'
import assert from 'node:assert/strict'
import { pathToFileURL } from 'node:url'
const listeners = process.stderr.listenerCount('error')
const { namedGateDirectory } = await import(pathToFileURL(process.argv[2]))
assert.equal(process.stderr.listenerCount('error'), listeners)
assert.equal(namedGateDirectory(), process.argv[3])
JS
expect 0 run verify --wait-max 0
said err "reserved mode in $gates" || fail "run ignored machine directory"
TASK_CONCURRENCY=1 expect 0 run verify --wait-max 0
workers_are "verify 2 2" "verify 1 1"
machine 9000 0 32768 8
expect 124 run verify --wait-max 0
said err "gate asks for 8192 MB" || fail "smaller slot budget relaxed live memory check"
mkdir "$tmp/other-gates"
DEVFLOW_GATE_DIR="$tmp/other-gates" DEVFLOW_GATE_KEEP_FREE=0.5 status_json |
    jq -e --arg dir "$tmp/other-gates" '.directory.path == $dir and .machine.keep_free == 0.5' >/dev/null ||
    fail "environment did not override machine file"
printf 'cores = 32\nmemory_mb = 65536\n' >"$settings"
printf '100000 100000\n' >"$machine_root/sys/fs/cgroup/cpu.max"
status_json | jq -e '.machine.capacity == {cores:1,memory_mb:24576}' >/dev/null ||
    fail "machine file raised detected limits"
pass "host settings apply to status and run within detected and operator limits"

fresh
for bad in 'cores = 0' 'cores = 1.5' 'cores =' 'memory_mb = "4"' 'keep_free = 1' 'cost_runs = 33' 'gate_dir = "relative"' 'max_concurrent_full_gates = 9' $'cores = 1\ncores = 2'; do
    printf '%s\n' "$bad" >"$settings"
    expect 125 status --json
    said err "${bad%% *}" || fail "missing key for $bad"
    expect 125 run check --wait-max 0
    said err "${bad%% *}" || fail "run omitted key for $bad"
done
[ ! -e "$STUB_DIR/ran" ] || fail "malformed settings started a gate"
rm "$settings"
printf 'cores = 1\n"cores" = 2\n' >"$settings"
expect 125 status
said err "cores is repeated" || fail "duplicate quoted key missed"
rm "$settings"
ln -s "$tmp/missing-target" "$settings"
expect 125 status
said err "cannot read $settings" || fail "dangling machine link treated as absent"
expect 125 run check --wait-max 0
rm "$settings"
pass "malformed machine settings name the key before starting a gate"

printf 'cores = 1\n' >"$tmp/valid-settings"
ln -s "$tmp/valid-settings" "$settings"
machine 30000 0 32768 8
status_json | jq -e '.machine.capacity.cores == 1' >/dev/null || fail "regular symlink target ignored"
rm "$settings"
mkfifo "$settings"
expect 125 status
said err "regular file" || fail "machine FIFO not refused"
mv "$settings" "$tmp/pipe"
ln -s "$tmp/pipe" "$settings"
expect 125 run check --wait-max 0
said err "regular file" || fail "link to FIFO not refused"
rm "$settings"
for parent in "$machine_root/.config/dev-flow" "$machine_root/.config"; do
    mv "$parent" "$tmp/config-target"
    ln -s "$tmp/missing-target" "$parent"
    expect 125 status
    said err "cannot read $settings" || fail "broken settings directory link ignored"
    rm "$parent"
    mv "$tmp/config-target" "$parent"
done
pass "machine settings follow regular file links and refuse pipes and broken directory links"

fresh
machine 30000 0 32768 8
DEVFLOW_GATE_DIR="$gates" expect 0 run check
expect 0 run security
expect 0 run verify
expect 0 run unclassified
workers_are "check 1 1" "security 2 2" "verify 4 4" "unclassified 4 4"
pass "both worker counts follow the admitted class, including an assumed heavy gate"

for limit in 1 02 4 9 '' 0 -1 1.5 2x; do
    fresh
    machine 30000 0 32768 8
    TASK_CONCURRENCY="$limit" DEVFLOW_GATE_WORKERS=9 expect 0 run verify
    case "$limit" in
    1) want=1 ;;
    02) want=2 ;;
    *) want=4 ;;
    esac
    workers_are "verify $want $want"
    said err "$want worker(s)" || fail "wrong worker announcement for '$limit'"
done
pass "only a smaller positive whole Task limit reduces the two counts"

fresh
machine 30000 0 32768 8
printf '200000 100000\n' >"$machine_root/sys/fs/cgroup/cpu.max"
STUB_MODE=nested DEVFLOW_GATE_DIR="$gates" expect 0 run verify
workers_are "verify 2 2" "check 2 2"
fresh
machine 30000 0 32768 8
PATH="$tmp/no-flock" STUB_MODE=nested-busy expect 0 run verify
workers_are "verify 4 4" "check 4 4"
pass "nested gates inherit the outer counts under a quota and without slots"

fresh
machine 30000 0 32768 8
hold_record "$(slot 1)" '{"format":1,"cores":6,"memory_mb":1}'
DEVFLOW_GATE_DIR="$gates" launch resize run verify --poll 0.1
wait_for "the heavy gate to wait" said resize.err "1 held slot(s) take 6 of 8 core(s)"
printf '400000 100000\n' >"$machine_root/sys/fs/cgroup/cpu.max"
wait_for "the whole-machine warning at the same worker count" said resize.err "verify takes this whole machine (4 core(s), 24576 MB usable)"
printf '200000 100000\n' >"$machine_root/sys/fs/cgroup/cpu.max"
wait_for "the new quota" said resize.err "2 worker(s)"
let_go
ended "$launched"
[ "$ended_status" -eq 0 ] || fail "the gate did not run after the slot was released"
workers_are "verify 2 2"
said resize.err "verify takes this whole machine (2 core(s), 24576 MB usable)" || fail "the warning missed the new quota"
pass "the admitted worker count follows a quota change while waiting"

# ── Usage and settings ──────────────────────────────────────────────────────
fresh
expect 125
said err "usage: gate-runner.mjs run <gate>" || fail "no usage line without a command"
expect 125 run
expect 125 run "Bad Gate"
expect 125 run check --wait-max soon
expect 125 run check --poll 0
expect 125 run check --poll 0.04
expect 125 run check --poll 61
expect 125 run check extra
expect 125 status --nope
# Nothing the caller passes changes the class: there is no option for a policy.
expect 125 run check --policy "$tmp/work-v3/.devflow.toml"
[ ! -e "$STUB_DIR/ran" ] || fail "a refused invocation still ran the gate"
expect 0 run check --poll 0.05
pass "a usage error ends 125 and runs nothing"

for share in 1 1.5 -0.1 25% abc ""; do
    DEVFLOW_GATE_KEEP_FREE="$share" expect 125 run check
    said err "DEVFLOW_GATE_KEEP_FREE" || fail "share '$share' was refused without naming the setting"
    json=0
    DEVFLOW_GATE_KEEP_FREE="$share" status_json >/dev/null 2>&1 || json=$?
    [ "$json" -eq 125 ] || fail "status accepted the share '$share'"
done
[ "$(wc -l <"$STUB_DIR/ran")" -eq 1 ] || fail "a refused share still ran the gate"
DEVFLOW_GATE_KEEP_FREE=0 expect 0 run check
DEVFLOW_GATE_KEEP_FREE=.5 expect 0 run check
pass "a share that is no number from 0 up to 1 is refused, never replaced by the default"
for runs in 0 33 2.5 +1 "" five; do
    DEVFLOW_GATE_COST_RUNS="$runs" expect 125 run verify
    said err DEVFLOW_GATE_COST_RUNS || fail "invalid cost threshold not named"
    DEVFLOW_GATE_COST_RUNS="$runs" expect 125 status
done
DEVFLOW_GATE_COST_RUNS=32 expect 0 status

# ── Exit status, arguments and signals ──────────────────────────────────────
fresh
expect 0 run check -- --flag value
grep -qxF "ran check -- --flag value" "$STUB_DIR/ran" || fail "the arguments did not reach the gate behind --: $(cat "$STUB_DIR/ran")"
[ "$(cat "$tmp/out")" = "gate output check -- --flag value" ] || fail "stdout is not the gate's own: $(cat "$tmp/out")"
# What follows -- is the target's own, so it can never name a second target.
expect 0 run check -- verify
grep -qxF "ran check -- verify" "$STUB_DIR/ran" || fail "an argument was passed to task as a second target"
expect 0 run check
grep -qxF "ran check" "$STUB_DIR/ran" || fail "a gate without arguments was not started plainly"
STUB_MODE=exit:7 expect 7 run check
STUB_MODE=exit:124 expect 124 run check
[ -z "$(slot_files "$own_gates")" ] || fail "a finished gate left its slot behind"
pass "the gate's exit status and output pass through unchanged, its arguments stay its own, and its slot is freed"

[ "$(STUB_MODE=die:TERM ending run check)" = SIGTERM ] || fail "a gate killed by TERM did not end the runner by TERM"
[ "$(STUB_MODE=die:KILL ending run check)" = SIGKILL ] || fail "a gate killed by KILL did not end the runner by KILL"
# Node ignores SIGPIPE, so the runner cannot die by it: it must still not end 0.
[ "$(STUB_MODE=die:PIPE ending run check)" = 141 ] || fail "a gate killed by a signal the runner ignores did not end 141"
[ -z "$(slot_files "$own_gates")" ] || fail "a gate that died by a signal left its slot behind"
pass "a gate that dies by a signal ends the runner the same way, never green"

PATH="$tmp/no-task" expect 127 run check
pass "a missing task ends 127"

# The reader of stderr is gone before the runner writes its first line.
fresh
exec 8> >(:)
wait "$!" 2>/dev/null || true
in_work node "$runner" run check >"$tmp/out" 2>&8 &
closed=$!
started+=("$closed")
exec 8>&-
ended "$closed"
[ "$ended_status" -eq 0 ] || fail "the runner ended $ended_status when nobody read its stderr"
[ "$(cat "$tmp/out")" = "gate output check" ] || fail "the gate did not run to its end when nobody read the runner's stderr"
[ -z "$(slot_files "$own_gates")" ] || fail "a runner whose stderr was closed left its slot behind"
pass "a reader of stderr that went away does not end the runner or fail its gate"

for route in runner group leased pre-pr; do
    fresh
    if [ "$route" = leased ]; then
        DEVFLOW_LEASED_COMMAND=1 STUB_MODE=signals launch signal run check
    elif [ "$route" = pre-pr ]; then
        DEVFLOW_LEASED_PRE_PR=1 STUB_MODE=signals launch signal run check
    else
        STUB_MODE=signals launch signal run check
    fi
    wait_for "the gate to start" entered 1
    wait_for "the gate's command to start" test -e "$STUB_DIR/command-ready"
    # Both lease owners supply a group for the entire gate.
    # Otherwise signals are forwarded to a separate group. Counts alone
    # cannot distinguish two closely spaced signals that merged into one.
    if [ "$route" = leased ] || [ "$route" = pre-pr ]; then
        [ "$(<"$STUB_DIR/gate-group")" = "$launched" ] || fail "nested gate detached from the leased group"
    else
        [ "$(<"$STUB_DIR/gate-group")" != "$launched" ] || fail "the gate runs in the runner's process group"
    fi
    if [ "$route" = runner ]; then
        kill -TERM "$launched"
    else
        kill -TERM -- "-$launched"
    fi
    ended "$launched"
    [ "$ended_status" -eq 42 ] || fail "TERM to the $route: the runner ended $ended_status, not the gate's 42"
    [ "$(grep -cxF 'task TERM' "$STUB_DIR/signals")" -eq 1 ] || fail "TERM to the $route reached the gate $(grep -cxF 'task TERM' "$STUB_DIR/signals") times"
    [ "$(grep -cxF 'command TERM' "$STUB_DIR/signals")" -eq 1 ] || fail "TERM to the $route did not reach the gate's command exactly once"
    [ -z "$(slot_files "$own_gates")" ] || fail "a stopped gate left its slot behind"
done
# Every stop signal is passed on, not only TERM.
for signal in INT HUP QUIT; do
    fresh
    STUB_MODE=signals launch signal run check
    wait_for "the gate to start" entered 1
    kill -s "$signal" "$launched"
    ended "$launched"
    [ "$ended_status" -eq 42 ] || fail "$signal: the runner ended $ended_status, not the gate's 42"
    [ "$(grep -cxF "task $signal" "$STUB_DIR/signals")" -eq 1 ] || fail "$signal did not reach the gate exactly once"
done
pass "a stop signal reaches the gate and its command once, sent to the runner alone or to its group"

# A signal that arrives while the runner is still on its way to starting the
# gate: the first flock call is held back, the signal is sent, then the call
# goes on. The gate has to start and then get that signal. Its shell may not
# have set its traps yet, so it either stops its own way (42) or dies by the
# signal; either way the runner ends as the gate did, after it admitted it.
fresh
: >"$STUB_DIR/delay-flock"
PATH="$tmp/slow-flock:$PATH" STUB_MODE=signals launch early run check
wait_for "the runner to be on its way to the gate" test -e "$STUB_DIR/flock-waiting"
kill -TERM "$launched"
: >"$STUB_DIR/flock-go"
ended "$launched"
said early.err "admitted check" || fail "a signal that came before the gate existed ended the runner before it started the gate"
[ "$ended_status" -eq 42 ] || [ "$ended_status" -eq 143 ] || fail "after an early TERM the runner ended $ended_status"
early_count="$(grep -cxF 'task TERM' "$STUB_DIR/signals" 2>/dev/null || true)"
[ "${early_count:-0}" -le 1 ] || fail "an early TERM reached the gate $early_count times"
[ -z "$(slot_files "$own_gates")" ] || fail "a gate stopped by an early signal left its slot behind"
pass "a stop signal that arrives before the gate exists reaches the gate once it does"

# A stop signal sent to the runner's whole process group also ends the lock
# helper, which the runner runs and waits for. The runner then ends by that
# signal, not with an error: once while it checks its directory at the start,
# and once while it waits beside a held slot. No gate starts, and the runner
# leaves no file of its own behind.
fresh
: >"$STUB_DIR/delay-flock"
PATH="$tmp/slow-flock:$PATH" launch helper-start run check
wait_for "the lock helper of the directory check" test -e "$STUB_DIR/flock-waiting"
kill -TERM -- "-$launched"
ended "$launched"
[ "$ended_status" -eq 143 ] || fail "a stop signal that ended the lock helper at the start ended the runner $ended_status, not by the signal: $(cat "$tmp/helper-start.err")"
# The runner's own line is the proof that it went no further: a gate that was
# started and stopped at once may not have recorded its start.
! said helper-start.err "admitted check" || fail "the runner went on to admit its gate after a stop signal had ended the lock helper: $(cat "$tmp/helper-start.err")"
[ ! -e "$STUB_DIR/ran" ] || fail "a gate started after a stop signal had ended the lock helper"
[ -z "$(find "$own_gates/slots" -type f)" ] || fail "the runner left a file behind: $(find "$own_gates/slots" -type f)"
fresh
hold_record "$(slot 1)" '{"format":1,"cores":1,"memory_mb":1024}'
DEVFLOW_GATE_DIR="$gates" PATH="$tmp/slow-flock:$PATH" launch helper-wait run check --poll 0.1
wait_for "the wait beside the held slot" said helper-wait.err "1 held slot(s) take 1 of 1 core(s)"
: >"$STUB_DIR/delay-flock"
wait_for "the lock helper of a later look" test -e "$STUB_DIR/flock-waiting"
kill -TERM -- "-$launched"
ended "$launched"
[ "$ended_status" -eq 143 ] || fail "a stop signal that ended the lock helper during a wait ended the runner $ended_status, not by the signal: $(cat "$tmp/helper-wait.err")"
! said helper-wait.err "admitted check" || fail "the runner went on to admit its gate after a stop signal had ended the lock helper: $(cat "$tmp/helper-wait.err")"
[ ! -e "$STUB_DIR/ran" ] || fail "a gate started after a stop signal had ended the lock helper"
[ "$(find "$gates/slots" -type f ! -name '*.held' | wc -l)" -eq 1 ] || fail "the runner left a file of its own beside the held slot"
let_go
# The same where the helper is first called for the nested check, and with
# another stop signal than TERM: a hangup. The variable names a file, so the
# runner asks the helper whether somebody holds it.
fresh
: >"$tmp/some-slot.json"
: >"$STUB_DIR/delay-flock"
DEVFLOW_GATE_SLOT="$tmp/some-slot.json" PATH="$tmp/slow-flock:$PATH" launch helper-nested run check
wait_for "the lock helper of the nested check" test -e "$STUB_DIR/flock-waiting"
kill -HUP -- "-$launched"
ended "$launched"
[ "$ended_status" -eq 129 ] || fail "a hangup that ended the lock helper of the nested check ended the runner $ended_status, not by the signal: $(cat "$tmp/helper-nested.err")"
! said helper-nested.err "admitted check" || fail "the runner went on to admit its gate after a hangup had ended the lock helper of the nested check"
! said helper-nested.err "runs inside the slot" || fail "the runner took a helper that a hangup had ended for a held slot"
[ ! -e "$STUB_DIR/ran" ] || fail "a gate started after a hangup had ended the lock helper"
pass "a stop signal that also ends the lock helper ends the runner by that signal, with no gate and no file left"

# While the runner still waits for room there is no gate to stop: it ends by
# the signal and starts nothing.
fresh
machine 100 0.00
launch waiting run check --poll 0.1
wait_for "the wait line" said waiting.err "waiting for room to run check"
# Without --wait-max the wait is four hours, which the line gives in minutes.
said waiting.err "; 240 min left" || fail "the default wait is not four hours: $(cat "$tmp/waiting.err")"
kill -TERM "$launched"
ended "$launched"
[ "$ended_status" -eq 143 ] || fail "a waiting runner sent TERM ended $ended_status"
[ ! -e "$STUB_DIR/ran" ] || fail "a waiting runner that was stopped still started its gate"
pass "a stop signal to a runner that still waits ends it without starting the gate"

# ── Criterion 1: wait without room, start with room ─────────────────────────
# `verify` is heavy: 4 cores and 8192 MB. With 16384 MB the machine keeps 4096
# MB free and the gate asks for half of the rest, 6144 MB, so it needs 10240 MB
# available.
fresh
machine 10000 0.00 16384 4
launch memory run verify --poll 0.1
wait_for "the memory wait line" said memory.err "waiting for room to run verify (heavy): 10000 MB are available, held slots reserve 0 MB, the gate asks for 6144 MB and 4096 MB stay free"
[ ! -e "$STUB_DIR/ran" ] || fail "the heavy gate started without the memory it needs"
machine 12288 0.00 16384 4
ended "$launched"
[ "$ended_status" -eq 0 ] || fail "the heavy gate did not run once memory was free: $(cat "$tmp/memory.err")"
grep -qxF "ran verify" "$STUB_DIR/ran" || fail "the heavy gate did not start once memory was free"
pass "a heavy gate waits while the machine lacks its memory and starts when it has room"

fresh
machine 16000 0.00 16384 4
hold_record "$(slot 1)" '{"format":1,"cores":2,"memory_mb":1024}'
DEVFLOW_GATE_DIR="$gates" launch cores run verify --poll 0.1
wait_for "the cores wait line" said cores.err "waiting for room to run verify (heavy): 1 held slot(s) take 2 of 4 core(s)"
[ ! -e "$STUB_DIR/ran" ] || fail "the heavy gate started although the cores it needs were taken"
let_go
ended "$launched"
[ "$ended_status" -eq 0 ] || fail "the heavy gate did not run once the cores were free: $(cat "$tmp/cores.err")"
pass "a heavy gate waits while the cores it needs are taken and starts when they are free"

# The two live readings. Each asks for what the class needs, but never for
# more than half of the machine: for memory that is what is left after the
# kept share, for the load it is the machine's processors. The table gives,
# for nothing held and a share of 0.25, the least available memory and the
# load a gate starts below. Every run has a machine and a home of its own,
# so the runs of a row go side by side.
table_runs=()
table_run() { # <name> <expected status> <gate> <available MB> <load> <total MB> <processors>
    local dir="$tmp/table/$1"
    mkdir -p "$dir/home"
    (machine_root="$dir/machine" && machine "$4" "$5" "$6" "$7")
    echo "$2" >"$dir/expected"
    (cd "$work" && HOME="$dir/home" DEVFLOW_GATE_PROBE_ROOT="$dir/machine" exec node "$runner" run "$3" --wait-max 0) >"$dir/out" 2>"$dir/err" &
    table_runs+=("$!:$1")
    started+=("$!")
}
table_row() { # <processors> <total MB> then, for check, security and verify: <memory> <load>
    local processors=$1 total=$2 gate memory load name entry
    shift 2
    for gate in check security verify; do
        memory=$1
        load=$2
        shift 2
        name="$processors-$total-$gate"
        table_run "$name-memory-short" 124 "$gate" "$((memory - 1))" 0.00 "$total" "$processors"
        table_run "$name-memory-there" 0 "$gate" "$memory" 0.00 "$total" "$processors"
        table_run "$name-load-below" 0 "$gate" "$total" "$((load - 1)).99" "$total" "$processors"
        table_run "$name-load-reached" 124 "$gate" "$total" "$load.00" "$total" "$processors"
    done
    for entry in "${table_runs[@]}"; do
        name="${entry#*:}"
        ended "${entry%%:*}"
        [ "$ended_status" -eq "$(<"$tmp/table/$name/expected")" ] ||
            fail "table $name: ended $ended_status, expected $(<"$tmp/table/$name/expected"): $(<"$tmp/table/$name/err")"
    done
    table_runs=()
    return 0
}
fresh
table_row 2 3900 1999 2 2438 2 2438 2
table_row 4 11000 3774 4 5822 3 6875 3
table_row 4 15900 4999 4 7047 3 9938 3
table_row 6 15900 4999 6 7047 5 9938 4
table_row 8 7900 2999 8 4938 7 4938 5
table_row 28 48128 13056 28 15104 27 20224 25
pass "each class starts at the memory and below the load of the table, on six machines, and waits just short of them"

# The load belongs to the whole machine: a container held to four cores on a
# machine of 32 processors is measured against the machine. The half that
# bounds what a gate asks for is half of the machine's processors too, not of
# the quota: `verify` asks for its four cores, starts at a load below 29 and
# waits from there on.
fresh
machine 16000 20.00 16384 32
printf '400000 100000\n' >"$machine_root/sys/fs/cgroup/cpu.max"
expect 0 run verify --wait-max 0
status_json | jq -e '.machine.processors == 32 and .machine.capacity.cores == 4' >/dev/null || fail "a quota did not lower the cores, or lowered the processors"
machine 16000 28.99 16384 32
printf '400000 100000\n' >"$machine_root/sys/fs/cgroup/cpu.max"
expect 0 run verify --wait-max 0
machine 16000 29.00 16384 32
printf '400000 100000\n' >"$machine_root/sys/fs/cgroup/cpu.max"
expect 124 run verify --wait-max 0
said err "the load is 29 on 32 processor(s), held slots reserve 0 core(s) and the gate asks for 4" || fail "under a quota the gate did not ask for its own cores of the machine's processors"
# Without slots the readings are asked the same: nothing is skipped for a
# class larger than the machine.
machine 8000 15.00 8192 2
PATH="$tmp/no-flock" expect 124 run verify --wait-max 0
said err "the load is 15 on 2 processor(s), held slots reserve 0 core(s) and the gate asks for 1" || fail "a gate larger than the machine did not wait on a busy machine without slots"
machine 100 0.00 10240 2
PATH="$tmp/no-flock" expect 124 run verify --wait-max 0
said err "100 MB are available, held slots reserve 0 MB, the gate asks for 3840 MB and 2560 MB stay free" || fail "a gate larger than the machine did not wait for memory without slots"
pass "a quota is never set against the machine's load or halved for what a gate asks, and no reading is skipped where no slots are taken"

# Every gate, of every class, takes off what all held slots reserve. Eight
# processors, a load of 4, and a held slot of four cores: a heavy, a medium
# and a light gate all wait.
fresh
machine 30000 4.00 32768 8
hold_record "$(slot 1)" '{"format":1,"cores":4,"memory_mb":1024}'
DEVFLOW_GATE_DIR="$gates" launch reserved-cores run verify --poll 0.1
wait_for "the load wait line" said reserved-cores.err "waiting for room to run verify (heavy): the load is 4 on 8 processor(s), held slots reserve 4 core(s) and the gate asks for 4"
# The heavy runner goes on looking, under the admission lock. A run with no
# time to wait that found the lock busy at every try decided nothing, so it is
# repeated until it has looked.
looked() { # looked <status> <runner arguments>
    local runs=0
    while :; do
        expect "$@"
        said err "another runner is deciding" || break
        runs=$((runs + 1))
        [ "$runs" -lt 20 ] || fail "in 20 runs the runner never got the admission lock beside one runner that waits: $*"
    done
    return 0
}
DEVFLOW_GATE_DIR="$gates" looked 124 run security --wait-max 0
said err "the load is 4 on 8 processor(s), held slots reserve 4 core(s) and the gate asks for 2" || fail "a medium gate did not count the reserved cores"
DEVFLOW_GATE_DIR="$gates" looked 124 run check --wait-max 0
said err "the load is 4 on 8 processor(s), held slots reserve 4 core(s) and the gate asks for 1" || fail "a light gate did not count the reserved cores"
[ ! -e "$STUB_DIR/ran" ] || fail "a gate was admitted into processors that a slot had reserved"
machine 30000 0.50 32768 8
ended "$launched"
[ "$ended_status" -eq 0 ] || fail "the heavy gate did not run once the load fell"
let_go
pass "cores that a held slot reserves are not free for the next gate, whatever its class"

# Beside a held heavy slot, with 18808 MB of 48128 MB available, nothing
# starts: the slot reserves 8192 MB and 12032 MB stay free. `check` starts
# from 21248 MB on. That a light gate may wait for what a running `verify`
# reserved and already uses is the price of a rule without gaps.
fresh
machine 18808 0.00 48128 28
hold_record "$(slot 1)" '{"format":1,"cores":4,"memory_mb":8192}'
DEVFLOW_GATE_DIR="$gates" expect 124 run verify --wait-max 0
said err "18808 MB are available, held slots reserve 8192 MB, the gate asks for 8192 MB and 12032 MB stay free" || fail "a second heavy gate did not count the reserved memory"
DEVFLOW_GATE_DIR="$gates" expect 124 run security --wait-max 0
DEVFLOW_GATE_DIR="$gates" expect 124 run check --wait-max 0
said err "18808 MB are available, held slots reserve 8192 MB, the gate asks for 1024 MB and 12032 MB stay free" || fail "a light gate did not count the memory a heavy slot reserves"
machine 21247 0.00 48128 28
DEVFLOW_GATE_DIR="$gates" expect 124 run check --wait-max 0
machine 21248 0.00 48128 28
DEVFLOW_GATE_DIR="$gates" expect 0 run check --wait-max 0
let_go
pass "beside a held heavy slot every class counts what it reserves, and a light gate starts once that is covered"

# Mixed classes started together, in both orders, at the default share: 17000
# MB are available of 32768 MB, of which 8192 MB stay free. The first gate
# starts, and the second waits for what the first reserved and has not used
# yet. Both together would leave less than the kept share.
mixed() { # mixed <first gate> <second gate> <MB the first reserves> <MB the second asks for>
    fresh
    machine 17000 0.00 32768 8
    STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch "mixed-$1" run "$1"
    wait_for "$1 to start" entered 1
    DEVFLOW_GATE_DIR="$gates" expect 124 run "$2" --wait-max 0
    said err "17000 MB are available, held slots reserve $3 MB, the gate asks for $4 MB and 8192 MB stay free" ||
        fail "$2 started beside $1, or waited for another reason: $(<"$tmp/err")"
    entered 1 || fail "$2 was admitted beside $1 into memory that does not hold both"
    : >"$STUB_DIR/release"
    ended "$launched"
    [ "$ended_status" -eq 0 ] || fail "$1 ended $ended_status"
    return 0
}
mixed verify security 8192 3072
mixed security verify 3072 8192
mixed verify check 8192 1024
mixed check verify 1024 8192
pass "of two gates of different classes started together, the second waits for what the first reserved, in either order"

# Two heavy gates started together count each other: 25000 MB available, 8192
# MB reserved by the first, 8192 MB asked and 12032 MB kept leave nothing.
fresh
machine 25000 0.00 48128 28
STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch heavy1 run verify --poll 0.1
heavy1=$launched
STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch heavy2 run verify --poll 0.1
heavy2=$launched
wait_for "one of the two heavy gates to start" entered 1
wait_for "the other to wait for memory" grep -qF "25000 MB are available, held slots reserve 8192 MB, the gate asks for 8192 MB and 12032 MB stay free" "$tmp/heavy1.err" "$tmp/heavy2.err"
entered 1 || fail "two heavy gates were admitted into the memory of one"
machine 40000 0.00 48128 28
wait_for "the second heavy gate to start once memory is free" entered 2
: >"$STUB_DIR/release"
ended "$heavy1"
[ "$ended_status" -eq 0 ] || fail "the first of two heavy gates ended $ended_status"
ended "$heavy2"
[ "$ended_status" -eq 0 ] || fail "the second of two heavy gates ended $ended_status"
pass "two heavy gates started together count each other"

# Ten light gates where the memory has room for one: they count each other
# and go one at a time, although there are cores for all of them.
fresh
machine 3500 0.00 8192 16
ten=()
for i in 1 2 3 4 5 6 7 8 9 10; do
    STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch "ten$i" run check --poll 0.1
    ten+=("$launched")
done
nine_wait() {
    [ "$(grep -lF 'held slots reserve 1024 MB, the gate asks for 1024 MB' "$tmp"/ten*.err 2>/dev/null | wc -l)" -eq 9 ]
}
wait_for "one light gate to be admitted" entered 1
wait_for "the other nine to wait for memory" nine_wait
entered 1 || fail "more than one light gate was admitted into the memory of one"
: >"$STUB_DIR/release"
for pid in "${ten[@]}"; do
    ended "$pid"
    [ "$ended_status" -eq 0 ] || fail "one of ten light gates ended $ended_status"
done
[ "$(wc -l <"$STUB_DIR/ran")" -eq 10 ] || fail "not every one of ten light gates ran"
[ ! -e "$STUB_DIR/overlap" ] || fail "two light gates ran in the memory of one"
pass "ten light gates with memory for one count each other and run one at a time"

# A CPU quota is read anew at every look: a gate that waits under a quota of
# one core starts when the quota is raised.
fresh
machine 8000 0.00 8192 4
printf '100000 100000\n' >"$machine_root/sys/fs/cgroup/cpu.max"
hold_record "$(slot 1)" '{"format":1,"cores":1,"memory_mb":1}'
DEVFLOW_GATE_DIR="$gates" launch quota run check --poll 0.1
wait_for "the wait under the quota" said quota.err "1 held slot(s) take 1 of 1 core(s)"
[ ! -e "$STUB_DIR/ran" ] || fail "the gate started although the quota left it no core"
printf '400000 100000\n' >"$machine_root/sys/fs/cgroup/cpu.max"
ended "$launched"
[ "$ended_status" -eq 0 ] || fail "the gate did not run once the quota was raised"
let_go
pass "a CPU quota that is raised during a wait lets the gate start"

# The slots count the sum of what is held, not the largest.
fresh
machine 30000 0.00 32768 8
hold_record "$(slot 1)" '{"format":1,"cores":3,"memory_mb":1024}'
hold_record "$(slot 2)" '{"format":1,"cores":3,"memory_mb":1024}'
DEVFLOW_GATE_DIR="$gates" expect 124 run verify --wait-max 0
said err "2 held slot(s) take 6 of 8 core(s)" || fail "two held slots were not added up in cores"
let_go
hold_record "$(slot 1)" '{"format":1,"cores":1,"memory_mb":9000}'
hold_record "$(slot 2)" '{"format":1,"cores":1,"memory_mb":9000}'
DEVFLOW_GATE_DIR="$gates" expect 124 run verify --wait-max 0
said err "2 held slot(s) take 18000 of 24576 MB" || fail "two held slots were not added up in memory"
let_go
# The two live readings take off the sum as well, and a heavy gate counts the
# slots of smaller classes in it. A light and a medium slot are held: 3 cores
# and 4096 MB. On 16 processors `verify` starts at a load of 9 and waits at 10;
# of 32768 MB it starts with 20480 MB available and waits with one less.
machine 20480 9.00 32768 16
hold_record "$(slot 1)" '{"format":1,"cores":1,"memory_mb":1024}'
hold_record "$(slot 2)" '{"format":1,"cores":2,"memory_mb":3072}'
DEVFLOW_GATE_DIR="$gates" expect 0 run verify --wait-max 0
machine 20480 10.00 32768 16
DEVFLOW_GATE_DIR="$gates" expect 124 run verify --wait-max 0
said err "the load is 10 on 16 processor(s), held slots reserve 3 core(s) and the gate asks for 4" || fail "the load check did not take off the sum of the cores of two smaller slots"
machine 20479 9.00 32768 16
DEVFLOW_GATE_DIR="$gates" expect 124 run verify --wait-max 0
said err "20479 MB are available, held slots reserve 4096 MB, the gate asks for 8192 MB and 8192 MB stay free" || fail "the memory check did not take off the sum of the memory of two smaller slots"
let_go
pass "two held slots count with their sum, in the slots and in both live readings"

# The exit status of flock that means a conflict is the only one read as
# held. Any other failure ends the runner and names it.
fresh
DEVFLOW_GATE_DIR="$gates" PATH="$tmp/broken-flock:$PATH" expect 125 run check --wait-max 0
said err "flock ended with status 2" || fail "a failing flock was not named: $(cat "$tmp/err")"
# A flock that is killed has no status at all, and is no held lock either.
BROKEN_FLOCK=signal DEVFLOW_GATE_DIR="$gates" PATH="$tmp/broken-flock:$PATH" expect 125 run check --wait-max 0
said err "flock ended with SIGKILL" || fail "a killed flock was not named: $(cat "$tmp/err")"
[ ! -e "$STUB_DIR/ran" ] || fail "a gate started although flock failed"
pass "a flock that fails for another reason than a conflict ends the runner with 125"

# The deadline is fixed when the wait starts. Memory and load take turns as
# the reason for waiting here, for as long as the runner lives, and it still
# ends at its deadline. The reading changes only after the runner has printed
# the reason for the present one, so every wait line is a look of its own, and
# two looks are at least one poll apart: more lines than fit before the
# deadline show a deadline that started again, however slow the machine is.
# A run in which a slow machine let the runner print fewer than two reasons
# shows nothing: it is repeated with twice the time, never read as a failure.
deadline_lines() {
    local lines
    lines="$(grep -cF "waiting for room to run check" "$tmp/deadline.err" 2>/dev/null || true)"
    echo "${lines:-0}"
}
deadline_step() { # <lines seen so far>: the runner printed another reason, or ended
    finished "$launched" || [ "$(deadline_lines)" -gt "$1" ]
}
deadline_run() { # <seconds to wait>: returns 1 when the reason never changed during the wait
    local seconds=$1 seen=0
    fresh
    machine 100 5.00
    launch deadline run check --wait-max "$seconds" --poll 0.1
    while :; do
        wait_for "the runner's next reason, or its end" deadline_step "$seen"
        ! finished "$launched" || break
        seen=$((seen + 1))
        [ "$seen" -le "$((seconds * 10 + 10))" ] ||
            fail "the runner printed $seen reasons, one poll of 0.1 s apart, within a wait of $seconds s: its deadline started again"
        if [ "$((seen % 2))" -eq 1 ]; then machine 8000 5.00; else machine 100 5.00; fi
    done
    ended "$launched"
    [ "$ended_status" -eq 124 ] || fail "a runner whose reason kept changing ended $ended_status: $(cat "$tmp/deadline.err")"
    said deadline.err "check was not admitted within $seconds s and did not start" || fail "the runner did not end at its deadline of $seconds s: $(cat "$tmp/deadline.err")"
    [ ! -e "$STUB_DIR/ran" ] || fail "a gate started although it never had room"
    [ "$(deadline_lines)" -ge 2 ] || return 1
    said deadline.err "MB are available" || fail "memory was never the reason in the deadline case"
    said deadline.err "the load is 5" || fail "the load was never the reason in the deadline case"
    return 0
}
deadline_seconds=2
until deadline_run "$deadline_seconds"; do
    deadline_seconds=$((deadline_seconds * 2))
    [ "$deadline_seconds" -le 256 ] || fail "the runner never printed two reasons before its deadline, with up to 256 s to wait"
done
pass "the deadline does not start again when the reason for waiting changes"

# ── Criterion 3: best-effort mode is stated, and waits on machine load ──────
fresh
machine 8000 1.20
launch load run check --poll 0.1
wait_for "the load wait line" said load.err "waiting for room to run check (light): the load is 1.2 on 1 processor(s), held slots reserve 0 core(s) and the gate asks for 0.5"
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
# Another runner deciding for a moment is no look of this runner's own: with no
# time to wait it still looks once the lock is free. The lock is let go when
# the runner makes its second try at it, which shows that the first try, which
# found the lock busy, did not end it. A runner that had made all its tries
# before a slow machine let the lock go shows nothing, and the run is repeated.
lock_tries() {
    local tries=0
    [ ! -e "$STUB_DIR/lock-tries" ] || tries="$(wc -l <"$STUB_DIR/lock-tries")"
    echo "$tries"
}
tried_twice() { # the runner made its second try at the lock, or ended
    finished "$launched" || [ "$(lock_tries)" -ge 2 ]
}
moments=0
while :; do
    moments=$((moments + 1))
    rm -f "$STUB_DIR/lock-tries"
    hold_record "$gates/admission.lock" ''
    DEVFLOW_GATE_DIR="$gates" PATH="$tmp/counted-flock:$PATH" launch moment run check --wait-max 0
    wait_for "the runner's second try at the busy lock" tried_twice
    let_go
    ended "$launched"
    [ "$ended_status" -ne 0 ] || break
    [ "$ended_status" -eq 124 ] || fail "a runner beside a lock held for a moment ended $ended_status: $(cat "$tmp/moment.err")"
    [ "$(lock_tries)" -ge 2 ] || fail "a runner with no time to wait gave up at its first try because another runner was deciding: $(cat "$tmp/moment.err")"
    [ "$moments" -lt 20 ] || fail "in 20 runs a runner with no time to wait never outlasted a lock that was let go at its second try: $(cat "$tmp/moment.err")"
done
pass "the configured share of memory stays free, and a wait ends at its deadline without starting the gate"

fresh
json="$(DEVFLOW_GATE_DIR="$gates" status_json)"
jq -e --arg dir "$gates" '.format == 1 and .mode == "reserved" and .directory == {path: $dir, named: true}
    and .machine.processors == 1 and .machine.memory_total_mb == 8192 and .machine.memory_available_mb == 8000
    and .machine.keep_free == 0.25 and .machine.capacity == {cores: 1, memory_mb: 6144} and .machine.unread == []
    and .classes.heavy == {cores: 4, memory_mb: 8192} and .slots == {held: [], blocked: []}
    and (.statement | startswith("gate runner: reserved mode in " + $dir + ": a gate started through the runner takes a slot there before it starts, unless it is nested"))' <<<"$json" >/dev/null ||
    fail "status with a named directory: $json"
[ "$(DEVFLOW_GATE_DIR="$gates" status_text)" = "$(jq -r .statement <<<"$json")" ] ||
    fail "status without --json is not the statement"
old_umask="$(umask)"
umask 077
STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch reserved run check
umask "$old_umask"
wait_for "the gate to start" entered 1
said reserved.err "reserved mode in $gates" || fail "the run did not state reserved mode"
jq -e '.format == 1 and .gate == "check" and .class == "light" and .cores == 1 and .memory_mb == 1024' "$(slot_files)" >/dev/null ||
    fail "the slot record: $(cat "$(slot_files)")"
# Whatever the umask, another user's runner has to open the slot record and
# the admission lock.
[ -n "$(find "$(slot_files)" -perm 644)" ] || fail "another user's runner could not open the slot record"
[ -n "$(find "$gates/admission.lock" -perm 644)" ] || fail "another user's runner could not open the admission lock"
DEVFLOW_GATE_DIR="$gates" status_json | jq -e '.slots.held | length == 1 and .[0].gate == "check"' >/dev/null || fail "status does not list the held slot"
: >"$STUB_DIR/release"
ended "$launched"
[ "$ended_status" -eq 0 ] || fail "the held gate ended $ended_status"
[ -z "$(slot_files)" ] || fail "a finished gate left its slot in the named directory"
# The lock is opened for reading once it exists. Root opens every file, so the
# case means nothing there.
if [ "$(id -u)" -ne 0 ]; then
    chmod 444 "$gates/admission.lock"
    DEVFLOW_GATE_DIR="$gates" expect 0 run check
fi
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
# The check of a directory does what an attempt does: it lists the slots and
# opens the admission lock. Root reads every directory, so the cases mean
# nothing there.
if [ "$(id -u)" -ne 0 ]; then
    chmod 333 "$gates/slots"
    json="$(DEVFLOW_GATE_DIR="$gates" status_json 2>&1)" || fail "status could not run with a slots directory that cannot be listed: $json"
    chmod 755 "$gates/slots"
    jq -e '.mode == "best-effort" and (.reason | contains("cannot be used: EACCES"))' <<<"$json" >/dev/null || fail "a slots directory that cannot be listed: $json"
    : >"$gates/admission.lock"
    chmod 000 "$gates/admission.lock"
    json="$(DEVFLOW_GATE_DIR="$gates" status_json 2>&1)" || fail "status could not run with an admission lock that cannot be opened: $json"
    DEVFLOW_GATE_DIR="$gates" expect 0 run check
    chmod 644 "$gates/admission.lock"
    jq -e '.mode == "best-effort" and (.reason | contains("cannot be used: EACCES"))' <<<"$json" >/dev/null || fail "an admission lock that cannot be opened: $json"
    ! said err "reserved mode" || fail "a directory whose admission lock cannot be opened read as reserved"
fi
pass "a named directory that cannot be used never reads as reserved, and the reason is stated"

# The runner looks at nothing in `slots` but its own kind of file, and deletes
# nothing else: not a JSON file of somebody else, and not a pipe, which a
# reader would wait on for ever.
fresh
printf '{"mine":true}\n' >"$gates/slots/notes.json"
mkfifo "$gates/slots/pipe.json"
: >"$(slot 9)"
DEVFLOW_GATE_DIR="$gates" status_json | jq -e '.slots == {held: [], blocked: []}' >/dev/null || fail "status counted a file that is no slot"
DEVFLOW_GATE_DIR="$gates" expect 0 run check
[ "$(cat "$gates/slots/notes.json")" = '{"mine":true}' ] || fail "a file that is no slot was deleted or changed"
[ -p "$gates/slots/pipe.json" ] || fail "a pipe that is no slot was removed"
[ ! -e "$(slot 9)" ] || fail "a slot file nobody holds was kept"
pass "only files named as slots are read or removed"

# ── Every unreadable reading ────────────────────────────────────────────────
unread() { # unread <jq array literal>: the mode is best-effort with no slots
    json="$(DEVFLOW_GATE_DIR="$gates" status_json)"
    jq -e --argjson unread "$1" '.mode == "best-effort" and .directory.path == null and .machine.unread == $unread' <<<"$json" >/dev/null ||
        fail "unread $1: $json"
    return 0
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
printf '1.50 0.00 0.00 1/100 1\n' >"$machine_root/proc/loadavg"
DEVFLOW_GATE_DIR="$gates" expect 124 run check --wait-max 0
said err "the load is 1.5" || fail "the load was not checked when memory cannot be read"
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
machine 8000 5.00
rm "$machine_root/sys/devices/system/cpu/online"
unread '["processors"]'
expect 0 run check --wait-max 0
rm "$machine_root/proc/meminfo" "$machine_root/proc/loadavg"
unread '["memory","load","processors"]'
expect 0 run check
pass "a value that cannot be read is reported unread: no slots, best-effort, the other values still checked"

# A reading that was there at the start and vanishes during a wait is a reason
# to wait, not a pass.
fresh
hold_record "$(slot 1)" '{"format":1,"cores":1,"memory_mb":1024}'
DEVFLOW_GATE_DIR="$gates" launch vanish run check --poll 0.1
wait_for "the wait behind the held slot" said vanish.err "1 held slot(s) take 1 of 1 core(s)"
rm "$machine_root/proc/meminfo"
wait_for "the vanished reading to be noticed" said vanish.err "memory cannot be read any more"
let_go
# The waiting runner removes the dead slot at its next look, which shows that
# it looked again with the slot free and the reading still gone.
wait_for "a later look without the reading" test ! -e "$(slot 1)"
[ ! -e "$STUB_DIR/ran" ] || fail "the gate started when a reading vanished during its wait"
machine 8000 0.00
ended "$launched"
[ "$ended_status" -eq 0 ] || fail "the gate did not run once the reading was back"

# looked_again <directory>: a runner that waits removes a slot file nobody
# holds at its next look, which shows that it looked after this point.
looked_again() {
    local marker="$1/slots/00000000-0000-4000-8000-999999999999.slot.json"
    : >"$marker"
    wait_for "a waiting runner's next look" test ! -e "$marker"
}
cgroup="$machine_root/sys/fs/cgroup"

# The load vanishes while a gate waits for memory, and then memory is free.
fresh
machine 3000 0.00
launch vanish-load run check --poll 0.1
wait_for "the wait for memory" said vanish-load.err "3000 MB are available"
rm "$machine_root/proc/loadavg"
wait_for "the vanished load to be noticed" said vanish-load.err "load cannot be read any more"
printf 'MemTotal:       8388608 kB\nMemAvailable:   8192000 kB\n' >"$machine_root/meminfo.new"
mv "$machine_root/meminfo.new" "$machine_root/proc/meminfo"
looked_again "$own_gates"
[ ! -e "$STUB_DIR/ran" ] || fail "the gate started when the load vanished during its wait"
machine 8000 0.00
ended "$launched"
[ "$ended_status" -eq 0 ] || fail "the gate did not run once the load was back"

pass "memory or load that vanishes during a wait keeps the gate waiting"

# A limit or a quota is read anew at every look: one that is lifted while a
# gate waits under it no longer holds the gate up.
fresh
printf '4294967296\n' >"$cgroup/memory.max"
printf '4189061120\n' >"$cgroup/memory.current"
printf 'inactive_file 0\n' >"$cgroup/memory.stat"
launch lifted run check --poll 0.1
wait_for "the wait under the limit" said lifted.err "101 MB are available"
[ ! -e "$STUB_DIR/ran" ] || fail "the gate started under a limit that left it no memory"
rm "$cgroup/memory.max"
ended "$launched"
[ "$ended_status" -eq 0 ] || fail "the gate did not run once the limit was lifted"
pass "a control group limit that is lifted during a wait no longer holds the gate up"

fresh
printf '4294967296\n' >"$cgroup/memory.max"
printf '2147483648\n' >"$cgroup/memory.current"
printf 'anon 1073741824\ninactive_file 1073741824\nactive_file 0\n' >"$cgroup/memory.stat"
status_json | jq -e '.machine.memory_total_mb == 4096 and .machine.memory_available_mb == 3072 and .machine.capacity.memory_mb == 3072 and .machine.unread == []' >/dev/null ||
    fail "a control group limit was not applied, or its file cache was counted as use"
# The machine's own available memory still counts under a limit.
machine 1000 0.00
printf '4294967296\n' >"$cgroup/memory.max"
printf '1073741824\n' >"$cgroup/memory.current"
printf 'inactive_file 0\n' >"$cgroup/memory.stat"
status_json | jq -e '.machine.memory_total_mb == 4096 and .machine.memory_available_mb == 1000' >/dev/null ||
    fail "under a limit the machine's own available memory was not counted"
# Use never reads as less than nothing.
machine 8000 0.00
printf '4294967296\n' >"$cgroup/memory.max"
printf '1073741824\n' >"$cgroup/memory.current"
printf 'inactive_file 2147483648\n' >"$cgroup/memory.stat"
status_json | jq -e '.machine.memory_available_mb == 4096' >/dev/null || fail "more inactive file cache than use gave more memory than the limit"
rm "$cgroup/memory.stat"
status_json | jq -e '.machine.unread == ["memory"] and .machine.memory_total_mb == null' >/dev/null || fail "use under a limit could not be read, and memory was still reported"
printf 'inactive_file 0\n' >"$cgroup/memory.stat"
rm "$cgroup/memory.current"
status_json | jq -e '.machine.unread == ["memory"]' >/dev/null || fail "use under a limit could not be read, and memory was still reported"
printf 'max\n' >"$cgroup/memory.max"
status_json | jq -e '.machine.memory_total_mb == 8192 and .machine.memory_available_mb == 8000 and .machine.unread == []' >/dev/null || fail "an unlimited control group changed the reading"
machine 8000 0.00 8192 8
status_json | jq -e '.machine.processors == 8 and .machine.capacity.cores == 8' >/dev/null || fail "the cores are not the machine's processors without a control group"
printf '0-3\n' >"$cgroup/cpuset.cpus.effective"
status_json | jq -e '.machine.processors == 8 and .machine.capacity.cores == 4' >/dev/null || fail "the control group's processors did not lower the cores"
printf '250000 100000\n' >"$cgroup/cpu.max"
status_json | jq -e '.machine.capacity.cores == 2' >/dev/null || fail "a CPU quota did not lower the cores"
# A quota below one core still gives one core.
printf '50000 100000\n' >"$cgroup/cpu.max"
status_json | jq -e '.machine.capacity.cores == 1' >/dev/null || fail "a CPU quota below one core did not give one core"
for quota in 'max 100000' 'lots'; do
    printf '%s\n' "$quota" >"$cgroup/cpu.max"
    status_json | jq -e '.machine.capacity.cores == 4' >/dev/null || fail "CPU quota '$quota' changed the cores"
done
pass "the control group's memory limit, processors and CPU quota lower the machine, and an unlimited or unreadable one does not"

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
    return 0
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

# The step that decides the race: a runner's own slot exists and is locked
# before it releases the admission lock. Locking a new slot is slow here, so a
# runner that let go of the admission lock first would be overtaken by the
# others, who would find its slot unlocked.
fresh
PATH="$tmp/slow-slot:$PATH" race_start
# Settled: five runners wait behind one, or more than one gate got in.
settled() {
    five_wait || [ "$(find "$STUB_DIR" -name 'entered.*' | wc -l)" -gt 1 ]
}
wait_for "the race to settle" settled
entered 1 || fail "more than one gate was admitted while a slot was being locked"
race_finish
[ "$(wc -l <"$STUB_DIR/ran")" -eq 6 ] || fail "not every racing gate ran with a slow slot lock"
[ ! -e "$STUB_DIR/overlap" ] || fail "two gates were inside the same room while a slot was being locked"
pass "a slot is created and locked before the admission lock is released"

# Two starts close together, with cores for both and memory for one. What the
# first slot reserves is not free for the second, although the first gate has
# used none of it yet. `security` is medium: 8000 MB available, 3072 MB
# reserved, 3072 MB needed and 4096 MB kept leave nothing.
fresh
machine 8000 0.00 16384 4
STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch pair1 run security --poll 0.1
pair1=$launched
STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch pair2 run security --poll 0.1
pair2=$launched
wait_for "one of the two gates to start" entered 1
wait_for "the other to wait for memory" grep -qF "8000 MB are available, held slots reserve 3072 MB, the gate asks for 3072 MB and 4096 MB stay free" "$tmp/pair1.err" "$tmp/pair2.err"
entered 1 || fail "two gates were admitted into the memory of one"
machine 16000 0.00 16384 4
wait_for "the second gate to start once memory is free" entered 2
: >"$STUB_DIR/release"
ended "$pair1"
[ "$ended_status" -eq 0 ] || fail "the first of two gates ended $ended_status"
ended "$pair2"
[ "$ended_status" -eq 0 ] || fail "the second of two gates ended $ended_status"
pass "of two gates started together, the second waits for the memory the first has reserved and not yet used"

# The same rule with written readings: 17000 MB available on 32768 MB, of which
# 8192 MB stay free; a held slot reserves 8192 MB; a heavy gate needs 8192 MB.
fresh
machine 17000 0.00 32768 8
hold_record "$(slot 1)" '{"format":1,"cores":4,"memory_mb":8192}'
DEVFLOW_GATE_DIR="$gates" launch reserve run verify --poll 0.1
wait_for "the memory wait line" said reserve.err "waiting for room to run verify (heavy): 17000 MB are available, held slots reserve 8192 MB, the gate asks for 8192 MB and 8192 MB stay free"
[ ! -e "$STUB_DIR/ran" ] || fail "a second heavy gate was admitted into reserved memory"
machine 24576 0.00 32768 8
ended "$launched"
[ "$ended_status" -eq 0 ] || fail "the heavy gate did not run once the reserved memory was covered"
let_go
pass "memory that a held slot reserves is not free for the next gate"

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
reaped "$first"
wait_for "the second gate to start" entered 2
[ ! -e "$dead_slot" ] || fail "the dead owner's slot file was not removed"
[ "$(slot_files | wc -l)" -eq 1 ] || fail "the survivor does not hold exactly one slot"
: >"$STUB_DIR/release"
ended "$launched"
[ "$ended_status" -eq 0 ] || fail "the second gate ended $ended_status"
pass "a holder killed with SIGKILL frees its room, and the next runner removes its slot"

# ── A damaged record and a newer record ─────────────────────────────────────
fresh
hold_record "$(slot 1)" 'not json {'
DEVFLOW_GATE_DIR="$gates" expect 124 run check --wait-max 0
said err "a held slot record cannot be read: $(slot 1)" || fail "a damaged held record was not named"
[ ! -e "$STUB_DIR/ran" ] || fail "a gate started beside a held record nobody can read"
[ "$(cat "$(slot 1)")" = 'not json {' ] || fail "a damaged held record was rewritten"
DEVFLOW_GATE_DIR="$gates" status_json | jq -e --arg file "$(slot 1)" '.slots.blocked == [$file]' >/dev/null || fail "status does not name the damaged record"
let_go
DEVFLOW_GATE_DIR="$gates" expect 0 run check
[ ! -e "$(slot 1)" ] || fail "a record nobody holds was kept"
# A record this user cannot open may be held, so it blocks too. Root opens
# every file, so the case means nothing there.
if [ "$(id -u)" -ne 0 ]; then
    hold_record "$(slot 2)" '{"format":1,"cores":0,"memory_mb":0}'
    chmod 000 "$(slot 2)"
    DEVFLOW_GATE_DIR="$gates" expect 124 run check --wait-max 0
    said err "a held slot record cannot be read: $(slot 2)" || fail "a record that cannot be opened did not block"
    chmod 644 "$(slot 2)"
    let_go
fi
pass "a held record that cannot be read blocks, is named, and is neither rewritten nor deleted while held"

fresh
hold_record "$(slot 1)" '{"format":7,"cores":0,"memory_mb":6000,"lease":{"ports":[1,2]}}'
DEVFLOW_GATE_DIR="$gates" expect 124 run check --wait-max 0
said err "1 held slot(s) take 6000 of 6144 MB" || fail "a newer record's memory was not counted"
let_go
hold_record "$(slot 1)" '{"format":7,"cores":0,"memory_mb":4000,"lease":{"ports":[1,2]}}'
DEVFLOW_GATE_DIR="$gates" expect 0 run check
[ -e "$(slot 1)" ] || fail "a held newer record was deleted"
let_go
hold_record "$(slot 1)" '{"format":7,"cores":"four","memory_mb":1}'
DEVFLOW_GATE_DIR="$gates" expect 124 run check --wait-max 0
said err "a held slot record cannot be read: $(slot 1)" || fail "a newer record with unreadable amounts did not block"
let_go
pass "a newer record is counted when its cores and memory can be read, and blocks when they cannot"

# ── A gate that can never fit ───────────────────────────────────────────────
# The record states what the class needs, not what this machine could give:
# a reader with another view of the machine counts it against its own size.
fresh
machine 6000 0.90
STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch large run verify
wait_for "the oversized gate to start" entered 1
workers_are "verify 1 1"
said large.err "verify takes this whole machine (1 core(s), 6144 MB usable): it runs alone" || fail "the oversized gate ran without its warning"
jq -e '.class == "heavy" and .cores == 4 and .memory_mb == 8192' "$(slot_files)" >/dev/null || fail "the oversized gate's record does not state what its class needs"
machine 8000 0.00
DEVFLOW_GATE_DIR="$gates" expect 124 run check --wait-max 0
said err "1 held slot(s) take 4 of 1 core(s)" || fail "a second gate joined a gate that runs alone"
# A runner that sees a larger machine counts the same record against its own.
machine 32000 0.00 32768 6
DEVFLOW_GATE_DIR="$gates" expect 0 run check --wait-max 0
DEVFLOW_GATE_DIR="$gates" expect 124 run verify --wait-max 0
said err "1 held slot(s) take 4 of 6 core(s)" || fail "a larger machine did not count the oversized gate's own need"
: >"$STUB_DIR/release"
ended "$launched"
[ "$ended_status" -eq 0 ] || fail "the oversized gate ended $ended_status"
machine 6000 0.90
hold_record "$(slot 1)" '{"format":1,"cores":0,"memory_mb":1}'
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

# Where no slots are taken there is nothing to hold, and the outer gate's own
# load would make the inner one wait for it. The variable says `none` then.
fresh
PATH="$tmp/no-flock" STUB_MODE=nested-busy expect 0 run check
[ "$(grep -cxF 'ran check' "$STUB_DIR/ran")" -eq 2 ] || fail "the nested gate did not run where no slots are taken"
said err "check runs inside a gate that was admitted where no slots are taken" || fail "the nested gate did not say that it is nested"
pass "a gate started inside a gate that took no slot does not wait for its outer gate"

fresh
: >"$tmp/stale-slot.json"
hold_record "$(slot 1)" '{"format":1,"cores":1,"memory_mb":1}'
DEVFLOW_GATE_SLOT="$tmp/stale-slot.json" DEVFLOW_GATE_DIR="$gates" expect 124 run check --wait-max 0
# The word `none` counts only where no slots are taken. Here they are, so a
# process that a gate left behind cannot skip admission with it.
DEVFLOW_GATE_SLOT=none DEVFLOW_GATE_DIR="$gates" expect 124 run check --wait-max 0
DEVFLOW_GATE_SLOT=none expect 0 run check --wait-max 0
said err "best-effort mode" || fail "the word none skipped admission where slots are taken"
let_go
DEVFLOW_GATE_SLOT="$tmp/no-such-slot.json" DEVFLOW_GATE_DIR="$gates" expect 0 run check
said err "reserved mode in $gates" || fail "a stale variable skipped admission"
! said err "runs inside the slot" || fail "a stale variable read as a nested gate"
pass "a variable naming a file nobody holds is ignored"

# ── Both cost sources ───────────────────────────────────────────────────────
class_is() { # class_is <gate> <the class and source the run must state>
    expect 0 run "$1"
    said err "$1 is $2" || fail "$1 in $work: expected '$2', got: $(grep -F "$1 is " "$tmp/err")"
    return 0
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
work="$tmp/work-broken"
class_is check "heavy (assumed: the policy could not be resolved"
# Only version 2 is read as version 2, and the policy reader says which shape a
# file has: the same tables under another version, under a version written as
# a text, or beside a key of an older shape classify nothing.
not_v2="heavy (assumed: the policy could not be resolved (the operating .devflow.toml is not schema_version 2"
work="$tmp/work-v4"
class_is check "$not_v2"
class_is verify "$not_v2"
work="$tmp/work-text"
class_is verify "$not_v2"
work="$tmp/work-mixed"
class_is verify "heavy (assumed: the policy could not be resolved (the operating .devflow.toml mixes shapes"
work="$tmp/work-v2"
pass "the class comes from [gates.cost] or the [gates] roles by own keys, and an unnamed gate is heavy and assumed"

# What each class needs.
has_record() { # the record is complete, not only the file there
    local file
    file="$(slot_files)"
    [ -n "$file" ] && jq -e '.memory_mb' "$file" >/dev/null 2>&1
}
fresh
machine 30000 0.00 32768 8
for amounts in "check is light (built-in: [gates].round_docs): 1 core(s), 1024 MB" \
    "security is medium (built-in: [gates].pre_pr): 2 core(s), 3072 MB" \
    "verify is heavy (built-in: [gates].round_code): 4 core(s), 8192 MB"; do
    STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch amounts run "${amounts%% *}"
    wait_for "the gate's slot record" has_record
    said amounts.err "$amounts" || fail "expected '$amounts', got: $(cat "$tmp/amounts.err")"
    jq -e --arg line "$amounts" '"\(.cores) core(s), \(.memory_mb) MB" as $own | $line | endswith($own)' "$(slot_files)" >/dev/null ||
        fail "the slot record does not state what its class needs: $(cat "$(slot_files)")"
    : >"$STUB_DIR/release"
    ended "$launched"
    rm -f "$STUB_DIR/release"
done
status_json | jq -e '.classes == {light: {cores: 1, memory_mb: 1024}, medium: {cores: 2, memory_mb: 3072}, heavy: {cores: 4, memory_mb: 8192}}' >/dev/null ||
    fail "status does not report the three classes with their amounts"
pass "light is 1 core and 1024 MB, medium 2 and 3072, heavy 4 and 8192, in the run line, the slot record and status"

# ── Criterion 5: the guide ──────────────────────────────────────────────────
guide="$repo_root/docs/guides/gate-runner.md"
grep -qF "more than one container should mount one shared directory" "$guide" ||
    fail "the guide does not say that a host with more than one container should mount a shared directory"
grep -qF "DEVFLOW_GATE_DIR" "$guide" || fail "the guide does not name the setting for the shared directory"
pass "the guide says a host running orchestrations in more than one container should mount a shared directory"

# ── Counted gates: the budget of an issue and the ceiling of a slate ────────
# (harmon-devkit#2541). A counted gate is told one thing, the record of its
# run: `run <gate> --record DIR`. The full gate, the budget and the branch are
# read from that record, the issue and the slate's ceiling from the slate's
# plan, and the attempts lie in the record's own root. Every case here works in
# a repository of its own. The ten numbered cases are the ten constraints of
# that issue: each one fails when its mechanism is taken out.

# Stand-ins. The stub gate ends 0 on a stop signal, and takes its own result's
# name. The flock runs AT_ADMISSION once, at the moment a runner takes the
# admission lock: that is how another runner wins at a chosen moment, never by
# hoping for milliseconds. It also writes a line into ADMISSION_LOOKS for each
# look of the runner, so a case can wait for looks and not for the clock. The git says when it is called while that lock is held.
mkdir "$tmp/at-admission" "$tmp/watched-git"
{
    printf '#!/usr/bin/env bash\n'
    printf 'case "$(readlink "/proc/$$/fd/3" 2>/dev/null || true)" in\n'
    printf '*/admission.lock)\n'
    printf '    [ -z "${ADMISSION_LOOKS:-}" ] || echo look >>"$ADMISSION_LOOKS"\n'
    printf '    if [ ! -e "$AT_ADMISSION_DONE" ]; then\n'
    printf '        : >"$AT_ADMISSION_DONE"\n'
    printf '        eval "$AT_ADMISSION"\n'
    printf '    fi\n'
    printf '    ;;\n'
    printf 'esac\n'
    printf 'exec %q "$@"\n' "$(command -v flock)"
} >"$tmp/at-admission/flock"
{
    printf '#!/usr/bin/env bash\n'
    printf 'if ! %q -n "$ADMISSION_LOCK" true 2>/dev/null; then echo "git $*" >>"$GIT_UNDER_LOCK"; fi\n' "$(command -v flock)"
    printf 'exec %q "$@"\n' "$(command -v git)"
} >"$tmp/watched-git/git"
chmod +x "$tmp/at-admission/flock" "$tmp/watched-git/git"
# A counted gate reads its checkout: the two bare PATH directories get git.
# A runner that waits where no slots are taken is launched with setsid.
ln -s "$(command -v git)" "$tmp/no-task/git"
ln -s "$(command -v git)" "$tmp/no-flock/git"
ln -s "$(command -v setsid)" "$tmp/no-flock/setsid"
mkdir "$tmp/stops"
{
    printf '#!/usr/bin/env bash\n'
    printf 'echo "ran $*" >>"$STUB_DIR/ran"\n'
    printf 'case "$STUB_MODE" in\n'
    printf 'stop-zero)\n'
    printf '    trap "exit 0" TERM INT HUP\n'
    printf '    : >"$STUB_DIR/entered.$$"\n'
    printf '    while [ -d "$STUB_DIR" ]; do sleep 0.05; done\n'
    printf '    ;;\n'
    printf 'steal-result) printf "%%s\\n" "$STOLEN_RESULT" >"$STOLEN_FILE" ;;\n'
    printf 'lock-dir) chmod a-w "$LOCKED_DIR" ;;\n'
    printf 'esac\n'
} >"$tmp/stops/task"
chmod +x "$tmp/stops/task"

# count_repo: a new repository with the version 2 policy, committed and clean,
# as the work directory, on a machine with room for six heavy gates at once.
count_number=0
count_repo() {
    fresh
    machine 200000 0.00 262144 64
    count_number=$((count_number + 1))
    work="$tmp/count.$count_number"
    mkdir "$work"
    cp "$fixtures/policy.toml" "$work/.devflow.toml"
    git -C "$work" init -q -b main
    git -C "$work" add .devflow.toml
    git -C "$work" -c user.name=test -c user.email=test@example.invalid commit -q -m policy
    return 0
}
# record <run> [slate=ID] [budget=N] [ceiling=N] [gate=NAME] [issue=N]
# [repo=OWNER/NAME] [branch=NAME]: the record directory of a run of the work
# repository, as the run-record writer leaves it: the resolved policy with the
# run's budget, the slate and the branch. The run's lane goes into the slate's
# plan, with the ceiling in its profile. Prints the directory.
record() {
    local run=$1 slate=one budget=null ceiling=null gate=verify issue=7 repo=owner/repo branch="" pair dir
    shift
    for pair in "$@"; do
        case "$pair" in
        slate=*) slate=${pair#slate=} ;;
        budget=*) budget=${pair#budget=} ;;
        ceiling=*) ceiling=${pair#ceiling=} ;;
        gate=*) gate=${pair#gate=} ;;
        issue=*) issue=${pair#issue=} ;;
        repo=*) repo=${pair#repo=} ;;
        branch=*) branch=${pair#branch=} ;;
        *) fail "record: unknown value $pair" ;;
        esac
    done
    [ -n "$branch" ] || branch="$(git -C "$work" symbolic-ref --short HEAD)"
    dir="$work/.git/dev-flow-v2/runs/$run"
    mkdir -p "$dir"
    printf '{"rounds":{"full_gate_runs":%s},"gates":{"round_code":"%s","round_docs":"check"}}\n' "$budget" "$gate" >"$dir/policy.json"
    printf '%s\n' "$slate" >"$dir/owner-slate"
    printf '{"version":1,"run_id":"%s","branch":"%s"}\n' "$run" "$branch" >"$dir/branch.json"
    plan_lane "$work/.git/dev-flow-v2/slates/$slate/plan.json" "$run" "$issue" "$repo" "$ceiling"
    printf '%s\n' "$dir"
}
# plan_lane <plan file> <run> <issue> <repo> <ceiling>: name a run, with its
# issue and its profile, in the newest revision of a slate's plan.
plan_lane() {
    mkdir -p "$(dirname "$1")"
    [ -e "$1" ] || printf '{"schema":1,"revisions":[{"seq":1,"plan":{"lanes":[],"lane_profiles":[]}}]}\n' >"$1"
    jq --arg run "$2" --argjson issue "$3" --arg repo "$4" --argjson ceiling "$5" '.revisions[-1].plan |= (
        .lanes = [.lanes[] | select(.run_id != $run)] + [{lane: $run, issue: $issue, repo: $repo, run_id: $run}]
        | .lane_profiles = [.lane_profiles[] | select(.lane != $run)] + [{lane: $run, policy: {gates: {max_concurrent_full_gates: $ceiling}}}])' \
        "$1" >"$1.new"
    mv "$1.new" "$1"
    return 0
}
# for_issue <issue> <record>: the record of another run of the same slate, with
# the same policy, branch and profile, for the issue given. Two runs of one
# issue share that issue's attempts. Prints the directory.
for_issue() {
    local issue=$1 base=$2 root run dir plan
    root="$(dirname "$(dirname "$base")")"
    run="$(basename "$base").i$issue"
    dir="$root/runs/$run"
    plan="$root/slates/$(<"$base/owner-slate")/plan.json"
    mkdir -p "$dir"
    cp "$base/policy.json" "$base/owner-slate" "$dir/"
    jq --arg run "$run" '.run_id = $run' "$base/branch.json" >"$dir/branch.json"
    jq --arg base "$(basename "$base")" --arg run "$run" --argjson issue "$issue" '.revisions[-1].plan |= (
        (.lanes[] | select(.run_id == $base)) as $lane | (.lane_profiles[] | select(.lane == $base)) as $profile
        | .lanes = [.lanes[] | select(.run_id != $run)] + [$lane + {lane: $run, run_id: $run, issue: $issue}]
        | .lane_profiles = [.lane_profiles[] | select(.lane != $run)] + [$profile + {lane: $run}])' "$plan" >"$plan.new"
    mv "$plan.new" "$plan"
    printf '%s\n' "$dir"
}
# attempts <number>: the directory of the attempt files of an issue of owner/repo.
attempts() {
    printf '%s/.git/dev-flow-v2/gate-attempts/owner/repo/%s\n' "$work" "$1"
}
# issue_status <record>: what status says of the issue of a run, as JSON.
issue_status() {
    status_of --record "$1" --json
}
# counted <expected status> <record> [more arguments]: one counted full gate in
# reserved mode.
counted() {
    local want=$1 rec=$2
    shift 2
    DEVFLOW_GATE_DIR="$gates" expect "$want" run verify --record "$rec" "$@"
}
ran_count() {
    if [ -e "$STUB_DIR/ran" ]; then wc -l <"$STUB_DIR/ran"; else echo 0; fi
}
# release_gates <pid>...: let every holding stub gate end and wait for its runner.
release_gates() {
    local pid
    : >"$STUB_DIR/release"
    for pid in "$@"; do ended "$pid"; done
    rm -f "$STUB_DIR/release"
}

# Measured costs (#2315). Only these cases expose real process readings.
# Machine capacity is still synthetic, and HOME still belongs to this test.
count_repo
ln -s /proc/self "$machine_root/proc/self"
cost_root="$own_gates/costs"
cost_history() {
    local digest
    digest="$(printf '%s\0%s' "$(git -C "$work" rev-parse --path-format=absolute --git-common-dir)" "$1" | sha256sum)"
    printf '%s/%s\n' "$cost_root" "${digest%% *}"
}
history="$(cost_history verify)"
# Future names keep slow hosts from reordering fixtures. Admission-only
# probes use extra arguments so they never publish their own measurements.
cost_number=8000000000000
seed_cost() {
    cost_number=$((cost_number + 1))
    printf '{"peak_kb":%d,"cpu_ms":99999999,"samples":2,"green":%s}\n' "$(($1 * 1024))" "${2:-true}" \
        >"$history/$(printf '%013d' "$cost_number")-00000000-0000-0000-0000-000000000000.json" || fail "cannot seed cost history"
    return 0
}
# Check both sides of the memory boundary, and the amount another runner sees.
cost_boundary() {
    local need=$1 target=${2:-verify} before
    before="$(ran_count)"
    machine "$((8192 + need - 1))" 0 32768 16
    DEVFLOW_GATE_DIR="$gates" expect 124 run "$target" --wait-max 0
    said err "gate asks for $need MB" || fail "wrong refusal: $(<"$tmp/err")"
    [ "$(ran_count)" = "$before" ] || fail "the refused gate started"
    machine "$((8192 + need))" 0 32768 16
    STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch measured run "$target" --wait-max 0 -- probe
    wait_for "an admitted cost slot" has_record
    jq -e --argjson mb "$need" '.memory_mb == $mb' "$(slot_files)" >/dev/null || fail "slot has the wrong cost"
    said measured.err "$need MB (" || fail "missing reservation source"
    release_gates "$launched"
    [ "$ended_status" -eq 0 ] || fail "measured gate failed"
}

cost_boundary 8192
said measured.err "class estimate: 0 of 5 green runs" || fail "missing cold start"
# 1.2 times 3751 MiB rounds up to 4502 MiB, above the half-class floor.
for i in 1 2 3 4; do seed_cost 3751; done
seed_cost 20 false
cost_boundary 8192
said measured.err "class estimate: 4 of 5 green runs" || fail "a red run counted as green"
printf 'cost_runs = 4\n' >"$settings"
cost_boundary 4502
DEVFLOW_GATE_COST_RUNS=5 cost_boundary 8192
rm "$settings"
DEVFLOW_GATE_COST_RUNS=4 cost_boundary 4502
seed_cost 100
echo broken >"$history/8000000000003-aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa.json"
echo '{"peak_kb":99999999,"green":true}' >"$history/8000000000004-aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa.json"
cost_boundary 4502
said measured.err "measured: 3751 MB highest of 6 runs" || fail "missing measured peak or counted damage"
seed_cost 7000 false
DEVFLOW_GATE_COST_RUNS=32 cost_boundary 8400
cost_boundary 8400
for i in 1 2 3 4 5 6 7; do seed_cost 10; done
cost_boundary 8400
seed_cost 10
cost_boundary 4096
DEVFLOW_GATE_COST_RUNS=32 cost_boundary 8400
cost_boundary 1024 check
verify_history="$history"
history="$(cost_history check)"
seed_cost 1
DEVFLOW_GATE_COST_RUNS=1 cost_boundary 1024 check
history="$verify_history"
pass "green threshold, red spikes, rounding, eight-green window and both floors reach refusal and slot"

# Count green runs, including the eighth. Reds neither displace a green
# peak nor expire a higher red peak before eight further successes.
history="$(cost_history early)"
mkdir -m 700 "$history"
seed_cost 6000
for i in {1..4}; do seed_cost 10; done
for i in {1..8}; do seed_cost 10 false; done
cost_boundary 7200 early
for i in {1..3}; do seed_cost 10; done
cost_boundary 7200 early
seed_cost 10
cost_boundary 4096 early
# The ninth green is still in scope at a threshold of nine, despite eight reds.
DEVFLOW_GATE_COST_RUNS=9 cost_boundary 7200 early
seed_cost 10
DEVFLOW_GATE_COST_RUNS=9 cost_boundary 4096 early

history="$(cost_history spike)"
mkdir -m 700 "$history"
for i in {1..8}; do seed_cost 10; done
seed_cost 7000 false
for i in {1..7}; do seed_cost 10; done
seed_cost 10 false
cost_boundary 8400 spike
seed_cost 10
cost_boundary 4096 spike
DEVFLOW_GATE_COST_RUNS=9 cost_boundary 8400 spike
history="$verify_history"
pass "only green runs advance the window for green and red peaks"

# A blocked gate reads the new low window, then holds that amount even if
# a higher file lands. Another gate cannot change the existing slot.
seed_cost 7000
machine 13000 0 32768 16
STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch cost-wait run verify --poll 0.1 -- probe
wait_for "the measured refusal" said cost-wait.err "gate asks for 8400 MB"
rm "$machine_root/proc/meminfo"
wait_for "missing memory during the wait" said cost-wait.err "memory cannot be read any more"
for i in 1 2 3 4 5 6 7 8; do seed_cost 12; done
wait_for "a changed estimate without memory" said cost-wait.err "4096 MB (measured:"
if said cost-wait.err "null MB"; then fail "whole-machine notice used a missing reading"; fi
machine 13000 0 32768 16
wait_for "new reservation" has_record
seed_cost 6000
DEVFLOW_GATE_DIR="$gates" expect 124 run verify --wait-max 0
said err "held slots reserve 4096 MB, the gate asks for 7200 MB" || fail "second runner miscounted reservations: $(<"$tmp/err")"
jq -e '.memory_mb == 4096' "$(slot_files)" >/dev/null || fail "waiter failed to learn"
said cost-wait.err "4096 MB (measured:" || fail "changed cost not announced"
release_gates "$launched"
cost_boundary 7200
original="$work"
git -C "$work" worktree add -q --detach "$tmp/linked" HEAD
git clone -q "$work" "$tmp/cloned"
work="$tmp/linked"
cost_boundary 7200
work="$tmp/cloned"
cost_boundary 8192
work="$original"
chmod 500 "$history"
cost_boundary 8192
said measured.err "cost history unavailable" || fail "no read-only warning"
chmod 700 "$history"
mv "$history" "$tmp/away"
ln -s "$tmp/away" "$history"
cost_boundary 8192
said measured.err "cost history unavailable" || fail "linked store used"
unlink "$history"
mv "$tmp/away" "$history"
pass "waiter refreshes, linked trees share, separate clones start cold and unsafe stores fall back"
mv "$history" "$tmp/seeded"

# Observe real status reads to synchronize each child with two sweeps.
# None of the workload's sleeps is a guess at the sampling interval.
cat >"$tmp/observe.mjs" <<'OBSERVE'
import fs from "node:fs";
import { syncBuiltinESMExports } from "node:module";
const read = fs.readFileSync;
const list = fs.readdirSync;
let polls = 0;
if (process.env.BACK_HOUR) {
  const now = Date.now;
  Date.now = () => now() - 3600000;
}
const write = fs.writeFileSync;
fs.writeFileSync = (file, data, ...args) => {
  if (process.env.FAIL_WRITE && typeof data === "string" && data.includes('"peak_kb"')) {
    write(file, "{", ...args);
    const path = typeof file === "number" ? fs.readlinkSync("/proc/self/fd/" + file) : file;
    if (path.endsWith(".json")) throw new Error("partial write used the final name");
    throw new Error("short write");
  }
  return write(file, data, ...args);
};
fs.readdirSync = (path, ...args) => {
  if (path === "/proc") {
    if (process.env.NO_OBSERVATION) fs.appendFileSync(process.env.NO_OBSERVATION, "sweep");
    // A slow exec must not spend the limited sweeps before the workload is ready.
    if ((process.env.ONE_SAMPLE || process.env.BAD_SAMPLE) &&
        !fs.existsSync(process.env.STUB_DIR + "/" + process.pid + ".ready")) return [];
    polls++;
    if (process.env.ONE_SAMPLE && polls > 1) return [];
    if (process.env.BAD_SAMPLE && polls === 2) throw new Error("interrupted sweep");
    if (process.env.BAD_SAMPLE && polls > 3) return [];
  }
  return list(path, ...args);
};
fs.readFileSync = (path, ...args) => {
  const result = read(path, ...args);
  // Count the synchronous CPU baseline too, even if the gate ends before the first sweep.
  if (path === "/proc/self/stat" && process.env.NO_OBSERVATION) fs.appendFileSync(process.env.NO_OBSERVATION, ".");
  const pid = /^\/proc\/(\d+)\/status$/.exec(path)?.[1];
  if (pid) {
    const seen = process.env.STUB_DIR + "/" + pid + ".seen";
    fs.appendFileSync(seen, ".");
    // Force the exit race seen under lint, even if every real short child
    // vanished between sweeps. A running process can already lack RSS.
    if (process.env.CHURN && /^Name:\s+sleep$/m.test(result) && fs.statSync(seen).size >= 3)
      return "Name:\tsleep\nState:\tR (running)\nThreads:\t1\n";
  }
  return result;
};
syncBuiltinESMExports();
OBSERVE
cat >"$STUB_DIR/work.py" <<'WORK'
from pathlib import Path
import mmap, os, subprocess, sys, time
root = Path(os.environ['STUB_DIR'])
def marks(seen):
    return seen.stat().st_size if seen.exists() else 0
def sampled():
    seen = root / (str(os.getpid()) + '.seen')
    # exec preserves the PID, so earlier marks can belong to the launcher.
    target = marks(seen) + int(os.getenv('READS', '2'))
    if os.getenv('ONE_SAMPLE') or os.getenv('BAD_SAMPLE'):
        (root / (str(os.getppid()) + '.ready')).touch()
    end = time.monotonic() + 45
    while marks(seen) < target:
        assert time.monotonic() < end
        time.sleep(.02)
if os.getenv('KILLED'):
    data = bytearray(16 * 1024**2)
    sampled()
    os.kill(os.getpid(), 9)
elif os.getenv('CHURN'):
    data = bytearray(16 * 1024**2)
    with subprocess.Popen(['sleep', '45']) as child:
        seen = root / (str(child.pid) + '.seen')
        target = marks(seen) + 3
        try:
            while marks(seen) < target:
                assert child.poll() is None
                subprocess.run(['true'], check=True)
                time.sleep(.01)
        finally:
            child.terminate()
elif len(sys.argv) > 1:
    size = 16 * 1024**2
    data = mmap.mmap(-1, size) if sys.argv[1] == 'shared' else bytearray(size)
    for i in range(0, size, 4096):
        data[i] = 1
    # CPU used by this waited-for grandchild must reach the runner.
    start = time.process_time()
    while time.process_time() - start < .06:
        pass
    sampled()
    if os.getenv('PAIR'):
        (root / sys.argv[1]).touch()
        while not all((root / f).exists() for f in ('shared', 'private')):
            assert root.exists()
            time.sleep(.02)
else:
    def worker(kind):
        return subprocess.Popen([sys.executable, __file__, kind], start_new_session=kind == 'shared')
    if os.getenv('PAIR'):
        children = [worker('shared'), worker('private')]
        assert [p.wait() for p in children] == [0, 0]
    elif os.getenv('SERIAL'):
        for kind in ('shared', 'private'):
            assert worker(kind).wait() == 0
    else:
        sampled()
        if os.getenv('DIRTY_AFTER_SAMPLES'):
            Path('left-behind').touch()
    sys.exit(int(os.getenv('RESULT', '0')))
WORK
measure_gate() {
    NODE_OPTIONS="--import $tmp/observe.mjs" STUB_MODE=measure expect "$@"
}
machine 40000 0 65536 16
history="$(cost_history limited)"
TASK_CONCURRENCY=1 measure_gate 0 run limited
said err "limited peak " || fail "the caller-limited gate was not sampled"
[ -d "$history" ] && [ -z "$(ls -A "$history")" ] || fail "caller-limited peak entered history"
printf 'cores = 1\n' >"$settings"
measure_gate 0 run limited
said err "limited peak " || fail "configured worker cap prevented sampling"
rm "$machine_root/sys/devices/system/cpu/online"
measure_gate 0 run limited
said err "1 worker(s)" || fail "configured cap lost with missing CPU probes"
[ -z "$(ls -A "$history")" ] || fail "configured reduced-worker peak entered shared history"
rm "$settings"
machine 40000 0 65536 16
TASK_CONCURRENCY=4 measure_gate 0 run limited
jq -se 'length == 1 and .[0].green' "$history"/*.json >/dev/null || fail "full worker peak missing"
machine 40000 0 65536 2
TASK_CONCURRENCY=2 measure_gate 0 run limited
jq -se 'length == 2' "$history"/*.json >/dev/null || fail "machine-limited peak missing"
machine 40000 0 65536 16
pass "caller and machine file limits keep reduced-worker measurements out of shared history"
# A real child dies after two observations. A kill without enough samples
# leaves every prior file alone. A sampled exit 137 also contributes as red.
history="$(cost_history killed)"
mkdir -m 700 "$history"
seed_cost 1
[ "$(NODE_OPTIONS="--import $tmp/observe.mjs" STUB_MODE=measure KILLED=1 ending run killed)" = SIGKILL ] || fail "lost SIGKILL"
jq -se 'length == 2 and any(.[]; .green == false and .peak_kb > 16384)' "$history"/*.json >/dev/null ||
    fail "missing peak from killed child"
RESULT=137 measure_gate 137 run killed
jq -se 'length == 3 and ([.[] | select(.green == false)] | length == 2)' "$history"/*.json >/dev/null ||
    fail "exit 137 did not add its peak"
pass "sampled SIGKILL and 137 retain history and add red peaks"

history="$(cost_history unsampled)"
mkdir -m 700 "$history"
seed_cost 7000
before="$(ls "$history")"
[ "$(NODE_OPTIONS="--import $tmp/observe.mjs" ONE_SAMPLE=1 READS=1 STUB_MODE=measure KILLED=1 ending run unsampled)" = SIGKILL ] ||
    fail "lost SIGKILL after one sample"
[ "$(ls "$history")" = "$before" ] || fail "unsampled kill changed history"
ONE_SAMPLE=1 READS=1 RESULT=137 measure_gate 137 run unsampled
[ "$(ls "$history")" = "$before" ] || fail "unsampled 137 changed history"
cost_boundary 8400 unsampled
pass "kills without readings preserve the reservation"

machine 40000 0 65536 16
history="$(cost_history partial)"
measure_gate 0 run partial
before="$(ls -A "$history")"
FAIL_WRITE=1 measure_gate 0 run partial
said err "cost history unavailable for partial: short write" || fail "failed write was not private: $(<"$tmp/err")"
[ "$(ls -A "$history")" = "$before" ] || fail "failed write left a partial file"
measure_gate 0 run partial
jq -se 'length == 2 and all(.[]; .green)' "$history"/*.json >/dev/null || fail "failed write damaged good files"
pass "partial write between two good readings leaves only good files"

mkdir "$tmp/no-getconf"
for tool in node git flock bash python3 task; do ln -s "$(command -v "$tool")" "$tmp/no-getconf/$tool"; done
PATH="$tmp/no-getconf" SERIAL=1 measure_gate 0 run ticks
jq -e '.samples >= 2 and .cpu_ms > 0' "$(cost_history ticks)"/*.json >/dev/null || fail "missing child CPU time without getconf"
pass "costs work without getconf"

history="$(cost_history clock)"
measure_gate 0 run clock
first="$(ls "$history")"
BACK_HOUR=1 RESULT=9 measure_gate 9 run clock
second="$(ls "$history" | tail -1)"
[ "${second%%-*}" -eq "$((${first%%-*} + 1))" ] && jq -e '.green == false' "$history/$second" >/dev/null ||
    fail "new file did not follow the newest time after clock rollback"
history="$verify_history"
pass "an hour backwards still leaves the latest measurement last"

# An unrelated 48 MiB sibling remains alive for both measurements.
python3 -c 'import sys,time,pathlib
data = bytearray(48 * 1024**2)
path = pathlib.Path(sys.argv[1])
path.touch()
while path.exists(): time.sleep(.05)' "$STUB_DIR/outsider" &
outsider=$!
started+=("$outsider")
wait_for "the unrelated allocation" test -f "$STUB_DIR/outsider"
PAIR=yes measure_gate 0 run verify
said err "KiB, CPU " || fail "measured cost missing: $(<"$tmp/err")"
pair="$(jq -e 'select(.green and .cpu_ms >= 100 and .samples >= 2) | .peak_kb' "$history"/*.json)"
[ "$pair" -gt 32768 ] && [ "$pair" -lt 81920 ] || fail "wrong pair or unrelated process included: $pair"
[ "$(stat -c %a "$history")" = 700 ] && [ "$(stat -c %a "$history"/*.json)" = 600 ] || fail "cost modes"
SERIAL=yes RESULT=9 measure_gate 9 run verify
serial="$(jq -se '.[] | select(.green == false) | .peak_kb' "$history"/*.json)"
[ "$serial" -gt 16384 ] && [ "$((pair - serial))" -gt 15000 ] || fail "serial $serial vs concurrent $pair"
unlink "$STUB_DIR/outsider"
ended "$outsider"
pass "concurrent anonymous and shared memory, separate session, disjoint peaks, sibling exclusion and CPU"

cost_count() {
    [ "$(find "$history" -name '*.json' | wc -l)" -eq "$1" ]
}
CHURN=1 measure_gate 0 run churn
jq -e '.samples >= 3 and .peak_kb > 16384' "$(cost_history churn)"/*.json >/dev/null ||
    fail "lost samples during child exits: $(<"$tmp/err")"
BAD_SAMPLE=1 measure_gate 0 run retry
jq -e '.samples == 2' "$(cost_history retry)"/*.json >/dev/null ||
    fail "did not skip a failed sweep and resume: $(<"$tmp/err")"
pass "short child exits count as zero and failed sweeps do not stop sampling"
ONE_SAMPLE=1 READS=1 measure_gate 0 run verify
cost_count 2 || fail "recorded only one sample"
NO_OBSERVATION="$tmp/argument.reads" NODE_OPTIONS="--import $tmp/observe.mjs" expect 0 run verify -- part
# An outer gate checks /proc availability once to choose its reservation.
[ "$(<"$tmp/argument.reads")" = . ] || fail "sampled an argument-limited gate"
cost_count 2 || fail "recorded an argument-limited gate"
hold_record "$(slot 7)" '{"format":1,"cores":1,"memory_mb":1024}'
DEVFLOW_GATE_SLOT="$(slot 7)" NO_OBSERVATION="$tmp/nested.reads" NODE_OPTIONS="--import $tmp/observe.mjs" expect 0 run verify
let_go
[ ! -e "$tmp/nested.reads" ] || fail "sampled a nested gate"
cost_count 2 || fail "recorded a nested gate"
rm -f "$STUB_DIR"/entered.*
NODE_OPTIONS="--import $tmp/observe.mjs" PATH="$tmp/stops:$PATH" STUB_MODE=stop-zero launch cost-stop run verify
wait_for "stoppable gate" entered 1
cost_markers=("$STUB_DIR"/entered.*)
cost_seen="$STUB_DIR/${cost_markers[0]##*.}.seen"
cost_start=0
if [ -f "$cost_seen" ]; then cost_start="$(wc -c <"$cost_seen")"; fi
cost_sampled_twice() {
    [ -f "$cost_seen" ] && [ "$(wc -c <"$cost_seen")" -ge "$((cost_start + 2))" ]
}
wait_for "two samples before stop" cost_sampled_twice
kill -TERM "$launched"
ended "$launched"
[ "$ended_status" = 0 ] && cost_count 2 || fail "stop-to-zero changed status or recorded a run"
pass "incomplete, argument-limited, nested and stopped gates do not train admission"

NODE_OPTIONS="--import $tmp/observe.mjs" STUB_MODE=measure launch cost-a run verify
first_writer="$launched"
NODE_OPTIONS="--import $tmp/observe.mjs" STUB_MODE=measure launch cost-b run verify
second_writer="$launched"
ended "$first_writer"
[ "$ended_status" = 0 ] || fail "first writer failed"
ended "$second_writer"
[ "$ended_status" = 0 ] && cost_count 4 || fail "lost a concurrent writer"
for i in {1..30}; do seed_cost 10; done
ls "$history" | tail -31 >"$tmp/kept"
measure_gate 0 run verify
cost_count 32 || fail "history was not trimmed to 32 files"
ls "$history" | head -31 >"$tmp/actual"
cmp "$tmp/kept" "$tmp/actual" || fail "pruning lost a newer file"
newest="$(ls "$history" | tail -1)"
jq -e '.cpu_ms != 99999999' "$history/$newest" >/dev/null || fail "newest run was pruned"
[ -z "$(git -C "$work" status --porcelain)" ] && [ ! -e "$work/.git/dev-flow-v2" ] || fail "costs changed the checkout"
chmod 500 "$history"
RESULT=17 measure_gate 17 run verify
[ "$(grep -c 'cost history unavailable' "$tmp/err")" = 1 ] || fail "expected one cost warning"
cost_record="$(record run-cost budget=1)"
: >"$STUB_DIR/workers"
measure_gate 0 run verify --record "$cost_record"
workers_are "verify 4 4"
tail -1 "$tmp/err" >"$tmp/cost-verdict"
said cost-verdict "attempt 1 of verify is green" || fail "cost failure changed the counted verdict"
chmod 700 "$history"
cost_count 32 || fail "wrote into read-only history"
pass "independent cost files survive concurrent writers, expire and never change exit or Git state"

history="$(cost_history dirty)"
cost_record="$(record run-cost-unknown issue=8 gate=dirty budget=1)"
DIRTY_AFTER_SAMPLES=1 measure_gate 125 run dirty --record "$cost_record"
said err "attempt 1 of dirty is unknown" || fail "dirty gate did not end unknown: $(<"$tmp/err")"
cost_count 0 || fail "a sampled gate with unknown verdict trained admission"
unlink "$machine_root/proc/self"
pass "a counted gate that dirties its checkout after two samples leaves no measurement"

# Without --record no attempt is counted or written.
count_repo
DEVFLOW_GATE_DIR="$gates" expect 0 run verify
[ ! -e "$work/.git/dev-flow-v2" ] || fail "a gate without --record wrote into the git directory"
pass "a gate without --record leaves no file in the git directory"

# Usage. A counted gate names its record and nothing else: the issue and the
# limits are no options, and the operator's word goes with a record only.
count_repo
r="$(record run-a budget=1 ceiling=1)"
for arguments in "run verify --issue 7 --record $r" "run verify --record" "run verify --record $r --budget 1" "run verify --record $r --slate one" \
    "run verify --record $r --ceiling 1" "run verify --spent-budget-permission word" "status --issue 7" "status --record $r --spent-budget-permission word" \
    "reopen" "reopen --issue 7 --record $r" "reopen --record $r --spent-budget-permission word"; do
    # shellcheck disable=SC2086 # the arguments are words
    DEVFLOW_GATE_DIR="$gates" expect 125 $arguments
done
said err "usage: gate-runner.mjs run <gate>" || fail "a refused counted gate printed no usage"
# Only the record's full gate is counted, whatever the directory's own policy says.
DEVFLOW_GATE_DIR="$gates" expect 125 run check --record "$r"
said err "--record counts the full gate of its run only (verify), not check" || fail "another gate than the full gate was not refused by name: $(<"$tmp/err")"
[ "$(ran_count)" -eq 0 ] || fail "a refused counted gate ran"
[ ! -e "$work/.git/dev-flow-v2/gate-attempts" ] || fail "a refused counted gate wrote attempt files"
pass "a counted gate names its record and nothing else, and only the record's full gate is counted"

# Everything comes from the record: the full gate of a run whose profile names
# another one, its class, and the place of the attempts. The directory's own
# policy and GIT_DIR decide nothing.
count_repo
sed 's/^round_code .*/round_code = "check"/' "$fixtures/policy.toml" >"$work/.devflow.toml"
git -C "$work" -c user.name=test -c user.email=test@example.invalid commit -q -a -m "the branch renames its full gate"
r="$(record run-deep gate=deep-verify budget=2)"
DEVFLOW_GATE_DIR="$gates" expect 125 run verify --record "$r"
said err "(deep-verify), not verify" || fail "the full gate did not come from the record: $(<"$tmp/err")"
DEVFLOW_GATE_DIR="$gates" expect 125 run check --record "$r"
DEVFLOW_GATE_DIR="$gates" expect 0 run deep-verify --record "$r"
said err "deep-verify is heavy (the run's record: its full gate): 4 core(s), 8192 MB" || fail "the class of a counted gate did not come from the record: $(<"$tmp/err")"
jq -e '.gate == "deep-verify" and .exit == null and .issue == "owner/repo#7" and .branch == "main" and (.id | type) == "string"' "$(attempts 7)/1.start.json" >/dev/null ||
    fail "the attempt does not name the record's full gate, the issue, the branch and an id of its own: $(cat "$(attempts 7)/1.start.json")"
# GIT_DIR names another repository, on the same branch name: its checkout is
# not this clean commit, so the gate is refused and nothing is spent, and
# nothing is written there.
git init -q -b main "$tmp/count.$count_number.other"
GIT_DIR="$tmp/count.$count_number.other/.git" DEVFLOW_GATE_DIR="$gates" expect 125 run deep-verify --record "$r"
said err "a counted gate checks one clean commit" || fail "a gate under GIT_DIR was not refused by its checkout: $(<"$tmp/err")"
[ ! -e "$(attempts 7)/2.start.json" ] || fail "a gate under GIT_DIR spent an attempt"
[ ! -e "$tmp/count.$count_number.other/.git/dev-flow-v2" ] || fail "GIT_DIR sent attempt files into another repository"
pass "the full gate, its class and the place of the attempts come from the record"

# The issue comes from the slate's plan: from the newest revision that names
# the run, and there from the lane's repository, else the plan's, as the
# plan's own writer reads it. Only where the plan names none, the issue's
# address does. Owner, repository and number each are a directory of the
# attempts, in lower case. A run that no revision names is refused, and so is
# a lane without a repository or without a whole number for its issue.
count_repo
r="$(record run-a budget=1)"
plan="$work/.git/dev-flow-v2/slates/one/plan.json"
write_plan() { # write_plan <jq program>: the plan the next status reads
    jq "$1" "$plan" >"$plan.next"
    cp "$plan.next" "$plan"
    return 0
}
write_plan '.revisions[0].plan.lanes[0].repo = "Managed_Owner/Lane.Repo"'
[ "$(status_of --record "$r" --json | jq -r '.issue, (.directory | split("/gate-attempts/") | last)' | tr '\n' ' ')" = "managed_owner/lane.repo#7 managed_owner/lane.repo/7 " ] ||
    fail "the lane's repository does not name the issue, in lower case and in a directory each: $(status_of --record "$r" --json)"
# The same number in two repositories, the foreign one first: the lane names
# no repository, so its issue is the plan's, whatever the list of issues holds.
write_plan '.revisions[0].plan |= (del(.lanes[0].repo) | .repo = "plan/repo" |
    .issues = [{number: 7, repo: "foreign/repo", url: "https://github.com/foreign/repo/issues/7"}, {number: 7, url: "https://github.com/plan/repo/issues/7"}])'
[ "$(status_of --record "$r" --json | jq -r .issue)" = "plan/repo#7" ] || fail "an issue of another repository with the same number gave the lane its repository: $(status_of --record "$r" --json | jq -r .issue)"
write_plan 'del(.revisions[0].plan.repo) | .revisions[0].plan.issues = [{number: 7, url: "https://github.com/url/repo/issues/7"}]'
[ "$(status_of --record "$r" --json | jq -r .issue)" = "url/repo#7" ] || fail "the issue's address does not name the repository where the plan names none"
# The newest revision that names the run decides, also when the newest of all does not.
write_plan '.revisions += [(.revisions[0] | .seq = 2 | .plan.lanes[0].issue = 8 | .plan.issues[0].number = 8 | .plan.issues[0].url = "https://github.com/url/repo/issues/8"), {seq: 3, plan: {lanes: [], lane_profiles: []}}]'
[ "$(status_of --record "$r" --json | jq -r .issue)" = "url/repo#8" ] || fail "the issue does not come from the newest revision that names the run"
# A retained lane names its run too.
write_plan '.revisions += [{seq: 4, plan: {repo: "kept/repo", lanes: [], retained_lanes: [{lane: {lane: "run-a", issue: 9, run_id: "run-a"}, state: "working"}]}}]'
[ "$(status_of --record "$r" --json | jq -r .issue)" = "kept/repo#9" ] || fail "a retained lane does not name the issue of its run"
for broken in 'del(.revisions[].plan.repo) | del(.revisions[].plan.issues)' '.revisions[-1].plan.repo = "owner/.."' '.revisions[-1].plan.repo = "owner/."' '.revisions[-1].plan.repo = "no-slash"' \
    '.revisions[-1].plan.policy = {gates: {max_concurrent_full_gates: 0}}' '.revisions[-1].plan.policy = {gates: {max_concurrent_full_gates: 101}}' \
    '.revisions[-1].plan.retained_lanes[0].policy = {gates: {max_concurrent_full_gates: "many"}}' '.revisions[-1].plan.retained_lanes[0].policy = {gates: {max_concurrent_full_gates: 1.5}}' \
    '.revisions[-1].plan.retained_lanes[0].lane.issue = "9"' '.revisions[-1].plan.retained_lanes[0].lane.issue = 0' '.revisions |= map(.plan.lanes = [] | .plan.retained_lanes = [])' \
    '.revisions = {}' '[]'; do
    cp "$plan" "$plan.kept"
    write_plan "$broken"
    DEVFLOW_GATE_DIR="$gates" expect 125 status --record "$r"
    said err "the plan of slate one does not name this run with its issue and the issue's repository" || fail "a plan with '$broken' was not refused: $(<"$tmp/err")"
    DEVFLOW_GATE_DIR="$gates" expect 125 run verify --record "$r"
    cp "$plan.kept" "$plan"
done
rm "$plan"
DEVFLOW_GATE_DIR="$gates" expect 125 run verify --record "$r"
said err "the plan of slate one does not name this run" || fail "a run without a plan was not refused: $(<"$tmp/err")"
[ "$(ran_count)" -eq 0 ] || fail "a gate ran for a run that its plan does not name"
[ ! -e "$work/.git/dev-flow-v2/gate-attempts" ] || fail "a run that its plan does not name left attempt files"
pass "the issue comes from the newest revision of the slate's plan that names the run, with the lane's or the plan's repository, and a ceiling that is no number from 1 to 100 is refused"

# A counted gate starts only on the branch of its run: not in another checkout
# of the repository, not on a detached commit, and not where GIT_DIR points.
# Nothing is asked for and nothing is written.
count_repo
r="$(record run-a budget=1)"
git -C "$work" worktree add -q "$tmp/count.$count_number.conductor" -b conductor
lane_work=$work
work="$tmp/count.$count_number.conductor"
DEVFLOW_GATE_DIR="$gates" expect 125 run verify --record "$r"
said err "a counted gate starts on the branch of its run, main: this checkout is on conductor" || fail "a gate in another checkout was not refused by its branch: $(<"$tmp/err")"
work=$lane_work
git -C "$work" checkout -q --detach
DEVFLOW_GATE_DIR="$gates" expect 125 run verify --record "$r"
said err "this checkout is on no branch" || fail "a gate on a detached commit was not refused: $(<"$tmp/err")"
git -C "$work" checkout -q main
git init -q -b elsewhere "$tmp/count.$count_number.other"
GIT_DIR="$tmp/count.$count_number.other/.git" DEVFLOW_GATE_DIR="$gates" expect 125 run verify --record "$r"
said err "this checkout is on elsewhere" || fail "GIT_DIR was not answered by the branch of the run: $(<"$tmp/err")"
[ "$(ran_count)" -eq 0 ] || fail "a gate ran away from the branch of its run"
[ ! -e "$work/.git/dev-flow-v2/gate-attempts" ] || fail "a gate away from its branch left a hold or an attempt"
# status and reopen are the conductor's, from any checkout.
work="$tmp/count.$count_number.conductor"
issue_status "$r" | jq -e '.state == "available" and .branch == "main"' >/dev/null || fail "status does not read a run from another checkout"
work=$lane_work
counted 0 "$r"
pass "a counted gate starts only on the branch of its run"

# A record of another shape is refused, and nothing is guessed.
count_repo
r="$(record run-a)"
refused_record() { # refused_record <why>: the record is refused before anything runs
    DEVFLOW_GATE_DIR="$gates" expect 125 run verify --record "$r"
    said err "--record" || fail "$1: the record was not refused: $(<"$tmp/err")"
    DEVFLOW_GATE_DIR="$gates" expect 125 status --record "$r"
}
for policy in '{"policy_schema_version":3,"rounds":{},"gates":{"round_code":"verify"}}' '{"rounds":{},"gates":{}}' '{"gates":{"round_code":"verify"}}' \
    '{"rounds":null,"gates":{"round_code":"verify"}}' '{"rounds":[],"gates":{"round_code":"verify"}}' '{"rounds":{"full_gate_runs":1}}' \
    '{"rounds":{"full_gate_runs":"1"},"gates":{"round_code":"verify"}}' '{"rounds":{"full_gate_runs":0},"gates":{"round_code":"verify"}}' \
    '{"rounds":{"full_gate_runs":101},"gates":{"round_code":"verify"}}' '{"rounds":{},"gates":{"round_code":7}}' 'not json' '[]' 'null'; do
    printf '%s\n' "$policy" >"$r/policy.json"
    refused_record "policy $policy"
done
rm "$r/policy.json"
refused_record "no policy.json"
r="$(record run-b)"
for slate in '' 'two words' '..' '../up'; do
    printf '%s\n' "$slate" >"$r/owner-slate"
    refused_record "slate '$slate'"
done
rm "$r/owner-slate"
refused_record "no owner-slate"
r="$(record run-c)"
for branch in '{"version":1,"run_id":"run-c"}' '{"branch":7}' 'not json' '[]'; do
    printf '%s\n' "$branch" >"$r/branch.json"
    refused_record "branch file $branch"
done
rm "$r/branch.json"
refused_record "no branch.json"
mkdir -p "$work/.git/dev-flow-v2/elsewhere"
cp -R "$(record run-d)" "$work/.git/dev-flow-v2/elsewhere/run-d"
r="$work/.git/dev-flow-v2/elsewhere/run-d"
refused_record "a directory that is no run"
[ "$(ran_count)" -eq 0 ] || fail "a gate ran on a refused record"
[ ! -e "$work/.git/dev-flow-v2/gate-attempts" ] || fail "a refused record left attempt files"
# A ceiling in the run's own policy is not the slate's: the plan is its one source.
r="$(record run-e slate=two)"
printf '{"rounds":{},"gates":{"round_code":"verify","max_concurrent_full_gates":"many"}}\n' >"$r/policy.json"
issue_status "$r" | jq -e '.ceiling == null and .budget == null' >/dev/null || fail "a ceiling was read from the run's own policy"
pass "a record of another shape, without a slate, without a branch or outside the runs is refused"

# 1. A budget belongs to the issue. A lane that is replaced works in another
# worktree, under a fresh run with a record of its own: the count is still
# spent, and a spent budget with a red gate stays blocked there.
count_repo
run_a="$(record run-a budget=1)"
run_b="$(record run-b budget=1 branch=lane-b)"
counted 0 "$run_a"
git -C "$work" worktree add -q "$tmp/count.$count_number.lane-b" -b lane-b
first_work=$work
work="$tmp/count.$count_number.lane-b"
DEVFLOW_GATE_DIR="$gates" expect 125 run verify --record "$run_b"
said err "owner/repo#7: the budget is spent (1 of 1)" || fail "a fresh run in a second worktree did not find the budget spent: $(<"$tmp/err")"
[ "$(ran_count)" -eq 1 ] || fail "a fresh run refilled a spent budget"
STUB_MODE=exit:3 DEVFLOW_GATE_DIR="$gates" expect 3 run verify --record "$(for_issue 8 "$run_b")"
said err "attempt 1 of verify is red: exit 3" || fail "the runner's last line does not say how the attempt ended: $(<"$tmp/err")"
work=$first_work
counted 125 "$(for_issue 8 "$run_a")"
said err "owner/repo#8: the budget is spent (1 of 1) and the last full gate is red: exit 3" || fail "a red gate under a spent budget was not blocked from the first run: $(<"$tmp/err")"
[ "$(ran_count)" -eq 2 ] || fail "a spent red budget ran the gate again from another run"
# Another issue has its own count.
counted 0 "$(for_issue 9 "$run_a")"
pass "1: the budget is counted for the issue, over every worktree and run"

# Criterion 2: a spent budget with a red gate is reported as blocked, and
# status always says how the last attempt ended.
issue_status "$(for_issue 8 "$run_a")" | jq -e '.state == "blocked" and .attempts == 1 and .budget == 1 and .last.outcome == "red" and .last.detail == "exit 3" and .full_gate == "verify" and .slate == "one"' >/dev/null ||
    fail "status does not report a spent red budget as blocked: $(issue_status "$(for_issue 8 "$run_a")")"
[ "$(status_of --record "$(for_issue 8 "$run_a")")" = "owner/repo#8: blocked: the budget is spent (1 of 1) and the last full gate is red: exit 3" ] ||
    fail "the status line of a spent red budget: $(status_of --record "$(for_issue 8 "$run_a")")"
issue_status "$run_a" | jq -e '.state == "spent-green" and .last.outcome == "green"' >/dev/null || fail "a spent green budget is not reported as such"
# A higher budget from the operator, in the record of a later run, allows the
# next attempt. While budget is left a red gate is not hidden.
run_c="$(record run-c budget=2)"
issue_status "$run_c" | jq -e '.state == "available" and .next == 2' >/dev/null || fail "a higher budget does not allow the next attempt"
issue_status "$(for_issue 8 "$run_c")" | jq -e '.state == "available" and (.reason | endswith("the last full gate is red: exit 3"))' >/dev/null ||
    fail "status hides a red gate while budget is left: $(issue_status "$(for_issue 8 "$run_c")")"
issue_status "$(record run-d)" | jq -e '.state == "available" and .budget == null' >/dev/null || fail "without a budget the count does not stay open"
pass "a spent budget with a red gate is blocked in status and in the runner, and status always says how the last attempt ended"

# 2. One scope per value. The budget is the run's own, from its policy. The
# ceiling is the slate's, from the plan: the lowest among the profiles of the
# lanes in its newest revision. A ceiling is no budget, a budget is no ceiling,
# no lane can raise the ceiling of its slate, and a lane whose profile knows no
# ceiling is held by it like any other. A slot carries its slate and no ceiling.
count_repo
ceiling_one="$(record run-a ceiling=1)"
no_ceiling="$(record run-b)"
for _ in 1 2 3; do counted 0 "$ceiling_one"; done
[ "$(ran_count)" -eq 3 ] || fail "a ceiling of 1 was taken for a budget"
STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch holder run verify --record "$no_ceiling" --poll 0.1
holder=$launched
wait_for "the gate of the lane without a ceiling to start" entered 1
jq -e '.slate == "one" and .issue == "owner/repo#7" and (has("ceiling") | not)' "$(slot_files)" >/dev/null || fail "a counted slot does not carry its slate and its issue, and nothing else: $(cat "$(slot_files)")"
# A lane of another slate with a budget only is not held by this ceiling.
STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch other-slate run verify --record "$(for_issue 8 "$(record run-c slate=two budget=1)")" --poll 0.1
other_slate=$launched
wait_for "a gate of another slate to start beside it" entered 2
# The lane with the ceiling of 1 is held by the gate of the lane without one.
DEVFLOW_GATE_DIR="$gates" launch held run verify --record "$(for_issue 9 "$ceiling_one")" --poll 0.1
held=$launched
wait_for "the lane with the ceiling to be held" said held.err "the ceiling of slate one: 1 of 1 full gate(s) running"
[ "$(ran_count)" -eq 5 ] || fail "a gate without a ceiling did not count for its slate's ceiling"
release_gates "$holder" "$other_slate" "$held"
[ "$(ran_count)" -eq 6 ] || fail "the held request did not run once the place was free"
# A lane with a higher ceiling in its profile, or with none, does not raise the ceiling of its slate.
rm -f "$STUB_DIR"/entered.*
STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch holder run verify --record "$ceiling_one" --poll 0.1
holder=$launched
wait_for "the gate with the ceiling of 1 to start" entered 1
DEVFLOW_GATE_DIR="$gates" launch higher run verify --record "$(for_issue 9 "$(record run-d ceiling=5)")" --poll 0.1
higher=$launched
wait_for "the lane with the higher ceiling to wait" said higher.err "the ceiling of slate one: 1 of 1 full gate(s) running"
DEVFLOW_GATE_DIR="$gates" launch none run verify --record "$(for_issue 10 "$no_ceiling")" --poll 0.1
none=$launched
wait_for "the lane without a ceiling to wait" said none.err "the ceiling of slate one: 1 of 1 full gate(s) running"
[ "$(ran_count)" -eq 7 ] || fail "a lane raised the ceiling of its slate"
release_gates "$holder" "$higher" "$none"
# The newest revision of the plan decides: once it gives every lane of the
# slate a ceiling of 2, two full gates of the slate run at once, and a third waits.
plan="$work/.git/dev-flow-v2/slates/one/plan.json"
jq '.revisions += [(.revisions[-1] | .seq = 2 | .plan.lane_profiles |= map(.policy.gates.max_concurrent_full_gates = 2))]' "$plan" >"$plan.next"
cp "$plan.next" "$plan"
issue_status "$ceiling_one" | jq -e '.ceiling == 2 and .slate == "one"' >/dev/null || fail "the ceiling does not come from the newest revision of the plan: $(issue_status "$ceiling_one")"
rm -f "$STUB_DIR"/entered.*
STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch first run verify --record "$ceiling_one" --poll 0.1
first_gate=$launched
STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch second run verify --record "$(for_issue 9 "$ceiling_one")" --poll 0.1
second_gate=$launched
wait_for "two gates of the slate to run at once under a ceiling of 2" entered 2
DEVFLOW_GATE_DIR="$gates" launch third run verify --record "$(for_issue 10 "$no_ceiling")" --poll 0.1
third_gate=$launched
wait_for "the third gate to be held by the ceiling of 2" said third.err "the ceiling of slate one: 2 of 2 full gate(s) running"
release_gates "$first_gate" "$second_gate" "$third_gate"
# The ceiling is read again before each look. Two gates run under the ceiling
# of 2 and a third waits. A lane with a ceiling of 1 joins the plan; when one
# of the two ends, the third is still held, now by the ceiling of 1.
rm -f "$STUB_DIR"/entered.*
STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch lower-first run verify --record "$ceiling_one" --poll 0.1
first_gate=$launched
STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch lower-second run verify --record "$(for_issue 9 "$ceiling_one")" --poll 0.1
second_gate=$launched
wait_for "two gates of the slate to run at once" entered 2
third_record="$(for_issue 13 "$no_ceiling")"
: >"$tmp/lower-third.looks"
ADMISSION_LOOKS="$tmp/lower-third.looks" AT_ADMISSION_DONE="$tmp" PATH="$tmp/at-admission:$PATH" STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" \
    launch lower-third run verify --record "$third_record" --wait-max 3600 --poll 0.1
third_gate=$launched
wait_for "the third gate to be held by the ceiling of 2" said lower-third.err "the ceiling of slate one: 2 of 2 full gate(s) running"
third_looked_again() {
    [ "$(wc -l <"$tmp/lower-third.looks")" -ge "$1" ] || [ -e "$(attempts 13)/1.start.json" ] || finished "$third_gate"
}
wait_for_third_runner() {
    local looks_before
    looks_before="$(wc -l <"$tmp/lower-third.looks")"
    (wait_for "the third runner to look twice more $1" third_looked_again "$((looks_before + 2))") ||
        fail "third runner: $(cat "$tmp/lower-third.err")"
}
# The first look after publication may have read the old ceiling before
# taking the admission lock. The second began with the new ceiling.
# After one gate ends, two more looks prove the third still waits with one slot held.
record run-low ceiling=1 issue=12 >/dev/null
wait_for_third_runner "after the ceiling changed"
kill -TERM "$first_gate"
ended "$first_gate"
wait_for_third_runner "after the first gate ended"
entered 2 || fail "a gate started over the ceiling that joined the plan while it waited"
[ ! -e "$(attempts 13)/1.start.json" ] || fail "the third gate started under the ceiling it was called with, not the slate's of that moment"
issue_status "$third_record" | jq -e '.ceiling == 1' >/dev/null || fail "status does not show the lower ceiling that joined the plan: $(issue_status "$third_record")"
# A plan that no longer names the run ends the waiting runner like at the call.
jq --arg run "$(basename "$no_ceiling").i13" '.revisions[-1].plan.lanes |= map(select(.run_id != $run))' "$plan" >"$plan.next"
cp "$plan.next" "$plan"
ended "$third_gate"
[ "$ended_status" -eq 125 ] || fail "a waiting runner whose plan no longer names its run ended $ended_status, expected 125: $(cat "$tmp/lower-third.err")"
said lower-third.err "the plan of slate one does not name this run" || fail "the waiting runner did not say that its plan no longer names it: $(cat "$tmp/lower-third.err")"
release_gates "$second_gate"
# A retained lane's own profile counts for the slate too, and where no lane has
# a profile the plan's policy is every lane's.
jq '.revisions += [{seq: 3, plan: {repo: "owner/repo", lanes: [{lane: "run-a", issue: 7, run_id: "run-a"}], policy: {gates: {max_concurrent_full_gates: 4}},
    retained_lanes: [{lane: {lane: "kept", issue: 5, run_id: "run-kept"}, policy: {gates: {max_concurrent_full_gates: 3}}, state: "working"}]}}]' "$plan" >"$plan.next"
cp "$plan.next" "$plan"
issue_status "$ceiling_one" | jq -e '.ceiling == 3' >/dev/null || fail "a retained lane's profile and the plan's policy are not read for the ceiling: $(issue_status "$ceiling_one")"
pass "2: the budget is the run's and the ceiling is the slate's, each from one source, and no lane raises a ceiling"

# One issue has one full gate at a time, whatever budget is left: with a
# budget of 2 and with none. While an attempt runs, a second request for the
# issue is refused, also from another run. Nothing is spent and no hold is made.
count_repo
for pair in "2 21" "null 22"; do
    budget=${pair% *}
    issue=${pair#* }
    rm -f "$STUB_DIR"/entered.*
    r="$(record "run-first-$issue" "budget=$budget" "issue=$issue" "slate=slate-$issue")"
    STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch running run verify --record "$r" --poll 0.1
    running=$launched
    wait_for "the first gate of the issue to start" entered 1
    counted 125 "$r"
    said err "owner/repo#$issue: attempt 1 is running, and one issue has one full gate at a time" || fail "budget $budget: a second gate of one issue was not refused while the first runs: $(<"$tmp/err")"
    counted 125 "$(record "run-second-$issue" "budget=$budget" "issue=$issue" "slate=slate-$issue")"
    [ "$(find "$(attempts "$issue")" -name '2.*' | wc -l)" -eq 0 ] || fail "budget $budget: a refused second gate left a hold or a start: $(ls "$(attempts "$issue")")"
    release_gates "$running"
    [ "$ended_status" -eq 0 ] || fail "budget $budget: the first gate ended $ended_status"
done
[ "$(ran_count)" -eq 2 ] || fail "a second gate of an issue ran beside the first"
pass "one issue has one full gate at a time, whatever budget is left"

# 3. A finish names its attempt. Attempt 1 ends green and attempt 2 red: each
# end is written into its own files.
count_repo
r="$(record run-a budget=3)"
counted 0 "$r"
STUB_MODE=exit:3 counted 3 "$r"
jq -e '.attempt == 1 and .exit == 0' "$(attempts 7)/1.result.json" >/dev/null || fail "attempt 1 did not get its own result"
jq -e '.attempt == 2 and .exit == 3' "$(attempts 7)/2.result.json" >/dev/null || fail "the end of attempt 2 is not in its own file"
# A second end for one attempt writes nothing, and says so.
(cd "$work" && node --input-type=module -e '
const { openLedger } = await import(process.argv[1] + "/lib/gate-ledger.mjs");
const ledger = openLedger({ root: process.argv[2], issue: "owner/repo#7", gate: "verify", budget: undefined }, () => true);
const finish = ledger.start(ledger.request(Date.now() + 60000).attempt, {}, {});
if (finish(3, null, null).outcome !== "red") throw new Error("the first end was not read back as red");
const second = finish(0, null, null);
if (second.outcome !== "unknown" || !second.detail.includes("there already")) throw new Error("a second end was accepted: " + JSON.stringify(second));' \
    "$asset_dir" "$work/.git/dev-flow-v2") || fail "an attempt took a second result"
jq -e '.attempt == 3 and .exit == 3' "$(attempts 7)/3.result.json" >/dev/null || fail "a late second end replaced the result of attempt 3"
pass "3: the end of an attempt is written by the runner that started it, into that attempt's file, once"

# 4. A slot can always be released, because there is nothing to release: the
# place under the ceiling is the runner's slot. A runner that is killed leaves
# it free, whatever a plan says about its lane, and its attempt is not green.
count_repo
r="$(record run-a budget=1 ceiling=1)"
STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch killed run verify --record "$r" --poll 0.1
killed=$launched
wait_for "the gate to start" entered 1
kill -KILL "$killed"
ended "$killed"
STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch after run verify --record "$(for_issue 8 "$r")" --poll 0.1
after=$launched
wait_for "the next gate of the slate to start" entered 2
release_gates "$after"
[ "$ended_status" -eq 0 ] || fail "the gate after a killed runner ended $ended_status"
issue_status "$r" | jq -e '.state == "blocked" and .last.outcome == "unknown" and (.last.detail | contains("its runner died"))' >/dev/null ||
    fail "the attempt of a killed runner is not unknown: $(issue_status "$r")"
# The lane leaves the plan while its gate runs: the attempt is still written
# down as it ended, and the slot is free afterwards.
rm -f "$STUB_DIR"/entered.*
r="$(record run-leaves budget=1 ceiling=1 slate=leaves issue=31)"
STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch leaving run verify --record "$r" --poll 0.1
leaving=$launched
wait_for "the gate of the lane that leaves to start" entered 1
jq '.revisions |= map(.plan.lanes = [])' "$work/.git/dev-flow-v2/slates/leaves/plan.json" >"$tmp/plan.left"
cp "$tmp/plan.left" "$work/.git/dev-flow-v2/slates/leaves/plan.json"
release_gates "$leaving"
[ "$ended_status" -eq 0 ] || fail "the gate of a lane that left its plan ended $ended_status: $(cat "$tmp/leaving.err")"
said leaving.err "attempt 1 of verify is green" || fail "the attempt of a lane that left its plan was not written down as green: $(cat "$tmp/leaving.err")"
jq -e '.exit == 0 and .signal == null' "$(attempts 31)/1.result.json" >/dev/null || fail "the result of a lane that left its plan is missing"
[ -z "$(slot_files)" ] || fail "the slot of a lane that left its plan was not freed"
pass "4: a killed runner frees its slate's place, and its attempt is unknown; a lane that leaves the plan while its gate runs still ends it and frees its place"

# 5. Green only by an explicit zero. Every other result is red or unknown.
count_repo
r="$(record run-a budget=1)"
counted 0 "$r"
said err "attempt 1 of verify is green: exit 0 on $(git -C "$work" rev-parse HEAD)" || fail "the last line of a green run does not say so: $(<"$tmp/err")"
issue_status "$r" | jq -e '.state == "spent-green"' >/dev/null || fail "an exit status of 0 on a clean commit is not green"
result="$(attempts 7)/1.result.json"
head_commit="$(git -C "$work" rev-parse HEAD)"
start_id="$(jq -r .id "$(attempts 7)/1.start.json")"
jq -e --arg id "$start_id" '.start == $id' "$result" >/dev/null || fail "the result does not repeat the id of its start: $(cat "$result")"
for content in '"exit":"0","signal":null,"stopped":null' '"signal":null,"stopped":null' '"exit":null,"signal":null,"stopped":null' '"exit":0,"stopped":null' \
    '"exit":0,"signal":"SIGTERM","stopped":null' '"exit":true,"signal":null,"stopped":null' '"exit":0.0001,"signal":null,"stopped":null' \
    '"exit":0,"signal":null' '"exit":0,"signal":null,"stopped":"SIGTERM"'; do
    rm -f "$result"
    printf '{"format":1,"issue":"owner/repo#7","attempt":1,"start":"%s",%s,"commit":"%s","clean":true}\n' "$start_id" "$content" "$head_commit" >"$result"
    issue_status "$r" | jq -e '.state == "blocked" and .last.outcome != "green"' >/dev/null || fail "a result with $content reads as green: $(issue_status "$r")"
done
# The same result in the format this runner writes is green; in another format it is not.
printf '{"format":1,"issue":"owner/repo#7","attempt":1,"start":"%s","exit":0,"signal":null,"stopped":null,"commit":"%s","clean":true}\n' "$start_id" "$head_commit" >"$result"
issue_status "$r" | jq -e '.state == "spent-green"' >/dev/null || fail "the written form of a green result is not green: $(issue_status "$r")"
printf '{"format":2,"issue":"owner/repo#7","attempt":1,"start":"%s","exit":0,"signal":null,"stopped":null,"commit":"%s","clean":true}\n' "$start_id" "$head_commit" >"$result"
issue_status "$r" | jq -e '.state == "blocked" and (.last.detail | contains("another format"))' >/dev/null || fail "a result in another format reads as green"
# A result belongs to its start: one that names another start, or none, is not green.
for start in '"start":"00000000-0000-4000-8000-000000000000",' ''; do
    printf '{"format":1,"issue":"owner/repo#7","attempt":1,%s"exit":0,"signal":null,"stopped":null,"commit":"%s","clean":true}\n' "$start" "$head_commit" >"$result"
    issue_status "$r" | jq -e '.state == "blocked" and (.last.detail | contains("does not belong to this start"))' >/dev/null ||
        fail "a result with '$start' reads as the result of this start: $(issue_status "$r")"
done
rm -f "$result"
: >"$result"
issue_status "$r" | jq -e '.state == "blocked" and .last.outcome == "unknown"' >/dev/null || fail "an empty result reads as green"
rm -f "$result"
issue_status "$r" | jq -e '.state == "blocked" and .last.outcome == "unknown"' >/dev/null || fail "a missing result reads as green"
# A gate that died by a signal is red.
STUB_MODE=die:TERM DEVFLOW_GATE_DIR="$gates" ending run verify --record "$(for_issue 8 "$r")" >/dev/null
issue_status "$(for_issue 8 "$r")" | jq -e '.state == "blocked" and .last.outcome == "red" and .last.detail == "signal SIGTERM"' >/dev/null || fail "a gate that died by a signal is not red: $(issue_status "$(for_issue 8 "$r")")"
# A gate that could not be started is red too.
PATH="$tmp/no-task" DEVFLOW_GATE_DIR="$gates" expect 127 run verify --record "$(for_issue 9 "$r")"
issue_status "$(for_issue 9 "$r")" | jq -e '.state == "blocked" and .last.outcome == "red" and .last.detail == "exit 127"' >/dev/null || fail "a gate that never started is not red: $(issue_status "$(for_issue 9 "$r")")"
pass "5: only a result with the number 0 and no signal, which belongs to its start, is green"

# A gate that cannot become green does not start, and spends nothing. Called
# on a tree that is not clean it is refused at once: no hold and no start. The
# next request on the clean commit gets attempt 1.
count_repo
r="$(record run-a budget=1)"
: >"$work/untracked"
counted 125 "$r"
said err "a counted gate checks one clean commit, and this checkout has changes that are not committed, or no commit: nothing was spent" || fail "a gate on a tree that was not clean was not refused: $(<"$tmp/err")"
[ ! -e "$work/.git/dev-flow-v2/gate-attempts" ] || fail "a gate on a tree that was not clean left a hold or a start"
rm "$work/untracked"
# The same for a checkout that changes while the gate waits for room: the
# runner looks once more before it asks, ends with 125 and writes no start.
r8="$(for_issue 8 "$(record run-held budget=1 ceiling=1 slate=held)")"
STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch holder run verify --record "$(for_issue 9 "$(record run-held budget=1 ceiling=1 slate=held)")" --poll 0.1
holder=$launched
wait_for "the slate's one gate to start" entered 1
called_on="$(git -C "$work" rev-parse HEAD)"
DEVFLOW_GATE_DIR="$gates" launch waiting run verify --record "$r8" --wait-max 3600 --poll 0.1
waiting=$launched
wait_for "the second gate of the slate to be held" said waiting.err "the ceiling of slate held: 1 of 1 full gate(s) running"
git -C "$work" -c user.name=test -c user.email=test@example.invalid commit -q --allow-empty -m "moved while the gate waited"
ended "$waiting"
[ "$ended_status" -eq 125 ] || fail "a gate whose commit moved while it waited ended $ended_status, expected 125: $(cat "$tmp/waiting.err")"
said waiting.err "the checkout changed while verify waited: a counted gate checks the one clean commit it was called on ($called_on), and nothing was spent" ||
    fail "the runner did not say that the checkout changed: $(cat "$tmp/waiting.err")"
[ -z "$(find "$(attempts 8)" -name '*.start.json')" ] || fail "a gate whose commit moved while it waited wrote a start"
release_gates "$holder"
counted 0 "$r8"
said err "attempt 1 of verify is green" || fail "after a refusal that spent nothing the next request did not get attempt 1: $(<"$tmp/err")"
counted 0 "$r"
said err "attempt 1 of verify is green" || fail "after a tree that was not clean the next request did not get attempt 1: $(<"$tmp/err")"
[ "$(ran_count)" -eq 3 ] || fail "the gates of the refusals ran $(ran_count) times, expected 3"
pass "a counted gate on a tree that is not clean, or whose checkout changes while it waits, does not start and spends nothing"

# A counted run ends 0 only when its own attempt then reads as green. A gate
# that leaves a file behind or that moves the commit while it runs is unknown,
# and the runner ends with 125 and says why.
count_repo
r="$(record run-a budget=1)"
STUB_MODE=dirty counted 125 "$(for_issue 8 "$r")"
said err "attempt 1 of verify is unknown: the gate ended 0, but not on one clean commit that stayed in place" || fail "a gate that left a file behind did not end with its reason: $(<"$tmp/err")"
rm "$work/left-behind"
STUB_MODE=moved counted 125 "$(for_issue 9 "$r")"
for issue in 8 9; do
    issue_status "$(for_issue "$issue" "$r")" | jq -e '.state == "blocked" and .last.outcome == "unknown" and (.last.detail | contains("not on one clean commit"))' >/dev/null ||
        fail "issue $issue: an exit status of 0 without one clean, unmoved commit is green: $(issue_status "$(for_issue "$issue" "$r")")"
done
[ "$(ran_count)" -eq 2 ] || fail "the two gates did not both run"
counted 0 "$(for_issue 10 "$r")"
issue_status "$(for_issue 10 "$r")" | jq -e --arg commit "$(git -C "$work" rev-parse HEAD)" '.state == "spent-green" and .last.commit == $commit' >/dev/null ||
    fail "a green attempt does not name its commit"
# An attempt counted under another gate name is not green for this full gate.
r_other="$(record run-b budget=1 gate=other-gate)"
issue_status "$(for_issue 10 "$r_other")" | jq -e '.state == "blocked" and (.last.detail | contains("and not the full gate other-gate"))' >/dev/null ||
    fail "a green run of another gate reads as green for this record's full gate: $(issue_status "$(for_issue 10 "$r_other")")"
# A gate that was told to stop has shown nothing, also when it then ends 0.
for number in 11 12 13; do
    rm -f "$STUB_DIR"/entered.*
    case "$number" in 11) signal=TERM ;; 12) signal=INT ;; *) signal=HUP ;; esac
    PATH="$tmp/stops:$PATH" STUB_MODE=stop-zero DEVFLOW_GATE_DIR="$gates" launch stopped run verify --record "$(for_issue "$number" "$r")" --poll 0.1
    wait_for "the gate that ends 0 on a signal to start" entered 1
    kill -s "$signal" "$launched"
    ended "$launched"
    [ "$ended_status" -eq 125 ] || fail "a gate that ended 0 after SIG$signal ended the runner with $ended_status, expected 125: $(cat "$tmp/stopped.err")"
    said stopped.err "attempt 1 of verify is unknown: the gate ended 0 after a stop signal (SIG$signal) was sent on to it" || fail "the runner did not say that SIG$signal was sent on: $(cat "$tmp/stopped.err")"
    issue_status "$(for_issue "$number" "$r")" | jq -e '.state == "blocked" and .last.outcome == "unknown"' >/dev/null || fail "a gate stopped by SIG$signal reads as green: $(issue_status "$(for_issue "$number" "$r")")"
done
# A result that the runner could not write is not green, whatever is found in its place.
mkdir -p "$(attempts 14)"
stolen="{\"format\":1,\"issue\":\"owner/repo#14\",\"attempt\":1,\"exit\":0,\"signal\":null,\"stopped\":null,\"commit\":\"$(git -C "$work" rev-parse HEAD)\",\"clean\":true}"
STOLEN_FILE="$(attempts 14)/1.result.json" STOLEN_RESULT="$stolen" PATH="$tmp/stops:$PATH" STUB_MODE=steal-result DEVFLOW_GATE_DIR="$gates" expect 125 run verify --record "$(for_issue 14 "$r")"
said err "attempt 1 of verify is unknown: a result of this attempt was there already" || fail "a run whose result it could not write ended as green: $(<"$tmp/err")"
# The attempt is bound to the commit the runner read when it was called. A
# commit made between that moment and the start of the gate (here: when the
# runner takes the admission lock) leaves the attempt unknown, though the tree
# is clean at the start and at the end.
r15="$(for_issue 15 "$r")"
AT_ADMISSION='git -C "$AT_WORK" -c user.name=test -c user.email=test@example.invalid commit -q --allow-empty -m "moved before the start"' \
    AT_WORK="$work" AT_ADMISSION_DONE="$tmp/at-admission.15" PATH="$tmp/at-admission:$PATH" DEVFLOW_GATE_DIR="$gates" expect 125 run verify --record "$r15"
said err "attempt 1 of verify is unknown: the gate ended 0, but not on one clean commit that stayed in place" || fail "a commit made before the gate started left the attempt green: $(<"$tmp/err")"
jq -e --arg now "$(git -C "$work" rev-parse HEAD)" '.commit != $now and .clean == true' "$(attempts 15)/1.start.json" >/dev/null || fail "the start does not hold the commit the runner was called on"
# No git command runs while the admission lock is held.
ADMISSION_LOCK="$gates/admission.lock" GIT_UNDER_LOCK="$tmp/git-under-lock" PATH="$tmp/watched-git:$PATH" counted 0 "$(for_issue 16 "$r")"
[ ! -e "$tmp/git-under-lock" ] || fail "git ran under the admission lock: $(cat "$tmp/git-under-lock")"
pass "a counted run ends 0 only when its attempt reads as green: one clean commit from call to end, the record's gate, no stop sent on, its own result"

# 6 and criterion 1. The ceiling holds a full gate back, the hold has a
# deadline that is fixed when it starts, and a retry or a new head does not
# move it.
count_repo
r="$(record run-a ceiling=1)"
STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch holder run verify --record "$r" --poll 0.1
holder=$launched
wait_for "the slate's one gate to start" entered 1
(
    export DEVFLOW_GATE_DIR="$gates"
    exec 9<"$gates/admission.lock"
    flock -n 9
    status_json() {
        status_of --json || return 1
        echo read >>"$tmp/status.reads"
        [ "$unlock" = no ] || flock -u 9
    }
    unlock=no
    : >"$tmp/status.reads"
    if (expect_slate_one 3) 2>"$tmp/locked.err"; then
        fail "status succeeded with the admission lock held"
    fi
    said locked.err "admission lock stayed taken for 3 status reads" || fail "unexpected failure: $(<"$tmp/locked.err")"
    reads="$(wc -l <"$tmp/status.reads")"
    [ "$reads" -eq 3 ] || fail "expected 3 status reads with the lock held, got $reads"

    # Unlock only after the first real status has observed contention.
    unlock=yes
    : >"$tmp/status.reads"
    expect_slate_one 2
    reads="$(wc -l <"$tmp/status.reads")"
    [ "$reads" -eq 2 ] || fail "expected 2 status reads across the unlock, got $reads"
)
(
    status_json() {
        echo read >>"$tmp/status.reads"
        echo "$answer"
        [ "$answer" != "$failed" ]
    }
    failed='{"slots":{"held":[{"slate":"one"}]}}'
    for answer in '{"slots":{"held":[{"slate":"two"}]}}' '{"slots":{"held":[{}]}}' '{"slots":{"held":[{"slate":"one"},{}]}}' \
        '{"slots":{"held":[]}}' '{"slots":[]}' '{}' 'invalid' '{"slots":null} {"slots":null}' "$failed $failed" "$failed"; do
        : >"$tmp/status.reads"
        if (expect_slate_one 2) 2>"$tmp/slate.err"; then
            fail "accepted status: $answer"
        fi
        reason="status does not show the slate of the held slot"
        [ "$answer" != "$failed" ] || reason="status failed"
        said slate.err "$reason: $answer" || fail "unexpected failure: $(<"$tmp/slate.err")"
        [ "$(wc -l <"$tmp/status.reads")" -eq 1 ] || fail "asked again after status showed: $answer"
    done
)
pass "only a null slots reading retries, until the admission lock clears or the limit is reached"
DEVFLOW_GATE_DIR="$gates" launch held run verify --record "$(for_issue 8 "$r")" --wait-max 3600 --poll 0.1
held=$launched
wait_for "the second gate of the slate to be held" said held.err "waiting for room to run verify (heavy): the ceiling of slate one: 1 of 1 full gate(s) running"
[ "$(ran_count)" -eq 1 ] || fail "a gate over the ceiling ran"
hold="$(attempts 8)/1.hold.1.json"
jq -e '.deadline_at | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z$")' "$hold" >/dev/null || fail "the hold has no deadline: $(cat "$hold" 2>&1)"
cp "$hold" "$tmp/hold.first"
issue_status "$(for_issue 8 "$r")" | jq -e --slurpfile hold "$hold" '.state == "available" and .hold.expired == false and .hold.deadline_at == $hold[0].deadline_at and
    (.reason | endswith("; attempt 1 is asked for, and its hold runs until " + $hold[0].deadline_at))' >/dev/null ||
    fail "status does not report the open hold with its deadline: $(issue_status "$(for_issue 8 "$r")")"
# The waiting gate takes the admission lock at each poll. Status reports
# null slots if it meets that lock while the gate is deciding.
DEVFLOW_GATE_DIR="$gates" expect_slate_one 50
# The waiting runner is stopped; a retry with a longer wait, on a new head,
# reads the same deadline.
kill -TERM "$held"
ended "$held"
git -C "$work" -c user.name=test -c user.email=test@example.invalid commit -q --allow-empty -m "a new head"
DEVFLOW_GATE_DIR="$gates" launch retry run verify --record "$(for_issue 8 "$r")" --wait-max 7200 --poll 0.1
retry=$launched
wait_for "the retry to be held" said retry.err "the ceiling of slate one: 1 of 1 full gate(s) running"
cmp -s "$hold" "$tmp/hold.first" || fail "a retry on a new head moved the deadline of the hold"
[ "$(find "$(attempts 8)" -name '*.hold.*' | wc -l)" -eq 1 ] || fail "a retry made a second hold"
kill -TERM "$retry"
ended "$retry"
# A hold that ends at once: its maker looks once, is held and ends with 124.
DEVFLOW_GATE_DIR="$gates" expect 124 run verify --record "$(for_issue 9 "$r")" --wait-max 0
said err "verify was not admitted within 0 s and did not start: the ceiling of slate one: 1 of 1 full gate(s) running" || fail "a hold that ran out was not reported: $(<"$tmp/err")"
# 7. The timed-out hold is visible in status at once, as blocked.
issue_status "$(for_issue 9 "$r")" | jq -e '.state == "blocked" and .hold.expired == true and (.reason | startswith("the hold of attempt 1 expired at "))' >/dev/null ||
    fail "status does not report the expired hold as blocked: $(issue_status "$(for_issue 9 "$r")")"
case "$(status_of --record "$(for_issue 9 "$r")")" in "owner/repo#9: blocked: the hold of attempt 1 expired at "*) ;; *) fail "the status line of an expired hold: $(status_of --record "$(for_issue 9 "$r")")" ;; esac
# The place becomes free. A request after the deadline is still not admitted,
# with any wait and from any run, and the hold is as it was.
cp "$(attempts 9)/1.hold.1.json" "$tmp/hold.expired"
release_gates "$holder"
[ -z "$(slot_files)" ] || fail "the slate's place was not freed"
DEVFLOW_GATE_DIR="$gates" expect 124 run verify --record "$(for_issue 9 "$r")" --wait-max 3600
said err "owner/repo#9: the hold of attempt 1 expired at " || fail "a request after the deadline was not refused by the hold: $(<"$tmp/err")"
DEVFLOW_GATE_DIR="$gates" expect 124 run verify --record "$(for_issue 9 "$(record run-b)")" --wait-max 3600
cmp -s "$(attempts 9)/1.hold.1.json" "$tmp/hold.expired" || fail "a request after the deadline changed the hold"
[ "$(ran_count)" -eq 1 ] || fail "a request was admitted after the deadline of its hold"
[ ! -e "$(attempts 9)/1.start.json" ] || fail "a request after the deadline started an attempt"
pass "6: the ceiling holds a full gate, and the hold's deadline is fixed at its start for every retry and head"
pass "7: a hold that ran out is blocked in status at once"

# Reopen sets an expired hold aside, and nothing else. It refuses a hold that
# has not expired and an issue without one. Nothing is removed or renamed, so
# reopening the same hold twice is one reopening, and a later reopen cannot
# touch the hold that came after it.
DEVFLOW_GATE_DIR="$gates" expect 125 reopen --record "$(for_issue 8 "$r")"
said err "owner/repo#8 has no expired hold" || fail "reopen did not refuse an open hold: $(<"$tmp/err")"
DEVFLOW_GATE_DIR="$gates" expect 125 reopen --record "$r"
DEVFLOW_GATE_DIR="$gates" expect 0 reopen --record "$(for_issue 9 "$r")"
said err "set aside: $(attempts 9)/1.hold.1.json" || fail "reopen did not say which hold it set aside: $(<"$tmp/err")"
cmp -s "$(attempts 9)/1.hold.1.json" "$tmp/hold.expired" || fail "reopen changed the hold it set aside"
[ -e "$(attempts 9)/1.reopen.1.json" ] || fail "reopen left no mark of its own"
issue_status "$(for_issue 9 "$r")" | jq -e '.state == "available" and .hold == null and .attempts == 0' >/dev/null || fail "after reopen the issue is not available: $(issue_status "$(for_issue 9 "$r")")"
DEVFLOW_GATE_DIR="$gates" expect 125 reopen --record "$(for_issue 9 "$r")"
rm -f "$STUB_DIR"/entered.*
STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch holder run verify --record "$r" --poll 0.1
holder=$launched
wait_for "the slate's gate to start again" entered 1
DEVFLOW_GATE_DIR="$gates" launch second-hold run verify --record "$(for_issue 9 "$r")" --wait-max 3600 --poll 0.1
second_hold=$launched
wait_for "the request after reopen to be held under a new hold" test -e "$(attempts 9)/1.hold.2.json"
cp "$(attempts 9)/1.hold.2.json" "$tmp/hold.second"
DEVFLOW_GATE_DIR="$gates" expect 125 reopen --record "$(for_issue 9 "$r")"
cmp -s "$(attempts 9)/1.hold.2.json" "$tmp/hold.second" || fail "a late reopen touched the hold that came after it"
[ ! -e "$(attempts 9)/1.reopen.2.json" ] || fail "a late reopen set a hold aside that has not expired"
release_gates "$holder" "$second_hold"
[ "$(ran_count)" -eq 3 ] || fail "the request after reopen did not run"
pass "reopen sets an expired hold aside once, and only an expired one"

# A request is never admitted after its deadline, also when the machine slept.
# The monotonic clock stands still then, so a waiting runner looks at the wall
# clock too. Here a preload adds six hours to the runner's wall clock once a
# file exists: the runner, held by the ceiling with an hour to wait, ends with
# 124 at its next look and starts nothing.
count_repo
r="$(record run-a budget=1 ceiling=1)"
printf '%s\n' 'import { existsSync } from "node:fs";' 'const now = Date.now;' \
    'Date.now = () => now() + (existsSync(process.env.CLOCK_JUMPED) ? Number(process.env.CLOCK_JUMP_MINUTES ?? 360) * 60000 : 0);' >"$tmp/clock.mjs"
STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch holder run verify --record "$r" --poll 0.1
holder=$launched
wait_for "the slate's one gate to start" entered 1
NODE_OPTIONS="--import $tmp/clock.mjs" CLOCK_JUMPED="$tmp/clock.jumped" DEVFLOW_GATE_DIR="$gates" \
    launch asleep run verify --record "$(for_issue 8 "$r")" --wait-max 3600 --poll 0.1
asleep=$launched
wait_for "the second gate of the slate to be held" said asleep.err "the ceiling of slate one: 1 of 1 full gate(s) running"
: >"$tmp/clock.jumped"
ended "$asleep"
[ "$ended_status" -eq 124 ] || fail "a runner whose hold ran out on the wall clock ended $ended_status, expected 124: $(cat "$tmp/asleep.err")"
said asleep.err "verify was not admitted within 3600 s and did not start" || fail "the runner did not say that it was not admitted: $(cat "$tmp/asleep.err")"
[ ! -e "$(attempts 8)/1.start.json" ] || fail "a gate was admitted after the wall-clock deadline of its hold"
release_gates "$holder"
[ "$(ran_count)" -eq 1 ] || fail "a gate ran after the deadline of its hold"
pass "a waiting runner ends when the wall clock has passed the deadline of its hold, also after the machine slept"

# A retry has the rest of the hold and no more, whatever its own --wait-max.
# The first request makes the hold with an hour to wait and is stopped. The
# retry asks with two hours and is held by the ceiling. Then its wall clock
# moves 90 minutes ahead: past the deadline of the hold, before its own. It
# ends with 124 and starts nothing, and no second hold was made.
count_repo
rm -f "$tmp/clock.jumped"
r="$(record run-a budget=1 ceiling=1)"
r8="$(for_issue 8 "$r")"
STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch holder run verify --record "$r" --poll 0.1
holder=$launched
wait_for "the slate's one gate to start" entered 1
DEVFLOW_GATE_DIR="$gates" launch first-ask run verify --record "$r8" --wait-max 3600 --poll 0.1
wait_for "the first request to be held" said first-ask.err "the ceiling of slate one: 1 of 1 full gate(s) running"
kill -TERM "$launched"
ended "$launched"
NODE_OPTIONS="--import $tmp/clock.mjs" CLOCK_JUMPED="$tmp/clock.jumped" CLOCK_JUMP_MINUTES=90 DEVFLOW_GATE_DIR="$gates" \
    launch retry-ask run verify --record "$r8" --wait-max 7200 --poll 0.1
retry_ask=$launched
wait_for "the retry to be held" said retry-ask.err "the ceiling of slate one: 1 of 1 full gate(s) running"
: >"$tmp/clock.jumped"
ended "$retry_ask"
[ "$ended_status" -eq 124 ] || fail "a retry with a longer wait than the rest of its hold ended $ended_status, expected 124: $(cat "$tmp/retry-ask.err")"
said retry-ask.err "verify was not admitted within" || fail "the retry did not say that it was not admitted: $(cat "$tmp/retry-ask.err")"
[ ! -e "$(attempts 8)/1.start.json" ] || fail "a retry was admitted after the deadline of the hold it joined"
[ "$(find "$(attempts 8)" -name '*.hold.*' | wc -l)" -eq 1 ] || fail "the retry made a hold of its own"
release_gates "$holder"
[ "$(ran_count)" -eq 1 ] || fail "a gate ran after the deadline of its hold"
pass "a retry has the rest of the hold and no more, whatever its own wait"

# One process asks for one attempt, once. This runner asks for attempt 1 and
# has all the time it wants. While it decides for the first time, another
# runner starts that attempt: the stand-in flock writes the start at the
# moment this runner takes the admission lock. It ends with 125 and says so.
# The budget would allow two more attempts, and it asks for neither: no hold
# of attempt 2 is left behind.
count_repo
r="$(record run-a budget=3 ceiling=1)"
r8="$(for_issue 8 "$r")"
AT_ADMISSION='mkdir -p "$(dirname "$OTHER_START")" && printf "%s\n" "$OTHER_START_TEXT" >"$OTHER_START"' AT_ADMISSION_DONE="$tmp/at-admission.first" \
    OTHER_START="$(attempts 8)/1.start.json" OTHER_START_TEXT='{"format":1,"issue":"owner/repo#8","attempt":1,"gate":"verify","id":"other","commit":"x","clean":true}' \
    PATH="$tmp/at-admission:$PATH" DEVFLOW_GATE_DIR="$gates" expect 125 run verify --record "$r8" --wait-max 3600
said err "attempt 1 of owner/repo#8 was started by another runner, and this one asks for no other" || fail "a runner whose attempt was taken did not say so: $(<"$tmp/err")"
[ "$(ran_count)" -eq 0 ] || fail "a runner whose attempt was taken ran a gate"
[ -z "$(find "$(attempts 8)" -name '2.*')" ] || fail "a runner whose attempt was taken asked for the next one: $(ls "$(attempts 8)")"
[ -z "$(slot_files)" ] || fail "a runner whose attempt was taken kept a slot"
# The same while it waits for room: it is held by the ceiling, the other runner
# takes the attempt at its second look, and it ends at that look.
r9="$(for_issue 9 "$r")"
STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch holder run verify --record "$r" --poll 0.1
holder=$launched
wait_for "the slate's one gate to start" entered 1
DEVFLOW_GATE_DIR="$gates" launch waiting run verify --record "$r9" --wait-max 3600 --poll 0.1
waiting=$launched
wait_for "the second gate of the slate to be held" said waiting.err "the ceiling of slate one: 1 of 1 full gate(s) running"
printf '{"format":1,"issue":"owner/repo#9","attempt":1,"gate":"verify","id":"other","commit":"x","clean":true}\n' >"$(attempts 9)/1.start.json"
ended "$waiting"
[ "$ended_status" -eq 125 ] || fail "a waiting runner whose attempt was taken ended $ended_status, expected 125: $(cat "$tmp/waiting.err")"
said waiting.err "attempt 1 of owner/repo#9 was started by another runner" || fail "the waiting runner did not say that its attempt was taken: $(cat "$tmp/waiting.err")"
[ "$(find "$(attempts 9)" -name '*.hold.*' | wc -l)" -eq 1 ] || fail "a waiting runner made a hold for a later attempt: $(ls "$(attempts 9)")"
release_gates "$holder"
[ "$(ran_count)" -eq 1 ] || fail "a runner whose attempt was taken ran a gate"
pass "one process asks for one attempt, once: when another runner takes it, it ends and asks for no other"

# The way out of a spent budget is the operator's word for one more attempt.
# It is accepted only when the budget is spent and no attempt is running, the
# start keeps the words, status shows them, and the count goes on.
count_repo
r="$(record run-a budget=1)"
word="maintainer, 2026-12-26: one more full gate after the fix"
DEVFLOW_GATE_DIR="$gates" expect 125 run verify --record "$r" --spent-budget-permission "$word"
said err "--spent-budget-permission gives one more attempt only when the budget is spent" || fail "a permission with budget left was not refused: $(<"$tmp/err")"
[ "$(ran_count)" -eq 0 ] || fail "a refused permission ran a gate"
STUB_MODE=exit:3 counted 3 "$r"
counted 125 "$r"
said err "owner/repo#7: the budget is spent (1 of 1) and the last full gate is red: exit 3" || fail "a spent red budget was not refused: $(<"$tmp/err")"
for blank in "" " " "	" "two
lines"; do
    DEVFLOW_GATE_DIR="$gates" expect 125 run verify --record "$r" --spent-budget-permission "$blank"
done
[ "$(ran_count)" -eq 1 ] || fail "a permission without a printed character, or of two lines, ran a gate"
counted 0 "$r" --spent-budget-permission "$word"
said err "attempt 2 of verify is green" || fail "the permitted attempt did not end green: $(<"$tmp/err")"
jq -e --arg word "$word" '.permission == $word' "$(attempts 7)/2.start.json" >/dev/null || fail "the start does not keep the operator's words: $(cat "$(attempts 7)/2.start.json")"
issue_status "$r" | jq -e --arg word "$word" '.state == "spent-green" and .attempts == 2 and .budget == 1 and .last.permission == $word and (.reason | endswith("permitted by: " + $word))' >/dev/null ||
    fail "status does not show the permitted attempt with its words: $(issue_status "$r")"
jq -e 'has("permission") | not' "$(attempts 7)/1.start.json" >/dev/null || fail "an attempt within the budget holds a permission"
# The count goes on: the next attempt needs the operator's word again.
counted 125 "$r"
said err "the budget is spent (2 of 1)" || fail "after a permitted attempt the budget is open again: $(<"$tmp/err")"
# While an attempt is running the word is refused.
STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch permitted run verify --record "$r" --spent-budget-permission "$word" --poll 0.1
permitted=$launched
wait_for "the second permitted attempt to start" entered 1
DEVFLOW_GATE_DIR="$gates" expect 125 run verify --record "$r" --spent-budget-permission "$word"
said err "attempt 3 is running, and one issue has one full gate at a time" || fail "a permission while an attempt runs was not refused: $(<"$tmp/err")"
release_gates "$permitted"
[ "$(ran_count)" -eq 3 ] || fail "the gates of the permission case ran $(ran_count) times, expected 3"
pass "the operator's word gives one more attempt over a spent budget, and is kept and shown"

# Readers do not disturb each other: a reader asks with a shared lock, so
# another reader's lock on the start of a dead attempt does not make it running.
count_repo
r="$(record run-a budget=1)"
STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch dead run verify --record "$r" --poll 0.1
dead=$launched
wait_for "the gate to start" entered 1
issue_status "$r" | jq -e '.state == "running"' >/dev/null || fail "a live runner's attempt is not running: $(issue_status "$r")"
kill -KILL "$dead"
ended "$dead"
# The other reader ends when it is told to, or when this test's directory is
# gone: a failing case leaves no process behind.
flock -s "$(attempts 7)/1.start.json" sh -c ': >"$1"; while [ -d "$3" ] && [ ! -e "$2" ]; do sleep 0.05; done' sh "$tmp/reader.in" "$tmp/reader.out" "$tmp" >/dev/null 2>&1 &
reader=$!
wait_for "the other reader to hold its lock" test -e "$tmp/reader.in"
issue_status "$r" | jq -e '.state == "blocked" and .last.outcome == "unknown"' >/dev/null || fail "another reader's lock made a dead attempt read as running: $(issue_status "$r")"
: >"$tmp/reader.out"
wait "$reader"
: >"$STUB_DIR/release"
# A lock that cannot be asked tells nothing: status says that it could not
# tell, and a request is refused and makes no hold. Here the helper fails for
# a reader's shared lock.
mkdir "$tmp/failing-reader"
{
    printf '#!/usr/bin/env bash\n'
    printf 'case "$1" in -sn) exit 3 ;; esac\n'
    printf 'exec %q "$@"\n' "$(command -v flock)"
} >"$tmp/failing-reader/flock"
chmod +x "$tmp/failing-reader/flock"
# An attempt with a start and no result: whether it runs is what the lock tells.
r="$(record run-b budget=2 issue=17)"
mkdir -p "$(attempts 17)"
printf '{"format":1,"issue":"owner/repo#17","attempt":1,"gate":"verify","id":"a","commit":"x","clean":true}\n' >"$(attempts 17)/1.start.json"
PATH="$tmp/failing-reader:$PATH" DEVFLOW_GATE_DIR="$gates" expect 125 status --record "$r"
said err "owner/repo#17: whether attempt 1 is running could not be told, because its lock could not be asked" || fail "status did not say that it could not tell: $(<"$tmp/err")"
PATH="$tmp/failing-reader:$PATH" DEVFLOW_GATE_DIR="$gates" expect 125 run verify --record "$r"
said err "whether attempt 1 is running could not be told" || fail "a request was not refused when the lock could not be asked: $(<"$tmp/err")"
[ -z "$(find "$(attempts 17)" -name '2.*')" ] || fail "a request that could not ask the lock left a hold or a start"
issue_status "$r" | jq -e '.state == "available" and .last.outcome == "unknown" and (.last.detail | contains("its runner died"))' >/dev/null || fail "with the helper back, the attempt is not read as left behind: $(issue_status "$r")"
pass "a reader asks with a shared lock, only a live runner's lock says that an attempt is running, and a lock that cannot be asked tells nothing"

# The race of two lanes of one slate, run, not argued: six runners, six
# issues, one slate with a ceiling of 1, on a machine with room for all six.
# The stub gate reports an overlap itself.
slate_race() { # slate_race <record>
    local i
    race_pids=()
    for i in 1 2 3 4 5 6; do
        STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch "race$i" run verify --record "$(for_issue "$i" "$1")" --poll 0.1
        race_pids+=("$launched")
    done
}
five_held() {
    [ "$(grep -lF 'the ceiling of slate one: 1 of 1 full gate(s) running' "$tmp"/race?.err 2>/dev/null | wc -l)" -eq 5 ]
}
count_repo
slate_race "$(record run-a budget=1 ceiling=1)"
wait_for "one gate of the slate to start" entered 1
wait_for "the other five to be held by the ceiling" five_held
entered 1 || fail "more than one full gate of a slate with a ceiling of 1 was running"
race_finish
[ "$(ran_count)" -eq 6 ] || fail "not every gate of the slate ran"
[ ! -e "$STUB_DIR/overlap" ] || fail "two full gates of one slate ran at once under a ceiling of 1"
# The same six with a ceiling of 6 are all inside at once: the machine has the
# room, so the ceiling is what held them, and the harness sees an overlap.
count_repo
slate_race "$(record run-a budget=1 ceiling=6)"
wait_for "all six gates to be inside at once" entered 6
race_finish
[ -s "$STUB_DIR/overlap" ] || fail "the harness did not report the overlap of six gates under a ceiling of 6"
pass "six lanes of one slate under a ceiling of 1 run one at a time, and all at once under a ceiling of 6"

# One attempt is taken by one runner: four runners ask for the only attempt of
# one issue at the same moment. One runs, the others are refused.
count_repo
r="$(record run-a budget=1)"
race_pids=()
for i in 1 2 3 4; do
    STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch "same$i" run verify --record "$r" --poll 0.1
    race_pids+=("$launched")
done
wait_for "one runner to start the attempt" entered 1
three_refused() {
    [ "$(grep -lE 'attempt 1 of owner/repo#7 was started by another runner|owner/repo#7: attempt 1 is running, and one issue has one full gate at a time' "$tmp"/same?.err 2>/dev/null | wc -l)" -eq 3 ]
}
wait_for "the other three to be refused" three_refused
# While its one gate runs, the issue is running: neither blocked nor passing.
issue_status "$r" | jq -e '.state == "running" and .spent == true and .last.outcome == "running"' >/dev/null ||
    fail "a running gate under a spent budget is not reported as running: $(issue_status "$r")"
: >"$STUB_DIR/release"
refused=0
for pid in "${race_pids[@]}"; do
    ended "$pid"
    [ "$ended_status" -eq 0 ] || refused=$((refused + 1))
done
[ "$refused" -eq 3 ] || fail "$refused of four runners were refused, expected three"
[ "$(ran_count)" -eq 1 ] || fail "the one attempt of an issue ran $(ran_count) times"
[ "$(find "$(attempts 7)" -name '*.start.json' | wc -l)" -eq 1 ] || fail "one attempt left more than one start file"
[ -z "$(slot_files)" ] || fail "a refused runner kept a slot"
pass "four runners asking for the one attempt of an issue start it once"

# 8. A damaged file is refused and never repaired. The count comes from the
# names: no content frees a spent attempt, and no request rewrites a file.
count_repo
r="$(record run-a budget=1)"
counted 0 "$r"
start="$(attempts 7)/1.start.json"
for content in 'not json' '' '{"format":1,"issue":"owner/repo#7","attempt":"1"}' '{"format":1,"issue":"owner/repo#8","attempt":1,"id":"x","commit":"x","clean":true}' '{"format":"1","issue":"owner/repo#7","attempt":1}' '[]' 'null'; do
    rm -f "$start"
    printf '%s' "$content" >"$start"
    cp "$start" "$tmp/start.damaged"
    issue_status "$r" | jq -e '.attempts == 1 and .state == "blocked" and .last.outcome == "unknown"' >/dev/null || fail "a start file holding '$content' freed its attempt: $(issue_status "$r")"
    counted 125 "$r"
    cmp -s "$start" "$tmp/start.damaged" || fail "a request rewrote a damaged start file"
done
[ "$(ran_count)" -eq 1 ] || fail "a damaged start file gave the attempt back"
# A hold that cannot be read has expired.
mkdir -p "$(attempts 8)"
printf 'not json' >"$(attempts 8)/1.hold.1.json"
counted 124 "$(for_issue 8 "$r")"
issue_status "$(for_issue 8 "$r")" | jq -e '.state == "blocked" and .hold.expired == true and .hold.deadline_at == null' >/dev/null || fail "a hold that cannot be read is not expired: $(issue_status "$(for_issue 8 "$r")")"
[ "$(cat "$(attempts 8)/1.hold.1.json")" = "not json" ] || fail "a request rewrote a damaged hold"
# A name that is not the ledger's refuses everything, and is left alone.
mkdir -p "$(attempts 9)"
printf 'a note\n' >"$(attempts 9)/notes.txt"
counted 125 "$(for_issue 9 "$r")"
said err "$(attempts 9)/notes.txt is no file of the attempts of owner/repo#9" || fail "a foreign file was not named: $(<"$tmp/err")"
DEVFLOW_GATE_DIR="$gates" expect 125 status --record "$(for_issue 9 "$r")"
DEVFLOW_GATE_DIR="$gates" expect 125 reopen --record "$(for_issue 9 "$r")"
[ "$(cat "$(attempts 9)/notes.txt")" = "a note" ] || fail "a foreign file was changed"
# So does a file of an attempt that never started.
mkdir -p "$(attempts 10)"
printf '{"format":1,"issue":"owner/repo#10","attempt":5,"exit":0,"signal":null}\n' >"$(attempts 10)/5.result.json"
counted 125 "$(for_issue 10 "$r")"
said err "holds a file of attempt 5, which never started" || fail "a result without a start was not refused: $(<"$tmp/err")"
# A name of the moment that a crash left behind blocks nothing.
mkdir -p "$(attempts 11)"
: >"$(attempts 11)/.00000000-0000-4000-8000-000000000000.tmp"
counted 0 "$(for_issue 11 "$r")"
[ "$(ran_count)" -eq 2 ] || fail "only the two gates with whole files should have run, $(ran_count) did"
pass "8: a damaged or foreign file is refused, counts by its name and is never rewritten"

# 9. Identifiers are data. A slate may be named like a property every object
# has: its held gates are counted, and a slate without a held gate has none.
count_repo
r="$(record run-a slate=constructor ceiling=1)"
STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch holder run verify --record "$r" --poll 0.1
holder=$launched
wait_for "the gate of the slate named constructor to start" entered 1
DEVFLOW_GATE_DIR="$gates" launch second run verify --record "$(for_issue 8 "$r")" --poll 0.1
second=$launched
wait_for "the second gate of that slate to be held" said second.err "the ceiling of slate constructor: 1 of 1 full gate(s) running"
for name in toString __proto__ hasOwnProperty; do
    counted 0 "$(for_issue 9 "$(record "run-$name" "slate=$name" ceiling=1)")"
done
[ "$(ran_count)" -eq 4 ] || fail "a slate named like an inherited property was not counted as data"
release_gates "$holder" "$second"
pass "9: a slate named constructor, toString or __proto__ is counted like any other"

# A counted gate does not start inside another gate: a nested gate takes no
# slot, so its slate could not count it. An uncounted gate nests as before.
count_repo
r="$(record run-a budget=5 ceiling=1)"
STUB_MODE=nested-counted NESTED_ARGS="--record $r" DEVFLOW_GATE_DIR="$gates" expect 125 run verify
said err "a counted gate (--record) cannot start inside another gate" || fail "a nested counted gate was not refused: $(<"$tmp/err")"
[ ! -e "$(attempts 7)" ] || fail "a refused nested gate was counted"
r8="$(for_issue 8 "$r")"
STUB_MODE=nested-counted NESTED_ARGS="--record $r8" counted 125 "$r8"
[ ! -e "$(attempts 8)/2.start.json" ] || fail "a counted gate started inside the gate of its own slate"
jq -e '.attempt == 1 and .exit == 125' "$(attempts 8)/1.result.json" >/dev/null || fail "the outer gate's own end was not written down"
[ "$(ran_count)" -eq 2 ] || fail "a nested counted gate ran"
STUB_MODE=nested-counted NESTED_ARGS="" counted 0 "$(for_issue 9 "$r")"
[ "$(ran_count)" -eq 4 ] || fail "an uncounted gate did not start inside a counted one"
pass "a counted gate does not start inside another gate"

# Where no slots can be taken a ceiling cannot be kept: a gate whose record has
# one is refused. A gate without a ceiling still runs and is still counted.
count_repo
r="$(record run-a budget=1 ceiling=1)"
PATH="$tmp/no-flock" expect 125 run verify --record "$r"
said err "the ceiling of slate one cannot be counted here" || fail "a ceiling without slots was not refused: $(<"$tmp/err")"
[ "$(ran_count)" -eq 0 ] || fail "a gate ran whose ceiling could not be kept"
[ ! -e "$(attempts 7)/1.start.json" ] || fail "a refused count left a start file"
r="$(record run-b slate=two budget=1)"
PATH="$tmp/no-flock" expect 0 run verify --record "$r"
said err "attempt 1 of verify is green" || fail "a counted gate without slots did not end green: $(<"$tmp/err")"
PATH="$tmp/no-flock" expect 125 run verify --record "$r"
[ "$(ran_count)" -eq 1 ] || fail "the budget was not kept where no slots are taken"
work="$tmp/work-v2"
# The same is asked at each look, with the ceiling that is read there. The
# machine has too little memory, so the gate waits; a lane with a ceiling joins
# the plan; at its next look the gate ends, because that ceiling cannot be kept.
count_repo
machine 100 0.00 262144 64
r="$(record run-a budget=1 slate=late)"
PATH="$tmp/no-flock" launch unkept run verify --record "$r" --wait-max 3600 --poll 0.1
unkept=$launched
wait_for "the gate to wait for memory where no slots are taken" said unkept.err "MB are available"
record run-low ceiling=1 issue=12 slate=late >/dev/null
ended "$unkept"
[ "$ended_status" -eq 125 ] || fail "a gate that waited where no slots are taken went on under a ceiling that joined its plan (ended $ended_status): $(cat "$tmp/unkept.err")"
said unkept.err "the ceiling of slate late cannot be counted here" || fail "the waiting gate did not say that the ceiling cannot be kept: $(cat "$tmp/unkept.err")"
[ ! -e "$(attempts 7)/1.start.json" ] || fail "a gate started under a ceiling that could not be kept"
work="$tmp/work-v2"
pass "without slots a ceiling is refused, at the call and at each look, and a gate without one is still counted"

# Two repositories can each have a slate of one name, as two solo runs do. A
# slot carries the root of its slate beside the name: a gate of the one does
# not count under the ceiling of the other, in the one gate directory.
count_repo
r="$(record run-a budget=1 ceiling=1 slate=solo-run)"
STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch holder run verify --record "$r" --poll 0.1
holder=$launched
wait_for "the gate of the first repository to start" entered 1
jq -e --arg root "$work/.git/dev-flow-v2" '.slate == "solo-run" and .slate_root == $root' "$(slot_files)" >/dev/null || fail "a counted slot does not carry the root of its slate: $(cat "$(slot_files)")"
first_repo=$work
work="$tmp/count.$count_number.second"
mkdir "$work"
cp "$fixtures/policy.toml" "$work/.devflow.toml"
git -C "$work" init -q -b main
git -C "$work" add .devflow.toml
git -C "$work" -c user.name=test -c user.email=test@example.invalid commit -q -m policy
STUB_MODE=hold DEVFLOW_GATE_DIR="$gates" launch second-repo run verify --record "$(record run-a budget=1 ceiling=1 slate=solo-run)" --poll 0.1
second_repo=$launched
wait_for "the gate of the other repository's slate of that name to start beside it" entered 2
release_gates "$holder" "$second_repo"
work="$tmp/work-v2"
pass "a slate of one name in two repositories is two slates under the ceiling"

# A process that may not write the attempts, as an agent in a sandbox may not
# write the git directory, is refused in words: which directory, and that
# nothing was spent. The next request, with the directory writable, gets attempt 1.
if [ "$(id -u)" -ne 0 ]; then
    count_repo
    r="$(record run-a budget=1)"
    mkdir -p "$work/.git/dev-flow-v2/gate-attempts"
    chmod a-w "$work/.git/dev-flow-v2/gate-attempts"
    counted 125 "$r"
    chmod u+w "$work/.git/dev-flow-v2/gate-attempts"
    said err "owner/repo#7: its attempts cannot be written, because this process may not write in $(attempts 7) (EACCES); nothing was spent" ||
        fail "a process that may not write the attempts was not refused in words: $(<"$tmp/err")"
    if said err "the runner could not run"; then fail "a process that may not write the attempts got a stack trace: $(<"$tmp/err")"; fi
    [ "$(ran_count)" -eq 0 ] || fail "a gate ran whose attempt could not be written"
    counted 0 "$r"
    said err "attempt 1 of verify is green" || fail "after a refusal for the directory the next request did not get attempt 1: $(<"$tmp/err")"
    # A result that cannot be written belongs to an attempt that is spent: the
    # runner says that it is unknown, and not that nothing was spent. Here the
    # gate itself takes the directory away while it runs.
    r9="$(for_issue 9 "$r")"
    mkdir -p "$(attempts 9)"
    LOCKED_DIR="$(attempts 9)" PATH="$tmp/stops:$PATH" STUB_MODE=lock-dir DEVFLOW_GATE_DIR="$gates" expect 125 run verify --record "$r9"
    chmod u+w "$(attempts 9)"
    said err "attempt 1 of verify is unknown: its result could not be written down" || fail "a result that could not be written did not leave the attempt unknown: $(<"$tmp/err")"
    if said err "nothing was spent"; then fail "the runner said that nothing was spent of an attempt whose gate ran: $(<"$tmp/err")"; fi
    [ -e "$(attempts 9)/1.start.json" ] && [ ! -e "$(attempts 9)/1.result.json" ] || fail "the attempt whose result could not be written is not a start without a result"
    work="$tmp/work-v2"
    pass "attempts that cannot be written are refused in words; nothing is spent where a hold or a start could not be made"
fi

# ── Nobody starts a heavy gate directly (harmon-devkit#2541) ────────────────
# The skills, the briefs and the agent files start a heavy gate through the
# runner. This scan does not look for the forms a direct start can take
# (a prefix, a wrapper, `bash -c`, a full path, an argument list over two
# lines): it lists every line that could be one, and every listed line needs
# a reason below. A new such line anywhere, or one more in a listed file,
# fails until it is listed with its reason.
#   - In a script, outside comment lines and with continued lines joined: a
#     line with the word `task` and either a heavy target, a variable anywhere
#     after it (`task "$x"`, `task --dir here "$x"`, `task ${x}`), a target
#     that is put together (`"task " + x`), or `task` as a quoted word that
#     ends an argument or a statement (`spawn("task", ...`, `'task',` on its
#     own line).
#   - In a text: the same for every line of a code block, fenced or indented,
#     and for every code span that holds more than `task <target>`. A bare
#     `task verify` in a sentence names the gate and is allowed.
# A heavy target here is this repository's full gate and its CI mirror.
grep -qE '^round_code[[:space:]]*=[[:space:]]*"verify"' "$repo_root/.devflow.toml" ||
    fail "the policy's full gate is no longer verify: name the new one in this scan"
task_word='(^|[^A-Za-z0-9_])task([^A-Za-z0-9_]|$)'
heavy_target='(^|[^A-Za-z0-9_:.-])(verify|ci)([^A-Za-z0-9_:.-]|$)'
open_target='task[[:space:]]+["'"'"']?[[:space:]]*[$`+{]|["'"'"']task["'"'"'][[:space:]]*(,|;|$)'
variable_after='(^|[^A-Za-z0-9_])task([^A-Za-z0-9_].*)?[$]'
# possible_starts <root holding skills/ and agents/>: one line for each file
# with such lines (kind path|lines).
possible_starts() {
    local root=$1 file found
    while IFS= read -r -d '' file; do
        case "$(basename "$file")" in test-*) continue ;; esac
        found="$(sed -e ':join' -e '/\\$/{N;s/\\\n[[:space:]]*/ /;b join' -e '}' "$file" | grep -vE '^[[:space:]]*(#|//|\*)' |
            grep -E "$task_word" | grep -cE "$heavy_target|$open_target|$variable_after" || true)"
        [ "$found" -eq 0 ] || printf 'script %s|%s\n' "${file#"$root"/}" "$found"
    done < <(find "$root/skills" "$root/agents" -type f \( -name '*.sh' -o -name '*.mjs' -o -name '*.js' -o -name '*.py' \) -print0 | sort -z)
    while IFS= read -r -d '' file; do
        found="$({
            awk '/^[[:space:]]*(```|~~~)/ { inside = !inside; next } inside || /^(    |\t)/ { print }' "$file"
            awk '/^[[:space:]]*(```|~~~)/ { inside = !inside; next } !inside && !/^(    |\t)/ { print }' "$file" |
                grep -oE '`[^`]+`' | sed 's/^`//; s/`$//' | grep -vxE 'task [A-Za-z0-9:_-]+' || true
        } | grep -E "$task_word" | grep -cE "$heavy_target|$open_target" || true)"
        [ "$found" -eq 0 ] || printf 'text %s|%s\n' "${file#"$root"/}" "$found"
    done < <(find "$root/skills" "$root/agents" -type f -name '*.md' -print0 | sort -z)
}
# Every line the scan lists today, by file, and below why each is right.
cat >"$tmp/starts.expected" <<'STARTS'
script skills/compound-engineering/ce-code-review/scripts/cross-model-adversarial-review.sh|1
script skills/repo/standardize-repo/assets/fleet-report.py|2
script skills/repo/standardize-repo/assets/fleet-run.py|1
script skills/repo/standardize-repo/assets/reconcile-apply.sh|2
script skills/repo/standardize-repo/assets/skills-sync-preflight.sh|1
script skills/repo/standardize-repo/assets/verify-applied.sh|11
script skills/universal/dev-flow-support/assets/advance-to-integration.mjs|3
script skills/universal/dev-flow-support/assets/devflow-policy.mjs|1
script skills/universal/dev-flow-support/assets/gate-runner.mjs|2
script skills/universal/groom/assets/groom-apply.sh|2
script skills/universal/groom/assets/validate-plan-row.sh|2
script skills/universal/orchestrate/assets/lane-brief-values.mjs|3
script skills/universal/orchestrate/assets/provision-lane.mjs|2
script skills/universal/review/assets/push-fix-round.sh|3
script skills/universal/review/assets/round-push.sh|2
script skills/universal/triage/assets/triage-report.sh|1
text skills/repo/standardize-repo/references/mode-adopt-existing.md|2
text skills/repo/standardize-repo/references/mode-audit.md|2
text skills/repo/standardize-repo/references/mode-update-handoff.md|1
text skills/repo/standardize-repo/references/post-generation-checklist.md|2
STARTS
# Why each is right:
#   cross-model-adversarial-review.sh  a permission named "task" in another
#                             tool's configuration; no command
#   fleet-report.py           Python: a variable named task and a pattern with "$"
#   fleet-run.py              composes a `task triage` line for a person to run
#   reconcile-apply.sh        runs a repository's own write and audit targets, never a gate
#   skills-sync-preflight.sh  the skills:status target
#   verify-applied.sh         one start of `task verify`, for a repository where
#                             the runner is not beside the skill, after the start
#                             through the runner; the other lines are messages
#                             that name a gate, the listing of the targets that
#                             the workflows call, and the checks of what
#                             `task check` reaches
#   advance-to-integration.mjs  the pre_pr gate, medium by its role, its message,
#                             and the closing-keywords guard; that start is left
#                             for a follow-up (the file came with harmon-devkit#793,
#                             which is merged)
#   devflow-policy.mjs, provision-lane.mjs  list the targets; provision-lane.mjs
#                             also runs worktree:new
#   gate-runner.mjs           the runner itself, and its message when task cannot start
#   groom-apply.sh, validate-plan-row.sh  a pattern of title prefixes that holds
#                             both words; no command
#   lane-brief-values.mjs     the names of the three gates in the brief's text
#   push-fix-round.sh         lists the targets of the merge base's Taskfile, and
#                             two lines that hold the option --task-targets
#   round-push.sh             a target that is not the full gate: the light gate
#                             of a docs push, the lighter gate after a spent
#                             budget, and the tests that a fix names; the full
#                             gate goes through the runner. And the option
#                             --task-targets
#   triage-report.sh          the words `task triage` in the text of a report
#   standardize-repo's references  no line of them starts a gate with task any
#                             more. What is listed starts nothing: the listing
#                             of the targets that the workflows call
#                             (mode-adopt-existing.md, mode-audit.md), a
#                             sentence in a list that names the gate
#                             (mode-adopt-existing.md, post-generation-checklist.md),
#                             a line that says "verify" as a verb
#                             (post-generation-checklist.md), and a table row
#                             that holds both words (mode-update-handoff.md)
possible_starts "$repo_root/ai" >"$tmp/starts.found"
diff "$tmp/starts.expected" "$tmp/starts.found" >"$tmp/starts.diff" ||
    fail "a skill, brief or agent file has a line that could start a heavy gate with task, and the list has no reason for it (< expected, > found): $(cat "$tmp/starts.diff")"
# The scan lists a direct start in the forms nobody wrote a pattern for: behind
# an assignment and behind wrappers, inside `bash -c`, by a full path, over a
# continued line, as a command string, as an argument list over two lines,
# with a target in a variable, also behind an option, and in a text behind a
# prompt, in an indented block and in a code span with more in it than the
# gate's name.
mkdir -p "$tmp/planted"
cp -R "$repo_root/ai/skills" "$repo_root/ai/agents" "$tmp/planted/"
mkdir -p "$tmp/planted/skills/universal/planted/assets"
cat >"$tmp/planted/skills/universal/planted/assets/run.sh" <<'PLANTED'
#!/usr/bin/env bash
CI=1 task verify
setsid nohup timeout 3600 command task ci
bash -c "cd here && task verify"
/usr/local/bin/task verify
task \
    verify
task --dir "$here" "$target"
# task verify in a comment is no start
task check
PLANTED
cat >"$tmp/planted/skills/universal/planted/assets/run.mjs" <<'PLANTED'
execSync('task verify')
const gate = spawn(
  'task',
  ['verify'], { stdio: 'inherit' })
PLANTED
printf 'timeout 60 task "$required_target"\n' >>"$tmp/planted/skills/universal/review/assets/round-push.sh"
printf '\n```sh\n$ task verify\nbash -c '"'"'task ci'"'"'\n```\n' >>"$tmp/planted/skills/universal/implement/SKILL.md"
printf '\nA step:\n\n    task verify\n' >>"$tmp/planted/skills/universal/orchestrate/assets/cloud-lane-brief.md"
printf '\nThen run `task verify && git push` at once.\n' >>"$tmp/planted/skills/universal/orchestrate/assets/lane-brief.md"
printf '\nThe gate is `task verify`, and `task verify:skills` checks the links.\n' >>"$tmp/planted/agents/implementer.md"
possible_starts "$tmp/planted" >"$tmp/starts.planted"
diff "$tmp/starts.expected" "$tmp/starts.planted" >"$tmp/starts.diff" && fail "the scan missed every planted direct start"
for planted in '> script skills/universal/planted/assets/run.mjs|2' '> script skills/universal/planted/assets/run.sh|6' \
    '> script skills/universal/review/assets/round-push.sh|3' '> text skills/universal/implement/SKILL.md|2' \
    '> text skills/universal/orchestrate/assets/cloud-lane-brief.md|1' '> text skills/universal/orchestrate/assets/lane-brief.md|1'; do
    grep -qxF "$planted" "$tmp/starts.diff" || fail "the scan did not report '$planted': $(cat "$tmp/starts.diff")"
done
[ "$(grep -c '^>' "$tmp/starts.diff")" -eq 6 ] ||
    fail "the scan took a comment, a light gate or a sentence that names the gate for a start: $(cat "$tmp/starts.diff")"
pass "every line that could start a heavy gate with task has its reason, and the scan lists such a line in any form"

# How a gate starts is stated once, in the support skill, and the other texts
# point there. The texts name the one command of a counted gate, send the
# reader to the runner's last line and to status, and keep none of the options
# that a counted gate once took.
support_skill="$repo_root/ai/skills/universal/dev-flow-support/SKILL.md"
starting="$(awk '/^## Starting a gate$/ { inside = 1; next } /^## / { inside = 0 } inside { print }' "$support_skill")"
[ -n "$starting" ] || fail "the support skill has no section on starting a gate"
if grep -qE '<gate prefix>.*advance-to-integration\.sh' <<<"$starting"; then
    fail "the lease prefix cannot make an older advance command cancel its gate"
fi
grep -qF 'timeout-safe lease support' <<<"$starting" || fail "missing leased pre-PR dispatch requirement"
for stated in 'node <support-dir>/gate-runner.mjs run <gate>' 'node <runner> run <gate> --record <record directory>' \
    'gate-runner.mjs status --record <record directory>' 'gate-runner.mjs reopen --record <record directory>' \
    "The runner's last line says how a counted run ended" 'but its attempt does not read as green' \
    "--spent-budget-permission '<the operator's instruction>'" 'No record is edited and no command raises a budget'; do
    grep -qF -- "$stated" <<<"$starting" || fail "the section on starting a gate does not give: $stated"
done
for text in skills/universal/implement/SKILL.md skills/universal/integrate/SKILL.md skills/universal/orchestrate/SKILL.md \
    skills/universal/implement/assets/implementer-brief.md skills/universal/orchestrate/assets/lane-brief.md \
    skills/universal/orchestrate/assets/cloud-lane-brief.md skills/universal/orchestrate/references/cloud-lanes.md agents/implementer.md; do
    grep -qF 'Starting a gate' "$repo_root/ai/$text" || fail "$text does not point to the section on starting a gate"
    # A gate that is started with nohup still gets a hangup from the runner,
    # and that can cost an issue its only attempt.
    if grep -qE '(^|[^A-Za-z])nohup ' "$repo_root/ai/$text"; then fail "$text starts a gate with nohup"; fi
done
# So is the gate of a fix round (harmon-devkit#1067): the others point to it.
grep -qF '**The gate of a fix round** is stated here and nowhere else.' <<<"$starting" || fail "the section on starting a gate does not state the gate of a fix round"
for text in skills/universal/implement/SKILL.md skills/universal/integrate/SKILL.md skills/universal/orchestrate/SKILL.md \
    skills/universal/review/SKILL.md skills/universal/implement/assets/implementer-brief.md \
    skills/universal/orchestrate/assets/lane-brief.md agents/implementer.md; do
    grep -qiF 'the gate of a fix round' <(tr '\n' ' ' <"$repo_root/ai/$text" | tr -s ' ') || fail "$text does not point to the gate of a fix round"
done
for text in "$support_skill" "$repo_root/ai/skills/universal/orchestrate/SKILL.md" "$repo_root/ai/skills/universal/review/SKILL.md" \
    "$repo_root/ai/skills/universal/orchestrate/assets/lane-brief.md"; do
    if grep -qE -- '--budget|--slate-file|--ceiling|--gate-slate|DEVFLOW_GATE_POLICY|(gate-runner\.mjs|push-fix-round\.sh)[^|]*--issue|--issue <n> --record' "$text"; then
        fail "${text#"$repo_root"/} still names an option that a counted gate no longer takes"
    fi
done
# Nothing in the tree changes from the start of the command until the runner
# has ended: the skill and the brief say so in these words, not "while it waits".
for text in "$support_skill" "$repo_root/ai/skills/universal/orchestrate/assets/lane-brief.md"; do
    grep -qF 'until the runner has ended' <(tr '\n' ' ' <"$text") || fail "${text#"$repo_root"/} does not say that the tree stays as it is until the runner has ended"
done
# The usage example of the marker script compares HEAD with the gated commit
# after the gate, before the marker, as the recipes of the integrate skill do.
grep -qF '[ "$(git rev-parse HEAD)" = "$sha" ]' "$repo_root/ai/skills/universal/integrate/assets/require-marker.sh" ||
    fail "the usage example of require-marker.sh writes the marker without comparing HEAD with the gated commit"
# A lane in a sandbox: the brief and the section say which route there is.
for text in "$support_skill" "$repo_root/ai/skills/universal/orchestrate/assets/lane-brief.md"; do
    grep -qF 'outside the sandbox' <(tr '\n' ' ' <"$text") || fail "${text#"$repo_root"/} does not say what a lane in a sandbox does"
done
# What a lane does when only one of the two values is set: the same command.
grep -qF 'a value that is not set bounds nothing' <(tr '\n' ' ' <<<"$starting") || fail "the section on starting a gate does not say what a value that is not set means"
grep -qF 'not set bounds nothing' <(tr '\n' ' ' <"$repo_root/ai/skills/universal/orchestrate/assets/lane-brief.md") || fail "the lane brief does not say what a value that is not set means"
# Inside a run nobody is sent to the plain command, and the recipes of the
# integrate skill name the runner that the section defines, not the skills' own copy.
if grep -qF 'or else the plain one' "$repo_root/ai/agents/implementer.md"; then fail "the agent file sends work inside a run to the plain command"; fi
grep -qF 'is a gap to report' "$repo_root/ai/agents/implementer.md" || fail "the agent file does not say what a brief without the command is"
if grep -qF '<support-dir>/gate-runner.mjs run verify' "$repo_root/ai/skills/universal/integrate/SKILL.md"; then fail "the integrate skill's recipes name the skills' own copy of the runner"; fi
grep -qF '`<runner>` is the gate runner' <<<"$starting" || fail "the section on starting a gate does not say which runner <runner> is"
# The brief points to the table of endings and keeps none of its own.
if grep -qE '\b12[45]\b' "$repo_root/ai/skills/universal/orchestrate/assets/lane-brief.md"; then fail "the lane brief explains the runner's endings itself"; fi
pass "how a gate starts is stated once, with the one command of a counted gate, and the other texts point to it"

echo "test-gate-runner: all cases passed"
