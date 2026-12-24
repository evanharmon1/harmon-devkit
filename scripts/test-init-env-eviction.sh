#!/usr/bin/env bash
# Exercise dev/bot eviction with synthetic env files, never host credentials.
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd -P)"
[ -f "$repo/.devcontainer/scripts/init-env.sh" ] || exit 0
scratch="$(mktemp -d "${TMPDIR:-/tmp}/init-env-eviction.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
cd "$scratch"
fail() { # shell-robustness: ok — this reporter always exits 1
    echo "FAIL: $*" >&2
    exit 1
}
for profile in dev bot; do
    if [ "$profile" = dev ]; then
        allowed=(TS_AUTHKEY CLAUDE_CODE_OAUTH_TOKEN)
        forbidden=(GH_TOKEN FOREMAN_AGENT_GH_TOKEN AGENT_GH_TOKEN ANTHROPIC_API_KEY)
    else
        allowed=(GH_TOKEN FOREMAN_AGENT_GH_TOKEN CLAUDE_CODE_OAUTH_TOKEN)
        forbidden=(TS_AUTHKEY AGENT_GH_TOKEN ANTHROPIC_API_KEY)
    fi
    for name in "${forbidden[@]}"; do
        for form in assignment bare whitespace crlf bom-assignment bom-bare; do
            env_file="$scratch/$profile-$name-$form.env"
            case "$form" in
            bom-assignment) printf '\357\273\277%s=synthetic-value\n' "$name" >"$env_file" ;;
            bom-bare) printf '\357\273\277%s\n' "$name" >"$env_file" ;;
            *) : >"$env_file" ;;
            esac
            printf 'APPLICATION_SETTING=keep
%s_SUFFIX=keep
# %s
' "$name" "$name" >>"$env_file"
            case "$form" in
            assignment) printf '%s=synthetic-value
' "$name" ;;
            bare) printf '%s
' "$name" ;;
            whitespace) printf '  %s
' "$name" ;;
            crlf) printf '%s\r\n' "$name" ;;
            bom-assignment | bom-bare) : ;;
            esac >>"$env_file"
            env -i PATH="$PATH" bash "$repo/.devcontainer/scripts/init-env.sh" "$env_file" "${allowed[@]}" >"$scratch/output" 2>&1 || fail "$profile/$name/$form refused"
            printf 'APPLICATION_SETTING=keep
%s_SUFFIX=keep
# %s
' "$name" "$name" >"$scratch/expected"
            cmp -s "$env_file" "$scratch/expected" || fail "$profile/$name/$form leaked or changed unrelated lines"
            if grep -F 'synthetic-value' "$scratch/output" >/dev/null; then fail 'value reached diagnostics'; fi
        done
    done
    # A second BOM or one exposed by filtering must never become a new Docker
    # header after the credential name has already passed the eviction filter.
    for header_case in duplicate exposed; do
        for suffix in '' '=synthetic-forbidden'; do
            env_file="$scratch/$profile-$header_case.env"
            if [ "$header_case" = duplicate ]; then
                printf '\357\273\277\357\273\277%s%s\n' "${forbidden[0]}" "$suffix" >"$env_file"
            else
                printf '%s\n\357\273\277%s%s\n' "${forbidden[0]}" "${forbidden[0]}" "$suffix" >"$env_file"
            fi
            cp "$env_file" "$scratch/expected"
            if env -i PATH="$PATH" bash "$repo/.devcontainer/scripts/init-env.sh" "$env_file" "${allowed[@]}" >"$scratch/output" 2>&1; then
                fail "$profile accepted $header_case BOM header"
            fi
            grep -F 'remaining UTF-8 BOM header' "$scratch/output" >/dev/null || fail 'wrong BOM refusal'
            cmp -s "$env_file" "$scratch/expected" || fail "$profile BOM refusal changed original file"
            if grep -F synthetic-forbidden "$scratch/output" >/dev/null; then fail 'BOM refusal printed secret'; fi
        done
    done
    # A permitted bare entry remains a pass-through when no host value is supplied.
    printf '%s
' "${allowed[0]}" >"$scratch/allowed.env"
    env -i PATH="$PATH" bash "$repo/.devcontainer/scripts/init-env.sh" "$scratch/allowed.env" "${allowed[@]}" >/dev/null 2>&1
    [ "$(cat "$scratch/allowed.env")" = "${allowed[0]}" ] || fail "$profile altered an allowed bare entry"
done
# Header normalization also feeds the fail-closed agent guard; a refusal
# leaves the original projection untouched and never prints its value.
printf '\357\273\277CLAUDE_CODE_OAUTH_TOKEN=synthetic-allowed\n' >"$scratch/agent.env"
env -i PATH="$PATH" bash "$repo/.devcontainer/scripts/init-env.sh" --profile agent "$scratch/agent.env" CLAUDE_CODE_OAUTH_TOKEN >"$scratch/output" 2>&1 || fail 'agent rejected allowed BOM assignment'
printf 'CLAUDE_CODE_OAUTH_TOKEN=synthetic-allowed\n' >"$scratch/expected"
cmp -s "$scratch/agent.env" "$scratch/expected" || fail 'agent did not normalize header consistently'
for suffix in '' '=synthetic-forbidden'; do
    printf '\357\273\277GH_TOKEN%s\n' "$suffix" >"$scratch/agent.env"
    cp "$scratch/agent.env" "$scratch/expected"
    if env -i PATH="$PATH" bash "$repo/.devcontainer/scripts/init-env.sh" --profile agent "$scratch/agent.env" CLAUDE_CODE_OAUTH_TOKEN >"$scratch/output" 2>&1; then fail 'agent admitted forbidden BOM entry'; fi
    cmp -s "$scratch/agent.env" "$scratch/expected" || fail 'agent refusal changed env-file'
    if grep -F synthetic-forbidden "$scratch/output" >/dev/null; then fail 'agent refusal printed secret'; fi
done
echo 'init-env eviction contracts passed'
