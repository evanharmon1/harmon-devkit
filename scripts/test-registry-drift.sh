#!/usr/bin/env bash
# test-registry-drift.sh — the OFFLINE drift gate that binds label provisioning,
# provider wrappers, and Foreman adapter selectors to the machine-readable agent
# registry (agent-registry.json). Runs in `task verify` / `task ci` (ADR 2026-08-07
# D11: "later drift checks bind provisioning, wrappers, and the pinned upstream
# adapter roster to the same contract").
#
# The registry's SCHEMA and semantic invariants are the job of test-agent-registry.sh;
# this check adds the bindings between the registry and the things that consume it:
#
#   1. schema        — the registry still validates (fail fast before comparing).
#   2. label output  — the rendered claim:/foreman: labels are exactly
#                      the family-level + provisionable set the registry implies
#                      (no agent:*, no suggest:*, no seeded model-level, no
#                      non-production adapter).
#   3. provisioning  — setup-github-labels.sh renders those labels from the
#                      registry instead of hand-listing a forkable copy.
#   4. wrappers      — every claude-<family> provider wrapper maps to a
#                      provider-rewired harness registered in agent-registry.json;
#                      where the registry declares exact wrapper CLI IDs, its
#                      exported model set matches them.
#   5. adapters      — the provisionable Foreman adapters are internally coherent;
#                      the LIVE comparison against the pinned Foreman release is
#                      `task foreman:audit-adapters` (network — out of this gate).
#   6. collation     — re-runs the drift check under a runtime-discovered non-C
#                      collation locale from `locale -a` (preferring one whose
#                      sort order genuinely differs from C, e.g. en_US.UTF-8)
#                      and under explicit LC_ALL=C.
#   7. codex models  — the models in .codex/agents/*.toml, the devcontainer's
#                      Codex config, codex-review.sh and the effort probe are ids
#                      the registry lists for codex-cli, and the two guides state
#                      the same defaults. Only harmon-init runs this one: a
#                      generated repository may pin its own models.
#
# Dimensions 3 and 4 target files that only some render profiles ship
# (setup-github-labels.sh, claude-providers.sh); each is skipped, loudly, when
# its file is absent so the check passes across the whole render matrix.
#
# Every failure names the offending registry row / file and the remediation.
set -euo pipefail

self="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/$(basename "${BASH_SOURCE[0]}")"
repo="$(git rev-parse --show-toplevel)"
cd "$repo"

registry="${1:-agent-registry.json}"
schema="${2:-agent-registry.schema.json}"
validator="scripts/validate-agent-registry.mjs"
renderer="scripts/agent-registry-labels.mjs"
labels_script="scripts/setup-github-labels.sh"
# The provider wrappers live under whichever devcontainer path the profile
# rendered; there is at most one.
wrappers_glob=".devcontainer/config/claude-providers.sh"

fails=0
fail() {
    echo "DRIFT: $*" >&2 || true
    fails=$((fails + 1))
    return 0
}

for required in "$registry" "$schema" "$validator" "$renderer"; do
    [ -f "$required" ] || {
        echo "TEST FAIL: missing required registry asset: $required" >&2
        exit 1
    }
done
for tool in node jq; do
    command -v "$tool" >/dev/null 2>&1 || {
        echo "TEST FAIL: $tool is required to check registry drift" >&2
        exit 1
    }
done

# ── 1. schema ──────────────────────────────────────────────────────────────
node "$validator" "$registry" "$schema" ||
    fail "registry fails its own schema — fix agent-registry.json before the bindings can be trusted"

# ── 2. label output ────────────────────────────────────────────────────────
# Render every label the registry implies and check the invariants the
# provisioning contract promises. jq reads the registry directly so the
# expectations are derived from the source of truth, not restated.
rendered="$(node "$renderer" all "$registry")"
names="$(printf '%s\n' "$rendered" | sed -n 's/|.*//p')"

# 2a. No retired agent:* labels may appear anywhere in the rendered set.
if grep -q '^agent:' <<<"$names"; then
    fail "rendered labels still contain a retired agent:* label — the agent vocabulary is now claim: (ADR 2026-08-07 D6)"
fi

# 2a'. suggest:* is retired (superseded by the derived Tier, ADR 2026-09-30).
# The agent registry no longer declares the namespace; nothing may render
# or seed it.
if grep -q '^suggest:' <<<"$names"; then
    fail "rendered labels still contain a retired suggest:* label — suggest was superseded by the derived Tier and must not be seeded (ADR 2026-09-30 D8)"
fi

# 2b. Only FAMILY-level claim: labels are seeded (exactly one colon in the
# name); a two-colon name would be a seeded model-level label.
if grep -Eq '^claim:[a-z0-9-]+:' <<<"$names"; then
    fail "a model-level claim: label is being seeded — model-level labels are created on demand, only family-level are provisioned (AC2)"
fi

# 2c. The claim: names are EXACTLY one per registered family slug.
# Compare the derived name sets, not just counts: a renderer that emitted
# `claim:claude` nine times would satisfy a count check (and collapse under a
# later sort -u) while provisioning only one of the nine expected families.
for ns in claim; do
    want_ns="$(jq -r --arg p "$ns" '.families[].slug | $p + ":" + .' "$registry" | LC_ALL=C sort -u)"
    got_ns="$(printf '%s\n' "$names" | grep "^${ns}:" | LC_ALL=C sort -u || true)"
    [ "$want_ns" = "$got_ns" ] ||
        fail "rendered ${ns}:* labels [$(echo "$got_ns" | tr '\n' ' ')] != one-per-family expected [$(echo "$want_ns" | tr '\n' ' ')] — regenerate from agent-registry.json"
done

# 2d. foreman:<adapter> selectors are provisioned for EXACTLY the adapters the
# registry marks provision_label — no more (phantom selector), no fewer.
want_foreman="$(jq -r '.foreman_adapters[] | select(.provision_label == true) | "foreman:" + .slug' "$registry" | LC_ALL=C sort)"
got_foreman="$(printf '%s\n' "$names" | grep '^foreman:' | LC_ALL=C sort || true)"
if [ "$want_foreman" != "$got_foreman" ]; then
    fail "provisioned foreman:<adapter> selectors [$(echo "$got_foreman" | tr '\n' ' ')] != registry provision_label adapters [$(echo "$want_foreman" | tr '\n' ' ')] — a selector without a production adapter can strand armed work (ADR 2026-08-07 D11)"
fi

# 2e. tier:<role>:<tier> labels are EXACTLY roles[] × TIER_ORDER from
# registry-roles.mjs. The renderer imports TIER_ORDER and iterates roles[],
# so the expected set is the Cartesian product of both.
want_tier="$(node -e '
  import { TIER_ORDER } from "./scripts/lib/registry-roles.mjs";
  import { readFileSync } from "node:fs";
  const reg = JSON.parse(readFileSync(process.argv[1], "utf8"));
  for (const role of reg.roles ?? [])
    for (const tier of TIER_ORDER)
      console.log("tier:" + role.slug + ":" + tier);
' "$registry" | LC_ALL=C sort)"
got_tier="$(printf '%s\n' "$names" | grep -E '^tier:[a-z0-9-]+:[a-z0-9-]+$' | LC_ALL=C sort || true)"
if [ "$want_tier" != "$got_tier" ]; then
    fail "rendered tier:<role>:<tier> labels [$(echo "$got_tier" | tr '\n' ' ')] != roles[]×TIER_ORDER expected [$(echo "$want_tier" | tr '\n' ' ')] — regenerate from agent-registry.json"
fi

# ── 3. provisioning script ─────────────────────────────────────────────────
if [ -f "$labels_script" ]; then
    # It must delegate to a renderer, not carry a forkable hand-list. The
    # delegation is via the label-registry renderer, which spawns
    # agent-registry-labels.mjs for the agent families (source: agent-registry
    # in label-registry.json) — so the literal call this script once made
    # moved one level down, and the behavioral run below is what proves the
    # agent labels still come out.
    grep -Eq 'label-registry-render\.mjs|agent-registry-labels\.mjs' "$labels_script" ||
        fail "$labels_script does not render its labels from a registry (no label-registry-render.mjs or agent-registry-labels.mjs call) — hand-listed labels fork from the registries"
    # No hardcoded agent:* / suggest:* / claim:* / foreman:<family> selector
    # lines (the leading `word:` of a `name|color|desc` label line).
    if grep -Eq '^agent:[a-z0-9-]+\|' "$labels_script"; then
        fail "$labels_script still hard-lists a retired agent:* label line — remove it; the agent vocabulary is registry-rendered claim: (ADR 2026-08-07 D6)"
    fi
    if grep -Eq '^(suggest|claim):[a-z0-9-]+\|' "$labels_script"; then
        fail "$labels_script hard-lists a suggest:/claim: label line — claim: must come from agent-registry-labels.mjs so it cannot fork from the registry, and suggest: is retired"
    fi
    # Behavioral binding: actually RUN the provisioning script with `gh` stubbed
    # to just echo the label name, and confirm every registry-rendered label is
    # emitted. A filename grep alone would pass if a future edit called the wrong
    # renderer mode (claim vs foreman-adapters) or dropped a delegation;
    # running it observes what would really be provisioned. --foreman exercises
    # both renderer modes regardless of whether this profile arms Foreman.
    stub_dir="$(mktemp -d)"
    emitted_file="$stub_dir/emitted"
    cat >"$stub_dir/gh" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = api ] && [ "${2:-}" = --paginate ] && [ "${3:-}" = --slurp ]; then
    printf '%s\n' '[[]]'
    exit 0
fi
[ "$1" = label ] && { shift 2; printf '%s\n' "$1" >>"$STUB_EMITTED"; exit 0; }
exit 0
STUB
    chmod +x "$stub_dir/gh"
    STUB_EMITTED="$emitted_file" PATH="$stub_dir:$PATH" \
        bash "$labels_script" --repo drift/check --foreman >/dev/null 2>&1
    emitted="$(LC_ALL=C sort -u "$emitted_file")"
    rm -rf "$stub_dir"
    # LC_ALL=C on the producers AND the consumer: `comm` re-derives the ordering
    # its inputs must already be in, so both sides have to agree on collation,
    # and label names carry `:`/`-`, which UTF-8 locales order differently than
    # byte value does.
    missing="$(LC_ALL=C comm -23 <(printf '%s\n' "$names" | LC_ALL=C sort -u) <(printf '%s\n' "$emitted"))"
    if [ -n "$missing" ]; then
        fail "$labels_script did not provision registry label(s) [$(echo "$missing" | tr '\n' ' ')] when run — it must render every mode (claim AND foreman-adapters) from agent-registry-labels.mjs"
    fi
    # ...and the REVERSE direction: the script must not emit a registry-namespace
    # label the registry does not define. claim: is wholly registry-owned, and a
    # suggest: label is never legitimate (retired);
    # in foreman:, only the <adapter> selectors are — the four protocol labels are
    # foreman's own workflow state and are legitimately static; tier:<role>:<tier>
    # (three-segment) are wholly registry-owned while unqualified tier:<value>
    # (two-segment) are inline. Without this, a re-added hardcoded phantom
    # selector (e.g. `foreman:codex` with no adapter, or a `tier:foo:bar` with
    # no role) would sail through, which is the exact failure this gate exists
    # to stop.
    # `extra` = emitted registry-namespace labels minus {protocol} minus {registry}.
    # tier:<role>:<tier> (three-segment) labels are registry-owned while
    # unqualified tier:<value> (two-segment) are inline — grep the three-segment
    # form separately to avoid catching the inline ones.
    extra="$( (
        printf '%s\n' "$emitted" | grep -E '^(suggest|claim|foreman):'
        printf '%s\n' "$emitted" | grep -E '^tier:[a-z0-9-]+:[a-z0-9-]+$'
    ) |
        grep -vxF -e foreman:approved -e foreman:hold -e foreman:satisfied -e foreman:external |
        grep -vxF -f <(printf '%s\n' "$names") || true)"
    if [ -n "$extra" ]; then
        fail "$labels_script provisions registry-namespace label(s) [$(echo "$extra" | tr '\n' ' ')] the registry does not define — a hardcoded selector (e.g. a re-added phantom foreman:<adapter>) bypasses the registry (ADR 2026-08-07 D11)"
    fi
else
    echo "note: $labels_script not present in this profile — skipping the provisioning-script binding" >&2
fi

# ── 4. provider-wrapper inventory ──────────────────────────────────────────
# Every claude-<family>[-local] wrapper that ships MUST correspond to a
# provider-rewired harness claude-code-<family>[-local] in the registry (no
# orphan wrappers). The -local suffix is a sanctioned endpoint-variant marker
# (ADR 2026-08-07 D9 amendment) for a wrapper of the SAME family, not a distinct
# "<family>-local" family — claude-qwen-local() maps to family "qwen", not
# "qwen-local" — so it is stripped before the family lookup but kept in the
# harness slug. The reverse mapping is allowed: the registry may declare a
# provider-rewired harness ahead of its wrapper (e.g. claude-code-minimax
# before a claude-minimax launcher exists).
if [ -f "$wrappers_glob" ]; then
    wrappers="$(sed -n -E 's/^(claude-[a-z0-9-]+)\(\)[[:space:]]*\{.*/\1/p' "$wrappers_glob")"
    for fn in $wrappers; do
        stem="${fn#claude-}"
        family="${stem%-local}"
        harness="claude-code-${stem}"
        ok="$(jq -r --arg h "$harness" --arg f "$family" '
            [.harnesses[]
             | select(.slug == $h
                      and .provider_rewired == true
                      and .family_constraint.kind == "fixed"
                      and .family_constraint.family == $f)] | length' "$registry")"
        fam_ok="$(jq -r --arg f "$family" '[.families[] | select(.slug == $f)] | length' "$registry")"
        if [ "$ok" != 1 ] || [ "$fam_ok" -lt 1 ]; then
            fail "provider wrapper '$fn' in $wrappers_glob has no matching registry row — add a provider-rewired harness '$harness' (family_constraint fixed→$family) and a family '$family' to agent-registry.json, or remove the wrapper"
        fi

        declared_ids="$(jq -r --arg f "$family" --arg h "$harness" '
            .families[] | select(.slug == $f) | .models[] | .cli_ids[$h] // empty
        ' "$registry" | LC_ALL=C sort -u)"
        if [ -n "$declared_ids" ]; then
            wrapper_body="$(awk -v fn="$fn" '
                $0 == fn "() {" { in_wrapper = 1 }
                in_wrapper { print }
                in_wrapper && $0 == "}" { exit }
            ' "$wrappers_glob")"
            exported_ids="$(printf '%s\n' "$wrapper_body" |
                sed -n -E 's/^[[:space:]]*export (ANTHROPIC_MODEL|ANTHROPIC_DEFAULT_(OPUS|SONNET|HAIKU|FABLE)_MODEL|CLAUDE_CODE_SUBAGENT_MODEL)="([^"]+)"/\3/p' |
                sed 's/\[1m\]$//' |
                LC_ALL=C sort -u)"
            # A family may list more lines for a harness than the wrapper has
            # tiers, so a declared id may go unused; an exported one may not be
            # undeclared. The mapping check below says which id each variable
            # must carry. `[1m]` is Claude Code's context suffix, not part of
            # the provider's id.
            undeclared_ids="$(LC_ALL=C comm -13 <(printf '%s\n' "$declared_ids") <(printf '%s\n' "$exported_ids"))"
            if [ -z "$exported_ids" ] || [ -n "$undeclared_ids" ]; then
                fail "provider wrapper '$fn' exports model IDs [$exported_ids] but registry harness '$harness' declares [$declared_ids] — update the wrapper exports and model cli_ids together"
            fi

            # Provider wrappers consistently map their strongest exposed tier
            # to main/Opus/Fable, standard (or strongest) to Sonnet, and their
            # lightest exposed tier to Haiku/subagents. Derive those assignments
            # from registry invariants so no family-specific mapping can drift.
            while IFS=$'\t' read -r variable expected_id; do
                actual_id="$(printf '%s\n' "$wrapper_body" |
                    sed -n -E "s/^[[:space:]]*export ${variable}=\"([^\"]+)\"/\1/p" |
                    sed 's/\[1m\]$//')"
                if [ -z "$expected_id" ] || [ "$actual_id" != "$expected_id" ]; then
                    fail "provider wrapper '$fn' maps $variable to [$actual_id], expected registry-derived [$expected_id]"
                fi
            done < <(jq -r --arg f "$family" --arg h "$harness" '
                def rank: {micro: 0, local: 0, economy: 1, standard: 2, frontier: 3, apex: 4}[.];
                [.families[] | select(.slug == $f) | .models[] | select(.cli_ids[$h])]
                    | sort_by(.tier | rank) as $models
                    | ($models[-1].cli_ids[$h]) as $strongest
                    | ($models[0].cli_ids[$h]) as $lightest
                    | ([ $models[] | select(.tier == "standard") ]
                        | if length == 0 then $strongest
                          elif length == 1 then .[0].cli_ids[$h]
                          else map(select(.default == true))[0].cli_ids[$h]
                          end) as $standard
                    | [
                        ["ANTHROPIC_MODEL", $strongest],
                        ["ANTHROPIC_DEFAULT_OPUS_MODEL", $strongest],
                        ["ANTHROPIC_DEFAULT_FABLE_MODEL", $strongest],
                        ["ANTHROPIC_DEFAULT_SONNET_MODEL", $standard],
                        ["ANTHROPIC_DEFAULT_HAIKU_MODEL", $lightest],
                        ["CLAUDE_CODE_SUBAGENT_MODEL", $lightest]
                      ][]
                    | @tsv
            ' "$registry")
        fi
    done
else
    echo "note: no provider-wrapper file ($wrappers_glob) in this profile — skipping the wrapper binding" >&2
fi

# ── 5. Foreman adapter internal coherence ──────────────────────────────────
# The live comparison against the pinned Foreman release is task
# audit:foreman-adapters (network). Here we assert the provisionable adapters
# are self-consistent so a bad row is caught offline too.
bad_provision="$(jq -r '
    .foreman_adapters[]
    | select(.provision_label == true
             and (.classification != "production"
                  or .production_dispatchable != true
                  or .harness == null))
    | .slug' "$registry")"
if [ -n "$bad_provision" ]; then
    fail "foreman adapter(s) [$(echo "$bad_provision" | tr '\n' ' ')] set provision_label:true but are not a production, dispatchable, harness-mapped adapter — a public selector must map to real production machinery (ADR 2026-08-07 D11)"
fi

# The arming label is foreman:<slug>, but Foreman resolves it to the backend
# FILE, so a row whose slug differs from its source_file stem (e.g. slug "typo"
# with source_file "codex.sh") provisions a selector that arms nothing. Slugs are
# already unique (schema), so requiring slug == stem also makes source_files
# unique — closing the duplicate-source_file case the live audit's sort -u hides.
stem_mismatch="$(jq -r '
    .foreman_adapters[]
    | select((.source_file | rtrimstr(".sh")) != .slug)
    | "\(.slug)(->\(.source_file))"' "$registry")"
if [ -n "$stem_mismatch" ]; then
    fail "foreman adapter slug != source_file stem [$(echo "$stem_mismatch" | tr '\n' ' ')] — foreman:<slug> would not resolve to its backend file; rename the slug or the source_file so they match"
fi

# ── 6. collation independence (non-C locale) ───────────────────────────────
# CI runs under C/C.UTF-8 by default, where byte and codepoint order agree.
# Re-run the full drift check in a child process under an installed locale
# whose sort order genuinely differs from C (preferring en_US.UTF-8 /
# en_US.utf8 from `locale -a`), plus an explicit LC_ALL=C run, so `task
# test:registry-drift` exercises non-C collation in CI as well as locally.
collation_note=""
if [ "${REGISTRY_DRIFT_LOCALE_SUBRUN:-0}" != 1 ]; then
    c_probe="$(printf 'a-c\na:b\nB\na\n' | LC_ALL=C sort)"
    available_locales="$(locale -a 2>/dev/null || true)"
    diff_locale=""
    fallback_locale=""

    preferred_candidates=""
    while IFS= read -r loc; do
        [ -n "$loc" ] || continue
        case "$loc" in
        en_US.UTF-8 | en_US.utf8 | en_US.utf-8)
            preferred_candidates="${preferred_candidates}${loc}"$'\n'
            ;;
        esac
    done <<<"$available_locales"

    while IFS= read -r loc; do
        [ -n "$loc" ] || continue
        case "$loc" in
        C | POSIX) continue ;;
        esac
        loc_probe="$(printf 'a-c\na:b\nB\na\n' | LC_ALL="$loc" LANG="$loc" sort 2>/dev/null || true)"
        [ -n "$loc_probe" ] || continue
        if [ "$loc_probe" != "$c_probe" ]; then
            diff_locale="$loc"
            break
        fi
        if [ -z "$fallback_locale" ]; then
            fallback_locale="$loc"
        fi
    done <<<"${preferred_candidates}${available_locales}"

    if ! REGISTRY_DRIFT_LOCALE_SUBRUN=1 LC_ALL=C LANG=C \
        bash "$self" "$registry" "$schema" >/dev/null; then
        fail "drift check failed under explicit LC_ALL=C collation sub-run"
    fi

    if [ -n "$diff_locale" ]; then
        if ! REGISTRY_DRIFT_LOCALE_SUBRUN=1 LC_ALL="$diff_locale" LANG="$diff_locale" \
            bash "$self" "$registry" "$schema" >/dev/null; then
            fail "drift check failed under non-C collation locale '$diff_locale'"
        else
            collation_note="  (collation check: passed under non-C collation locale '$diff_locale' and LC_ALL=C)"
        fi
    elif [ -n "$fallback_locale" ]; then
        echo "note: no locale with non-C sort order found in 'locale -a'; falling back to installed locale '$fallback_locale'" >&2
        if ! REGISTRY_DRIFT_LOCALE_SUBRUN=1 LC_ALL="$fallback_locale" LANG="$fallback_locale" \
            bash "$self" "$registry" "$schema" >/dev/null; then
            fail "drift check failed under fallback locale '$fallback_locale'"
        else
            collation_note="  (collation check: passed under fallback locale '$fallback_locale' and LC_ALL=C)"
        fi
    else
        echo "note: no non-C locale available in 'locale -a' — ran the LC_ALL=C collation case only" >&2
        collation_note="  (collation check: no non-C locale installed; passed under LC_ALL=C)"
    fi
fi

# ── 7. shipped Codex models ────────────────────────────────────────────────
# A model line carries one CLI id, so a default left behind when the registry
# moves on no longer resolves to a registered line. Each layer is checked
# against its own registry, and the ids are read from the files, never restated.
# The answers file marks harmon-init: another template may have a template/ too.
if [ -f .dogfood-answers.yml ]; then
    codex_ids_filter='.families[].models[]?.cli_ids["codex-cli"]? // empty'
    root_codex_ids="$(jq -r "$codex_ids_filter" "$registry")"
    # The template registry is Jinja, but its families array is plain JSON.
    template_codex_ids="$({
        echo '{'
        sed -n '/^  "families": \[/,/^  \]/p' template/agent-registry.json.jinja | sed '$s/,$//'
        echo '}'
    } | jq -r "$codex_ids_filter")" ||
        fail "cannot read the families array of template/agent-registry.json.jinja"

    # check_codex_models <registered ids> <file> <sed -E expression printing one
    # value a line> [<guide> <words before the default's id in that guide>]
    check_codex_models() {
        local registered="$1" file="$2" expression="$3" guide="${4:-}" words="${5:-}" shipped model stated
        if [ ! -f "$file" ]; then
            fail "$file is missing, so its Codex model cannot be checked — update its path in this check if it moved"
            return 0
        fi
        shipped="$(sed -n -E "$expression" "$file")"
        if [ -z "$shipped" ]; then
            fail "no Codex model could be read from $file — update the expression in this check if its form changed"
            return 0
        fi
        while IFS= read -r model; do
            grep -qxF -e "$model" <<<"$registered" ||
                fail "$file ships Codex model '$model', which the registry does not list as a codex-cli id [$(echo "$registered" | tr '\n' ' ')] — move the default to a listed id, or register the model"
        done <<<"$shipped"
        [ -n "$guide" ] || return 0
        stated="$(sed -n -E "s/.*$words \`([^\`]+)\`.*/\1/p" "$guide" || true)"
        if [ -z "$stated" ]; then
            fail "$guide has no line with '$words' and a model id — update the words in this check if the sentence changed"
        elif [ "$stated" != "$shipped" ]; then
            fail "$guide states the default '$stated', but $file ships '$shipped' — update the guide"
        fi
    }

    toml_model="s/^[[:space:]]*\"?model\"?[[:space:]]*=[[:space:]]*[\"']([^\"']+)[\"'].*/\1/p"
    review_model='s/^review_model="([^"]+)".*/\1/p'
    probe_models='/CODEX_PROBE_MODELS:-/{s/.*:-([^}]+)[}].*/\1/;y/ /\n/;p;}'

    for agent in .codex/agents/*.toml; do
        check_codex_models "$root_codex_ids" "$agent" "$toml_model"
    done
    for agent in template/.codex/agents/*.toml template/.codex/agents/*.toml"[% endif %]"; do
        check_codex_models "$template_codex_ids" "$agent" "$toml_model"
    done
    check_codex_models "$root_codex_ids" .devcontainer/config/codex-system-config.toml "$toml_model" \
        docs/guides/devcontainers.md "Both profiles default to"
    check_codex_models "$template_codex_ids" \
        "template/[% if devcontainer %].devcontainer[% endif %]/config/codex-system-config.toml" "$toml_model" \
        "template/docs/guides/[% if devcontainer %]devcontainers.md[% endif %].jinja" "Both profiles default to"
    check_codex_models "$root_codex_ids" scripts/codex-review.sh "$review_model" \
        docs/guides/codex-review.md "explicitly select"
    check_codex_models "$template_codex_ids" \
        "template/scripts/[% if use_codex_review %]codex-review.sh[% endif %]" "$review_model" \
        "template/docs/guides/[% if use_codex_review %]codex-review.md[% endif %]" "explicitly select"
    # The effort probe is a root-only script.
    check_codex_models "$root_codex_ids" scripts/codex-effort-probe.sh "$probe_models"
else
    echo "note: this repository is not the template — skipping the shipped Codex model binding" >&2
fi

if [ "$fails" -ne 0 ]; then
    echo "test-registry-drift: $fails drift finding(s) above." >&2
    echo "Live Foreman adapter roster check (network, non-gating): task foreman:audit-adapters" >&2
    exit 1
fi

echo "test-registry-drift: every binding that applies to this repository agrees with the registry."
echo "  (live Foreman roster check is task foreman:audit-adapters — network, not part of this gate)"
if [ -n "$collation_note" ]; then
    echo "$collation_note"
fi
