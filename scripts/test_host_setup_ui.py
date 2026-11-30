import copy
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch
import zipfile

import qualify_host_setup_ui as fixture


class AdmissionTests(unittest.TestCase):
    def test_rejects_kept_host_and_redirected_home_before_setup(self):
        env = {'GITHUB_ACTIONS': 'true', 'RUNNER_ENVIRONMENT': 'github-hosted',
               'AMPLIFIER_HOST_SETUP_UI': '1'}
        fixture.hosted_guard(env, 'darwin', 501, '/Users/runner', '/Users/runner', 501)
        for altered, system, uid, home, console in [
            ({}, 'darwin', 501, '/Users/runner', 501),
            (dict(env, RUNNER_ENVIRONMENT='self-hosted'), 'darwin', 501, '/Users/runner', 501),
            (env, 'linux', 501, '/Users/runner', 501),
            (env, 'darwin', 0, '/Users/runner', 0),
            (env, 'darwin', 501, '/tmp/fake-home', 501),
            (env, 'darwin', 501, '/Users/runner', 502),
            (dict(env, HTTPS_PROXY='http://example.test'), 'darwin', 501, '/Users/runner', 501),
            (dict(env, AMPLIFIER_HOME='/tmp/state'), 'darwin', 501, '/Users/runner', 501),
        ]:
            with self.subTest(altered=altered, home=home), self.assertRaises(ValueError):
                fixture.hosted_guard(altered, system, uid, home, '/Users/runner', console)

    def test_real_connection_requires_key_model_and_safe_https_url(self):
        self.assertEqual(fixture.connection_input('private-test-key', 'gpt-6.2-sol', 'https://api.openai.com/v1')['model'], 'gpt-6.2-sol')
        for key, model, url in [('', 'm', 'https://api.example.test'), ('k', '', 'https://api.example.test'),
                                ('k', 'm', 'http://api.example.test'), ('k', 'm', 'https://k@api.example.test'),
                                ('k', 'm', 'https://api.example.test/?key=k')]:
            with self.subTest(url=url), self.assertRaises(ValueError):
                fixture.connection_input(key, model, url)


class CandidateTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(); self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.info = {
            'schema_version': 1, 'product': 'amplifier-host-installer', 'recoveryOnly': False,
            'target': 'darwin-aarch64', 'native': {'source': 'a' * 40, 'version': '1.0.0', 'build': '2'},
            'producer': {'repository': fixture.REPO, 'revision': 'a' * 40, 'run_id': '42'},
            'signing': {'kind': 'DeveloperID', 'notarized': True, 'diskImageNotarized': True},
            'host': {'version': '1.2.3', 'archive_sha256': '', 'manifest_sha256': ''}, 'assets': {}}
        archive = self.root / 'amplifier-unified-setup-1.2.3-darwin-aarch64.zip'
        import hashlib
        with zipfile.ZipFile(archive, 'w') as package:
            prefix = 'Amplifier Host Setup.app/Contents/'
            package.writestr(prefix + 'Info.plist', plistlib.dumps({
                'CFBundleIdentifier': fixture.BUNDLE, 'CFBundleExecutable': 'AmplifierHostSetup',
                'CFBundleShortVersionString': '1.0.0', 'CFBundleVersion': '2'}))
            for name, field, data in [('host.zip', 'archive_sha256', b'host'),
                                      ('host.manifest.json', 'manifest_sha256', b'manifest')]:
                package.writestr(prefix + 'Resources/Host/' + name, data)
                self.info['host'][field] = hashlib.sha256(data).hexdigest()
        self.info['assets'][archive.name] = fixture.sha(archive)
        self.save()
        self.run = {'id': 42, 'run_attempt': 1, 'status': 'completed', 'conclusion': 'success',
                    'repository': {'full_name': fixture.REPO}, 'head_sha': 'a' * 40,
                    'path': '.github/workflows/host-setup-candidate.yml'}

    def save(self):
        (self.root / 'HOST-SETUP-CANDIDATE.json').write_text(json.dumps(self.info))

    def check(self, run=None):
        return fixture.check_candidate(self.root, self.run if run is None else run, 'darwin-aarch64', 42, 1)

    def test_wrong_attempt_failed_producer_or_different_source_cannot_pass(self):
        self.check()
        self.check(dict(self.run, path='.github/workflows/full-candidate.yml'))
        for change in [{'run_attempt': 2}, {'conclusion': 'failure'}, {'head_sha': 'b' * 40},
                       {'path': '.github/workflows/checks.yml'}, {'id': 43}]:
            with self.subTest(change=change), self.assertRaises(ValueError):
                self.check(dict(self.run, **change))

    def test_recovery_unsigned_and_modified_archives_are_not_setup_proof(self):
        for section, key, value in [(None, 'recoveryOnly', True), (None, 'product', 'amplifier-host-recovery'),
                                    ('signing', 'notarized', False), ('signing', 'diskImageNotarized', False)]:
            original = copy.deepcopy(self.info)
            (self.info if section is None else self.info[section])[key] = value; self.save()
            with self.subTest(key=key), self.assertRaises(ValueError):
                self.check()
            self.info = original; self.save()
        next(self.root.glob('*.zip')).write_bytes(b'replaced')
        with self.assertRaises(ValueError):
            self.check()


class EvidenceTests(unittest.TestCase):
    def test_empty_or_changed_legacy_state_is_not_continuity(self):
        baseline = {'dataIdentity': 'identity', 'tlsFingerprint': 'tls', 'chatIds': ['chat'],
                    'inputIds': ['held-input'], 'modelSelections': {'chat': 'model'},
                    'stopStates': {'chat': True}, 'historyDigest': 'history'}
        fixture.check_continuity(baseline, copy.deepcopy(baseline))
        for key in fixture.CONTINUITY:
            changed = copy.deepcopy(baseline); changed[key] = 'different'
            with self.subTest(key=key), self.assertRaises(ValueError):
                fixture.check_continuity(baseline, changed)
        with self.assertRaises(ValueError):
            fixture.check_continuity({}, {})

    def test_synthetic_inference_and_incomplete_generations_do_not_pass(self):
        proof = {'inference': 'live OpenAI API', 'endpoint': 'https://api.openai.com/v1', 'terminal': 'completed',
                 'providerRequestCount': 1, 'completedGenerations': 1, 'sessionId': 'owned-chat',
                 'inputId': 'owned-input', 'provider': 'openai', 'model': 'gpt-6.2-sol',
                 'generationId': 'owned-generation', 'nonce': 'nonce', 'assistantText': 'nonce'}
        reply = {'ok': True, 'chat': proof}
        fixture.check_model(reply, 'nonce')
        for change in [{'inference': 'synthetic-loopback'}, {'providerRequestCount': 0},
                       {'terminal': 'running'}, {'assistantText': 'wrong'}, {'completedGenerations': 2},
                       {'endpoint': 'http://localhost:8000'}, {'model': 'different-model'},
                       {'provider': ''}, {'generationId': ''}, {'nonce': 'old-input'}]:
            with self.subTest(change=change), self.assertRaises(ValueError):
                fixture.check_model({'ok': True, 'chat': dict(proof, **change)}, 'nonce')


class InstalledRuntimeTests(unittest.TestCase):
    def setUp(self):
        previous = os.umask(0o022); self.addCleanup(os.umask, previous)
        self.temp = tempfile.TemporaryDirectory(); self.addCleanup(self.temp.cleanup)
        self.home = Path(self.temp.name).resolve()
        self.entry = self.home / 'uv tool/bin/amplifier-unified'
        self.entry.parent.mkdir(parents=True)
        self.python = self.entry.parent / 'python3.13'; self.python.touch()
        self.entry.write_text('#!' + str(self.python) + '\nfrom amplifier_web.cli import main\n')
        self.app_home = self.home / '.amplifier-unified'; self.app_home.mkdir()
        self.ownership = self.home / 'session state'
        self.registration = self.home / fixture.REGISTRATION
        self.registration.parent.mkdir(parents=True)
        self.command = [str(self.entry), '--no-open', '--data-dir', str(self.app_home),
                        '--workspace', str(self.home / 'workspace'), 'serve']
        self.save()

    def save(self):
        self.registration.write_bytes(plistlib.dumps({'Label': 'com.microsoft.amplifier-unified',
            'AmplifierUnifiedMarker': 'amplifier-unified launch agent v1', 'ProgramArguments': self.command,
            'EnvironmentVariables': {'AMPLIFIER_SESSION_STATE_HOME': str(self.ownership)}}))

    def baseline_journey(self, *, stopped=None, start=None, failure=None):
        from types import SimpleNamespace
        journey = fixture.Journey.__new__(fixture.Journey)
        calls = []
        def run(command, **options):
            self.assertEqual(command[:7], [self.python, '-B', '-I', '-m', 'amplifier_web',
                                           '--data-dir', self.app_home])
            action = command[7:]
            calls.append(action)
            if action == failure:
                raise ValueError('The original command did not complete')
            if action == ['service', 'stop']:
                return SimpleNamespace(returncode=0, stdout='')
            if action == ['service', 'status', '--json']:
                self.assertFalse(options['check'])
                code, body = stopped or (1, {'ok': False, 'service': 'stopped'})
                return SimpleNamespace(returncode=code, stdout=json.dumps(body))
            if action == ['setup-tls', 'default']:
                return SimpleNamespace(returncode=0, stdout='Created app-owned local CA and leaf certificate.\n')
            self.assertEqual(action, ['service', 'start', '--json'])
            return SimpleNamespace(returncode=0, stdout=json.dumps(start or {
                'ok': True, 'service': 'running', 'url': 'https://localhost:8941'}))
        journey.run = run
        return journey, calls

    def test_legacy_baseline_accepts_empty_stop_output_and_leaves_https_running(self):
        journey, calls = self.baseline_journey()
        with patch.object(Path, 'home', return_value=self.home):
            result = journey.prepare_legacy_baseline()
        self.assertEqual(calls, [['service', 'stop'], ['service', 'status', '--json'],
                                 ['setup-tls', 'default'], ['service', 'start', '--json']])
        self.assertTrue(result['ordinaryStopConfirmed'] and result['ordinaryHTTPSStartConfirmed'])
        self.assertTrue(result['ownershipDirectoryCreated'] and result['migrationStartsWithRunningHost'])
        self.assertFalse(result['nativeTrustImported'])
        self.assertEqual(self.ownership.stat().st_mode & 0o777, 0o700)

    def test_baseline_does_not_change_tls_or_start_after_an_unconfirmed_stop(self):
        for response in [(0, {'ok': True, 'service': 'running'}),
                         (1, {'ok': False, 'service': 'unavailable'}),
                         (1, {'ok': False, 'service': 'stopped', 'responding': True}),
                         (2, {'ok': False, 'service': 'stopped'})]:
            journey, calls = self.baseline_journey(stopped=response)
            with self.subTest(response=response), patch.object(Path, 'home', return_value=self.home), self.assertRaises(ValueError):
                journey.prepare_legacy_baseline()
            self.assertEqual(calls, [['service', 'stop'], ['service', 'status', '--json']])
            self.assertFalse(self.ownership.exists())

    def test_baseline_never_retries_failed_service_or_tls_effects(self):
        sequence = [['service', 'stop'], ['service', 'status', '--json'],
                    ['setup-tls', 'default'], ['service', 'start', '--json']]
        for action in (sequence[0], sequence[2], sequence[3]):
            journey, calls = self.baseline_journey(failure=action)
            with self.subTest(action=action), patch.object(Path, 'home', return_value=self.home), self.assertRaises(ValueError):
                journey.prepare_legacy_baseline()
            self.assertEqual(calls, sequence[:sequence.index(action) + 1])

    def test_baseline_requires_https_health_after_start(self):
        for change in [{'ok': False}, {'service': 'starting'}, {'url': 'http://localhost:8941'}]:
            start = {'ok': True, 'service': 'running', 'url': 'https://localhost:8941', **change}
            journey, calls = self.baseline_journey(start=start)
            with self.subTest(change=change), patch.object(Path, 'home', return_value=self.home), self.assertRaises(ValueError):
                journey.prepare_legacy_baseline()
            self.assertEqual(calls.count(['service', 'start', '--json']), 1)

    def test_baseline_uses_only_the_owned_service_session_folder(self):
        original = self.ownership
        alias = self.home / 'alias'; alias.symlink_to(self.app_home, target_is_directory=True)
        for location in (self.home.parent / 'outside-account', self.home, alias / 'sessions'):
            self.ownership = location; self.save()
            journey, calls = self.baseline_journey()
            with self.subTest(location=location), patch.object(Path, 'home', return_value=self.home), self.assertRaises(ValueError):
                journey.prepare_legacy_baseline()
            self.assertEqual(calls, [])
        self.ownership = original; self.save()

    def test_baseline_preserves_existing_session_storage_and_refuses_unsafe_permissions(self):
        self.ownership.mkdir(mode=0o700)
        saved = self.ownership / 'retained'; saved.write_bytes(b'unchanged')
        journey, calls = self.baseline_journey()
        with patch.object(Path, 'home', return_value=self.home):
            result = journey.prepare_legacy_baseline()
        self.assertFalse(result['ownershipDirectoryCreated'])
        self.assertEqual(saved.read_bytes(), b'unchanged')
        self.ownership.chmod(0o777)
        journey, calls = self.baseline_journey()
        with patch.object(Path, 'home', return_value=self.home), self.assertRaises(ValueError):
            journey.prepare_legacy_baseline()
        self.assertNotIn(['setup-tls', 'default'], calls)
        self.assertEqual(self.ownership.stat().st_mode & 0o777, 0o777)

    def test_legacy_uses_service_entry_point_python_not_path_or_cwd(self):
        for wrapper in (False, True):
            with self.subTest(wrapper=wrapper):
                if wrapper:
                    import shlex
                    self.entry.write_text("#!/bin/sh\n'''exec' " + shlex.quote(str(self.python))
                                          + " \"$0\" \"$@\"\n' '''\nfrom amplifier_web.cli import main\n")
                selected = fixture.installed_runtime(self.home)
                self.assertEqual(selected['python'], self.python)
                self.assertEqual(selected['kind'], 'script')
                self.assertEqual(selected['home'], self.app_home)

    def test_consumer_uses_completed_record_and_requires_exact_service_binding(self):
        root = self.home / 'Library/Application Support/Amplifier Host'
        bootstrap = root / 'bootstrap/python'; (bootstrap / 'bin').mkdir(parents=True)
        python = bootstrap / 'bin/python3.13'; python.touch()
        launcher = root / 'bin/amplifier-unified'; launcher.parent.mkdir(); launcher.touch()
        self.command[0] = str(launcher); self.save()
        (self.app_home / 'config').mkdir()
        (self.app_home / 'config/consumer-installation.json').write_text(json.dumps({'schemaVersion': 1, 'root': str(root)}))
        record = {'phase': 'complete', 'root': str(root), 'home': str(self.app_home),
                  'launcher': str(launcher), 'bootstrap': str(bootstrap)}
        (root / 'consumer-installation.json').write_text(json.dumps(record))
        self.assertEqual(fixture.installed_runtime(self.home)['python'], python)
        record['launcher'] = str(self.entry)
        (root / 'consumer-installation.json').write_text(json.dumps(record))
        with self.assertRaises(ValueError):
            fixture.installed_runtime(self.home)

    def test_other_home_or_custom_command_is_never_selected(self):
        self.command[3] = '/another/account/app'; self.save()
        with self.assertRaises(ValueError):
            fixture.installed_runtime(self.home)

    def test_state_invocation_uses_installed_isolated_python_and_exact_request(self):
        from types import SimpleNamespace
        journey = fixture.Journey.__new__(fixture.Journey)
        journey.args = SimpleNamespace(case='fresh', state_owner=Path('/selected/source'))
        journey.private = self.home / 'proof'; journey.connection = self.home / 'connection.json'
        journey.metadata = {'host': {'version': '0.137.8', 'source': 'a' * 40}}
        calls = []
        def run(command, **options):
            calls.append((command, json.loads(options['input'])))
            return SimpleNamespace(stdout='{"schemaVersion":1,"ok":true}')
        journey.run = run
        root = self.home / 'Amplifier'
        with patch.object(fixture, 'installed_runtime', return_value={'python': self.python,
                'kind': 'consumer', 'root': root}):
            journey.state('initialize', nonce='AMPLIFIER-SEED-01234567')
        command, request = calls[0]
        self.assertEqual(command[:3], [self.python, '-B', '-I'])
        self.assertEqual(request['operation'], 'initialize')
        self.assertEqual(request['installationRoot'], str(root))
        self.assertEqual(request['expectedRevision'], 'a' * 40)
        self.assertNotIn('baselineVersion', request)

    def cleanup_journey(self):
        from types import SimpleNamespace
        journey = fixture.Journey.__new__(fixture.Journey)
        journey.created_installation = True; journey.setup_started = False
        journey.private = self.home / 'Library/Caches/AmplifierSetupUI/fresh-owned'
        journey.private.mkdir(parents=True, mode=0o700)
        journey.connection = journey.private / 'connection.json'
        journey.connection.write_text('{"apiKey":"private-sentinel"}')
        journey.evidence = self.home / 'evidence'; journey.evidence.mkdir()
        journey.report = {'nativeUI': True, 'realModel': True, 'hostsFileFixtureRemoved': True}
        calls = []
        def run(command, **options):
            calls.append(command)
            if command[0] == self.entry:
                self.assertEqual(command, [self.entry, '--data-dir', self.app_home, 'service', 'uninstall'])
                self.registration.unlink()
                return SimpleNamespace(returncode=0)
            self.assertEqual(command[:2], ['launchctl', 'print'])
            return SimpleNamespace(returncode=113 if command[-1].endswith('/com.microsoft.amplifier-unified') else 0)
        journey.run = run
        return journey, calls

    def test_cleanup_uses_normal_owner_and_does_not_claim_data_or_trust_removal(self):
        journey, calls = self.cleanup_journey()
        with patch.object(Path, 'home', return_value=self.home):
            journey.finish()
        self.assertEqual(calls[0][-2:], ['service', 'uninstall'])
        cleanup = journey.report['cleanup']
        self.assertTrue(cleanup['serviceAbsent'] and cleanup['registrationAbsent'])
        self.assertTrue(cleanup['connectionFileRemoved'] and cleanup['privateFixtureFilesRemoved'])
        self.assertFalse(cleanup['remainingResources']['applicationDataRemoved'])
        self.assertFalse(cleanup['remainingResources']['nativeTrustRemovalObserved'])
        self.assertTrue(self.app_home.is_dir())
        self.assertNotIn('private-sentinel', (journey.evidence / 'result.json').read_text())

    def test_changed_service_is_kept_and_private_connection_is_still_removed(self):
        journey, calls = self.cleanup_journey()
        self.command[3] = '/another/account/app'; self.save()
        with patch.object(Path, 'home', return_value=self.home):
            journey.finish()
        self.assertFalse(journey.report['ok'])
        self.assertEqual(calls, [])
        self.assertTrue(self.registration.exists())
        self.assertTrue(journey.report['cleanup']['connectionFileRemoved'])

    @unittest.skipUnless(os.environ.get('QUALIFICATION_STATE_OWNER'), 'Exact Unified state-owner checkout required')
    def test_request_matches_actual_selected_shared_helper(self):
        root = Path(os.environ['QUALIFICATION_STATE_OWNER'])
        spec = importlib.util.spec_from_file_location('consumer_macos_ui_state', root / 'tests/fixtures/consumer_macos_ui_state.py')
        state = importlib.util.module_from_spec(spec); spec.loader.exec_module(state)
        for operation in ('seed', 'initialize', 'observe', 'chat', 'cleanup'):
            value = fixture.state_request(operation, 'fresh', Path.home() / 'private-proof',
                Path.home() / 'connection.json', '0.137.8', 'a' * 40,
                nonce='AMPLIFIER-UI-01234567')
            self.assertEqual(state.request(value), value)


@unittest.skipUnless(shutil.which('node'), 'Node is needed for JXA language/control-flow checks')
class NativeInteractionLogicTests(unittest.TestCase):
    # These execute the actual JXA string, including the terminal button which
    # destroys its window. They are not a macOS Accessibility qualification.
    def exercise(self, *, processes=1, buttons=1, enabled=True, expected_pid='42'):
        harness = r'''
let alive = true, clicks = 0, focused = false;
function live(value) { if (!alive) throw Error('Window no longer exists'); return value; }
const button = {role:()=>live('AXButton'), name:()=>live('Open Amplifier'),
  enabled:()=>live(ENABLED), uiElements:()=>live([]), click:()=>{clicks++; alive=false;}};
const w = {role:()=>live('AXWindow'), uiElements:()=>live(Array(BUTTONS).fill(button)),
  name:()=>live('Set up Amplifier'), position:()=>live([10,10]), size:()=>live([500,360])};
const p = new Proxy({unixId:()=>live(42), windows:()=>live([w]), frontmost:()=>live(focused)},
  {set:(target,key,value)=>{if(key==='frontmost'){focused=value;return true;}return false;}});
global.Application = () => ({applicationProcesses:{whose:()=>()=>Array(PROCESSES).fill(p)}});
'''.replace('ENABLED', json.dumps(enabled)).replace('BUTTONS', str(buttons)).replace('PROCESSES', str(processes))
        tail = "try { console.log(JSON.stringify({value:JSON.parse(run(" + json.dumps(
            [fixture.BUNDLE, 'click', 'Open Amplifier', expected_pid]) + ")) , clicks})); } "
        tail += "catch(error) { console.log(JSON.stringify({error:error.message,clicks})); }"
        result = subprocess.run(['node', '-'], input=harness + fixture.JXA + tail,
                                text=True, capture_output=True, check=True)
        return json.loads(result.stdout)

    def test_terminal_click_returns_cached_evidence_after_window_disappears(self):
        result = self.exercise()
        self.assertEqual(result['clicks'], 1)
        self.assertTrue(result['value']['clicked'])
        self.assertTrue(result['value']['frontmost'])

    def test_ambiguous_or_changed_target_never_receives_input(self):
        for kwargs in [{'processes': 2}, {'expected_pid': '43'}, {'buttons': 2}, {'enabled': False}]:
            with self.subTest(kwargs=kwargs):
                result = self.exercise(**kwargs)
                self.assertIn('error', result)
                self.assertEqual(result['clicks'], 0)


if __name__ == '__main__':
    unittest.main()
