import copy
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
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

    def test_corrected_gui_driver_reuses_the_original_signed_setup(self):
        with patch.dict(os.environ, {'GITHUB_SHA': 'b' * 40}):
            metadata, _ = self.check()
        self.assertEqual(metadata['native']['source'], self.run['head_sha'])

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


class PrivateOutputTests(unittest.TestCase):
    def setUp(self):
        from types import SimpleNamespace
        previous = os.umask(0); self.addCleanup(os.umask, previous)
        self.temp = tempfile.TemporaryDirectory(); self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.journey = fixture.Journey.__new__(fixture.Journey)
        self.journey.private = self.root
        self.journey.sequence = 0
        self.journey.phase = 'admission'
        self.journey.report = {}
        self.journey.redactions = ['private-test-key']
        self.journey.setup_started = False
        self.journey.connection = self.root / 'connection.json'
        self.journey.args = SimpleNamespace(qualification_source='a' * 40, legacy_source='b' * 40,
                                           legacy_version='1.2.3', state_owner=self.root, run=42)

    def test_real_subprocess_output_is_exclusive_and_owner_only(self):
        result = self.journey.run([sys.executable, '-c',
            'import sys; print(sys.stdin.read()); print("owned stderr", file=sys.stderr)'], input='owned stdout')
        self.assertEqual(result.returncode, 0)
        for suffix, expected in [('stdout', 'owned stdout\n'), ('stderr', 'owned stderr\n')]:
            path = self.root / ('001.' + suffix)
            self.assertEqual(path.read_text(), expected)
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)

    def test_existing_operation_output_is_never_replaced(self):
        path = self.root / '001.stdout'; path.write_text('keep original')
        with self.assertRaises(FileExistsError):
            self.journey.run([sys.executable, '-c', 'print("replacement")'])
        self.assertEqual(path.read_text(), 'keep original')
        self.assertFalse((self.root / '001.stderr').exists())

    def execute_until_connection(self):
        environment = {'CONSUMER_QUALIFICATION_OPENAI_API_KEY': 'private-test-key',
                       'QUALIFICATION_MODEL': 'gpt-6.2-sol',
                       'QUALIFICATION_ENDPOINT': 'https://api.openai.com/v1'}
        with patch.dict(os.environ, environment), patch.object(fixture, 'preflight_state_owner'), \
             patch.object(self.journey, 'run', side_effect=RuntimeError('After connection write')):
            self.journey.execute()

    def test_connection_is_created_privately_before_candidate_access(self):
        with self.assertRaisesRegex(RuntimeError, 'After connection write'):
            self.execute_until_connection()
        self.assertEqual(json.loads(self.journey.connection.read_text()), {
            'apiKey': 'private-test-key', 'model': 'gpt-6.2-sol', 'baseUrl': 'https://api.openai.com/v1'})
        self.assertEqual(self.journey.connection.stat().st_mode & 0o777, 0o600)

    def test_existing_connection_is_never_replaced(self):
        self.journey.connection.write_text('keep original')
        with self.assertRaises(FileExistsError):
            self.execute_until_connection()
        self.assertEqual(self.journey.connection.read_text(), 'keep original')

    def test_failed_public_installer_retains_exit_and_redacts_private_stderr(self):
        script = self.root / 'install.sh'
        script.write_text('echo "uv failed while preparing runtime"\necho "private-test-key"\n'
                          'echo "Session token: session-opaque"\necho "Install failed: private-test-key" >&2\n'
                          'echo "https://user:password@example.test/private?token=secret" >&2\nexit 7\n')
        self.journey.phase = 'legacy-script-install'
        with self.assertRaises(ValueError):
            self.journey.run(['/bin/bash', script, '--version', '1.2.3', '--no-open', '--anonymous', '--verbose'])
        failure = self.journey.report['failedOperation']
        self.assertEqual((failure['role'], failure['exitCode'], failure['operation']),
                         ('public-script-installer', 7, 1))
        self.assertIn('Install failed: [redacted]', failure['stderr'])
        self.assertIn('https://example.test', failure['stderr'])
        self.assertNotIn('private-test-key', json.dumps(failure))
        self.assertNotIn('password', json.dumps(failure))
        self.assertNotIn('session-opaque', json.dumps(failure))
        self.assertIn('uv failed while preparing runtime', failure['stdout'])

    def test_only_exact_jxa_or_public_installer_can_export_diagnostics(self):
        command = ['/usr/bin/osascript', '-l', 'JavaScript', '-', fixture.BUNDLE, 'inspect', '', '']
        for args, source, role in [
            (command, fixture.JXA, 'setup-accessibility'),
            (command, 'different script', 'private-operation'),
            ([sys.executable, 'consumer_macos_ui_state.py'], '{"apiKey":"private-test-key"}', 'private-operation'),
            (['/bin/bash', str(self.root / 'install.sh'), '--version', '1.2.3'], None, 'private-operation'),
        ]:
            self.journey.report = {}
            result = subprocess.CompletedProcess(args, 1, 'private provider stdout',
                'System Events got an error: Cannot get window (-1728). private-test-key')
            with self.subTest(role=role, source=source == fixture.JXA), \
                 patch.object(fixture.subprocess, 'run', return_value=result), self.assertRaises(ValueError):
                self.journey.run(args, input=source)
            failure = self.journey.report['failedOperation']
            self.assertEqual(failure['role'], role)
            self.assertNotIn('private-test-key', json.dumps(failure))
            self.assertNotIn('private provider stdout', json.dumps(failure))
            self.assertNotIn('stdout', failure)
            if role == 'private-operation':
                self.assertNotIn('stderr', failure)
            else:
                self.assertIn('(-1728)', failure['stderr'])

    def test_timeout_and_later_snapshot_failure_preserve_the_original_operation(self):
        command = ['/usr/bin/osascript', '-l', 'JavaScript', '-', fixture.BUNDLE, 'inspect', '', '']
        with patch.object(fixture.subprocess, 'run', side_effect=subprocess.TimeoutExpired(command, 20)), \
             self.assertRaises(subprocess.TimeoutExpired):
            self.journey.run(command, input=fixture.JXA)
        original = copy.deepcopy(self.journey.report['failedOperation'])
        self.journey.setup_started = True
        with patch.object(self.journey, 'window', side_effect=ValueError('private diagnostic')):
            self.journey.failure_snapshot()
        self.assertEqual(self.journey.report['failedOperation'], original)
        self.assertTrue(original['timedOut'])
        self.assertIsNone(original['exitCode'])
        self.assertFalse(self.journey.report['failureSnapshot']['available'])
        self.assertNotIn('private diagnostic', json.dumps(self.journey.report))

    def test_public_diagnostic_is_bounded_and_drops_sensitive_lines_and_paths(self):
        text = '\n'.join(['old line'] * 20 + ['x' * 500, 'Authorization: bearer-private',
            'cookie=secret', 'API_KEY=unknown', 'Server key: opaque-control', 'Secret: opaque-value',
            'Pairing code: opaque-code', 'Token: opaque-token', str(self.root / 'private-file'),
            'https://[malformed', 'https://name:secret@example.test/token-path?q=key'])
        value = fixture.public_diagnostic(text, private=self.root)
        self.assertLessEqual(len(value.splitlines()), 12)
        self.assertLessEqual(max(map(len, value.splitlines())), 240)
        for sensitive in ('bearer-private', 'cookie=secret', 'unknown', str(self.root), 'token-path', 'q=key',
                          'opaque-control', 'opaque-value', 'opaque-code', 'opaque-token'):
            self.assertNotIn(sensitive, value)
        self.assertIn('[redacted URL]', value)

    def test_fixture_validation_reason_is_visible_but_arbitrary_errors_are_private(self):
        self.journey.record_error(fixture.QualificationFailure('The visible Setup window belongs to a different executable'))
        self.assertIn('different executable', self.journey.report['error']['message'])
        self.journey.record_error(ValueError('provider response with private-test-key'))
        self.assertNotIn('provider response', json.dumps(self.journey.report))
        self.assertNotIn('private-test-key', json.dumps(self.journey.report))


class EvidenceTests(unittest.TestCase):
    def baseline(self, *, http=False):
        return {'dataIdentity': 'owned-identity', 'tlsFingerprint': None if http else 'a' * 64,
                'tlsFiles': {'exists': False, 'files': {}} if http else
                    {'exists': True, 'files': {'ca.crt': 'a' * 64, 'leaf.crt': 'b' * 64}},
                'serverSettingsSha256': 'c' * 64, 'chatIds': ['chat'], 'inputIds': ['held-input'],
                'modelSelections': {'chat': {'instance': 'owned-provider', 'model': 'gpt-6.2-sol'}},
                'stopStates': {'chat': 2}, 'historyDigest': 'd' * 64}

    def test_empty_or_changed_legacy_state_is_not_continuity(self):
        baseline = self.baseline()
        fixture.check_continuity(baseline, copy.deepcopy(baseline))
        for key in fixture.CONTINUITY:
            changed = copy.deepcopy(baseline); changed[key] = 'different'
            with self.subTest(key=key), self.assertRaises(ValueError):
                fixture.check_continuity(baseline, changed)
        with self.assertRaises(ValueError):
            fixture.check_continuity({}, {})

    def test_default_http_preserves_explicit_tls_absence_and_all_saved_state(self):
        baseline = self.baseline(http=True)
        fixture.check_continuity(baseline, copy.deepcopy(baseline), mode='retained-loopback-http')
        for key in fixture.CONTINUITY:
            changed = copy.deepcopy(baseline); changed[key] = 'different'
            with self.subTest(key=key), self.assertRaises(ValueError):
                fixture.check_continuity(baseline, changed, mode='retained-loopback-http')

    def test_unknown_tls_or_connection_mode_never_counts_as_default_http(self):
        baseline = self.baseline(http=True)
        for mode in ('https', 'unknown'):
            with self.subTest(mode=mode), self.assertRaises(ValueError):
                fixture.check_continuity(baseline, copy.deepcopy(baseline), mode=mode)
        for change in [{'tlsFingerprint': ''}, {'tlsFingerprint': 'a' * 64},
                       {'tlsFiles': {'exists': True, 'files': {}}}, {'tlsFiles': None}]:
            altered = dict(baseline, **change)
            with self.subTest(change=change), self.assertRaises(ValueError):
                fixture.check_continuity(altered, copy.deepcopy(altered), mode='retained-loopback-http')

    def test_tls_appearance_disappearance_and_server_changes_are_rejected(self):
        for http in (False, True):
            baseline = self.baseline(http=http)
            for key, value in [('tlsFiles', self.baseline(http=not http)['tlsFiles']),
                               ('tlsFingerprint', self.baseline(http=not http)['tlsFingerprint']),
                               ('serverSettingsSha256', 'e' * 64)]:
                after = dict(baseline, **{key: value})
                with self.subTest(http=http, key=key), self.assertRaises(ValueError):
                    fixture.check_continuity(baseline, after,
                        mode='retained-loopback-http' if http else 'https')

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

    def baseline_journey(self, *, status=None, failure=False):
        from types import SimpleNamespace
        journey = fixture.Journey.__new__(fixture.Journey)
        calls = []
        def run(command, **options):
            self.assertEqual(command[:7], [self.python, '-B', '-I', '-m', 'amplifier_web',
                                           '--data-dir', self.app_home])
            action = command[7:]
            calls.append(action)
            self.assertEqual(action, ['service', 'status', '--json'])
            self.assertFalse(options['check'])
            if failure:
                raise ValueError('The original observation did not complete')
            code, body = status or (0, {'ok': True, 'service': 'running', 'url': 'http://127.0.0.1:8941'})
            return SimpleNamespace(returncode=code, stdout=json.dumps(body))
        journey.run = run
        return journey, calls

    def test_legacy_baseline_observes_untouched_default_http_without_setup_or_restart(self):
        for origin in ('http://127.0.0.1:8941', 'http://localhost:8941', 'http://[::1]:8941'):
            journey, calls = self.baseline_journey(status=(0, {'ok': True, 'service': 'running', 'url': origin}))
            registration = self.registration.read_bytes()
            with self.subTest(origin=origin), patch.object(Path, 'home', return_value=self.home):
                result = journey.observe_legacy_baseline()
            self.assertEqual(calls, [['service', 'status', '--json']])
            self.assertTrue(result['ordinaryHTTPRunningConfirmed'] and result['migrationStartsWithRunningHost'])
            self.assertEqual(result['origin'], origin)
            self.assertFalse(result['configurationChanged'] or result['nativeTrustImported'])
            self.assertFalse(self.ownership.exists(), 'The observer must not prepare missing installation folders')
            self.assertEqual(self.registration.read_bytes(), registration)
            self.assertEqual(list(self.app_home.iterdir()), [], 'The observer must not create TLS or configuration')

    def test_baseline_refuses_failed_nonlocal_or_tls_state_without_repair_or_retry(self):
        responses = [(1, {'ok': False, 'service': 'stopped'}),
                     (0, {'ok': True, 'service': 'starting', 'url': 'http://127.0.0.1:8941'}),
                     (1, {'ok': True, 'service': 'running', 'url': 'http://127.0.0.1:8941'})]
        responses += [(0, {'ok': True, 'service': 'running', 'url': origin}) for origin in
                      ('', 'https://localhost:8941', 'http://host.example:8941', 'http://0.0.0.0:8941')]
        for response in responses:
            journey, calls = self.baseline_journey(status=response)
            with self.subTest(response=response), patch.object(Path, 'home', return_value=self.home), self.assertRaises(ValueError):
                journey.observe_legacy_baseline()
            self.assertEqual(calls, [['service', 'status', '--json']])
            self.assertFalse(self.ownership.exists())
        journey, calls = self.baseline_journey(failure=True)
        with patch.object(Path, 'home', return_value=self.home), self.assertRaises(ValueError):
            journey.observe_legacy_baseline()
        self.assertEqual(calls, [['service', 'status', '--json']])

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
