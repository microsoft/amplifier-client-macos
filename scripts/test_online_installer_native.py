import copy
import base64
from contextlib import ExitStack
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import time
from types import SimpleNamespace
import unittest
from unittest.mock import patch
import zipfile

import qualify_online_installer as fixture


class NativeWindowTests(unittest.TestCase):
    """Execute the same bounded JXA selector with finite accessibility objects."""
    def select(self, windows, *, action='inspect', title='Set up Amplifier for runner',
               button='Continue', pid='123'):
        script = r'''
const input = JSON.parse(process.argv[1]);
const clicks = [];
function element(value) {
  return {role:()=>value.role, name:()=>value.name, value:()=>value.text,
    enabled:()=>value.enabled !== false, uiElements:()=>(value.children || []).map(element),
    click:()=>clicks.push(value.name), position:()=>[0,0], size:()=>[400,300]};
}
let active = false;
const app = {unixId:()=>123, windows:()=>input.windows.map(element)};
Object.defineProperty(app, 'frontmost', {get:()=>()=>active, set:value=>{active=value;}});
function Application() {return {applicationProcesses:{whose:()=>()=>[app]}};}
''' + fixture.common.JXA + r'''
try { console.log(JSON.stringify({value:JSON.parse(run(input.args)),clicks:clicks})); }
catch (error) { console.log(JSON.stringify({error:error.message,clicks:clicks})); }
'''
        node = shutil.which('node')
        self.assertIsNotNone(node, 'The native tooling checks require their existing Node runtime')
        result = subprocess.run([node, '-e', script, json.dumps({'windows': windows,
            'args': [fixture.BUNDLE, action, button, pid, title]})],
            capture_output=True, text=True, check=True, timeout=10)
        return json.loads(result.stdout)

    def prompt(self, title='Set up Amplifier for runner', *, enabled=True):
        return {'role': 'AXWindow', 'name': 'Amplifier Installer', 'children': [
            {'role': 'AXStaticText', 'text': title},
            {'role': 'AXButton', 'name': 'Continue', 'enabled': enabled}]}

    def test_missing_window_preserves_count_without_claiming_confirmation(self):
        result = self.select([])
        self.assertEqual(result['value']['windowCount'], 0)
        self.assertFalse(result['value']['present'])
        self.assertEqual(result['clicks'], [])

    def test_exact_confirmation_selected_beside_auxiliary_window(self):
        windows = [self.prompt('Another public native window'), self.prompt()]
        observed = self.select(windows)
        self.assertTrue(observed['value']['present'])
        self.assertEqual(observed['value']['windowCount'], 2)
        self.assertEqual(len(observed['value']['windowSummaries']), 2)
        self.assertEqual(observed['clicks'], [])
        clicked = self.select(windows, action='click')
        self.assertEqual(clicked['clicks'], ['Continue'])
        self.assertTrue(clicked['value']['frontmost'])

    def test_ambiguous_windows_or_buttons_never_clicked(self):
        repeated = self.prompt(); repeated['children'].append({'role': 'AXButton', 'name': 'Continue'})
        for windows in [[self.prompt(), self.prompt()], [repeated]]:
            with self.subTest(windows=windows):
                result = self.select(windows, action='click')
                self.assertIn('ambiguous', result['error'])
                self.assertEqual(result['clicks'], [])

    def test_changed_process_disabled_button_and_wrong_title_never_clicked(self):
        changed = self.select([self.prompt()], action='click', pid='999')
        self.assertIn('process changed', changed['error'])
        disabled = self.select([self.prompt(enabled=False)], action='click')
        self.assertIn('enabled', disabled['error'])
        wrong = self.select([self.prompt('Another operation')], action='click')
        self.assertFalse(wrong['value']['present'])
        for result in [changed, disabled, wrong]:
            self.assertEqual(result['clicks'], [])

    def test_legacy_driver_keeps_single_window_rule(self):
        result = self.select([self.prompt(), self.prompt('Auxiliary')], title='')
        self.assertFalse(result['value']['present'])
        self.assertEqual(result['clicks'], [])


class OriginalPackageTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(); self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        folder = self.root / 'online-installer'; folder.mkdir()
        evidence = self.root / 'online-installer-evidence'; evidence.mkdir()
        self.package = folder / 'Amplifier-Installer.pkg'; self.package.write_bytes(b'original signed fixture')
        self.args = SimpleNamespace(artifact=42, native_source='a' * 40,
            bootstrap_source='b' * 40, bootstrap_sha256='c' * 64)
        self.original = {'source': self.args.bootstrap_source, 'bootstrapSHA256': self.args.bootstrap_sha256}
        selected = evidence / 'selected-original.json'; selected.write_text(json.dumps(self.original))
        self.receipt = {'schemaVersion': 1, 'kind': 'amplifier-online-installer-macos',
            'nativeSource': self.args.native_source, 'bootstrapSource': self.args.bootstrap_source,
            'bootstrapSHA256': self.args.bootstrap_sha256, 'architectures': ['arm64', 'x86_64'],
            'signed': True, 'notarized': True, 'notaryRequest': 'original-notary',
            'bootstrapOriginal': self.original, 'bootstrapOriginalSHA256': fixture.common.sha(selected),
            'asset': {'name': self.package.name, 'size': self.package.stat().st_size,
                      'sha256': fixture.common.sha(self.package)}}
        (folder / 'NOTARY.json').write_text(json.dumps({'status': 'Accepted', 'id': 'original-notary'}))
        self.proof = {'artifactId': 42, 'source': self.args.native_source}
        self.write()

    def write(self):
        (self.root / 'online-installer/ONLINE-INSTALLER.json').write_text(json.dumps(self.receipt))

    def test_accepts_original_universal_package_and_bootstrap_binding(self):
        self.assertEqual(fixture.check_candidate(self.root, self.proof, self.args)[1], self.package)

    def test_refuses_source_notary_architecture_and_original_substitution(self):
        for field, changed in [('nativeSource', 'd' * 40), ('bootstrapSource', 'd' * 40),
            ('bootstrapSHA256', 'd' * 64), ('signed', False), ('notarized', False),
            ('notaryRequest', 'another'), ('architectures', ['arm64']),
            ('bootstrapOriginalSHA256', 'd' * 64)]:
            with self.subTest(field=field):
                old = copy.deepcopy(self.receipt)
                self.receipt[field] = changed; self.write()
                with self.assertRaises(ValueError):
                    fixture.check_candidate(self.root, self.proof, self.args)
                self.receipt = old
        self.write()
        with self.assertRaises(ValueError):
            fixture.check_candidate(self.root, dict(self.proof, artifactId=43), self.args)

    def test_refuses_changed_signed_bytes(self):
        self.package.write_bytes(b'other signed candidate')
        with self.assertRaises(ValueError):
            fixture.check_candidate(self.root, self.proof, self.args)


class RetainedDesktopTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(); self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.selection = {'runId': 123, 'attempt': 1, 'artifactId': 456,
            'source': 'a' * 40, 'version': '0.1.17', 'build': 18, 'sha256': 'b' * 64}
        self.proof = {'artifactId': 456, 'source': 'a' * 40}
        self.metadata = {'product': 'Amplifier for Mac', 'bundleIdentifier': fixture.DESKTOP_BUNDLE,
            'version': '0.1.17', 'build': '18', 'sourceRevision': 'a' * 40,
            'architectures': ['arm64', 'x86_64'], 'notarizationRequired': True,
            'diskImageNotarizationRequired': True,
            'updateFeed': 'https://github.com/microsoft/amplifier-client-macos/releases/latest/download/appcast.xml'}
        self.plist = {'CFBundleIdentifier': fixture.DESKTOP_BUNDLE, 'CFBundleExecutable': 'Amplifier',
            'CFBundleShortVersionString': '0.1.17', 'CFBundleVersion': '18', 'LSMinimumSystemVersion': '26.0'}
        self.write_original()

    def write_original(self, *, inner=None):
        (self.root / 'BUILD-INFO.json').write_text(json.dumps(self.metadata))
        archive = self.root / 'Amplifier-macOS.zip'
        with zipfile.ZipFile(archive, 'w') as output:
            output.writestr('Amplifier.app/Contents/Info.plist', plistlib.dumps(self.plist))
            output.writestr('Amplifier.app/Contents/Resources/BUILD-INFO.json',
                            json.dumps(self.metadata if inner is None else inner))
        (self.root / 'Amplifier-macOS.dmg').write_bytes(b'synthetic signed original disk image')
        self.selection['sha256'] = fixture.common.sha(archive)
        (self.root / 'SHA256SUMS').write_text(''.join(
            fixture.common.sha(self.root / name) + '  ' + name + '\n'
            for name in ('Amplifier-macOS.zip', 'Amplifier-macOS.dmg')))
        signature = base64.b64encode(b'x' * 64).decode()
        (self.root / 'appcast.xml').write_text(f'''<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><item>
<sparkle:version>18</sparkle:version><enclosure url="https://github.com/microsoft/amplifier-client-macos/releases/download/v0.1.17/Amplifier-macOS.zip"
length="{archive.stat().st_size}" sparkle:edSignature="{signature}"/></item></channel></rss>''')

    def test_reuses_real_release_validator_and_binds_archived_app(self):
        self.assertEqual(fixture.check_desktop(self.root, self.proof, self.selection, '26.2'),
                         self.root / 'Amplifier-macOS.zip')
        # A sidecar passed to the fixture must still pass the canonical publisher.
        (self.root / 'Amplifier-macOS.dmg').write_bytes(b'changed')
        with self.assertRaisesRegex(ValueError, 'checksum'):
            fixture.check_desktop(self.root, self.proof, self.selection, '26.2')

    def test_refuses_original_source_artifact_build_and_archive_substitution(self):
        for changed in [dict(self.proof, artifactId=457), dict(self.proof, source='c' * 40)]:
            with self.subTest(proof=changed), self.assertRaises(ValueError):
                fixture.check_desktop(self.root, changed, self.selection, '26.0')
        for key, value in [('build', 19), ('sha256', 'c' * 64), ('source', 'c' * 40), ('version', '0.1.18')]:
            with self.subTest(field=key), self.assertRaises(ValueError):
                fixture.check_desktop(self.root, self.proof, dict(self.selection, **{key: value}), '26.0')

    def test_refuses_missing_slice_inner_identity_and_unsupported_os(self):
        for key, value in [('CFBundleIdentifier', 'example.other'), ('CFBundleExecutable', 'Other'),
                           ('CFBundleVersion', '19'), ('CFBundleShortVersionString', '0.1.18'),
                           ('LSMinimumSystemVersion', '27.0')]:
            original = dict(self.plist)
            with self.subTest(field=key):
                self.plist[key] = value; self.write_original()
                with self.assertRaises(ValueError):
                    fixture.check_desktop(self.root, self.proof, self.selection, '26.2')
            self.plist = original
        self.write_original(inner=dict(self.metadata, sourceRevision='d' * 40))
        with self.assertRaises(ValueError):
            fixture.check_desktop(self.root, self.proof, self.selection, '26.2')
        self.metadata['architectures'] = ['arm64']; self.write_original()
        with self.assertRaises(ValueError):
            fixture.check_desktop(self.root, self.proof, self.selection, '26.2')

    def test_closed_original_selection_and_intel_system_gate(self):
        self.assertEqual(fixture.desktop_selection(json.dumps(self.selection)), self.selection)
        cases = [[], {}, dict(self.selection, extra='ignored'), dict(self.selection, attempt=True),
                 dict(self.selection, artifactId=0), dict(self.selection, source='main'),
                 dict(self.selection, sha256='unbound')]
        for value in cases:
            with self.subTest(value=value), self.assertRaises(ValueError):
                fixture.desktop_selection(json.dumps(value))
        fixture.intel_host('darwin', 'x86_64', '26.2')
        for args in [('darwin', 'arm64', '26.2'), ('linux', 'x86_64', '26.2'),
                     ('darwin', 'x86_64', '15.7'), ('darwin', 'x86_64', '')]:
            with self.subTest(args=args), self.assertRaises(ValueError): fixture.intel_host(*args)

    def test_old_intel_system_refused_before_fixture_files(self):
        with (patch.object(fixture.common, 'hosted_guard'), patch.object(fixture.sys, 'platform', 'darwin'),
              patch.object(fixture.platform, 'machine', return_value='x86_64'),
              patch.object(fixture.platform, 'mac_ver', return_value=('15.7', (), '')),
              patch.object(Path, 'stat', return_value=SimpleNamespace(st_uid=os.getuid())),
              patch.object(Path, 'mkdir') as mkdir):
            with self.assertRaisesRegex(ValueError, 'macOS 26 Intel'): fixture.Journey(SimpleNamespace())
            mkdir.assert_not_called()

    def test_preparation_uses_original_reader_and_checks_signature_before_launch(self):
        journey = fixture.Journey.__new__(fixture.Journey)
        journey.args = SimpleNamespace(desktop_original=json.dumps(self.selection))
        journey.output = self.root / 'output'; journey.output.mkdir()
        journey.private = self.root / 'private'; journey.private.mkdir()
        journey.report = {}; commands = []
        acquire = unittest.mock.Mock(return_value=self.proof)
        owner = SimpleNamespace(Github=lambda: SimpleNamespace(artifact=acquire))
        def run(command, **kwargs):
            commands.append(command)
            if command[0] == '/usr/bin/ditto':
                binary = Path(command[-1]) / 'Amplifier.app/Contents/MacOS/Amplifier'
                binary.parent.mkdir(parents=True); binary.write_bytes(b'synthetic executable')
            return SimpleNamespace(stdout='x86_64 arm64' if command[0] == 'lipo' else '', returncode=0)
        with (patch.object(fixture, 'check_desktop', return_value=self.root / 'Amplifier-macOS.zip') as validate,
              patch.object(fixture.platform, 'machine', return_value='x86_64'),
              patch.object(fixture.platform, 'mac_ver', return_value=('26.2', (), '')),
              patch.object(journey, 'run', side_effect=run), patch.object(fixture.subprocess, 'Popen') as launch):
            journey.prepare_desktop(owner)
        acquire.assert_called_once_with(fixture.REPOSITORY,
            {'runId': '123', 'attempt': 1, 'source': 'a' * 40}, workflows=['release.yml'],
            name='Amplifier-macOS-signed', destination=journey.output / 'desktop-original')
        validate.assert_called_once()
        self.assertEqual([command[0] for command in commands], ['/usr/bin/ditto', 'codesign', 'xcrun', 'spctl', 'lipo'])
        self.assertTrue(journey.report['desktopOriginal']['signatureStapleGatekeeper'])
        launch.assert_not_called()

    def test_exact_desktop_process_runs_without_key_and_only_finite_observation_survives(self):
        journey = fixture.Journey.__new__(fixture.Journey)
        journey.desktop_app = self.root / 'Amplifier.app'; journey.report = {}
        process = unittest.mock.Mock(pid=543, poll=lambda: None)
        executable = journey.desktop_app / 'Contents/MacOS/Amplifier'
        commands = []
        def run(command, **kwargs):
            commands.append(command)
            if command[0] == '/bin/ps': return SimpleNamespace(stdout=str(executable) + '\n')
            self.assertEqual(kwargs['input'], fixture.DESKTOP_JXA)
            self.assertEqual(command[-2:], [fixture.DESKTOP_BUNDLE, '543'])
            return SimpleNamespace(stdout='{"present":true,"windowCount":1}')
        with (patch.object(fixture.subprocess, 'Popen', return_value=process) as launch,
              patch.object(journey, 'run', side_effect=run),
              patch.dict(os.environ, {'GH_TOKEN': 'private-gh', 'GITHUB_TOKEN': 'private-token',
                                     'CONSUMER_QUALIFICATION_OPENAI_API_KEY': 'private-key'})):
            journey.desktop_execution()
        args, kwargs = launch.call_args
        self.assertEqual(args, ([str(executable)],))
        self.assertEqual(kwargs['stdout'], subprocess.DEVNULL)
        self.assertEqual(kwargs['stderr'], subprocess.DEVNULL)
        for name in ('GH_TOKEN', 'GITHUB_TOKEN', 'CONSUMER_QUALIFICATION_OPENAI_API_KEY'):
            self.assertNotIn(name, kwargs['env'])
        self.assertEqual(journey.report['desktopExecution']['windowCount'], 1)
        self.assertNotIn('543', json.dumps(journey.report))
        self.assertFalse(journey.report['desktopExecution']['inAppUpdateTested'])
        self.assertFalse(journey.report['desktopExecution']['savePanelTested'])

    def test_actual_desktop_selector_ignores_other_process_and_never_reads_window_contents(self):
        node = shutil.which('node'); self.assertIsNotNone(node)
        script = r'''
const chosen = process.argv[1];
function Application() {return {applicationProcesses:{whose:match=>{
  if (match.bundleIdentifier !== 'com.microsoft.amplifier.macos') throw Error('wrong bundle');
  return ()=>[{unixId:()=>111,windows:()=>Array(7)}, {unixId:()=>222,windows:()=>Array(1)}];
}}};}
''' + fixture.DESKTOP_JXA + r'''
console.log(run(['com.microsoft.amplifier.macos', chosen]));
'''
        for pid, expected in [('222', {'present': True, 'windowCount': 1}),
                              ('333', {'present': False, 'windowCount': 0})]:
            with self.subTest(pid=pid):
                result = subprocess.run([node, '-e', script, pid],
                    capture_output=True, text=True, check=True, timeout=10)
                self.assertEqual(json.loads(result.stdout), expected)

    def test_changed_process_cannot_receive_desktop_observation(self):
        journey = fixture.Journey.__new__(fixture.Journey)
        journey.desktop_app = self.root / 'Amplifier.app'; journey.report = {}
        process = unittest.mock.Mock(pid=543, poll=lambda: None)
        with (patch.object(fixture.subprocess, 'Popen', return_value=process),
              patch.object(journey, 'run', return_value=SimpleNamespace(stdout='/another/app')) as run):
            with self.assertRaisesRegex(ValueError, 'identity changed'): journey.desktop_execution()
        run.assert_called_once(); self.assertEqual(journey.report, {})

    def test_execution_timeout_retains_no_success_and_cleanup_never_relaunches(self):
        journey = fixture.Journey.__new__(fixture.Journey)
        journey.desktop_app = self.root / 'Amplifier.app'; journey.report = {}
        process = unittest.mock.Mock(pid=543, poll=lambda: None)
        with (patch.object(fixture.subprocess, 'Popen', return_value=process) as launch,
              patch.object(fixture.time, 'monotonic', side_effect=[1, 32]),
              patch.object(journey, 'run') as run):
            with self.assertRaises(TimeoutError): journey.desktop_execution()
            journey.stop_desktop()
        launch.assert_called_once(); run.assert_not_called()
        process.terminate.assert_called_once(); process.wait.assert_called_once_with(timeout=15)
        self.assertEqual(journey.report, {})

    def test_uncertain_desktop_exit_keeps_cleanup_failed_and_model_evidence(self):
        journey = fixture.Journey.__new__(fixture.Journey)
        journey.output = self.root / 'result'; journey.output.mkdir()
        journey.connection = self.root / 'absent-connection.json'
        journey.installer = SimpleNamespace(poll=lambda: 0)
        journey.desktop = unittest.mock.Mock(poll=lambda: None)
        journey.desktop.wait.side_effect = subprocess.TimeoutExpired('owned-app', 15)
        journey.initialized = True; journey.installation_started = True
        journey.report = {'ok': True, 'model': {'terminal': 'completed'}}
        with (patch.dict(os.environ, {'RUNNER_TEMP': str(self.root)}),
              patch.object(journey, 'state') as state, patch.object(journey, 'run') as run):
            journey.finish()
        self.assertFalse(journey.report['ok'])
        self.assertEqual(journey.report['model'], {'terminal': 'completed'})
        self.assertEqual(journey.report['cleanup']['errorType'], 'TimeoutExpired')
        self.assertFalse(journey.report['cleanup']['desktopMainProcessExited'])
        self.assertIsNone(journey.report['cleanup']['desktopMainProcessExitCode'])
        self.assertFalse(journey.report['cleanup']['serviceRemoved'])
        self.assertTrue(journey.report['cleanup']['privateConnectionRemoved'])
        state.assert_not_called(); run.assert_not_called()
        journey.desktop.terminate.assert_called_once()


class JourneyBoundaryTests(unittest.TestCase):
    def test_model_proof_precedes_browser_and_cleanup_survives_either_failure(self):
        for outcome in ('success', 'browser-timeout', 'model-error'):
            with self.subTest(outcome=outcome), tempfile.TemporaryDirectory() as temporary:
                base = Path(temporary).resolve(); home = base / 'home'; home.mkdir()
                output = base / 'result'; output.mkdir()
                private = home / 'Library/Caches/AmplifierOnlineQualification' / ('a' * 32)
                private.mkdir(mode=0o700, parents=True)
                root = home / 'Library/Application Support/Amplifier'
                registration = home / 'Library/LaunchAgents/com.microsoft.amplifier-unified.plist'
                chrome = base / 'chrome'; chrome.touch()
                args = SimpleNamespace(target='darwin-x86_64', expected_version='1.2.3',
                    expected_source='a' * 40, qualification_source='b' * 40, state_owner=base,
                    native_source='c' * 40, candidate_run=42, candidate_attempt=1)
                record = {'phase': 'complete', 'root': str(root), 'home': str(root / 'app'),
                    'launcher': str(root / 'bin/amplifier-unified'), 'bootstrap': str(root / 'bootstrap/python'),
                    'target': args.target, 'version': args.expected_version, 'revision': args.expected_source}
                journey = fixture.Journey.__new__(fixture.Journey)
                journey.args = args; journey.root = root; journey.private = private; journey.output = output
                journey.connection = private / 'connection.json'; journey.report = {'ok': False}
                journey.installer = None; journey.initialized = False; journey.installation_started = False
                journey.desktop = None
                journey.registration_sha256 = None; journey.phase = 'preflight'
                events = []
                def write(path, value):
                    path.parent.mkdir(parents=True, exist_ok=True)
                    path.write_text(value); path.chmod(0o600)
                def install(*args, **kwargs):
                    write(root / 'consumer-installation.json', json.dumps(record))
                    write(root / 'app/config/consumer-network.json', json.dumps({'port': 8765}))
                    write(registration, 'owned registration')
                    return SimpleNamespace(wait=lambda timeout: 0, poll=lambda: 0)
                def state(operation, **extra):
                    events.append(operation)
                    if operation == 'observe':
                        return {'authenticated': True, 'consumer': True, 'serviceReady': True,
                                'version': args.expected_version, 'revision': args.expected_source}
                    if operation == 'initialize':
                        self.assertEqual(events, ['observe', 'trust', 'initialize'])
                        self.assertEqual(journey.connection.stat().st_mode & 0o777, 0o600)
                        if outcome == 'model-error':
                            raise fixture.Refusal('The synthetic model operation failed')
                        return {'ok': True, 'chat': {'inference': 'live OpenAI API',
                            'endpoint': 'https://api.openai.com/v1', 'model': 'gpt-6.2-sol',
                            'provider': 'synthetic-provider', 'terminal': 'completed', 'providerRequestCount': 1,
                            'completedGenerations': 1, 'sessionId': 'synthetic-session', 'inputId': 'synthetic-input',
                            'generationId': 'synthetic-generation', 'nonce': extra['nonce'],
                            'assistantText': extra['nonce']}}
                    self.assertEqual(operation, 'cleanup')
                    return {'ok': True, 'providerRemoved': True, 'chatArchived': True}
                def trust():
                    events.append('trust')
                    return 'a' * 32, {'phase': 'installed', 'owned': True}
                def browser(origin):
                    events.append('browser')
                    self.assertEqual(journey.report['model']['terminal'], 'completed')
                    self.assertFalse(journey.report['ok'])
                    self.assertFalse(journey.connection.exists())
                    self.assertTrue(json.loads((output / 'private-cleanup-result.json').read_text())['connectionFileAbsent'])
                    if outcome == 'browser-timeout':
                        raise subprocess.TimeoutExpired('synthetic-browser', 60)
                    return '<form action="/login"><input name="username"><input name="password"></form>'
                def desktop():
                    events.append('desktop')
                    self.assertEqual(journey.report['model']['terminal'], 'completed')
                    self.assertFalse(journey.connection.exists())
                def run(command, **kwargs):
                    if command == [root / 'bin/amplifier-unified', 'service', 'uninstall']:
                        events.append('uninstall'); registration.unlink()
                    return SimpleNamespace(stdout='', returncode=0)
                original_stat = Path.stat
                def stat(path, *args, **kwargs):
                    if str(path) == '/dev/console':
                        return SimpleNamespace(st_uid=os.getuid())
                    return original_stat(path, *args, **kwargs)
                handoff = SimpleNamespace(Github=lambda: SimpleNamespace(artifact=lambda *a, **k: {}))
                package = SimpleNamespace(shared_module=lambda *a: handoff)
                patches = (patch.object(Path, 'home', return_value=home), patch.object(Path, 'stat', stat),
                      patch.object(fixture, 'CHROME', chrome), patch.object(fixture, 'INSTALLED', base / 'installer'),
                      patch.object(fixture.platform, 'machine', return_value='x86_64'),
                      patch.object(fixture, 'intel_host'),
                      patch.object(fixture.common, 'hosted_guard'), patch.object(fixture.common, 'preflight_state_owner'),
                      patch.object(fixture.common, 'module', return_value=package),
                      patch.object(fixture, 'check_candidate', return_value=({'asset': {}}, base / 'candidate.pkg')),
                      patch.object(fixture.subprocess, 'Popen', side_effect=install),
                      patch.object(journey, 'run', side_effect=run), patch.object(journey, 'state', side_effect=state),
                      patch.object(journey, 'trust_receipt', side_effect=trust),
                      patch.object(journey, 'prepare_desktop'),
                      patch.object(journey, 'desktop_execution', side_effect=desktop),
                      patch.object(journey, 'browser', side_effect=browser), patch.object(journey, 'window'),
                      patch.object(journey, 'wait_button', return_value={'pid': 123}),
                      patch.dict(os.environ, {'RUNNER_TEMP': temporary}))
                with ExitStack() as stack:
                    for context in patches:
                        stack.enter_context(context)
                    if outcome == 'success':
                        journey.execute('synthetic-key')
                    else:
                        error = subprocess.TimeoutExpired if outcome == 'browser-timeout' else fixture.Refusal
                        with self.assertRaises(error):
                            journey.execute('synthetic-key')
                        self.assertEqual(journey.phase,
                            'clean-browser-signin' if outcome == 'browser-timeout' else 'real-installed-model')
                    self.assertEqual(journey.report['ok'], outcome == 'success')
                    journey.finish()
                self.assertEqual(events, ['observe', 'trust', 'initialize'] +
                    ([] if outcome == 'model-error' else ['desktop', 'browser']) + ['cleanup', 'uninstall'])
                self.assertEqual('model' in journey.report, outcome != 'model-error')
                self.assertEqual(journey.report['ok'], outcome == 'success')
                self.assertTrue(journey.report['cleanup']['privateConnectionRemoved'])
                self.assertTrue(journey.report['cleanup']['serviceRemoved'])
                self.assertNotIn('synthetic-key', (output / 'result.json').read_text())

    def browser_journey(self, temporary):
        journey = fixture.Journey.__new__(fixture.Journey)
        journey.private = Path(temporary); journey.output = Path(temporary)
        journey.report = {}
        return journey

    def test_browser_waits_for_exit_without_waiting_for_inherited_descriptors(self):
        dom = '<form action="/login"><input name="username"><input name="password"></form>'
        with tempfile.TemporaryDirectory() as temporary:
            journey = self.browser_journey(temporary)
            ready, release, done = [Path(temporary) / name for name in ('ready', 'release', 'done')]
            child = f'''from pathlib import Path
import time
Path({str(ready)!r}).write_text('ready')
deadline = time.monotonic() + 5
while not Path({str(release)!r}).exists() and time.monotonic() < deadline:
    time.sleep(0.01)
Path({str(done)!r}).write_text('done')
'''
            parent = f'''from pathlib import Path
import subprocess, sys, time
subprocess.Popen([sys.executable, '-B', '-c', {child!r}])
print({dom!r}, flush=True)
deadline = time.monotonic() + 3
while not Path({str(ready)!r}).exists() and time.monotonic() < deadline:
    time.sleep(0.01)
assert Path({str(ready)!r}).exists()
'''
            original_run = subprocess.run
            streams = []
            def run(command, **kwargs):
                self.assertEqual(command, [str(fixture.CHROME), '--headless=new', '--no-first-run',
                    '--no-default-browser-check', '--user-data-dir=' + str(journey.private / 'chrome'),
                    '--virtual-time-budget=10000', '--screenshot=' + str(journey.output / 'signin.png'),
                    '--dump-dom', 'https://localhost:8765'])
                self.assertEqual(kwargs['timeout'], 60)
                self.assertNotIn('capture_output', kwargs)
                streams.extend([kwargs['stdout'], kwargs['stderr']])
                for stream in streams:
                    self.assertEqual(os.fstat(stream.fileno()).st_mode & 0o777, 0o600)
                return original_run([sys.executable, '-B', '-c', parent], **kwargs)
            try:
                with patch.object(fixture.subprocess, 'run', side_effect=run):
                    self.assertEqual(journey.browser('https://localhost:8765'), dom + '\n')
                self.assertTrue(ready.exists())
                self.assertFalse(done.exists(), 'A descendant still holds the descriptors after parent exit')
                self.assertEqual(journey.report['browserCommand'], {'timedOut': False, 'exitCode': 0,
                    'stdoutBytesObserved': len(dom) + 1, 'stderrBytesObserved': 0})
                self.assertTrue(all(stream.closed for stream in streams))
            finally:
                release.touch()
                deadline = time.monotonic() + 5
                while ready.exists() and not done.exists() and time.monotonic() < deadline:
                    time.sleep(0.01)
                self.assertTrue(not ready.exists() or done.exists(), 'The owned descendant did not settle')

    def test_browser_timeout_remains_failed_without_retaining_private_streams(self):
        private = b'private credential and browser diagnostic'
        with tempfile.TemporaryDirectory() as temporary:
            journey = self.browser_journey(temporary)
            streams = []
            def run(command, **kwargs):
                streams.extend([kwargs['stdout'], kwargs['stderr']])
                for stream in streams:
                    stream.write(private); stream.flush()
                self.assertEqual(kwargs['timeout'], 60)
                raise subprocess.TimeoutExpired(command, 60, output=private, stderr=private)
            with patch.object(fixture.subprocess, 'run', side_effect=run):
                with self.assertRaises(subprocess.TimeoutExpired):
                    journey.browser('https://localhost:8765')
            self.assertEqual(journey.report, {'browserCommand': {'timedOut': True, 'exitCode': None,
                'stdoutBytesObserved': len(private), 'stderrBytesObserved': len(private)}})
            self.assertTrue(all(stream.closed for stream in streams))
            self.assertEqual(list(Path(temporary).iterdir()), [])

    def test_browser_requires_successful_exit_and_bounded_valid_login_dom(self):
        dom = b'<form action="/login"><input name="username"><input name="password"></form>'
        cases = [(7, dom), (0, b'<h1>Privacy error</h1>'),
                 (0, dom + b'ERR_CERT_AUTHORITY_INVALID'), (0, dom + b' ' * (2 * 1024 * 1024))]
        for code, output in cases:
            with self.subTest(code=code, size=len(output)), tempfile.TemporaryDirectory() as temporary:
                journey = self.browser_journey(temporary)
                def run(command, **kwargs):
                    kwargs['stdout'].write(output); kwargs['stdout'].flush()
                    kwargs['stderr'].write(b'private error'); kwargs['stderr'].flush()
                    return SimpleNamespace(returncode=code)
                with patch.object(fixture.subprocess, 'run', side_effect=run):
                    with self.assertRaises(fixture.Refusal):
                        journey.browser('https://localhost:8765')
                self.assertEqual(journey.report, {'browserCommand': {'timedOut': False, 'exitCode': code,
                    'stdoutBytesObserved': len(output), 'stderrBytesObserved': len(b'private error')}})
                self.assertEqual(list(Path(temporary).iterdir()), [])

    def test_failed_native_commands_report_only_fixed_role_and_exit_code(self):
        private = 'PRIVATE-CREDENTIAL-AND-PATH-' * 1000
        commands = [(['/bin/ps', '-p', '87654321', '-o', 'comm='], None,
                     'native-process-identity')]
        commands.extend((['/usr/bin/osascript', '-l', 'JavaScript', '-', fixture.BUNDLE,
                          action, private, '87654321', private], fixture.common.JXA,
                         'native-window-' + action) for action in ('inspect', 'activate', 'click'))
        for command, source, role in commands:
            with self.subTest(role=role):
                journey = fixture.Journey.__new__(fixture.Journey)
                journey.report = {}; journey.phase = 'native-package-ready'
                result = SimpleNamespace(returncode=1, stdout=private, stderr=private)
                with patch.object(fixture.subprocess, 'run', return_value=result):
                    with self.assertRaises(fixture.Refusal) as error:
                        journey.run(command, input=source)
                self.assertEqual(journey.report,
                                 {'failedNativeCommand': {'role': role, 'exitCode': 1}})
                self.assertEqual(str(error.exception),
                                 'native-package-ready command did not complete (exit 1)')

    def test_native_diagnostic_refuses_unowned_commands_and_ignores_success(self):
        native = ['/usr/bin/osascript', '-l', 'JavaScript', '-', fixture.BUNDLE,
                  'click', 'Done', '123', 'Amplifier is ready']
        cases = [(native, 'another private script', 1),
                 (native[:5] + ['private-action'] + native[6:], fixture.common.JXA, 1),
                 (['/usr/bin/osascript', '-e', 'private script'], fixture.common.JXA, 1),
                 (['/bin/ps', '-p', '123', '-o', 'args='], None, 1),
                 (native, fixture.common.JXA, 0)]
        for command, source, code in cases:
            with self.subTest(command=command[:1], code=code):
                journey = fixture.Journey.__new__(fixture.Journey)
                journey.report = {}; journey.phase = 'native-package-ready'
                result = SimpleNamespace(returncode=code, stdout='private', stderr='private')
                with patch.object(fixture.subprocess, 'run', return_value=result):
                    self.assertIs(journey.run(command, input=source, check=False), result)
                self.assertEqual(journey.report, {})

    def test_done_checks_executable_before_click_and_never_queries_exited_process(self):
        journey = fixture.Journey.__new__(fixture.Journey)
        commands = []
        def run(command, **kwargs):
            commands.append(command)
            if command[0] == '/bin/ps':
                self.assertEqual(len(commands), 1, 'Done may already have exited this process')
                return SimpleNamespace(stdout=str(fixture.EXECUTABLE) + '\n')
            self.assertEqual(commands[0], ['/bin/ps', '-p', '123', '-o', 'comm='])
            self.assertEqual(command[5:], ['click', 'Done', '123', 'Amplifier is ready'])
            return SimpleNamespace(stdout=json.dumps({'present': True, 'pid': 123, 'clicked': True}))
        with patch.object(journey, 'run', side_effect=run):
            self.assertTrue(journey.window('click', 'Done', 123, 'Amplifier is ready')['clicked'])
        self.assertEqual(len(commands), 2)

    def test_changed_or_unbound_executable_never_receives_click(self):
        journey = fixture.Journey.__new__(fixture.Journey)
        with patch.object(journey, 'run', return_value=SimpleNamespace(stdout='/another/program\n')) as run:
            with self.assertRaises(fixture.Refusal):
                journey.window('click', 'Done', 123, 'Amplifier is ready')
            run.assert_called_once_with(['/bin/ps', '-p', '123', '-o', 'comm='])
        with patch.object(journey, 'run') as run:
            with self.assertRaises(fixture.Refusal):
                journey.window('click', 'Done', None, 'Amplifier is ready')
            run.assert_not_called()

    def test_clean_browser_requires_actual_login_form_not_interstitial(self):
        page = '<form method="post" action="/login?next=%2F"><input name="username"><input name="password" type="password"></form>'
        fixture.check_browser(page)
        for other in ['<h1>Privacy error</h1>', page + 'ERR_CERT_AUTHORITY_INVALID',
                      page + 'chrome-error://chromewebdata/', page.replace('/login', '/other'),
                      page.replace('name="password"', 'name="something"')]:
            with self.subTest(page=other), self.assertRaises(ValueError):
                fixture.check_browser(other)

    def test_fresh_binding_refuses_retained_home_or_other_source(self):
        root = Path('/Users/runner/Library/Application Support/Amplifier')
        args = SimpleNamespace(target='darwin-x86_64', expected_version='1.2.3', expected_source='a' * 40)
        record = {'phase': 'complete', 'root': str(root), 'home': str(root / 'app'),
            'launcher': str(root / 'bin/amplifier-unified'), 'bootstrap': str(root / 'bootstrap/python'),
            'target': args.target, 'version': args.expected_version, 'revision': args.expected_source}
        fixture.check_installed(record, root, args)
        for change in [{'paths': {'home': '/Users/runner/.amplifier-unified'}},
                       {'home': '/Users/runner/.amplifier-unified'}, {'revision': 'b' * 40},
                       {'target': 'darwin-aarch64'}, {'phase': 'preparing'}]:
            with self.subTest(change=change), self.assertRaises(ValueError):
                fixture.check_installed(dict(record, **change), root, args)

    def test_kept_host_refused_before_any_directory_effect(self):
        with patch.dict(os.environ, {}, clear=True), patch.object(Path, 'mkdir') as mkdir:
            with self.assertRaises(ValueError):
                fixture.Journey(SimpleNamespace())
            mkdir.assert_not_called()

    def test_incomplete_original_installation_never_enters_cleanup_effects(self):
        with tempfile.TemporaryDirectory() as temporary:
            journey = fixture.Journey.__new__(fixture.Journey)
            journey.output = Path(temporary); journey.private = Path(temporary)
            journey.connection = Path(temporary) / 'connection.json'
            journey.root = Path(temporary) / 'install'
            journey.installer = SimpleNamespace(poll=lambda: None)
            journey.desktop = None
            journey.initialized = True; journey.installation_started = True
            journey.report = {'ok': False}
            with (patch.object(journey, 'state') as state, patch.object(journey, 'run') as run,
                  patch.dict(os.environ, {'RUNNER_TEMP': str(Path(temporary).parent)})):
                journey.finish()
            state.assert_not_called(); run.assert_not_called()
            self.assertTrue(journey.report['cleanup']['installerStillRunning'])

    def test_scoped_hosted_cleanup_never_claims_or_attempts_admin_trust_removal(self):
        with tempfile.TemporaryDirectory() as temporary:
            home = Path(temporary) / 'home'; home.mkdir()
            root = home / 'Amplifier'; root.mkdir()
            registration = home / 'Library/LaunchAgents/com.microsoft.amplifier-unified.plist'
            registration.parent.mkdir(parents=True); registration.write_bytes(b'owned registration')
            args = SimpleNamespace(target='darwin-x86_64', expected_version='1.2.3', expected_source='a' * 40)
            record = {'phase': 'complete', 'root': str(root), 'home': str(root / 'app'),
                'launcher': str(root / 'bin/amplifier-unified'), 'bootstrap': str(root / 'bootstrap/python'),
                'target': args.target, 'version': args.expected_version, 'revision': args.expected_source}
            (root / 'consumer-installation.json').write_text(json.dumps(record))
            journey = fixture.Journey.__new__(fixture.Journey)
            journey.output = Path(temporary) / 'result'; journey.output.mkdir()
            journey.private = home; journey.connection = home / 'absent-connection.json'
            journey.root = root; journey.args = args; journey.initialized = True
            journey.installer = SimpleNamespace(poll=lambda: 0); journey.installation_started = True
            journey.desktop = None
            journey.registration_sha256 = hashlib.sha256(registration.read_bytes()).hexdigest()
            journey.report = {'ok': True}
            def uninstall(command, **kwargs):
                self.assertEqual(command, [root / 'bin/amplifier-unified', 'service', 'uninstall'])
                registration.unlink()
            with (patch.object(Path, 'home', return_value=home),
                  patch.object(fixture.common, 'owned_file', side_effect=lambda p: p.read_bytes()),
                  patch.object(journey, 'state', return_value={'ok': True}) as state,
                  patch.object(journey, 'run', side_effect=uninstall) as run,
                  patch.object(journey, 'trust_receipt') as trust,
                  patch.dict(os.environ, {'RUNNER_TEMP': temporary})):
                journey.finish()
            state.assert_called_once_with('cleanup'); run.assert_called_once(); trust.assert_not_called()
            self.assertTrue(journey.report['ok'])
            self.assertTrue(journey.report['cleanup']['serviceRemoved'])
            self.assertFalse(journey.report['cleanup']['trustRemoved'])
            self.assertFalse(journey.report['cleanup']['guestDisposalObservedByThisProcess'])
            self.assertIn('not attempted', journey.report['cleanup']['trustRemoval'])


class PrivateCleanupTests(unittest.TestCase):
    def test_removes_only_same_inode_and_refuses_link(self):
        with tempfile.TemporaryDirectory() as temporary:
            home = Path(temporary) / 'home'; home.mkdir()
            output = Path(temporary) / 'result'; output.mkdir()
            directory = home / 'Library/Caches/AmplifierOnlineQualification' / ('a' * 32)
            directory.mkdir(parents=True)
            path = directory / 'connection.json'; path.write_text('private fixture'); path.chmod(0o600)
            info = path.stat()
            (output / 'private-cleanup.json').write_text(json.dumps({'path': str(path),
                'uid': info.st_uid, 'device': info.st_dev, 'inode': info.st_ino}))
            with patch.object(Path, 'home', return_value=home), patch.dict(os.environ, {'RUNNER_TEMP': temporary}):
                alias = directory / 'alias'; os.link(path, alias)
                with self.assertRaises(ValueError): fixture.cleanup_private(output)
                self.assertTrue(path.exists()); alias.unlink()
                fixture.cleanup_private(output)
                self.assertFalse(path.exists())


if __name__ == '__main__':
    unittest.main()
