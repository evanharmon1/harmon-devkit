#!/usr/bin/env bash
# Read-only Renovate health probe, emitted as one fleet-report reconcile row.
set -euo pipefail
asset_dir="$(cd "$(dirname "$0")" && pwd)"
exec python3 -B - "$asset_dir" "$@" <<'PY'
import argparse
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys

ASSETS = Path(sys.argv.pop(1))
RENOVATE_AUTHORS = {"renovate[bot]", "renovate-bot", "app/renovate"}

parser = argparse.ArgumentParser(description="Probe Renovate dashboard and config health (read-only)")
parser.add_argument("target", nargs="?", type=Path, help="target checkout (defaults to .)")
parser.add_argument("--checkout", type=Path, help="target checkout directory")
parser.add_argument("--repo", help="GitHub repository owner/name")
parser.add_argument("--gh", default="gh", help="GitHub CLI executable")
args = parser.parse_args()

if args.target is not None and args.checkout is not None:
    parser.error("specify either positional checkout or --checkout, not both")
checkout = args.checkout or args.target or Path(".")
if not checkout.is_dir():
    parser.error("target checkout is not a directory")


def parse_github_repo(url):
    match = re.fullmatch(r"(?:https://github\.com/|git@github\.com:|ssh://git@github\.com/)([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+?)(?:\.git)?/?", url.strip())
    return match.group(1) if match else None


def resolve_repo():
    if args.repo is not None:
        if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", args.repo):
            return None, "invalid --repo value"
        return args.repo, None
    try:
        origin = subprocess.run(
            ["git", "-C", str(checkout), "remote", "get-url", "origin"],
            capture_output=True, text=True, timeout=15, check=False,
        )
        if origin.returncode == 0:
            nwo = parse_github_repo(origin.stdout)
            if nwo:
                return nwo, None
    except (OSError, subprocess.TimeoutExpired):
        pass
    try:
        view = subprocess.run(
            [args.gh, "repo", "view", "--json", "nameWithOwner", "-q", ".nameWithOwner"],
            cwd=checkout, capture_output=True, text=True, timeout=30, check=False,
        )
        if view.returncode == 0 and re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", view.stdout.strip()):
            return view.stdout.strip(), None
    except (OSError, subprocess.TimeoutExpired):
        return None, "gh command unavailable"
    return None, "repository could not be resolved"


def probe_dashboard():
    repo, repo_err = resolve_repo()
    if repo_err:
        return "unknown", f"dashboard unknown ({repo_err})"
    try:
        result = subprocess.run(
            [args.gh, "api", "--method", "GET", "--paginate", "--slurp",
             f"repos/{repo}/issues?state=open&per_page=100"],
            capture_output=True, text=True, timeout=60, check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return "unknown", "dashboard unknown (gh unavailable or timed out)"
    if result.returncode != 0:
        status = re.search(r"HTTP[ /]+(\d{3})", result.stderr)
        detail = f"HTTP {status.group(1)}" if status else "gh read failed"
        return "unknown", f"dashboard unknown ({detail})"
    if not result.stdout.strip():
        return "unknown", "dashboard unknown (empty output)"
    try:
        payload = json.loads(result.stdout)
    except ValueError:
        return "unknown", "dashboard unknown (invalid JSON)"
    if not isinstance(payload, list):
        return "unknown", "dashboard unknown (unsupported response shape)"
    if payload and all(isinstance(page, list) for page in payload):
        issues = [item for page in payload for item in page]
    else:
        issues = payload
    if any(not isinstance(item, dict) for item in issues):
        return "unknown", "dashboard unknown (unsupported issue item)"

    exact = []
    retitled = []
    for item in issues:
        if "pull_request" in item:
            continue
        login = ((item.get("user") or {}).get("login")
                 or (item.get("author") or {}).get("login"))
        if login not in RENOVATE_AUTHORS:
            continue
        title = item.get("title")
        number = item.get("number")
        if not isinstance(title, str) or type(number) is not int or number <= 0:
            return "unknown", "dashboard unknown (unsupported issue fields)"
        if title == "Dependency Dashboard":
            exact.append(number)
        elif "Dependency Dashboard" in title:
            retitled.append(number)

    exact = sorted(set(exact))
    retitled = sorted(set(retitled))
    if len(exact) == 1 and not retitled:
        return "pass", f"dashboard present (#{exact[0]})"
    if exact:
        all_nums = ", ".join(f"#{n}" for n in sorted(set(exact + retitled)))
        return "fail_present", f"dashboard present with multiple/retitled issues ({all_nums})"
    if retitled:
        nums = ", ".join(f"#{n}" for n in retitled)
        return "absent", f"dashboard absent (retitled: {nums})"
    return "absent", "dashboard absent"


def concise_error(stderr):
    lines = [line.strip() for line in stderr.splitlines() if line.strip()]
    for line in lines:
        if line.startswith("FAIL: renovate.json:"):
            detail = line[len("FAIL: renovate.json:"):].strip()
            if detail != "template comparison failed":
                return detail
    for line in lines:
        if line.startswith("FAIL: "):
            return line[len("FAIL: "):].strip()
    return "comparison failed"


def probe_config():
    verifier = ASSETS / "verify-applied.sh"
    try:
        proc = subprocess.Popen(
            ["bash", str(verifier), "--renovate-only", str(checkout)],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            start_new_session=True,
        )
    except OSError:
        return "unknown", "renovate.json unknown (verify-applied unavailable)"
    try:
        _, stderr = proc.communicate(timeout=180)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except OSError:
            pass
        proc.communicate()
        return "unknown", "renovate.json unknown (verify-applied timed out)"
    if proc.returncode == 0:
        return "pass", "renovate.json matches"
    if proc.returncode == 1:
        keys = re.findall(r"^\s*renovate\.json key (.+?) differs\s*$", stderr, flags=re.MULTILINE)
        if keys:
            return "fail", "renovate.json drifts (keys: " + ", ".join(keys) + ")"
        config = checkout / "renovate.json"
        if not config.exists() and not config.is_symlink():
            return "fail", "renovate.json drifts (missing config expected by baseline)"
        return "fail", f"renovate.json drifts ({concise_error(stderr)})"
    return "unknown", f"renovate.json unknown ({concise_error(stderr)})"


dash_state, dash_desc = probe_dashboard()
cfg_state, cfg_desc = probe_config()

if dash_state == "unknown" or cfg_state == "unknown":
    prefix = "unknown"
elif dash_state in ("absent", "fail_present") or cfg_state == "fail":
    prefix = "fail"
else:
    prefix = "pass"

if dash_state == "absent":
    row_class = "human-only"
    task = "Install and activate Renovate"
elif cfg_state == "fail":
    row_class = "agent-apply"
    task = None
else:
    row_class = "observation"
    task = None

if prefix == "pass":
    action = "none"
    probe = f"pass: healthy ({dash_desc}; {cfg_desc})"
else:
    action = "pending" if row_class in ("human-only", "agent-apply") else "none"
    probe = f"{prefix}: {dash_desc}; {cfg_desc}"

row = {"item": "renovate-health", "probe": probe, "action": action, "class": row_class}
if task is not None:
    row["task"] = task
print(json.dumps([row], indent=2))
PY
