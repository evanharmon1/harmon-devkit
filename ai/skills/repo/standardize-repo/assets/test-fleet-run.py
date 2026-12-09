#!/usr/bin/env python3
"""Offline fleet builder contracts; fake executables prohibit live GitHub calls."""
import importlib.util
import copy
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
import re
import shlex
import shutil
import socket
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import types
import unittest
import unittest.mock

sys.dont_write_bytecode = True
ASSETS = Path(__file__).resolve().parent


class FleetRunTest(unittest.TestCase):
    def setUp(self):
        spec = importlib.util.spec_from_file_location('fleet_run', ASSETS / 'fleet-run.py')
        self.run = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.run)
        self.tmp = tempfile.TemporaryDirectory(prefix='fleet-run-')
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.inventory = {'repositories': [
            dict(owner='orchard', repo='web', managed=True, runner_routing_audited=False,
                 project_type='web', wave=4, template_commit='old-a', skills_pin='v1'),
            dict(owner='tools', repo='kit', managed=True, runner_routing_audited=False,
                 project_type='general', wave=2, template_commit='old-b', skills_pin='v2'),
            dict(owner='archive', repo='relic', managed=False, runner_routing_audited=False,
                 reason='v2 test relic.'),
            dict(owner='archive', repo='retired', managed=False, runner_routing_audited=False,
                 reason='Deprecated.'),
            dict(owner='routing', repo='only', managed=False, runner_routing_audited=True,
                 reason='Not a managed target.')]
        }
        self.decisions = {'schema_version': 1, 'fleet': [], 'releases': {}}
        self.rows = [dict(repository=f'{r["owner"]}/{r["repo"]}', wave=r['wave'])
                     for r in self.inventory['repositories'] if r['managed']]
        answers = self.run.decisions.question_answers(self.decisions, 'v3', self.rows)
        self.decision_file = self.root / 'decisions.json'
        self.run.decisions.write_answers(self.decision_file, self.decisions, 'v3', answers,
                                         'maintainer', '2026-12-02')
        self.decisions = json.loads(self.decision_file.read_text())
        self.metadata = {}
        for repo in ['fleet/home', 'orchard/web', 'tools/kit']:
            checkout = self.root / repo.replace('/', '-')
            checkout.mkdir()
            scan = checkout / '.agents/skills/triage/assets/triage-scan.sh'
            scan.parent.mkdir(parents=True)
            scan.write_text('#!/bin/sh\nprintf "scan %s\\n" "$*"\n')
            scan.chmod(0o755)
            self.metadata[repo] = dict(snapshot_ref='a' * 40, checkout=str(checkout), owner_type='personal',
                                       work_type='task', labels=['ai-generated', 'area:tooling',
                                       'layer:integration', 'domain:delivery'],
                                       impact='medium', risk='low', complexity='s')
        for row in self.inventory['repositories']:
            if row['managed']:
                checkout = Path(self.metadata[f"{row['owner']}/{row['repo']}"]['checkout'])
                (checkout / '.copier-answers.yml').write_text(json.dumps({'_commit': row['template_commit']}))
                (checkout / '.skills-sync.yaml').write_text(json.dumps({'source': {'ref': row['skills_pin']}}))
        self.metadata['epic'] = copy.deepcopy(self.metadata['fleet/home'])
        self.metadata['epic']['labels'] += ['epic']
        self.fake_tools()

    def fake_tools(self):
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        fake = self.bin / 'gh'
        fake.write_text('''#!/usr/bin/env python3
import json, os, sys
from urllib.request import build_opener, ProxyHandler
from pathlib import Path
p=Path(os.environ['FAKE_STORE']); s=json.loads(p.read_text()); a=sys.argv[1:]
with open(os.environ['FAKE_LOG'], 'a') as f: f.write(json.dumps(a)+'\\n')
def value(k): return a[a.index(k)+1]
if a[:2] in (['issue','create'], ['issue','edit']):
 repo=value('--repo'); body=Path(value('--body-file')).read_text(); title=value('--title')
 if a[1]=='create':
  n=s['next']; s['next']+=1; s['creates']+=1
  labels=[a[i+1] for i,x in enumerate(a) if x=='--label']
  s['issues'].setdefault(repo,{})[str(n)]=dict(number=n,id=n+1000,body=body,title=title,state='open',labels=labels,user=dict(id=s.get('actor',1)),repository_url='https://api.github.com/repos/'+repo)
 else:
  n=int(a[2]); s['issues'][repo][str(n)].update(body=body,title=title)
 p.write_text(json.dumps(s)); print('https://github.com/'+(repo.title() if s.get('canonical_case') else repo)+'/issues/'+str(n)); sys.exit(0)
method=value('--method'); endpoint=next(x for x in a if x.startswith('repos/') or x == 'user')
if endpoint == os.environ.get('FAKE_REDIRECT_ENDPOINT'):
 print(build_opener(ProxyHandler({})).open(os.environ['FAKE_REDIRECT_URL'], timeout=5).read().decode()); sys.exit(0)
if endpoint == 'user': print(json.dumps(dict(id=s.get('actor',1)))); sys.exit(0)
parts=endpoint.split('/'); repo='/'.join(parts[1:3]); tail='/'.join(parts[3:]).split('?')[0]
if repo in s.get('unavailable_repos',[]):
 print('HTTP 404 repository unavailable',file=sys.stderr); sys.exit(1)
def finish(value):
 p.write_text(json.dumps(s)); print(json.dumps(value)); sys.exit(0)
if not tail: finish(dict(full_name=s.get('renames',{}).get(repo,repo)))
if tail=='issues' and method=='GET':
 rows=[] if s.get('lag') else list(s['issues'].get(repo, {}).values())
 if 'state=all' not in endpoint: rows=[i for i in rows if i['state']=='open']
 finish([rows[:1],rows[1:]] if '--paginate' in a else [rows[:1]])
if tail=='issues' and method=='POST':
 data=json.load(sys.stdin); n=s['next']; s['next']+=1
 issue=dict(number=n,id=n+1000,body=data['body'],title=data['title'],state='open',labels=data.get('labels',[]),user=dict(id=1),repository_url='https://api.github.com/repos/'+repo)
 s['issues'].setdefault(repo,{})[str(n)]=issue; s['creates']+=1; finish(issue)
number=parts[4]; issue=s['issues'][repo][number]
if s.get('fail_post_create_read') and method=='GET' and tail=='issues/'+number:
 s['fail_post_create_read']=False; p.write_text(json.dumps(s))
 print('HTTP 503 post-create read failed',file=sys.stderr); sys.exit(1)
if tail.endswith('/sub_issues'):
 if method=='GET':
  s['link_reads']=s.get('link_reads',0)+1
  if s.get('concurrent_child') and s['link_reads']==2: s.setdefault('links',[]).append(dict(id=9999))
  children=s.get('links',[])
  if s.get('lag_links'): children=[child for child in children if child['id']!=1012]
  if s.get('hide_verification_links') and s['link_reads']==2: children=[]
  finish([children])
 data=json.load(sys.stdin)
 if s.get('link_error'):
  print('HTTP '+str(s['link_error'])+' '+s.get('link_message','linking refused'),file=sys.stderr); sys.exit(1)
 s.setdefault('links',[]).append(dict(id=data['sub_issue_id'])); s['attaches']+=1; finish({})
if tail.endswith('/parent'): finish(None)
if method=='PATCH': issue.update(json.load(sys.stdin)); finish(issue)
finish(issue)
''')
        fake.chmod(0o755)
        git = self.bin / 'git'
        git.write_text("""#!/usr/bin/env python3
import sys
from pathlib import Path
a=sys.argv[1:]
root=Path(a[a.index('-C')+1])
if 'rev-parse' in a: print('a'*40)
elif 'show' in a: print((root / a[-1].split(':',1)[1]).read_text())
else: sys.exit(1)
""")
        git.chmod(0o755)
        self.log = self.root / 'calls.jsonl'
        self.store = self.root / 'store.json'
        self.store.write_text(json.dumps(dict(issues={}, next=10, creates=0, attaches=0)))
        self.skills = self.root / 'skills'
        helper_script = self.root / 'fake-helper.py'
        helper_script.write_text('''import json, os, sys
from pathlib import Path
name=Path(sys.argv[1]).name; a=sys.argv[2:]
with open(os.environ['FAKE_HELPERS'],'a') as f: f.write(name+' '+json.dumps(a)+'\\n')
if os.environ.get('FAKE_HELPER_EXIT'):
 if os.environ.get('FAKE_HELPER_STDERR'): print(os.environ['FAKE_HELPER_STDERR'],file=sys.stderr)
 if os.environ.get('FAKE_HELPER_STDOUT'): print(os.environ['FAKE_HELPER_STDOUT'])
 sys.exit(int(os.environ['FAKE_HELPER_EXIT']))
if name=='check-issue-metadata.sh':
 labels=[a[i+1] for i,x in enumerate(a) if x in ('--label','--work-type-label')]
 if len(set(labels))!=len(labels):
  print('label is proposed more than once',file=sys.stderr); sys.exit(1)
 family_count=len(set(labels)&{'epic','umbrella'})
 if family_count>1:
  print("exclusive label family 'initiative' has "+str(family_count)+" proposed values",file=sys.stderr); sys.exit(1)
if name=='triage-apply.sh':
 print('--execute requires TRIAGE_EXECUTE=1',file=sys.stderr); sys.exit(2)

''')
        for skill, names in {'track-work': ['check-issue-metadata.sh', 'verify-issue-receipt.sh'],
                             'triage': ['triage-apply.sh']}.items():
            for name in names:
                path = self.skills / skill / 'assets' / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(f'#!/bin/sh\nexec python3 "{helper_script}" "$0" "$@"\n')
                path.chmod(0o755)
        self.helpers = self.root / 'helpers.log'
        self.env = dict(os.environ, PATH=str(self.bin)+os.pathsep+os.environ['PATH'],
                        FAKE_STORE=str(self.store), FAKE_LOG=str(self.log),
                        FAKE_HELPERS=str(self.helpers))
        self.patch = unittest.mock.patch.dict(os.environ, self.env)
        self.patch.start()
        self.addCleanup(self.patch.stop)

    def plan(self):
        return self.run.build_plan(self.inventory, self.decisions, self.metadata, 'fleet/home', 'v3')

    def publish(self):
        plan = self.plan()
        return self.run.publish(plan, self.root / 'output', self.skills, self.run.digest(plan))

    def state(self, **updates):
        state = json.loads(self.store.read_text())
        state.update(updates)
        self.store.write_text(json.dumps(state))
        return state

    def test_inventory_exclusions(self):
        self.assertEqual([r['repository'] for r in self.run.inventory_rows(self.inventory)],
                         ['tools/kit', 'orchard/web'])

    def test_inventory_duplicates(self):
        self.inventory['repositories'].append(dict(self.inventory['repositories'][0], owner='ORCHARD'))
        with self.assertRaisesRegex(ValueError, 'duplicate'):
            self.run.inventory_rows(self.inventory)

    def test_wave_requires_integer(self):
        self.inventory['repositories'][0]['wave'] = True
        with self.assertRaisesRegex(ValueError, 'wave'):
            self.run.inventory_rows(self.inventory)

    def test_managed_requires_snapshot(self):
        del self.inventory['repositories'][0]['template_commit']
        with self.assertRaisesRegex(ValueError, 'template_commit'):
            self.run.inventory_rows(self.inventory)

    def test_waves_are_inventory_data(self):
        self.assertEqual(self.plan()['waves'], [dict(wave=2, repositories=['tools/kit']),
                                               dict(wave=4, repositories=['orchard/web'])])

    def test_missing_decisions_refused(self):
        self.decisions['releases'] = {}
        with self.assertRaisesRegex(ValueError, 'missing ruling'):
            self.plan()

    def test_scope_filters(self):
        for entry in self.decisions['releases']['v3']:
            payload = json.loads(entry['ruling'])
            if payload['key'] == 'scope':
                payload['answer'] = {'kind': 'wave', 'wave': 4}
                entry['ruling'] = json.dumps(payload)
        self.assertEqual([r['repo'] for r in self.plan()['targets']], ['orchard/web'])

    def test_repository_scope_filters_other_targets(self):
        for entry in self.decisions['releases']['v3']:
            payload = json.loads(entry['ruling'])
            if payload['key'] == 'scope':
                payload['answer'] = {'kind': 'repository', 'repository': 'orchard/web'}
                entry['ruling'] = json.dumps(payload)
        self.assertEqual([r['repo'] for r in self.plan()['targets']], ['orchard/web'])

    def test_complete_metadata_required(self):
        del self.metadata['orchard/web']['labels']
        with self.assertRaisesRegex(ValueError, 'metadata'):
            self.plan()

    def test_marker_stable(self):
        first = self.plan()
        self.inventory['repositories'].reverse()
        self.assertEqual([first['key'], *[t['key'] for t in first['targets']]],
                         [self.plan()['key'], *[t['key'] for t in self.plan()['targets']]])

    def test_tracking_body_carries_observations(self):
        body = self.run.issue_body(self.plan(), self.plan()['targets'][0], 10)
        self.assertTrue(all(value in body for value in ['v3', 'old-b', 'v2', '## Acceptance criteria',
                             'Fleet target key:', 'fleet-report:fleet/home#10:repository:begin']))

    def test_publish_idempotent(self):
        self.publish()
        self.publish()
        self.assertEqual((self.state()['creates'], self.state()['attaches']), (3, 2))

    def test_reuse_rejects_forged_author_transfer_and_missing_epic_label(self):
        for mutation, message in [('author', 'marker author'), ('transfer', 'transferred'),
                                  ('label', 'restore the epic label')]:
            with self.subTest(mutation=mutation):
                self.publish()
                state = self.state()
                issue = state['issues']['fleet/home']['10']
                original = copy.deepcopy(issue)
                if mutation == 'author':
                    issue['user']['id'] = 99
                elif mutation == 'transfer':
                    issue['repository_url'] = 'https://api.github.com/repos/other/repo'
                else:
                    issue['labels'].remove('epic')
                self.store.write_text(json.dumps(state))
                with self.assertRaisesRegex(ValueError, message):
                    self.publish()
                state = self.state()
                state['issues']['fleet/home']['10'] = original
                self.store.write_text(json.dumps(state))

    def test_reuse_accepts_recorded_author_after_actor_change(self):
        self.publish()
        self.state(actor=2)
        self.publish()
        self.assertEqual(self.state()['creates'], 3)

    def test_post_create_read_failure_preserves_author_for_other_operator(self):
        self.state(fail_post_create_read=True)
        with self.assertRaises(subprocess.CalledProcessError):
            self.publish()
        journal = json.loads((self.root / 'output' / 'run-state.json').read_text())
        self.assertEqual(journal['issues'][self.run.identity(self.plan())]['author_id'], 1)
        self.state(actor=2)
        self.publish()
        self.assertEqual(self.state()['creates'], 3)
        state = self.state()
        state['issues']['fleet/home']['10']['user']['id'] = 3
        self.store.write_text(json.dumps(state))
        with self.assertRaisesRegex(ValueError, 'marker author'):
            self.publish()

    def test_unsaved_forged_marker_is_not_adopted(self):
        self.publish()
        state = self.state()
        state['issues']['fleet/home']['10']['user']['id'] = 99
        self.store.write_text(json.dumps(state))
        journal = self.root / 'output' / 'run-state.json'
        saved = json.loads(journal.read_text())
        del saved['issues'][self.run.identity(self.plan())]
        journal.write_text(json.dumps(saved))
        with self.assertRaisesRegex(ValueError, 'marker author'):
            self.publish()
        self.assertEqual(self.state()['creates'], 3)

    def test_non_github_host_refused_before_calls(self):
        plan = self.plan()
        for host in ['enterprise.example', '']:
            with self.subTest(host=host):
                os.environ['GH_HOST'] = host
                with self.assertRaisesRegex(ValueError, 'GH_HOST'):
                    self.run.command(['gh', 'api', '--method', 'GET', 'user'])
                with unittest.mock.patch.object(self.run, 'command', side_effect=AssertionError('called')):
                    with self.assertRaisesRegex(ValueError, 'GH_HOST'):
                        self.run.publish(plan, self.root / 'output', self.skills, self.run.digest(plan))
                self.assertFalse(self.log.exists())

    def test_status_refuses_non_github_host(self):
        self.publish()
        os.environ['GH_HOST'] = 'enterprise.example'
        self.log.unlink()
        with self.assertRaisesRegex(ValueError, 'GH_HOST'):
            self.run.status(self.plan(), self.root / 'output', self.skills)
        self.assertFalse(self.log.exists())

    def test_status_refuses_transferred_issue_after_http_redirect(self):
        self.publish()
        issue = copy.deepcopy(self.state()['issues']['fleet/home']['10'])
        issue['repository_url'] = 'https://api.github.com/repos/other/repo'
        requests = []

        class Handler(BaseHTTPRequestHandler):
            def do_GET(self):
                requests.append(self.path)
                if self.path == '/original':
                    self.send_response(301)
                    self.send_header('Location', '/transferred')
                    self.end_headers()
                else:
                    self.send_response(200)
                    self.end_headers()
                    self.wfile.write(json.dumps(issue).encode())

            def log_message(self, format, *args):
                pass

        server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            with socket.socket() as closed_proxy:
                closed_proxy.bind(('127.0.0.1', 0))
                with unittest.mock.patch.dict(os.environ, {
                    'FAKE_REDIRECT_ENDPOINT': 'repos/fleet/home/issues/10',
                    'FAKE_REDIRECT_URL': f'http://127.0.0.1:{server.server_port}/original',
                    'http_proxy': f'http://127.0.0.1:{closed_proxy.getsockname()[1]}',
                    'no_proxy': '',
                }):
                    with self.assertRaisesRegex(ValueError, 'saved issue transferred from fleet/home'):
                        self.run.status(self.plan(), self.root / 'output', self.skills)
            self.assertEqual(requests, ['/original', '/transferred'])
        finally:
            server.shutdown()
            thread.join()
            server.server_close()

    def test_renamed_saved_repository_refused_before_creation(self):
        self.publish()
        self.state(renames={'tools/kit': 'tools/renamed'})
        with self.assertRaisesRegex(ValueError, 'tools/kit was renamed to tools/renamed'):
            self.publish()
        self.assertEqual(self.state()['creates'], 3)

    def test_detached_child_names_recovery_in_same_run(self):
        self.publish()
        state = self.state()
        state['links'] = [link for link in state['links'] if link['id'] != 1011]
        self.store.write_text(json.dumps(state))
        with self.assertRaisesRegex(ValueError, 're-attach the child to the epic and retry this run'):
            self.publish()
        state = self.state()
        state['links'].append(dict(id=1011))
        self.store.write_text(json.dumps(state))
        self.publish()
        self.assertEqual(self.state()['creates'], 3)

    def test_lagging_list_creates_no_duplicates(self):
        self.publish()
        self.state(lag=True)
        self.publish()
        self.assertEqual(self.state()['creates'], 3)

    def test_existing_body_preserved(self):
        self.publish()
        state = self.state()
        state['issues']['tools/kit']['11']['body'] += '\nMaintainer note.\n'
        body = state['issues']['tools/kit']['11']['body']
        self.store.write_text(json.dumps(state))
        calls_before = len(self.log.read_text().splitlines())
        self.publish()
        self.assertEqual(self.state()['issues']['tools/kit']['11']['body'], body)
        calls = [json.loads(line) for line in self.log.read_text().splitlines()[calls_before:]]
        self.assertFalse(any(call[:3] == ['issue', 'edit', '11'] and 'tools/kit' in call for call in calls))

    def test_reused_child_requires_valid_report_markers(self):
        self.publish()
        state = self.state()
        issue = state['issues']['tools/kit']['11']
        original = issue['body']
        begin = '<!-- fleet-report:fleet/home#10:repository:begin -->'
        end = '<!-- fleet-report:fleet/home#10:repository:end -->'
        for name, body in [('missing', original.replace(begin, '').replace(end, '')),
                           ('duplicate', original + begin + '\n'),
                           ('reversed', original.replace(begin, 'TEMP').replace(end, begin).replace('TEMP', end)),
                           ('inline', original.replace(begin, 'prefix ' + begin))]:
            with self.subTest(name=name):
                issue['body'] = body
                self.store.write_text(json.dumps(state))
                with self.assertRaisesRegex(ValueError, r'tools/kit#11: .*restore.*retry'):
                    self.publish()
                self.assertFalse((self.root / 'output' / 'handoff.json').exists())
                self.assertEqual(self.state()['issues']['tools/kit']['11']['body'], body)

    def test_reused_report_markers_reject_quoted_duplicates(self):
        self.publish()
        original = self.state()
        verify = self.run.verify_report_markers
        for repo, number, kind in [('fleet/home', '10', 'fleet'), ('tools/kit', '11', 'repository')]:
            with self.subTest(kind=kind):
                state = copy.deepcopy(original)
                issue = state['issues'][repo][number]
                marker = f'<!-- fleet-report:fleet/home#10:{kind}:begin -->'
                issue['body'] += f'Quoted: {marker}\n'
                body = issue['body']
                self.store.write_text(json.dumps(state))
                with self.assertRaisesRegex(ValueError, rf'{repo}#{number}: .*restore.*retry'):
                    self.publish()
                self.assertEqual(self.state()['issues'][repo][number]['body'], body)
                with unittest.mock.patch.object(self.run, 'verify_report_markers',
                                                side_effect=lambda plan, epic, issue, repo, actual:
                                                None if actual == kind else verify(plan, epic, issue, repo, actual)):
                    self.publish()
                self.assertEqual(self.state()['issues'][repo][number]['body'], body)

    def test_reused_epic_marker_validation_and_initialization(self):
        self.publish()
        original = self.state()
        body = original['issues']['fleet/home']['10']['body']
        begin = '<!-- fleet-report:fleet/home#10:fleet:begin -->'
        end = '<!-- fleet-report:fleet/home#10:fleet:end -->'
        cases = [('one marker', body.replace(end, ''), 'missing or duplicate'),
                 ('duplicate', body + begin + '\n', 'missing or duplicate'),
                 ('reversed', body.replace(begin, 'TEMP').replace(end, begin).replace('TEMP', end), 'reversed'),
                 ('quoted', body + 'Quoted: ' + begin + '\n', 'missing or duplicate'),
                 ('not standalone', body.replace(begin, 'prefix ' + begin), 'standalone')]
        for name, damaged, message in cases:
            with self.subTest(case=name):
                state = copy.deepcopy(original)
                state['issues']['fleet/home']['10']['body'] = damaged
                self.store.write_text(json.dumps(state))
                calls_before = len(self.log.read_text().splitlines())
                with self.assertRaisesRegex(ValueError, rf'fleet/home#10: .*{message}.*restore.*retry'):
                    self.publish()
                self.assertEqual(self.state()['issues']['fleet/home']['10']['body'], damaged)
                calls = [json.loads(line) for line in self.log.read_text().splitlines()[calls_before:]]
                self.assertFalse(any(call[:2] in (['issue', 'edit'], ['issue', 'create'])
                                     or '--method' in call and call[call.index('--method') + 1] != 'GET'
                                     for call in calls))
                verify = self.run.verify_report_markers
                with unittest.mock.patch.object(self.run, 'verify_report_markers',
                                                side_effect=lambda plan, epic, issue, repo, kind:
                                                None if kind == 'fleet' else verify(plan, epic, issue, repo, kind)):
                    self.publish()
        self.store.write_text(json.dumps(original))
        self.publish()
        self.assertEqual(self.state()['issues']['fleet/home']['10']['body'], body)
        uninitialized = copy.deepcopy(original)
        missing = body.replace(begin, '').replace(end, '')
        uninitialized['issues']['fleet/home']['10']['body'] = missing
        self.store.write_text(json.dumps(uninitialized))
        self.publish()
        self.assertEqual(self.state()['issues']['fleet/home']['10']['body'], missing + f'\n{begin}\n{end}\n')

    def test_duplicate_marker_refused(self):
        self.publish()
        state = self.state()
        state['issues']['fleet/home']['99'] = dict(state['issues']['fleet/home']['10'], number=99)
        self.store.write_text(json.dumps(state))
        with self.assertRaisesRegex(ValueError, 'duplicate'):
            self.publish()

    def test_metadata_helpers_precede_create(self):
        self.publish()
        self.assertTrue('check-issue-metadata.sh' in self.helpers.read_text()
                        and 'verify-issue-receipt.sh' in self.helpers.read_text()
                        and 'triage-apply.sh' not in self.helpers.read_text())

    def test_failed_preflight_writes_nothing(self):
        os.environ['FAKE_HELPER_EXIT'] = '1'
        with self.assertRaises((ValueError, subprocess.CalledProcessError)):
            self.publish()
        self.assertEqual(self.state()['creates'], 0)

    def test_cli_reports_helper_stderr(self):
        self.assertEqual(self.cli('plan').returncode, 0)
        os.environ.update(FAKE_HELPER_EXIT='7', FAKE_HELPER_STDERR='fixture metadata refusal on stderr',
                          FAKE_HELPER_STDOUT='fixture stdout must not replace stderr')
        result = self.cli('publish')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('fixture metadata refusal on stderr', result.stderr)
        self.assertNotIn('fixture stdout must not replace stderr', result.stderr)
        self.assertEqual(self.state()['creates'], 0)

    def test_cli_reports_helper_stdout_when_stderr_empty(self):
        self.assertEqual(self.cli('plan').returncode, 0)
        os.environ.update(FAKE_HELPER_EXIT='7', FAKE_HELPER_STDERR='',
                          FAKE_HELPER_STDOUT='fixture metadata refusal on stdout')
        result = self.cli('publish')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('fixture metadata refusal on stdout', result.stderr)
        self.assertEqual(self.state()['creates'], 0)

    def test_link_auth_failure_not_success(self):
        self.state(link_error=403)
        with self.assertRaises((ValueError, subprocess.CalledProcessError)):
            self.publish()
        self.assertEqual(self.state()['attaches'], 0)

    def test_handoff_uses_existing_orchestrator(self):
        result = self.publish()
        self.assertTrue(result['profile'] == 'standardize-repo' and result['input']['kind'] == 'list'
                        and result['issues'] == ['tools/kit#11', 'orchard/web#12'])

    def test_inventory_cli(self):
        source = self.root / 'inventory.json'
        source.write_text(json.dumps(self.inventory))
        result = subprocess.run([sys.executable, str(ASSETS / 'fleet-run.py'), 'inventory',
                                 '--inventory', str(source)], capture_output=True, text=True, check=True)
        self.assertEqual(len(json.loads(result.stdout)['repositories']), 2)

    def cli(self, phase, approval=True):
        source = self.root / 'inventory.json'
        source.write_text(json.dumps(self.inventory))
        metadata = self.root / 'metadata.json'
        metadata.write_text(json.dumps(self.metadata))
        args = [sys.executable, str(ASSETS / 'fleet-run.py'), phase,
                               '--inventory', str(source), '--decisions', str(self.decision_file),
                               '--metadata', str(metadata), '--fleet-repo', 'fleet/home',
                               '--release', 'v3', '--output', str(self.root / 'output'),
                               '--skills-root', str(self.skills)]
        if phase == 'publish' and approval:
            args += ['--approve-plan', self.run.digest(self.plan())]
        return subprocess.run(args, capture_output=True, text=True)

    def test_plan_phase_offline(self):
        result = self.cli('plan')
        self.assertTrue(result.returncode == 0 and not self.log.exists(), result.stderr)

    def test_publish_phase(self):
        self.cli('plan')
        result = self.cli('publish')
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_publish_without_reviewed_plan_refused(self):
        result = self.cli('publish')
        self.assertTrue(result.returncode != 0 and not self.log.exists())

    def test_replan_and_refused_publish_leave_no_handoff(self):
        self.assertEqual(self.cli('plan').returncode, 0)
        self.assertEqual(self.cli('publish').returncode, 0)
        handoff = self.root / 'output' / 'handoff.json'
        self.assertTrue(handoff.is_file())
        for entry in self.decisions['releases']['v3']:
            payload = json.loads(entry['ruling'])
            if payload['key'] == 'scope':
                payload['answer'] = {'kind': 'repository', 'repository': 'orchard/web'}
                entry['ruling'] = json.dumps(payload)
        self.decision_file.write_text(json.dumps(self.decisions))
        result = self.cli('plan')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(handoff.exists(), 're-plan retained the old handoff')
        (self.root / 'output' / 'plan.json').unlink()
        result = self.cli('publish')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('inputs changed or no reviewed plan', result.stderr)
        self.assertFalse(handoff.exists())

    def test_cli_refusal_clears_handoff_before_input_checks(self):
        self.assertEqual(self.cli('plan').returncode, 0)
        self.assertEqual(self.cli('publish').returncode, 0)
        handoff = self.root / 'output' / 'handoff.json'
        published = handoff.read_text()
        self.metadata['epic']['labels'] = []
        for phase in ['plan', 'publish']:
            with self.subTest(phase=phase):
                handoff.write_text(published)
                result = self.cli(phase, approval=False)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('metadata', result.stderr)
                self.assertFalse(handoff.exists())

    def test_stale_inventory_refused(self):
        path = Path(self.metadata['tools/kit']['checkout']) / '.skills-sync.yaml'
        path.write_text('{"source":{"ref":"v9"}}')
        with self.assertRaisesRegex(ValueError, 'stale inventory'):
            self.plan()

    def test_moved_default_snapshot_refused(self):
        command = self.run.command
        def moved(args, **kwargs):
            return 'b' * 40 if args[-1] == 'refs/remotes/origin/HEAD' else command(args, **kwargs)
        with unittest.mock.patch.object(self.run, 'command', side_effect=moved):
            with self.assertRaisesRegex(ValueError, 'default snapshot moved'):
                self.plan()

    def test_other_release_run_state_refused(self):
        output = self.root / 'output'
        output.mkdir()
        (output / 'run-state.json').write_text(json.dumps(dict(key='another-release', issues={}, links=[])))
        with self.assertRaisesRegex(ValueError, 'output directory belongs to another fleet release'):
            self.publish()
        self.assertEqual(self.state()['creates'], 0)

    def test_pending_create_refuses_retry(self):
        output = self.root / 'output'
        output.mkdir()
        (output / 'run-state.json').write_text(json.dumps(dict(key=self.plan()['key'], links=[], issues={
            self.run.identity(self.plan()): dict(repo='fleet/home', pending=True)})))
        with self.assertRaisesRegex(ValueError, 'unresolved create'):
            self.publish()
        self.assertEqual(self.state()['creates'], 0)

    def test_explicit_unsupported_link_fallback(self):
        self.state(link_error=422, link_message='Sub-issues are not supported across organizations')
        result = self.publish()
        self.assertTrue(result['input']['kind'] == 'list' and len(result['unlinked']) == 2
                        and 'Fleet target: https://github.com/tools/kit/issues/11'
                        in self.state()['issues']['fleet/home']['10']['body'])

    def test_pr_shaped_marker_ignored(self):
        self.publish()
        state = self.state()
        state['issues']['fleet/home']['99'] = dict(state['issues']['fleet/home']['10'], number=99,
                                                  pull_request={})
        self.store.write_text(json.dumps(state))
        self.publish()
        self.assertEqual(self.state()['creates'], 3)

    def test_flat_installation_default_helpers(self):
        installed = self.skills / 'standardize-repo' / 'assets'
        installed.mkdir(parents=True)
        for name in ['fleet-run.py', 'fleet-report.py', 'fleet-decisions.py', 'fleet-decisions.schema.json']:
            shutil.copyfile(ASSETS / name, installed / name)
        self.cli('plan')
        result = subprocess.run([sys.executable, str(installed / 'fleet-run.py'), 'publish',
                                 '--inventory', str(self.root / 'inventory.json'),
                                 '--decisions', str(self.decision_file),
                                 '--metadata', str(self.root / 'metadata.json'),
                                 '--fleet-repo', 'fleet/home', '--release', 'v3',
                                 '--output', str(self.root / 'output'),
                                 '--approve-plan', self.run.digest(self.plan())], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_scoped_resume_does_not_dispatch_other_children(self):
        self.publish()
        for entry in self.decisions['releases']['v3']:
            payload = json.loads(entry['ruling'])
            if payload['key'] == 'scope':
                payload['answer'] = {'kind': 'wave', 'wave': 4}
                entry['ruling'] = json.dumps(payload)
        result = self.publish()
        self.assertTrue(result['input']['kind'] == 'list'
                        and result['issues'] == ['orchard/web#12']
                        and self.state()['creates'] == 3)

    def test_narrowed_plan_never_reads_excluded_unavailable_repository(self):
        self.publish()
        self.state(unavailable_repos=['tools/kit'])
        for entry in self.decisions['releases']['v3']:
            payload = json.loads(entry['ruling'])
            if payload['key'] == 'scope':
                payload['answer'] = {'kind': 'wave', 'wave': 4}
                entry['ruling'] = json.dumps(payload)
        self.log.write_text('')
        result = self.publish()
        self.assertEqual(result['issues'], ['orchard/web#12'])
        self.assertEqual(self.state()['creates'], 3)
        calls = [json.loads(line) for line in self.log.read_text().splitlines()]
        self.assertFalse(any('repos/tools/kit' in arg for call in calls for arg in call), calls)

    def test_personal_authoring_no_duplicate_work_type(self):
        plan = self.plan()
        self.run.authored(plan, None, self.run.issue_body(plan), '(fleet): Standardize to v3',
                          self.root, self.skills)

    def test_canonical_case_create_url(self):
        self.state(canonical_case=True)
        self.assertEqual(len(self.publish()['issues']), 2)


    def test_home_tracking_is_not_umbrella(self):
        self.inventory['repositories'].append(dict(owner='fleet',repo='home',managed=True,
            runner_routing_audited=False,project_type='general',wave=1,template_commit='old-h',skills_pin='v1'))
        base = {'schema_version':1,'fleet':[],'releases':{}}
        rows = [dict(repository=f"{r['owner']}/{r['repo']}",wave=r['wave'])
                for r in self.inventory['repositories'] if r['managed']]
        answers = self.run.decisions.question_answers(base,'v3',rows)
        self.run.decisions.write_answers(self.decision_file,base,'v3',answers,'maintainer','2026-12-02')
        self.decisions = json.loads(self.decision_file.read_text())
        checkout = Path(self.metadata['fleet/home']['checkout'])
        (checkout / '.copier-answers.yml').write_text('{"_commit":"old-h"}')
        (checkout / '.skills-sync.yaml').write_text('{"source":{"ref":"v1"}}')
        self.publish()
        creates = [json.loads(line) for line in self.log.read_text().splitlines()
                   if json.loads(line)[:2] == ['issue','create']]
        labels = [[a[i+1] for i,x in enumerate(a) if x=='--label'] for a in creates]
        self.assertTrue('epic' in labels[0] and 'umbrella' not in labels[0]
                        and all('umbrella' not in group and 'epic' not in group
                                                     for group in labels[1:]))
        home = next(i for i in self.state()['issues']['fleet/home'].values()
                    if i['title'].startswith('(standardize)'))
        raw = dict(home, html_url=f"https://github.com/fleet/home/issues/{home['number']}",
                   repository_url='https://api.github.com/repos/fleet/home',
                   labels=[dict(name=label) for label in home['labels']])
        candidates = [ASSETS.parents[2]/'universal/orchestrate/assets/slate-input.mjs',
                      ASSETS.parents[1]/'orchestrate/assets/slate-input.mjs',
                      Path.cwd()/'ai/skills/universal/orchestrate/assets/slate-input.mjs']
        resolver = next(path for path in candidates if path.is_file())
        probe = """import {readFileSync} from 'node:fs';
import {pathToFileURL} from 'node:url';
const {resolveSlateInput}=await import(pathToFileURL(process.argv[2]).href);
const raw=JSON.parse(readFileSync(0,'utf8'));
console.log(JSON.stringify(await resolveSlateInput({repo:'fleet/home',issues:raw.html_url},{gh:async()=>raw})));
"""
        completed = subprocess.run(['node','--input-type=module','-e',probe,'fleet-test-driver',str(resolver)],
                                   input=json.dumps(raw),text=True,capture_output=True,check=True)
        resolved = json.loads(completed.stdout)
        self.assertTrue(resolved['ok'] and len(resolved['candidates']) == 1 and not resolved['excluded'])

    def test_approval_absent_refused(self):
        self.cli('plan')
        result = self.cli('publish',approval=False)
        self.assertTrue(result.returncode != 0 and self.state()['creates'] == 0)

    def test_approval_mismatch_refused(self):
        plan = self.plan()
        with self.assertRaisesRegex(ValueError,'approval'):
            self.run.publish(plan,self.root/'output',self.skills,'wrong-digest')
        self.assertEqual(self.state()['creates'],0)

    def test_listing_uses_all_states_and_pagination(self):
        self.publish()
        listings = [json.loads(line) for line in self.log.read_text().splitlines()
                    if '/issues?state=' in line]
        self.assertTrue(listings and all('state=all' in ' '.join(a) and '--paginate' in a for a in listings))

    def test_create_contains_ai_generated(self):
        self.publish()
        creates = [json.loads(line) for line in self.log.read_text().splitlines()
                   if json.loads(line)[:2] == ['issue','create']]
        self.assertTrue(creates and all('ai-generated' in [a[i+1] for i,x in enumerate(a) if x=='--label']
                                       for a in creates))

    def test_epic_create_carries_epic_label(self):
        self.metadata['epic']['labels'].remove('epic')
        self.publish()
        creates = [json.loads(line) for line in self.log.read_text().splitlines()
                   if json.loads(line)[:2] == ['issue', 'create']]
        labels = [[a[i+1] for i,x in enumerate(a) if x == '--label'] for a in creates]
        self.assertIn('epic', labels[0])
        self.assertTrue(all('epic' not in group for group in labels[1:]))

    def test_existing_epic_label_is_not_duplicated(self):
        self.publish()
        creates = [json.loads(line) for line in self.log.read_text().splitlines()
                   if json.loads(line)[:2] == ['issue', 'create']]
        self.assertEqual([creates[0][i+1] for i,x in enumerate(creates[0]) if x == '--label'].count('epic'), 1)

    def test_epic_from_umbrella_metadata_replaces_initiative(self):
        self.metadata['epic']['labels'].remove('epic')
        self.metadata['epic']['labels'].append('umbrella')
        self.publish()
        creates = [json.loads(line) for line in self.log.read_text().splitlines()
                   if json.loads(line)[:2] == ['issue', 'create']]
        labels = [creates[0][i+1] for i,x in enumerate(creates[0]) if x == '--label']
        self.assertIn('epic', labels)
        self.assertNotIn('umbrella', labels)

    def test_existing_epic_with_umbrella_is_not_silently_rewritten(self):
        self.metadata['epic']['labels'].append('umbrella')
        with self.assertRaises(subprocess.CalledProcessError) as raised:
            self.publish()
        self.assertIn("exclusive label family 'initiative' has 2 proposed values", raised.exception.stderr)
        self.assertEqual(self.state()['creates'], 0)

    def test_missing_ai_generated_refuses_plan(self):
        self.metadata['tools/kit']['labels'].remove('ai-generated')
        with self.assertRaisesRegex(ValueError,'ai-generated'):
            self.plan()

    def test_reused_issue_release_verified(self):
        self.publish()
        state = self.state()
        state['issues']['fleet/home']['10']['body'] = state['issues']['fleet/home']['10']['body'].replace('Release: v3','Release: v4')
        self.store.write_text(json.dumps(state))
        with self.assertRaisesRegex(ValueError,'release'):
            self.publish()

    def test_null_observation_names_repository(self):
        checkout = Path(self.metadata['tools/kit']['checkout'])
        for name, value in [('.copier-answers.yml',None),('.skills-sync.yaml',None),
                            ('.skills-sync.yaml',{'source':None})]:
            path = checkout / name
            original = path.read_text()
            path.write_text(json.dumps(value))
            with self.subTest(name=name,value=value), self.assertRaisesRegex(ValueError,'tools/kit'):
                self.plan()
            path.write_text(original)


    def test_publish_never_calls_triage_or_changes_gate_environment(self):
        before = {k:os.environ.get(k) for k in ['TRIAGE_EXECUTE','TRIAGE_REPO']}
        self.publish()
        self.assertTrue('triage-apply.sh' not in self.helpers.read_text()
                        and before == {k:os.environ.get(k) for k in before})

    def test_commands_are_one_shell_quoted_line_per_repository(self):
        checkout = Path(self.metadata['tools/kit']['checkout'])
        spaced = checkout.with_name('tools kit')
        checkout.rename(spaced)
        self.metadata['tools/kit']['checkout'] = str(spaced)
        (spaced / 'Taskfile.yml').write_text('version: "3"\ntasks:\n  triage:\n    cmds: [true]\n')
        wrapper = spaced / 'scripts/triage.sh'
        wrapper.parent.mkdir()
        wrapper.write_text('#!/bin/sh\nexit 0\n')
        wrapper.chmod(0o755)
        self.metadata['epic']['owner_type'] = 'organization'
        self.metadata['epic']['issue_type'] = 'Task'
        vendor = Path(self.metadata['orchard/web']['checkout']) / '.agents/skills'
        shutil.rmtree(vendor / 'triage')
        for skill in ('triage', 'label-registry-support', 'issue-title-support', 'dev-flow-support'):
            shutil.copytree(ASSETS.parents[2] / 'universal' / skill, vendor / skill)
        stub_bin = self.root / 'scan-bin'
        stub_bin.mkdir()
        gh = stub_bin / 'gh'
        gh.write_text('#!/bin/sh\ncase "$1 $2" in\n'
                      '  "api repos/"*) echo User ;;\n'
                      '  "label list"|"issue list") echo "[]" ;;\n'
                      '  *) exit 1 ;;\nesac\n')
        gh.chmod(0o755)
        result = self.publish()
        lines = result['classification_commands']
        self.assertEqual(len(lines), 9)
        self.assertTrue(all('\n' not in line for line in lines))
        self.assertIn('writes labels, native Issue Types, and the rolling report', lines[0])
        self.assertEqual(shlex.split(lines[2]),
                         ['task', '--dir', str(spaced.resolve()), 'triage', '--', '--execute', lines[0]])
        self.assertIn('no supervised write entry point', lines[5])
        self.assertIn('fleet/home#10', lines[6])
        self.assertIn('no supervised write entry point', lines[8])
        self.assertNotIn('TRIAGE_' + 'EXECUTE', '\n'.join(lines))
        for index, repo in ((1, 'tools/kit'), (4, 'orchard/web'), (7, 'fleet/home')):
            shell = shlex.split(lines[index])
            self.assertTrue(Path(shell[3]).is_file())
            self.assertEqual(shell[4:], ['--repo', repo, '--all'])
            env = dict(self.env, PATH=str(stub_bin) + os.pathsep + self.env['PATH']) if index == 4 else self.env
            completed = subprocess.run(['bash', '-c', lines[index]], env=env, capture_output=True, text=True)
            self.assertEqual(completed.returncode, 0, completed.stderr)
            if index == 4:
                self.assertEqual(json.loads(completed.stdout)['repo'], repo)
            else:
                self.assertIn('--repo ' + repo, completed.stdout)

        plan = self.plan()
        plan['epic_metadata']['owner_type'] = 'personal'
        plan['targets'] = plan['targets'][:1]
        variants = ('wrapper_not_executable', 'missing_task', 'missing_wrapper',
                    'scan_not_executable', 'claude_scan', 'source_scan',
                    'relative_checkout', 'missing_scan', 'Taskfile.yaml', 'taskfile.yml',
                    'taskfile.yaml', 'no_taskfile', 'non_mapping_tasks')
        for index, variant in enumerate(variants):
            with self.subTest(variant=variant):
                # Distinct numeric prefixes keep filesystem directories unique
                # on case-insensitive filesystems while the Taskfile filename
                # variants below still exercise their exact case.
                root = self.root / f'{index:02d}-{variant}'
                root.mkdir()
                name = variant if variant in ('Taskfile.yaml', 'taskfile.yml', 'taskfile.yaml') else 'Taskfile.yml'
                if variant != 'no_taskfile':
                    contents = ('version: "3"\ntasks: [triage]\n' if variant == 'non_mapping_tasks' else
                                'version: "3"\ntasks:\n  ' +
                                ('other' if variant == 'missing_task' else 'triage') + ':\n    cmds: [true]\n')
                    (root / name).write_text(contents)
                wrapper = root / 'scripts/triage.sh'
                wrapper.parent.mkdir()
                if variant != 'missing_wrapper':
                    wrapper.write_text('#!/bin/sh\nexit 0\n')
                    wrapper.chmod(0o644 if variant == 'wrapper_not_executable' else 0o755)
                vendor_root = {'claude_scan': '.claude/skills', 'source_scan': 'ai/skills/universal'}.get(
                    variant, '.agents/skills')
                scan = root / vendor_root / 'triage/assets/triage-scan.sh'
                scan.parent.mkdir(parents=True)
                if variant != 'missing_scan':
                    scan.write_text('#!/bin/sh\nexit 0\n')
                    scan.chmod(0o644 if variant == 'scan_not_executable' else 0o755)
                plan['targets'][0]['metadata']['checkout'] = (
                    os.path.relpath(root) if variant == 'relative_checkout' else str(root))
                lines = self.run.classification_commands(plan, ['tools/kit#11'], 10)
                if variant in ('missing_scan', 'scan_not_executable'):
                    self.assertIn('no executable vendored triage scan found', lines[1])
                else:
                    parts = shlex.split(lines[1])
                    self.assertEqual(parts[1], str(root.resolve()))
                    self.assertEqual(parts[3], str(scan.resolve()))
                    self.assertTrue(Path(parts[3]).is_file())
                if variant in ('wrapper_not_executable', 'missing_task', 'missing_wrapper',
                               'no_taskfile', 'non_mapping_tasks'):
                    self.assertIn('no supervised write entry point', lines[2])
                else:
                    self.assertIn('triage -- --execute', lines[2])

    def test_malformed_taskfile_does_not_abort_publish(self):
        checkout = Path(self.metadata['tools/kit']['checkout'])
        (checkout / 'Taskfile.yml').write_text('tasks:\n\ttriage: [broken\n')
        wrapper = checkout / 'scripts/triage.sh'
        wrapper.parent.mkdir()
        wrapper.write_text('#!/bin/sh\nexit 0\n')
        wrapper.chmod(0o755)
        result = self.publish()
        self.assertIn('no supervised write entry point', result['classification_commands'][2])
        self.assertTrue((self.root / 'output/handoff.json').is_file())
        self.assertIn('published_plan_digest', json.loads((self.root / 'output/run-state.json').read_text()))

    def test_unreadable_probe_results_do_not_abort(self):
        plan = self.plan()
        plan['targets'] = plan['targets'][:1]
        checkout = Path(plan['targets'][0]['metadata']['checkout'])
        (checkout / 'Taskfile.yml').write_text('tasks: {}\n')
        wrapper = checkout / 'scripts/triage.sh'
        wrapper.parent.mkdir()
        wrapper.write_text('#!/bin/sh\nexit 0\n')
        wrapper.chmod(0o755)
        outcomes = [OSError('missing yq'), subprocess.CalledProcessError(1, 'yq'),
                    subprocess.CompletedProcess([], 0, 'invalid json'),
                    subprocess.CompletedProcess([], 0, '[]')]
        for outcome in outcomes:
            with self.subTest(outcome=outcome):
                with unittest.mock.patch.object(self.run.subprocess, 'run',
                                                side_effect=outcome if isinstance(outcome, Exception) else None,
                                                return_value=outcome):
                    lines = self.run.classification_commands(plan, ['tools/kit#11'], 10)
                self.assertIn('no supervised write entry point', lines[2])

    def test_timed_out_taskfile_probe_does_not_abort_publish(self):
        checkout = Path(self.metadata['tools/kit']['checkout'])
        (checkout / 'Taskfile.yml').write_text('timeout-fixture: true\n')
        wrapper = checkout / 'scripts/triage.sh'
        wrapper.parent.mkdir()
        wrapper.write_text('#!/bin/sh\nexit 0\n')
        wrapper.chmod(0o755)
        real_run = subprocess.run
        probes = []

        def run(args, **kwargs):
            if args[0] == 'yq' and kwargs.get('input') == 'timeout-fixture: true\n':
                probes.append(kwargs.get('timeout'))
                raise subprocess.TimeoutExpired(args, 10)
            return real_run(args, **kwargs)

        with unittest.mock.patch.object(self.run.subprocess, 'run', side_effect=run):
            result = self.publish()
        self.assertEqual(probes, [10])
        self.assertIn('no supervised write entry point', result['classification_commands'][2])
        self.assertTrue((self.root / 'output/handoff.json').is_file())
        self.assertIn('published_plan_digest', json.loads((self.root / 'output/run-state.json').read_text()))

    def test_plan_prints_approval_digest(self):
        result = self.cli('plan')
        self.assertEqual(json.loads(result.stdout)['plan_digest'],self.run.digest(self.plan()))


    def test_approval_for_other_plan_refused(self):
        plan = self.plan()
        old = self.run.digest(plan)
        plan['targets'][0]['metadata']['risk'] = 'high'
        with self.assertRaisesRegex(ValueError,'approval'):
            self.run.publish(plan,self.root/'output',self.skills,old)

    def test_cli_prints_plain_operator_commands(self):
        self.cli('plan')
        result = self.cli('publish')
        commands = [line for line in result.stderr.splitlines() if line.startswith('cd ')]
        self.assertEqual(len(commands),2,result.stderr)
        self.assertEqual(result.stderr.count('no supervised write entry point'), 2)

    def test_missing_epic_metadata_refused(self):
        del self.metadata['epic']
        with self.assertRaisesRegex(ValueError,'metadata'):
            self.plan()

    def test_tracking_umbrella_metadata_refused(self):
        self.metadata['tools/kit']['labels'].append('umbrella')
        with self.assertRaisesRegex(ValueError,'tracking metadata'):
            self.plan()


    def test_late_epic_child_cannot_enter_explicit_handoff(self):
        result = self.publish()
        state = self.state()
        state['links'].append(dict(id=4242))
        self.store.write_text(json.dumps(state))
        self.publish()
        handoff = json.loads((self.root/'output'/'handoff.json').read_text())
        self.assertEqual(handoff['input'],dict(kind='list',urls=[
            f'https://github.com/{ref.replace("#","/issues/")}' for ref in result['issues']]))

    def test_handoff_waves_contain_only_their_target_issues(self):
        self.assertEqual(self.publish()['waves'], [dict(wave=2, issues=['tools/kit#11']),
                                                  dict(wave=4, issues=['orchard/web#12'])])

    def test_lagging_link_read_preserves_journal_and_never_reattaches(self):
        self.publish()
        self.state(lag_links=True)
        with self.assertRaisesRegex(ValueError,'saved sub-issue link'):
            self.publish()
        state = json.loads((self.root/'output'/'run-state.json').read_text())
        self.assertEqual(state['links'],[1011,1012])
        self.assertEqual(self.state()['attaches'],2)
        self.state(lag_links=False)
        self.publish()
        self.assertEqual(self.state()['attaches'],2)

    def test_narrowed_commands_use_only_approved_targets(self):
        self.publish()
        state = self.state()
        state['issues']['tools/kit']['11']['state'] = 'closed'
        self.store.write_text(json.dumps(state))
        for entry in self.decisions['releases']['v3']:
            payload = json.loads(entry['ruling'])
            if payload['key']=='scope':
                payload['answer'] = {'kind':'wave','wave':4}
                entry['ruling'] = json.dumps(payload)
        del self.metadata['tools/kit']
        result = self.publish()
        self.assertEqual(len(result['classification_commands']),3)
        self.assertIn('orchard/web#12 with',result['classification_commands'][0])
        self.assertNotIn('tools/kit#11','\n'.join(result['classification_commands']))

    def test_failed_publish_leaves_no_handoff_file(self):
        self.publish()
        state = self.state()
        issue = state['issues']['orchard/web']['12']
        issue['body'] = issue['body'].replace('Release: v3','Release: v4')
        self.store.write_text(json.dumps(state))
        with self.assertRaisesRegex(ValueError,'release'):
            self.publish()
        self.assertFalse((self.root/'output'/'handoff.json').exists())

    def test_handoff_is_informational_only(self):
        result = self.publish()
        self.assertFalse(result['dispatch_ready'])
        self.assertEqual(result['classification_notice'],
            "classification is completed and verified by the operator's supervised steps; this tool does not verify it")
        state = json.loads((self.root/'output'/'run-state.json').read_text())
        self.assertTrue(all('classification' not in issue for issue in state['issues'].values()))

    def scan_row(self, target, number):
        meta = target['metadata']
        return dict(number=number, labels=meta['labels'] + [meta['work_type']], work_type=[meta['work_type']],
                    required_missing=[], flags=[], classification=dict(
                        impact=dict(state='set', value=meta['impact']),
                        risk=dict(state='set', value=meta['risk']),
                        complexity=dict(state='set', value=meta['complexity']), tier=['standard']))

    def test_status_completeness_and_mutants(self):
        target = self.plan()['targets'][0]
        scan = dict(owner_type='User', classification_axes=dict(tier_values=['standard']))
        row = self.scan_row(target, 11)
        policy = unittest.mock.Mock(stdout=json.dumps({'issue_tier': {'status': 'derived', 'tier': 'standard'}}))
        cases = [
            ('one-tier-label', lambda r, s: r['classification'].update(tier=['standard', 'standard']), 'tier',
             "len(tiers) != 1 or ", ''),
            ('no-tier-flag', lambda r, s: r['flags'].append('tier-conflict'), 'tier-flags',
             "if any(flag.startswith('tier-') for flag in row.get('flags', [])):", 'if False:'),
            ('expected-labels', lambda r, s: r['labels'].remove('ai-generated'), 'expected-labels',
             'if not expected_labels <= labels:', 'if False:'),
            ('required-missing', lambda r, s: r['required_missing'].append('area'), 'required-axes',
             "if row.get('required_missing') != []:", 'if False:'),
            ('owner-type', lambda r, s: s.update(owner_type='Organization'), 'owner-type',
             "if scan.get('owner_type') != expected_owner:", 'if False:'),
        ]
        with unittest.mock.patch.object(self.run, 'helper', return_value='reader'), \
             unittest.mock.patch.object(self.run.subprocess, 'run', return_value=policy):
            self.assertEqual(self.run.evaluate_issue(target, row, scan, self.skills), [])
            source = (ASSETS / 'fleet-run.py').read_text()
            for name, modify, expected, old, new in cases:
                with self.subTest(mutant=name):
                    changed_row, changed_scan = copy.deepcopy(row), copy.deepcopy(scan)
                    modify(changed_row, changed_scan)
                    self.assertIn(expected, self.run.evaluate_issue(target, changed_row, changed_scan, self.skills))
                    self.assertEqual(source.count(old), 1)
                    mutant = dict(self.run.__dict__)
                    mutant_file = self.root / (name + '.py')
                    mutant_file.write_text(source.replace(old, new))
                    exec(compile(mutant_file.read_text(), str(mutant_file), 'exec'), mutant)
                    mutant['helper'] = lambda *args: 'reader'
                    with self.assertRaises(AssertionError):
                        self.assertIn(expected, mutant['evaluate_issue'](target, changed_row, changed_scan, self.skills))

            org = copy.deepcopy(target)
            org['metadata']['owner_type'] = 'organization'
            org['metadata']['issue_type'] = 'Task'
            org_row = copy.deepcopy(row)
            org_row.update(native_type_state='set', native_type='Task')
            org_row['labels'].append('risk:high')
            org_scan = dict(owner_type='Organization', classification_axes=scan['classification_axes'])
            self.assertEqual(self.run.evaluate_issue(org, org_row, org_scan, self.skills), [])
            clause = "elif row.get('native_type_state') != 'set' or row.get('native_type') != meta['issue_type']:"
            self.assertEqual(source.count(clause), 1)
            mutant = dict(self.run.__dict__)
            exec(compile(source.replace(clause, 'elif False:'), str(ASSETS / 'fleet-run.py'), 'exec'), mutant)
            mutant['helper'] = lambda *args: 'reader'
            for field, value in [('native_type', 'Bug'), ('native_type_state', 'unknown')]:
                with self.subTest(issue_type_case=field):
                    invalid = copy.deepcopy(org_row)
                    invalid[field] = value
                    self.assertIn('issue-type', self.run.evaluate_issue(org, invalid, org_scan, self.skills))
                    with self.assertRaises(AssertionError):
                        self.assertIn('issue-type', mutant['evaluate_issue'](org, invalid, org_scan, self.skills))
            org_row['classification']['risk']['value'] = 'high'
            self.assertIn('risk', self.run.evaluate_issue(org, org_row, org_scan, self.skills))
            stale = copy.deepcopy(row)
            stale['classification']['tier'] = ['economy']
            stale_scan = copy.deepcopy(scan)
            stale_scan['classification_axes']['tier_values'].append('economy')
            self.assertIn('tier-derived', self.run.evaluate_issue(target, stale, stale_scan, self.skills))

    def test_status_plan_binding_and_closed_recovery(self):
        self.publish()
        plan = self.plan()
        output = self.root / 'output'
        def scan(args, cwd=None, payload=None):
            repo = args[-1]
            target = next(t for t in plan['targets'] if t['repo'] == repo)
            number = 11 if repo == 'tools/kit' else 12
            return json.dumps(dict(owner_type='User', classification_axes=dict(tier_values=['standard']),
                                   open=[self.scan_row(target, number)]))
        policy = unittest.mock.Mock(stdout=json.dumps({'issue_tier': {'status': 'derived', 'tier': 'standard'}}))
        with unittest.mock.patch.object(self.run, 'command', side_effect=scan), \
             unittest.mock.patch.object(self.run, 'helper', return_value='helper'), \
             unittest.mock.patch.object(self.run.subprocess, 'run', return_value=policy):
            # Preserve the real API stub while replacing only the scan command.
            store = self.state()
            def live(endpoint, *args, **kwargs):
                parts = endpoint.split('/')
                return store['issues']['/'.join(parts[1:3])][parts[4]]
            with unittest.mock.patch.object(self.run, 'api', side_effect=live):
                self.assertTrue(self.run.status(plan, output, self.skills)['dispatch_ready'])
                store['issues']['orchard/web']['12']['state'] = 'closed'
                result = self.run.status(plan, output, self.skills)
                self.assertFalse(result['dispatch_ready'])
                self.assertIn('Reopen orchard/web#12', result['details'][1]['recovery'])
                self.assertIn('narrow the plan to exclude orchard/web then re-publish',
                              result['details'][1]['recovery'])
                source = (ASSETS / 'fleet-run.py').read_text()
                old = "        issue_status = 'pending'"
                self.assertEqual(source.count(old), 1)
                mutant_file = self.root / 'reset-completed-to-pending.py'
                mutant_file.write_text(source.replace(old, "        issue_status = 'complete'"))
                mutant = dict(self.run.__dict__)
                exec(compile(mutant_file.read_text(), str(mutant_file), 'exec'), mutant)
                mutant['api'] = live
                mutant['command'] = scan
                mutant['helper'] = lambda *args: 'helper'
                with self.assertRaises(AssertionError):
                    self.assertFalse(mutant['status'](plan, output, self.skills)['dispatch_ready'])
                changed = copy.deepcopy(plan)
                changed['targets'].pop()
                with self.assertRaisesRegex(ValueError, 'publication'):
                    self.run.status(changed, output, self.skills)
                store['issues']['orchard/web']['12']['state'] = 'open'
                with unittest.mock.patch.object(self.run, 'command', return_value=json.dumps(
                        dict(owner_type='User', classification_axes={}, open=[]))):
                    with self.assertRaisesRegex(ValueError, 'missing or duplicate scan row'):
                        self.run.status(plan, output, self.skills)

    def test_status_republish_recovery(self):
        self.publish()
        output = self.root / 'output'
        def check():
            plan = self.plan()
            store = self.state()
            def live(endpoint, *args, **kwargs):
                parts = endpoint.split('/')
                return store['issues']['/'.join(parts[1:3])][parts[4]]
            def scan(args, cwd=None, payload=None):
                target = next(t for t in plan['targets'] if t['repo'] == args[-1])
                number = 11 if target['repo'] == 'tools/kit' else 12
                return json.dumps(dict(owner_type='User', classification_axes=dict(tier_values=['standard']),
                                       open=[self.scan_row(target, number)]))
            policy = unittest.mock.Mock(stdout=json.dumps({'issue_tier': {'status': 'derived', 'tier': 'standard'}}))
            with unittest.mock.patch.object(self.run, 'api', side_effect=live), \
                 unittest.mock.patch.object(self.run, 'command', side_effect=scan), \
                 unittest.mock.patch.object(self.run, 'helper', return_value='helper'), \
                 unittest.mock.patch.object(self.run.subprocess, 'run', return_value=policy):
                return self.run.status(plan, output, self.skills)
        store = self.state()
        store['issues']['tools/kit']['11']['state'] = 'closed'
        self.store.write_text(json.dumps(store))
        self.assertFalse(check()['dispatch_ready'])
        store['issues']['tools/kit']['11']['state'] = 'open'
        self.store.write_text(json.dumps(store))
        self.assertTrue(check()['dispatch_ready'])
        store['issues']['tools/kit']['11']['state'] = 'closed'
        self.store.write_text(json.dumps(store))
        for entry in self.decisions['releases']['v3']:
            payload = json.loads(entry['ruling'])
            if payload['key'] == 'scope':
                payload['answer'] = {'kind': 'wave', 'wave': 4}
                entry['ruling'] = json.dumps(payload)
        with self.assertRaisesRegex(ValueError, 'publication'):
            check()
        self.publish()
        self.assertTrue(check()['dispatch_ready'])

    def test_status_refuses_transferred_saved_issues(self):
        self.publish()
        plan, output = self.plan(), self.root / 'output'
        original = self.state()
        for repo, number in [('fleet/home', '10'), ('tools/kit', '11')]:
            with self.subTest(repo=repo):
                store = copy.deepcopy(original)
                store['issues'][repo][number]['repository_url'] = 'https://api.github.com/repos/other/repo'
                def live(endpoint, *args, **kwargs):
                    parts = endpoint.split('/')
                    return store['issues']['/'.join(parts[1:3])][parts[4]]
                with unittest.mock.patch.object(self.run, 'api', side_effect=live):
                    with self.assertRaisesRegex(ValueError, f'saved issue transferred from {repo}.*reconcile'):
                        self.run.status(plan, output, self.skills)
                self.assertFalse((output / 'handoff.json').exists())

    def test_status_resolves_relative_skills_root_before_checkout(self):
        output = self.root / 'output'
        output.mkdir()
        plan = self.plan()
        (output / 'plan.json').write_text(json.dumps(plan))
        relative_skills = os.path.relpath(self.skills, Path.cwd())
        args = ['fleet-run.py', 'status', '--inventory', 'inventory', '--decisions', 'decisions',
                '--metadata', 'metadata', '--fleet-repo', 'fleet/home', '--release', 'v3',
                '--output', str(output), '--skills-root', relative_skills]
        with unittest.mock.patch.object(sys, 'argv', args), \
             unittest.mock.patch.object(self.run.decisions, 'read_yaml', return_value={}), \
             unittest.mock.patch.object(self.run.decisions, 'load', return_value={}), \
             unittest.mock.patch.object(self.run, 'build_plan', return_value=plan), \
             unittest.mock.patch.object(self.run, 'status', return_value={}) as status:
            self.run.main()
        self.assertEqual(status.call_args.args[2], self.skills.resolve())

    def test_status_only_reads_github_and_preserves_run_files(self):
        self.publish()
        plan, output = self.plan(), self.root / 'output'
        (output / 'plan.json').write_text(json.dumps(plan))
        store = self.state()
        calls = []
        def live(endpoint, method='GET', payload=None, pages=False):
            calls.append((endpoint, method))
            parts = endpoint.split('/')
            return store['issues']['/'.join(parts[1:3])][parts[4]]
        def scan(args, cwd=None, payload=None):
            target = next(t for t in plan['targets'] if t['repo'] == args[-1])
            number = 11 if target['repo'] == 'tools/kit' else 12
            return json.dumps(dict(owner_type='User', classification_axes=dict(tier_values=['standard']),
                                   open=[self.scan_row(target, number)]))
        def files():
            return {str(path.relative_to(output)): path.read_bytes() for path in output.rglob('*')
                    if path.is_file() and path != output / 'handoff.json'}
        policy = unittest.mock.Mock(stdout=json.dumps({'issue_tier': {'status': 'derived', 'tier': 'standard'}}))
        before = files()
        with unittest.mock.patch.object(self.run, 'api', side_effect=live), \
             unittest.mock.patch.object(self.run, 'command', side_effect=scan), \
             unittest.mock.patch.object(self.run, 'helper', return_value='helper'), \
             unittest.mock.patch.object(self.run.subprocess, 'run', return_value=policy):
            result = self.run.status(plan, output, self.skills)
            handoff = (output / 'handoff.json').read_bytes()
            self.run.status(plan, output, self.skills)
        self.assertTrue(result['dispatch_ready'])
        self.assertTrue(calls)
        self.assertTrue(all(method == 'GET' for _, method in calls), calls)
        self.assertEqual(before, files())
        self.assertEqual(handoff, (output / 'handoff.json').read_bytes())
        self.assertEqual(json.loads((output / 'handoff.json').read_text()), result)

    def test_status_requires_live_open_epic(self):
        self.publish()
        plan, output = self.plan(), self.root / 'output'
        original = self.state()
        policy = unittest.mock.Mock(stdout=json.dumps({'issue_tier': {'status': 'derived', 'tier': 'standard'}}))
        def check(store, runner=None):
            runner = runner or self.run
            def live(endpoint, *args, **kwargs):
                parts = endpoint.split('/')
                issue = store['issues'].get('/'.join(parts[1:3]), {}).get(parts[4])
                if issue is None:
                    raise OSError('issue missing')
                return issue
            def scan(args, cwd=None, payload=None):
                target = next(t for t in plan['targets'] if t['repo'] == args[-1])
                number = 11 if target['repo'] == 'tools/kit' else 12
                return json.dumps(dict(owner_type='User', classification_axes=dict(tier_values=['standard']),
                                       open=[self.scan_row(target, number)]))
            with unittest.mock.patch.object(runner, 'api', side_effect=live), \
                 unittest.mock.patch.object(runner, 'command', side_effect=scan), \
                 unittest.mock.patch.object(runner, 'helper', return_value='helper'), \
                 unittest.mock.patch.object(runner.subprocess, 'run', return_value=policy):
                return runner.status(plan, output, self.skills)
        source = (ASSETS / 'fleet-run.py').read_text()
        epic_check = ("    live_epic = api(f'repos/{plan[\"fleet_repo\"]}/issues/{epic}')\n"
                      "    verify_saved_repository(live_epic, plan['fleet_repo'])\n"
                      "    verify_tracking_issue(plan, None, None, live_epic)\n"
                      "    require(live_epic.get('state') == 'open', 'fleet epic is closed; reopen it and run status again')\n")
        self.assertEqual(source.count(epic_check), 1)
        mutant = types.ModuleType('without_epic_check')
        mutant.__file__ = str(ASSETS / 'fleet-run.py')
        mutant_source = source.replace(epic_check, '').replace(
            "    verify_report_markers(plan, epic, live_epic, plan['fleet_repo'], 'fleet')\n", '')
        exec(compile(mutant_source, str(ASSETS / 'fleet-run.py'), 'exec'), mutant.__dict__)
        for name in ('closed', 'repurposed', 'wrong-release', 'missing'):
            with self.subTest(case=name):
                store = copy.deepcopy(original)
                epic = store['issues']['fleet/home']['10']
                if name == 'closed':
                    epic['state'] = 'closed'
                elif name == 'repurposed':
                    epic['body'] = epic['body'].replace(self.run.identity(plan), 'other')
                elif name == 'wrong-release':
                    epic['body'] = epic['body'].replace('Release: v3', 'Release: v4')
                else:
                    del store['issues']['fleet/home']['10']
                with self.assertRaises((ValueError, OSError)):
                    check(store)
                self.assertFalse((output / 'handoff.json').exists())
                self.assertTrue(check(store, runner=mutant)['dispatch_ready'])
        reopened = copy.deepcopy(original)
        reopened['issues']['fleet/home']['10']['state'] = 'closed'
        with self.assertRaisesRegex(ValueError, 'reopen it and run status again'):
            check(reopened)
        reopened['issues']['fleet/home']['10']['state'] = 'open'
        self.assertTrue(check(reopened)['dispatch_ready'])

    def test_status_requires_valid_report_markers(self):
        self.publish()
        plan, output, original = self.plan(), self.root / 'output', self.state()
        policy = unittest.mock.Mock(stdout=json.dumps({'issue_tier': {'status': 'derived', 'tier': 'standard'}}))
        def check(store):
            def live(endpoint, *args, **kwargs):
                parts = endpoint.split('/')
                return store['issues']['/'.join(parts[1:3])][parts[4]]
            def scan(args, cwd=None, payload=None):
                target = next(t for t in plan['targets'] if t['repo'] == args[-1])
                number = 11 if target['repo'] == 'tools/kit' else 12
                return json.dumps(dict(owner_type='User', classification_axes=dict(tier_values=['standard']),
                                       open=[self.scan_row(target, number)]))
            with unittest.mock.patch.object(self.run, 'api', side_effect=live), \
                 unittest.mock.patch.object(self.run, 'command', side_effect=scan), \
                 unittest.mock.patch.object(self.run, 'helper', return_value='helper'), \
                 unittest.mock.patch.object(self.run.subprocess, 'run', return_value=policy):
                return self.run.status(plan, output, self.skills)
        self.assertTrue(check(original)['dispatch_ready'])
        verify = self.run.verify_report_markers
        for repo, number, kind in [('fleet/home', '10', 'fleet'), ('tools/kit', '11', 'repository')]:
            begin = f'<!-- fleet-report:fleet/home#10:{kind}:begin -->'
            end = f'<!-- fleet-report:fleet/home#10:{kind}:end -->'
            body = original['issues'][repo][number]['body']
            for name, damaged in [('missing', body.replace(begin, '').replace(end, '')),
                                  ('duplicate', body + begin + '\n'),
                                  ('reversed', body.replace(begin, 'TEMP').replace(end, begin).replace('TEMP', end)),
                                  ('inline', body.replace(begin, 'prefix ' + begin)),
                                  ('quoted', body + 'Quoted: ' + begin + '\n')]:
                with self.subTest(kind=kind, case=name):
                    store = copy.deepcopy(original)
                    store['issues'][repo][number]['body'] = damaged
                    with self.assertRaisesRegex(ValueError, rf'{repo}#{number}: .*restore.*retry'):
                        check(store)
                    self.assertFalse((output / 'handoff.json').exists())
                    self.assertEqual(store['issues'][repo][number]['body'], damaged)
                    with unittest.mock.patch.object(self.run, 'verify_report_markers',
                                                    side_effect=lambda plan, epic, issue, repo, actual:
                                                    None if actual == kind else verify(plan, epic, issue, repo, actual)):
                        self.assertTrue(check(store)['dispatch_ready'])
        self.assertEqual(original, self.state())

    def test_status_rejects_multiple_work_types(self):
        target = self.plan()['targets'][0]
        row = self.scan_row(target, 11)
        row['work_type'] = ['task', 'bug']
        scan = dict(owner_type='User', classification_axes=dict(tier_values=['standard']))
        policy = unittest.mock.Mock(stdout=json.dumps({'issue_tier': {'status': 'derived', 'tier': 'standard'}}))
        with unittest.mock.patch.object(self.run, 'helper', return_value='reader'), \
             unittest.mock.patch.object(self.run.subprocess, 'run', return_value=policy):
            self.assertIn('work-type', self.run.evaluate_issue(target, row, scan, self.skills))

    def test_status_rejects_non_dispatchable_labels(self):
        self.publish()
        plan, output = self.plan(), self.root / 'output'
        store = self.state()
        policy = unittest.mock.Mock(stdout=json.dumps({'issue_tier': {'status': 'derived', 'tier': 'standard'}}))
        def live(endpoint, *args, **kwargs):
            parts = endpoint.split('/')
            return store['issues']['/'.join(parts[1:3])][parts[4]]
        def scan(args, cwd=None, payload=None):
            target = next(t for t in plan['targets'] if t['repo'] == args[-1])
            number = 11 if target['repo'] == 'tools/kit' else 12
            row = self.scan_row(target, number)
            row['labels'] = store['issues'][target['repo']][str(number)]['labels']
            return json.dumps(dict(owner_type='User', classification_axes=dict(tier_values=['standard']), open=[row]))
        def status(runner):
            with unittest.mock.patch.object(runner, 'api', side_effect=live), \
                 unittest.mock.patch.object(runner, 'command', side_effect=scan), \
                 unittest.mock.patch.object(runner, 'helper', return_value='helper'), \
                 unittest.mock.patch.object(runner.subprocess, 'run', return_value=policy):
                return runner.status(plan, output, self.skills)
        source = (ASSETS / 'fleet-run.py').read_text()
        check = "    if {label.lower() for label in labels} & NON_DISPATCHABLE_LABELS:\n        missing.append('non-dispatchable-label')\n"
        self.assertEqual(source.count(check), 1)
        mutant = types.ModuleType('without_dispatch_check')
        mutant.__file__ = str(ASSETS / 'fleet-run.py')
        exec(compile(source.replace(check, ''), str(ASSETS / 'fleet-run.py'), 'exec'), mutant.__dict__)
        self.assertTrue(status(self.run)['dispatch_ready'])
        for label in ('umbrella', 'human', 'Human'):
            with self.subTest(label=label):
                issue = store['issues']['tools/kit']['11']
                issue['labels'].append(label)
                try:
                    result = status(self.run)
                    self.assertFalse(result['dispatch_ready'])
                    self.assertIn('non-dispatchable-label', result['details'][0]['missing'])
                    self.assertTrue(status(mutant)['dispatch_ready'])
                finally:
                    issue['labels'].remove(label)

    def test_non_dispatchable_labels_match_slate_input(self):
        source = (ASSETS.parents[2] / 'universal/orchestrate/assets/slate-input.mjs').read_text()
        match = re.search(r"\[([^\]]+)\]\.includes\(label\.toLowerCase\(\)\)", source)
        self.assertIsNotNone(match)
        self.assertEqual(self.run.NON_DISPATCHABLE_LABELS, set(re.findall(r"'([^']+)'", match.group(1))))

    def test_status_scans_unflagged_and_verifies_live_identity(self):
        self.publish()
        plan = self.plan()
        output = self.root / 'output'
        original = self.state()
        state_file = output / 'run-state.json'
        journal = json.loads(state_file.read_text())
        policy = unittest.mock.Mock(stdout=json.dumps({'issue_tier': {'status': 'derived', 'tier': 'standard'}}))
        def run_status(store, filter_scan=False, runner=None):
            runner = runner or self.run
            def live(endpoint, *args, **kwargs):
                parts = endpoint.split('/')
                return store['issues']['/'.join(parts[1:3])][parts[4]]
            def scan(args, cwd=None, payload=None):
                target = next(t for t in plan['targets'] if t['repo'] == args[-1])
                number = journal['issues'][self.run.identity(plan, target)]['number']
                row = self.scan_row(target, number)
                rows = [row] if not filter_scan or '--all' in args or row['flags'] else []
                return json.dumps(dict(owner_type='User', classification_axes=dict(tier_values=['standard']), open=rows))
            with unittest.mock.patch.object(runner, 'api', side_effect=live), \
                 unittest.mock.patch.object(runner, 'command', side_effect=scan), \
                 unittest.mock.patch.object(runner, 'helper', return_value='helper'), \
                 unittest.mock.patch.object(runner.subprocess, 'run', return_value=policy):
                return runner.status(plan, output, self.skills)
        source = (ASSETS / 'fleet-run.py').read_text()
        def mutant(name, old, new):
            self.assertEqual(source.count(old), 1)
            path = self.root / (name + '.py')
            path.write_text(source.replace(old, new))
            module = types.ModuleType(name)
            module.__file__ = str(ASSETS / 'fleet-run.py')
            exec(compile(path.read_text(), str(path), 'exec'), module.__dict__)
            return module
        with self.subTest(case='unflagged'):
            self.assertTrue(run_status(original, filter_scan=True)['dispatch_ready'])
            without_all = mutant('scan-all', "'--all', '--repo', target['repo']", "'--repo', target['repo']")
            with self.assertRaises(ValueError):
                run_status(original, filter_scan=True, runner=without_all)
        without_identity = mutant('verify-live-identity',
                                  '        verify_tracking_issue(plan, target, epic, live)\n', '')
        target = plan['targets'][0]
        repo = target['repo']
        number = journal['issues'][self.run.identity(plan, target)]['number']
        issue = original['issues'][repo][str(number)]
        for name, mutate in [
            ('repurposed', lambda body: body.replace(self.run.identity(plan, target), 'other marker')),
            ('release', lambda body: body.replace('Release: v3', 'Release: v4')),
            ('repository', lambda body: body.replace('Repository: tools/kit', 'Repository: tools/other')),
            ('epic', lambda body: body.replace('Fleet epic: https://github.com/fleet/home/issues/10', '')),
        ]:
            with self.subTest(case=name):
                store = copy.deepcopy(original)
                store['issues'][repo][str(number)]['body'] = mutate(issue['body'])
                with self.assertRaises(ValueError):
                    run_status(store)
                self.assertTrue(run_status(store, runner=without_identity)['dispatch_ready'])
        pull = copy.deepcopy(original)
        pull['issues'][repo][str(number)]['pull_request'] = {}
        with self.assertRaises(ValueError):
            run_status(pull)
        self.assertTrue(run_status(pull, runner=without_identity)['dispatch_ready'])
        swapped = copy.deepcopy(original)
        swapped['issues'][repo]['99'] = dict(
            issue, number=99, body=issue['body'].replace(self.run.identity(plan, target), 'unrelated classified issue'))
        journal['issues'][self.run.identity(plan, target)]['number'] = 99
        state_file.write_text(json.dumps(journal))
        with self.assertRaises(ValueError):
            run_status(swapped)
        self.assertTrue(run_status(swapped, runner=without_identity)['dispatch_ready'])

    def test_user_reply_approval_and_named_repository_routing(self):
        for file in [ASSETS.parent/'SKILL.md',ASSETS.parent/'references'/'fleet-run.md']:
            text = file.read_text()
            self.assertTrue("user's reply" in text,file.name)
            self.assertTrue('names one repository' in text,file.name)

    def test_attached_links_must_be_verified(self):
        self.state(hide_verification_links=True)
        with self.assertRaisesRegex(ValueError,'sub-issue links not verified'):
            self.publish()
        self.assertFalse((self.root/'output'/'handoff.json').exists())

    def test_routing(self):
        text = (ASSETS.parent / 'SKILL.md').read_text()
        self.assertTrue('Bare `/standardize-repo`' in text and 'references/fleet-run.md' in text
                        and '/standardize-repo <repo-or-path> audit' in text)

    def test_description_has_complete_mode_routing(self):
        text = (ASSETS.parent / 'SKILL.md').read_text().split('---', 2)[1]
        self.assertNotIn('approval. Explicit\n', text)
        self.assertIn('Covers three modes', text)
        self.assertTrue(all(mode in text for mode in ['new-repo', 'adopt-existing', 'update', 'audit']))
        self.assertTrue('bare invocation' in text and 'single-repository form' in text)

    def test_reference_example_and_argument_parse_boundary(self):
        text = (ASSETS.parent / 'references' / 'fleet-run.md').read_text()
        example = text.split('```yaml\n', 1)[1].split('```', 1)[0]
        result = subprocess.run(['yq', '-o=json', '-I=0', '.'], input=example,
                                capture_output=True, text=True, check=True)
        labels = json.loads(result.stdout)['epic']['labels']
        self.assertIn('epic', labels)
        self.assertNotIn('umbrella', labels)
        self.assertIn('once the arguments parse', text)
        self.assertIn('usage error leaves the previous file', text)


if __name__ == '__main__':
    import unittest.mock
    unittest.main()
