import json
import os
from pathlib import Path
import shutil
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

    def test_password_does_not_enter_arguments_environment_or_error_logs(self):
        with patch.object(approval.subprocess, 'run', return_value=subprocess.CompletedProcess([], 0, '{"ok":true}', '')) as run:
            approval.call(approval.PASSWORD_JXA, ['set', '/private/password.json'], elevated=True)
        command = run.call_args.args[0]; options = run.call_args.kwargs
        self.assertEqual(command[:5], ['/usr/bin/sudo', '-n', '/usr/bin/osascript', '-l', 'JavaScript'])
        self.assertEqual(command[-2:], ['set', '/private/password.json'])
        self.assertEqual(options['input'], approval.PASSWORD_JXA)
        self.assertNotIn('env', options)
        with patch.object(approval.subprocess, 'run', return_value=subprocess.CompletedProcess([], 1, 'secret-sentinel', 'secret-sentinel')):
            with self.assertRaises(approval.ApprovalError) as failure:
                approval.call(approval.PASSWORD_JXA, ['set', '/private/password.json'])
        self.assertNotIn('secret-sentinel', str(failure.exception))


class DiagnosticTests(unittest.TestCase):
    def test_only_fixed_failure_kind_and_od_numeric_error_reach_result(self):
        for details, expected in [
            ({'failureKind': 'api-refusal', 'errorDomain': 'com.apple.OpenDirectory', 'errorCode': 5000},
             {'failureKind': 'api-refusal', 'errorDomain': 'com.apple.OpenDirectory', 'errorCode': 5000}),
            ({'failureKind': 'api-refusal', 'errorDomain': 'private-sentinel', 'errorCode': 5000},
             {'failureKind': 'api-refusal'}),
            ({'failureKind': 'api-refusal', 'errorDomain': 'com.apple.OpenDirectory', 'errorCode': 2**50},
             {'failureKind': 'api-refusal'}),
            ({'failureKind': 'bridge-exception', 'errorDomain': 'com.apple.OpenDirectory', 'errorCode': 5000},
             {'failureKind': 'bridge-exception'}),
            ({'failureKind': {'private': 'sentinel'}, 'errorDomain': ['private-sentinel'], 'errorCode': True}, {}),
        ]:
            output = json.dumps({'ok': False, 'stage': 'change-account-password', **details,
                                 'description': 'private-sentinel', 'userInfo': {'password': 'private-sentinel'}})
            with self.subTest(details=details), patch.object(approval.subprocess, 'run',
                    return_value=subprocess.CompletedProcess([], 0, output, 'private-stderr')):
                with self.assertRaises(approval.ApprovalError) as caught:
                    approval.call(approval.PASSWORD_JXA, ['set', '/private/input'])
            result = caught.exception.public_result([])
            self.assertEqual(result, {'operation': 'account-password-set', 'stage': 'change-account-password',
                                     'exitCode': 0, 'progress': [], **expected})
            self.assertNotIn('private-', json.dumps(result))

    def test_fixed_helper_stage_reaches_final_result_without_raw_output(self):
        import qualify_host_setup_ui as fixture
        for script, action, stage, operation in [
            (approval.PASSWORD_JXA, 'set', 'change-account-password', 'account-password-set'),
            (approval.PASSWORD_JXA, 'verify', 'verify-account-password', 'account-password-verify'),
            (approval.PROMPT_JXA, 'submit', 'certificate-approval-ui', 'certificate-prompt-submit')]:
            with self.subTest(action=action):
                output = json.dumps({'ok': False, 'stage': stage, 'error': 'private-sentinel'})
                with patch.object(approval.subprocess, 'run', return_value=subprocess.CompletedProcess([], 0, output, 'private-stderr')):
                    with self.assertRaises(approval.ApprovalError) as caught:
                        approval.call(script, [action, '/private/input'])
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
            (subprocess.CompletedProcess([], 0, 'private-sentinel', 'private-stderr'), None, 'helper-output', 0),
            (None, subprocess.TimeoutExpired('private-sentinel', 30, output='private-output', stderr='private-stderr'), 'helper-timeout', None),
        ]
        for completed, error, stage, code in cases:
            with self.subTest(stage=stage, code=code):
                with patch.object(approval.subprocess, 'run', return_value=completed, side_effect=error):
                    with self.assertRaises(approval.ApprovalError) as caught:
                        approval.call(approval.PASSWORD_JXA, ['set', '/private/input'])
                public = caught.exception.public_result(['password-set-started'])
                self.assertEqual(public, {'operation': 'account-password-set', 'stage': stage,
                                         'exitCode': code, 'progress': ['password-set-started']})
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
            return subprocess.CompletedProcess(command, 0,
                '{"ok":false,"stage":"change-account-password","error":"private-sentinel"}', '')

        prompt = {'present': True, 'kind': 'certificate-trust', 'accountMatched': True, 'pid': 42}
        with patch.object(Path, 'stat', stat), patch.object(Path, 'is_file', lambda p: p == executable or original_is_file(p)), \
                patch.object(approval.subprocess, 'run', side_effect=run) as calls:
            with self.assertRaises(approval.ApprovalError) as caught:
                consent.submit(prompt)
            count = calls.call_count
            with self.assertRaises(approval.ApprovalError): consent.submit(prompt)
            self.assertEqual(calls.call_count, count)
        self.assertTrue(consent.attempted)
        self.assertEqual(caught.exception.public_result(consent.progress), {
            'operation': 'account-password-set', 'stage': 'change-account-password', 'exitCode': 0,
            'progress': ['hosted-account-verified', 'security-agent-verified', 'submission-fenced',
                         'owner-marker-created', 'password-file-created', 'password-set-started']})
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


@unittest.skipUnless(shutil.which('node'), 'Node checks actual password JXA control flow')
class PasswordBridgeTests(unittest.TestCase):
    def exercise(self, *, change='success', verify='success', action='set',
                 domain='com.apple.OpenDirectory', code='5000'):
        options = json.dumps({'change': change, 'verify': verify, 'action': action, 'domain': domain, 'code': code})
        harness = r'''
const options=OPTIONS, boxedNil={}; let changes=0, verifies=0;
global.ObjC={import:()=>{},unwrap:value=>value,deepUnwrap:value=>value}; global.Ref=()=>[];
global.$=function(value){return arguments.length===0?boxedNil:{stringByResolvingSymlinksInPath:value}};
const account={account:'runner',uid:501,home:'/Users/runner',fullName:'Anka',password:'Aa1!'+'a'.repeat(56)};
function apiError(){return {domain:options.domain,code:options.code,
 get localizedDescription(){throw Error('private-description must not be read')},
 get userInfo(){throw Error('private-userInfo must not be read')}}}
function outcome(mode,error){
 if(mode==='exception')throw Error('private-sentinel bridge message');
 if(mode==='refusal'){error[0]=apiError();return false}
 if(mode==='empty-error')return false;
 return true;
}
const record={recordName:'runner',valuesForAttributeError:key=>({uid:['501'],home:['/Users/runner'],name:['Anka']})[key],
 changePasswordToPasswordError:(old,password,error)=>{if(old!==boxedNil)throw Error('Expected explicit boxed nil');changes++;return outcome(options.change,error)},
 verifyPasswordError:(password,error)=>{verifies++;return outcome(options.verify,error)}};
Object.assign($,{
 NSFileManager:{defaultManager:{attributesOfItemAtPathError:()=>({NSFileType:'NSFileTypeRegular',
 NSFileOwnerAccountID:501,NSFilePosixPermissions:384,NSFileReferenceCount:1,NSFileSize:512})}},
 NSString:{stringWithContentsOfFileEncodingError:()=>JSON.stringify(account)},
 NSUTF8StringEncoding:4,ODNode:{nodeWithSessionNameError:()=>({recordWithRecordTypeNameAttributesError:()=>record})},
 ODSession:{defaultSession:{}},kODRecordTypeUsers:'users',kODAttributeTypeUniqueID:'uid',
 kODAttributeTypeNFSHomeDirectory:'home',kODAttributeTypeFullName:'name',
 NSProcessInfo:{processInfo:{environment:{objectForKey:key=>({SUDO_USER:'runner',SUDO_UID:'501'})[key]}}},
 NSUserName:()=> 'runner'});
'''.replace('OPTIONS', options)
        tail = r'''
const result=JSON.parse(run([options.action,'/Users/runner/Library/Caches/AmplifierSetupUI/fresh-'+'a'.repeat(32)+'/os-approval-password.json']));
console.log(JSON.stringify({result,changes,verifies}));
'''
        done = subprocess.run(['node', '-'], input=harness + approval.PASSWORD_JXA + tail,
                              text=True, capture_output=True, check=True)
        self.assertNotIn('private-', done.stdout)
        self.assertNotIn('Aa1!', done.stdout)
        return json.loads(done.stdout)

    def test_change_uses_explicit_boxed_nil_and_verify_does_not_change_password(self):
        changed = self.exercise()
        self.assertTrue(changed['result']['ok'])
        self.assertEqual((changed['changes'], changed['verifies']), (1, 1))
        verified = self.exercise(action='verify')
        self.assertTrue(verified['result']['ok'])
        self.assertEqual((verified['changes'], verified['verifies']), (0, 1))

    def test_api_refusal_and_bridge_exception_are_distinct_without_raw_error(self):
        for mode, kind in [('refusal', 'api-refusal'), ('exception', 'bridge-exception')]:
            value = self.exercise(change=mode)
            expected = {'ok': False, 'stage': 'change-account-password', 'failureKind': kind}
            if mode == 'refusal': expected.update(errorDomain='com.apple.OpenDirectory', errorCode=5000)
            self.assertEqual(value['result'], expected)
            self.assertEqual((value['changes'], value['verifies']), (1, 0))
        value = self.exercise(verify='refusal')
        self.assertEqual(value['result']['stage'], 'verify-account-password')
        self.assertEqual(value['result']['failureKind'], 'api-refusal')

    def test_absent_unknown_or_nonfinite_errors_do_not_escape(self):
        for options in [{'change': 'empty-error'}, {'change': 'refusal', 'domain': 'private-domain'},
                        {'change': 'refusal', 'code': 'not-a-number'}, {'change': 'refusal', 'code': str(2**50)}]:
            with self.subTest(options=options):
                self.assertEqual(self.exercise(**options)['result'],
                    {'ok': False, 'stage': 'change-account-password', 'failureKind': 'api-refusal'})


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
