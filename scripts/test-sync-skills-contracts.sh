#!/usr/bin/env bash
# Offline consumer contract checks for the template-owned sync engine.
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd -P)"
[ -f "$repo/scripts/sync-skills.sh" ] || exit 0
scratch="$(mktemp -d "${TMPDIR:-/tmp}/sync-skills-contracts.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
# Point inherited Git paths at disposable sentinels, never a real checkout.
mkdir "$scratch/outside" "$scratch/objects"
export GIT_COMMON_DIR="$scratch/outside" GIT_OBJECT_DIRECTORY="$scratch/objects"
# Exercise child-shell startup as well as direct inheritance.
printf 'export GIT_COMMON_DIR=%q\n' "$scratch/outside" >"$scratch/startup"
export BASH_ENV="$scratch/startup"
# Do not let child shells reload the Git paths cleared here.
unset BASH_ENV ENV
for name in "${!GIT_@}"; do unset "$name"; done
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
fail() { # shell-robustness: ok — this reporter always exits 1
    echo "FAIL: $*" >&2
    exit 1
}
upstream="$scratch/source"
consumer="$scratch/consumer"
mkdir -p "$upstream/ai/skills/universal/sample/assets" "$upstream/ai/agents" "$consumer/scripts"
printf '%s\n' '# Sample' >"$upstream/ai/skills/universal/sample/SKILL.md"
printf '%s\n' '#!/bin/sh' 'exit 0' >"$upstream/ai/skills/universal/sample/assets/run.sh"
chmod +x "$upstream/ai/skills/universal/sample/assets/run.sh"
printf 'hidden\n' >"$upstream/ai/skills/universal/sample/.hidden"
ln -s SKILL.md "$upstream/ai/skills/universal/sample/readme"
ln -s missing "$upstream/ai/skills/universal/sample/dangling"
printf 'agent\n' >"$upstream/ai/agents/worker.md"
git -C "$upstream" init -q
git -C "$upstream" add .
git -C "$upstream" -c user.name=Test -c user.email=test@example.invalid commit -qm 'test: source fixture'
git -C "$upstream" tag v1.0.0
cp "$repo/scripts/sync-skills.sh" "$repo/scripts/link-agent-skills.sh" "$consumer/scripts/"
cat >"$consumer/Taskfile.yml" <<'TASKS'
version: '3'
tasks:
  sync:skills:
    cmds:
      - bash scripts/sync-skills.sh sync
      - bash scripts/link-agent-skills.sh sync
  verify:skills:
    cmds:
      - bash scripts/link-agent-skills.sh verify
      - bash scripts/sync-skills.sh verify
  verify:skills:offline:
    cmds:
      - bash scripts/link-agent-skills.sh verify
      - bash scripts/sync-skills.sh verify-offline
TASKS
cat >"$consumer/.skills-sync.yaml" <<EOF
source:
  repo: $upstream
  ref: v1.0.0
categories: [universal]
dest: .claude/skills
agents:
  names: [worker]
  dest: .claude/agents
EOF
cp "$consumer/.skills-sync.yaml" "$scratch/valid.yaml"
run_task() { (cd "$consumer" && task "$@") >"$scratch/output" 2>&1; }
run_task sync:skills || {
    cat "$scratch/output"
    fail 'initial sync'
}
mkdir -p "$consumer/.claude/skills/local-note"
printf 'local\n' >"$consumer/.claude/skills/local-note/SKILL.md"
run_task sync:skills || fail 'sync with local skill'
run_task verify:skills || fail 'initial verification'
(cd "$consumer" && tar -cf "$scratch/before.tar" .claude .agents)
for selector in missing 'null' universal '{group: universal}' '[null]' '[1]' '[true]' '[""]' '[[universal]]' '["\n"]' '["universal\nother"]' '["\r"]' '["\0"]' '["\u0000"]' '["univer\u0000sal"]'; do
    if [ "$selector" = missing ]; then
        sed '/^categories:/d' "$scratch/valid.yaml" >"$consumer/.skills-sync.yaml"
    else
        sed '/^categories:/d' "$scratch/valid.yaml" >"$consumer/.skills-sync.yaml"
        printf 'categories: %s\n' "$selector" >>"$consumer/.skills-sync.yaml"
    fi
    for action in sync:skills verify:skills verify:skills:offline; do
        if run_task "$action"; then fail "$action accepted malformed selector $selector"; fi
        grep -F 'manifest: categories' "$scratch/output" >/dev/null || {
            cat "$scratch/output"
            fail 'wrong refusal'
        }
        (cd "$consumer" && tar -cf "$scratch/after.tar" .claude .agents)
        cmp -s "$scratch/before.tar" "$scratch/after.tar" || fail "$action mutated assets for $selector"
    done
done
cp "$scratch/valid.yaml" "$consumer/.skills-sync.yaml"
# Neither Git's mode setting nor an external diff may hide an artifact change.
export GIT_CONFIG_COUNT=3 GIT_CONFIG_KEY_0=core.filemode GIT_CONFIG_VALUE_0=false
export GIT_CONFIG_KEY_1=diff.external GIT_CONFIG_VALUE_1=true GIT_EXTERNAL_DIFF=true
export GIT_CONFIG_KEY_2=core.symlinks GIT_CONFIG_VALUE_2=false
installed="$consumer/.claude/skills/sample"
run_task verify:skills || fail 'intact install under core.symlinks=false'
for drift in mode-remove mode-remove-owner mode-add bytes hidden type link-target dangling symlink-file dangling-file extra; do
    run_task sync:skills || fail "restore before $drift"
    case "$drift" in
    mode-remove) chmod -x "$installed/assets/run.sh" ;;
    mode-remove-owner) chmod u-x "$installed/assets/run.sh" ;;
    mode-add) chmod +x "$installed/SKILL.md" ;;
    bytes) printf 'changed\n' >>"$installed/SKILL.md" ;;
    hidden) printf 'changed\n' >"$installed/.hidden" ;;
    type)
        rm "$installed/readme"
        cp "$installed/SKILL.md" "$installed/readme"
        ;;
    link-target)
        rm "$installed/readme"
        ln -s ./SKILL.md "$installed/readme"
        ;;
    dangling)
        rm "$installed/dangling"
        ln -s different-missing "$installed/dangling"
        ;;
    symlink-file)
        rm "$installed/readme"
        printf '%s' SKILL.md >"$installed/readme"
        ;;
    dangling-file)
        rm "$installed/dangling"
        printf '%s' missing >"$installed/dangling"
        ;;
    extra) printf 'extra\n' >"$installed/.extra" ;;
    esac
    if run_task verify:skills; then fail "verify accepted $drift"; fi
    grep -F "vendored skill 'sample' differs" "$scratch/output" >/dev/null || {
        cat "$scratch/output"
        fail "$drift failed for another reason"
    }
done
run_task sync:skills || fail 'restore after drift'
[ -L "$installed/readme" ] && [ -L "$installed/dangling" ] || fail 'hostile Git config flattened synced symlinks'
run_task verify:skills || fail 'restored install'
sed 's/^categories:.*/categories: []/' "$scratch/valid.yaml" >"$consumer/.skills-sync.yaml"
run_task sync:skills || {
    cat "$scratch/output"
    fail 'explicit empty selection'
}
[ ! -e "$installed" ] || fail 'empty selection retained managed skill'
[ "$(cat "$consumer/.claude/skills/local-note/SKILL.md")" = local ] || fail 'local skill changed'
run_task verify:skills || fail 'empty selection authoritative verification'
run_task verify:skills:offline || fail 'empty selection offline verification'
[ -z "$(find "$scratch/outside" "$scratch/objects" -mindepth 1 -print -quit)" ] || fail 'Git wrote outside its fixture'
echo 'skill sync contracts passed'
