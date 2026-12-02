import copy
import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
from types import SimpleNamespace
import unittest
from contextlib import redirect_stdout
from unittest.mock import MagicMock, patch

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


class JourneyBoundaryTests(unittest.TestCase):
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
            journey.initialized = True; journey.installation_started = True
            journey.report = {'ok': False}
            with (patch.object(journey, 'state') as state, patch.object(journey, 'run') as run,
                  patch.dict(os.environ, {'RUNNER_TEMP': str(Path(temporary).parent)})):
                journey.finish()
            state.assert_not_called(); run.assert_not_called()
            self.assertTrue(journey.report['cleanup']['installerStillRunning'])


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


class LaunchDiagnosticTests(unittest.TestCase):
    def test_process_inventory_and_role_emit_only_exact_owned_identity(self):
        executable = str(fixture.EXECUTABLE)
        rows = fixture.installer_processes('\n'.join([
            '123 0 0 12 ' + executable,
            '124 501 501 123 ' + executable,
            '125 501 501 1 /another/AmplifierPackageInstaller',
            '126 501 501 1 /unrelated/private path']))
        self.assertEqual(rows, [{'pid': 123, 'uid': 0, 'euid': 0, 'parentPID': 12},
                                {'pid': 124, 'uid': 501, 'euid': 501, 'parentPID': 123}])
        self.assertEqual(fixture.installer_role(executable + ' install'), 'install')
        self.assertEqual(fixture.installer_role(executable + ' user-install --channel preview'), 'user-install')
        for command in ['different user-install', executable + ' user-install PRIVATE-VALUE',
                        executable + ' user-install --channel PRIVATE-VALUE']:
            self.assertEqual(fixture.installer_role(command), 'unrecognized')
        with self.assertRaises(ValueError):
            fixture.installer_processes('\n'.join('123 501 501 12 ' + executable for _ in range(9)))

    def test_observer_projection_keeps_numeric_errors_and_drops_unknown_contents(self):
        value = {'axTrusted': False, 'uiElementsError': -1743, 'matchingProcessCount': 1,
                 'rawOutput': 'PRIVATE-VALUE', 'processes': [{'pid': 123, 'windowError': -25211,
                    'windowTitle': 'PRIVATE-VALUE'}]}
        result = fixture.observer_result(value)
        self.assertEqual(result, {'axTrusted': False, 'uiElementsError': -1743,
            'matchingProcessCount': 1, 'processes': [{'pid': 123, 'windowError': -25211}]})
        self.assertNotIn('PRIVATE-VALUE', json.dumps(result))
        for invalid in [{'processQueryError': 'PRIVATE-VALUE'}, {'processes': [{'pid': True}]},
                        {'processes': [{}] * 9}, {'processes': [{'windowCount': -1}]}]:
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                fixture.observer_result(invalid)

    def test_same_observer_reads_counts_and_error_codes_without_input_or_contents(self):
        script = r'''
const input = JSON.parse(process.argv[1]);
const ObjC = {import:()=>{}};
const $ = {AXIsProcessTrusted:()=>false};
function Application(name) {
  if (name !== 'System Events') throw Error('Wrong observer');
  return {UIElementsEnabled:()=>false, applicationProcesses:{whose:()=>()=>[
    {unixId:()=>123, windows:()=>{
      if (input.error) throw {errorNumber:-1743, message:'PRIVATE-VALUE'};
      return [{name:()=>{throw Error('Window contents read');}}];
    }}]}};
}
''' + fixture.LAUNCH_OBSERVER + '\nconsole.log(run(["' + fixture.BUNDLE + '"]));'
        for error in (False, True):
            output = subprocess.run([shutil.which('node'), '-e', script, json.dumps({'error': error})],
                capture_output=True, text=True, check=True, timeout=10)
            result = fixture.observer_result(json.loads(output.stdout))
            self.assertEqual(result['processes'], [{'pid': 123, 'windowError': -1743}]
                             if error else [{'pid': 123, 'windowCount': 1}])
            self.assertFalse(result['axTrusted'])
            self.assertNotIn('PRIVATE-VALUE', output.stdout)

    def test_launch_only_stops_before_every_confirmation_and_installed_effect(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            journey = fixture.Journey.__new__(fixture.Journey)
            journey.args = SimpleNamespace(launch_only=True, target='darwin-x86_64',
                state_owner=root / 'state', qualification_source='a' * 40,
                candidate_run=123, candidate_attempt=1, native_source='b' * 40)
            journey.root = root / 'app'; journey.output = root / 'evidence'
            journey.report = {}; journey.installer = None
            handoff = SimpleNamespace(Github=lambda: SimpleNamespace(artifact=lambda *a, **k: {}))
            package_owner = SimpleNamespace(shared_module=lambda *a: handoff)
            package = root / 'original.pkg'
            with (patch.object(fixture.common, 'hosted_guard'),
                  patch.object(fixture.common, 'preflight_state_owner'),
                  patch.object(fixture.common, 'module', return_value=package_owner),
                  patch.object(fixture, 'check_candidate', return_value=({'asset': {}}, package)),
                  patch.object(fixture.platform, 'machine', return_value='x86_64'),
                  patch.object(Path, 'home', return_value=root),
                  patch.object(Path, 'stat', return_value=SimpleNamespace(st_uid=501)),
                  patch.object(fixture.os.path, 'lexists', return_value=False),
                  patch.object(fixture.subprocess, 'Popen') as process,
                  patch.object(journey, 'run'), patch.object(journey, 'diagnose_launch') as diagnostic,
                  patch.object(journey, 'wait_button') as wait, patch.object(journey, 'window') as window,
                  patch.object(journey, 'state') as state):
                journey.execute('')
            diagnostic.assert_called_once_with()
            wait.assert_not_called(); window.assert_not_called(); state.assert_not_called()
            self.assertEqual(process.call_args.args[0][:4], ['sudo', '-n', '/usr/sbin/installer', '-pkg'])

    def test_launch_only_main_never_reads_api_secret_or_claims_product_pass(self):
        args = ['qualify_online_installer.py', '--launch-only', '--candidate-run', '1',
                '--candidate-attempt', '1', '--artifact', '1', '--state-owner', '/fixture', '--output', '/fixture',
                '--native-source', 'a', '--bootstrap-source', 'b', '--bootstrap-sha256', 'c',
                '--qualification-source', 'd', '--expected-version', '1', '--expected-source', 'e',
                '--target', 'darwin-x86_64']
        journey = SimpleNamespace(execute=lambda key: self.assertEqual(key, ''), finish=lambda: None,
                                  report={'ok': False, 'diagnosticCompleted': True})
        with (patch.object(fixture.sys, 'argv', args), patch.object(fixture, 'Journey', return_value=journey),
              patch.object(fixture.os.environ, 'pop', side_effect=AssertionError('API secret read')),
              redirect_stdout(io.StringIO()) as output):
            self.assertEqual(fixture.main(), 0)
        self.assertEqual(json.loads(output.getvalue()), {'ok': False, 'diagnosticCompleted': True, 'failure': None})

    def test_later_native_probe_failure_keeps_earlier_identity_and_observer_status(self):
        journey = fixture.Journey.__new__(fixture.Journey); journey.report = {}
        def run(command, **kwargs):
            if command[0] == '/bin/ps':
                text = '123 501 501 12 ' + str(fixture.EXECUTABLE) if '-Aww' in command else str(fixture.EXECUTABLE) + ' user-install'
            elif command[0] == '/bin/launchctl':
                text = '501' if command[1] == 'manageruid' else 'Aqua'
            else:
                text = json.dumps({'axTrusted': False, 'processQueryError': -1743})
            return SimpleNamespace(stdout=text, returncode=0)
        with (patch.object(journey, 'run', side_effect=run),
              patch.object(Path, 'stat', return_value=SimpleNamespace(st_uid=501)),
              patch.object(fixture.os, 'getsid', return_value=500),
              patch.object(fixture.subprocess, 'run', return_value=SimpleNamespace(returncode=0)),
              patch.object(fixture, 'native_launch_context', side_effect=OSError(1, 'PRIVATE-VALUE')),
              self.assertRaises(OSError)):
            journey.launch_snapshot(fixture.time.monotonic() + 90)
        result = journey.report['launchDiagnostics'][0]
        self.assertEqual(result['probeStage'], 'native-session-and-window-server')
        self.assertEqual(result['installerProcesses'][0]['role'], 'user-install')
        self.assertEqual(result['observer']['processQueryError'], -1743)
        self.assertNotIn('PRIVATE-VALUE', json.dumps(journey.report))

    def test_launch_diagnostic_has_three_passive_observations_with_original_time_bound(self):
        journey = fixture.Journey.__new__(fixture.Journey)
        journey.report = {'ok': False}; journey.installer = SimpleNamespace(poll=lambda: None)
        clock = [0.0]; deadlines = []; moments = []
        def snapshot(deadline):
            deadlines.append(deadline); moments.append(clock[0])
            return {'observer': {'processes': [{'pid': 123, 'windowCount': 0}]}}
        with (patch.object(fixture.time, 'monotonic', side_effect=lambda: clock[0]),
              patch.object(fixture.time, 'sleep', side_effect=lambda seconds: clock.__setitem__(0, clock[0] + seconds)),
              patch.object(journey, 'launch_snapshot', side_effect=snapshot),
              patch.object(journey, 'window') as window):
            journey.diagnose_launch()
        self.assertEqual(deadlines, [90, 90, 90]); self.assertEqual(moments, [1, 30, 80])
        self.assertTrue(journey.report['diagnosticCompleted']); self.assertFalse(journey.report['ok'])
        window.assert_not_called()

    def test_workflow_separates_keyed_qualification_from_unkeyed_diagnostic(self):
        text = (Path(__file__).parents[1] / '.github/workflows/online-installer-native.yml').read_text()
        full = text.split('- name: Install the exact signed package', 1)[1].split('- name:', 1)[0]
        diagnostic = text.split('- name: Observe the original package launch', 1)[1].split('- name:', 1)[0]
        self.assertIn('if: ${{ !inputs.launch_only }}', full)
        self.assertIn('secrets.CONSUMER_QUALIFICATION_OPENAI_API_KEY', full)
        self.assertIn('if: ${{ inputs.launch_only }}', diagnostic)
        self.assertIn('--launch-only', diagnostic)
        self.assertNotIn('secrets.', diagnostic)


class DirectAccessibilityTests(unittest.TestCase):
    def native(self, app_values, *, trusted=True, read_status=0):
        """Finite native API values; no process, input or permission effects."""
        cf, ax = MagicMock(), MagicMock()
        objects = {}; sequence = [100]
        def handle(value):
            sequence[0] += 1; objects[sequence[0]] = value
            return sequence[0]
        def obj(pointer):
            return objects[pointer.value if isinstance(pointer, fixture.ctypes.c_void_p) else pointer]
        def copy(element, key, output):
            if read_status:
                return read_status
            value = obj(element).get(obj(key))
            if value is None:
                return -25205
            fixture.ctypes.cast(output, fixture.ctypes.POINTER(fixture.ctypes.c_void_p))[0] = handle(value)
            return 0
        def string(value, buffer, size, encoding):
            raw = obj(value).encode('utf-8')
            if len(raw) >= size: return False
            buffer.value = raw
            return True
        cf.CFStringCreateWithCString.side_effect = lambda allocator, value, encoding: handle(value.decode('ascii'))
        cf.CFGetTypeID.side_effect = lambda value: 1 if isinstance(obj(value), list) else 2 if isinstance(obj(value), str) else 3
        cf.CFArrayGetTypeID.return_value = 1; cf.CFStringGetTypeID.return_value = 2
        cf.CFArrayGetCount.side_effect = lambda value: len(obj(value))
        cf.CFArrayGetValueAtIndex.side_effect = lambda value, index: handle(obj(value)[index])
        cf.CFStringGetCString.side_effect = string
        ax.AXIsProcessTrusted.return_value = trusted
        ax.AXUIElementCreateApplication.side_effect = lambda pid: handle(app_values)
        ax.AXUIElementSetMessagingTimeout.return_value = 0
        ax.AXUIElementCopyAttributeValue.side_effect = copy
        return cf, ax

    def test_direct_ax_records_dialog_shape_without_titles_or_other_values(self):
        cf, ax = self.native({'AXWindows': [{'AXRole': 'AXWindow', 'AXSubrole': 'AXDialog',
                                           'AXTitle': 'PRIVATE-VALUE'}],
                              'AXChildren': [{'AXRole': 'AXMenuBar'}, {'AXRole': 'PRIVATE-VALUE'}]})
        with patch.object(fixture.ctypes, 'CDLL', return_value=ax):
            result = fixture.direct_accessibility(cf, [123], fixture.time.monotonic() + 90)
        self.assertTrue(result['callerAXTrusted']); self.assertFalse(result['permissionRequested'])
        row = result['processes'][0]
        self.assertEqual(row['AXWindows']['count'], 1)
        self.assertEqual(row['AXWindows']['roles'][0]['AXSubrole'], 'AXDialog')
        self.assertEqual(row['AXChildren']['roles'][1]['AXRole'], 'other')
        self.assertNotIn('PRIVATE-VALUE', json.dumps(result))
        self.assertEqual(set(call[0] for call in ax.method_calls), {'AXIsProcessTrusted',
            'AXUIElementCreateApplication', 'AXUIElementSetMessagingTimeout', 'AXUIElementCopyAttributeValue'})

    def test_direct_probe_permission_refusal_keeps_native_codes_without_prompt(self):
        cf, ax = self.native({}, trusted=False, read_status=-25211)
        with patch.object(fixture.ctypes, 'CDLL', return_value=ax):
            result = fixture.direct_accessibility(cf, [123], fixture.time.monotonic() + 90)
        self.assertFalse(result['callerAXTrusted']); self.assertFalse(result['permissionRequested'])
        row = result['processes'][0]
        self.assertEqual(row['AXWindows'], {'status': -25211})
        self.assertEqual(row['AXChildren'], {'status': -25211})

    def test_direct_ax_bounds_processes_roles_and_existing_deadline(self):
        cf, ax = self.native({'AXWindows': [{'AXRole': 'AXWindow'}] * 10, 'AXChildren': []})
        with patch.object(fixture.ctypes, 'CDLL', return_value=ax):
            result = fixture.direct_accessibility(cf, [123, 124, 125], fixture.time.monotonic() + 90)
        self.assertEqual(result['candidateCount'], 3); self.assertEqual(len(result['processes']), 2)
        self.assertEqual(result['processes'][0]['AXWindows']['count'], 10)
        self.assertTrue(result['processes'][0]['AXWindows']['truncated'])
        self.assertEqual(len(result['processes'][0]['AXWindows']['roles']), 4)
        ax.AXUIElementCopyAttributeValue.reset_mock()
        with patch.object(fixture.ctypes, 'CDLL', return_value=ax):
            expired = fixture.direct_accessibility(cf, [123], fixture.time.monotonic() - 1)
        self.assertTrue(expired['deadlineReached'])
        self.assertEqual(expired['processes'][0]['AXWindows'], {'attempted': False})
        ax.AXUIElementCopyAttributeValue.assert_not_called()


if __name__ == '__main__':
    unittest.main()
