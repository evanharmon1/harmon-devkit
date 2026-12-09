#!/usr/bin/env bash
# Parent-only GitHub reconciliation; commands come from the proven target catalog.
set -euo pipefail
asset_dir="$(cd "$(dirname "$0")" && pwd)"
exec python3 -B - "$asset_dir" "$@" <<'PY'
import argparse
import importlib.util
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tempfile
from urllib.parse import quote

ASSETS = Path(sys.argv.pop(1))


def module(name, filename):
    spec = importlib.util.spec_from_file_location(name, ASSETS / filename)
    value = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(value)
    return value


decisions = module('fleet_decisions', 'fleet-decisions.py')
report = module('fleet_report', 'fleet-report.py')
require = report.require
TIMEOUT = 300


class Interrupted(Exception):
    pass


def interrupted(signum, _frame):
    raise Interrupted(f'interrupted by {signal.Signals(signum).name}')


def read_json(path):
    return json.loads(path.read_text(encoding='utf-8'), object_pairs_hook=decisions.unique_object)


def save(path, data):
    candidate = None
    try:
        with tempfile.NamedTemporaryFile(mode='w', encoding='utf-8', dir=path.parent, delete=False) as output:
            candidate = Path(output.name)
            output.write(json.dumps(data, indent=2) + '\n')
            output.flush()
            os.fsync(output.fileno())
        os.replace(candidate, path)
    finally:
        if candidate is not None:
            candidate.unlink(missing_ok=True)


def parent_context(path, run_id, data):
    context = read_json(path)
    require(isinstance(context, dict), 'parent run identity must be an object')
    require(context.get('role') == 'parent' and context.get('run_id') == run_id
            and isinstance(run_id, str) and bool(run_id.strip()), 'parent run identity required')
    require(context.get('release') == data['run']['release']
            and report.reference(context.get('epic')) == report.reference(data['run']['epic']),
            'parent run release/epic does not match report')
    checkouts = context.get('checkouts')
    require(isinstance(checkouts, dict) and set(checkouts) == {r['repository'] for r in data['repositories']},
            'parent checkouts must name exactly the report repositories')
    require(all(isinstance(p, str) and Path(p).is_absolute() for p in checkouts.values()),
            'parent checkout paths must be absolute')
    commit = context.get('template_commit')
    require(commit is None or (isinstance(commit, str) and re.fullmatch(r'[0-9a-f]{40}', commit)),
            'template_commit must be an immutable template SHA')
    return context


def command(args, checkout, environment=None):
    return subprocess.run(args, cwd=checkout, env=environment, stdin=subprocess.DEVNULL,
                          capture_output=True, text=True, errors='replace', check=False)


def bounded(args, checkout, environment, body=None):
    process = subprocess.Popen(args, cwd=checkout, env=environment,
                               stdin=subprocess.PIPE if body is not None else subprocess.DEVNULL,
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                               errors='replace', start_new_session=True)
    try:
        stdout, stderr = process.communicate(input=body, timeout=TIMEOUT)
    except BaseException as error:
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        try:
            process.communicate(timeout=1)
        except subprocess.TimeoutExpired:
            process.stdout.close()
            process.stderr.close()
            process.wait(timeout=1)
        if isinstance(error, subprocess.TimeoutExpired):
            raise TimeoutError(f'timeout after {TIMEOUT:g}s') from None
        raise
    return subprocess.CompletedProcess(args, process.returncode, stdout, stderr)


class ReportGitHub(report.GitHub):
    def call(self, *args, body=None):
        result = bounded([self.executable, *map(str, args)], Path.cwd(), None, body)
        if result.returncode != 0 and 'Unknown JSON field: "parent"' in result.stderr:
            raise report.ReportError('fleet-report requires GitHub CLI 2.94.0 or newer for the issue parent JSON field')
        require(result.returncode == 0, f'gh operation failed ({result.returncode}): {result.stderr.strip()}')
        return result.stdout


def git(checkout, *args):
    result = command(['git', '--no-replace-objects', *args], checkout)
    require(result.returncode == 0, f'git {args[0]} failed: {result.stderr.strip()}')
    return result.stdout.strip()


def release_checkout(row, checkout, context, gh):
    require(row['state'] in ('merged', 'no-change'), 'repository is pending merge or blocked/closed unmerged')
    require(not (checkout / git(checkout, 'rev-parse', '--git-common-dir') / 'info/grafts').is_file(),
            'grafted history cannot prove release')
    remote = git(checkout, 'remote', 'get-url', 'origin')
    remote = re.sub(r'\.git$', '', remote).rstrip('/')
    require(remote.lower() in (f'https://github.com/{row["repository"]}'.lower(),
                              f'git@github.com:{row["repository"]}'.lower()),
            'origin does not match target repository')
    live = gh.read('repo', 'view', row['repository'], '--json', 'nameWithOwner,defaultBranchRef')
    require(live['nameWithOwner'].lower() == row['repository'].lower(), 'repository identity changed')
    branch = live['defaultBranchRef']['name']
    default_ref = gh.read('api', '--method', 'GET',
                          f'repos/{row["repository"]}/git/ref/heads/{quote(branch, safe="")}')
    head = git(checkout, 'rev-parse', 'HEAD')
    require(git(checkout, 'branch', '--show-current') == branch
            and head == default_ref['object']['sha'], 'checkout is not at the live default branch')
    require(not git(checkout, 'status', '--porcelain'), 'default branch checkout is dirty')
    answers = decisions.read_yaml(checkout / '.copier-answers.yml')
    require(answers.get('_commit') in {context['release'], context.get('template_commit')} - {None},
            'default branch _commit does not equal the selected release')
    if row.get('pr') is None:
        require(row['state'] == 'no-change', 'merged repository has no PR proof')
    else:
        pr = gh.read('pr', 'view', row['pr'], '--repo', row['repository'], '--json',
                     'state,baseRefName,mergeCommit,url')
        require(pr['url'].lower() == f'https://github.com/{row["repository"]}/pull/{row["pr"]}'.lower()
                and pr['state'] == 'MERGED' and pr['baseRefName'] == branch,
                'repository PR is not merged into its default branch')
        merged = (pr.get('mergeCommit') or {}).get('oid', '')
        require(re.fullmatch(r'[0-9a-f]{40}', merged)
                and command(['git', '--no-replace-objects', 'merge-base', '--is-ancestor', merged, head],
                            checkout).returncode == 0, 'merged PR is absent from default branch')


def catalog(checkout):
    data = read_json(checkout / 'checklist-classes.json')
    require(data.get('schema_version') == 1 and isinstance(data.get('entries'), list), 'invalid catalog')
    result = {}
    for entry in data['entries']:
        key = report.string(entry.get('id'), 'catalog id')
        require(key not in result, 'duplicate catalog id')
        result[key] = entry
    return result


def observe(checkout, item, environment):
    result = bounded([str(ASSETS / 'reconcile-probe.sh'), str(checkout)], checkout, environment)
    require(result.returncode == 0, 're-probe failed to run')
    rows = json.loads(result.stdout)
    require(isinstance(rows, list), 're-probe did not return rows')
    matches = [r for r in rows if isinstance(r, dict) and r.get('item') == item]
    require(len(matches) == 1, 're-probe did not return exactly the same item')
    report.string(matches[0].get('probe'), 're-probe evidence')
    return matches[0]


def keep_approval(item, previous_approval):
    existing = item['action'].split('; approval: ')[1:]
    for evidence in previous_approval.split('; approval: ') if previous_approval else []:
        if evidence not in existing:
            item['action'] += f'; approval: {evidence}'
            existing.append(evidence)


def reconcile(row, checkout, context, approval, gh):
    decision, approved = approval
    row.pop('reconcile_reason', None)
    try:
        release_checkout(row, checkout, context, gh)
        entries = catalog(checkout)
    except (report.ReportError, OSError, ValueError, KeyError, TypeError) as error:
        if not row.get('reconcile'):
            row['reconcile_reason'] = f'pending: {error}'
        for item in row.get('reconcile', []):
            if not item['action'].startswith('applied:'):
                previous_approval = item['action'].partition('; approval: ')[2]
                item['action'] = f'pending: {error}'
                keep_approval(item, previous_approval)
        return False
    taskfile = next((checkout / name for name in ('Taskfile.yml', 'Taskfile.yaml', 'taskfile.yml',
                     'taskfile.yaml', 'Taskfile.dist.yml', 'Taskfile.dist.yaml',
                     'taskfile.dist.yml', 'taskfile.dist.yaml') if (checkout / name).is_file()), None)
    if taskfile is None:
        row.setdefault('reconcile', []).append(dict(item='audit:github:status',
            probe='fail: target has no Taskfile', action='failed', **{'class': 'observation'}))
        return True
    failed = False
    environment = os.environ | {'GH_REPO': row['repository'], 'GH_HOST': 'github.com'}
    # Only the credentials and execution context needed by a fleet-approved
    # task cross this boundary; inherited target selectors do not.
    allowed = ('PATH', 'HOME', 'GH_TOKEN', 'GITHUB_TOKEN', 'GH_CONFIG_DIR', 'XDG_CONFIG_HOME',
               'SSL_CERT_FILE', 'SSL_CERT_DIR', 'SYSTEMROOT',
               'HTTPS_PROXY', 'https_proxy', 'NO_PROXY', 'no_proxy')
    approval_env = {key: os.environ[key] for key in allowed if key in os.environ}
    approval_env.update(GH_REPO=row['repository'], GH_HOST='github.com')
    evidence = json.dumps({'approved_classes': approved, 'decision_id': decision['id'],
                           'approved_by': decision['approved_by'], 'approved_on': decision['approved_on']},
                          sort_keys=True, separators=(',', ':'))
    write_exits = {}
    for item in row.get('reconcile', []):
        previous_approval = item['action'].partition('; approval: ')[2]
        try:
            entry = entries.get(item['item'])
            if item['class'] == 'observation':
                continue
            if not entry or entry.get('class') != item['class']:
                item['action'] = 'refused: item/class does not match target catalog'
            elif item['probe'].startswith('pass:') and item['class'] not in approved:
                if not item['action'].startswith('applied:'):
                    item['action'] = 'none'
            elif item['class'] not in ('agent-apply', 'agent-apply-with-fleet-approval'):
                item['action'] = f'refused: class {item["class"]} is never writable'
            elif item['class'] not in approved:
                item['action'] = f'refused: class {item["class"]} is not pre-approved for this release'
            elif entry.get('write_task') is None:
                item['action'] = 'refused: catalog write_task is null'
            elif not isinstance(entry['write_task'], str) or not re.fullmatch(r'task [A-Za-z][A-Za-z0-9:_-]*', entry['write_task']):
                item['action'] = 'refused: catalog write_task must name one task without arguments'
            elif item['probe'].startswith('pass:'):
                if not item['action'].startswith('applied:'):
                    item['action'] = 'none'
            elif not item['probe'].startswith('fail:'):
                item['action'] = 'refused: probe does not prove a failed item'
            else:
                task = entry['write_task'].split(' ')[1]
                fleet_approval = item['class'] == 'agent-apply-with-fleet-approval'
                task_env = approval_env if fleet_approval else environment
                task_key = (task, item['class'])
                try:
                    observed = observe(checkout, item['item'], task_env)
                    require(observed.get('class') == item['class'], 'pre-write re-probe class changed')
                    probe = observed['probe']
                    if probe.startswith('pass:'):
                        item['probe'] = probe
                        if task_key in write_exits:
                            write_exit = write_exits[task_key]
                            applied = write_exit == 0
                            item['action'] = f'{"applied" if applied else "failed"}: {entry["write_task"]}; exit {write_exit}; re-probed'
                            if fleet_approval:
                                item['action'] += f'; approval: {evidence}'
                            failed |= not applied
                        elif not item['action'].startswith('applied:'):
                            item['action'] = 'none'
                        continue
                    require(probe.startswith('fail:'), f'pre-write re-probe did not prove failure: {probe}')
                    item['probe'] = probe
                except Interrupted as error:
                    item['action'] = f'failed: pre-write re-probe: {error}'
                    raise
                except (report.ReportError, OSError, ValueError, KeyError, TypeError, TimeoutError) as error:
                    item['action'] = f'failed: pre-write re-probe unavailable: {error}'
                    failed = True
                    continue
                if task_key not in write_exits:
                    try:
                        args = ['task', '--taskfile', str(taskfile), '--exit-code', task]
                        if fleet_approval:
                            args += ['--', '--repo', row['repository'], '--yes']
                        result = bounded(args, checkout, task_env)
                        write_exits[task_key] = result.returncode
                    except Interrupted as error:
                        item['action'] = f'failed: {entry["write_task"]}; {error}'
                        if fleet_approval:
                            item['action'] += f'; approval: {evidence}'
                        raise
                    except TimeoutError as error:
                        write_exits[task_key] = str(error)
                    except OSError:
                        write_exits[task_key] = 127
                write_exit = write_exits[task_key]
                # Re-probe even when the write reports failure: it may have partially applied.
                try:
                    observed = observe(checkout, item['item'], approval_env if fleet_approval else environment)
                    require(observed.get('class') == item['class'], 're-probe class changed')
                    item['probe'] = observed['probe']
                    applied = write_exit == 0 and item['probe'].startswith('pass:')
                    item['action'] = f'{"applied" if applied else "failed"}: {entry["write_task"]}; exit {write_exit}; re-probed'
                except Interrupted as error:
                    item['action'] = f'failed: {entry["write_task"]}; exit {write_exit}; re-probe: {error}'
                    if fleet_approval:
                        item['action'] += f'; approval: {evidence}'
                    raise
                except (report.ReportError, OSError, ValueError, KeyError, TypeError, TimeoutError) as error:
                    applied = False
                    item['probe'] = f'unknown: {error}'
                    item['action'] = f'failed: {entry["write_task"]}; exit {write_exit}; re-probe unavailable: {error}'
                if fleet_approval:
                    item['action'] += f'; approval: {evidence}'
                failed |= not applied
        finally:
            keep_approval(item, previous_approval)
    try:
        audit = bounded(['task', '--taskfile', str(taskfile), '--color=false', '--silent', '--exit-code',
                         '--output=interleaved', 'audit:github', '--', '--issue'], checkout, environment)
        status = audit.returncode
        lines = audit.stdout.splitlines()
        if os.environ.get('GITHUB_ACTIONS') == 'true' and status == 1:
            task_error = audit.stderr.rstrip('\n').rsplit('\n', 1)[-1]
            match = re.fullmatch(r'task: Failed to run task "([^"]+)": exit status 1', task_error)
            if match and lines and lines[-1] == f"::error title=Task '{match[1]}' failed::exit status 1":
                lines.pop()
        try:
            rows = [json.loads(line) for line in lines if line.strip()]
            drift = (bool(rows) and all(isinstance(r, dict) and isinstance(r.get('id'), str)
                     and isinstance(r.get('class'), str) and isinstance(r.get('reason'), str)
                     and r.get('result') in ('pass', 'fail', 'manual', 'unknown') for r in rows)
                     and any(r['result'] == 'fail' for r in rows))
        except ValueError:
            drift = False
        published = status == 0 or (status == 1 and drift and 'Traceback (most recent call last):' not in audit.stderr)
    except Interrupted as error:
        row.setdefault('reconcile', []).append(dict(item='audit:github:status', probe=f'unknown: {error}',
                                                    action=f'failed: {error}', **{'class': 'observation'}))
        raise
    except TimeoutError as error:
        status = str(error)
        published = False
    except OSError:
        status = 127
        published = False
    row.setdefault('reconcile', []).append(dict(item='audit:github:status',
        probe=f'{"pass" if published else "fail"}: status issue publication exited {status}',
        action='applied' if published else 'failed', **{'class': 'observation'}))
    return failed or not published


def run():
    global TIMEOUT
    parser = argparse.ArgumentParser(description='Run release-approved writes from a parent-owned fleet run')
    parser.add_argument('--parent-run', required=True, type=Path)
    parser.add_argument('--run-id', required=True)
    parser.add_argument('--input', required=True, type=Path)
    parser.add_argument('--decisions', required=True, type=Path)
    parser.add_argument('--output', required=True, type=Path)
    parser.add_argument('--timeout', type=float, default=300, help='per task or probe timeout in seconds')
    args = parser.parse_args()
    checkpoint_ready = False
    try:
        data = report.validate(read_json(args.input))
        context = parent_context(args.parent_run, args.run_id, data)
        require(0 < args.timeout < float('inf'), 'timeout must be positive and finite')
        TIMEOUT = args.timeout
        destinations = (Path(os.path.abspath(args.output)), args.output.resolve())
        require(all(not destination.is_relative_to(root) for p in context['checkouts'].values()
                    for root in (Path(os.path.abspath(p)), Path(p).resolve()) for destination in destinations),
                'output must be outside every target checkout')
        require(os.environ.get('GH_HOST', 'github.com') == 'github.com', 'only github.com is supported')
        approval = decisions.ruling_by_key(decisions.load(args.decisions), context['release'], 'reconcile_classes')
        # Prove directory creation and destination access before any write task.
        # Appending opens an existing snapshot without truncating its evidence.
        with tempfile.TemporaryFile(dir=args.output.parent), args.output.open('a', encoding='utf-8'):
            pass
        checkpoint_ready = True
        # The parent supplies trusted default-branch checkouts, never a lane's branch.
        # One parent invocation processes repositories serially, including across owners.
        gh = report.GitHub('gh')
        failed = False
        for row in sorted(data['repositories'], key=lambda r: r['repository'].lower()):
            row['reconcile'] = [r for r in row.get('reconcile', []) if r['item'] != 'audit:github:status']
            try:
                failed |= reconcile(row, Path(context['checkouts'][row['repository']]), context, approval, gh)
            except Interrupted as error:
                if not any(item['item'] == 'audit:github:status' for item in row['reconcile']):
                    row['reconcile'].append(dict(item='audit:github:status', probe=f'not run: {error}',
                                                 action='pending', **{'class': 'observation'}))
                save(args.output, data)
                return 1
            except Exception as error:
                reason = f'{type(error).__name__}: {error}'
                if not row['reconcile']:
                    row['reconcile'].append(dict(item='audit:github', probe=f'unknown: {reason}',
                                                  action='failed', **{'class': 'observation'}))
                for item in row['reconcile']:
                    previous_approval = item['action'].partition('; approval: ')[2]
                    item['action'] = f'failed: {reason}'
                    keep_approval(item, previous_approval)
                failed = True
            # Keep each repository's observed effects even if a later one fails.
            save(args.output, data)
        report.write(data, ReportGitHub('gh'))
        return 1 if failed else 0
    except Interrupted as error:
        if checkpoint_ready:
            save(args.output, data)
        print(f'reconcile-apply: {error}', file=sys.stderr)
        return 1
    except (report.ReportError, decisions.Invalid, OSError, ValueError, KeyError, TypeError,
            subprocess.SubprocessError) as error:
        print(f'reconcile-apply: {error}', file=sys.stderr)
        return 2

def main():
    previous = {}
    try:
        for signum in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP, signal.SIGQUIT):
            previous[signum] = signal.signal(signum, interrupted)
        return run()
    finally:
        for signum, handler in previous.items():
            signal.signal(signum, handler)


sys.exit(main())
PY
