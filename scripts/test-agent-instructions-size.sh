#!/usr/bin/env bash
set -euo pipefail

repo="$(git rev-parse --show-toplevel)"
check="$repo/scripts/check-agent-instructions-size.sh"
tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT

fail() {
    # shell-robustness: ok — always exits, so its status is never read
    echo "TEST FAIL: $*" >&2
    exit 1
}

exact="$tmpdir/exact.md"
over="$tmpdir/over.md"
dd if=/dev/zero of="$exact" bs=32768 count=1 2>/dev/null
dd if=/dev/zero of="$over" bs=32769 count=1 2>/dev/null

echo "==> exactly 32 KiB does not warn"
out="$(bash "$check" "$exact" 2>&1)" || fail "exact limit exited non-zero"
[ -z "$out" ] || fail "exact limit unexpectedly warned: $out"

echo "==> one byte over warns but remains advisory"
out="$(bash "$check" "$over" 2>&1)" || fail "oversize warning exited non-zero"
grep -q 'Codex reads 32 KiB by default' <<<"$out" ||
    fail "oversize file did not emit the expected warning"

echo "==> GitHub Actions receives an annotation without a failure"
out="$(GITHUB_ACTIONS=true bash "$check" "$over" 2>&1)" ||
    fail "GitHub warning path exited non-zero"
grep -q '^::warning file=' <<<"$out" ||
    fail "GitHub warning annotation was not emitted"

echo "==> invalid configuration fails loudly"
if AGENT_INSTRUCTIONS_WARN_BYTES=not-a-number bash "$check" "$exact" >/dev/null 2>&1; then
    fail "invalid byte limit was accepted"
fi

echo "==> AGENTS.md size advisory OK"

echo "==> explicit Codex budgets cover the complete policy"
config="$tmpdir/config.toml"
printf 'project_doc_max_bytes = 32769\n[agents]\n' >"$config"
bash "$check" "$over" "$config" >/dev/null 2>&1 || fail "exact configured budget failed"
printf 'project_doc_max_bytes = 32768\n' >"$config"
if bash "$check" "$over" "$config" >/dev/null 2>&1; then
    fail "insufficient configured budget was accepted"
fi
printf '[agents]\nproject_doc_max_bytes = 131072\n' >"$config"
if bash "$check" "$over" "$config" >/dev/null 2>&1; then
    fail "nested budget was accepted as a root setting"
fi
printf 'project_doc_max_bytes = "invalid"\n' >"$config"
if bash "$check" "$over" "$config" >/dev/null 2>&1; then
    fail "invalid configured budget was accepted"
fi
printf 'project_doc_max_bytes = 131_072 # room for guidance\n' >"$config"
bash "$check" "$over" "$config" >/dev/null 2>&1 || fail "valid TOML integer failed"
bash "$check" "$exact" "$tmpdir/no-devcontainer.toml" >/dev/null 2>&1 ||
    fail "optional absent config failed"
