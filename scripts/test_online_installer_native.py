import copy
import base64
from contextlib import ExitStack
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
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
    def select(self, windows, *, action='inspect', title='Install Amplifier for runner',
               button='Install Amplifier', pid='123'):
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

    def prompt(self, title='Install Amplifier for runner', *, enabled=True):
        return {'role': 'AXWindow', 'name': 'Amplifier Installer', 'children': [
            {'role': 'AXStaticText', 'text': title},
            {'role': 'AXButton', 'name': 'Install Amplifier', 'enabled': enabled}]}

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
        self.assertEqual(clicked['clicks'], ['Install Amplifier'])
        self.assertTrue(clicked['value']['frontmost'])

    def test_ambiguous_windows_or_buttons_never_clicked(self):
        repeated = self.prompt(); repeated['children'].append({'role': 'AXButton', 'name': 'Install Amplifier'})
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

    def test_new_removal_pair_retains_both_original_package_and_notary_binding(self):
        folder = self.root / 'online-installer'
        package = folder / 'Amplifier-Uninstaller.pkg'; package.write_bytes(b'original removal fixture')
        self.receipt['removalAsset'] = {'name': package.name, 'size': package.stat().st_size,
                                         'sha256': fixture.common.sha(package)}
        self.receipt['removalNotaryRequest'] = 'original-removal-notary'
        notary = folder / 'NOTARY-UNINSTALLER.json'
        notary.write_text(json.dumps({'status': 'Accepted', 'id': 'original-removal-notary'}))
        self.write()
        self.assertEqual(fixture.check_candidate(self.root, self.proof, self.args)[1], self.package)
        package.write_bytes(b'changed removal fixture')
        with self.assertRaises(ValueError):
            fixture.check_candidate(self.root, self.proof, self.args)
        package.write_bytes(b'original removal fixture')
        notary.write_text(json.dumps({'status': 'Accepted', 'id': 'another-removal-notary'}))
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


class AppOnlyDesktopTests(unittest.TestCase):
    def journey(self, root):
        journey = fixture.Journey.__new__(fixture.Journey)
        journey.args = SimpleNamespace(desktop_only=True, state_owner=root / 'reader',
            desktop_original=json.dumps(fixture.RETAINED_DESKTOP17))
        journey.root = root / 'home/Library/Application Support/Amplifier'
        journey.output = root / 'output'; journey.output.mkdir()
        journey.private = root / 'private'; journey.private.mkdir(mode=0o700)
        journey.private_identity = fixture.owned_path_identity(journey.private)
        journey.desktop = None; journey.desktop_app = None; journey.desktop_identity = None
        journey.desktop_witnesses = {}; journey.desktop_profile_admitted = False
        journey.desktop_parent_identities = {root: fixture.owned_path_identity(root)}
        journey.report = {'ok': False}; journey.phase = 'preflight'
        return journey

    def identity(self, journey, **changes):
        return dict({'pid': 123, 'uid': os.getuid(), 'euid': os.getuid(),
            'startedSeconds': 100, 'startedMicroseconds': 1,
            'executable': str(journey.desktop_app / 'Contents/MacOS/Amplifier')}, **changes)

    def arguments(self, *, desktop=None):
        return ['--desktop-only', '--desktop-original',
                json.dumps(fixture.RETAINED_DESKTOP17) if desktop is None else desktop,
                '--output', '/synthetic/output']

    def test_app_only_inputs_bind_retained_original_and_fixed_reader_without_installer(self):
        args = fixture.parse_args(self.arguments())
        self.assertTrue(args.desktop_only)
        self.assertFalse(args.observe_first_confirmation)
        self.assertEqual(json.loads(args.desktop_original), fixture.RETAINED_DESKTOP17)
        self.assertEqual(args.target, 'darwin-x86_64')
        self.assertEqual(args.qualification_source, fixture.DESKTOP_READER_SOURCE)
        self.assertEqual(args.state_owner, Path('state-owner'))
        self.assertEqual(args.output, Path('/synthetic/output'))
        for name in ('candidate_run', 'candidate_attempt', 'artifact', 'native_source',
                     'bootstrap_source', 'bootstrap_sha256', 'expected_version', 'expected_source'):
            self.assertIsNone(getattr(args, name))
        selected = fixture.parse_args(self.arguments() + ['--state-owner', '/synthetic/reader'])
        self.assertEqual(selected.state_owner, Path('/synthetic/reader'))

    def test_app_only_refuses_changed_original_mixed_mode_and_installer_inputs(self):
        invalid = ['{', '{}', '[]', json.dumps(dict(fixture.RETAINED_DESKTOP17, attempt=2)),
                   json.dumps(dict(fixture.RETAINED_DESKTOP17, sha256='0' * 64))]
        cases = [self.arguments(desktop=value) for value in invalid]
        cases.append(self.arguments() + ['--observe-first-confirmation'])
        forbidden = {'candidate-run': '42', 'candidate-attempt': '1', 'artifact': '43',
            'native-source': 'a' * 40, 'bootstrap-source': 'b' * 40, 'bootstrap-sha256': 'c' * 64,
            'qualification-source': fixture.DESKTOP_READER_SOURCE, 'expected-version': '1.2.3',
            'expected-source': 'd' * 40, 'target': 'darwin-x86_64'}
        cases += [self.arguments() + ['--' + name, value] for name, value in forbidden.items()]
        for argv in cases:
            with (self.subTest(argv=argv), patch.object(fixture.sys, 'argv', ['fixture'] + argv),
                  patch.object(fixture, 'Journey') as journey, patch.object(fixture.sys, 'stderr'),
                  patch.dict(os.environ, {'CONSUMER_QUALIFICATION_OPENAI_API_KEY': ''})):
                with self.assertRaises((ValueError, SystemExit)) as refused:
                    fixture.main()
                if isinstance(refused.exception, SystemExit):
                    self.assertEqual(refused.exception.code, 2)
                journey.assert_not_called()

    def test_installer_and_observation_modes_still_require_every_original_input(self):
        values = {'candidate-run': '42', 'candidate-attempt': '1', 'artifact': '43',
            'native-source': 'a' * 40, 'bootstrap-source': 'b' * 40, 'bootstrap-sha256': 'c' * 64,
            'qualification-source': 'd' * 40, 'expected-version': '1.2.3',
            'expected-source': 'd' * 40, 'target': 'darwin-x86_64', 'state-owner': '/synthetic/reader'}
        for observe in (False, True):
            prefix = ['--output', '/synthetic/output', '--desktop-original', json.dumps(fixture.RETAINED_DESKTOP17)]
            if observe:
                prefix.append('--observe-first-confirmation')
            valid = prefix + [part for name, value in values.items() for part in ('--' + name, value)]
            self.assertFalse(fixture.parse_args(valid).desktop_only)
            for omitted in values:
                with self.subTest(observe=observe, omitted=omitted), patch.object(fixture.sys, 'stderr'):
                    argv = prefix + [part for name, value in values.items() if name != omitted
                                     for part in ('--' + name, value)]
                    with self.assertRaises((ValueError, SystemExit)):
                        fixture.parse_args(argv)

    def test_app_only_rejects_api_key_before_journey_resources(self):
        with (patch.object(fixture.sys, 'argv', ['fixture'] + self.arguments()),
              patch.dict(os.environ, {'CONSUMER_QUALIFICATION_OPENAI_API_KEY': 'PRIVATE-SENTINEL'}),
              patch.object(fixture, 'Journey') as journey):
            with self.assertRaises(ValueError) as refused:
                fixture.main()
            journey.assert_not_called()
            self.assertNotIn('PRIVATE-SENTINEL', str(refused.exception))

    def test_app_only_workflow_has_no_key_or_installer_selection(self):
        workflow = (Path(fixture.__file__).parent.parent / '.github/workflows/online-installer-native.yml').read_text()
        blocks = workflow.split('      - name:')
        selected = [block for block in blocks if '--desktop-only' in block]
        self.assertEqual(len(selected), 1)
        self.assertIn('if: ${{ inputs.desktop_only }}', selected[0])
        self.assertNotIn('secrets.', selected[0])
        self.assertNotIn('CONSUMER_QUALIFICATION_OPENAI_API_KEY', selected[0])
        self.assertEqual(set(re.findall(r'(?<!\S)--[a-z-]+', selected[0])),
                         {'--desktop-only', '--desktop-original', '--output'})
        self.assertIn('--desktop-original "$DESKTOP_ORIGINAL"', selected[0])
        self.assertIn(fixture.DESKTOP_READER_SOURCE, workflow)
        mode = re.search(r'^      desktop_only:\n((?:        .*\n)+)', workflow, re.MULTILINE).group(1)
        self.assertIn('default: false', mode)
        self.assertIn('type: boolean', mode)
        for name in ('candidate_run', 'candidate_attempt', 'artifact', 'native_source', 'bootstrap_source',
                     'bootstrap_sha256', 'qualification_source', 'expected_version', 'expected_source'):
            field = re.search(r'^      ' + name + r':\n((?:        .*\n)+)', workflow, re.MULTILINE).group(1)
            self.assertIn('required: false', field)
        normal = [block for block in blocks if 'CONSUMER_QUALIFICATION_OPENAI_API_KEY:' in block]
        self.assertEqual(len(normal), 1)
        self.assertIn('!inputs.observe_first_confirmation', normal[0])
        self.assertIn('!inputs.desktop_only', normal[0])

    def test_incompatible_workflow_modes_fail_before_checkout(self):
        workflow = (Path(fixture.__file__).parent.parent / '.github/workflows/online-installer-native.yml').read_text()
        first = workflow.split('    steps:', 1)[1].split('      - uses:', 1)[0]
        self.assertTrue(first.startswith('\n      - name: Reject incompatible qualification modes\n'))
        self.assertIn('if: ${{ inputs.desktop_only && inputs.observe_first_confirmation }}', first)
        body = re.search(r'        run: \|\n((?:          .*\n)+)', first).group(1)
        script = '\n'.join(line[10:] for line in body.splitlines())
        result = subprocess.run(['/bin/bash', '-e', '-c', script], capture_output=True, text=True,
            timeout=5, env={'PATH': '/usr/bin:/bin'}, check=False)
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stdout, 'Choose desktop-only or first-confirmation observation, not both.\n')
        self.assertEqual(result.stderr, '')

    def test_process_architecture_uses_native_slice_and_rejects_partial_or_unknown_reads(self):
        for cpu_type, count, expected in ((0x01000007, 8, 'x86_64'), (0x0100000c, 8, 'arm64'),
                                          (0x01000007, 4, None), (7, 8, None), (-1, 8, None)):
            with self.subTest(cpu_type=cpu_type, count=count):
                proc = unittest.mock.MagicMock()
                def info(pid, flavor, arg, pointer, size):
                    self.assertEqual((pid, flavor, arg, size), (123, 19, 0, 8))
                    fields = fixture.ctypes.cast(pointer, fixture.ctypes.POINTER(fixture.ctypes.c_int32))
                    fields[0] = cpu_type; fields[1] = 0
                    return count
                proc.proc_pidinfo.side_effect = info
                with patch.object(fixture.ctypes, 'CDLL', return_value=proc):
                    if expected is None:
                        with self.assertRaises(ValueError): fixture.native_process_architecture(123)
                    else:
                        self.assertEqual(fixture.native_process_architecture(123), expected)
                proc.proc_pidinfo.assert_called_once()

    def test_normal_quit_selector_addresses_only_exact_process_and_bundle(self):
        node = shutil.which('node'); self.assertIsNotNone(node)
        script = r'''
const input = JSON.parse(process.argv[1]);
const requests = [];
global.ObjC = {import:()=>{}, unwrap:value=>value};
function app(value) {
  return {processIdentifier:value.pid, bundleIdentifier:value.bundle,
    get terminate() {requests.push(value.pid); return value.accepted;},
    get forceTerminate() {throw Error('Unexpected forced termination');}};
}
const values = input.apps.map(app);
global.$ = {NSWorkspace:{sharedWorkspace:{runningApplications:{
  count:values.length, objectAtIndex:index=>values[index]}}}};
''' + fixture.DESKTOP_QUIT_JXA + r'''
console.log(JSON.stringify({result:JSON.parse(run(['123', 'com.microsoft.amplifier.macos'])),requests}));
'''
        for selected in (None, False, True):
            apps = [{'pid': 456, 'bundle': fixture.DESKTOP_BUNDLE, 'accepted': True},
                    {'pid': 123, 'bundle': 'example.other', 'accepted': True}]
            if selected is not None:
                apps.append({'pid': 123, 'bundle': fixture.DESKTOP_BUNDLE, 'accepted': selected})
            with self.subTest(selected=selected):
                result = subprocess.run([node, '-e', script, json.dumps({'apps': apps})],
                    capture_output=True, text=True, check=True, timeout=10)
                self.assertEqual(json.loads(result.stdout), {'result': {'requested': selected is True},
                    'requests': [] if selected is None else [123]})

    def test_launch_candidate_reply_is_bounded_typed_and_unambiguous(self):
        valid = ({'pids': []}, {'pids': [123]}, {'pids': [123, 456]})
        invalid = ('{', '[]', '{}', '{"pids":[],"private":"PRIVATE"}',
            '{"pids":true}', '{"pids":[true]}', '{"pids":[0]}',
            '{"pids":[-1]}', '{"pids":["123"]}', '{"pids":[123,123]}',
            '{"pids":[123,456,789]}', ' ' * 4096 + '{"pids":[]}')
        with tempfile.TemporaryDirectory() as temporary:
            journey = self.journey(Path(temporary).resolve())
            journey.desktop_app = journey.private / 'Amplifier.app'
            for value in valid:
                with self.subTest(value=value), patch.object(journey, 'run', return_value=SimpleNamespace(
                        stdout=json.dumps(value))) as run:
                    self.assertEqual(journey.desktop_candidates(), value['pids'])
                    run.assert_called_once()
                    self.assertEqual([str(part) for part in run.call_args.args[0]], ['/usr/bin/osascript', '-l', 'JavaScript', '-',
                        str(journey.desktop_app), str(journey.desktop_app / 'Contents/MacOS/Amplifier'),
                        fixture.DESKTOP_BUNDLE])
                    self.assertEqual(run.call_args.kwargs['input'], fixture.DESKTOP_APPLICATIONS_JXA)
            for text in invalid:
                with self.subTest(text=text[:80]), patch.object(journey, 'run', return_value=SimpleNamespace(stdout=text)):
                    with self.assertRaises(ValueError) as refused: journey.desktop_candidates()
                    self.assertNotIn('PRIVATE', str(refused.exception))

    def test_launch_opens_once_and_binds_only_unique_matching_process(self):
        for case in ('exact', 'preexisting', 'multiple', 'missing', 'executable', 'uid', 'euid'):
            with self.subTest(case=case), tempfile.TemporaryDirectory() as temporary:
                journey = self.journey(Path(temporary).resolve())
                journey.desktop_app = journey.private / 'Amplifier.app'
                identity = self.identity(journey)
                if case == 'executable': identity['executable'] = '/synthetic/Other.app/Contents/MacOS/Amplifier'
                if case in ('uid', 'euid'): identity[case] += 1
                clock = SimpleNamespace(now=0.0, reads=0)
                def candidates(**kwargs):
                    clock.reads += 1
                    if case == 'preexisting': return [123]
                    if clock.reads == 1 or case == 'missing': return []
                    return [123, 456] if case == 'multiple' else [123]
                def sleep(seconds): clock.now += seconds
                with (patch.object(journey, 'desktop_candidates', side_effect=candidates),
                      patch.object(journey, 'run', return_value=SimpleNamespace(stdout='{"opened":true}')) as run,
                      patch.object(fixture, 'native_process_identity', return_value=identity),
                      patch.object(fixture.subprocess, 'Popen') as raw_launch,
                      patch.object(fixture.time, 'monotonic', side_effect=lambda: clock.now),
                      patch.object(fixture.time, 'sleep', side_effect=sleep)):
                    if case == 'exact': journey.launch_desktop(30)
                    else:
                        with self.assertRaises(TimeoutError if case == 'missing' else ValueError):
                            journey.launch_desktop(30)
                    raw_launch.assert_not_called()
                    self.assertEqual(run.call_count, int(case != 'preexisting'))
                    if run.called:
                        self.assertEqual([str(part) for part in run.call_args.args[0]], ['/usr/bin/osascript', '-l', 'JavaScript', '-',
                            str(journey.desktop_app)])
                        self.assertEqual(run.call_args.kwargs['input'], fixture.DESKTOP_OPEN_JXA)
                self.assertIsNone(journey.desktop)
                if case == 'exact': self.assertEqual(journey.desktop_identity, identity)
                if case == 'missing': self.assertEqual(clock.now, 30)

    def test_native_open_source_uses_one_exact_bundle_url_and_closed_boolean_result(self):
        node = shutil.which('node'); self.assertIsNotNone(node)
        script = r'''
const input = JSON.parse(process.argv[1]);
const opened = []; const urls = [];
global.ObjC = {import:()=>{}};
global.$ = {NSURL:{fileURLWithPath:path=>{urls.push(path);return {path};}},
  NSWorkspace:{sharedWorkspace:{openURL:url=>{opened.push(url.path);return input.accepted;},
    get launchApplication() {throw Error('No fallback');},
    get activateIgnoringOtherApps() {throw Error('No extra activation');}}}};
''' + fixture.DESKTOP_OPEN_JXA + r'''
console.log(JSON.stringify({result:JSON.parse(run(['/synthetic/original/Amplifier.app'])),opened,urls}));
'''
        for accepted in (False, True):
            with self.subTest(accepted=accepted):
                result = subprocess.run([node, '-e', script, json.dumps({'accepted': accepted})],
                    capture_output=True, text=True, check=True, timeout=10)
                self.assertEqual(json.loads(result.stdout), {'result': {'opened': accepted},
                    'opened': ['/synthetic/original/Amplifier.app'], 'urls': ['/synthetic/original/Amplifier.app']})

    def test_native_application_selector_requires_exact_bundle_executable_and_identifier(self):
        node = shutil.which('node'); self.assertIsNotNone(node)
        script = r'''
const input = JSON.parse(process.argv[1]);
global.ObjC = {import:()=>{},unwrap:value=>value};
const apps = input.apps.map(value=>({processIdentifier:value.pid,
  bundleIdentifier:value.bundle, bundleURL:{path:value.path}, executableURL:{path:value.executable},
  get terminate() {throw Error('Read-only selector');},
  get activate() {throw Error('Read-only selector');}}));
global.$ = {NSWorkspace:{sharedWorkspace:{runningApplications:{count:apps.length,objectAtIndex:index=>apps[index]}}}};
''' + fixture.DESKTOP_APPLICATIONS_JXA + r'''
console.log(run(['/synthetic/original/Amplifier.app',
  '/synthetic/original/Amplifier.app/Contents/MacOS/Amplifier','com.microsoft.amplifier.macos']));
'''
        original = {'pid': 123, 'bundle': fixture.DESKTOP_BUNDLE,
            'path': '/synthetic/original/Amplifier.app',
            'executable': '/synthetic/original/Amplifier.app/Contents/MacOS/Amplifier'}
        others = [dict(original, pid=456, bundle='example.other'),
                  dict(original, pid=457, path='/synthetic/other/Amplifier.app'),
                  dict(original, pid=458, executable='/synthetic/Other')]
        for count in range(4):
            with self.subTest(count=count):
                apps = others + [dict(original, pid=123 + offset) for offset in range(count)]
                result = subprocess.run([node, '-e', script, json.dumps({'apps': apps})],
                    capture_output=True, text=True, check=True, timeout=10)
                self.assertEqual(json.loads(result.stdout), {'pids': list(range(123, 123 + min(2, count)))})

    def test_uncertain_open_is_never_retried_and_cleanup_reconciles_only_its_exact_process(self):
        for outcome in ('timeout', 'refused', 'invalid', 'malformed', 'oversize'):
            with self.subTest(outcome=outcome), tempfile.TemporaryDirectory() as temporary:
                journey = self.journey(Path(temporary).resolve())
                journey.desktop_app = journey.private / 'Amplifier.app'
                original_error = subprocess.TimeoutExpired('owned-open', 10)
                reply = {'refused': '{"opened":false}', 'invalid': '{"opened":1}',
                    'malformed': '{PRIVATE', 'oversize': ' ' * 4096 + '{"opened":true}'}.get(outcome)
                commands = []
                def run(command, **kwargs):
                    commands.append(kwargs['input'])
                    if kwargs['input'] == fixture.DESKTOP_OPEN_JXA:
                        for name in ('GH_TOKEN', 'GITHUB_TOKEN', 'CONSUMER_QUALIFICATION_OPENAI_API_KEY'):
                            self.assertNotIn(name, kwargs['environment'])
                        if outcome == 'timeout': raise original_error
                        return SimpleNamespace(stdout=reply)
                    self.assertEqual(kwargs['input'], fixture.DESKTOP_QUIT_JXA)
                    return SimpleNamespace(stdout='{"requested":true}')
                with (patch.object(journey, 'desktop_candidates', side_effect=[[], [123]]) as candidates,
                      patch.object(journey, 'run', side_effect=run),
                      patch.object(fixture, 'native_process_identity', return_value=self.identity(journey)),
                      patch.object(journey, 'desktop_unchanged'), patch.object(journey, 'desktop_inventory'),
                      patch.object(journey, 'desktop_alive', return_value=False),
                      patch.object(journey, 'wait_desktop_exit') as waited,
                      patch.object(fixture.time, 'monotonic', return_value=0),
                      patch.dict(os.environ, {'GH_TOKEN': 'PRIVATE-GH', 'GITHUB_TOKEN': 'PRIVATE-TOKEN',
                          'CONSUMER_QUALIFICATION_OPENAI_API_KEY': 'PRIVATE-KEY'})):
                    with self.assertRaises(subprocess.TimeoutExpired if outcome == 'timeout' else ValueError) as failed:
                        journey.launch_desktop(30)
                    if outcome == 'timeout': self.assertIs(failed.exception, original_error)
                    self.assertIsNone(journey.desktop_identity)
                    result = journey.quit_desktop()
                    self.assertEqual(candidates.call_count, 2)
                    waited.assert_called_once_with(15)
                self.assertEqual(commands, [fixture.DESKTOP_OPEN_JXA, fixture.DESKTOP_QUIT_JXA])
                self.assertTrue(result['normalQuit'])
                self.assertFalse(journey.report['ok'])
                self.assertNotIn('desktopExecution', journey.report)
                self.assertNotIn('PRIVATE', json.dumps(journey.report))

    def test_unreconciled_open_keeps_exit_unknown_and_preserves_unconfirmed_private_files(self):
        for outcome in ('absent', 'ambiguous', 'unavailable'):
            with self.subTest(outcome=outcome), tempfile.TemporaryDirectory() as temporary:
                journey = self.journey(Path(temporary).resolve())
                journey.desktop_app = journey.private / 'Amplifier.app'; journey.desktop_app.mkdir()
                journey.desktop_profile_admitted = True
                journey.report['desktopLaunch'] = {'requested': True, 'accepted': None}
                with (patch.object(journey, 'desktop_candidates', return_value=[] if outcome == 'absent' else [123, 456],
                        side_effect=subprocess.TimeoutExpired('owned-inventory', 10) if outcome == 'unavailable' else None),
                      patch.object(journey, 'run') as run, patch.object(fixture.os, 'kill') as kill):
                    result = journey.quit_desktop()
                self.assertFalse(result['normalQuit'])
                self.assertFalse(result['forcedTermination'])
                self.assertIsNone(result['mainProcessExited'])
                run.assert_not_called(); kill.assert_not_called()
                if outcome != 'absent':
                    with (patch.object(journey, 'quit_desktop', return_value=result),
                          patch.object(journey, 'desktop_inventory', side_effect=ValueError('PRIVATE-UNKNOWN')),
                          patch.object(fixture, 'desktop_preferences') as preferences):
                        journey.finish_desktop_only()
                    self.assertFalse(journey.report['ok'])
                    self.assertTrue(journey.private.exists())
                    self.assertTrue(journey.desktop_app.exists())
                    preferences.assert_not_called()
                    self.assertNotIn('PRIVATE', (journey.output / 'result.json').read_text())

    def test_requested_launch_without_bound_exit_preserves_profiles_and_staging(self):
        for outcome in ('bridge-timeout', 'accepted-without-process'):
            with self.subTest(outcome=outcome), tempfile.TemporaryDirectory() as temporary:
                journey = self.journey(Path(temporary).resolve())
                journey.desktop_app = journey.private / 'Amplifier.app'; journey.desktop_app.mkdir()
                profile = journey.private.parent / 'owned-profile'; profile.mkdir()
                (profile / 'journal.json').write_text('owned state')
                journey.desktop_profile_admitted = True
                clock = SimpleNamespace(now=0.0)
                def sleep(seconds): clock.now += seconds
                with (patch.object(journey, 'desktop_candidates', return_value=[]),
                      patch.object(journey, 'run', return_value=SimpleNamespace(stdout='{"opened":true}'),
                          side_effect=subprocess.TimeoutExpired('owned-open', 10)
                          if outcome == 'bridge-timeout' else None) as run,
                      patch.object(fixture.time, 'monotonic', side_effect=lambda: clock.now),
                      patch.object(fixture.time, 'sleep', side_effect=sleep),
                      patch.object(journey, 'desktop_inventory', return_value=set()) as inventory,
                      patch.object(journey, 'desktop_profile_paths', return_value=[profile]),
                      patch.object(fixture, 'desktop_preferences') as preferences,
                      patch.object(fixture, 'remove_owned_path') as remove,
                      patch.object(fixture.os, 'kill') as kill):
                    with self.assertRaises(subprocess.TimeoutExpired if outcome == 'bridge-timeout' else TimeoutError):
                        journey.launch_desktop(30)
                    journey.finish_desktop_only()
                    run.assert_called_once()
                    self.assertEqual(run.call_args.kwargs['input'], fixture.DESKTOP_OPEN_JXA)
                    inventory.assert_not_called(); preferences.assert_not_called()
                    remove.assert_not_called(); kill.assert_not_called()
                self.assertIsNone(journey.report['desktopLaunch']['accepted']
                                  if outcome == 'bridge-timeout' else journey.desktop_identity)
                if outcome == 'accepted-without-process':
                    self.assertTrue(journey.report['desktopLaunch']['accepted'])
                    self.assertEqual(clock.now, 30)
                self.assertFalse(journey.report['ok'])
                self.assertIsNone(journey.report['cleanup']['mainProcessExited'])
                self.assertFalse(journey.report['cleanup']['profilesRemoved'])
                self.assertFalse(journey.report['cleanup']['stagedFilesRemoved'])
                self.assertTrue(journey.desktop_app.exists())
                self.assertEqual((profile / 'journal.json').read_text(), 'owned state')

    def test_process_liveness_refuses_reused_identity_and_incomplete_inventory(self):
        for case in ('exact', 'absent', 'birth', 'executable', 'uid', 'inventory'):
            with self.subTest(case=case), tempfile.TemporaryDirectory() as temporary:
                journey = self.journey(Path(temporary).resolve())
                journey.desktop_app = journey.private / 'Amplifier.app'
                journey.desktop_identity = self.identity(journey)
                observed = dict(journey.desktop_identity)
                if case == 'birth': observed['startedMicroseconds'] += 1
                if case == 'executable': observed['executable'] = '/synthetic/Other'
                if case == 'uid': observed['uid'] += 1
                rows = [] if case == 'absent' else [(123, 1, observed['executable'])]
                with (patch.object(journey, 'desktop_rows', return_value=rows,
                        side_effect=ValueError('PRIVATE') if case == 'inventory' else None),
                      patch.object(fixture, 'native_process_identity', return_value=observed),
                      patch.object(fixture.os, 'kill') as kill):
                    if case in ('exact', 'absent'):
                        self.assertIs(journey.desktop_alive(), case == 'exact')
                    else:
                        with self.assertRaises(ValueError): journey.desktop_alive()
                    kill.assert_not_called()

    def test_nonchild_exit_wait_keeps_fifteen_second_limit_and_no_invented_status(self):
        for disappears in (True, False):
            with self.subTest(disappears=disappears), tempfile.TemporaryDirectory() as temporary:
                journey = self.journey(Path(temporary).resolve()); clock = SimpleNamespace(now=0.0)
                def sleep(seconds): clock.now += seconds
                with (patch.object(journey, 'desktop_alive', side_effect=lambda **kwargs: not disappears or clock.now < 1),
                      patch.object(fixture.time, 'monotonic', side_effect=lambda: clock.now),
                      patch.object(fixture.time, 'sleep', side_effect=sleep)):
                    if disappears:
                        self.assertIsNone(journey.wait_desktop_exit(15))
                        self.assertLessEqual(clock.now, 15)
                    else:
                        with self.assertRaises(subprocess.TimeoutExpired) as refused:
                            journey.wait_desktop_exit(15)
                        self.assertEqual(refused.exception.timeout, 15)
                        self.assertEqual(clock.now, 15)

    def test_process_exit_race_requires_second_complete_absence(self):
        for case in ('absent', 'present', 'unknown'):
            with self.subTest(case=case), tempfile.TemporaryDirectory() as temporary:
                journey = self.journey(Path(temporary).resolve())
                journey.desktop_app = journey.private / 'Amplifier.app'
                journey.desktop_identity = self.identity(journey)
                rows = [(123, 1, journey.desktop_identity['executable'])]
                second = [] if case == 'absent' else rows
                if case == 'unknown': second = ValueError('PRIVATE-INVENTORY')
                with (patch.object(journey, 'desktop_rows', side_effect=[rows, second]) as inventory,
                      patch.object(fixture, 'native_process_identity', side_effect=ValueError('PRIVATE-IDENTITY'))):
                    if case == 'absent': self.assertFalse(journey.desktop_alive())
                    else:
                        with self.assertRaises(ValueError): journey.desktop_alive()
                    self.assertEqual(inventory.call_count, 2)

    def test_forced_cleanup_uses_only_bound_process_and_never_counts_as_normal_quit(self):
        for case in ('alive', 'absent', 'changed', 'timeout'):
            with self.subTest(case=case), tempfile.TemporaryDirectory() as temporary:
                journey = self.journey(Path(temporary).resolve())
                journey.desktop_app = journey.private / 'Amplifier.app'
                journey.desktop_identity = self.identity(journey)
                with (patch.object(journey, 'desktop_alive', return_value=case != 'absent'),
                      patch.object(journey, 'desktop_unchanged', side_effect=ValueError('PRIVATE') if case == 'changed' else None),
                      patch.object(journey, 'wait_desktop_exit', side_effect=subprocess.TimeoutExpired('owned-app', 15)
                          if case == 'timeout' else None) as wait,
                      patch.object(fixture.os, 'kill') as kill):
                    if case in ('changed', 'timeout'):
                        with self.assertRaises(ValueError if case == 'changed' else subprocess.TimeoutExpired):
                            journey.stop_desktop()
                    else: journey.stop_desktop()
                    if case in ('alive', 'timeout'):
                        kill.assert_called_once_with(123, fixture.signal.SIGTERM)
                        wait.assert_called_once_with(15)
                    else:
                        kill.assert_not_called(); wait.assert_not_called()

    def test_window_failure_snapshot_keeps_unavailable_counts_unknown_and_private_data_out(self):
        cases = [({}, (None, None, None, None)),
            ({'windowListAvailable': False}, (False, None, None, None)),
            ({'windowListAvailable': True, 'windowListTruncated': True,
              'windowCounts': [{'pid': 123, 'total': 4, 'onScreen': 1}]}, (True, True, None, None)),
            ({'windowListAvailable': True, 'windowListTruncated': False,
              'windowCounts': [{'pid': 123, 'total': 4, 'onScreen': 1}]}, (True, False, 4, 1))]
        fields = ('windowListAvailable', 'windowListTruncated', 'windowCount', 'onScreenWindowCount')
        for value, expected in cases:
            with self.subTest(value=value):
                value = dict(value, title='PRIVATE', path='/private/value', error='PRIVATE-ERROR')
                result = fixture.desktop_window_observation(value, 123)
                self.assertEqual(result, dict(zip(fields, expected)))
                self.assertNotIn('PRIVATE', json.dumps(result))
        invalid = [dict(windowListAvailable=1),
            dict(windowListAvailable=True, windowListTruncated=False,
                 windowCounts=[{'pid': 456, 'total': 4, 'onScreen': 1}]),
            dict(windowListAvailable=True, windowListTruncated=False,
                 windowCounts=[{'pid': 123, 'total': True, 'onScreen': 1}]),
            dict(windowListAvailable=True, windowListTruncated=False,
                 windowCounts=[{'pid': 123, 'total': 4, 'onScreen': 5}])]
        for value in invalid:
            with self.subTest(invalid=value), self.assertRaises(ValueError):
                fixture.desktop_window_observation(value, 123)

    def test_app_only_fresh_guards_precede_acquisition_and_only_desktop_startup_is_admitted(self):
        for blocked in (None, 'host', 'profile', 'preferences', 'running-app', 'console', 'elevated', 'embedded-host', 'auto-update'):
            with self.subTest(blocked=blocked), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary).resolve(); journey = self.journey(root)
                profile = root / 'owned-profile'
                if blocked == 'profile': profile.mkdir()
                handoff = object(); source = SimpleNamespace(shared_module=unittest.mock.Mock(return_value=handoff))
                real_uid = os.getuid(); path_identity = fixture.owned_path_identity
                def identity(path):
                    # Admission models hosted UID501; temporary files remain
                    # owned by this test process's ordinary account.
                    with patch.object(fixture.os, 'getuid', return_value=real_uid):
                        return path_identity(path)
                def prepare(owner):
                    self.assertIs(owner, handoff)
                    self.assertTrue(journey.desktop_profile_admitted)
                    journey.desktop_app = journey.private / 'Amplifier.app'
                    contents = journey.desktop_app / 'Contents'; contents.mkdir(parents=True)
                    (contents / 'Info.plist').write_bytes(plistlib.dumps({'SUAutomaticallyUpdate': blocked == 'auto-update'}))
                    if blocked == 'embedded-host': (contents / 'Resources/Host').mkdir(parents=True)
                original_stat = Path.stat
                def stat(path, *args, **kwargs):
                    if str(path) == '/dev/console':
                        return SimpleNamespace(st_uid=502 if blocked == 'console' else 501)
                    return original_stat(path, *args, **kwargs)
                with ExitStack() as stack:
                    for context in (patch.object(fixture.os, 'getuid', return_value=501),
                        patch.object(fixture.os, 'geteuid', return_value=0 if blocked == 'elevated' else 501),
                        patch.object(Path, 'home', return_value=root),
                        patch.object(fixture, 'owned_path_identity', side_effect=identity),
                        patch.object(Path, 'stat', stat), patch.object(journey, 'desktop_absent_hosts', return_value=blocked != 'host'),
                        patch.object(journey, 'desktop_profile_paths', return_value=[profile]),
                        patch.object(fixture, 'desktop_preferences', return_value=blocked != 'preferences'),
                        patch.object(journey, 'desktop_rows', return_value=[(123, 1, '/other/Amplifier.app/Contents/MacOS/Amplifier')]
                                     if blocked == 'running-app' else []),
                        patch.dict(os.environ, {'CONSUMER_QUALIFICATION_OPENAI_API_KEY': ''})):
                        stack.enter_context(context)
                    module = stack.enter_context(patch.object(fixture.common, 'module', return_value=source))
                    preparation = stack.enter_context(patch.object(journey, 'prepare_desktop', side_effect=prepare))
                    startup = stack.enter_context(patch.object(journey, 'desktop_execution'))
                    prohibited = [stack.enter_context(patch.object(journey, name)) for name in
                                  ('run', 'state', 'browser', 'trust_receipt', 'window', 'wait_button')]
                    if blocked:
                        with self.assertRaises(ValueError): journey.execute('')
                        startup.assert_not_called()
                        if blocked not in ('embedded-host', 'auto-update'):
                            module.assert_not_called(); preparation.assert_not_called()
                    else:
                        journey.execute('')
                        startup.assert_called_once_with(startup_only=True)
                        source.shared_module.assert_called_once_with(journey.args.state_owner,
                            fixture.DESKTOP_READER_SOURCE, 'consumer_release_handoff')
                        self.assertTrue(journey.report['freshAccount']['preferencesAbsent'])
                    for operation in prohibited: operation.assert_not_called()
                self.assertEqual(journey.report['ok'], blocked is None)

    def test_startup_requires_observed_intel_slice_and_onscreen_window(self):
        for case in ('visible', 'hidden', 'unavailable', 'arm-slice', 'changed-birth', 'truncated'):
            with self.subTest(case=case), tempfile.TemporaryDirectory() as temporary:
                journey = self.journey(Path(temporary).resolve()); journey.desktop_app = journey.private / 'Amplifier.app'
                identity = self.identity(journey); clock = SimpleNamespace(now=0.0)
                windows = {'windowListAvailable': case != 'unavailable', 'windowListTruncated': case == 'truncated',
                           'windowCounts': [{'pid': 123, 'total': 3, 'onScreen': 1 if case == 'visible' else 0}]}
                def sleep(seconds): clock.now += seconds
                def launch(deadline):
                    self.assertEqual(deadline, 30)
                    # Launch and observation share one unchanged startup budget.
                    clock.now += 3
                    journey.desktop_identity = identity
                with (patch.object(journey, 'launch_desktop', side_effect=launch) as opened,
                      patch.object(fixture.subprocess, 'Popen') as executable_launch,
                      patch.object(fixture, 'native_process_architecture', return_value='arm64' if case == 'arm-slice' else 'x86_64'),
                      patch.object(journey, 'desktop_unchanged', side_effect=ValueError('changed') if case == 'changed-birth' else None),
                      patch.object(journey, 'desktop_alive', return_value=True),
                      patch.object(journey, 'desktop_inventory'), patch.object(journey, 'run') as run,
                      patch.object(fixture, 'native_window_counts', return_value=windows) as observed,
                      patch.object(fixture.time, 'monotonic', side_effect=lambda: clock.now),
                      patch.object(fixture.time, 'sleep', side_effect=sleep)):
                    if case == 'visible': journey.desktop_execution(startup_only=True)
                    else:
                        with self.assertRaises(TimeoutError if case in ('hidden', 'unavailable') else ValueError):
                            journey.desktop_execution(startup_only=True)
                    run.assert_not_called(); opened.assert_called_once_with(30)
                    executable_launch.assert_not_called()
                    self.assertIsNone(journey.desktop)
                if case == 'visible':
                    observed.assert_called_once_with([123], [], 30.0)
                    result = journey.report['desktopExecution']
                    self.assertEqual(result['architecture'], 'x86_64')
                    self.assertEqual(result['onScreenWindowCount'], 1)
                    for name in ('foregroundTested', 'authenticated', 'modelTestedInNativeWindow', 'savePanelTested', 'inAppUpdateTested'):
                        self.assertIs(result[name], False)
                else:
                    self.assertNotIn('desktopExecution', journey.report)
                if case in ('hidden', 'unavailable'): self.assertEqual(clock.now, 30.0)
                if case in ('visible', 'hidden', 'unavailable', 'truncated'):
                    unavailable = case in ('unavailable', 'truncated')
                    self.assertEqual(journey.report['desktopWindowObservation'], {
                        'windowListAvailable': case != 'unavailable',
                        'windowListTruncated': case == 'truncated',
                        'windowCount': None if unavailable else 3,
                        'onScreenWindowCount': None if unavailable else int(case == 'visible')})

    def test_normal_quit_refusal_or_timeout_is_distinct_from_forced_cleanup(self):
        for outcome in ('normal', 'refused', 'timeout', 'invalid', 'changed'):
            with self.subTest(outcome=outcome), tempfile.TemporaryDirectory() as temporary:
                journey = self.journey(Path(temporary).resolve()); alive = SimpleNamespace(value=True)
                journey.desktop_app = journey.private / 'Amplifier.app'
                journey.desktop_identity = self.identity(journey)
                def wait(timeout):
                    self.assertEqual(timeout, 15)
                    if outcome == 'timeout': raise subprocess.TimeoutExpired('owned-app', 15)
                    alive.value = False
                def force(): alive.value = False
                response = {'requested': outcome != 'refused'} if outcome != 'invalid' else {'requested': 1}
                with (patch.object(journey, 'desktop_unchanged', side_effect=ValueError('PRIVATE') if outcome == 'changed' else None),
                      patch.object(journey, 'desktop_inventory'),
                      patch.object(journey, 'desktop_alive', side_effect=lambda: alive.value),
                      patch.object(journey, 'wait_desktop_exit', side_effect=wait),
                      patch.object(journey, 'run', return_value=SimpleNamespace(stdout=json.dumps(response))) as run,
                      patch.object(journey, 'stop_desktop', side_effect=force) as stop):
                    result = journey.quit_desktop()
                self.assertEqual(result['normalQuit'], outcome == 'normal')
                self.assertEqual(result['forcedTermination'], outcome in ('refused', 'timeout', 'invalid'))
                self.assertEqual(run.call_count, 0 if outcome == 'changed' else 1)
                self.assertEqual(stop.call_count, int(outcome in ('refused', 'timeout', 'invalid')))
                if outcome == 'normal':
                    self.assertIsNone(result['exitCode'])
                    self.assertIs(result['exitStatusAvailable'], False)
                    self.assertTrue(result['mainProcessExited'])
                if run.called:
                    run.assert_called_once_with(['/usr/bin/osascript', '-l', 'JavaScript', '-', '123', fixture.DESKTOP_BUNDLE],
                        input=fixture.DESKTOP_QUIT_JXA, timeout=10)
                self.assertNotIn('PRIVATE', json.dumps(result))

    def test_actual_process_witness_refuses_reused_birth_or_changed_console(self):
        for changed in (None, 'birth', 'console', 'exited'):
            with self.subTest(changed=changed), tempfile.TemporaryDirectory() as temporary:
                journey = self.journey(Path(temporary).resolve())
                identity = {'pid': 123, 'uid': 501, 'euid': 501, 'startedSeconds': 100,
                            'startedMicroseconds': 25, 'executable': '/synthetic/Amplifier'}
                journey.desktop_identity = identity
                observed = dict(identity, startedMicroseconds=26) if changed == 'birth' else identity
                with (patch.object(fixture, 'native_process_identity', return_value=observed),
                      patch.object(journey, 'desktop_rows', return_value=[] if changed == 'exited'
                          else [(123, 1, identity['executable'])]),
                      patch.object(fixture.os, 'getuid', return_value=501),
                      patch.object(fixture.os, 'geteuid', return_value=501),
                      patch.object(Path, 'stat', return_value=SimpleNamespace(st_uid=502 if changed == 'console' else 501))):
                    if changed:
                        with self.assertRaises(ValueError): journey.desktop_unchanged()
                    else:
                        journey.desktop_unchanged()

    def test_owned_path_cleanup_refuses_replacement_foreign_mode_and_symlink_roots(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve(); owner = root / 'owned'; owner.mkdir(mode=0o700)
            outside = root / 'outside'; outside.write_text('preserve')
            (owner / 'file').write_text('owned')
            (owner / 'link').symlink_to(outside)
            fixture.remove_owned_path(owner, fixture.owned_path_identity(owner))
            self.assertFalse(owner.exists()); self.assertEqual(outside.read_text(), 'preserve')
            for case in ('replacement', 'root-link', 'foreign-owner', 'writable', 'hardlink'):
                path = root / case; path.write_text('preserve')
                identity = fixture.owned_path_identity(path)
                if case == 'replacement':
                    path.rename(root / 'old-inode'); path.write_text('new owned file')
                elif case == 'root-link':
                    path.unlink(); path.symlink_to(outside)
                elif case == 'writable': path.chmod(0o666)
                elif case == 'hardlink': os.link(path, root / 'other-link')
                with patch.object(fixture.os, 'getuid', return_value=os.getuid() + 1 if case == 'foreign-owner' else os.getuid()):
                    with self.assertRaises(ValueError): fixture.remove_owned_path(path, identity)
                self.assertTrue(os.path.lexists(path))

    def test_cleanup_binds_full_open_parent_identity_not_only_inode(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary).resolve() / 'owned'; path.write_text('preserve')
            identity = fixture.owned_path_identity(path)
            parent = path.parent.lstat()
            for field, value in (('st_dev', parent.st_dev + 1), ('st_uid', parent.st_uid + 1),
                                 ('st_mode', fixture.stat.S_IFREG | 0o600)):
                opened = SimpleNamespace(**{name: getattr(parent, name) for name in
                    ('st_dev', 'st_ino', 'st_uid', 'st_mode')})
                setattr(opened, field, value)
                with self.subTest(field=field), patch.object(fixture.os, 'fstat', return_value=opened):
                    with self.assertRaisesRegex(ValueError, 'parent changed'):
                        fixture.remove_owned_path(path, identity)
                self.assertEqual(path.read_text(), 'preserve')

    def test_process_inventory_keeps_long_executable_spelling(self):
        journey = fixture.Journey.__new__(fixture.Journey); journey.desktop_app = None
        executable = '/synthetic/' + 'long-folder/' * 30 + 'Amplifier.app/Contents/MacOS/Amplifier'
        with patch.object(journey, 'run', return_value=SimpleNamespace(
                stdout=f'123 1 {os.getuid()} {executable}\n')) as run:
            self.assertEqual(journey.desktop_rows(), [(123, 1, executable)])
        run.assert_called_once_with(['/bin/ps', '-ww', '-axo', 'pid=,ppid=,uid=,comm='], timeout=10)

    def test_preference_cleanup_refreshes_other_process_writes_before_removing_own_domain(self):
        cf = unittest.mock.MagicMock(); events = []
        pointer = SimpleNamespace(in_dll=lambda library, name: name)
        cf.CFStringCreateWithCString.side_effect = lambda allocator, text, encoding: text
        cf.CFPreferencesCopyKeyList.side_effect = lambda *args: events.append('read') or (b'keys' if len(events) == 2 else None)
        cf.CFPreferencesCopyAppValue.return_value = None
        cf.CFPreferencesSynchronize.side_effect = lambda *args: events.append('synchronize') or True
        cf.CFPreferencesSetMultiple.side_effect = lambda *args: events.append('clear')
        with patch.object(fixture.ctypes, 'CDLL', return_value=cf), patch.object(fixture.ctypes, 'c_void_p', pointer):
            self.assertTrue(fixture.desktop_preferences(clear=True))
        self.assertEqual(events, ['synchronize', 'read', 'clear', 'synchronize', 'read'])
        cf.CFPreferencesSetMultiple.assert_called_once_with(None, b'keys', fixture.DESKTOP_BUNDLE.encode(),
            'kCFPreferencesCurrentUser', 'kCFPreferencesAnyHost')

    def test_unconfirmed_helpers_preserve_profiles_and_forced_cleanup_never_qualifies(self):
        for mode in ('normal', 'forced', 'unknown-helper', 'changed-parent'):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary).resolve(); journey = self.journey(root)
                profile = root / 'new-profile'; profile.mkdir(mode=0o700)
                journey.desktop_app = journey.private / 'Amplifier.app'; journey.desktop_app.mkdir()
                journey.desktop_profile_admitted = True; journey.report['ok'] = True
                if mode == 'changed-parent':
                    device, inode, uid, kind = journey.desktop_parent_identities[root]
                    journey.desktop_parent_identities[root] = (device, inode + 1, uid, kind)
                quit_result = {'normalQuit': mode != 'forced', 'forcedTermination': mode == 'forced',
                               'mainProcessExited': True}
                with (patch.object(journey, 'quit_desktop', return_value=quit_result),
                      patch.object(journey, 'desktop_inventory', return_value=set(),
                          side_effect=ValueError('PRIVATE-UNKNOWN') if mode == 'unknown-helper' else None),
                      patch.object(journey, 'desktop_profile_paths', return_value=[profile]),
                      patch.object(journey, 'desktop_absent_hosts', return_value=True),
                      patch.object(fixture, 'desktop_preferences', return_value=True) as preferences,
                      patch.object(journey, 'state') as state, patch.object(journey, 'run') as run):
                    journey.finish_desktop_only()
                self.assertEqual(journey.report['ok'], mode == 'normal')
                preserved = mode in ('unknown-helper', 'changed-parent')
                self.assertEqual(profile.exists(), preserved)
                self.assertEqual(journey.private.exists(), preserved)
                if preserved: preferences.assert_not_called()
                state.assert_not_called(); run.assert_not_called()
                self.assertFalse(journey.report['cleanup']['serviceActionAttempted'])
                self.assertFalse(journey.report['cleanup']['trustActionAttempted'])
                self.assertNotIn('PRIVATE', (journey.output / 'result.json').read_text())

    def test_original_transport_cleanup_requires_its_bound_digest(self):
        for changed in (False, True):
            with self.subTest(changed=changed), tempfile.TemporaryDirectory() as temporary:
                journey = self.journey(Path(temporary).resolve()); journey.desktop_profile_admitted = True
                original = journey.output / 'desktop-original'; original.mkdir(mode=0o700)
                transport = original.with_suffix('.transport.zip'); transport.write_bytes(b'owned original transport')
                journey.report = {'ok': True, 'desktopOriginal': {'proof': {'transportSha256': fixture.common.sha(transport)}}}
                if changed: transport.write_bytes(b'changed transport')
                with (patch.object(journey, 'quit_desktop', return_value={'normalQuit': True, 'forcedTermination': False,
                          'mainProcessExited': True}),
                      patch.object(journey, 'desktop_inventory', return_value=set()),
                      patch.object(journey, 'desktop_profile_paths', return_value=[]),
                      patch.object(journey, 'desktop_absent_hosts', return_value=True),
                      patch.object(fixture, 'desktop_preferences', return_value=True)):
                    journey.finish_desktop_only()
                self.assertEqual(journey.report['ok'], not changed)
                self.assertEqual(transport.exists(), changed)
                self.assertEqual(original.exists(), changed)
                self.assertEqual(journey.report['cleanup']['stagedFilesRemoved'], not changed)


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
                clock = SimpleNamespace(now=100.0)
                offers = []
                def wait_button(name, *, title, seconds):
                    offers.append((name, title, seconds))
                    clock.now += 120.0
                    return {'pid': 123}
                patches = (patch.object(Path, 'home', return_value=home), patch.object(Path, 'stat', stat),
                      patch.object(fixture, 'CHROME', chrome), patch.object(fixture, 'INSTALLED', base / 'installer'),
                      patch.object(fixture, 'INSTALLED_DESKTOP', base / 'desktop'),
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
                      patch.object(journey, 'wait_button', side_effect=wait_button),
                      patch.object(fixture.time, 'monotonic', side_effect=lambda: clock.now),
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
                self.assertEqual(offers, [
                    ('Install Amplifier', 'Install Amplifier for ' + fixture.pwd.getpwuid(os.getuid()).pw_name, 1800.0),
                    ('Done', 'Amplifier is ready', 1680.0)])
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
            run.assert_called_once_with(['/bin/ps', '-p', '123', '-o', 'comm='], timeout=60)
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


class FirstConfirmationObservationTests(unittest.TestCase):
    def desktop_original(self):
        return json.dumps({'runId': 123, 'attempt': 1, 'artifactId': 456,
            'source': 'a' * 40, 'version': '0.1.17', 'build': 18, 'sha256': 'b' * 64})

    def journey(self, root):
        home = root / 'home'; home.mkdir()
        private = home / 'Library/Caches/AmplifierOnlineQualification' / ('a' * 32)
        private.mkdir(parents=True, mode=0o700)
        output = root / 'result'; output.mkdir()
        journey = fixture.Journey.__new__(fixture.Journey)
        journey.args = SimpleNamespace(observe_first_confirmation=True,
            target='darwin-x86_64', expected_version='1.2.3', expected_source='a' * 40,
            qualification_source='b' * 40, state_owner=root, native_source='c' * 40,
            candidate_run=42, candidate_attempt=1)
        journey.root = home / 'Library/Application Support/Amplifier'
        journey.private = private; journey.output = output
        journey.connection = private / 'connection.json'
        journey.report = {'ok': False}; journey.phase = 'preflight'
        journey.installer = None; journey.desktop = None; journey.desktop_app = None
        journey.initialized = False; journey.installation_started = False
        journey.registration_sha256 = None
        return journey, home

    def test_no_key_path_verifies_only_selected_originals_before_passive_observation(self):
        cases = [(None, 'observed'), (None, 'timeout')] + [
            (self.desktop_original(), outcome) for outcome in
            ('observed', 'timeout', 'desktop-refused', 'missing-browser')]
        for desktop, outcome in cases:
            with self.subTest(desktop=bool(desktop), outcome=outcome), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary).resolve(); journey, home = self.journey(root)
                journey.args.desktop_original = desktop
                package = root / 'original.pkg'
                chrome = root / 'browser'
                if desktop and outcome != 'missing-browser':
                    chrome.write_bytes(b'existing browser')
                events = []; commands = []
                desktop_proof = {'artifactId': 456, 'source': 'a' * 40}
                def acquire(*args, **kwargs):
                    events.append(kwargs['name'])
                    return desktop_proof if kwargs['name'] == 'Amplifier-macOS-signed' else {'artifactId': 42}
                acquisition = unittest.mock.Mock(side_effect=acquire)
                handoff = SimpleNamespace(Github=lambda: SimpleNamespace(artifact=acquisition))
                package_owner = SimpleNamespace(shared_module=lambda *args: handoff)
                installer = SimpleNamespace(poll=lambda: None)
                original_stat = Path.stat
                def stat(path, *args, **kwargs):
                    if str(path) == '/dev/console':
                        return SimpleNamespace(st_uid=os.getuid())
                    return original_stat(path, *args, **kwargs)
                def check_desktop(*args):
                    if outcome == 'desktop-refused':
                        raise fixture.Refusal('The selected desktop was refused')
                    return root / 'retained-desktop.zip'
                def run(command, **kwargs):
                    commands.append(command)
                    if command[0] == '/usr/bin/ditto':
                        executable = Path(command[-1]) / 'Amplifier.app/Contents/MacOS/Amplifier'
                        executable.parent.mkdir(parents=True)
                        executable.write_bytes(b'synthetic signed executable')
                    return SimpleNamespace(stdout='arm64 x86_64' if command[0] == 'lipo' else '', returncode=0)
                def launch(*args, **kwargs):
                    if desktop:
                        self.assertTrue(journey.report['desktopOriginal']['signatureStapleGatekeeper'])
                    self.assertEqual(commands[-3:], [['pkgutil', '--check-signature', package],
                        ['xcrun', 'stapler', 'validate', package],
                        ['spctl', '--assess', '--type', 'install', '--verbose=2', package]])
                    events.append('installer-launched')
                    return installer
                def observe():
                    self.assertEqual(events[-1], 'installer-launched')
                    events.append('passive-observation')
                    if outcome == 'timeout':
                        raise TimeoutError('The original confirmation remained unavailable')
                observed = unittest.mock.Mock(side_effect=observe)
                with ExitStack() as stack:
                    for context in (
                        patch.object(Path, 'home', return_value=home), patch.object(Path, 'stat', stat),
                        patch.object(fixture, 'CHROME', chrome),
                        patch.object(fixture, 'INSTALLED', root / 'absent-installer'),
                        patch.object(fixture, 'INSTALLED_DESKTOP', root / 'absent-desktop'),
                        patch.object(fixture.platform, 'machine', return_value='x86_64'),
                        patch.object(fixture.platform, 'mac_ver', return_value=('26.2', (), '')),
                        patch.object(fixture, 'intel_host'), patch.object(fixture.common, 'hosted_guard'),
                        patch.object(fixture.common, 'preflight_state_owner'),
                        patch.object(fixture.common, 'module', return_value=package_owner),
                        patch.object(fixture, 'check_candidate', return_value=({'asset': {}}, package)),
                        patch.object(fixture.subprocess, 'Popen', side_effect=launch),
                        patch.object(journey, 'run', side_effect=run),
                        patch.object(journey, 'observe_first_confirmation', observed),
                    ):
                        stack.enter_context(context)
                    prepare = stack.enter_context(patch.object(journey, 'prepare_desktop', wraps=journey.prepare_desktop))
                    validate = stack.enter_context(patch.object(fixture, 'check_desktop', side_effect=check_desktop))
                    prohibited = {name: stack.enter_context(patch.object(journey, name)) for name in (
                        'desktop_execution', 'wait_button', 'window',
                        'state', 'trust_receipt', 'browser')}
                    if outcome == 'timeout':
                        with self.assertRaises(TimeoutError):
                            journey.execute('')
                    elif outcome in ('desktop-refused', 'missing-browser'):
                        with self.assertRaises(fixture.Refusal):
                            journey.execute('')
                    else:
                        journey.execute('')
                    if outcome == 'missing-browser':
                        acquisition.assert_not_called(); prepare.assert_not_called()
                        journey.run.assert_not_called()
                    else:
                        self.assertEqual(acquisition.call_args_list[0], unittest.mock.call(fixture.REPOSITORY,
                            {'runId': '42', 'attempt': 1, 'source': 'c' * 40},
                            workflows=['online-installer-candidate.yml'], name='amplifier-online-installer-macos',
                            destination=journey.output / 'original'))
                        self.assertEqual(acquisition.call_count, 2 if desktop else 1)
                        if desktop:
                            prepare.assert_called_once_with(handoff)
                            acquisition.assert_called_with(fixture.REPOSITORY,
                                {'runId': '123', 'attempt': 1, 'source': 'a' * 40},
                                workflows=['release.yml'], name='Amplifier-macOS-signed',
                                destination=journey.output / 'desktop-original')
                            validate.assert_called_once_with(journey.output / 'desktop-original', desktop_proof,
                                json.loads(desktop), '26.2')
                        else:
                            prepare.assert_not_called(); validate.assert_not_called()
                    if outcome in ('desktop-refused', 'missing-browser'):
                        observed.assert_not_called(); fixture.subprocess.Popen.assert_not_called()
                    else:
                        observed.assert_called_once_with()
                        fixture.subprocess.Popen.assert_called_once_with(
                            ['sudo', '-n', '/usr/sbin/installer', '-pkg', str(package), '-target', '/'],
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                        if desktop:
                            self.assertEqual([command[0] for command in commands[1:-3]],
                                             ['/usr/bin/ditto', 'codesign', 'xcrun', 'spctl', 'lipo'])
                            self.assertEqual(journey.report['desktopOriginal']['proof'], desktop_proof)
                    for operation in prohibited.values():
                        operation.assert_not_called()
                self.assertFalse(journey.report['ok'])
                self.assertFalse(journey.connection.exists())
                self.assertFalse((journey.output / 'private-cleanup.json').exists())
                self.assertEqual(journey.installation_started, outcome in ('observed', 'timeout'))
                self.assertIsNone(journey.desktop)

    def test_observation_cleanup_never_claims_or_performs_service_trust_or_model_cleanup(self):
        for desktop, exit_code in ((None, None), (None, 7), (self.desktop_original(), None), (self.desktop_original(), 7)):
            with self.subTest(desktop=bool(desktop), exit_code=exit_code), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary).resolve(); journey, home = self.journey(root)
                journey.args.desktop_original = desktop
                journey.installer = SimpleNamespace(poll=lambda: exit_code)
                if desktop:
                    journey.desktop_app = journey.private / 'desktop/Amplifier.app'
                    journey.desktop_app.mkdir(parents=True)
                # Even contradictory later-stage flags cannot admit ordinary
                # cleanup effects in the explicitly observation-only mode.
                journey.initialized = True; journey.installation_started = True
                journey.root.mkdir(parents=True)
                (journey.root / 'consumer-installation.json').write_text('{}')
                journey.report['failure'] = {'phase': 'native-package-install', 'errorType': 'TimeoutError'}
                with (patch.object(journey, 'state') as state,
                      patch.object(journey, 'run') as run,
                      patch.object(journey, 'stop_desktop') as stop_desktop,
                      patch.object(journey, 'trust_receipt') as trust,
                      patch.dict(os.environ, {'RUNNER_TEMP': temporary})):
                    journey.finish()
                state.assert_not_called(); run.assert_not_called(); trust.assert_not_called()
                stop_desktop.assert_not_called()
                self.assertFalse(journey.report['ok'])
                self.assertEqual(journey.report['failure']['errorType'], 'TimeoutError')
                cleanup = journey.report['cleanup']
                self.assertEqual(cleanup['installerStillRunning'], exit_code is None)
                self.assertFalse(cleanup['serviceRemoved'])
                self.assertFalse(cleanup['trustRemoved'])
                self.assertFalse(cleanup['guestDisposalObservedByThisProcess'])
                self.assertFalse(journey.connection.exists())
                self.assertIn('not observed', cleanup['remainingFiles'])
                self.assertNotIn('desktopMainProcessExited', cleanup)
                if desktop:
                    self.assertTrue(journey.desktop_app.exists())
                    self.assertIn('execution not attempted', cleanup['desktopCleanup'])
                    self.assertIn('removal unobserved', cleanup['desktopCleanup'])
                else:
                    self.assertNotIn('desktopCleanup', cleanup)

    def test_optional_desktop_report_describes_preflight_without_execution(self):
        for desktop in (None, self.desktop_original()):
            with self.subTest(desktop=bool(desktop)):
                args = SimpleNamespace(observe_first_confirmation=True, desktop_original=desktop,
                    output=Path('/synthetic/result'), target='darwin-x86_64')
                with (patch.object(fixture.common, 'hosted_guard'), patch.object(fixture, 'intel_host'),
                      patch.object(fixture.sys, 'platform', 'darwin'),
                      patch.object(fixture.os, 'getuid', return_value=501),
                      patch.object(fixture.pwd, 'getpwuid', return_value=SimpleNamespace(
                          pw_name='runner', pw_dir='/Users/runner')),
                      patch.object(Path, 'home', return_value=Path('/Users/runner')),
                      patch.object(Path, 'stat', return_value=SimpleNamespace(st_uid=501)),
                      patch.object(Path, 'mkdir'),
                      patch.dict(os.environ, {'RUNNER_TEMP': '/synthetic'})):
                    journey = fixture.Journey(args)
                self.assertFalse(journey.report['ok'])
                self.assertTrue(journey.report['observationOnly'])
                self.assertEqual(journey.report['desktopScope'],
                    'Retained signed desktop preflight only; no desktop execution' if desktop else
                    'Not acquired or executed in first-confirmation observation')
                self.assertIsNone(journey.desktop)

    def observation(self, *, installer_exit=None):
        journey = fixture.Journey.__new__(fixture.Journey)
        journey.report = {'ok': False}; journey.phase = 'native-package-install'
        journey.installer = SimpleNamespace(poll=lambda: installer_exit)
        journey.args = SimpleNamespace(observe_first_confirmation=True)
        return journey

    def test_clean_zero_windows_keeps_original_timeout_and_one_passive_snapshot(self):
        journey = self.observation(); clock = SimpleNamespace(now=0.0); samples = []
        def sleep(seconds):
            self.assertGreaterEqual(seconds, 0)
            clock.now += seconds
        private = 'PRIVATE-WINDOW-CONTENT-MUST-NOT-BE-RETAINED'
        view = {'present': False, 'pid': 123, 'windowCount': 0,
                'windowSummaries': [], 'texts': [private]}
        with (patch.object(fixture.time, 'monotonic', side_effect=lambda: clock.now),
              patch.object(fixture.time, 'sleep', side_effect=sleep),
              patch.object(journey, 'window', return_value=view) as window,
              patch.object(journey, 'sample_installer_wait', side_effect=lambda deadline: samples.append((clock.now, deadline))),
              patch.object(journey, 'first_confirmation_snapshot', return_value={'available': True}) as snapshot):
            with self.assertRaises(TimeoutError):
                journey.observe_first_confirmation()
        self.assertEqual(clock.now, 90.0)
        snapshot.assert_called_once()
        self.assertEqual(snapshot.call_args.args, (90.0,))
        self.assertEqual(samples, [(80.0, 90.0)])
        self.assertGreater(window.call_count, 0)
        for call in window.call_args_list:
            self.assertEqual(call.args[0] if call.args else call.kwargs.get('action', 'inspect'), 'inspect')
            self.assertEqual(call.kwargs['deadline'], 90.0)
        self.assertNotIn(private, json.dumps(journey.report))
        self.assertFalse(journey.report['ok'])

    def test_original_exit_or_reader_failure_is_not_replaced_by_diagnostic_success(self):
        for original_exit in (7, None):
            with self.subTest(original_exit=original_exit):
                journey = self.observation(installer_exit=original_exit)
                original = fixture.Refusal('The original native reader failed')
                with (patch.object(fixture.time, 'monotonic', return_value=0.0),
                      patch.object(journey, 'window', side_effect=original) as window,
                      patch.object(journey, 'first_confirmation_snapshot', return_value={'available': True}) as snapshot):
                    with self.assertRaises(fixture.Refusal) as caught:
                        journey.observe_first_confirmation()
                snapshot.assert_called_once()
                if original_exit is None:
                    self.assertIs(caught.exception, original)
                else:
                    window.assert_not_called()
                self.assertFalse(journey.report['ok'])

    def test_observed_confirmation_stops_before_activation_or_continue(self):
        journey = self.observation()
        title = 'Install Amplifier for runner'
        view = {'present': True, 'pid': 123, 'texts': [title, 'PRIVATE-EXTRA-TEXT'],
                'buttons': [{'name': 'Install Amplifier', 'enabled': True}]}
        with (patch.object(fixture.time, 'monotonic', return_value=0),
              patch.object(fixture.pwd, 'getpwuid', return_value=SimpleNamespace(pw_name='runner')),
              patch.object(journey, 'window', return_value=view) as window,
              patch.object(journey, 'sample_installer_wait') as sample,
              patch.object(journey, 'first_confirmation_snapshot', return_value={'available': True}) as snapshot):
            journey.observe_first_confirmation()
        window.assert_called_once_with(button='Install Amplifier', title=title, deadline=90)
        snapshot.assert_called_once_with(90)
        sample.assert_not_called()
        self.assertTrue(journey.report['firstConfirmationObserved'])
        self.assertFalse(journey.report['ok'])
        self.assertNotIn(title, json.dumps(journey.report))
        self.assertNotIn('PRIVATE-EXTRA-TEXT', json.dumps(journey.report))

    def test_one_passive_sample_preserves_late_confirmation_before_original_deadline(self):
        journey = self.observation(); clock = SimpleNamespace(now=0.0); samples = []
        title = 'Install Amplifier for runner'
        def sleep(seconds):
            self.assertLessEqual(seconds, 90.0 - clock.now)
            clock.now += seconds
        def window(**kwargs):
            self.assertEqual(kwargs, {'button': 'Install Amplifier', 'title': title, 'deadline': 90.0})
            return {'present': clock.now >= 85.0, 'pid': 123, 'texts': [title],
                    'buttons': [{'name': 'Install Amplifier', 'enabled': True}]}
        def sample(deadline):
            samples.append((clock.now, deadline))
            clock.now += 1.0
        with (patch.object(fixture.time, 'monotonic', side_effect=lambda: clock.now),
              patch.object(fixture.time, 'sleep', side_effect=sleep),
              patch.object(fixture.pwd, 'getpwuid', return_value=SimpleNamespace(pw_name='runner')),
              patch.object(journey, 'window', side_effect=window),
              patch.object(journey, 'sample_installer_wait', side_effect=sample),
              patch.object(journey, 'first_confirmation_snapshot', return_value={}) as snapshot):
            journey.observe_first_confirmation()
        self.assertEqual(samples, [(80.0, 90.0)])
        snapshot.assert_called_once_with(90.0)
        self.assertEqual(clock.now, 85.0)
        self.assertTrue(journey.report['firstConfirmationObserved'])
        self.assertFalse(journey.report['ok'])

    def test_window_clamps_each_subprocess_to_remaining_deadline(self):
        for action in ('inspect', 'click'):
            for started, elapsed, completes in ((88.0, 0.75, True), (90.0, 0.75, False), (88.0, 2.0, False)):
                with self.subTest(action=action, started=started, elapsed=elapsed):
                    journey = self.observation(); clock = SimpleNamespace(now=started)
                    calls = []
                    view = {'present': False, 'pid': 123}
                    def run(command, **kwargs):
                        self.assertGreater(kwargs['timeout'], 0)
                        self.assertLessEqual(kwargs['timeout'], 90.0 - clock.now)
                        calls.append((command, kwargs['timeout']))
                        is_script = command[0] == '/usr/bin/osascript'
                        self.assertEqual(is_script, (len(calls) == 1) == (action == 'inspect'))
                        if len(calls) == 1:
                            clock.now += elapsed
                        if is_script:
                            self.assertEqual(command[:4], ['/usr/bin/osascript', '-l', 'JavaScript', '-'])
                            return SimpleNamespace(stdout=json.dumps(view))
                        self.assertEqual(command, ['/bin/ps', '-p', '123', '-o', 'comm='])
                        return SimpleNamespace(stdout=str(fixture.EXECUTABLE) + '\n')
                    with (patch.object(fixture.time, 'monotonic', side_effect=lambda: clock.now),
                          patch.object(journey, 'run', side_effect=run)):
                        if completes:
                            self.assertEqual(journey.window(action, pid=123, deadline=90), view)
                        else:
                            with self.assertRaises(TimeoutError):
                                journey.window(action, pid=123, deadline=90)
                    self.assertEqual([timeout for _, timeout in calls],
                                     [2.0, 1.25] if completes else ([] if started == 90 else [2.0]))

    def test_snapshot_error_does_not_mask_original_reader_failure_or_retain_its_message(self):
        journey = self.observation()
        original = fixture.Refusal('The original native reader failed')
        private = 'PRIVATE-DIAGNOSTIC-CONTENT'
        with (patch.object(fixture.time, 'monotonic', return_value=0.0),
              patch.object(journey, 'window', side_effect=original),
              patch.object(journey, 'first_confirmation_snapshot', side_effect=RuntimeError(private))):
            with self.assertRaises(fixture.Refusal) as caught:
                journey.observe_first_confirmation()
        self.assertIs(caught.exception, original)
        self.assertNotIn(private, json.dumps(journey.report))

    def test_workflow_opt_in_has_no_api_secret_and_keeps_normal_qualification_separate(self):
        workflow = (Path(fixture.__file__).parent.parent / '.github/workflows/online-installer-native.yml').read_text()
        blocks = workflow.split('      - name:')
        diagnostic = [block for block in blocks if '--observe-first-confirmation' in block]
        self.assertEqual(len(diagnostic), 1)
        self.assertIn('if: ${{ inputs.observe_first_confirmation }}', diagnostic[0])
        self.assertNotIn('secrets.', diagnostic[0])
        self.assertNotIn('CONSUMER_QUALIFICATION_OPENAI_API_KEY', diagnostic[0])
        self.assertIn('--desktop-original "$DESKTOP_ORIGINAL"', diagnostic[0])
        self.assertIn('DESKTOP_ORIGINAL: ${{ inputs.desktop_original }}', workflow)
        desktop = re.search(r'^      desktop_original:\n((?:        .*\n)+)', workflow, re.MULTILINE).group(1)
        self.assertIn('required: false', desktop)
        self.assertIn('type: string', desktop)
        normal = [block for block in blocks if 'CONSUMER_QUALIFICATION_OPENAI_API_KEY:' in block]
        self.assertEqual(len(normal), 1)
        self.assertIn('if: ${{ !inputs.observe_first_confirmation && !inputs.desktop_only }}', normal[0])
        self.assertIn('--desktop-original', normal[0])
        self.assertNotIn('secrets.', workflow.split('    steps:', 1)[0])
        mode = re.search(r'^      observe_first_confirmation:\n((?:        .*\n)+)', workflow, re.MULTILINE).group(1)
        self.assertIn('default: false', mode)
        self.assertIn('type: boolean', mode)

    def observation_arguments(self, desktop=None):
        return ['qualify_online_installer.py', '--observe-first-confirmation',
            '--candidate-run', '42', '--candidate-attempt', '1', '--artifact', '43',
            '--native-source', 'a' * 40, '--bootstrap-source', 'b' * 40,
            '--bootstrap-sha256', 'c' * 64, '--qualification-source', 'd' * 40,
            '--expected-version', '1.2.3', '--expected-source', 'd' * 40,
            '--target', 'darwin-x86_64', '--state-owner', '/synthetic/state-owner',
            '--output', '/synthetic/output'] + ([] if desktop is None else ['--desktop-original', desktop])

    def test_supplied_desktop_selection_is_refused_before_journey_resources(self):
        selected = json.loads(self.desktop_original())
        for desktop in ('{', '{}', '[]', 'x' * 1025,
                        json.dumps(dict(selected, attempt=True)), json.dumps(dict(selected, extra='unbound'))):
            with (self.subTest(desktop=desktop),
                  patch.object(fixture.sys, 'argv', self.observation_arguments(desktop)),
                  patch.dict(os.environ, {'CONSUMER_QUALIFICATION_OPENAI_API_KEY': ''}),
                  patch.object(fixture, 'Journey') as journey):
                with self.assertRaises(ValueError):
                    fixture.main()
                journey.assert_not_called()

    def test_optional_desktop_selection_keeps_main_keyless_and_observation_unsuccessful(self):
        for desktop in (None, '', self.desktop_original()):
            with self.subTest(desktop=bool(desktop)):
                journey = unittest.mock.Mock(report={'ok': False})
                def construct(args):
                    self.assertEqual(args.desktop_original, desktop)
                    if desktop:
                        selection.assert_called_once_with(desktop)
                    else:
                        selection.assert_not_called()
                    return journey
                with (patch.object(fixture.sys, 'argv', self.observation_arguments(desktop)),
                      patch.dict(os.environ, {'CONSUMER_QUALIFICATION_OPENAI_API_KEY': ''}),
                      patch.object(fixture, 'desktop_selection', wraps=fixture.desktop_selection) as selection,
                      patch.object(fixture, 'Journey', side_effect=construct) as constructor,
                      patch('builtins.print')):
                    self.assertEqual(fixture.main(), 1)
                constructor.assert_called_once()
                journey.execute.assert_called_once_with('')
                journey.finish.assert_called_once_with()

    def test_accidental_api_key_is_refused_before_any_owned_resource(self):
        for desktop in (None, self.desktop_original()):
            with (self.subTest(desktop=bool(desktop)),
                  patch.object(fixture.sys, 'argv', self.observation_arguments(desktop)),
                  patch.dict(os.environ, {'CONSUMER_QUALIFICATION_OPENAI_API_KEY': 'PRIVATE-SENTINEL'}),
                  patch.object(fixture, 'Journey') as journey):
                with self.assertRaises(fixture.Refusal) as refused:
                    fixture.main()
                journey.assert_not_called()
                self.assertNotIn('PRIVATE-SENTINEL', str(refused.exception))

    def test_launch_observer_distinguishes_zero_windows_from_unavailable_data_without_content(self):
        node = shutil.which('node'); self.assertIsNotNone(node)
        for outcome in ('zero', 'code', 'unknown'):
            with self.subTest(outcome=outcome):
                harness = r'''
const outcome = process.argv[1];
global.ObjC = {import:()=>{ if (outcome === 'unknown') throw Error('PRIVATE-AX-DETAIL'); }};
global.$ = {AXIsProcessTrusted:()=>false};
const app = {unixId:()=>123, windows:()=>{
  if (outcome === 'code') throw {errorNumber:-25211, message:'PRIVATE-WINDOW-DETAIL'};
  if (outcome === 'unknown') throw Error('PRIVATE-WINDOW-DETAIL');
  return [];
}};
Object.defineProperty(app, 'frontmost', {get:()=>{throw Error('Unexpected activation read');},
  set:()=>{throw Error('Unexpected activation');}});
function Application() {return {UIElementsEnabled:()=>false,
  applicationProcesses:{whose:()=>()=>[app]}};}
''' + fixture.LAUNCH_OBSERVER + r'''
console.log(run(['com.microsoft.amplifier.online-installer']));
'''
                process = subprocess.run([node, '-e', harness, outcome],
                    capture_output=True, text=True, check=True, timeout=10)
                observed = fixture.observer_result(json.loads(process.stdout))
                self.assertNotIn('PRIVATE-', json.dumps(observed))
                self.assertFalse(observed['uiElementsEnabled'])
                self.assertEqual(observed['matchingProcessCount'], 1)
                row = observed['processes'][0]
                self.assertEqual(row['pid'], 123)
                if outcome == 'zero':
                    self.assertEqual(row['windowCount'], 0)
                    self.assertNotIn('windowError', row)
                else:
                    self.assertNotIn('windowCount', row)
                    self.assertEqual(row['windowError'], -25211 if outcome == 'code' else None)
                if outcome == 'unknown':
                    self.assertNotIn('axTrusted', observed)
                    self.assertIsNone(observed['axTrustError'])
                else:
                    self.assertIs(observed['axTrusted'], False)

    def test_observer_projection_retains_only_closed_typed_fields(self):
        observed = fixture.observer_result({'axTrusted': False, 'uiElementsEnabled': True,
            'processQueryError': None, 'matchingProcessCount': 1,
            'privatePath': 'PRIVATE-PATH', 'title': 'PRIVATE-TITLE',
            'processes': [{'pid': 123, 'windowError': None, 'text': 'PRIVATE-CONTENT'}]})
        self.assertEqual(observed, {'axTrusted': False, 'uiElementsEnabled': True,
            'processQueryError': None, 'matchingProcessCount': 1,
            'processes': [{'pid': 123, 'windowError': None}]})
        for invalid in ({'processes': [{}] * 9}, {'matchingProcessCount': True},
                        {'matchingProcessCount': -1}, {'axTrustError': 'PRIVATE-DETAIL'},
                        {'processes': [{'pid': 0}]}, {'processes': [{'windowCount': False}]},
                        {'processes': [{'windowError': 2 ** 31}]}, {'processes': ['PRIVATE']}):
            with self.subTest(invalid=invalid), self.assertRaises(fixture.Refusal):
                fixture.observer_result(invalid)

    def test_process_filter_and_role_never_retain_foreign_commands_or_arguments(self):
        executable = str(fixture.EXECUTABLE)
        inventory = ('99 501 501 1 /private/foreign-person/app\n'
                     f'100 0 0 1 {executable}\n101 501 501 100 {executable}\n')
        self.assertEqual(fixture.installer_processes(inventory), [
            {'pid': 100, 'uid': 0, 'euid': 0, 'parentPID': 1},
            {'pid': 101, 'uid': 501, 'euid': 501, 'parentPID': 100}])
        for role in ('install', 'user-install'):
            self.assertEqual(fixture.installer_role(executable + ' ' + role), role)
            self.assertEqual(fixture.installer_role(executable + ' ' + role + ' --channel recommended'), role)
        for command in (executable + ' user-install --password PRIVATE',
                        executable + ' user-install --channel PRIVATE',
                        executable + '-another user-install', '/private/foreign install'):
            self.assertEqual(fixture.installer_role(command), 'unrecognized')
        with self.assertRaises(fixture.Refusal):
            fixture.installer_processes(f'100 bad 501 1 {executable}\n')
        with self.assertRaises(fixture.Refusal):
            fixture.installer_processes(''.join(f'{i} 501 501 1 {executable}\n' for i in range(1, 10)))

    def test_snapshot_direct_ax_targets_only_exact_same_user_install_process(self):
        executable = str(fixture.EXECUTABLE)
        rows = '\n'.join(f'{pid} {uid} {uid} 1 {executable}' for pid, uid in
                         [(101, 0), (102, 501), (103, 502), (104, 501)])
        commands = {101: executable + ' install', 102: executable + ' user-install',
                    103: executable + ' user-install', 104: executable + ' PRIVATE-ARGUMENT'}
        for exit_code in (0, 1):
            with self.subTest(observer_exit=exit_code):
                journey = self.observation()
                def run(command, **kwargs):
                    self.assertLessEqual(kwargs['timeout'], 100)
                    if command == ['/bin/ps', '-Aww', '-o', 'pid=,ruid=,uid=,ppid=,comm=']:
                        return SimpleNamespace(stdout=rows, returncode=0)
                    if command[0] == '/bin/ps':
                        return SimpleNamespace(stdout=commands[int(command[3])], returncode=0)
                    self.assertEqual(command, ['/usr/bin/osascript', '-l', 'JavaScript', '-', fixture.BUNDLE])
                    self.assertEqual(kwargs['input'], fixture.LAUNCH_OBSERVER)
                    return SimpleNamespace(returncode=exit_code,
                        stdout=json.dumps({'axTrusted': False, 'processes': [], 'title': 'PRIVATE-TITLE'})
                               if exit_code == 0 else 'PRIVATE-NATIVE-ERROR')
                with (patch.object(fixture.os, 'getuid', return_value=501),
                      patch.object(Path, 'stat', return_value=SimpleNamespace(st_uid=501)),
                      patch.object(fixture.time, 'monotonic', return_value=0),
                      patch.object(journey, 'run', side_effect=run),
                      patch.object(fixture, 'native_window_counts', return_value={'windowListAvailable': None}) as native):
                    snapshot = journey.first_confirmation_snapshot(100)
                native.assert_called_once_with([101, 102, 103, 104], [102], 100)
                self.assertEqual(snapshot['observerExitCode'], exit_code)
                self.assertEqual(snapshot['consoleMatchesCaller'], True)
                self.assertEqual(snapshot['processes'][0], {'pid': 101, 'role': 'install',
                    'realUidMatchesCaller': False, 'effectiveUidMatchesCaller': False, 'realUidMatchesConsole': False})
                self.assertEqual(snapshot['processes'][3]['role'], 'unrecognized')
                self.assertNotIn('PRIVATE-', json.dumps(snapshot))
                if exit_code:
                    self.assertNotIn('observer', snapshot)
                else:
                    self.assertIs(snapshot['observer']['axTrusted'], False)
                self.assertIsNone(snapshot['native']['windowListAvailable'])

    def test_direct_ax_error_is_unknown_count_and_successful_empty_array_is_zero(self):
        functions = ('CFRelease', 'CFGetTypeID', 'CFArrayGetTypeID', 'CFArrayGetCount',
            'CFArrayGetValueAtIndex', 'CFDictionaryGetValue', 'CFStringCreateWithCString',
            'CFNumberGetValue', 'CFBooleanGetValue', 'AXIsProcessTrusted',
            'AXUIElementCreateApplication', 'AXUIElementSetMessagingTimeout',
            'AXUIElementCopyAttributeValue', 'CGPreflightScreenCaptureAccess',
            'CGWindowListCopyWindowInfo')
        for status in (0, -25211):
            with self.subTest(status=status):
                native = SimpleNamespace(**{name: unittest.mock.Mock(return_value=0) for name in functions})
                native.CFGetTypeID.return_value = 1; native.CFArrayGetTypeID.return_value = 1
                native.CFStringCreateWithCString.return_value = 200
                native.AXUIElementCreateApplication.return_value = 100
                def copy_attribute(app, key, value):
                    self.assertEqual((app, key), (100, 200))
                    if status == 0:
                        value._obj.value = 400
                    return status
                native.AXUIElementCopyAttributeValue.side_effect = copy_attribute
                with (patch.object(fixture.ctypes, 'CDLL', return_value=native),
                      patch.object(fixture.time, 'monotonic', return_value=0)):
                    result = fixture.native_window_counts([123], [123], 10)
                self.assertEqual(result['directAX'][0]['status'], status)
                self.assertEqual(result['directAX'][0]['windowCount'], 0 if status == 0 else None)
                self.assertFalse(result['callerAXTrusted'])
                self.assertFalse(result['permissionRequested'])
                self.assertFalse(result['screenCapturePreflightAllowed'])
                self.assertFalse(result['windowListAvailable'])
                self.assertNotIn('windowCounts', result)
                native.CFRelease.assert_any_call(100)
                native.CFRelease.assert_any_call(200)

    def test_direct_ax_timeout_setup_failure_skips_copy_and_releases_handles(self):
        native = unittest.mock.MagicMock()
        native.CFStringCreateWithCString.return_value = 200
        native.AXUIElementCreateApplication.return_value = 100
        native.AXIsProcessTrusted.return_value = False
        native.CGPreflightScreenCaptureAccess.return_value = False
        native.CGWindowListCopyWindowInfo.return_value = 0
        native.AXUIElementSetMessagingTimeout.return_value = -25200
        with (patch.object(fixture.ctypes, 'CDLL', return_value=native),
              patch.object(fixture.time, 'monotonic', return_value=0)):
            result = fixture.native_window_counts([123], [123], 10)
        native.AXUIElementSetMessagingTimeout.assert_called_once_with(100, 0.25)
        native.AXUIElementCopyAttributeValue.assert_not_called()
        self.assertEqual(result['directAX'], [{'pid': 123, 'status': None,
            'windowCount': None, 'messagingTimeoutStatus': -25200}])
        self.assertEqual(native.CFRelease.call_args_list,
                         [unittest.mock.call(100), unittest.mock.call(200)])
        self.assertIs(result['permissionRequested'], False)

    @unittest.skipUnless(sys.platform == 'darwin', 'Requires the native macOS APIs')
    def test_native_counts_for_own_process_preserve_closed_unknown_or_count_shape(self):
        pid = os.getpid()
        self.assertEqual(fixture.native_process_architecture(pid), fixture.platform.machine())
        identity = fixture.native_process_identity(pid)
        self.assertEqual((identity['pid'], identity['uid'], identity['euid']), (pid, os.getuid(), os.geteuid()))
        self.assertTrue(Path(identity['executable']).is_absolute())
        self.assertEqual(identity, fixture.native_process_identity(pid))
        result = fixture.native_window_counts([pid], [pid], time.monotonic() + 2)
        required = {'callerAXTrusted', 'permissionRequested', 'screenCapturePreflightAllowed',
                    'directAX', 'directAXTruncated', 'windowListAvailable'}
        self.assertTrue(required <= set(result))
        self.assertTrue(set(result) <= required | {'deadlineReached', 'windowListTruncated', 'windowCounts'})
        for key in ('callerAXTrusted', 'screenCapturePreflightAllowed', 'directAXTruncated'):
            self.assertIs(type(result[key]), bool)
        self.assertIs(result['permissionRequested'], False)
        self.assertIs(result['directAXTruncated'], False)
        for key in ('deadlineReached', 'windowListTruncated'):
            if key in result:
                self.assertIs(type(result[key]), bool)
        self.assertEqual(len(result['directAX']), 1)
        row = result['directAX'][0]
        self.assertTrue({'pid', 'status', 'windowCount'} <= set(row))
        self.assertTrue(set(row) <= {'pid', 'status', 'windowCount', 'deadlineReached',
                                    'applicationCreated', 'messagingTimeoutStatus'})
        self.assertEqual(row['pid'], pid)
        for key in ('status', 'windowCount', 'messagingTimeoutStatus'):
            if row.get(key) is not None:
                self.assertIs(type(row[key]), int)
        for key in ('deadlineReached', 'applicationCreated'):
            if key in row:
                self.assertIs(type(row[key]), bool)
        if row['windowCount'] is not None:
            self.assertEqual(row['status'], 0)
            self.assertGreaterEqual(row['windowCount'], 0)
        if result['windowListAvailable'] is None:
            self.assertIs(result.get('deadlineReached'), True)
        else:
            self.assertIs(type(result['windowListAvailable']), bool)
        if result['windowListAvailable'] is True:
            self.assertEqual(len(result['windowCounts']), 1)
            count = result['windowCounts'][0]
            self.assertEqual(set(count), {'pid', 'total', 'onScreen'})
            self.assertEqual(count['pid'], pid)
            for key in ('total', 'onScreen'):
                self.assertIs(type(count[key]), int)
                self.assertGreaterEqual(count[key], 0)
            self.assertLessEqual(count['onScreen'], count['total'])
        else:
            self.assertNotIn('windowCounts', result)
        # Exercise the native LaunchServices inventory bridge without opening
        # any app or asking for Accessibility permission.
        with tempfile.TemporaryDirectory() as temporary:
            journey = fixture.Journey.__new__(fixture.Journey)
            journey.desktop_app = Path(temporary) / 'Unlaunched.app'
            journey.report = {}; journey.phase = 'read-only-native-test'
            self.assertEqual(journey.desktop_candidates(), [])
            self.assertFalse(journey.desktop_app.exists())


class FirstConfirmationWaitSampleTests(unittest.TestCase):
    def sample_text(self, pid=123):
        return f'''Process: AmplifierPackageInstaller [{pid}]
Path: /private/PRIVATE-PATH/AmplifierPackageInstaller
Call graph:
    100 Thread_1 DispatchQueue_1: com.apple.main-thread (serial)
    + 100 userInstall(channel:) (in AmplifierPackageInstaller) + 42 [0x1234]
    + 100 -[NSAlert runModal] (in AppKit) + 10 [0x2345]
    + 100 -[NSAlert runModal] (in AppKit) + 20 [0x3456]
    + 100 PRIVATE-FUNCTION (in AppKit) + 0
    + 100 mach_msg2_trap (in PRIVATE_MODULE) + 0
    50 Thread_2 PRIVATE-THREAD
    + 50 semaphore_wait_trap (in libsystem_kernel.dylib) + 0
Binary Images:
    + 100 CFRunLoopRunSpecific (in CoreFoundation) + 0 PRIVATE-IMAGE
'''

    def test_parser_retains_only_exact_main_thread_symbols_and_no_private_content(self):
        self.assertEqual(fixture.sample_frames(self.sample_text(), 123), {
            'mainThreadObserved': True, 'frames': [
                {'module': 'AmplifierPackageInstaller', 'function': 'userInstall(channel:)'},
                {'module': 'AppKit', 'function': '-[NSAlert runModal]'}]})
        other_thread = self.sample_text().replace('com.apple.main-thread', 'PRIVATE-OTHER-QUEUE')
        self.assertEqual(fixture.sample_frames(other_thread, 123), {'mainThreadObserved': False, 'frames': []})
        no_graph = self.sample_text().replace('Call graph:', 'PRIVATE-UNSUPPORTED-GRAPH')
        self.assertEqual(fixture.sample_frames(no_graph, 123), {'mainThreadObserved': False, 'frames': []})
        for invalid in (self.sample_text(456), self.sample_text() + 'Process: AmplifierPackageInstaller [123]\n',
                        'x' * (fixture.WAIT_SAMPLE_MAX_BYTES + 1)):
            with self.subTest(length=len(invalid)), self.assertRaises(ValueError):
                fixture.sample_frames(invalid, 123)

    def test_native_birth_reader_refuses_incomplete_or_changed_identity(self):
        for failure in (None, 'short-info', 'different-pid', 'missing-birth', 'invalid-microseconds',
                        'empty-path', 'truncated-path'):
            with self.subTest(failure=failure):
                proc = unittest.mock.MagicMock()
                def info(pid, flavor, arg, pointer, size):
                    self.assertEqual((pid, flavor, arg, size), (123, 3, 0, 136))
                    value = pointer._obj
                    value.pid = 124 if failure == 'different-pid' else pid
                    value.ruid = 501; value.uid = 502
                    value.startSeconds = 0 if failure == 'missing-birth' else 100
                    value.startMicroseconds = 1000000 if failure == 'invalid-microseconds' else 25
                    return size - 1 if failure == 'short-info' else size
                def path(pid, buffer, size):
                    self.assertEqual((pid, size), (123, 4096))
                    buffer.value = b'/private/PRIVATE-EXECUTABLE'
                    return 0 if failure == 'empty-path' else size if failure == 'truncated-path' else len(buffer.value)
                proc.proc_pidinfo.side_effect = info
                proc.proc_pidpath.side_effect = path
                with patch.object(fixture.ctypes, 'CDLL', return_value=proc):
                    if failure:
                        with self.assertRaises(ValueError): fixture.native_process_identity(123)
                    else:
                        self.assertEqual(fixture.native_process_identity(123), {'pid': 123, 'uid': 501, 'euid': 502,
                            'startedSeconds': 100, 'startedMicroseconds': 25,
                            'executable': '/private/PRIVATE-EXECUTABLE'})
        for pid in (True, 0, -1, 2147483648):
            with self.subTest(pid=pid), patch.object(fixture.ctypes, 'CDLL') as native:
                with self.assertRaises(ValueError): fixture.native_process_identity(pid)
                native.assert_not_called()

    def sample_case(self, *, rows=None, identity_changes=None, identities=None, console_uid=None,
                    role='user-install', budget=10.0, role_elapsed=0.0, outcome='success'):
        with tempfile.TemporaryDirectory() as temporary:
            journey = fixture.Journey.__new__(fixture.Journey); journey.private = Path(temporary)
            row = {'pid': 123, 'role': 'user-install', 'realUidMatchesCaller': True,
                   'effectiveUidMatchesCaller': True, 'realUidMatchesConsole': True}
            journey.report = {'firstConfirmationObservation': {'processes': [row] if rows is None else rows}}
            identity = {'pid': 123, 'uid': os.getuid(), 'euid': os.getuid(),
                        'startedSeconds': 100, 'startedMicroseconds': 25, 'executable': str(fixture.EXECUTABLE)}
            identity.update(identity_changes or {})
            clock = SimpleNamespace(now=0.0); assertion_failures = []
            def checked(function):
                def invoke(*args, **kwargs):
                    try:
                        return function(*args, **kwargs)
                    except AssertionError as error:
                        assertion_failures.append(error)
                        raise
                return invoke
            original_stat = Path.stat
            def stat(path, *args, **kwargs):
                if str(path) == '/dev/console':
                    return SimpleNamespace(st_uid=os.getuid() if console_uid is None else console_uid)
                return original_stat(path, *args, **kwargs)
            def read_role(command, **kwargs):
                self.assertEqual(command, ['/bin/ps', '-ww', '-p', '123', '-o', 'command='])
                self.assertGreater(kwargs['timeout'], 0)
                self.assertLessEqual(kwargs['timeout'], min(0.5, budget - clock.now))
                self.assertFalse(kwargs['check'])
                clock.now += role_elapsed
                return SimpleNamespace(stdout=str(fixture.EXECUTABLE) + ' ' + role, returncode=0)
            def sample(command, **kwargs):
                self.assertEqual(command[:5], ['/usr/bin/sample', '123', '1', '10', '-file'])
                path = Path(command[5])
                self.assertEqual(path.parent, journey.private)
                self.assertEqual(path.stat().st_mode & 0o777, 0o600)
                self.assertEqual(path.stat().st_uid, os.getuid())
                for stream in ('stdin', 'stdout', 'stderr'):
                    self.assertEqual(kwargs[stream], subprocess.DEVNULL)
                self.assertEqual(kwargs['env'], {'PATH': '/usr/bin:/bin:/usr/sbin:/sbin', 'LC_ALL': 'C'})
                self.assertIs(kwargs['preexec_fn'], fixture.sample_file_limit)
                self.assertGreater(kwargs['timeout'], 0)
                self.assertLessEqual(kwargs['timeout'], min(2, budget - clock.now - 0.5))
                self.assertFalse(kwargs['check'])
                content = self.sample_text(456 if outcome == 'wrong-header' else 123)
                path.write_text('x' * (fixture.WAIT_SAMPLE_MAX_BYTES + 1) if outcome == 'oversize' else content)
                if outcome == 'replacement':
                    path.rename(path.with_suffix('.held'))
                    path.write_text('PRIVATE-REPLACEMENT')
                if outcome == 'timeout':
                    raise subprocess.TimeoutExpired('PRIVATE-COMMAND', 2, output='PRIVATE-OUTPUT', stderr='PRIVATE-ERROR')
                return SimpleNamespace(returncode=7 if outcome == 'nonzero' else 0)
            with (patch.object(Path, 'stat', stat),
                  patch.object(fixture.time, 'monotonic', side_effect=lambda: clock.now),
                  patch.object(fixture, 'native_process_identity', return_value=identity, side_effect=identities) as native,
                  patch.object(journey, 'run', side_effect=checked(read_role)) as process,
                  patch.object(fixture.subprocess, 'run', side_effect=checked(sample)) as sampled,
                  patch.dict(os.environ, {'CONSUMER_QUALIFICATION_OPENAI_API_KEY': 'PRIVATE-KEY'})):
                result = journey.sample_installer_wait(budget)
            if assertion_failures:
                raise assertion_failures[0]
            self.assertTrue(set(result) <= {'observation', 'status', 'attempted', 'identityStable',
                'privateFileCleanup', 'sampleExitCode', 'sampleTimedOut', 'mainThreadObserved', 'frames'})
            self.assertNotIn('PRIVATE-', json.dumps(result))
            self.assertNotIn(temporary, json.dumps(result))
            return result, {'native': native.call_count, 'roles': process.call_count, 'samples': sampled.call_count,
                            'remainingFiles': len(list(journey.private.iterdir()))}

    def test_one_owned_sample_retains_finite_projection_and_removes_private_file(self):
        result, calls = self.sample_case()
        self.assertEqual(result, {'observation': 'pre-deadline-no-confirmation', 'status': 'sampled',
            'attempted': True, 'identityStable': True, 'privateFileCleanup': 'removed', 'sampleExitCode': 0,
            **fixture.sample_frames(self.sample_text(), 123)})
        self.assertEqual(calls, {'native': 4, 'roles': 2, 'samples': 1, 'remainingFiles': 0})
        with patch.object(fixture.resource, 'setrlimit') as limit:
            fixture.sample_file_limit()
        limit.assert_called_once_with(fixture.resource.RLIMIT_FSIZE, (512 * 1024, 512 * 1024))

    def test_ambiguous_or_unowned_targets_are_never_sampled(self):
        row = {'pid': 123, 'role': 'user-install', 'realUidMatchesCaller': True,
               'effectiveUidMatchesCaller': True, 'realUidMatchesConsole': True}
        cases = [[], [row, dict(row, pid=124)], [dict(row, role='install')]]
        cases += [[dict(row, **{key: value})] for key in
                  ('realUidMatchesCaller', 'effectiveUidMatchesCaller', 'realUidMatchesConsole')
                  for value in (False, 1)]
        for rows in cases:
            with self.subTest(rows=rows):
                result, calls = self.sample_case(rows=rows)
                self.assertEqual(result['status'], 'unsupported')
                self.assertFalse(result['attempted'])
                self.assertEqual(calls, {'native': 0, 'roles': 0, 'samples': 0, 'remainingFiles': 0})
        for changes in ({'uid': os.getuid() + 1}, {'euid': os.getuid() + 1}, {'executable': '/private/PRIVATE-OTHER'}):
            with self.subTest(changes=changes):
                result, calls = self.sample_case(identity_changes=changes)
                self.assertFalse(result['attempted']); self.assertEqual(calls['samples'], 0)
                self.assertEqual(calls['remainingFiles'], 0)
        for kwargs in ({'console_uid': os.getuid() + 1}, {'role': 'install'},
                       {'role': 'user-install --PRIVATE-ARGUMENT'}):
            with self.subTest(kwargs=kwargs):
                result, calls = self.sample_case(**kwargs)
                self.assertFalse(result['attempted']); self.assertEqual(calls['samples'], 0)

    def test_birth_reuse_before_or_after_sample_never_accepts_projection(self):
        old = {'pid': 123, 'uid': os.getuid(), 'euid': os.getuid(), 'startedSeconds': 100,
               'startedMicroseconds': 25, 'executable': str(fixture.EXECUTABLE)}
        newer = dict(old, startedMicroseconds=26)
        for identities, expected_samples, expected_status in (([old, newer], 0, 'unsupported'),
                                                              ([old, old, newer, newer], 1, 'identity-changed')):
            with self.subTest(expected_samples=expected_samples):
                result, calls = self.sample_case(identities=identities)
                self.assertEqual(result['status'], expected_status)
                self.assertEqual(calls['samples'], expected_samples)
                self.assertNotIn('frames', result)
                self.assertEqual(calls['remainingFiles'], 0)
                if expected_samples:
                    self.assertIs(result['identityStable'], False)

    def test_insufficient_budget_is_explicit_without_creating_sample_file(self):
        for kwargs, native_count in (({'budget': 3.9}, 0), ({'budget': 4, 'role_elapsed': 1.2}, 2)):
            with self.subTest(kwargs=kwargs):
                result, calls = self.sample_case(**kwargs)
                self.assertEqual(result['status'], 'no-budget')
                self.assertFalse(result['attempted'])
                self.assertEqual(result['privateFileCleanup'], 'not-created')
                self.assertEqual(calls['samples'], 0); self.assertEqual(calls['native'], native_count)
                self.assertEqual(calls['remainingFiles'], 0)

    def test_timeout_nonzero_oversize_and_wrong_header_preserve_cleanup_without_raw_output(self):
        for outcome in ('timeout', 'nonzero', 'oversize', 'wrong-header'):
            with self.subTest(outcome=outcome):
                result, calls = self.sample_case(outcome=outcome)
                self.assertEqual(result['status'], 'unsupported')
                self.assertTrue(result['attempted'])
                self.assertEqual(result['privateFileCleanup'], 'removed')
                self.assertNotIn('frames', result)
                self.assertEqual(calls['samples'], 1); self.assertEqual(calls['remainingFiles'], 0)
                if outcome == 'timeout':
                    self.assertIs(result['sampleTimedOut'], True)
                    self.assertIsNone(result['identityStable'])
                if outcome == 'nonzero':
                    self.assertEqual(result['sampleExitCode'], 7)

    def test_cleanup_refuses_replacement_without_deleting_other_named_file(self):
        result, calls = self.sample_case(outcome='replacement')
        self.assertEqual(result['status'], 'unsupported')
        self.assertEqual(result['privateFileCleanup'], 'unconfirmed')
        self.assertEqual(calls['samples'], 1)
        self.assertEqual(calls['remainingFiles'], 2)
        self.assertNotIn('frames', result)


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
