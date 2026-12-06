#!/usr/bin/env python3
"""Build a fleet issue slate; the parent owns approvals and orchestration.

Python 3.9+, Mike Farah yq v4, gh, and the existing track-work/triage helpers.
See ../references/fleet-run.md. No third-party Python packages are required.
"""
import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys

sys.dont_write_bytecode = True
ASSETS = Path(__file__).resolve().parent
# Mirrors the exclusion in orchestrate/assets/slate-input.mjs:77.
NON_DISPATCHABLE_LABELS = {'human', 'umbrella'}
_spec = importlib.util.spec_from_file_location('fleet_decisions', ASSETS / 'fleet-decisions.py')
decisions = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(decisions)
_spec = importlib.util.spec_from_file_location('fleet_report', ASSETS / 'fleet-report.py')
report = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(report)


def require(condition, message):
    if not condition:
        raise ValueError(message)


def repository(value):
    require(isinstance(value, str) and re.fullmatch(r'[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+', value),
            'repository must be owner/name')
    return value.lower()


def single(value, name):
    require(isinstance(value, str) and value.strip() and not re.search(r'[\x00-\x1f\x7f`<>]', value),
            f'{name} must be nonempty single-line text without Markdown delimiters')
    return value


def digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True, separators=(',', ':')).encode()).hexdigest()


def inventory_rows(data):
    require(isinstance(data, dict) and isinstance(data.get('repositories'), list),
            'inventory requires repositories list')
    selected, names = [], set()
    for row in data['repositories']:
        require(isinstance(row, dict), 'inventory row must be an object')
        name = repository(f'{row.get("owner", "")}/{row.get("repo", "")}')
        require(name not in names, f'duplicate inventory repository: {name}')
        names.add(name)
        require(type(row.get('managed')) is bool and type(row.get('runner_routing_audited')) is bool,
                f'{name}: managed and runner_routing_audited must be booleans')
        if not row['managed']:
            single(row.get('reason'), f'{name}: exclusion reason')
            continue
        require(type(row.get('wave')) is int and row['wave'] > 0, f'{name}: invalid wave')
        for field in ['project_type', 'template_commit', 'skills_pin']:
            value = row.get(field)
            # The fleet inventory allows null observations; publication cannot claim a current pin from one.
            require(value is None or isinstance(value, str), f'{name}: invalid {field}')
            require(field in row, f'{name}: missing {field}')
        selected.append(dict(row, repository=name))
    require(selected, 'inventory has no managed targets')
    return sorted(selected, key=lambda row: (row['wave'], row['repository']))


def metadata_for(metadata, repo):
    require(isinstance(metadata, dict) and isinstance(metadata.get(repo), dict), f'{repo}: missing metadata')
    entry = metadata[repo]
    require(entry.get('owner_type') in ('personal', 'organization'), f'{repo}: metadata owner_type')
    require(isinstance(entry.get('labels'), list) and 'ai-generated' in entry['labels'],
            f'{repo}: metadata must include ai-generated labels')
    for label in entry['labels']:
        single(label, 'metadata label')
        require(not label.startswith(('claim:', 'agent:', 'rigor:', 'strategy:', 'tier:', 'foreman:',
                                      'model:', 'model-family:', 'model-version:', 'model-effort:')),
                'metadata contains runtime or policy label')
    for key in ['checkout', 'impact', 'risk', 'complexity']:
        single(entry.get(key), f'{repo}: metadata {key}')
    require(Path(entry['checkout']).is_dir(), f'{repo}: metadata checkout missing')
    single(entry.get('work_type' if entry['owner_type'] == 'personal' else 'issue_type'),
           f'{repo}: metadata work/type')
    # Actual axes/vocabulary and ratings are checked by the target's shared authoring guard.
    require(all(any(label.startswith(axis + ':') for label in entry['labels'])
                for axis in entry.get('required_axes', ['area', 'layer', 'domain'])),
            f'{repo}: metadata missing classification axes')
    return entry


def observations(meta, repo):
    """Read only the parent's pinned, fetched default revision; never working files."""
    head = meta.get('snapshot_ref')
    require(isinstance(head, str) and re.fullmatch(r'[0-9a-f]{40}', head),
            f'{repo}: metadata requires immutable snapshot_ref')
    checkout = meta['checkout']
    current = command(['git', '-C', checkout, 'rev-parse', 'refs/remotes/origin/HEAD']).strip()
    require(current == head, f'{repo}: default snapshot moved; refresh metadata and inventory')
    values = []
    for name in ['.copier-answers.yml', '.skills-sync.yaml']:
        content = command(['git', '-C', checkout, 'show', f'{head}:{name}'])
        result = subprocess.run(['yq', '-o=json', '-I=0', '.'], input=content,
                                capture_output=True, text=True, check=True)
        values.append(json.loads(result.stdout, object_pairs_hook=decisions.unique_object))
        require(isinstance(values[-1], dict), f'{repo}: {name} must contain a mapping')
    require(isinstance(values[1].get('source'), dict), f'{repo}: skills source must contain a mapping')
    return values[0].get('_commit'), values[1].get('source', {}).get('ref')


def build_plan(inventory, data, metadata, fleet_repo, release):
    fleet_repo = repository(fleet_repo)
    require(isinstance(release, str) and re.fullmatch(r'v[0-9][A-Za-z0-9._-]*', release),
            'release must be an exact version tag')
    rows = inventory_rows(inventory)
    decisions.decisions_index(data)
    scope = decisions.ruling_by_key(data, release, 'scope')[1]
    selected = [r for r in rows if scope['kind'] == 'fleet'
                or (scope['kind'] == 'wave' and r['wave'] == scope['wave'])
                or (scope['kind'] == 'repository' and r['repository'] == scope['repository'].lower())]
    require(selected, 'scope selects no inventory repositories')
    rulings = {key: decisions.ruling_by_key(data, release, key)
               for key in decisions.KEYS - {'copier_answers'}}
    targets = []
    key = 'standardize-repo/v1/' + digest([fleet_repo, release])
    for row in selected:
        repo = row['repository']
        meta = metadata_for(metadata, repo)
        require(not {'epic', 'umbrella'} & set(meta['labels']),
                f'{repo}: tracking metadata must not contain epic or umbrella labels')
        current_commit, skills_pin = observations(meta, repo)
        require((current_commit, skills_pin) == (row['template_commit'], row['skills_pin']),
                f'{repo}: stale inventory observations; refresh before publication')
        answer = decisions.ruling_by_key(data, release, 'copier_answers', repo)
        for field in ['template_commit', 'skills_pin', 'project_type']:
            single(row[field], f'{repo}: {field} observation (refresh inventory first)')
        targets.append(dict(repo=repo, wave=row['wave'], project_type=row['project_type'],
                            current_commit=row['template_commit'], skills_pin=row['skills_pin'],
                            key='standardize-repo/v1/' + digest([fleet_repo, release, repo]),
                            metadata=meta, ruling_ids=sorted([v[0]['id'] for v in rulings.values()]
                                                           + [answer[0]['id']])))
    epic_metadata = metadata_for({fleet_repo: metadata.get('epic')}, fleet_repo)
    return dict(schema_version=1, fleet_repo=fleet_repo, release=release, key=key,
                inventory_digest=digest(inventory), decisions_digest=digest(data),
                epic_metadata=epic_metadata, targets=targets,
                waves=[dict(wave=n, repositories=[r['repo'] for r in targets if r['wave'] == n])
                       for n in sorted({r['wave'] for r in targets})])


def identity(plan, target=None):
    return ('Fleet target key: ' + target['key']) if target else ('Fleet run key: ' + plan['key'])


def verify_saved_repository(issue, repo):
    require((issue.get('repository_url') or '').lower() == f'https://api.github.com/repos/{repo}',
            f'saved issue transferred from {repo}; reconcile the saved run before retrying')


def verify_tracking_issue(plan, target, epic, issue):
    lines = (issue.get('body') or '').splitlines()
    require('pull_request' not in issue and lines.count(identity(plan, target)) == 1
            and f'Release: {plan["release"]}' in lines,
            'existing issue release or marker mismatch')
    if target:
        require(f'Repository: {target["repo"]}' in lines
                and f'Fleet epic: https://github.com/{plan["fleet_repo"]}/issues/{epic}' in lines,
                'existing tracking issue provenance mismatch')


def verify_report_markers(plan, epic, issue, repo, kind):
    try:
        report.region_span(issue.get('body') or '',
                           {'epic': {'repo': plan['fleet_repo'], 'number': epic}}, kind)
    except report.ReportError as exc:
        raise ValueError(f'{repo}#{issue["number"]}: {exc}; restore the {kind} report markers '
                         'and retry this run') from exc


def issue_body(plan, target=None, epic=None):
    release = plan['release']
    lines = ['## Problem', '', f'Apply harmon-init {release} through the approved fleet run.', '',
             '## Surface', '', target['repo'] if target else plan['fleet_repo'], '',
             '## Acceptance criteria', '',
             '- [ ] [CI] Apply the selected release while preserving repository customizations.',
             '- [ ] [CI] Pass repository verification and the standardize review profile.',
             '- [ ] [CI] Publish the run report and return reconciliation evidence to the parent.', '',
             '## Verify', '', 'Use standardize-repo and the existing orchestrate stage gates.', '',
             '## Out of scope', '', 'Merging, credential writes and unrelated dependency updates.', '',
             '## Provenance', '', identity(plan, target), f'Release: {release}',
             f'Inventory SHA-256: {plan["inventory_digest"]}',
             f'Decisions SHA-256: {plan["decisions_digest"]}']
    if target:
        lines += [f'Repository: {target["repo"]}', f'Current _commit: {target["current_commit"]}',
                  f'Current skills pin: {target["skills_pin"]}', f'Project type: {target["project_type"]}',
                  f'Inventory wave: {target["wave"]}', f'Ruling IDs: {", ".join(target["ruling_ids"])}',
                  f'Fleet epic: https://github.com/{plan["fleet_repo"]}/issues/{epic}']
    if epic:
        kind = 'repository' if target else 'fleet'
        prefix = f'fleet-report:{plan["fleet_repo"]}#{epic}:{kind}'
        lines += ['', f'<!-- {prefix}:begin -->', f'<!-- {prefix}:end -->']
    return '\n'.join(lines) + '\n'


def command(args, cwd=None, payload=None):
    if args and args[0] == 'gh':
        require(os.environ.get('GH_HOST', 'github.com').lower() == 'github.com',
                'GH_HOST must be github.com for fleet runs')
    return subprocess.run(args, cwd=cwd, input=None if payload is None else json.dumps(payload),
                          text=True, capture_output=True, check=True).stdout


def api(endpoint, method='GET', payload=None, pages=False):
    args = ['gh', 'api', '--method', method, endpoint]
    if pages:
        args += ['--paginate', '--slurp']
    if payload is not None:
        args += ['--input', '-']
    value = json.loads(command(args, payload=payload))
    return [item for page in value for item in page] if pages else value


def helper(skills, skill, name):
    for root in [skills / skill, skills / 'universal' / skill]:
        path = root / 'assets' / name
        if path.is_file():
            return str(path)
    raise ValueError(f'missing shared helper: {skill}/assets/{name}')


def authored(plan, target, body, title, output, skills, number=None):
    repo = target['repo'] if target else plan['fleet_repo']
    meta = target['metadata'] if target else plan['epic_metadata']
    body_file = output / ('draft-' + digest([repo, title]) + '.md')
    body_file.write_text(body)
    labels = list(meta['labels'])
    if not target and 'epic' not in labels:
        labels = [label for label in labels if label != 'umbrella']
        labels.append('epic')
    if meta['owner_type'] == 'personal':
        labels += [f'{k}:{meta[k]}' for k in ['impact', 'risk', 'complexity']]
    check = [helper(skills, 'track-work', 'check-issue-metadata.sh'), '--repo', repo,
             '--repo-root', meta['checkout'], '--owner-type', meta['owner_type'],
             '--title', title, '--body-file', str(body_file), '--agent-authored']
    if meta['owner_type'] == 'personal':
        check += ['--work-type-label', meta['work_type']]
    else:
        check += ['--issue-type', meta['issue_type']]
        for key in ['impact', 'risk', 'complexity']:
            check += ['--' + key, meta[key]]
    for label in labels:
        check += ['--label', label]
    command(['bash', *check])
    if meta['owner_type'] == 'personal':
        labels.append(meta['work_type'])
    # Verify the exact gh argv against the receipt before executing it. API creation would evade that binding.
    args = ['gh', 'issue', 'edit' if number else 'create']
    if number:
        args += [str(number)]
    args += ['--repo', repo, '--title', title, '--body-file', str(body_file)]
    if not number:
        for label in labels:
            args += ['--label', label]
        if meta['owner_type'] == 'organization':
            args += ['--type', meta['issue_type']]
    command(['bash', helper(skills, 'track-work', 'verify-issue-receipt.sh'), '--', *args])
    return args, meta, labels


def save(path, state):
    candidate = path.with_suffix('.tmp')
    candidate.write_text(json.dumps(state, indent=2) + '\n')
    candidate.replace(path)


def publish(plan, output, skills, approve_plan=None):
    """One parent writer. Journal confirmed creates before any follow-up read."""
    require(os.environ.get('GH_HOST', 'github.com').lower() == 'github.com',
            'GH_HOST must be github.com for fleet runs')
    output, skills = Path(output), Path(skills)
    (output / 'handoff.json').unlink(missing_ok=True)
    require(plan.get('schema_version') == 1, 'invalid run plan')
    require(approve_plan == digest(plan), 'explicit approval must match the reviewed plan digest')
    for target in plan['targets']:
        metadata_for({target['repo']: target['metadata']}, target['repo'])
    metadata_for({plan['fleet_repo']: plan['epic_metadata']}, plan['fleet_repo'])
    for skill, name in [('track-work', 'check-issue-metadata.sh'),
                        ('track-work', 'verify-issue-receipt.sh')]:
        helper(skills, skill, name)
    output.mkdir(parents=True, exist_ok=True)
    state_file = output / 'run-state.json'
    state = json.loads(state_file.read_text()) if state_file.exists() else dict(key=plan['key'], issues={}, links=[])
    require(state.get('key') == plan['key'], 'output directory belongs to another fleet release')
    require(isinstance(state.get('issues'), dict) and isinstance(state.get('links'), list), 'invalid run state')
    state.pop('published_plan_digest', None)
    save(state_file, state)
    for key, saved in state['issues'].items():
        require(isinstance(saved, dict), 'invalid saved issue reservation')
        saved_repo = repository(saved.get('repo'))
        expected_key = ('Fleet target key: standardize-repo/v1/'
                        + digest([plan['fleet_repo'], plan['release'], saved_repo]))
        require((key == expected_key or (key == identity(plan) and saved_repo == plan['fleet_repo']))
                and ((type(saved.get('number')) is int and saved['number'] > 0)
                     or saved.get('pending') is True), 'invalid saved issue reservation')
    # Check current plan names: GitHub redirects old repository names.
    for repo in {plan['fleet_repo'], *(t['repo'] for t in plan['targets'])}:
        canonical = api(f'repos/{repo}').get('full_name', '')
        require(isinstance(canonical, str) and canonical.lower() == repo,
                f'repository {repo} was renamed to {canonical}; reconcile the saved run before retrying')
    actor = api('user').get('id')
    require(type(actor) is int and actor > 0, 'authenticated GitHub user identity unavailable')
    # No lock/supervisor: the runbook requires one parent publisher per output directory.
    def ensure(target=None):
        repo = target['repo'] if target else plan['fleet_repo']
        key = identity(plan, target)
        listed = api(f'repos/{repo}/issues?state=all&per_page=100', pages=True)
        matches = {i['number']: i for i in listed if 'pull_request' not in i
                   and key in (i.get('body') or '').splitlines()}
        saved = state['issues'].get(key)
        if saved and saved.get('number'):
            current = api(f'repos/{repo}/issues/{saved["number"]}')
            require('pull_request' not in current and key in (current.get('body') or '').splitlines(),
                    'saved issue identity no longer matches live issue')
            verify_saved_repository(current, repo)
            matches[current['number']] = current
        require(len(matches) <= 1, f'duplicate issue marker: {key}')
        epic = state['issues'][identity(plan)]['number'] if target else None
        title = f'(standardize): Apply harmon-init {plan["release"]}' if target else \
                f'(fleet): Standardize to harmon-init {plan["release"]}'
        if matches:
            issue = next(iter(matches.values()))
            verify_tracking_issue(plan, target, epic, issue)
            if target:
                verify_report_markers(plan, epic, issue, repo, 'repository')
            author = (issue.get('user') or {}).get('id')
            require(type(author) is int and author > 0 and
                    (author == actor or (saved and author == saved.get('author_id'))),
                    'issue marker author is not the authenticated user or recorded author; reconcile the issue')
            if target is None:
                require(any((label.get('name') if isinstance(label, dict) else label) == 'epic'
                            for label in issue.get('labels', [])),
                        'reused fleet issue lacks epic label; restore the epic label before retrying')
        else:
            body = issue_body(plan, target, epic)
            args, _, _ = authored(plan, target, body, title, output, skills)
            # A failed create is ambiguous: preserve a reservation before requesting it and stop on retry.
            require(not saved or not saved.get('pending'), 'unresolved create; reconcile the saved reservation')
            state['issues'][key] = dict(repo=repo, pending=True)
            save(state_file, state)
            url = command(args).strip()
            require(re.fullmatch(r'https://github.com/' + re.escape(repo) + r'/issues/[1-9][0-9]*', url,
                                 flags=re.IGNORECASE),
                    'create response unverified; reconcile reservation before retry')
            number = int(url.rsplit('/', 1)[1])
            state['issues'][key] = dict(repo=repo, number=number, author_id=actor)
            save(state_file, state)
            issue = api(f'repos/{repo}/issues/{number}')
            require(key in (issue.get('body') or '').splitlines(), 'created issue marker missing')
        author = (issue.get('user') or {}).get('id')
        require(type(author) is int and author > 0, 'created issue author identity unavailable')
        state['issues'][key] = dict(repo=repo, number=issue['number'], author_id=author)
        save(state_file, state)
        return issue

    epic = ensure()
    prefix = f'fleet-report:{plan["fleet_repo"]}#{epic["number"]}:fleet'
    begin, end = f'<!-- {prefix}:begin -->', f'<!-- {prefix}:end -->'
    body = epic['body']
    if begin not in body and end not in body:
        body += f'\n{begin}\n{end}\n'
        args, _, _ = authored(plan, None, body, epic['title'], output, skills, epic['number'])
        latest = api(f'repos/{plan["fleet_repo"]}/issues/{epic["number"]}')
        require(latest['body'] == epic['body'], 'epic changed during marker initialization')
        command(args)
        require(api(f'repos/{plan["fleet_repo"]}/issues/{epic["number"]}')["body"] == body,
                'epic marker initialization not verified')
    else:
        verify_report_markers(plan, epic['number'], epic, plan['fleet_repo'], 'fleet')
    children = api(f'repos/{plan["fleet_repo"]}/issues/{epic["number"]}/sub_issues?per_page=100', pages=True)
    child_ids = {i['id'] for i in children}
    issues, waves, unlinked = [], [], []
    for target in plan['targets']:
        issue = ensure(target)
        ref = f'{target["repo"]}#{issue["number"]}'
        issues.append(ref)
        if issue['id'] not in child_ids:
            require(issue['id'] not in state['links'],
                    'saved sub-issue link is not visible; re-attach the child to the epic and retry this run')
            try:
                api(f'repos/{plan["fleet_repo"]}/issues/{epic["number"]}/sub_issues', 'POST',
                    dict(sub_issue_id=issue['id']))
                child_ids.add(issue['id'])
            except subprocess.CalledProcessError as error:
                # Only the explicit capability refusal has the spec's tracked-list fallback.
                # Permission, duplicate-parent and unknown failures remain failures.
                message = error.stderr or ''
                if 'HTTP 422' not in message or 'Sub-issues are not supported across organizations' not in message:
                    raise
                unlinked.append(ref)
        state['links'] = sorted(set(state['links']) | child_ids)
        save(state_file, state)
    verified = api(f'repos/{plan["fleet_repo"]}/issues/{epic["number"]}/sub_issues?per_page=100', pages=True)
    require(child_ids <= {i['id'] for i in verified}, 'sub-issue links not verified')
    for wave in plan['waves']:
        waves.append(dict(wave=wave['wave'], issues=[ref for ref in issues if ref.rsplit('#', 1)[0]
                                                   in wave['repositories']]))
    if unlinked:
        live = api(f'repos/{plan["fleet_repo"]}/issues/{epic["number"]}')
        lines = [f'Fleet target: https://github.com/{ref.replace("#", "/issues/")}' for ref in issues]
        additions = [line for line in lines if line not in live['body'].splitlines()]
        if additions:
            body = live['body'] + '\n' + '\n'.join(additions) + '\n'
            args, _, _ = authored(plan, None, body, live['title'], output, skills, epic['number'])
            require(api(f'repos/{plan["fleet_repo"]}/issues/{epic["number"]}')['body'] == live['body'],
                    'epic changed during tracked-list initialization')
            command(args)
            require(api(f'repos/{plan["fleet_repo"]}/issues/{epic["number"]}')['body'] == body,
                    'tracked list not verified')
    result = dict(profile='standardize-repo', input=dict(kind='list',
                  urls=[f'https://github.com/{ref.replace("#", "/issues/")}' for ref in issues]),
                  issues=issues, waves=waves, unlinked=unlinked, dispatch_ready=False,
                  classification_notice="classification is completed and verified by the operator's supervised steps; this tool does not verify it",
                  classification_commands=classification_commands(plan, issues, epic['number']))
    save(output / 'handoff.json', result)
    state['published_plan_digest'] = digest(plan)
    save(state_file, state)
    return result


def classification_commands(plan, issues, epic):
    """Print repository-local advisory steps for the approved issues."""
    commands = []
    entries = [(target['repo'], target['metadata'], issue)
               for target, issue in zip(plan['targets'], issues)]
    if plan['epic_metadata']['owner_type'] == 'organization':
        entries.append((plan['fleet_repo'], plan['epic_metadata'], f"{plan['fleet_repo']}#{epic}"))
    for repo, meta, issue in entries:
        checkout = Path(meta['checkout']).resolve()
        note = (f"Advisory: classify {issue} with Impact={meta['impact']}, Risk={meta['risk']}, "
                f"Complexity={meta['complexity']}; preserve existing values and verify derived Tier; "
                "an execute run writes labels, native Issue Types, and the rolling report in the repository.")
        commands.append(note)
        scan = None
        for root in (checkout / '.agents/skills', checkout / '.claude/skills', checkout / 'ai/skills/universal'):
            try:
                candidate = Path(helper(root, 'triage', 'triage-scan.sh'))
            except ValueError:
                continue
            if os.access(candidate, os.X_OK):
                scan = candidate
                break
        if scan:
            commands.append(f"cd {shlex.quote(str(checkout))} && " +
                            shlex.join([str(scan), '--repo', repo, '--all']))
        else:
            commands.append(f'{issue}: no executable vendored triage scan found in {checkout}.')
        wrapper = checkout / 'scripts/triage.sh'
        taskfile = next((checkout / name for name in ('Taskfile.yml', 'Taskfile.yaml',
                        'taskfile.yml', 'taskfile.yaml') if (checkout / name).is_file()), None)
        has_task = False
        if taskfile and wrapper.is_file() and os.access(wrapper, os.X_OK):
            try:
                parsed = subprocess.run(['yq', '-o=json', '-I=0', '.'], input=taskfile.read_text(),
                                        capture_output=True, text=True, check=True, timeout=10)
                doc = json.loads(parsed.stdout)
                has_task = isinstance(doc, dict) and isinstance(doc.get('tasks'), dict) and 'triage' in doc['tasks']
            except (OSError, UnicodeError, ValueError, subprocess.SubprocessError):
                pass  # An unreadable or malformed Taskfile cannot prove a supervised entry point.
        if has_task:
            commands.append(shlex.join(['task', '--dir', str(checkout), 'triage', '--', '--execute', note]))
        else:
            commands.append(f'{issue}: no supervised write entry point; this issue stays unclassified until one is adopted.')
    return commands


def evaluate_issue(target, row, scan, skills):
    """Return the missing facts for one live scan row."""
    meta = target['metadata']
    missing = []
    expected_owner = 'Organization' if meta['owner_type'] == 'organization' else 'User'
    if scan.get('owner_type') != expected_owner:
        missing.append('owner-type')
    labels = set(row.get('labels', []))
    if {label.lower() for label in labels} & NON_DISPATCHABLE_LABELS:
        missing.append('non-dispatchable-label')
    expected_labels = set(meta['labels'])
    if meta['owner_type'] == 'personal':
        expected_labels.add(meta['work_type'])
        if row.get('work_type') != [meta['work_type']]:
            missing.append('work-type')
    elif row.get('native_type_state') != 'set' or row.get('native_type') != meta['issue_type']:
        missing.append('issue-type')
    if not expected_labels <= labels:
        missing.append('expected-labels')
        missing.extend(sorted(expected_labels - labels))
    if row.get('required_missing') != []:
        missing.append('required-axes')
        missing.extend(row.get('required_missing') or ['unknown-required-axes'])
    classification = row.get('classification', {})
    for axis in ('impact', 'risk', 'complexity'):
        fact = classification.get(axis, {})
        if fact.get('state') != 'set' or fact.get('value') != meta[axis]:
            missing.append(axis)
    tiers = classification.get('tier', [])
    if len(tiers) != 1 or tiers[0] not in scan.get('classification_axes', {}).get('tier_values', []):
        missing.append('tier')
    if any(flag.startswith('tier-') for flag in row.get('flags', [])):
        missing.append('tier-flags')
    if len(tiers) == 1:
        reader = helper(skills, 'dev-flow-support', 'devflow-policy.mjs')
        proc = subprocess.run(['node', reader, 'resolve', '--policy', str(Path(meta['checkout']) / '.devflow.toml'),
                               '--risk=' + meta['risk'], '--complexity=' + meta['complexity'], '--json'],
                              capture_output=True, text=True)
        resolution = json.loads(proc.stdout).get('issue_tier', {})
        if resolution.get('status') != 'derived' or resolution.get('tier') != tiers[0]:
            missing.append('tier-derived')
    return missing


def status(plan, output, skills):
    """Read live classification for precisely the published plan."""
    output = Path(output)
    (output / 'handoff.json').unlink(missing_ok=True)
    state = json.loads((output / 'run-state.json').read_text())
    require(state.get('key') == plan['key'] and state.get('published_plan_digest') == digest(plan),
            'current plan does not match successful publication')
    epic = state.get('issues', {}).get(identity(plan), {}).get('number')
    require(type(epic) is int and epic > 0, 'missing recorded fleet epic')
    live_epic = api(f'repos/{plan["fleet_repo"]}/issues/{epic}')
    verify_saved_repository(live_epic, plan['fleet_repo'])
    verify_tracking_issue(plan, None, None, live_epic)
    require(live_epic.get('state') == 'open', 'fleet epic is closed; reopen it and run status again')
    verify_report_markers(plan, epic, live_epic, plan['fleet_repo'], 'fleet')
    scans, issues, waves, details = {}, [], [], []
    for target in plan['targets']:
        issue_status = 'pending'
        saved = state['issues'].get(identity(plan, target), {})
        require(saved.get('repo') == target['repo'] and type(saved.get('number')) is int,
                'missing recorded tracking issue')
        ref = f'{target["repo"]}#{saved["number"]}'
        issues.append(ref)
        missing = ['closed']
        live = api(f'repos/{target["repo"]}/issues/{saved["number"]}')
        verify_saved_repository(live, saved['repo'])
        verify_tracking_issue(plan, target, epic, live)
        verify_report_markers(plan, epic, live, target['repo'], 'repository')
        if live.get('state') == 'open':
            if target['repo'] not in scans:
                scans[target['repo']] = json.loads(command(['bash', helper(skills, 'triage', 'triage-scan.sh'),
                                                            '--all', '--repo', target['repo']], cwd=target['metadata']['checkout']))
            scan = scans[target['repo']]
            rows = [row for row in scan.get('open', []) if row.get('number') == saved['number']]
            require(len(rows) == 1, f'{ref}: missing or duplicate scan row')
            missing = evaluate_issue(target, rows[0], scan, skills)
        if not missing:
            issue_status = 'complete'
        detail = dict(issue=ref, state=issue_status, missing=missing)
        if missing == ['closed']:
            detail['recovery'] = (f'Reopen {ref} then re-publish, or narrow the plan to exclude '
                                  f'{target["repo"]} then re-publish.')
        details.append(detail)
    for wave in plan['waves']:
        waves.append(dict(wave=wave['wave'], issues=[ref for ref in issues if ref.rsplit('#', 1)[0]
                                                     in wave['repositories']]))
    result = dict(profile='standardize-repo', input=dict(kind='list',
                  urls=[f'https://github.com/{ref.replace("#", "/issues/")}' for ref in issues]),
                  issues=issues, waves=waves, details=details,
                  dispatch_ready=all(item['state'] == 'complete' for item in details))
    save(output / 'handoff.json', result)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('phase', choices=['inventory', 'plan', 'publish', 'status'])
    parser.add_argument('--inventory', required=True)
    parser.add_argument('--decisions')
    parser.add_argument('--metadata')
    parser.add_argument('--fleet-repo')
    parser.add_argument('--release')
    parser.add_argument('--approve-plan', help='operator-supplied digest printed by the reviewed plan phase')
    parser.add_argument('--output', type=Path)
    parser.add_argument('--skills-root', type=Path, default=(ASSETS.parents[1]
                        if (ASSETS.parents[1] / 'track-work').is_dir() else ASSETS.parents[2]))
    args = parser.parse_args()
    args.skills_root = args.skills_root.resolve()
    if args.phase in ('plan', 'publish', 'status') and args.output:
        (args.output / 'handoff.json').unlink(missing_ok=True)
    data = decisions.read_yaml(args.inventory)
    if args.phase == 'inventory':
        result = dict(repositories=[dict(repository=r['repository'], wave=r['wave'])
                                    for r in inventory_rows(data)])
    else:
        require(all([args.decisions, args.metadata, args.fleet_repo, args.release, args.output]),
                'plan/publish require decisions, metadata, fleet-repo, release and output')
        metadata = decisions.read_yaml(args.metadata)
        plan = build_plan(data, decisions.load(args.decisions), metadata,
                          args.fleet_repo, args.release)
        args.output.mkdir(parents=True, exist_ok=True)
        if args.phase == 'plan':
            save(args.output / 'plan.json', plan)
            result = dict(plan, plan_digest=digest(plan))
        else:
            reviewed = args.output / 'plan.json'
            require(reviewed.exists() and json.loads(reviewed.read_text()) == plan,
                    'inputs changed or no reviewed plan; run plan again before publish')
            result = (publish(plan, args.output, args.skills_root, args.approve_plan)
                      if args.phase == 'publish' else status(plan, args.output, args.skills_root))
    print(json.dumps(result, indent=2))
    for line in result.get('classification_commands', []):
        print(line, file=sys.stderr)


if __name__ == '__main__':
    try:
        main()
    except (ValueError, decisions.Invalid, OSError, subprocess.SubprocessError) as error:
        print(f'fleet-run: {error}', file=sys.stderr)
        if isinstance(error, subprocess.CalledProcessError):
            print((error.stderr or error.stdout or '').rstrip(), file=sys.stderr)
        sys.exit(1)
