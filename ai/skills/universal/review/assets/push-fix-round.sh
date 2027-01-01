#!/usr/bin/env bash
# Run-owner transaction: trusted broker + monitor-owned reservation lifecycle.
set -euo pipefail
export GIT_NO_REPLACE_OBJECTS=1
usage() {
    cat >&2 <<'HELP'
Usage: push-fix-round.sh --run-id ID --active-state FILE --generation N
  --event ID --remote NAME --branch NAME --host HOST --repo OWNER/REPO
  --against REF --scratch-dir DIR [--stale-event ID] [--rigor LEVEL]
  [--strategy NAME] [--fix-test NAME]... [--spent-budget-permission TEXT]
  [-c NAME=VALUE]...

Run from the clean, committed feature worktree. --against is the owner's
trusted target branch ref. Scratch must resolve outside that worktree.
When the merge base has .skills-sync.yaml, yq reads its top-level dest
for the broker, reader and gate runner. Without a manifest the source
and historical install locations are supported.
The broker starts the full gate through the merge base's gate runner and
counts it for the issue of the run, under the limits of the run's record,
which this command passes by itself. --fix-test names a Taskfile target that
shows the fix works. The broker runs it after the gate: do not run it by hand
right before the push. Code after a spent budget owes one.
--spent-budget-permission is the operator's instruction, only for a merge base
whose broker still asks for it; a newer one refuses it.
A broker from before the gate runner cannot count: this command
says so, and refuses a run that has a limit on full gates until its branch
is up to date with the default branch.
A stale event is cancelled only after observing its head absent remotely;
use a NEW event ID for the replacement. Repeating an adopted current event
only reconciles it. Failed pushes are observed and reconciled too; absent
attempts are cancelled, indeterminate attempts require owner investigation.
HELP
    exit 2
}
fail() {
    printf 'push-fix-round: %s\n' "$*" >&2
    exit 2
}
owner_args=("$@")
run_id= active_state= generation= event= remote= branch= host= repo= against= scratch_dir= stale_event=
policy_args=() transport=() gate_args=() permission=() fix_tests=()
while [ "$#" -gt 0 ]; do
    [ "$#" -ge 2 ] || usage
    case "$1" in
    --run-id) run_id=$2 ;;
    --active-state) active_state=$2 ;;
    --generation) generation=$2 ;;
    --event) event=$2 ;;
    --remote) remote=$2 ;;
    --branch) branch=$2 ;;
    --host) host=$2 ;;
    --repo) repo=$2 ;;
    --against) against=$2 ;;
    --scratch-dir) scratch_dir=$2 ;;
    --stale-event) stale_event=$2 ;;
    --rigor | --strategy) policy_args+=("$1" "$2") ;;
    --spent-budget-permission) permission=("$1" "$2") ;;
    --fix-test) fix_tests+=("$1" "$2") ;;
    -c) transport+=("$1" "$2") ;;
    *) usage ;;
    esac
    shift 2
done
for value in "$run_id" "$active_state" "$generation" "$event" "$remote" "$branch" "$host" "$repo" "$against" "$scratch_dir"; do
    [ -n "$value" ] || usage
done
checkout_identity() {
    git rev-parse --show-toplevel --absolute-git-dir --path-format=absolute --git-common-dir
}
inherited_checkout=""
if [ -n "${GIT_DIR:-}${GIT_WORK_TREE:-}${GIT_COMMON_DIR:-}" ]; then
    inherited_checkout="$(checkout_identity)" || fail 'cannot resolve inherited Git selectors'
fi
unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX
if [ -n "$inherited_checkout" ]; then
    actual_checkout="$(checkout_identity)" || fail 'cannot resolve the caller checkout'
    [ "$inherited_checkout" = "$actual_checkout" ] || fail 'inherited Git selectors conflict with the caller checkout'
fi
root="$(git rev-parse --show-toplevel)"
asset_dir="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
monitor="$asset_dir/../../orchestrate/assets/dev-flow-monitor.sh"
# The run owner invokes this installed script directly. Resolve only its
# trusted sibling, never a helper found via the feature tree or its manifest.
# The launcher sources this same transaction once under the checkout lock.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    run_state="$("$monitor" state-path --run-id "$run_id" --repo-root "$root")"
    run_lease="${run_state%/*}/lane-lease.json"
    common="$(git rev-parse --path-format=absolute --git-common-dir)"
    admin="$(git rev-parse --absolute-git-dir)"
    key=main
    if [ ! "$admin" -ef "$common" ]; then key="linked-${admin##*/}"; fi
    marker="$common/dev-flow-lease-$key.json"
    lease_id=
    # The run names the required grant even if its checkout is missing
    # or the branch now lives in another worktree. A standalone lease is
    # local to the checkout that created it, never to a reused admin name.
    if [ -e "$run_lease" ] || [ -L "$run_lease" ]; then
        [ -f "$run_lease" ] && [ ! -L "$run_lease" ] || fail 'invalid run lease'
        lease_id="$(jq -er --arg run "$run_id" --arg generation "$generation" '
            select(.run_id == $run and (.generation | tostring) == $generation)
            | .id | strings | select(length > 0)' "$run_lease")" || fail 'invalid lane lease for this run generation'
    elif [ -e "$marker" ] || [ -L "$marker" ]; then
        [ -f "$marker" ] && [ ! -L "$marker" ] || fail 'invalid standalone lane lease'
        # As in advance-to-integration, only a detached single-link anchor
        # proves the marker belongs to a prior checkout of this name.
        binding=current
        if [ "$key" != main ]; then
            binding="$(node -e '
                const stat = file => require("node:fs").lstatSync(file, { bigint: true })
                const anchor = stat(process.argv[1]), current = stat(process.argv[2])
                if (!anchor.isFile() || !current.isFile() || anchor.dev !== current.dev) process.exit(1)
                if (anchor.ino === current.ino) console.log("current")
                else if (anchor.nlink === 1n) console.log("replaced")
                else process.exit(1)
            ' "$marker.anchor" "$admin/commondir")" || fail 'cannot verify linked lane lease'
        fi
        if [ "$binding" != replaced ]; then
            lease_id="$(jq -er '.id | strings | select(length > 0)' "$marker")" || fail 'invalid lane lease'
        fi
    fi
    if [ -n "$lease_id" ]; then
        launcher="$asset_dir/../../orchestrate/assets/provision-lane.mjs"
        launcher="$(node -p 'require("node:fs").realpathSync(process.argv[1])' "$launcher")" || fail 'missing installed lane launcher'
        case "$launcher" in "$root"/*) fail 'cannot load the lane launcher from the feature worktree' ;; esac
        [ -f "$launcher" ] && grep -Fxq '// dev-flow lane lease protocol v3' "$launcher" ||
            fail 'the installed orchestrate skill cannot verify lane leases'
        exec node "$launcher" run "$lease_id" -- bash -c 'source "$1" "${@:2}"' _ "$asset_dir/push-fix-round.sh" "${owner_args[@]}"
    fi
fi
cd "$root"
[ "$(git symbolic-ref --quiet --short HEAD)" = "$branch" ] || fail 'branch mismatch'
changes="$(git status --porcelain --untracked-files=all)" || fail 'cannot check lane worktree status'
[ -z "$changes" ] || fail 'commit changes before pushing'
head="$(git rev-parse HEAD)"
ref="$(git rev-parse --symbolic-full-name --verify "$against")"
case "$ref" in refs/*) ;; *) fail '--against must name a target ref' ;; esac
[ ! -e "$(git rev-parse --git-path info/grafts)" ] || fail 'grafted history cannot establish a trusted closure'
base="$(git merge-base "$ref" "$head")"
mkdir -p "$scratch_dir"
scratch_dir="$(cd "$scratch_dir" && pwd -P)"
case "$scratch_dir/" in "$root/"*) fail 'scratch must be outside the feature worktree' ;; esac
work="$(mktemp -d "$scratch_dir/push-fix-round.XXXXXX")"
lock=
cleanup() {
    rm -rf "$work"
    if [ -n "$lock" ]; then rmdir "$lock"; fi
}
trap cleanup EXIT
# Extract immutable content before invoking any policy reader or broker.
# Full extraction preserves relative imports and consumer/source layouts.
git archive --format=tar "$base" >"$work/base.tar"
mkdir "$work/closure"
tar -xf "$work/base.tar" -C "$work/closure"
closure="$work/closure"
# Read the manifest from the same commit as the archive. Neither a branch
# edit nor an export-ignore attribute can hide a configured destination.
# Match the manifest-free order in dev-flow-support's CLOSURE_READER_PATHS.
skills_roots=(ai/skills/universal .claude/skills .agents/skills)
manifest_entry="$(git ls-tree "$base" -- .skills-sync.yaml)" ||
    fail 'cannot inspect the merge base skills manifest'
if [ -n "$manifest_entry" ]; then
    case "$manifest_entry" in
    100644\ blob\ * | 100755\ blob\ *) ;;
    *) fail 'merge base .skills-sync.yaml must be a regular file' ;;
    esac
    # Validate before shell command substitution can strip a trailing
    # newline. Normalize dot and empty components like sync-skills.sh.
    git cat-file blob "$base:.skills-sync.yaml" |
        yq -o=json 'to_entries | .[] | select(.key == "dest") | .value' - >"$work/dest.json" ||
        fail 'could not parse the merge base .skills-sync.yaml with Mike Farah yq v4'
    dest="$(jq -ers '
        select(length == 1) | .[0] | strings
        | select((startswith("/") or test("[[:cntrl:]]")) | not)
        | split("/") | map(select(. != "" and . != "."))
        | select(length > 0 and index("..") == null) | join("/")
    ' "$work/dest.json")" || fail 'merge base .skills-sync.yaml needs one safe repository-relative dest'
    # Either the installation or the review skill itself may be linked.
    # Bind all three assets to the broker's tracked sibling layout.
    review_dir="$(CDPATH= cd -P -- "$closure/$dest/review/assets" 2>/dev/null && pwd -P)" ||
        fail 'merge base lacks review/assets/round-push.sh at the configured destination'
    case "$review_dir" in
    "$closure"/*/review/assets)
        dest=${review_dir#"$closure"/}
        skills_roots=("${dest%/review/assets}")
        ;;
    *) fail 'configured review/assets resolves outside the archived skills layout' ;;
    esac
fi
find_asset() {
    local path skills
    for skills in "${skills_roots[@]}"; do
        path="$skills/$1"
        # Require the exact base blob even for the broker, which runs
        # before it can verify any inputs. Git never follows parent links.
        if git cat-file -e "$base:$path" 2>/dev/null &&
            [ -f "$closure/$path" ] && [ ! -L "$closure/$path" ] &&
            git cat-file blob "$base:$path" | cmp -s - "$closure/$path"; then
            printf '%s\n' "$closure/$path"
            return 0
        fi
    done
    fail "merge base lacks $1; no branch-code fallback"
}
broker="$(find_asset review/assets/round-push.sh)"
reader="$(find_asset dev-flow-support/assets/devflow-policy.mjs)"
# Every file the broker authorizes from must exist in the merge base before
# anything is reserved or gated. The broker still verifies each one's bytes,
# both before its gate and immediately before use.
for member in .devflow.toml agent-registry.json scripts/gitleaks-scan.sh \
    scripts/summarize-gitleaks.mjs .gitleaks.toml; do
    [ -f "$closure/$member" ] && [ ! -L "$closure/$member" ] ||
        fail "merge base lacks $member; no branch-code fallback"
done
[ -f "$(dirname "$reader")/lib/toml-lite.mjs" ] && [ ! -L "$(dirname "$reader")/lib/toml-lite.mjs" ] ||
    fail 'merge base lacks the policy reader lib/toml-lite.mjs; no branch-code fallback'
# The broker of this merge base decides how the gate starts. One that knows
# the gate runner gets the merge base's copy of it and the run's record. An
# older one starts the gate itself and has none of these options.
runner=
if grep -q -- '--run-record' "$broker"; then
    runner="$(find_asset dev-flow-support/assets/gate-runner.mjs)"
    [ -f "$(dirname "$runner")/lib/gate-ledger.mjs" ] && [ ! -L "$(dirname "$runner")/lib/gate-ledger.mjs" ] ||
        fail 'merge base lacks the gate runner lib/gate-ledger.mjs; no branch-code fallback'
fi
# Only the leased launcher sources this transaction. Check the exact base
# bytes verified by find_asset before any reservation or stale-event repair.
if [ "${BASH_SOURCE[0]}" != "$0" ]; then
    [ "${DEVFLOW_LEASED_COMMAND:-}" = 1 ] || fail 'the installed launcher lacks leased command group support'
    [ -n "$runner" ] && grep -Fxq '// dev-flow leased command group protocol v1' "$runner" ||
        fail 'the merge base lacks a runner with leased command group support; update the governing base before retrying'
fi
# The fixer leaves the named tests to the broker: without one that runs them, nobody would.
[ "${#fix_tests[@]}" -eq 0 ] || grep -q -- '--fix-test' "$broker" ||
    fail 'the broker of the merge base does not know --fix-test: bring the branch up to date with the default branch, or run the named tests yourself and start again without --fix-test'
# Gate targets are authorization inputs, so they come from the merge base,
# never the feature tree; the gate itself still runs the feature payload.
# Name the Taskfile explicitly: go-task searches enclosing directories when
# the directory it is given has none.
taskfile=
for candidate in Taskfile.yml taskfile.yml Taskfile.yaml taskfile.yaml \
    Taskfile.dist.yml taskfile.dist.yml Taskfile.dist.yaml taskfile.dist.yaml; do
    if [ -f "$closure/$candidate" ] && [ ! -L "$closure/$candidate" ]; then
        taskfile="$closure/$candidate"
        break
    fi
done
[ -n "$taskfile" ] || fail 'merge base lacks a Taskfile; no branch-code fallback'
# --list excludes targets without descriptions; gate aliases need not have one.
task --taskfile "$taskfile" --list-all --json >"$work/tasks.json" ||
    fail 'merge base Taskfile could not list its targets'
jq -e --arg taskfile "$taskfile" '
    if .location == $taskfile and (.tasks | type == "array") and all(.tasks[]; .name | type == "string")
    then [.tasks[].name] else error("invalid task list") end' \
    "$work/tasks.json" >"$work/task-targets.json" ||
    fail 'merge base Taskfile produced an invalid target list'
"$monitor" check-assets --repo-root "$root"
state="$("$monitor" state-path --run-id "$run_id" --repo-root "$root")"
# The run's record is the directory its state lies in: the broker's runner
# reads everything of the run from there. A broker that cannot count pushes
# as before, with a warning, but not for a run with a limit on full gates:
# the gate runner beside this command says whether the run has one.
record="$(dirname "$state")"
if [ -n "$runner" ]; then
    gate_args=(--gate-runner-script "$runner" --run-record "$record" ${permission[@]+"${permission[@]}"})
else
    limits="$(node "$asset_dir/../../dev-flow-support/assets/gate-runner.mjs" status --record "$record" --json)" ||
        fail 'the merge base is from before the gate runner, and whether this run has a limit on full gates could not be read from its record'
    jq -e '.budget == null and .ceiling == null' <<<"$limits" >/dev/null ||
        fail 'this run has a limit on full gates, and the broker of its merge base cannot count them: bring the branch up to date with the default branch first'
    printf 'push-fix-round: the merge base is from before the gate runner: its broker runs the full gate itself and counts nothing for this push\n' >&2
fi
mkdir "${state}.push-fix-lock" || fail 'another push command owns this run; inspect stale locks before retrying'
lock="${state}.push-fix-lock"
identity=(--state "$state" --run-id "$run_id" --active-state "$active_state" --branch "$branch" --generation "$generation" --repo-root "$root")
broker_remote=(--remote "$remote" --branch "$branch" --host "$host" --repo "$repo")
read_remote() {
    # preflight validates destination, transport and forge permission before
    # reading. Never reinterpret a failed remote read as an absent branch.
    "$broker" preflight "${broker_remote[@]}" ${transport[@]+"${transport[@]}"}
}
remote_head="$(read_remote)"
observe() {
    local observed_event=$1 observed_head=$2
    jq -n --arg event "$observed_event" --arg head "$observed_head" --arg remote "$remote_head" \
        --arg status "$3" '{event:$event, action:"push", head:$head, status:$status, remote_head:$remote}' >"$work/observed.json"
}
# An unchanged tip alone proves nothing about whether a push landed. Resolve
# commit reachability before either authorizing a retry or cancelling intent.
head_presence() {
    local expected=$1 observed=$2 ancestry_rc=0 shallow_state
    if [ "$observed" = absent ]; then
        printf '%s\n' absent
    elif [ "$observed" = "$expected" ]; then
        printf '%s\n' landed
    elif ! git cat-file -e "$observed^{commit}" 2>/dev/null; then
        printf '%s\n' indeterminate
    else
        git merge-base --is-ancestor "$expected" "$observed" 2>/dev/null || ancestry_rc=$?
        case "$ancestry_rc" in
        0) printf '%s\n' landed ;;
        1)
            # A shallow boundary can hide the expected commit even when its
            # object exists locally. Negative reachability needs full history.
            shallow_state="$(git rev-parse --is-shallow-repository 2>/dev/null)" || shallow_state=unknown
            if [ "$shallow_state" = false ]; then
                printf '%s\n' absent
            else printf '%s\n' indeterminate; fi
            ;;
        *) printf '%s\n' indeterminate ;;
        esac
    fi
}
if [ -n "$stale_event" ]; then
    [ "$stale_event" != "$event" ] || fail 'replacement must use a new event ID'
    stale_reservation="$(jq -ec --arg event "$stale_event" '
        [.actions[] | select(.event == $event)] |
        if length == 1 and .[0].action == "push" then .[0]
        else error("stale event must identify exactly one push") end' "$state")"
    stale_head="$(jq -r '.expected_head' <<<"$stale_reservation")"
    case "$(jq -r '.state' <<<"$stale_reservation")" in
    cancelled)
        # Cancellation is a durable boundary. An exact retry must reach the
        # replacement's reserve/adopt path, including after a successful push
        # that now contains the old commit in its ancestry.
        jq -e --arg event "$stale_event" '
            (.cancellation.reason | type == "string" and length > 0) and
            .cancellation.observation.status == "absent" and
            .cancellation.observation.event == $event and
            .cancellation.observation.action == "push" and
            .cancellation.observation.head == .expected_head
        ' <<<"$stale_reservation" >/dev/null || fail 'stale cancellation lacks a bound absent observation'
        ;;
    reserved)
        case "$(head_presence "$stale_head" "$remote_head")" in
        absent) ;;
        landed) fail 'stale push landed; reconcile it instead of cancelling' ;;
        *) fail 'stale head ancestry is indeterminate; investigate before cancelling' ;;
        esac
        observe "$stale_event" "$stale_head" absent
        "$monitor" cancel "${identity[@]}" --writer feature-owner --event "$stale_event" \
            --observed "$work/observed.json" --reason 'remote observation proves stale push absent; replacing with a new event'
        ;;
    *) fail 'stale push must be reserved or validly cancelled' ;;
    esac
fi
existing=""
if [ -e "$state" ]; then
    existing="$(jq -er --arg event "$event" '[.actions[] | select(.event == $event)] | if length == 0 then "" elif length == 1 and .[0].action == "push" then .[0] else error("invalid event") end' "$state")"
fi
if [ -n "$existing" ]; then
    [ "$(jq -r .expected_head <<<"$existing")" = "$head" ] || fail 'event names a different head; use --stale-event and a new event'
    case "$(jq -r .state <<<"$existing")" in
    adopted)
        [ "$(head_presence "$head" "$remote_head")" = landed ] || fail 'adopted push is not provably present on remote; investigate'
        observe "$event" "$head" landed
        "$monitor" reconcile "${identity[@]}" --event "$event" --observed "$work/observed.json"
        exit 0
        ;;
    reserved) ;;
    *) fail 'event is not actionable; use a new event ID' ;;
    esac
else
    "$monitor" reserve "${identity[@]}" --writer feature-owner --event "$event" --action push --expected-head "$head"
fi
status="$(head_presence "$head" "$remote_head")"
observe "$event" "$head" "$status"
"$monitor" reconcile "${identity[@]}" --event "$event" --observed "$work/observed.json"
[ "$status" != landed ] || exit 0
push_rc=0
"$broker" push "${broker_remote[@]}" --sha "$head" --expect "$remote_head" \
    --against "$ref" --closure-base "$base" --policy "$closure/.devflow.toml" \
    --devflow-policy-script "$reader" --registry "$closure/agent-registry.json" \
    --gitleaks-script "$closure/scripts/gitleaks-scan.sh" --gitleaks-config "$closure/.gitleaks.toml" \
    --task-targets "$work/task-targets.json" ${policy_args[@]+"${policy_args[@]}"} ${gate_args[@]+"${gate_args[@]}"} \
    ${fix_tests[@]+"${fix_tests[@]}"} \
    ${transport[@]+"${transport[@]}"} || push_rc=$?
# The only continuation after a failed broker is read/reconciliation, never
# another push. Keep the broker's failure even if its push actually landed.
before="$remote_head"
remote_head="$(read_remote)"
status="$(head_presence "$head" "$remote_head")"
# A changed tip that does not contain our head cannot establish what happened
# during the attempt. Preserve the reservation rather than guessing absence.
if [ "$status" = absent ] && [ "$remote_head" != "$before" ]; then
    status=indeterminate
fi
observe "$event" "$head" "$status"
"$monitor" reconcile "${identity[@]}" --event "$event" --observed "$work/observed.json"
if [ "$status" = absent ]; then
    "$monitor" cancel "${identity[@]}" --writer feature-owner --event "$event" \
        --observed "$work/observed.json" --reason 'broker attempt ended with push observed absent'
    [ "$push_rc" -ne 0 ] || push_rc=2
fi
exit "$push_rc"
