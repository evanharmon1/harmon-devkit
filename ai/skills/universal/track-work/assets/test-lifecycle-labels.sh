#!/usr/bin/env bash
# Offline behavioral test suite for track-work/assets/lifecycle-labels.sh.
# Uses a stateful local `gh` test double; never touches live GitHub.
set -euo pipefail

script_dir="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
asset="$script_dir/lifecycle-labels.sh"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/test-lifecycle-labels.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

pass=0
ok() {
    pass=$((pass + 1))
    printf '  ✓ %s\n' "$*" || true
    return 0
}

die() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

stub_bin="$tmp/bin"
mkdir -p "$stub_bin"
state_file="$tmp/state.json"
calls_log="$tmp/calls.log"
: >"$calls_log"

cat >"$stub_bin/gh" <<'PYGH'
#!/usr/bin/env python3
import json
import os
import re
import sys

state_path = os.environ["MOCK_GH_STATE"]
calls_path = os.environ["MOCK_GH_CALLS"]
no_stick = os.environ.get("MOCK_NO_STICK", "")
fail_edit = os.environ.get("MOCK_FAIL_EDIT", "")
inject_claim = os.environ.get("MOCK_INJECT_CLAIM", "")

argv = sys.argv[1:]
with open(calls_path, "a", encoding="utf-8") as fh:
    fh.write("gh " + " ".join(argv) + "\n")

with open(state_path, "r", encoding="utf-8") as fh:
    state = json.load(fh)


def save_state():
    with open(state_path, "w", encoding="utf-8") as fh:
        json.dump(state, fh, indent=2)


# Fault injection for the reconcile cases (#2510), counted from the call log.
# MOCK_STOP_AFTER_WRITES=N: every call fails once N writes were made.
# MOCK_RECLAIM=writes=N or comments=N: somebody reopens and claims the issue
# after N writes, or just before comment read N is served.
WRITE = re.compile(r"gh (issue|pr) (edit|comment) ")
with open(calls_path, encoding="utf-8") as fh:
    logged = fh.read().splitlines()
seen = {
    "writes": sum(1 for line in logged[:-1] if WRITE.match(line)),
    "comments": sum(1 for line in logged if line.endswith("/comments")),
}
stop_after = os.environ.get("MOCK_STOP_AFTER_WRITES", "")
if stop_after and seen["writes"] >= int(stop_after):
    sys.exit(1)
reclaim_on, _, reclaim_n = os.environ.get("MOCK_RECLAIM", "").partition("=")
if reclaim_on and seen[reclaim_on] >= int(reclaim_n) and not state.get("reclaimed"):
    state["reclaimed"] = True
    for issue in state["issues"].values():
        first = issue["comments"][0]
        issue["state"] = "OPEN"
        issue["labels"].append({"name": "claim:gpt"})
        issue["assignees"].append({"login": "member"})
        issue["timeline"].append(
            {
                "event": "assigned",
                "created_at": "2026-12-20T00:00:00Z",
                "assignee": {"login": "member"},
            }
        )
        issue["comments"].append(
            dict(
                first,
                id=900,
                created_at="2026-12-20T00:00:05Z",
                updated_at="2026-12-20T00:00:05Z",
            )
        )
    save_state()


def flag_val(args, name):
    for i, tok in enumerate(args):
        if tok == name and i + 1 < len(args):
            return args[i + 1]
        if tok.startswith(name + "="):
            return tok.split("=", 1)[1]
    return None


def flag_vals(args, name):
    out = []
    for i, tok in enumerate(args):
        if tok == name and i + 1 < len(args):
            out.append(args[i + 1])
        elif tok.startswith(name + "="):
            out.append(tok.split("=", 1)[1])
    return out


def next_ts():
    seq = state.get("clock", 10) + 1
    state["clock"] = seq
    minute = (seq // 60) % 60
    second = seq % 60
    return f"2026-11-14T05:{minute:02d}:{second:02d}Z"


def select_fields(obj, fields_csv):
    if not fields_csv:
        return obj
    fields = [f.strip() for f in fields_csv.split(",") if f.strip()]
    return {k: obj.get(k) for k in fields}


if len(argv) >= 2 and argv[0] == "label" and argv[1] == "list":
    fields = flag_val(argv, "--json")
    labels = [{"name": n} for n in state["repo_labels"]]
    print(json.dumps([select_fields(x, fields) for x in labels]))
    sys.exit(0)

if len(argv) >= 2 and argv[0] == "issue" and argv[1] == "view":
    num = argv[2]
    issue = state["issues"].get(num)
    if not issue:
        sys.exit(1)
    fields = flag_val(argv, "--json")
    print(json.dumps(select_fields(issue, fields)))
    sys.exit(0)

if len(argv) >= 2 and argv[0] == "issue" and argv[1] == "edit":
    num = argv[2]
    issue = state["issues"].get(num)
    if not issue:
        sys.exit(1)
    for lbl in flag_vals(argv, "--add-label"):
        if fail_edit == f"add:issue:{num}:{lbl}":
            sys.exit(1)
        if no_stick == f"add:issue:{num}:{lbl}":
            continue
        if not any(x.lower() == lbl.lower() for x in state["repo_labels"]):
            sys.stderr.write(f"label '{lbl}' not found\n")
            sys.exit(1)
        if not any(x["name"].lower() == lbl.lower() for x in issue["labels"]):
            issue["labels"].append({"name": lbl})
            issue["timeline"].append(
                {"event": "labeled", "created_at": next_ts(), "label": {"name": lbl}}
            )
    for lbl in flag_vals(argv, "--remove-label"):
        if fail_edit == f"remove:issue:{num}:{lbl}":
            sys.exit(1)
        if no_stick == f"remove:issue:{num}:{lbl}":
            continue
        before = len(issue["labels"])
        issue["labels"] = [
            x for x in issue["labels"] if x["name"].lower() != lbl.lower()
        ]
        if len(issue["labels"]) != before:
            issue["timeline"].append(
                {"event": "unlabeled", "created_at": next_ts(), "label": {"name": lbl}}
            )
    for login in flag_vals(argv, "--add-assignee"):
        if not any(x["login"].lower() == login.lower() for x in issue["assignees"]):
            issue["assignees"].append({"login": login})
            issue["timeline"].append(
                {
                    "event": "assigned",
                    "created_at": next_ts(),
                    "assignee": {"login": login},
                }
            )
    for login in flag_vals(argv, "--remove-assignee"):
        before = len(issue["assignees"])
        issue["assignees"] = [
            x for x in issue["assignees"] if x["login"].lower() != login.lower()
        ]
        if len(issue["assignees"]) != before:
            issue["timeline"].append(
                {
                    "event": "unassigned",
                    "created_at": next_ts(),
                    "assignee": {"login": login},
                }
            )
    save_state()
    sys.exit(0)

if len(argv) >= 2 and argv[0] == "issue" and argv[1] == "comment":
    num = argv[2]
    issue = state["issues"].get(num)
    if not issue:
        sys.exit(1)
    body_file = flag_val(argv, "--body-file")
    body = flag_val(argv, "--body")
    if body_file == "-":
        body = sys.stdin.read()
    elif body_file:
        with open(body_file, "r", encoding="utf-8") as fh:
            body = fh.read()
    elif body is None:
        body = sys.stdin.read()
    cid = state.get("next_comment_id", 100)
    state["next_comment_id"] = cid + 1
    ts = next_ts()
    user = state["auth_login"]
    issue["comments"].append(
        {
            "id": cid,
            "created_at": ts,
            "updated_at": ts,
            "author_association": "OWNER",
            "user": {"login": user},
            "author": {"login": user},
            "body": body,
        }
    )
    save_state()
    print(f"https://github.com/evanharmon1/harmon-devkit/issues/{num}#issuecomment-{cid}")
    sys.exit(0)

if len(argv) >= 2 and argv[0] == "pr" and argv[1] == "list":
    head = flag_val(argv, "--head")
    fields = flag_val(argv, "--json")
    out = []
    for pr in state["prs"].values():
        if pr["state"] != "OPEN":
            continue
        if head and pr["headRefName"] != head:
            continue
        out.append(select_fields(pr, fields))
    print(json.dumps(out))
    sys.exit(0)

if len(argv) >= 2 and argv[0] == "pr" and argv[1] == "view":
    num = argv[2]
    pr = state["prs"].get(num)
    if not pr:
        sys.exit(1)
    fields = flag_val(argv, "--json")
    print(json.dumps(select_fields(pr, fields)))
    sys.exit(0)

if len(argv) >= 2 and argv[0] == "pr" and argv[1] == "edit":
    num = argv[2]
    pr = state["prs"].get(num)
    if not pr:
        sys.exit(1)
    for lbl in flag_vals(argv, "--add-label"):
        if fail_edit == f"add:pr:{num}:{lbl}":
            sys.exit(1)
        if no_stick == f"add:pr:{num}:{lbl}":
            continue
        if not any(x.lower() == lbl.lower() for x in state["repo_labels"]):
            sys.stderr.write(f"label '{lbl}' not found\n")
            sys.exit(1)
        if not any(x["name"].lower() == lbl.lower() for x in pr["labels"]):
            pr["labels"].append({"name": lbl})
        if inject_claim == f"add:pr:{num}:{lbl}":
            if not any(x["name"].lower() == "claim:claude" for x in pr["labels"]):
                pr["labels"].append({"name": "claim:claude"})
    for lbl in flag_vals(argv, "--remove-label"):
        if fail_edit == f"remove:pr:{num}:{lbl}":
            sys.exit(1)
        if no_stick == f"remove:pr:{num}:{lbl}":
            continue
        pr["labels"] = [
            x for x in pr["labels"] if x["name"].lower() != lbl.lower()
        ]
    save_state()
    sys.exit(0)

if len(argv) >= 2 and argv[0] == "api":
    slurp = "--slurp" in argv
    jq_expr = flag_val(argv, "--jq")
    endpoint = None
    for tok in argv[1:]:
        if tok.startswith("-"):
            continue
        if tok == jq_expr:
            continue
        endpoint = tok
        break
    if endpoint == "user":
        payload = {"login": state["auth_login"], "id": 37220977}
        if jq_expr == ".login":
            print(payload["login"])
        else:
            print(json.dumps(payload))
        sys.exit(0)
    m_comments = re.match(r"^repos/[^/]+/[^/]+/issues/(\d+)/comments", endpoint or "")
    if m_comments:
        issue = state["issues"][m_comments.group(1)]
        data = [issue["comments"]] if slurp else issue["comments"]
        print(json.dumps(data))
        sys.exit(0)
    m_timeline = re.match(r"^repos/[^/]+/[^/]+/issues/(\d+)/timeline", endpoint or "")
    if m_timeline:
        issue = state["issues"][m_timeline.group(1)]
        data = [issue["timeline"]] if slurp else issue["timeline"]
        print(json.dumps(data))
        sys.exit(0)
    m_issue = re.match(r"^repos/[^/]+/[^/]+/issues/(\d+)$", endpoint or "")
    if m_issue:
        raw = state["issues"][m_issue.group(1)]
        rest_issue = {
            "state": raw["state"].lower(),
            "labels": raw["labels"],
            "assignees": raw["assignees"],
        }
        print(json.dumps(rest_issue))
        sys.exit(0)

sys.stderr.write("unexpected mock gh invocation: " + " ".join(argv) + "\n")
sys.exit(1)
PYGH
chmod +x "$stub_bin/gh"

repo="evanharmon1/harmon-devkit"
head_sha="1111111111111111111111111111111111111111"
stale_sha="2222222222222222222222222222222222222222"

registry_file="$tmp/agent-registry.json"
cat >"$registry_file" <<'EOF'
{"families":[{"slug":"claude","legacy_claim_labels":["agent:claude-code"]}]}
EOF

init_fixture() {
    python3 - "$state_file" "$head_sha" <<'PY'
import json
import sys

state_path, head_sha = sys.argv[1], sys.argv[2]
state = {
    "auth_login": "evanharmon1",
    "clock": 10,
    "next_comment_id": 100,
    "repo_labels": [
        "claim:claude",
        "slated",
        "parked",
        "merge-ready",
        "stage:integration",
        "blocked",
        "feature",
    ],
    "issues": {
        "42": {
            "state": "OPEN",
            "labels": [{"name": "feature"}, {"name": "slated"}, {"name": "parked"}],
            "assignees": [],
            "comments": [],
            "timeline": [],
            "closedByPullRequestsReferences": [
                {
                    "number": 10,
                    "repository": {
                        "name": "harmon-devkit",
                        "owner": {"login": "evanharmon1"},
                    },
                },
                {
                    "number": 12,
                    "repository": {
                        "name": "harmon-devkit",
                        "owner": {"login": "evanharmon1"},
                    },
                },
                {
                    "number": 99,
                    "repository": {
                        "name": "other-repo",
                        "owner": {"login": "someone"},
                    },
                },
            ],
        }
    },
    "prs": {
        "10": {
            "number": 10,
            "state": "OPEN",
            "isDraft": True,
            "isCrossRepository": False,
            "headRefName": "42-other-closing",
            "headRefOid": head_sha,
            "labels": [{"name": "parked"}],
        },
        "11": {
            "number": 11,
            "state": "OPEN",
            "isDraft": True,
            "isCrossRepository": False,
            "headRefName": "42-feat",
            "headRefOid": head_sha,
            "labels": [{"name": "merge-ready"}],
        },
        "12": {
            "number": 12,
            "state": "CLOSED",
            "isDraft": True,
            "isCrossRepository": False,
            "headRefName": "42-old",
            "headRefOid": head_sha,
            "labels": [{"name": "blocked"}],
        },
        "13": {
            "number": 13,
            "state": "OPEN",
            "isDraft": True,
            "isCrossRepository": True,
            "headRefName": "42-feat",
            "headRefOid": head_sha,
            "labels": [{"name": "parked"}],
        },
    },
}
with open(state_path, "w", encoding="utf-8") as fh:
    json.dump(state, fh, indent=2)
PY
    : >"$calls_log"
}

write_claim_record() {
    local dest="$1" added_assignee="$2" added_label="$3"
    cat >"$dest" <<EOF
Claiming — starting implementation on branch 42-feat (session s-42).

Claim record (for \`/wrap\` — undo only what this claim added):
- harness: Claude Code
- model: claude-sonnet-5-5
- family: claude
- runtime environment: coder
- session: s-42
- assignee added by this claim: $added_assignee
- \`claim:\` label added by this claim: $added_label
- \`claim:\` model label added by this claim: n/a
- \`claim:\` label displaced by this claim: none
- assignee logins owned by this claim chain: evanharmon1
- \`claim:\` label owned by this claim chain: claim:claude
- \`claim:\` model label owned by this claim chain: n/a
- \`claim:\` label displaced by this claim chain: none
EOF
}

run_lc() {
    local rc=0
    PATH="$stub_bin:$PATH" \
        MOCK_GH_STATE="$state_file" \
        MOCK_GH_CALLS="$calls_log" \
        MOCK_NO_STICK="${MOCK_NO_STICK:-}" \
        MOCK_FAIL_EDIT="${MOCK_FAIL_EDIT:-}" \
        GH_REPO="" PR_NUMBER="" \
        "$asset" "$@" >"$tmp/stdout" 2>"$tmp/stderr" || rc=$?
    printf '%s' "$rc"
}

labels_of() {
    local kind="$1" num="$2"
    python3 - "$state_file" "$kind" "$num" <<'PY'
import json
import sys

with open(sys.argv[1], "r", encoding="utf-8") as fh:
    state = json.load(fh)
bucket = "issues" if sys.argv[2] == "issue" else "prs"
names = sorted(x["name"] for x in state[bucket][sys.argv[3]]["labels"])
print(",".join(names))
PY
}

set_pr_field() {
    local num="$1" field="$2" val_json="$3"
    python3 - "$state_file" "$num" "$field" "$val_json" <<'PY'
import json
import sys

path, num, field, raw = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
with open(path, "r", encoding="utf-8") as fh:
    state = json.load(fh)
state["prs"][num][field] = json.loads(raw)
with open(path, "w", encoding="utf-8") as fh:
    json.dump(state, fh, indent=2)
PY
}

echo "==> lifecycle-labels: CLI help, rules JSON, and slated boundary"
[ "$(run_lc --help)" = "0" ] || die "--help should exit 0"
[ "$(run_lc --rules-json)" = "0" ] || die "--rules-json should exit 0"
jq -e '.labels["slated"].managed == false and (.labels["parked"].add_events == ["park"])' "$tmp/stdout" >/dev/null ||
    die "--rules-json missing expected structure"
[ "$(run_lc slated --repo "$repo" --issue 42)" = "2" ] || die "slated event must exit 2"
grep -Fq "stays outside lifecycle-labels.sh" "$tmp/stderr" || die "slated error must explain boundary"
[ "$(run_lc unknown-event --repo "$repo" --issue 42)" = "2" ] || die "unknown event must exit 2"
ok "CLI usage, --rules-json, and slated exclusion"

echo "==> lifecycle-labels: claim + multi-PR discovery + never-coexist + idempotency"
init_fixture
claim_rec="$tmp/claim-1.md"
write_claim_record "$claim_rec" "yes" "claim:claude"

# F5 regression: claim refuses when any discoverable open delivery PR is non-draft, before any write
set_pr_field 11 isDraft 'false'
: >"$calls_log"
[ "$(run_lc claim --repo "$repo" --issue 42 --branch 42-feat \
    --record-file "$claim_rec" --claim-label claim:claude \
    --family claude --runtime-environment coder --registry-snapshot "$registry_file")" = "1" ] ||
    die "claim with promoted open delivery PR must exit 1"
grep -Fq "pr #11" "$tmp/stderr" ||
    die "claim refusal on promoted PR must name 'pr #11' (got: $(cat "$tmp/stderr"))"
[ "$(labels_of issue 42)" = "feature,parked,slated" ] ||
    die "refused claim must not mutate issue #42 labels (got $(labels_of issue 42))"
[ "$(labels_of pr 10)" = "parked" ] ||
    die "refused claim must not mutate PR #10 labels"
[ "$(labels_of pr 11)" = "merge-ready" ] ||
    die "refused claim must not mutate PR #11 labels"
if grep -Eq "gh (issue|pr) (edit|comment)" "$calls_log"; then
    die "refused claim must fail before any gh edit or comment write"
fi
set_pr_field 11 isDraft 'true'

# R2-4 regression: claim, resume, and fix-round with nonexistent or non-regular --record-file
# must refuse naming the file BEFORE removing parked/merge-ready on issue or PRs
missing_rec="$tmp/nonexistent-claim-record.md"
for bad_ev in claim resume fix-round; do
    : >"$calls_log"
    [ "$(run_lc "$bad_ev" --repo "$repo" --issue 42 --branch 42-feat \
        --record-file "$missing_rec" --claim-label claim:claude \
        --family claude --runtime-environment coder --registry-snapshot "$registry_file")" != "0" ] ||
        die "$bad_ev with nonexistent --record-file must fail non-zero"
    grep -Fq "$missing_rec" "$tmp/stderr" ||
        die "$bad_ev refusal on nonexistent --record-file must name '$missing_rec' (got: $(cat "$tmp/stderr"))"
    [ "$(labels_of issue 42)" = "feature,parked,slated" ] ||
        die "$bad_ev with nonexistent --record-file must leave issue #42 labels unchanged (got $(labels_of issue 42))"
    [ "$(labels_of pr 10)" = "parked" ] ||
        die "$bad_ev with nonexistent --record-file must leave PR #10 labels unchanged (got $(labels_of pr 10))"
    [ "$(labels_of pr 11)" = "merge-ready" ] ||
        die "$bad_ev with nonexistent --record-file must leave PR #11 labels unchanged (got $(labels_of pr 11))"
    if grep -Eq "gh (issue|pr) (edit|comment)" "$calls_log"; then
        die "$bad_ev with nonexistent --record-file must not issue any gh write"
    fi
done
# Also verify directory (non-regular file) and unreadable regular file --record-file refuse before any write
: >"$calls_log"
[ "$(run_lc resume --repo "$repo" --issue 42 --branch 42-feat \
    --record-file "$tmp" --claim-label claim:claude \
    --family claude --runtime-environment coder --registry-snapshot "$registry_file")" != "0" ] ||
    die "resume with directory --record-file must fail non-zero"
grep -Fq "$tmp" "$tmp/stderr" ||
    die "resume refusal on directory --record-file must name '$tmp'"
[ "$(labels_of issue 42)" = "feature,parked,slated" ] ||
    die "resume with directory --record-file must leave issue #42 labels unchanged"
if [ "$(id -u)" != "0" ]; then
    unreadable_rec="$tmp/unreadable-claim-record.md"
    write_claim_record "$unreadable_rec" "yes" "claim:claude"
    chmod 000 "$unreadable_rec"
    : >"$calls_log"
    [ "$(run_lc resume --repo "$repo" --issue 42 --branch 42-feat \
        --record-file "$unreadable_rec" --claim-label claim:claude \
        --family claude --runtime-environment coder --registry-snapshot "$registry_file")" != "0" ] ||
        die "resume with unreadable --record-file must fail non-zero"
    grep -Fq "$unreadable_rec" "$tmp/stderr" ||
        die "resume refusal on unreadable --record-file must name '$unreadable_rec'"
    [ "$(labels_of issue 42)" = "feature,parked,slated" ] ||
        die "resume with unreadable --record-file must leave issue #42 labels unchanged"
    chmod 600 "$unreadable_rec"
fi

[ "$(run_lc claim --repo "$repo" --issue 42 --branch 42-feat \
    --record-file "$claim_rec" --claim-label claim:claude \
    --family claude --runtime-environment coder --registry-snapshot "$registry_file")" = "0" ] ||
    die "claim failed: $(cat "$tmp/stderr")"
[ "$(labels_of issue 42)" = "claim:claude,feature,slated" ] ||
    die "claim should add claim:claude, keep slated/feature, and clear parked on issue #42 (got $(labels_of issue 42))"
[ "$(labels_of pr 10)" = "claim:claude" ] || die "claim should mirror claim:claude and clear conflicting parked on closing-linked PR #10 (got $(labels_of pr 10))"
[ "$(labels_of pr 11)" = "claim:claude" ] || die "claim should mirror claim:claude and clear conflicting merge-ready on --branch PR #11 (got $(labels_of pr 11))"
[ "$(labels_of pr 12)" = "blocked" ] || die "closed PR #12 must remain untouched during active transitions"
[ "$(labels_of pr 13)" = "parked" ] || die "cross-repository PR #13 must remain untouched"

# Repeat same claim call -> idempotent exit 0
[ "$(run_lc claim --repo "$repo" --issue 42 --branch 42-feat \
    --record-file "$claim_rec" --claim-label claim:claude \
    --family claude --runtime-environment coder --registry-snapshot "$registry_file")" = "0" ] ||
    die "repeated claim must be idempotent: $(cat "$tmp/stderr")"
ok "claim delegates to claim-transaction.sh, clears never-coexist labels, and is idempotent"

echo "==> lifecycle-labels: review-entry, sibling review-clear retention, and fix-round"
: >"$calls_log"
[ "$(run_lc review-entry --repo "$repo" --issue 42 --branch 42-feat)" = "0" ] ||
    die "review-entry failed: $(cat "$tmp/stderr")"
[ "$(labels_of issue 42)" = "claim:claude,feature,slated,stage:integration" ] ||
    die "review-entry must apply the integration stage"
# F7 regression: ensure label provisioning queries --limit 1000
grep -Fq "gh label list --repo $repo --limit 1000 --json name" "$calls_log" ||
    die "ensure_label_provisioned must query gh label list with --limit 1000 (calls: $(cat "$calls_log"))"
[ "$(labels_of issue 42)" = "claim:claude,feature,slated,stage:integration" ] ||
    die "review-entry should add stage:integration while retaining claim:claude and slated (got $(labels_of issue 42))"
[ "$(labels_of pr 10)" = "claim:claude,stage:integration" ] || die "review-entry must keep claim:claude and add stage:integration on closing-linked PR #10 (got $(labels_of pr 10))"
[ "$(labels_of pr 11)" = "claim:claude,stage:integration" ] || die "review-entry must keep claim:claude and add stage:integration on --branch Refs PR #11 (got $(labels_of pr 11))"

: >"$calls_log"
[ "$(run_lc review-entry --repo "$repo" --issue 42 --branch 42-feat)" = "0" ] ||
    die "repeated review-entry failed"
if grep -Eq "gh (issue|pr) edit" "$calls_log"; then
    die "idempotent review-entry repeat should not issue gh issue/pr edit"
fi

# Scoped review-clear on PR #11 retains issue stage:integration while PR #10 still owes review
[ "$(run_lc review-clear --repo "$repo" --issue 42 --pr 11 --branch 42-feat)" = "0" ] ||
    die "scoped review-clear failed: $(cat "$tmp/stderr")"
[ "$(labels_of pr 11)" = "claim:claude,stage:integration" ] || die "review-clear must retain PR #11 stage"
[ "$(labels_of pr 10)" = "claim:claude,stage:integration" ] || die "sibling PR #10 stage:integration and claim:claude must remain (got $(labels_of pr 10))"
[ "$(labels_of issue 42)" = "claim:claude,feature,slated,stage:integration" ] ||
    die "issue #42 stage:integration must be retained while PR #10 owes review"

# F4 regression: review-clear --branch (without --pr) scopes to --branch PR #11 only,
# preserving sibling closing-linked PR #10 on 42-other-closing and surfacing STAGE-INTEGRATION-RETAINED
set_pr_field 11 labels '[{"name":"claim:claude"},{"name":"stage:integration"}]'
[ "$(run_lc review-clear --repo "$repo" --issue 42 --branch 42-feat)" = "0" ] ||
    die "branch-scoped review-clear failed: $(cat "$tmp/stderr")"
[ "$(labels_of pr 11)" = "claim:claude,stage:integration" ] || die "branch-scoped review-clear must retain PR #11 stage"
[ "$(labels_of pr 10)" = "claim:claude,stage:integration" ] ||
    die "branch-scoped review-clear must NOT clear sibling closing-linked PR #10 on another branch"
[ "$(labels_of issue 42)" = "claim:claude,feature,slated,stage:integration" ] ||
    die "issue #42 stage:integration must stay while sibling PR #10 owes review"

# fix-round on PR #11 while sibling PR #10 still owes review must fail non-zero
[ "$(run_lc fix-round --repo "$repo" --issue 42 --pr 11 --branch 42-feat)" = "0" ] ||
    die "fix-round must allow a sibling integration stage"

# Truly unscoped review-clear (no --pr, no --branch) clears all closing-linked delivery PRs and the issue
[ "$(run_lc review-clear --repo "$repo" --issue 42)" = "0" ] ||
    die "unscoped review-clear failed: $(cat "$tmp/stderr")"
[ "$(labels_of pr 10)" = "claim:claude,stage:integration" ] || die "PR #10 stage must remain"
[ "$(labels_of pr 11)" = "claim:claude,stage:integration" ] || die "PR #11 stage must remain"
[ "$(labels_of issue 42)" = "claim:claude,feature,slated,stage:integration" ] ||
    die "issue stage must remain (got $(labels_of issue 42))"
[ "$(run_lc review-clear --repo "$repo" --issue 42)" = "0" ] ||
    die "repeated review-clear must be idempotent"

# Re-enter review and run fix-round with live claim
[ "$(run_lc review-entry --repo "$repo" --issue 42 --branch 42-feat)" = "0" ] || die "re-entry failed"
set_pr_field 10 labels '[{"name":"stage:integration"}]'
set_pr_field 11 labels '[{"name":"stage:integration"}]'
# Clear #10 first so branch-scoped fix-round on 42-feat has no review-owing sibling on another branch
[ "$(run_lc review-clear --repo "$repo" --issue 42 --pr 10)" = "0" ] || die "prep clear #10 failed"
[ "$(run_lc fix-round --repo "$repo" --issue 42 --branch 42-feat)" = "0" ] ||
    die "fix-round with live claim failed: $(cat "$tmp/stderr")"
[ "$(labels_of issue 42)" = "claim:claude,feature,slated,stage:integration" ] ||
    die "fix-round must retain claim and stage (got $(labels_of issue 42))"
[ "$(labels_of pr 11)" = "stage:integration" ] || die "fix-round must retain PR #11 stage"
[ "$(run_lc fix-round --repo "$repo" --issue 42 --branch 42-feat)" = "0" ] ||
    die "repeated fix-round must be idempotent"
ok "review-entry, review-clear (sibling-retained and full), and fix-round"

# Review pull-back approval is never implied by the event name: fix-round with a
# --record-file restores a released claim only when the caller passes
# --approve-review-pullback explicitly (the human's approval).
init_fixture
pull_rec="$tmp/claim-pullback.md"
write_claim_record "$pull_rec" "yes" "claim:claude"
[ "$(run_lc review-entry --repo "$repo" --issue 42 --branch 42-feat)" = "0" ] ||
    die "review-entry before pull-back test failed: $(cat "$tmp/stderr")"
before_pull="$(labels_of issue 42)"
case "$before_pull" in
*stage:integration*) ;;
*) die "pull-back fixture needs stage:integration live (got $before_pull)" ;;
esac
case "$before_pull" in
*claim:*) die "pull-back fixture must have no live claim (got $before_pull)" ;;
esac
[ "$(run_lc fix-round --repo "$repo" --issue 42 --branch 42-feat \
    --record-file "$pull_rec" --claim-label claim:claude \
    --family claude --runtime-environment coder --registry-snapshot "$registry_file")" = "0" ] ||
    die "fix-round must restore claim while retaining stage"
case "$(labels_of issue 42)" in
*claim:claude*stage:integration*) ;;
*) die "fix-round must retain integration stage with claim" ;;
esac
# Clear the sibling's review marker so the approved pull-back is not retained
[ "$(run_lc review-clear --repo "$repo" --issue 42 --pr 10)" = "0" ] || die "pull-back prep clear #10 failed"
[ "$(run_lc fix-round --repo "$repo" --issue 42 --branch 42-feat \
    --record-file "$pull_rec" --claim-label claim:claude --approve-review-pullback \
    --family claude --runtime-environment coder --registry-snapshot "$registry_file")" = "0" ] ||
    die "fix-round with explicit --approve-review-pullback must succeed: $(cat "$tmp/stderr")"
ok "fix-round never implies the human review pull-back approval"

echo "==> lifecycle-labels: park and unpark"
[ "$(run_lc review-entry --repo "$repo" --issue 42 --branch 42-feat)" = "0" ] || die "prep review-entry failed"
set_pr_field 11 isDraft 'false'
[ "$(run_lc park --repo "$repo" --issue 42 --branch 42-feat)" != "0" ] ||
    die "park must refuse non-draft PR"
set_pr_field 11 isDraft 'true'

[ "$(run_lc park --repo "$repo" --issue 42 --branch 42-feat)" = "0" ] ||
    die "park failed: $(cat "$tmp/stderr")"
[ "$(labels_of issue 42)" = "feature,parked,slated" ] ||
    die "park must release claim:claude, clear stage:integration, keep slated, and add parked (got $(labels_of issue 42))"
[ "$(labels_of pr 10)" = "parked" ] || die "park must set parked on PR #10 (got $(labels_of pr 10))"
[ "$(labels_of pr 11)" = "parked" ] || die "park must set parked on PR #11 (got $(labels_of pr 11))"

[ "$(run_lc park --repo "$repo" --issue 42 --branch 42-feat)" = "0" ] ||
    die "repeated park must be idempotent: $(cat "$tmp/stderr")"
[ "$(labels_of issue 42)" = "feature,parked,slated" ] || die "park repeat drifted issue labels"

[ "$(run_lc unpark --repo "$repo" --issue 42 --branch 42-feat)" = "0" ] ||
    die "unpark failed: $(cat "$tmp/stderr")"
[ "$(labels_of issue 42)" = "feature,slated" ] || die "unpark must remove parked on issue #42"
[ "$(labels_of pr 10)" = "" ] || die "unpark must remove parked on PR #10"
[ "$(labels_of pr 11)" = "" ] || die "unpark must remove parked on PR #11"
[ "$(run_lc unpark --repo "$repo" --issue 42 --branch 42-feat)" = "0" ] ||
    die "repeated unpark must be idempotent"
ok "park releases claim via release-claim.sh, enforces coexistence, and unpark clears cleanly"

echo "==> lifecycle-labels: promote requires passing current-head live-check result"
[ "$(run_lc park --repo "$repo" --issue 42 --branch 42-feat)" = "0" ] || die "re-park failed"

# Missing --check-result flag
[ "$(run_lc promote --repo "$repo" --issue 42 --branch 42-feat)" = "2" ] ||
    die "promote without --check-result must exit 2"

# Prepare non-draft PRs at current head so only the check-result / --head guards
# stand between promote and writing merge-ready (review-r1-5)
set_pr_field 10 isDraft 'false'
set_pr_field 11 isDraft 'false'

# Missing --check-result file on disk (review-r1-5)
: >"$calls_log"
[ "$(run_lc promote --repo "$repo" --issue 42 --branch 42-feat \
    --check-result "$tmp/nonexistent-gate.json")" = "1" ] ||
    die "promote with nonexistent --check-result file must exit 1"
[ "$(labels_of issue 42)" = "feature,parked,slated" ] ||
    die "promote with nonexistent --check-result file must not mutate issue labels"
[ "$(labels_of pr 10)" = "parked" ] ||
    die "promote with nonexistent --check-result file must not mutate PR #10 labels"
[ "$(labels_of pr 11)" = "parked" ] ||
    die "promote with nonexistent --check-result file must not mutate PR #11 labels"
if grep -Eq "gh (issue|pr) (edit|comment)" "$calls_log"; then
    die "promote with nonexistent --check-result file must not issue any gh write"
fi

# Malformed / failing verdict shapes (review-r1-5): wrong status, bad condition,
# non-40-hex head, and empty fingerprint — each must exit 1 with no label write
for case_spec in \
    "wrong-status:{\"status\":\"fail\",\"condition\":\"ready\",\"head\":\"$head_sha\",\"fingerprint\":\"fp-1\"}" \
    "bad-condition:{\"status\":\"pass\",\"condition\":\"parked\",\"head\":\"$head_sha\",\"fingerprint\":\"fp-1\"}" \
    "bad-head:{\"status\":\"pass\",\"condition\":\"ready\",\"head\":\"1234abcd\",\"fingerprint\":\"fp-1\"}" \
    "empty-fingerprint:{\"status\":\"pass\",\"condition\":\"ready\",\"head\":\"$head_sha\",\"fingerprint\":\"\"}"; do
    case_name="${case_spec%%:*}"
    case_json="${case_spec#*:}"
    bad_gate="$tmp/gate-$case_name.json"
    printf '%s\n' "$case_json" >"$bad_gate"
    : >"$calls_log"
    [ "$(run_lc promote --repo "$repo" --issue 42 --branch 42-feat --check-result "$bad_gate")" = "1" ] ||
        die "promote with $case_name check-result must exit 1"
    [ "$(labels_of issue 42)" = "feature,parked,slated" ] ||
        die "refused promote ($case_name) must not mutate issue labels"
    [ "$(labels_of pr 10)" = "parked" ] ||
        die "refused promote ($case_name) must not mutate PR #10 labels"
    [ "$(labels_of pr 11)" = "parked" ] ||
        die "refused promote ($case_name) must not mutate PR #11 labels"
    if grep -Eq "gh (issue|pr) (edit|comment)" "$calls_log"; then
        die "refused promote ($case_name) must not issue any gh write"
    fi
done

# --head mismatch with passing verdict (review-r1-5)
good_gate="$tmp/gate-pass.json"
printf '{"status":"pass","condition":"ready","head":"%s","fingerprint":"fp-1"}\n' "$head_sha" >"$good_gate"
: >"$calls_log"
[ "$(run_lc promote --repo "$repo" --issue 42 --branch 42-feat \
    --check-result "$good_gate" --head "$stale_sha")" = "1" ] ||
    die "promote with --head mismatching verdict must exit 1"
[ "$(labels_of issue 42)" = "feature,parked,slated" ] ||
    die "promote with --head mismatch must not mutate issue labels"
[ "$(labels_of pr 10)" = "parked" ] ||
    die "promote with --head mismatch must not mutate PR #10 labels"
[ "$(labels_of pr 11)" = "parked" ] ||
    die "promote with --head mismatch must not mutate PR #11 labels"
if grep -Eq "gh (issue|pr) (edit|comment)" "$calls_log"; then
    die "promote with --head mismatch must not issue any gh write"
fi

# Stale head check result against live PR head
stale_gate="$tmp/gate-stale.json"
printf '{"status":"pass","condition":"ready","head":"%s","fingerprint":"fp-1"}\n' "$stale_sha" >"$stale_gate"
: >"$calls_log"
[ "$(run_lc promote --repo "$repo" --issue 42 --branch 42-feat --check-result "$stale_gate")" = "1" ] ||
    die "promote with stale-head check result must exit 1"
[ "$(labels_of pr 11)" = "parked" ] || die "stale-head promote must not mutate PR #11"
if grep -Eq "gh (issue|pr) (edit|comment)" "$calls_log"; then
    die "stale-head promote must not issue any gh write"
fi

# Valid check result while PR is still draft -> refused
set_pr_field 10 isDraft 'true'
: >"$calls_log"
[ "$(run_lc promote --repo "$repo" --issue 42 --branch 42-feat --check-result "$good_gate")" = "1" ] ||
    die "promote on draft PR must exit 1"
if grep -Eq "gh (issue|pr) (edit|comment)" "$calls_log"; then
    die "draft promote refusal must not issue any gh write"
fi

# Promoted non-draft PRs at current head + passing live check -> adds merge-ready
set_pr_field 10 isDraft 'false'
set_pr_field 11 isDraft 'false'
[ "$(run_lc promote --repo "$repo" --issue 42 --branch 42-feat --check-result "$good_gate" --head "$head_sha")" = "0" ] ||
    die "promote with valid current-head check failed: $(cat "$tmp/stderr")"
[ "$(labels_of issue 42)" = "feature,merge-ready,slated" ] ||
    die "promote must replace parked with merge-ready on issue #42 (got $(labels_of issue 42))"
[ "$(labels_of pr 10)" = "merge-ready" ] || die "promote must set merge-ready on PR #10"
[ "$(labels_of pr 11)" = "merge-ready" ] || die "promote must set merge-ready on PR #11"

[ "$(run_lc promote --repo "$repo" --issue 42 --branch 42-feat --check-result "$good_gate")" = "0" ] ||
    die "repeated promote must be idempotent: $(cat "$tmp/stderr")"

# unpromote removes merge-ready cleanly
[ "$(run_lc unpromote --repo "$repo" --issue 42 --branch 42-feat)" = "0" ] ||
    die "unpromote failed: $(cat "$tmp/stderr")"
[ "$(labels_of issue 42)" = "feature,slated" ] || die "unpromote must remove merge-ready on issue #42"
[ "$(labels_of pr 10)" = "" ] || die "unpromote must remove merge-ready on PR #10"
[ "$(labels_of pr 11)" = "" ] || die "unpromote must remove merge-ready on PR #11"
[ "$(run_lc unpromote --repo "$repo" --issue 42 --branch 42-feat)" = "0" ] ||
    die "repeated unpromote must be idempotent"
ok "promote enforces live-check + non-draft current head, and unpromote clears merge-ready"

echo "==> lifecycle-labels: resume, block, unblock, and terminal close"
# Resume refuses while PRs are still non-draft
claim_rec2="$tmp/claim-2.md"
write_claim_record "$claim_rec2" "yes" "claim:claude"
[ "$(run_lc resume --repo "$repo" --issue 42 --branch 42-feat \
    --record-file "$claim_rec2" --claim-label claim:claude \
    --family claude --runtime-environment coder --registry-snapshot "$registry_file")" = "1" ] ||
    die "resume must refuse non-draft PRs"

# Return PRs to draft and put stale parked/merge-ready to prove resume clears both and restores claim
set_pr_field 10 isDraft 'true'
set_pr_field 11 isDraft 'true'
set_pr_field 10 labels '[{"name":"parked"}]'
set_pr_field 11 labels '[{"name":"merge-ready"}]'
[ "$(run_lc resume --repo "$repo" --issue 42 --branch 42-feat \
    --record-file "$claim_rec2" --claim-label claim:claude \
    --family claude --runtime-environment coder --registry-snapshot "$registry_file")" = "0" ] ||
    die "resume failed: $(cat "$tmp/stderr")"
[ "$(labels_of issue 42)" = "claim:claude,feature,slated" ] ||
    die "resume must restore claim:claude on issue #42 (got $(labels_of issue 42))"
[ "$(labels_of pr 10)" = "claim:claude" ] || die "resume must restore claim:claude and clear parked on PR #10 (got $(labels_of pr 10))"
[ "$(labels_of pr 11)" = "claim:claude" ] || die "resume must restore claim:claude and clear merge-ready on PR #11 (got $(labels_of pr 11))"
[ "$(run_lc resume --repo "$repo" --issue 42 --branch 42-feat)" = "0" ] ||
    die "repeated resume with live claim must be idempotent"

# block and unblock across issue + open delivery PRs
[ "$(run_lc block --repo "$repo" --issue 42 --branch 42-feat)" = "0" ] ||
    die "block failed: $(cat "$tmp/stderr")"
[ "$(labels_of issue 42)" = "blocked,claim:claude,feature,slated" ] ||
    die "block must add blocked on issue #42 (got $(labels_of issue 42))"
[ "$(labels_of pr 10)" = "blocked,claim:claude" ] || die "block must add blocked alongside claim:claude on PR #10 (got $(labels_of pr 10))"
[ "$(labels_of pr 11)" = "blocked,claim:claude" ] || die "block must add blocked alongside claim:claude on PR #11 (got $(labels_of pr 11))"
[ "$(run_lc block --repo "$repo" --issue 42 --branch 42-feat)" = "0" ] ||
    die "repeated block must be idempotent"

[ "$(run_lc unblock --repo "$repo" --issue 42 --branch 42-feat)" = "0" ] ||
    die "unblock failed: $(cat "$tmp/stderr")"
[ "$(labels_of issue 42)" = "claim:claude,feature,slated" ] || die "unblock must clear blocked on issue #42"
[ "$(labels_of pr 10)" = "claim:claude" ] || die "unblock must clear blocked and preserve claim:claude on PR #10 (got $(labels_of pr 10))"
[ "$(labels_of pr 11)" = "claim:claude" ] || die "unblock must clear blocked and preserve claim:claude on PR #11 (got $(labels_of pr 11))"
[ "$(run_lc unblock --repo "$repo" --issue 42 --branch 42-feat)" = "0" ] ||
    die "repeated unblock must be idempotent"

# Terminal close also cleans stale merge-ready off a merged closing-linked PR (#1951 omator#2462 regression)
set_pr_field 10 state '"MERGED"'
set_pr_field 10 labels '[{"name":"merge-ready"}]'
set_pr_field 11 labels '[{"name":"stage:integration"},{"name":"blocked"}]'
[ "$(run_lc close --repo "$repo" --issue 42 --branch 42-feat)" = "0" ] ||
    die "close failed: $(cat "$tmp/stderr")"
[ "$(labels_of issue 42)" = "feature,slated" ] ||
    die "close must clear claim and lifecycle state labels while preserving slated/feature (got $(labels_of issue 42))"
[ "$(labels_of pr 10)" = "" ] || die "close must clear stale merge-ready from merged closing-linked PR #10"
[ "$(labels_of pr 11)" = "" ] || die "close must clear lifecycle state labels from open PR #11"
[ "$(run_lc close --repo "$repo" --issue 42 --branch 42-feat)" = "0" ] ||
    die "repeated close must be idempotent: $(cat "$tmp/stderr")"

# Zero-open-delivery-PR refusals for review-entry, fix-round, park, and promote (review-r1-5)
init_fixture
set_pr_field 10 state '"CLOSED"'
set_pr_field 11 state '"CLOSED"'
claim_rec_zero="$tmp/claim-zero-open.md"
write_claim_record "$claim_rec_zero" "yes" "claim:claude"
[ "$(run_lc claim --repo "$repo" --issue 42 --branch 42-feat \
    --record-file "$claim_rec_zero" --claim-label claim:claude \
    --family claude --runtime-environment coder --registry-snapshot "$registry_file")" = "0" ] ||
    die "claim with zero open PRs failed: $(cat "$tmp/stderr")"
for zero_ev in review-entry fix-round park; do
    : >"$calls_log"
    [ "$(run_lc "$zero_ev" --repo "$repo" --issue 42 --branch 42-feat)" = "1" ] ||
        die "$zero_ev with zero open delivery PRs must exit 1"
    [ "$(labels_of issue 42)" = "claim:claude,feature,slated" ] ||
        die "$zero_ev with zero open PRs must leave issue #42 labels unchanged (got $(labels_of issue 42))"
    if grep -Eq "gh (issue|pr) (edit|comment)" "$calls_log"; then
        die "$zero_ev with zero open PRs must not issue any gh write"
    fi
done
: >"$calls_log"
[ "$(run_lc promote --repo "$repo" --issue 42 --branch 42-feat --check-result "$good_gate")" = "1" ] ||
    die "promote with zero open delivery PRs must exit 1"
[ "$(labels_of issue 42)" = "claim:claude,feature,slated" ] ||
    die "promote with zero open PRs must leave issue #42 labels unchanged"
if grep -Eq "gh (issue|pr) (edit|comment)" "$calls_log"; then
    die "promote with zero open PRs must not issue any gh write"
fi

# review-r1-3: close --pr with an open sibling on OPEN vs CLOSED issue
# 1) OPEN issue: close --pr 10 with open sibling PR #11 retains claim, assignee, and issue/sibling labels
init_fixture
set_pr_field 10 labels '[]'
set_pr_field 11 labels '[]'
claim_rec_sib="$tmp/claim-sib.md"
write_claim_record "$claim_rec_sib" "yes" "claim:claude"
[ "$(run_lc claim --repo "$repo" --issue 42 --branch 42-feat \
    --record-file "$claim_rec_sib" --claim-label claim:claude \
    --family claude --runtime-environment coder --registry-snapshot "$registry_file")" = "0" ] ||
    die "claim before sibling close test failed: $(cat "$tmp/stderr")"
[ "$(run_lc review-entry --repo "$repo" --issue 42 --branch 42-feat)" = "0" ] ||
    die "review-entry before sibling close test failed: $(cat "$tmp/stderr")"
[ "$(run_lc block --repo "$repo" --issue 42 --branch 42-feat)" = "0" ] ||
    die "block before sibling close test failed: $(cat "$tmp/stderr")"
set_pr_field 10 state '"CLOSED"'
set_pr_field 10 labels '[{"name":"stage:integration"},{"name":"blocked"}]'
[ "$(run_lc close --repo "$repo" --issue 42 --pr 10 --branch 42-feat)" = "0" ] ||
    die "close --pr 10 on OPEN issue with open sibling failed: $(cat "$tmp/stderr")"
grep -Fxq "STAGE-INTEGRATION-RETAINED" "$tmp/stdout" ||
    die "close --pr 10 on OPEN issue must emit STAGE-INTEGRATION-RETAINED when PR #11 owes review"
[ "$(labels_of pr 10)" = "" ] ||
    die "close --pr 10 on OPEN issue must clear ended PR #10 labels (got $(labels_of pr 10))"
[ "$(labels_of pr 11)" = "blocked,claim:claude,stage:integration" ] ||
    die "close --pr 10 on OPEN issue must preserve open sibling PR #11 labels (got $(labels_of pr 11))"
[ "$(labels_of issue 42)" = "blocked,claim:claude,feature,slated,stage:integration" ] ||
    die "close --pr 10 on OPEN issue must retain claim and issue labels owned by open sibling (got $(labels_of issue 42))"
python3 - "$state_file" <<'PY' || die "OPEN issue assignee must remain evanharmon1"
import json
import sys

with open(sys.argv[1], "r", encoding="utf-8") as fh:
    state = json.load(fh)
assignees = [a["login"] for a in state["issues"]["42"]["assignees"]]
assert assignees == ["evanharmon1"], f"expected ['evanharmon1'], got {assignees}"
PY

# 2) CLOSED issue (review-r1-3): close --pr 10 with open sibling PR #11 MUST release claim + assignee
# and clear the closed issue's lifecycle labels (while delegating stage:integration retention to clear-stage:integration.sh)
set_pr_field 10 state '"MERGED"'
set_pr_field 10 labels '[{"name":"merge-ready"},{"name":"stage:integration"}]'
set_pr_field 11 labels '[{"name":"blocked"}]'
python3 - "$state_file" <<'PY'
import json
import sys

with open(sys.argv[1], "r", encoding="utf-8") as fh:
    state = json.load(fh)
state["issues"]["42"]["state"] = "CLOSED"
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    json.dump(state, fh, indent=2)
PY
[ "$(run_lc close --repo "$repo" --issue 42 --pr 10 --branch 42-feat)" = "0" ] ||
    die "close --pr 10 on CLOSED issue with open sibling failed: $(cat "$tmp/stderr")"
[ "$(labels_of issue 42)" = "feature,slated" ] ||
    die "close --pr 10 on CLOSED issue must release claim:claude and clear issue lifecycle labels (got $(labels_of issue 42))"
[ "$(labels_of pr 10)" = "" ] ||
    die "close --pr 10 on CLOSED issue must clear merged PR #10 labels (got $(labels_of pr 10))"
python3 - "$state_file" <<'PY' || die "CLOSED issue assignee must be released"
import json
import sys

with open(sys.argv[1], "r", encoding="utf-8") as fh:
    state = json.load(fh)
assignees = [a["login"] for a in state["issues"]["42"]["assignees"]]
assert assignees == [], f"expected [], got {assignees}"
PY

# Also verify CLOSED issue with open sibling that STILL carries stage:integration delegates retention to clear-stage:integration.sh
python3 - "$state_file" <<'PY'
import json
import sys

with open(sys.argv[1], "r", encoding="utf-8") as fh:
    state = json.load(fh)
state["issues"]["42"]["labels"].extend([{"name": "blocked"}, {"name": "stage:integration"}])
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    json.dump(state, fh, indent=2)
PY
set_pr_field 10 labels '[{"name":"stage:integration"}]'
set_pr_field 11 labels '[{"name":"stage:integration"}]'
[ "$(run_lc close --repo "$repo" --issue 42 --pr 10 --branch 42-feat)" = "0" ] ||
    die "close --pr 10 on CLOSED issue with review-owing sibling failed: $(cat "$tmp/stderr")"
grep -Fxq "STAGE-INTEGRATION-RETAINED" "$tmp/stdout" ||
    die "close --pr 10 on CLOSED issue must still delegate stage:integration retention to clear-stage:integration.sh"
[ "$(labels_of issue 42)" = "feature,slated,stage:integration" ] ||
    die "close --pr 10 on CLOSED issue must clear blocked while retaining delegated stage:integration (got $(labels_of issue 42))"

ok "resume, block, unblock, and terminal close (including merged PR, zero-open-PR, and sibling close)"

echo "==> lifecycle-labels: non-sticking writes fail closed naming object and label"
init_fixture
set_pr_field 10 labels '[]'
set_pr_field 11 labels '[]'
python3 - "$state_file" <<'PY'
import json
import sys

with open(sys.argv[1], "r", encoding="utf-8") as fh:
    state = json.load(fh)
state["issues"]["42"]["labels"] = [{"name": "feature"}]
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    json.dump(state, fh, indent=2)
PY

# Silently non-sticking add on PR #11
[ "$(MOCK_NO_STICK="add:pr:11:parked" run_lc park --repo "$repo" --issue 42 --branch 42-feat)" = "1" ] ||
    die "non-sticking PR add must exit 1"
grep -Fq "pr #11" "$tmp/stderr" || die "stderr must name 'pr #11' (got: $(cat "$tmp/stderr"))"
grep -Fq "parked" "$tmp/stderr" || die "stderr must name 'parked' (got: $(cat "$tmp/stderr"))"

# Silently non-sticking add on issue #42
[ "$(MOCK_NO_STICK="add:issue:42:stage:integration" run_lc review-entry --repo "$repo" --issue 42 --branch 42-feat)" = "1" ] ||
    die "non-sticking issue add must exit 1"
grep -Fq "issue #42" "$tmp/stderr" || die "stderr must name 'issue #42' (got: $(cat "$tmp/stderr"))"
grep -Fq "stage:integration" "$tmp/stderr" || die "stderr must name 'stage:integration' (got: $(cat "$tmp/stderr"))"

# Silently non-sticking remove on PR #10
set_pr_field 10 labels '[{"name":"merge-ready"}]'
[ "$(MOCK_NO_STICK="remove:pr:10:merge-ready" run_lc unpromote --repo "$repo" --issue 42 --branch 42-feat)" = "1" ] ||
    die "non-sticking PR remove must exit 1"
grep -Fq "pr #10" "$tmp/stderr" || die "stderr must name 'pr #10' (got: $(cat "$tmp/stderr"))"
grep -Fq "merge-ready" "$tmp/stderr" || die "stderr must name 'merge-ready' (got: $(cat "$tmp/stderr"))"

# Direct gh edit failure also names object and label
[ "$(MOCK_FAIL_EDIT="add:pr:10:blocked" run_lc block --repo "$repo" --issue 42 --branch 42-feat)" = "1" ] ||
    die "direct gh edit failure must exit 1"
grep -Fq "pr #10" "$tmp/stderr" || die "stderr must name 'pr #10'"
grep -Fq "blocked" "$tmp/stderr" || die "stderr must name 'blocked'"

# Unprovisioned label fails closed naming object and label without creating labels
python3 - "$state_file" <<'PY'
import json
import sys

with open(sys.argv[1], "r", encoding="utf-8") as fh:
    state = json.load(fh)
state["repo_labels"] = ["feature"]
state["issues"]["42"]["labels"] = [{"name": "feature"}]
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    json.dump(state, fh, indent=2)
PY
set_pr_field 10 labels '[]'
set_pr_field 11 labels '[]'
: >"$calls_log"
[ "$(run_lc block --repo "$repo" --issue 42 --branch 42-feat)" = "1" ] ||
    die "unprovisioned label must exit 1"
grep -Fq "issue #42" "$tmp/stderr" || die "unprovisioned stderr must name 'issue #42'"
grep -Fq "blocked" "$tmp/stderr" || die "unprovisioned stderr must name 'blocked'"
if grep -Eq "gh (issue|pr) edit" "$calls_log"; then
    die "unprovisioned label preflight must fail before any gh issue/pr edit"
fi
ok "non-sticking, failing, and unprovisioned writes exit non-zero naming object and label"

echo "==> lifecycle-labels: R2-5 park/promote require --branch, branchless close, and F6 retry proof"
init_fixture
set_pr_field 10 labels '[]'
set_pr_field 11 labels '[]'

# --idempotency-key without --branch on close is a usage error naming --branch
[ "$(run_lc close --repo "$repo" --issue 42 \
    --idempotency-key 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef)" = "2" ] ||
    die "--idempotency-key without --branch must exit 2"
grep -Fq -- "--branch" "$tmp/stderr" ||
    die "--idempotency-key without --branch must name --branch"

# Claim on 42-other-closing; park and promote WITHOUT --branch must refuse with exit 2 and no gh write
claim_rec_nobr="$tmp/claim-nobr-1.md"
cat >"$claim_rec_nobr" <<'EOF'
Claiming — starting implementation on branch 42-other-closing (session s-nobr).

Claim record (for `/wrap` — undo only what this claim added):
- harness: Claude Code
- model: claude-sonnet-5-5
- family: claude
- runtime environment: coder
- session: s-nobr
- assignee added by this claim: yes
- `claim:` label added by this claim: claim:claude
- `claim:` model label added by this claim: n/a
- `claim:` label displaced by this claim: none
- assignee logins owned by this claim chain: evanharmon1
- `claim:` label owned by this claim chain: claim:claude
- `claim:` model label owned by this claim chain: n/a
- `claim:` label displaced by this claim chain: none
EOF
[ "$(run_lc claim --repo "$repo" --issue 42 \
    --record-file "$claim_rec_nobr" --claim-label claim:claude \
    --family claude --runtime-environment coder --registry-snapshot "$registry_file")" = "0" ] ||
    die "claim without --branch failed: $(cat "$tmp/stderr")"

: >"$calls_log"
[ "$(run_lc park --repo "$repo" --issue 42)" = "2" ] ||
    die "park without --branch must exit 2 (got stderr: $(cat "$tmp/stderr"))"
grep -Fq -- "--branch" "$tmp/stderr" ||
    die "park without --branch must name --branch"
[ "$(labels_of issue 42)" = "claim:claude,feature,slated" ] ||
    die "refused branchless park must leave issue #42 labels unchanged (got $(labels_of issue 42))"
[ "$(labels_of pr 10)" = "claim:claude" ] ||
    die "refused branchless park must leave PR #10 labels unchanged (got $(labels_of pr 10))"
if [ -s "$calls_log" ]; then
    die "park without --branch must refuse before any gh read or write (calls: $(cat "$calls_log"))"
fi

set_pr_field 10 isDraft 'false'
: >"$calls_log"
[ "$(run_lc promote --repo "$repo" --issue 42 --check-result "$good_gate")" = "2" ] ||
    die "promote without --branch must exit 2 (got stderr: $(cat "$tmp/stderr"))"
grep -Fq -- "--branch" "$tmp/stderr" ||
    die "promote without --branch must name --branch"
[ "$(labels_of issue 42)" = "claim:claude,feature,slated" ] ||
    die "refused branchless promote must leave issue #42 labels unchanged (got $(labels_of issue 42))"
[ "$(labels_of pr 10)" = "claim:claude" ] ||
    die "refused branchless promote must leave PR #10 labels unchanged (got $(labels_of pr 10))"
if [ -s "$calls_log" ]; then
    die "promote without --branch must refuse before any gh read or write (calls: $(cat "$calls_log"))"
fi

# --help documents that --branch is required for park and promote
[ "$(run_lc --help)" = "0" ] || die "--help should exit 0"
grep -Fq "required for park and promote" "$tmp/stdout" ||
    die "--help must state that --branch is required for park and promote"

# Return PR #10 to draft and run terminal close WITHOUT --branch (still supported + idempotent)
set_pr_field 10 isDraft 'true'
[ "$(run_lc close --repo "$repo" --issue 42)" = "0" ] ||
    die "close without --branch failed: $(cat "$tmp/stderr")"
[ "$(labels_of issue 42)" = "feature,slated" ] ||
    die "close without --branch must clear claim and lifecycle labels (got $(labels_of issue 42))"
[ "$(labels_of pr 10)" = "" ] || die "close without --branch must clear PR #10"
[ "$(labels_of pr 12)" = "" ] || die "close without --branch must clear stale blocked on closed PR #12"
[ "$(run_lc close --repo "$repo" --issue 42)" = "0" ] ||
    die "repeated close without --branch must be idempotent: $(cat "$tmp/stderr")"

# Closed delivery discovery must include stage/activity-only labels, without
# relying on parked/merge-ready/stage:integration/blocked to select the target.
for terminal_state in CLOSED MERGED; do
    set_pr_field 10 state "\"$terminal_state\""
    set_pr_field 10 labels '[{"name":"stage:integration"},{"name":"fixing"},{"name":"verifying"}]'
    [ "$(run_lc close --repo "$repo" --issue 42)" = "0" ] ||
        die "close stage/activity-only $terminal_state delivery failed: $(cat "$tmp/stderr")"
    [ "$(labels_of pr 10)" = "" ] || die "close must discover and clean stage/activity-only $terminal_state PR"
done
ok "close without --pr discovers closed and merged deliveries carrying only stage/activity labels"

# F6 regression: partial release (claim released with caller --reason, later PR edit fails)
# records key=<eff_key> in release comment so retry proves completion via release-claim.sh
init_fixture
set_pr_field 10 labels '[]'
set_pr_field 11 labels '[]'
claim_rec_retry="$tmp/claim-retry.md"
write_claim_record "$claim_rec_retry" "yes" "claim:claude"
[ "$(run_lc claim --repo "$repo" --issue 42 --branch 42-feat \
    --record-file "$claim_rec_retry" --claim-label claim:claude \
    --family claude --runtime-environment coder --registry-snapshot "$registry_file")" = "0" ] ||
    die "claim before partial-release test failed: $(cat "$tmp/stderr")"
[ "$(MOCK_FAIL_EDIT="add:pr:11:parked" run_lc park --repo "$repo" --issue 42 --branch 42-feat \
    --reason "custom handoff park reason")" = "1" ] ||
    die "partial park (failing on PR #11) must exit 1"
# Verify claim was already released and release comment carries key=<sha256>
python3 - "$state_file" <<'PY' || die "release comment with custom --reason must carry key=<64-hex>"
import json
import re
import sys

with open(sys.argv[1], "r", encoding="utf-8") as fh:
    state = json.load(fh)
comments = state["issues"]["42"]["comments"]
rel = [c["body"] for c in comments if c["body"].startswith("Claim released —")]
assert len(rel) == 1, f"expected 1 release comment, got {len(rel)}"
assert "custom handoff park reason" in rel[0], "missing caller reason"
assert re.search(r"key=[0-9a-f]{64}", rel[0]), f"missing key=<sha256> in: {rel[0]}"
PY
# Re-run without MOCK_FAIL_EDIT: must complete cleanly via release-claim.sh idempotent retry
[ "$(run_lc park --repo "$repo" --issue 42 --branch 42-feat \
    --reason "custom handoff park reason")" = "0" ] ||
    die "retry after partial park failed: $(cat "$tmp/stderr")"
[ "$(labels_of issue 42)" = "feature,parked,slated" ] ||
    die "retried park must finish setting parked on issue #42 (got $(labels_of issue 42))"
[ "$(labels_of pr 10)" = "parked" ] || die "retried park must set parked on PR #10"
[ "$(labels_of pr 11)" = "parked" ] || die "retried park must set parked on PR #11"

# Negative control for F6: if the release comment came from another caller (no matching key=),
# keyed park --branch must NOT swallow release-claim.sh's exit-3 refusal
python3 - "$state_file" <<'PY'
import json
import re
import sys

with open(sys.argv[1], "r", encoding="utf-8") as fh:
    state = json.load(fh)
for c in state["issues"]["42"]["comments"]:
    if c["body"].startswith("Claim released —"):
        c["body"] = re.sub(r"key=[0-9a-f]{64}", "key=" + ("0" * 64), c["body"])
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    json.dump(state, fh, indent=2)
PY
[ "$(run_lc park --repo "$repo" --issue 42 --branch 42-feat \
    --reason "custom handoff park reason")" = "1" ] ||
    die "keyed park must fail closed when prior release comment lacks matching key=<eff_key>"
ok "park/promote require --branch, branchless close works, and partial-release key=<eff_key> retry proof"

echo "==> #1971: --pr scopes unpromote and park preconditions/mutations to that PR only"
init_fixture
set_pr_field 10 labels '[{"name":"merge-ready"}]'
set_pr_field 11 labels '[{"name":"merge-ready"}]'
python3 - "$state_file" <<'PY'
import json
import sys
with open(sys.argv[1], "r", encoding="utf-8") as fh:
    state = json.load(fh)
state["issues"]["42"]["labels"] = [{"name": "feature"}, {"name": "merge-ready"}, {"name": "slated"}]
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    json.dump(state, fh, indent=2)
PY
[ "$(run_lc unpromote --repo "$repo" --issue 42 --pr 10)" = "0" ] ||
    die "unpromote --pr 10 failed: $(cat "$tmp/stderr")"
[ "$(labels_of issue 42)" = "feature,slated" ] ||
    die "unpromote --pr 10 must clear merge-ready from issue #42 (got $(labels_of issue 42))"
[ "$(labels_of pr 10)" = "" ] ||
    die "unpromote --pr 10 must clear merge-ready from PR #10 (got $(labels_of pr 10))"
[ "$(labels_of pr 11)" = "merge-ready" ] ||
    die "unpromote --pr 10 must preserve merge-ready on sibling PR #11 (got $(labels_of pr 11))"

set_pr_field 10 isDraft 'true'
set_pr_field 11 isDraft 'false'
[ "$(run_lc park --repo "$repo" --issue 42 --pr 10 --branch 42-feat)" = "0" ] ||
    die "park --pr 10 must ignore non-draft sibling PR #11: $(cat "$tmp/stderr")"
[ "$(labels_of pr 10)" = "parked" ] || die "park --pr 10 must apply parked to PR #10"
[ "$(labels_of pr 11)" = "merge-ready" ] || die "park --pr 10 must not mutate sibling PR #11"
ok "--pr scoping isolates unpromote and park preconditions/mutations from sibling PRs"

echo "==> #1975: cross-writer idempotency between lifecycle-labels.sh and plan-revise handoff key"
init_fixture
claim_rec="$tmp/claim-1975.md"
write_claim_record "$claim_rec" "yes" "claim:claude"
[ "$(run_lc claim --repo "$repo" --issue 42 --branch 42-feat \
    --record-file "$claim_rec" --claim-label claim:claude --model-label none \
    --family claude --runtime-environment coder --registry-snapshot "$registry_file")" = "0" ] ||
    die "claim setup failed for #1975: $(cat "$tmp/stderr")"
[ "$(labels_of pr 10)" = "claim:claude" ] || die "claim setup should mirror onto open PR #10 (got $(labels_of pr 10))"
[ "$(labels_of pr 11)" = "claim:claude" ] || die "claim setup should mirror onto open PR #11 (got $(labels_of pr 11))"

plan_key="$(node -e 'const c=require("node:crypto");process.stdout.write(c.createHash("sha256").update(JSON.stringify({repo:"evanharmon1/harmon-devkit",issue:42,branch:"42-feat"})).digest("hex"))')"
release_sh="$(dirname "$asset")/release-claim.sh"

# Direction 1: lifecycle-labels park releases first -> plan-revise key retry is a 0-write exit 0
[ "$(run_lc park --repo "$repo" --issue 42 --branch 42-feat)" = "0" ] ||
    die "lifecycle-labels park failed: $(cat "$tmp/stderr")"
[ "$(labels_of issue 42)" = "feature,parked,slated" ] || die "issue #42 must have parked only"
[ "$(labels_of pr 10)" = "parked" ] || die "PR #10 must lose claim:claude and gain parked"
[ "$(labels_of pr 11)" = "parked" ] || die "PR #11 must lose claim:claude and gain parked"
: >"$calls_log"
rc_retry=0
PATH="$stub_bin:$PATH" MOCK_GH_STATE="$state_file" MOCK_GH_CALLS="$calls_log" \
    "$release_sh" --repo "$repo" --issue 42 --branch 42-feat --pr 10 \
    --idempotency-key "$plan_key" --reason "plan-revise handoff PR #10 branch 42-feat key=$plan_key; h" \
    >"$tmp/stdout" 2>"$tmp/stderr" || rc_retry=$?
[ "$rc_retry" = "0" ] || die "plan-revise key retry after lifecycle-labels park must exit 0 (got $rc_retry): $(cat "$tmp/stderr")"
if grep -Eq "gh (issue|pr) (edit|comment)" "$calls_log"; then
    die "plan-revise retry after lifecycle-labels release must make zero writes"
fi

# Direction 2: plan-revise release runs first -> lifecycle-labels park/promote/close sees already released
init_fixture
write_claim_record "$claim_rec" "yes" "claim:claude"
[ "$(run_lc claim --repo "$repo" --issue 42 --branch 42-feat \
    --record-file "$claim_rec" --claim-label claim:claude --model-label none \
    --family claude --runtime-environment coder --registry-snapshot "$registry_file")" = "0" ] ||
    die "claim setup 2 failed: $(cat "$tmp/stderr")"
rc_plan_rel=0
PATH="$stub_bin:$PATH" MOCK_GH_STATE="$state_file" MOCK_GH_CALLS="$calls_log" \
    "$release_sh" --repo "$repo" --issue 42 --branch 42-feat --pr 10 \
    --idempotency-key "$plan_key" --reason "plan-revise handoff PR #10 branch 42-feat key=$plan_key; h" \
    >"$tmp/stdout" 2>"$tmp/stderr" || rc_plan_rel=$?
[ "$rc_plan_rel" = "0" ] || die "plan-revise release failed: $(cat "$tmp/stderr")"
[ "$(run_lc park --repo "$repo" --issue 42 --pr 10 --branch 42-feat)" = "0" ] ||
    die "lifecycle-labels park after plan-revise release must exit 0: $(cat "$tmp/stderr")"
[ "$(labels_of issue 42)" = "feature,parked,slated" ] || die "park must apply parked after prior plan-revise release"
[ "$(labels_of pr 10)" = "parked" ] || die "PR #10 must get parked after prior plan-revise release"

# Direction 3: partial plan-revise release (fails on PR #10 label removal) completed by lifecycle-labels park retry
init_fixture
write_claim_record "$claim_rec" "yes" "claim:claude"
[ "$(run_lc claim --repo "$repo" --issue 42 --branch 42-feat \
    --record-file "$claim_rec" --claim-label claim:claude --model-label none \
    --family claude --runtime-environment coder --registry-snapshot "$registry_file")" = "0" ] ||
    die "claim setup 3 failed: $(cat "$tmp/stderr")"
rc_partial=0
PATH="$stub_bin:$PATH" MOCK_GH_STATE="$state_file" MOCK_GH_CALLS="$calls_log" \
    MOCK_FAIL_EDIT="remove:pr:10:claim:claude" \
    "$release_sh" --repo "$repo" --issue 42 --branch 42-feat --pr 10 \
    --idempotency-key "$plan_key" --reason "plan-revise handoff PR #10 branch 42-feat key=$plan_key; h" \
    >"$tmp/stdout" 2>"$tmp/stderr" || rc_partial=$?
[ "$rc_partial" = "4" ] || die "partial release on PR #10 must exit 4 (got $rc_partial)"
[ "$(labels_of pr 10)" = "claim:claude" ] || die "failed PR removal must leave claim:claude on PR #10 (got $(labels_of pr 10))"
[ "$(run_lc park --repo "$repo" --issue 42 --branch 42-feat)" = "0" ] ||
    die "lifecycle-labels park must complete partial plan-revise release: $(cat "$tmp/stderr")"
[ "$(labels_of issue 42)" = "feature,parked,slated" ] || die "retry must leave issue clean with parked"
[ "$(labels_of pr 10)" = "parked" ] || die "retry must strip remaining claim:claude from PR #10"
[ "$(labels_of pr 11)" = "parked" ] || die "retry must strip claim:claude from PR #11"
ok "cross-writer idempotency and partial-release retry shared between lifecycle-labels and plan-revise"

echo "==> Fix round 1 (F2): claim --pr targets only that draft PR and skips promoted sibling PR"
init_fixture
set_pr_field 10 headRefName '"42-feat"'
set_pr_field 10 labels '[]'
set_pr_field 10 isDraft 'true'
set_pr_field 11 isDraft 'false'
set_pr_field 11 labels '[{"name":"merge-ready"}]'
claim_f2="$tmp/claim-f2.md"
write_claim_record "$claim_f2" "yes" "claim:claude"
[ "$(run_lc claim --repo "$repo" --issue 42 --pr 10 --branch 42-feat \
    --record-file "$claim_f2" --claim-label claim:claude --model-label none \
    --family claude --runtime-environment coder --registry-snapshot "$registry_file")" = "0" ] ||
    die "claim --pr 10 failed: $(cat "$tmp/stderr")"
[ "$(labels_of issue 42)" = "claim:claude,feature,slated" ] ||
    die "claim --pr 10 must label issue #42 (got $(labels_of issue 42))"
[ "$(labels_of pr 10)" = "claim:claude" ] ||
    die "claim --pr 10 must label draft PR #10 (got $(labels_of pr 10))"
[ "$(labels_of pr 11)" = "merge-ready" ] ||
    die "claim --pr 10 must leave promoted sibling PR #11 untouched (got $(labels_of pr 11))"
[ "$(run_lc park --repo "$repo" --issue 42 --pr 10 --branch 42-feat)" = "0" ] ||
    die "park --pr 10 after claim --pr 10 failed: $(cat "$tmp/stderr")"
[ "$(labels_of issue 42)" = "feature,parked,slated" ] ||
    die "park --pr 10 must leave issue #42 with parked (got $(labels_of issue 42))"
[ "$(labels_of pr 10)" = "parked" ] ||
    die "park --pr 10 must clear claim:claude and add parked on PR #10 (got $(labels_of pr 10))"
[ "$(labels_of pr 11)" = "merge-ready" ] ||
    die "park --pr 10 must preserve sibling PR #11 (got $(labels_of pr 11))"
ok "claim --pr targets only that draft PR and integrates cleanly with park --pr"

echo "==> Fix round 1 (F4): close --pr clears claim labels on explicit closed PR without sweeping unrelated closed PR"
init_fixture
set_pr_field 10 headRefName '"42-feat"'
set_pr_field 10 labels '[]'
claim_f4="$tmp/claim-f4.md"
write_claim_record "$claim_f4" "yes" "claim:claude"
[ "$(run_lc claim --repo "$repo" --issue 42 --branch 42-feat \
    --record-file "$claim_f4" --claim-label claim:claude --model-label none \
    --family claude --runtime-environment coder --registry-snapshot "$registry_file")" = "0" ] ||
    die "claim setup for F4 failed: $(cat "$tmp/stderr")"
[ "$(labels_of pr 10)" = "claim:claude" ] || die "PR #10 should have claim:claude"
[ "$(labels_of pr 11)" = "claim:claude" ] || die "PR #11 should have claim:claude"
set_pr_field 10 state '"CLOSED"'
set_pr_field 11 state '"CLOSED"'
[ "$(run_lc close --repo "$repo" --issue 42 --pr 10 --branch 42-feat)" = "0" ] ||
    die "close --pr 10 failed on closed PR #10: $(cat "$tmp/stderr")"
[ "$(labels_of issue 42)" = "feature,slated" ] ||
    die "close --pr 10 must clear claim:claude from issue #42 (got $(labels_of issue 42))"
[ "$(labels_of pr 10)" = "" ] ||
    die "close --pr 10 must clear claim:claude from explicit closed PR #10 (got $(labels_of pr 10))"
[ "$(labels_of pr 11)" = "claim:claude" ] ||
    die "close --pr 10 must not sweep unrelated closed PR #11 (got $(labels_of pr 11))"
ok "close --pr clears claim labels on explicit closed PR without sweeping unrelated closed PRs"

echo "==> Fix round 2 (G2): park --pr targets only that PR across multi-branch delivery PRs, while no---pr clears all"
init_fixture
python3 - "$state_file" <<'PY'
import json
import sys
with open(sys.argv[1], "r", encoding="utf-8") as fh:
    state = json.load(fh)
state["issues"]["42"]["closedByPullRequestsReferences"].append({
    "number": 11,
    "repository": {"name": "harmon-devkit", "owner": {"login": "evanharmon1"}},
})
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    json.dump(state, fh, indent=2)
PY
set_pr_field 10 headRefName '"42-feat"'
set_pr_field 10 labels '[]'
set_pr_field 11 headRefName '"42-feat-b"'
set_pr_field 11 labels '[{"name":"feature"}]'
claim_g2="$tmp/claim-g2.md"
write_claim_record "$claim_g2" "yes" "claim:claude"
[ "$(run_lc claim --repo "$repo" --issue 42 --branch 42-feat \
    --record-file "$claim_g2" --claim-label claim:claude --model-label none \
    --family claude --runtime-environment coder --registry-snapshot "$registry_file")" = "0" ] ||
    die "claim setup for G2 failed: $(cat "$tmp/stderr")"
[ "$(labels_of pr 10)" = "claim:claude" ] || die "PR #10 should have claim:claude"
[ "$(labels_of pr 11)" = "claim:claude,feature" ] || die "PR #11 should have claim:claude,feature (got $(labels_of pr 11))"
[ "$(run_lc park --repo "$repo" --issue 42 --pr 10 --branch 42-feat)" = "0" ] ||
    die "park --pr 10 failed for G2: $(cat "$tmp/stderr")"
[ "$(labels_of issue 42)" = "feature,parked,slated" ] ||
    die "park --pr 10 must clear claim:claude and add parked on issue #42 (got $(labels_of issue 42))"
[ "$(labels_of pr 10)" = "parked" ] ||
    die "park --pr 10 must clear claim:claude and add parked on PR #10 (got $(labels_of pr 10))"
[ "$(labels_of pr 11)" = "claim:claude,feature" ] ||
    die "park --pr 10 must leave sibling PR #11 claim:claude and feature untouched (got $(labels_of pr 11))"

# Re-claim and verify no---pr park releases every discovered delivery PR (#10 and #11).
init_fixture
python3 - "$state_file" <<'PY'
import json
import sys
with open(sys.argv[1], "r", encoding="utf-8") as fh:
    state = json.load(fh)
state["issues"]["42"]["closedByPullRequestsReferences"].append({
    "number": 11,
    "repository": {"name": "harmon-devkit", "owner": {"login": "evanharmon1"}},
})
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    json.dump(state, fh, indent=2)
PY
set_pr_field 10 headRefName '"42-feat"'
set_pr_field 10 labels '[]'
set_pr_field 11 headRefName '"42-feat-b"'
set_pr_field 11 labels '[]'
[ "$(run_lc claim --repo "$repo" --issue 42 --branch 42-feat \
    --record-file "$claim_g2" --claim-label claim:claude --model-label none \
    --family claude --runtime-environment coder --registry-snapshot "$registry_file")" = "0" ] ||
    die "claim setup 2 for G2 failed: $(cat "$tmp/stderr")"
[ "$(run_lc park --repo "$repo" --issue 42 --branch 42-feat)" = "0" ] ||
    die "no---pr park failed for G2: $(cat "$tmp/stderr")"
[ "$(labels_of issue 42)" = "feature,parked,slated" ] ||
    die "no---pr park must clear claim:claude and add parked on issue #42 (got $(labels_of issue 42))"
[ "$(labels_of pr 10)" = "parked" ] ||
    die "no---pr park must clear claim:claude from PR #10 (got $(labels_of pr 10))"
[ "$(labels_of pr 11)" = "parked" ] ||
    die "no---pr park must clear claim:claude from PR #11 (got $(labels_of pr 11))"
ok "park --pr clears only that PR while preserving sibling branch claims, and no---pr clears every delivery PR"

echo "==> promote refuses claims and permits an integration stage"
for placement in issue-claim pr-claim sibling-pr-claim issue-stage:integration pr-stage:integration sibling-pr-stage:integration; do
    init_fixture
    set_pr_field 10 isDraft 'false'
    set_pr_field 11 isDraft 'false'
    set_pr_field 10 labels '[{"name":"parked"}]'
    set_pr_field 11 labels '[{"name":"parked"}]'
    python3 - "$state_file" <<'PY'
import json
import sys
with open(sys.argv[1], "r", encoding="utf-8") as fh:
    state = json.load(fh)
state["issues"]["42"]["labels"] = [{"name": "feature"}, {"name": "slated"}, {"name": "parked"}]
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    json.dump(state, fh, indent=2)
PY
    case "$placement" in
    issue-claim)
        python3 - "$state_file" <<'PY'
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as fh: state = json.load(fh)
state["issues"]["42"]["labels"].append({"name": "claim:claude"})
with open(sys.argv[1], "w", encoding="utf-8") as fh: json.dump(state, fh, indent=2)
PY
        ;;
    pr-claim)
        set_pr_field 11 labels '[{"name":"claim:claude"}]'
        ;;
    sibling-pr-claim)
        set_pr_field 10 labels '[{"name":"claim:claude"}]'
        ;;
    issue-stage:integration)
        python3 - "$state_file" <<'PY'
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as fh: state = json.load(fh)
state["issues"]["42"]["labels"].append({"name": "stage:integration"})
with open(sys.argv[1], "w", encoding="utf-8") as fh: json.dump(state, fh, indent=2)
PY
        ;;
    pr-stage:integration)
        set_pr_field 11 labels '[{"name":"stage:integration"}]'
        ;;
    sibling-pr-stage:integration)
        set_pr_field 10 labels '[{"name":"stage:integration"}]'
        ;;
    esac
    : >"$calls_log"
    if [[ "$placement" = *stage:integration ]]; then
        [ "$(run_lc promote --check --repo "$repo" --issue 42 --pr 11 --branch 42-feat --check-result "$good_gate" --head "$head_sha")" = "0" ] ||
            die "promote --check must allow $placement: $(cat "$tmp/stderr")"
        continue
    fi
    [ "$(run_lc promote --repo "$repo" --issue 42 --pr 11 --branch 42-feat --check-result "$good_gate" --head "$head_sha")" = "1" ] ||
        die "promote with $placement must refuse with exit 1 (got stderr: $(cat "$tmp/stderr"))"
    if grep -Eq "gh (issue|pr) (edit|comment)" "$calls_log"; then
        die "refused promote ($placement) must not perform any gh write (calls: $(cat "$calls_log"))"
    fi
    set_pr_field 11 isDraft 'true'
    : >"$calls_log"
    [ "$(run_lc promote --check --repo "$repo" --issue 42 --pr 11 --branch 42-feat --check-result "$good_gate" --head "$head_sha")" = "1" ] ||
        die "promote --check with $placement must refuse with exit 1"
    if grep -Eq "gh (issue|pr) (edit|comment)" "$calls_log"; then
        die "refused promote --check ($placement) must not perform any gh write"
    fi
done

# promote --check succeeds read-only on a clean draft PR when merge-ready is provisioned
init_fixture
set_pr_field 10 labels '[]'
set_pr_field 11 labels '[]'
python3 - "$state_file" <<'PY'
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as fh: state = json.load(fh)
state["issues"]["42"]["labels"] = [{"name": "feature"}, {"name": "slated"}]
with open(sys.argv[1], "w", encoding="utf-8") as fh: json.dump(state, fh, indent=2)
PY
: >"$calls_log"
[ "$(run_lc promote --check --repo "$repo" --issue 42 --pr 11 --branch 42-feat --check-result "$good_gate" --head "$head_sha")" = "0" ] ||
    die "promote --check on clean draft PR must exit 0: $(cat "$tmp/stderr")"
if grep -Eq "gh (issue|pr) (edit|comment)" "$calls_log"; then
    die "promote --check must not perform any gh write"
fi
ok "promote and promote --check refuse on claim:*/stage:integration across issue, PR, and sibling PR"

echo "==> Challenge r2 (G3): promote performs no claim release (preserves assignee and comments), while park and close still release"
init_fixture
set_pr_field 11 isDraft 'false'
set_pr_field 11 labels '[{"name":"parked"}]'
python3 - "$state_file" <<'PY'
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as fh: state = json.load(fh)
state["issues"]["42"]["labels"] = [{"name": "feature"}, {"name": "slated"}, {"name": "parked"}]
state["issues"]["42"]["assignees"] = [{"login": "alice"}]
state["issues"]["42"]["comments"].append({
    "id": 90,
    "created_at": "2026-01-01T00:00:00Z",
    "updated_at": "2026-01-01T00:00:00Z",
    "author_association": "OWNER",
    "user": {"login": "alice"},
    "author": {"login": "alice"},
    "body": "Claiming —\n- claim branch: 42-feat\n- `claim:` label added by this claim: claim:claude",
})
with open(sys.argv[1], "w", encoding="utf-8") as fh: json.dump(state, fh, indent=2)
PY
before_comments="$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["issues"]["42"]["comments"]))' "$state_file")"
: >"$calls_log"
[ "$(run_lc promote --repo "$repo" --issue 42 --pr 11 --branch 42-feat --check-result "$good_gate" --head "$head_sha")" = "0" ] ||
    die "G3 promote failed: $(cat "$tmp/stderr")"
[ "$(labels_of issue 42)" = "feature,merge-ready,slated" ] ||
    die "G3 promote should apply merge-ready and clear parked on issue #42 (got $(labels_of issue 42))"
[ "$(labels_of pr 11)" = "merge-ready" ] ||
    die "G3 promote should apply merge-ready and clear parked on PR #11 (got $(labels_of pr 11))"
if grep -Eq "gh issue (comment|--remove-assignee)|--remove-assignee" "$calls_log"; then
    die "G3 promote must not run claim release (calls: $(cat "$calls_log"))"
fi
after_comments="$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["issues"]["42"]["comments"]))' "$state_file")"
[ "$before_comments" = "$after_comments" ] ||
    die "G3 promote posted an unexpected release comment (before=$before_comments after=$after_comments)"
python3 -c 'import json,sys; sys.exit(0 if [a["login"] for a in json.load(open(sys.argv[1]))["issues"]["42"]["assignees"]] == ["alice"] else 1)' "$state_file" ||
    die "G3 promote unexpectedly changed assignees"

# park still releases live claim label + assignee + posts release comment; close still releases too.
init_fixture
claim_g3="$tmp/claim-g3.md"
write_claim_record "$claim_g3" "yes" "claim:claude"
[ "$(run_lc claim --repo "$repo" --issue 42 --branch 42-feat \
    --record-file "$claim_g3" --claim-label claim:claude --model-label none \
    --family claude --runtime-environment coder --registry-snapshot "$registry_file")" = "0" ] ||
    die "G3 claim setup failed: $(cat "$tmp/stderr")"
[ "$(run_lc park --repo "$repo" --issue 42 --pr 10 --branch 42-feat)" = "0" ] ||
    die "G3 park failed: $(cat "$tmp/stderr")"
[ "$(labels_of issue 42)" = "feature,parked,slated" ] ||
    die "G3 park must release claim:claude (got $(labels_of issue 42))"
init_fixture
[ "$(run_lc claim --repo "$repo" --issue 42 --branch 42-feat \
    --record-file "$claim_g3" --claim-label claim:claude --model-label none \
    --family claude --runtime-environment coder --registry-snapshot "$registry_file")" = "0" ] ||
    die "G3 close claim setup failed: $(cat "$tmp/stderr")"
set_pr_field 10 state '"MERGED"'
[ "$(run_lc close --repo "$repo" --issue 42 --branch 42-feat)" = "0" ] ||
    die "G3 close failed: $(cat "$tmp/stderr")"
[ "$(labels_of issue 42)" = "feature,slated" ] ||
    die "G3 close must release claim:claude (got $(labels_of issue 42))"
ok "promote performs no claim release while park and close still release"

echo "==> Challenge r4 (J1): --skip-cross-repository emits NOTE and exits 0 without writes; default refuses"
init_fixture
set_pr_field 13 labels '[]'
: >"$calls_log"
[ "$(run_lc review-entry --repo "$repo" --issue 42 --pr 13 --branch 42-feat)" = "1" ] ||
    die "J1 cross-repository without --skip-cross-repository must refuse with exit 1"
if grep -Eq "gh (issue|pr) (edit|comment)" "$calls_log"; then
    die "J1 refused cross-repository without flag must perform zero writes"
fi
: >"$calls_log"
[ "$(run_lc review-entry --repo "$repo" --issue 42 --pr 13 --branch 42-feat --skip-cross-repository)" = "0" ] ||
    die "J1 cross-repository with --skip-cross-repository must exit 0: $(cat "$tmp/stderr")"
grep -Fq "NOTE:" "$tmp/stderr" || die "J1 --skip-cross-repository must emit NOTE on stderr (got: $(cat "$tmp/stderr"))"
if grep -Eq "gh (issue|pr) (edit|comment)" "$calls_log"; then
    die "J1 --skip-cross-repository must perform zero writes (calls: $(cat "$calls_log"))"
fi
ok "--skip-cross-repository exits 0 with NOTE and zero writes while default refuses"

echo "==> Challenge r4 (J3): promote with claim:* injected during label application fails non-zero and leaves no merge-ready"
init_fixture
set_pr_field 11 isDraft 'false'
set_pr_field 11 labels '[{"name":"parked"}]'
python3 - "$state_file" <<'PY'
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as fh: state = json.load(fh)
state["issues"]["42"]["labels"] = [{"name": "feature"}, {"name": "slated"}, {"name": "parked"}]
with open(sys.argv[1], "w", encoding="utf-8") as fh: json.dump(state, fh, indent=2)
PY
[ "$(MOCK_INJECT_CLAIM="add:pr:11:merge-ready" run_lc promote --repo "$repo" --issue 42 --pr 11 --branch 42-feat --check-result "$good_gate" --head "$head_sha")" = "1" ] ||
    die "J3 promote with concurrent claim:* injection must fail non-zero"
grep -Fq "claim:claude" "$tmp/stderr" || die "J3 stderr must name surviving claim:claude (got: $(cat "$tmp/stderr"))"
case ",$(labels_of issue 42)," in
*,merge-ready,*)
    die "J3 failed promote must leave no merge-ready on issue #42 (got $(labels_of issue 42))"
    ;;
esac
case ",$(labels_of pr 11)," in
*,merge-ready,*)
    die "J3 failed promote must leave no merge-ready on PR #11 (got $(labels_of pr 11))"
    ;;
esac
ok "promote re-verifies requires_claim_absent after writes and leaves no merge-ready"

# Challenge round 1: a failed projector must not leave competing stages.
init_fixture
python3 - "$state_file" <<'PYCASE'
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh: state = json.load(fh)
state["issues"]["42"]["labels"] = [{"name": "stage:security"}]
state["prs"]["11"]["labels"] = [{"name": "stage:security"}]
with open(sys.argv[1], "w", encoding="utf-8") as fh: json.dump(state, fh)
PYCASE
[ "$(run_lc review-entry --repo "$repo" --issue 42 --pr 11 --branch 42-feat)" = "0" ] ||
    die "review-entry must repair stale stages: $(cat "$tmp/stderr")"
[ "$(labels_of issue 42)" = "stage:integration" ] && [ "$(labels_of pr 11)" = "stage:integration" ] ||
    die "review-entry left competing stages: issue=$(labels_of issue 42); pr=$(labels_of pr 11)"
ok "review-entry replaces stage:security on both the issue and delivery PR"

echo "==> #2510: close finishes a merged delivery whose claim was already released"
yard_repo="yard-org/yard"
yard_branch="fix/yard"
yard_close=(--repo "$yard_repo" --require-closed --issue 155 --pr 171 --branch "$yard_branch")

# yard_fixture SHAPE — the state after a merge and the automatic release, in an
# organization repository where the claimant is only a member. In both shapes
# the issue's own claim markers are already gone.
#   absent     a keyed handoff release cleared the PR mirror before the merge,
#              then the automation posted a second, unkeyed release
#   surviving  only the automation released; the merged PR kept its mirror
#   handoff    like absent, but the automation never ran
#   loaded     surviving, with more lifecycle labels on both objects
#   sibling    loaded, with a second, open delivery PR that owes review
yard_fixture() {
    python3 - "$state_file" "$1" "$yard_branch" "$head_sha" <<'PY'
import hashlib
import json
import sys

path, shape, branch, head_sha = sys.argv[1:]
key = hashlib.sha256(
    json.dumps(
        {"repo": "yard-org/yard", "issue": 155, "branch": branch}, separators=(",", ":")
    ).encode()
).hexdigest()
record = f"""Claiming — starting implementation on branch {branch} (session s-155).

Claim record (for `/wrap` — undo only what this claim added):
- assignee added by this claim: yes
- `claim:` label added by this claim: claim:gpt
- `claim:` model label added by this claim: no
- `claim:` label displaced by this claim: none
- assignee logins owned by this claim chain: member
- `claim:` label owned by this claim chain: claim:gpt
- `claim:` model label owned by this claim chain: no
- `claim:` label displaced by this claim chain: none
"""
tail = " (Supersedes the claim record above.)"


def comment(cid, at, login, association, body):
    return {
        "id": cid,
        "created_at": at,
        "updated_at": at,
        "author_association": association,
        "user": {"login": login},
        "body": body,
    }


def names(*labels):
    return [{"name": label} for label in labels]


comments = [comment(1, "2026-12-17T00:34:42Z", "member", "MEMBER", record)]
released_at = "2026-12-19T01:39:45Z"
if shape in ("absent", "handoff"):
    released_at = "2026-12-18T21:57:44Z"
    comments.append(
        comment(2, "2026-12-18T21:57:48Z", "member", "MEMBER",
                f"Claim released — handoff key={key}; ok." + tail)
    )
if shape != "handoff":
    comments.append(
        comment(3, "2026-12-19T01:39:47Z", "github-actions[bot]", "NONE",
                "Claim released — issue closed (completed)." + tail)
    )
issue_labels = {"absent": ["merge-ready"], "handoff": ["merge-ready"], "surviving": ["blocked"]}
state_labels = issue_labels.get(shape, ["blocked", "merge-ready", "stage:integration"])
pr_labels = state_labels + (["claim:gpt"] if shape not in ("absent", "handoff") else [])


def pull(number, state, labels):
    return {
        "number": number,
        "state": state,
        "isDraft": False,
        "isCrossRepository": False,
        "headRefName": branch if number == 171 else "fix/other",
        "headRefOid": head_sha,
        "mergedAt": "2026-12-19T01:39:26Z" if state == "MERGED" else None,
        "labels": labels,
    }


prs = {"171": pull(171, "MERGED", names("queue", "feature", *pr_labels))}
if shape == "sibling":
    prs["172"] = pull(172, "OPEN", names("blocked", "claim:gpt", "queue", "stage:integration"))
state = {
    "auth_login": "member",
    "clock": 10,
    "next_comment_id": 100,
    "repo_labels": ["claim:gpt", "queue", "feature"],
    "issues": {
        "155": {
            "state": "CLOSED",
            "stateReason": "COMPLETED",
            "labels": names("feature", *state_labels),
            "assignees": [],
            "comments": comments,
            "timeline": [
                {"event": "assigned", "created_at": "2026-12-17T00:34:38Z", "assignee": {"login": "member"}},
                {"event": "unlabeled", "created_at": released_at, "label": {"name": "claim:gpt"}},
                {"event": "unassigned", "created_at": released_at, "assignee": {"login": "member"}},
            ],
            "closedByPullRequestsReferences": [
                {"number": int(n), "repository": {"name": "yard", "owner": {"login": "yard-org"}}}
                for n in prs
            ],
        }
    },
    "prs": prs,
}
with open(path, "w", encoding="utf-8") as fh:
    json.dump(state, fh, indent=2)
PY
}

# yard_edit PYTHON — change the fixture; `issue`, `pr` and `releases` are bound.
yard_edit() {
    python3 - "$state_file" "$1" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as fh:
    state = json.load(fh)
issue, pr = state["issues"]["155"], state["prs"]["171"]
releases = [c for c in issue["comments"] if c["body"].startswith("Claim released")]
exec(sys.argv[2])
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    json.dump(state, fh, indent=2)
PY
}

writes_made() {
    # "pr edit 171 -blocked" stands for the removal of that label.
    sed -nE "s#^gh ((issue|pr) (edit|comment) [0-9]+) --repo $yard_repo (--remove-l[a-z]+ )?#\\1 -#p" "$calls_log"
}

# expect_close RC WHAT [WRITES] — run close once and compare its write log.
expect_close() {
    local want="$1" what="$2" rc
    : >"$calls_log"
    rc="$(run_lc close "${yard_close[@]}")"
    [ "$rc" = "$want" ] || die "$what: expected exit $want, got $rc: $(cat "$tmp/stderr")"
    [ "$#" -lt 3 ] || [ "$(writes_made)" = "$3" ] ||
        die "$what: expected writes [$3], got [$(writes_made)]"
}

expect_settled() {
    [ "$(labels_of issue 155)" = "feature" ] || die "$1: issue kept $(labels_of issue 155)"
    [ "$(labels_of pr 171)" = "feature,queue" ] || die "$1: PR has $(labels_of pr 171)"
}

yard_absent() {
    yard_fixture absent
    expect_close 0 "absent mirror" "issue edit 155 -merge-ready
pr edit 171 -merge-ready"
    expect_settled "absent mirror"
    expect_close 0 "absent mirror, second close" ""
}
yard_surviving() {
    yard_fixture surviving
    expect_close 0 "surviving mirror" "pr edit 171 -claim:gpt
issue edit 155 -blocked
pr edit 171 -blocked"
    expect_settled "surviving mirror"
    expect_close 0 "surviving mirror, second close" ""
    # Nothing to remove, nothing to check again: one release run reads the
    # comments twice, and each repeated check would read them twice more.
    [ "$(grep -c '/comments$' "$calls_log")" = 2 ] ||
        die "a close of a clean delivery must not repeat its proof: $(cat "$calls_log")"
}
# The claimant's own keyed release is not trusted in an organization repository
# once they are unassigned; every close then used to post one more release.
yard_handoff_only() {
    yard_fixture handoff
    expect_close 0 "handoff release only" "issue edit 155 -merge-ready
pr edit 171 -merge-ready"
    expect_settled "handoff release only"
    expect_close 0 "handoff release only, second close" ""
}
yard_stop_and_retry() {
    yard_fixture loaded
    MOCK_STOP_AFTER_WRITES="$1" expect_close 1 "stop after write $1"
    expect_close 0 "retry after write $1"
    [ "$(writes_made | wc -l | tr -d ' ')" = "$((7 - $1))" ] ||
        die "retry after write $1 must make only the writes that are left: $(writes_made)"
    expect_settled "retry after write $1"
    expect_close 0 "close after that retry" ""
}
yard_failed_mirror() {
    yard_fixture surviving
    MOCK_NO_STICK="remove:pr:171:claim:gpt" expect_close 1 "a mirror that does not come off" \
        "pr edit 171 -claim:gpt"
    expect_close 0 "retry after the mirror stuck"
    expect_settled "retry after the mirror stuck"
}
# yard_reclaimed WHEN WRITES — a newer claim lands; nothing after it is written.
yard_reclaimed() {
    yard_fixture surviving
    MOCK_RECLAIM="$1" expect_close 1 "newer claim at $1"
    [ "$(writes_made | grep -c .)" = "$2" ] || die "newer claim at $1: writes [$(writes_made)]"
    case ",$(labels_of issue 155)," in *,claim:gpt,*) ;; *) die "newer claim at $1 lost its label" ;; esac
    grep -q '"login": "member"' <(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1]))["issues"]["155"]["assignees"]))' "$state_file") ||
        die "newer claim at $1 lost its assignee"
    [[ "$(labels_of pr 171)" == *blocked* ]] || die "newer claim at $1: PR labels were still cleaned"
}
yard_sibling() {
    yard_fixture sibling
    expect_close 0 "open sibling"
    [ "$(labels_of pr 172)" = "blocked,claim:gpt,queue,stage:integration" ] ||
        die "the open sibling changed: $(labels_of pr 172)"
    [ "$(labels_of pr 171)" = "feature,queue" ] || die "merged PR beside a sibling: $(labels_of pr 171)"
    [ "$(labels_of issue 155)" = "feature,stage:integration" ] ||
        die "the issue marker of the open sibling must stay: $(labels_of issue 155)"
    expect_close 0 "open sibling, second close" ""
    # The stage helper reads fresh labels itself, so the check before it runs
    # although no label was there before: a claim that lands now is still seen.
    yard_fixture sibling
    yard_edit 'issue["labels"] = [{"name": "feature"}]
for each in state["prs"].values(): each["labels"] = [{"name": "queue"}]'
    MOCK_RECLAIM="comments=3" expect_close 1 "claim before the stage helper" ""
    grep -Fq "stopped before the lifecycle labels of pr #171" "$tmp/stderr" ||
        die "the check before the stage helper must see the claim: $(cat "$tmp/stderr")"
}
# yard_refused WHAT EDIT TEXT — the changed fixture is refused with no write.
yard_refused() {
    yard_fixture surviving
    yard_edit "$2"
    expect_close 1 "$1" ""
    grep -Fq "$3" "$tmp/stderr" || die "$1: the refusal must say '$3': $(cat "$tmp/stderr")"
}
# yard_old_path WHAT EDIT [ARG...] — not a merged PR that closes the completed
# issue, so the reconcile mode is off. The expected writes are those of the
# scripts before that mode existed (a34ac2c7), one more release comment for each
# close of an unassigned claimant's handoff release included.
yard_old_path() {
    local what="$1" edit="$2"
    shift 2
    yard_close=(--repo "$yard_repo" --issue 155 --pr 171 --branch "$yard_branch" "$@")
    yard_fixture handoff
    yard_edit "$edit"
    expect_close 0 "$what" "issue comment 155 ---body-file -
issue edit 155 -merge-ready
pr edit 171 -merge-ready"
    expect_settled "$what"
    expect_close 0 "$what, second close" "issue comment 155 ---body-file -"
}
# A live claim on an unmerged PR; the close stops right after it posted its own
# release comment, and the retry has to finish.
yard_old_path_stopped() {
    yard_fixture surviving
    yard_edit 'issue["comments"] = issue["comments"][:1]; issue["timeline"] = issue["timeline"][:1]
issue["assignees"] = [{"login": "member"}]; issue["labels"].append({"name": "claim:gpt"})
pr.update(state="CLOSED", mergedAt=None)'
    MOCK_STOP_AFTER_WRITES=4 expect_close 1 "stopped after its release comment" "issue edit 155 -claim:gpt
pr edit 171 -claim:gpt
issue edit 155 ---remove-assignee member
issue comment 155 ---body-file -"
    expect_close 0 "retry of a stopped release" "issue comment 155 ---body-file -
issue edit 155 -blocked
pr edit 171 -blocked"
    expect_settled "retry of a stopped release"
}
# An outsider's look-alike proves nothing: the claim reads as never released,
# so close does the ordinary release, exactly as without that comment.
yard_look_alike() {
    yard_fixture surviving
    yard_edit 'releases[0].update(user={"login": "outsider"})'
    expect_close 0 "look-alike release" "pr edit 171 -claim:gpt
issue comment 155 ---body-file -
issue edit 155 -blocked
pr edit 171 -blocked"
    yard_fixture surviving
    yard_edit 'issue["comments"].append(dict(releases[0], id=9, user={"login": "outsider"}, updated_at="2027-01-01T00:00:00Z"))'
    expect_close 0 "look-alike beside the real release" "pr edit 171 -claim:gpt
issue edit 155 -blocked
pr edit 171 -blocked"
}

# Each case owns a directory and its state, so they run side by side.
yard_pids=()
yard_case() {
    local dir="$tmp/yard-${#yard_pids[@]}"
    mkdir -p "$dir"
    (
        trap - EXIT
        tmp="$dir" state_file="$dir/state.json" calls_log="$dir/calls.log"
        "$@"
    ) >"$dir/log" 2>&1 &
    yard_pids+=("$!")
}
yard_case yard_absent
yard_case yard_surviving
yard_case yard_handoff_only
yard_case yard_failed_mirror
yard_case yard_sibling
yard_case yard_look_alike
for writes in 1 2 3 4 5 6; do yard_case yard_stop_and_retry "$writes"; done
yard_case yard_reclaimed comments=1 0
yard_case yard_reclaimed comments=2 0
yard_case yard_reclaimed writes=1 1
yard_case yard_reclaimed writes=2 2
unmerged='pr.update(state="CLOSED", mergedAt=None)'
refs_only='issue["closedByPullRequestsReferences"] = []'
yard_case yard_old_path "unmerged PR, open issue" "$unmerged; issue['state'] = 'OPEN'"
yard_case yard_old_path "unmerged PR, closed issue" "$unmerged" --require-closed
yard_case yard_old_path "reference only, closed issue" "$refs_only" --require-closed
yard_case yard_old_path "reference only, open issue" "$refs_only; issue['state'] = 'OPEN'"
yard_case yard_old_path "merged closing PR, open issue" "issue['state'] = 'OPEN'"
# Reopened after the merge and closed as not planned: the closing link is still
# there, but the merged PR did not complete the issue.
not_planned='issue["stateReason"] = "NOT_PLANNED"
issue["timeline"] += [{"event": "reopened", "created_at": "2026-12-20T00:00:00Z"},
                      {"event": "closed", "created_at": "2026-12-21T00:00:00Z"}]'
yard_case yard_old_path "closed as not planned, handoff release" "$not_planned" --require-closed
yard_case yard_refused "closed as not planned, automation release" "$not_planned" \
    "claim was superseded but this handoff release cannot be proven complete"
yard_case yard_old_path_stopped
yard_case yard_refused "fork PR with the same branch" 'pr["isCrossRepository"] = True' "cross-repository"
yard_case yard_refused "edited release" 'releases[0]["updated_at"] = "2026-12-20T00:00:00Z"' "a release comment was edited"
for i in "${!yard_pids[@]}"; do
    wait "${yard_pids[$i]}" || die "reconcile case $i: $(cat "$tmp/yard-$i/log")"
done
ok "close reconciles both released shapes, converges after every stop and leaves newer claims, siblings and queue alone"

printf 'lifecycle-labels tests: %d passed\n' "$pass"
