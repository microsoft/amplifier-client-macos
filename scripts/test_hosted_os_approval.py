import json
import os
from pathlib import Path
import shutil
import sys
import subprocess
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch
import hosted_os_approval as approval


class AccountTests(unittest.TestCase):
    def test_only_exact_opted_in_disposable_console_account_is_admitted(self):
        env = {'GITHUB_ACTIONS': 'true', 'RUNNER_ENVIRONMENT': 'github-hosted', 'RUNNER_OS': 'macOS',
               'AMPLIFIER_HOST_SETUP_UI': '1', 'AMPLIFIER_HOST_SETUP_OS_APPROVAL': '1',
               'GITHUB_RUN_ID': '123', 'GITHUB_RUN_ATTEMPT': '1'}
        entry = SimpleNamespace(pw_uid=501, pw_name='runner', pw_dir='/Users/runner', pw_gecos='Anka')
        with patch.object(Path, 'home', return_value=Path('/Users/runner')):
            self.assertEqual(approval.account(env, system='Darwin', entry=entry, console_uid=501)['fullName'], 'Anka')
            for change, uid, console, system in [
                ({'RUNNER_ENVIRONMENT': 'self-hosted'}, 501, 501, 'Darwin'),
                ({'AMPLIFIER_HOST_SETUP_OS_APPROVAL': '0'}, 501, 501, 'Darwin'),
                ({'GITHUB_RUN_ID': ''}, 501, 501, 'Darwin'),
                ({}, 0, 0, 'Darwin'), ({}, 502, 502, 'Darwin'),
                ({}, 501, 502, 'Darwin'), ({}, 501, 501, 'Linux')]:
                other = SimpleNamespace(**{**vars(entry), 'pw_uid': uid})
                with self.subTest(change=change, uid=uid), self.assertRaises(approval.ApprovalError):
                    approval.account(dict(env, **change), system=system, entry=other, console_uid=console)

    def test_password_calls_use_native_helper_without_secret_arguments_or_environment(self):
        for action in ('set', 'verify'):
            output = json.dumps({'ok': True, 'operation': action, 'uid': 501, 'account': 'runner'})
            with patch.object(approval, 'account'), patch.object(approval, 'password_helper', return_value=Path('/owned/password-helper')), \
                    patch.object(approval.subprocess, 'run', return_value=subprocess.CompletedProcess([], 0, output, '')) as run:
                approval.account_call(action, '/private/password.json')
            command = run.call_args.args[0]; options = run.call_args.kwargs
            expected = (['/usr/bin/sudo', '-n'] if action == 'set' else [])
            self.assertEqual(command, expected + ['/owned/password-helper', action, '/private/password.json'])
            self.assertNotIn('input', options)
            self.assertNotIn('env', options)
        with patch.object(approval, 'account'), patch.object(approval, 'password_helper', return_value=Path('/owned/password-helper')), \
                patch.object(approval.subprocess, 'run', return_value=subprocess.CompletedProcess([], -11, 'secret-sentinel', 'secret-sentinel')):
            with self.assertRaises(approval.ApprovalError) as failure:
                approval.account_call('set', '/private/password.json')
        self.assertNotIn('secret-sentinel', str(failure.exception))
        self.assertEqual(failure.exception.public_result([])['outcome'], 'unknown')

    def test_unverified_binary_or_account_stops_before_native_invocation(self):
        for operation in ('set', 'verify'):
            with patch.object(approval, 'account'), patch.object(approval, 'password_helper', side_effect=ValueError('changed')), \
                    patch.object(approval.subprocess, 'run') as run:
                with self.assertRaises(approval.ApprovalError): approval.account_call(operation, '/private/input')
            run.assert_not_called()
        with patch.object(approval, 'account', side_effect=approval.ApprovalError('not hosted')), \
                patch.object(approval.subprocess, 'run') as run:
            with self.assertRaises(approval.ApprovalError): approval.account_call('set', '/private/input')
        run.assert_not_called()


class DiagnosticTests(unittest.TestCase):
    def setUp(self):
        for name, value in [('account', {}), ('password_helper', Path('/owned/password-helper'))]:
            mock = patch.object(approval, name, return_value=value)
            mock.start(); self.addCleanup(mock.stop)

    def test_only_fixed_failure_kind_and_od_numeric_error_reach_result(self):
        for details, expected in [
            ({'failureKind': 'api-refusal', 'errorDomain': 'com.apple.OpenDirectory', 'errorCode': 5000},
             {'failureKind': 'api-refusal', 'errorDomain': 'com.apple.OpenDirectory', 'errorCode': 5000}),
            ({'failureKind': 'api-refusal', 'errorDomain': 'private-sentinel', 'errorCode': 5000},
             {'failureKind': 'api-refusal'}),
            ({'failureKind': 'api-refusal', 'errorDomain': 'com.apple.OpenDirectory', 'errorCode': 2**50},
             {'failureKind': 'api-refusal'}),
            ({'failureKind': 'bridge-exception', 'errorDomain': 'com.apple.OpenDirectory', 'errorCode': 5000},
             {}),
            ({'failureKind': {'private': 'sentinel'}, 'errorDomain': ['private-sentinel'], 'errorCode': True}, {}),
        ]:
            output = json.dumps({'ok': False, 'stage': 'change-account-password', **details,
                                 'description': 'private-sentinel', 'userInfo': {'password': 'private-sentinel'}})
            with self.subTest(details=details), patch.object(approval.subprocess, 'run',
                    return_value=subprocess.CompletedProcess([], 0, output, 'private-stderr')):
                with self.assertRaises(approval.ApprovalError) as caught:
                    approval.account_call('set', '/private/input')
            result = caught.exception.public_result([])
            self.assertEqual(result, {'operation': 'account-password-set', 'stage': 'change-account-password',
                                     'exitCode': 0, 'progress': [], **expected})
            self.assertNotIn('private-', json.dumps(result))

    def test_fixed_helper_stage_reaches_final_result_without_raw_output(self):
        import qualify_host_setup_ui as fixture
        for action, stage, operation in [
            ('set', 'change-account-password', 'account-password-set'),
            ('verify', 'verify-account-password', 'account-password-verify'),
            ('submit', 'certificate-approval-ui', 'certificate-prompt-submit')]:
            with self.subTest(action=action):
                output = json.dumps({'ok': False, 'stage': stage, 'error': 'private-sentinel'})
                with patch.object(approval.subprocess, 'run', return_value=subprocess.CompletedProcess([], 0, output, 'private-stderr')):
                    with self.assertRaises(approval.ApprovalError) as caught:
                        if action == 'submit':
                            approval.call(approval.PROMPT_JXA, [action, '/private/input'])
                        else:
                            approval.account_call(action, '/private/input')
                journey = fixture.Journey.__new__(fixture.Journey)
                journey.report = {}; journey.phase = 'native-os-approval'; journey.sequence = 131
                journey.consent = SimpleNamespace(progress=['submission-fenced', 'private-sentinel'])
                journey.record_error(caught.exception)
                self.assertEqual(journey.report['osApprovalFailure'], {
                    'operation': operation, 'stage': stage, 'exitCode': 0, 'progress': ['submission-fenced']})
                self.assertNotIn('private-sentinel', json.dumps(journey.report))
                self.assertNotIn('private-stderr', json.dumps(journey.report))

    def test_unknown_stage_exit_and_timeout_are_finite_without_raw_errors(self):
        cases = [
            (subprocess.CompletedProcess([], 0, '{"ok":false,"stage":"private-sentinel"}', ''), None, None, 0),
            (subprocess.CompletedProcess([], 0, '{"ok":false,"stage":{"private":"sentinel"}}', ''), None, None, 0),
            (subprocess.CompletedProcess([], 1, 'private-sentinel', 'private-stderr'), None, 'helper-exit', 1),
            (subprocess.CompletedProcess([], -11, 'private-sentinel', 'private-stderr'), None, 'helper-exit', -11),
            (subprocess.CompletedProcess([], 0, 'private-sentinel', 'private-stderr'), None, 'helper-output', 0),
            (None, subprocess.TimeoutExpired('private-sentinel', 30, output='private-output', stderr='private-stderr'), 'helper-timeout', None),
        ]
        for completed, error, stage, code in cases:
            with self.subTest(stage=stage, code=code):
                with patch.object(approval.subprocess, 'run', return_value=completed, side_effect=error):
                    with self.assertRaises(approval.ApprovalError) as caught:
                        approval.account_call('set', '/private/input')
                public = caught.exception.public_result(['password-set-started'])
                self.assertEqual(public, {'operation': 'account-password-set', 'stage': stage,
                                         'exitCode': code, 'progress': ['password-set-started'],
                                         **({'outcome': 'unknown'} if stage in {'helper-exit', 'helper-output', 'helper-timeout'} else {})})
                self.assertNotIn('private-', json.dumps(public) + str(caught.exception))


class PrivatePasswordTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(); self.addCleanup(self.temp.cleanup)
        self.home = Path(self.temp.name).resolve()
        self.private = self.home / 'Library/Caches/AmplifierSetupUI' / ('fresh-' + 'a' * 32)
        self.private.mkdir(parents=True, mode=0o700)
        self.output = self.home / 'output'; self.output.mkdir()
        self.identity = {'account': 'runner', 'uid': os.getuid(), 'home': str(self.home),
                         'fullName': 'Anka', 'runId': '123', 'attempt': '1'}
        guard = patch.object(approval, 'account', return_value=self.identity)
        guard.start(); self.addCleanup(guard.stop)
        helper = patch.object(approval, 'password_helper', return_value=Path('/owned/password-helper'))
        helper.start(); self.addCleanup(helper.stop)

    def test_private_password_cleanup_is_bound_to_original_job(self):
        consent = approval.Consent(self.private, self.output)
        previous = os.umask(0)
        try:
            approval.private_json(consent.marker, {**self.identity, 'passwordFile': str(consent.file)})
            approval.private_json(consent.file, {'password': 'private-sentinel'})
        finally: os.umask(previous)
        self.assertEqual(consent.file.stat().st_mode & 0o777, 0o600)
        keep = self.private / 'keep'; keep.write_text('keep')
        with patch.object(approval, 'account', return_value=dict(self.identity, runId='124')):
            with self.assertRaises(approval.ApprovalError): approval.cleanup(self.output)
        self.assertTrue(consent.file.exists())
        result = approval.cleanup(self.output)
        self.assertTrue(result['passwordFileRemoved'])
        self.assertEqual(keep.read_text(), 'keep')
        self.assertNotIn('private-sentinel', json.dumps(result))
        self.assertTrue(approval.cleanup(self.output)['passwordFileRemoved'])

    def test_alias_or_other_file_is_not_removed(self):
        consent = approval.Consent(self.private, self.output)
        other = self.private / 'other'; other.write_text('keep')
        approval.private_json(consent.marker, {**self.identity, 'passwordFile': str(consent.file)})
        consent.file.symlink_to(other)
        with self.assertRaises(approval.ApprovalError): approval.cleanup(self.output)
        self.assertTrue(other.exists())

    def test_unknown_or_repeated_input_has_no_effect(self):
        consent = approval.Consent(self.private, self.output)
        with patch.object(approval, 'call') as call, patch.object(approval.subprocess, 'run') as run:
            with self.assertRaises(approval.ApprovalError): consent.submit({'present': False})
            consent.attempted = True
            with self.assertRaises(approval.ApprovalError):
                consent.submit({'present': True, 'kind': 'certificate-trust', 'accountMatched': True})
        call.assert_not_called(); run.assert_not_called()

    def test_failed_journey_still_removes_password_without_claiming_vm_disposal(self):
        import qualify_host_setup_ui as fixture
        consent = approval.Consent(self.private, self.output)
        approval.private_json(consent.marker, {**self.identity, 'passwordFile': str(consent.file)})
        approval.private_json(consent.file, {'password': 'private-sentinel'})
        journey = fixture.Journey.__new__(fixture.Journey)
        journey.root = self.output; journey.private = self.private
        journey.evidence = self.output / 'evidence'; journey.evidence.mkdir()
        journey.connection = self.private / 'connection.json'; journey.connection.write_text('owned-api-input')
        journey.consent = consent; journey.created_installation = False; journey.setup_started = False
        journey.report = {'nativeUI': False, 'realModel': False, 'error': {'phase': 'native-os-approval'}}
        journey.finish()
        self.assertFalse(consent.file.exists())
        self.assertTrue(journey.report['cleanup']['osApproval']['passwordFileRemoved'])
        self.assertFalse(journey.report['cleanup']['remainingResources']['disposalObservedByThisProcess'])
        self.assertNotIn('private-sentinel', (journey.evidence / 'result.json').read_text())

    def test_password_set_failure_keeps_exact_progress_fences_replay_and_cleans_file(self):
        self.failed_submission(subprocess.CompletedProcess([], 0,
            '{"ok":false,"stage":"change-account-password","error":"private-sentinel"}', ''),
            stage='change-account-password', code=0)

    def test_password_set_signal_is_unknown_without_verify_or_prompt_replay(self):
        self.failed_submission(subprocess.CompletedProcess([], -11, 'private-sentinel', 'private-sentinel'),
                               stage='helper-exit', code=-11, unknown=True)

    def test_password_set_timeout_is_unknown_without_verify_or_prompt_replay(self):
        self.failed_submission(subprocess.TimeoutExpired('native-helper', 30, output='private-sentinel'),
                               stage='helper-timeout', code=None, unknown=True)

    def test_password_verification_refusal_does_not_submit_the_prompt(self):
        self.failed_submission(subprocess.CompletedProcess([], 0,
            '{"ok":false,"stage":"verify-account-password","failureKind":"api-refusal"}', ''),
            stage='verify-account-password', code=0, failure_action='verify', failure_kind='api-refusal')

    def failed_submission(self, outcome, *, stage, code, unknown=False, failure_action='set', failure_kind=None):
        consent = approval.Consent(self.private, self.output)
        executable = Path('/System/Library/SecurityAgent')
        original_stat = Path.stat
        original_is_file = Path.is_file

        def stat(path, *args, **kwargs):
            return SimpleNamespace(st_uid=0) if path == executable else original_stat(path, *args, **kwargs)

        def run(command, **kwargs):
            if command[0] == '/bin/ps':
                return subprocess.CompletedProcess(command, 0, str(executable) + '\n', '')
            if command[0] == '/usr/bin/codesign':
                return subprocess.CompletedProcess(command, 0, '', '')
            if command[0] == '/usr/bin/sudo' and failure_action == 'verify':
                return subprocess.CompletedProcess(command, 0,
                    '{"ok":true,"operation":"set","uid":501,"account":"runner"}', '')
            if isinstance(outcome, Exception): raise outcome
            return outcome

        prompt = {'present': True, 'kind': 'certificate-trust', 'accountMatched': True, 'pid': 42}
        with patch.object(Path, 'stat', stat), patch.object(Path, 'is_file', lambda p: p == executable or original_is_file(p)), \
                patch.object(approval.subprocess, 'run', side_effect=run) as calls:
            with self.assertRaises(approval.ApprovalError) as caught:
                consent.submit(prompt)
            count = calls.call_count
            self.assertEqual(count, 3 if failure_action == 'set' else 4)  # No operation after the failure.
            with self.assertRaises(approval.ApprovalError): consent.submit(prompt)
            self.assertEqual(calls.call_count, count)
        self.assertTrue(consent.attempted)
        self.assertEqual(caught.exception.public_result(consent.progress), {
            'operation': 'account-password-' + failure_action, 'stage': stage, 'exitCode': code,
            **({'outcome': 'unknown'} if unknown else {}),
            **({'failureKind': failure_kind} if failure_kind else {}),
            'progress': ['hosted-account-verified', 'security-agent-verified', 'submission-fenced',
                         'owner-marker-created', 'password-file-created', 'password-set-started']
                        + (['password-set-confirmed', 'password-verification-started'] if failure_action == 'verify' else [])})
        self.assertTrue(consent.file.exists())
        self.assertTrue(approval.cleanup(self.output)['passwordFileRemoved'])


class WindowPrivacyTests(unittest.TestCase):
    def test_unresolved_password_entry_never_reads_ax_or_captures_screen(self):
        import qualify_host_setup_ui as fixture
        journey = fixture.Journey.__new__(fixture.Journey)
        journey.setup_started = True; journey.approval_input_pending = True; journey.report = {}
        with patch.object(journey, 'window') as window, patch.object(journey, 'capture') as capture:
            journey.failure_snapshot()
        window.assert_not_called(); capture.assert_not_called()
        self.assertFalse(journey.report['failureSnapshot']['available'])

    def test_normal_approval_is_submitted_once_and_password_removed_before_continuing(self):
        import qualify_host_setup_ui as fixture
        journey = fixture.Journey.__new__(fixture.Journey)
        journey.private = Path('/owned/private'); journey.root = Path('/owned/output'); journey.report = {}
        prompt = {'present': True, 'kind': 'certificate-trust', 'accountMatched': True, 'pid': 42}
        with patch.object(approval, 'Consent') as factory, patch.object(approval, 'cleanup', return_value={'passwordFileRemoved': True}) as cleanup:
            consent = factory.return_value
            consent.inspect.side_effect = [prompt, {'present': False}]
            consent.submit.return_value = {'normalOSPromptSubmitted': True}
            with patch.object(fixture, 'trust_binding', return_value={}), \
                    patch.object(fixture, 'trust_progress', return_value='import-child-started'), \
                    patch.object(journey, 'window', return_value={'buttons': [{'name': 'Open Amplifier', 'enabled': True}]}), \
                    patch.object(fixture.time, 'sleep'):
                journey.approve_os_certificate()
        consent.submit.assert_called_once_with(prompt)
        cleanup.assert_called_once_with(journey.root)
        self.assertFalse(journey.approval_input_pending)
        self.assertTrue(journey.report['osApproval']['passwordFileRemoved'])


class TrustObservationTests(unittest.TestCase):
    def journey(self, *, import_at=None, prompt_at=None, recovery_at=None, succeeds=False):
        import qualify_host_setup_ui as fixture
        journey = fixture.Journey.__new__(fixture.Journey)
        journey.private = Path('/owned/private'); journey.root = Path('/owned/output'); journey.report = {}
        clock = [0.0]; submitted = []
        def patched(*args, **kwargs):
            item = patch.object(*args, **kwargs)
            value = item.start(); self.addCleanup(item.stop)
            return value
        factory = patched(approval, 'Consent')
        consent = factory.return_value
        consent.inspect.side_effect = lambda: {'present': prompt_at is not None and clock[0] >= prompt_at and not submitted}
        consent.submit.side_effect = lambda prompt: submitted.append(True) or {'normalOSPromptSubmitted': True}
        patched(approval, 'cleanup', return_value={'passwordFileRemoved': True})
        patched(fixture, 'trust_binding', return_value={})
        patched(fixture, 'trust_progress', side_effect=lambda binding: 'import-child-started'
                if import_at is not None and clock[0] >= import_at else 'recorded-before-import')
        patched(fixture.time, 'monotonic', side_effect=lambda: clock[0])
        patched(fixture.time, 'sleep', side_effect=lambda seconds: clock.__setitem__(0, clock[0] + seconds))
        def window():
            button = 'Open Amplifier' if succeeds and submitted else 'Enable secure connection'
            if recovery_at is not None and clock[0] >= recovery_at: button = 'Check connection again'
            return {'buttons': [{'name': button, 'enabled': button != 'Enable secure connection'}]}
        patched(journey, 'window', side_effect=window)
        return fixture, journey, consent, clock

    def test_native_validation_can_precede_prompt_beyond_thirty_seconds_without_replay(self):
        _, journey, consent, clock = self.journey(import_at=45, prompt_at=45, succeeds=True)
        journey.approve_os_certificate()
        consent.submit.assert_called_once()
        self.assertGreater(clock[0], 30)
        self.assertEqual(journey.report['osApprovalObservation']['outcome'], 'native-ready')
        self.assertEqual([x['stage'] for x in journey.report['osApprovalObservation']['stages']],
                         ['recorded-before-import', 'import-child-started'])

    def test_native_recovery_is_terminal_without_second_enable_or_prompt(self):
        fixture, journey, consent, clock = self.journey(recovery_at=3)
        with self.assertRaisesRegex(fixture.QualificationFailure, 'requires recovery'):
            journey.approve_os_certificate()
        consent.submit.assert_not_called()
        self.assertEqual(clock[0], 3)
        self.assertEqual(journey.report['osApprovalObservation']['outcome'], 'native-recovery-required')

    def test_busy_native_preparation_stays_unknown_at_its_bounded_deadline(self):
        fixture, journey, consent, clock = self.journey()
        with self.assertRaisesRegex(fixture.QualificationFailure, 'bounded observation'):
            journey.approve_os_certificate()
        consent.submit.assert_not_called()
        self.assertEqual(clock[0], fixture.TRUST_PRE_IMPORT_SECONDS)
        self.assertEqual(journey.report['osApprovalObservation']['outcome'], 'unconfirmed')

    def test_recorded_import_child_has_its_own_finite_lifetime(self):
        fixture, journey, consent, clock = self.journey(import_at=10)
        with self.assertRaises(fixture.QualificationFailure): journey.approve_os_certificate()
        consent.submit.assert_not_called()
        self.assertEqual(clock[0], 10 + fixture.TRUST_IMPORT_SECONDS)

    def test_matching_prompt_without_owned_import_record_receives_no_input(self):
        fixture, journey, consent, _ = self.journey(prompt_at=0)
        with self.assertRaises(fixture.QualificationFailure): journey.approve_os_certificate()
        consent.submit.assert_not_called()

    def test_reappeared_prompt_stays_private_and_is_not_submitted_again(self):
        fixture, journey, consent, clock = self.journey(import_at=0, prompt_at=0)
        consent.inspect.side_effect = lambda: {'present': clock[0] < .5 or clock[0] >= 1}
        with self.assertRaises(fixture.QualificationFailure): journey.approve_os_certificate()
        consent.submit.assert_called_once()
        self.assertTrue(journey.approval_input_pending)
        self.assertEqual(journey.report['osApprovalObservation']['outcome'], 'unconfirmed')

    def test_native_record_is_bound_to_exact_installation_and_leaf_without_signaling(self):
        import qualify_host_setup_ui as fixture
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            binding = {'root': root, 'key': 'local:/owned/installation', 'hostnames': {'localhost'},
                       'certificateSHA256': 'a' * 64}
            self.assertEqual(fixture.trust_progress(binding), 'not-recorded')
            record = {'schemaVersion': 1, 'key': binding['key'], 'hostname': 'localhost',
                      'certificateSHA256': binding['certificateSHA256'], 'settled': True}
            (root / 'operation.json').write_text(json.dumps(record))
            self.assertEqual(fixture.trust_progress(binding), 'recorded-before-import')
            record['settled'] = False
            (root / 'operation.json').write_text(json.dumps(record))
            self.assertEqual(fixture.trust_progress(binding), 'import-admitted')
            (root / 'active.pid').touch()
            self.assertEqual(fixture.trust_progress(binding), 'import-admitted')
            (root / 'active.pid').write_text('42\n')
            with patch.object(os, 'kill') as signal:
                self.assertEqual(fixture.trust_progress(binding), 'import-child-started')
            signal.assert_not_called()
            record['certificateSHA256'] = 'b' * 64
            (root / 'operation.json').write_text(json.dumps(record))
            with self.assertRaises(fixture.QualificationFailure): fixture.trust_progress(binding)


class NativeBuildBindingTests(unittest.TestCase):
    def build(self, root):
        def compile(command, **options):
            self.assertEqual(command[:6], ['/usr/bin/xcrun', 'swiftc', '-framework', 'Foundation', '-framework', 'OpenDirectory'])
            self.assertEqual(command[-2], '-o')
            Path(command[-1]).write_bytes(b'owned-native-test-executable')
        with patch.object(approval.platform, 'system', return_value='Darwin'), \
                patch.object(approval.subprocess, 'run', side_effect=compile):
            return approval.compile_password_helper(root)

    def test_compiled_source_binary_and_private_receipt_remain_bound(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve() / 'native'
            helper = self.build(root)
            self.assertEqual(approval.verified_password_helper(root), helper)
            for path in (helper, root / 'build.json'):
                saved = path.read_bytes()
                path.write_bytes(saved + b'changed')
                with self.assertRaises((approval.ApprovalError, ValueError)):
                    approval.verified_password_helper(root)
                path.write_bytes(saved)
            with patch.object(approval, 'digest', return_value='changed'):
                with self.assertRaises(approval.ApprovalError): approval.verified_password_helper(root)
            helper.chmod(0o777)
            with self.assertRaises(approval.ApprovalError): approval.verified_password_helper(root)

    def test_existing_build_or_alias_is_not_overwritten_or_invoked(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve() / 'native'
            helper = self.build(root)
            with self.assertRaises(FileExistsError): self.build(root)
            alias = root.parent / 'alias'; alias.symlink_to(root, target_is_directory=True)
            with self.assertRaises(approval.ApprovalError): approval.verified_password_helper(alias)
            other = root.parent / 'other'; helper.rename(other); helper.symlink_to(other)
            with self.assertRaises(approval.ApprovalError): approval.verified_password_helper(root)

    def test_existing_workflows_compile_before_any_installer_or_api_key_effect(self):
        repository = Path(__file__).resolve().parents[1]
        workflow = (repository / '.github/workflows/host-setup-ui.yml').read_text()
        compile_at = workflow.index('python3 scripts/hosted_os_approval.py compile')
        self.assertLess(compile_at, workflow.index('actions/download-artifact@'))
        self.assertLess(compile_at, workflow.index('CONSUMER_QUALIFICATION_OPENAI_API_KEY:'))
        checks = (repository / '.github/workflows/checks.yml').read_text()
        self.assertIn("python3 -m unittest discover -s scripts -p 'test_*.py'", checks)


@unittest.skipUnless(sys.platform == 'darwin', 'Requires actual macOS Swift and OpenDirectory')
class NativeHelperTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temporary = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.temporary.cleanup)
        # Compile on the existing macOS checks runner, never operate on an
        # account here. The GUI workflow's early compile is reused if present.
        existing = Path(os.environ.get('RUNNER_TEMP', cls.temporary.name)).resolve() / 'host-setup-os-approval'
        cls.helper = (approval.verified_password_helper(existing) if existing.exists() else
                      approval.compile_password_helper(Path(cls.temporary.name).resolve() / 'native'))

    def test_real_native_binary_refuses_bad_operations_and_paths_before_account_effects(self):
        for args in ([], ['unknown', '/private/nonexistent'], ['set', '/private/nonexistent'],
                     ['verify', '/private/nonexistent'], ['set', '/private/nonexistent', 'extra']):
            with self.subTest(args=args):
                completed = subprocess.run([str(self.helper), *args], capture_output=True, text=True, timeout=10)
                self.assertEqual(completed.returncode, 0)
                self.assertEqual(completed.stderr, '')
                self.assertEqual(json.loads(completed.stdout),
                                 {'ok': False, 'stage': 'private-input', 'failureKind': 'validation-refusal'})


@unittest.skipUnless(shutil.which('node'), 'Node checks actual JXA control flow')
class PromptTests(unittest.TestCase):
    def exercise(self, *, text='You are making changes to your Certificate Trust Settings.',
                 account='Anka', secure_count=1, expected_pid='42', processes=1):
        harness = r'''
global.ObjC={import:()=>{}}; global.delay=()=>{};
let clicks=0,typed=0,secretReads=0,focused=false;
const secure={role:()=> 'AXTextField',subrole:()=> 'AXSecureTextField',
 value:()=>{throw Error('Secure value must never be read')},uiElements:()=>[],
 click:()=>{focused=true},focused:()=>focused};
const user={role:()=> 'AXTextField',subrole:()=> 'AXStandardTextField',value:()=>USER,uiElements:()=>[]};
const button=name=>({role:()=> 'AXButton',name:()=>name,enabled:()=>true,uiElements:()=>[],click:()=>{clicks++}});
const text=value=>({role:()=> 'AXStaticText',value:()=>value,uiElements:()=>[]});
const window={role:()=> 'AXWindow',uiElements:()=>[text(TEXT),text('Enter your password to allow this.'),
 user,...Array(COUNT).fill(secure),button('Update Settings'),button('Cancel')]};
const process={unixId:()=>42,windows:()=>[window]};
global.Application=()=>({applicationProcesses:{whose:()=>()=>Array(PROCESSES).fill(process)},
 keystroke:value=>{if(value!=='private-sentinel')throw Error('wrong input');typed++}});
'''.replace('USER', json.dumps(account)).replace('TEXT', json.dumps(text)).replace('COUNT', str(secure_count)).replace('PROCESSES', str(processes))
        tail = "try{const result=authorization(" + json.dumps(['submit', expected_pid, '/private/input', 'runner', 'Anka'])
        tail += ",()=>{secretReads++;return 'private-sentinel'});console.log(JSON.stringify({result,clicks,typed,secretReads}));}"
        tail += "catch(error){console.log(JSON.stringify({error:error.message,clicks,typed,secretReads}));}"
        done = subprocess.run(['node', '-'], input=harness + approval.PROMPT_JXA + tail, text=True, capture_output=True, check=True)
        return json.loads(done.stdout)

    def test_exact_prompt_gets_one_normal_input_without_reading_secure_value(self):
        value = self.exercise()
        self.assertTrue(value['result']['submitted'])
        self.assertEqual((value['typed'], value['clicks'], value['secretReads']), (1, 1, 1))
        self.assertNotIn('private-sentinel', json.dumps(value))

    def test_unrelated_ambiguous_or_changed_prompt_receives_no_input(self):
        for change in [{'text': 'Unlock the login keychain.'}, {'account': 'Another person'},
                       {'secure_count': 2}, {'expected_pid': '43'}, {'processes': 2}]:
            with self.subTest(change=change):
                result = self.exercise(**change)
                self.assertIn('error', result)
                self.assertEqual((result['typed'], result['clicks'], result['secretReads']), (0, 0, 0))


if __name__ == '__main__': unittest.main()
