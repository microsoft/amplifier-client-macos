import copy
import json
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest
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
                 'inputId': 'owned-input', 'provider': 'openai', 'model': 'test-model', 'assistantText': 'nonce'}
        reply = {'ok': True, 'chat': proof}
        fixture.check_model(reply, 'nonce')
        for change in [{'inference': 'synthetic-loopback'}, {'providerRequestCount': 0},
                       {'terminal': 'running'}, {'assistantText': 'wrong'}, {'completedGenerations': 2},
                       {'endpoint': 'http://localhost:8000'}]:
            with self.subTest(change=change), self.assertRaises(ValueError):
                fixture.check_model({'ok': True, 'chat': dict(proof, **change)}, 'nonce')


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
