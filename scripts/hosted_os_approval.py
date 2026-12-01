"""Normal certificate consent for the opted-in, disposable hosted Mac account.

This is a test fixture, never an installer dependency. It changes only that
job's runner account password, then types it into the real certificate prompt.
It never imports trust, changes authorization policy, or resets a keychain.
The opt-in and identity checks prevent accidental use; the selected hosted
workflow, not those environment variables alone, supplies the disposable VM.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import pwd
import re
import secrets
import stat
import subprocess


OPERATIONS = frozenset({'account-password-set', 'account-password-verify',
                        'certificate-prompt-inspect', 'certificate-prompt-submit'})
PASSWORD_STAGES = frozenset({'private-input', 'local-account-identity',
                            'change-account-password', 'verify-account-password'})
UI_STAGES = frozenset({'certificate-approval-ui'})
TRANSPORT_STAGES = frozenset({'helper-exit', 'helper-output', 'helper-timeout', 'helper-start'})
FAILURE_KINDS = frozenset({'api-refusal', 'validation-refusal'})
ERROR_DOMAINS = frozenset({'com.apple.OpenDirectory'})
PROGRESS = ('hosted-account-verified', 'security-agent-verified', 'submission-fenced',
            'owner-marker-created', 'password-file-created', 'password-set-started',
            'password-set-confirmed', 'password-verification-started', 'password-verified',
            'prompt-submission-started', 'prompt-submission-confirmed')


class ApprovalError(ValueError):
    def __init__(self, message, *, operation=None, stage=None, exit_code=None,
                 failure_kind=None, error_domain=None, error_code=None):
        super().__init__(message)
        self.operation = operation if operation in OPERATIONS else None
        allowed = PASSWORD_STAGES if self.operation in {'account-password-set', 'account-password-verify'} else UI_STAGES
        self.stage = stage if isinstance(stage, str) and stage in allowed | TRANSPORT_STAGES else None
        self.exit_code = exit_code if type(exit_code) is int and -255 <= exit_code <= 255 else None
        self.failure_kind = failure_kind if isinstance(failure_kind, str) and failure_kind in FAILURE_KINDS else None
        self.error_domain = error_domain if isinstance(error_domain, str) and error_domain in ERROR_DOMAINS else None
        self.error_code = error_code if type(error_code) is int and -(2**31) <= error_code < 2**31 else None

    def public_result(self, progress):
        # Only fixed source-owned words and a finite process status leave here.
        result = {'operation': self.operation, 'stage': self.stage, 'exitCode': self.exit_code,
                  'progress': [step for step in PROGRESS if step in progress]}
        if self.stage in {'helper-exit', 'helper-timeout', 'helper-output'}:
            result['outcome'] = 'unknown'
        if self.failure_kind:
            result['failureKind'] = self.failure_kind
        if self.failure_kind == 'api-refusal' and self.error_domain and self.error_code is not None:
            result.update(errorDomain=self.error_domain, errorCode=self.error_code)
        return result


def require(condition, message):
    if not condition:
        raise ApprovalError(message)


def account(environment=None, *, system=None, entry=None, console_uid=None):
    env = os.environ if environment is None else environment
    entry = pwd.getpwuid(os.getuid()) if entry is None else entry
    system = platform.system() if system is None else system
    console_uid = Path('/dev/console').stat().st_uid if console_uid is None else console_uid
    require(system == 'Darwin' and entry.pw_uid == console_uid == 501
            and entry.pw_name == 'runner' and entry.pw_dir == '/Users/runner'
            and env.get('GITHUB_ACTIONS') == 'true'
            and env.get('RUNNER_ENVIRONMENT') == 'github-hosted'
            and env.get('RUNNER_OS') == 'macOS'
            and env.get('AMPLIFIER_HOST_SETUP_UI') == '1'
            and env.get('AMPLIFIER_HOST_SETUP_OS_APPROVAL') == '1'
            and re.fullmatch(r'[1-9][0-9]*', env.get('GITHUB_RUN_ID', ''))
            and re.fullmatch(r'[1-9][0-9]*', env.get('GITHUB_RUN_ATTEMPT', '')),
            'OS approval requires this opted-in disposable runner account')
    home = Path(entry.pw_dir)
    require(home.resolve() == home and Path.home() == home,
            'The signed-in hosted account home changed')
    require(bool(entry.pw_gecos.split(',')[0]), 'The hosted account display name is unavailable')
    return {'account': entry.pw_name, 'uid': entry.pw_uid, 'home': str(home),
            'fullName': entry.pw_gecos.split(',')[0],
            'runId': env['GITHUB_RUN_ID'], 'attempt': env['GITHUB_RUN_ATTEMPT']}


# Inspect only the exact certificate-consent prompt. Never read a secure field's
# value, return a generic AX dump, or include the password in script arguments.
PROMPT_JXA = r'''
ObjC.import('Foundation');
function authorization(argv, readPassword) {
  const se = Application('System Events');
  const processes = se.applicationProcesses.whose({bundleIdentifier:'com.apple.SecurityAgent'})();
  if (processes.length === 0) return {present:false};
  if (processes.length !== 1) throw Error('ambiguous authorization process');
  const p = processes[0], windows = p.windows();
  if (windows.length === 0) return {present:false};
  if (windows.length !== 1 || (argv[1] && p.unixId() !== Number(argv[1]))) throw Error('authorization process changed');
  const texts = [], secure = [], users = [], update = [], cancel = [];
  let count = 0;
  function visit(e) {
    if (++count > 150) throw Error('unexpected authorization tree');
    const role = e.role();
    if (role === 'AXTextField') {
      if (e.subrole() === 'AXSecureTextField') secure.push(e);
      else users.push(e);
    } else if (role === 'AXStaticText') texts.push(String(e.value()).replace(/\s+/g,' ').trim());
    else if (role === 'AXButton') {
      if (e.name() === 'Update Settings') update.push(e);
      if (e.name() === 'Cancel') cancel.push(e);
    }
    for (const child of e.uiElements()) visit(child);
  }
  visit(windows[0]);
  if (!texts.includes('You are making changes to your Certificate Trust Settings.') ||
      !texts.includes('Enter your password to allow this.') || secure.length !== 1 || users.length !== 1 ||
      ![argv[3],argv[4]].includes(users[0].value()) || update.length !== 1 || cancel.length !== 1 ||
      !cancel[0].enabled()) throw Error('not the owned certificate-trust prompt');
  const result = {present:true,pid:p.unixId(),kind:'certificate-trust',accountMatched:true};
  if (argv[0] === 'submit') {
    p.frontmost = true;
    secure[0].click();
    if (!secure[0].focused()) throw Error('secure field did not receive focus');
    se.keystroke(readPassword(argv[2]));
    delay(.3);
    if (!update[0].enabled()) throw Error('approval did not become available');
    update[0].click(); result.submitted = true;
  } else if (argv[0] !== 'inspect') throw Error('unknown authorization action');
  return result;
}
function run(argv) {
  try {
    return JSON.stringify({ok:true, ...authorization(argv, function(path) {
      const value = JSON.parse(ObjC.unwrap($.NSString.stringWithContentsOfFileEncodingError(path, $.NSUTF8StringEncoding, Ref())));
      if (value.account !== argv[3] || value.fullName !== argv[4] || value.uid !== 501 ||
          !/^Aa1![a-f0-9]{56}$/.test(value.password)) throw Error('private input changed');
      return value.password;
    })});
  } catch (_) { return JSON.stringify({ok:false, stage:'certificate-approval-ui'}); }
}
'''


def helper_result(command, operation, *, script=None, timeout=30):
    options = {'capture_output': True, 'text': True, 'timeout': timeout}
    if script is not None:
        options['input'] = script
    try:
        completed = subprocess.run(command, **options)
    except subprocess.TimeoutExpired:
        raise ApprovalError('Owned OS approval result is unknown; do not replay it',
                            operation=operation, stage='helper-timeout') from None
    except OSError:
        raise ApprovalError('Owned OS approval helper did not start',
                            operation=operation, stage='helper-start') from None
    if completed.returncode != 0:
        raise ApprovalError('Owned OS approval result is unknown; do not replay it',
                            operation=operation, stage='helper-exit', exit_code=completed.returncode)
    try:
        if len(completed.stdout) > 4096:
            raise ValueError()
        result = json.loads(completed.stdout)
        if not isinstance(result, dict):
            raise ValueError()
    except ValueError:
        raise ApprovalError('Owned OS approval result is unknown; do not replay it',
                            operation=operation, stage='helper-output', exit_code=completed.returncode) from None
    if result.get('ok') is not True:
        # Preserve only a fixed stage, never raw subprocess output or errors.
        raise ApprovalError('Owned OS approval helper did not confirm its operation',
                            operation=operation, stage=result.get('stage'), exit_code=completed.returncode,
                            failure_kind=result.get('failureKind'), error_domain=result.get('errorDomain'),
                            error_code=result.get('errorCode'))
    return result


def call(script, args, *, timeout=30):
    require(script == PROMPT_JXA and args and args[0] in {'inspect', 'submit'},
            'Unknown certificate prompt operation')
    command = ['/usr/bin/osascript', '-l', 'JavaScript', '-', *map(str, args)]
    return helper_result(command, 'certificate-prompt-' + args[0], script=script, timeout=timeout)


PASSWORD_SOURCE = Path(__file__).resolve().with_name('hosted_account_password.swift')


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def verified_password_helper(directory):
    directory = Path(directory)
    require(directory.is_absolute() and directory.resolve() == directory,
            'Native OS approval helper folder changed')
    facts = directory.lstat()
    require(stat.S_ISDIR(facts.st_mode) and facts.st_uid == os.getuid()
            and facts.st_mode & 0o777 == 0o700, 'Native OS approval helper folder is not owned')
    helper = directory / 'password-helper'
    receipt = directory / 'build.json'
    for path, mode in ((helper, 0o700), (receipt, 0o600)):
        facts = path.lstat()
        require(stat.S_ISREG(facts.st_mode) and facts.st_uid == os.getuid() and facts.st_nlink == 1
                and facts.st_mode & 0o777 == mode and path.resolve() == path,
                'Native OS approval helper input changed')
    require(receipt.stat().st_size <= 4096, 'Native OS approval helper receipt is not bounded')
    expected = {'schemaVersion': 1, 'sourceSHA256': digest(PASSWORD_SOURCE), 'binarySHA256': digest(helper)}
    require(json.loads(receipt.read_text()) == expected, 'Native OS approval helper no longer matches its source')
    return helper


def compile_password_helper(directory):
    # No account or credential operation occurs while compiling. The ordinary
    # macOS tooling checks exercise this before any installer or API-key step.
    require(platform.system() == 'Darwin', 'The native OS approval helper requires macOS')
    directory = Path(directory)
    require(directory.is_absolute() and directory.resolve() == directory,
            'Compile the OS approval helper in an owned absolute folder')
    directory.mkdir(mode=0o700)
    helper = directory / 'password-helper'
    subprocess.run(['/usr/bin/xcrun', 'swiftc', '-framework', 'Foundation', '-framework', 'OpenDirectory',
                    str(PASSWORD_SOURCE), '-o', str(helper)], check=True, timeout=120)
    helper.chmod(0o700)
    private_json(directory / 'build.json', {'schemaVersion': 1, 'sourceSHA256': digest(PASSWORD_SOURCE),
                                          'binarySHA256': digest(helper)})
    return verified_password_helper(directory)


def password_helper():
    return verified_password_helper(Path(os.environ['RUNNER_TEMP']).resolve() / 'host-setup-os-approval')


def account_call(action, path):
    require(action in {'set', 'verify'}, 'Unknown account password operation')
    account()  # Recheck disposable-host opt-in before either native invocation.
    try:
        helper = password_helper()
    except (ApprovalError, OSError, KeyError, ValueError):
        raise ApprovalError('The compiled native OS approval helper was not verified',
                            operation='account-password-' + action, stage='helper-start') from None
    command = (['/usr/bin/sudo', '-n'] if action == 'set' else []) + [str(helper), action, str(path)]
    result = helper_result(command, 'account-password-' + action)
    if result != {'ok': True, 'operation': action, 'uid': 501, 'account': 'runner'}:
        raise ApprovalError('Native account password result is unknown; do not replay it',
                            operation='account-password-' + action, stage='helper-output')
    return result


def private_json(path, value):
    descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    with os.fdopen(descriptor, 'w') as stream:
        json.dump(value, stream)


class Consent:
    def __init__(self, private, output):
        self.identity = account()
        self.private = Path(private)
        require(self.private.parent == Path(self.identity['home']) / 'Library/Caches/AmplifierSetupUI'
                and re.fullmatch(r'fresh-[a-f0-9]{32}', self.private.name)
                and self.private.resolve() == self.private,
                'OS approval requires the owned fresh trial folder')
        facts = self.private.stat()
        require(facts.st_uid == self.identity['uid'] and stat.S_ISDIR(facts.st_mode) and facts.st_mode & 0o777 == 0o700,
                'OS approval trial folder is not private')
        self.file = self.private / 'os-approval-password.json'
        self.marker = Path(output) / 'os-approval-owner.json'
        self.attempted = False
        self.progress = ['hosted-account-verified']

    def inspect(self):
        return call(PROMPT_JXA, ['inspect', '', '', self.identity['account'], self.identity['fullName']])

    def submit(self, prompt):
        require(not self.attempted and prompt.get('present') is True
                and prompt.get('kind') == 'certificate-trust' and prompt.get('accountMatched') is True,
                'A fresh exact certificate approval is required')
        require(account() == self.identity, 'The signed-in account changed')
        pid = prompt['pid']
        process = subprocess.run(['/bin/ps', '-p', str(pid), '-o', 'comm='],
                                 capture_output=True, text=True, check=True, timeout=10)
        executable = Path(process.stdout.strip())
        require(executable.is_absolute() and executable.is_relative_to('/System/Library')
                and '..' not in executable.parts and executable.name == 'SecurityAgent'
                and executable.is_file() and executable.stat().st_uid == 0,
                'The certificate approval is not Apple SecurityAgent')
        subprocess.run(['/usr/bin/codesign', '--verify', '--strict',
                        '-R=anchor apple and identifier "com.apple.SecurityAgent"', str(executable)],
                       capture_output=True, check=True, timeout=20)
        self.progress.append('security-agent-verified')
        self.attempted = True  # Fences all password/UI effects before the first one.
        self.progress.append('submission-fenced')
        private_json(self.marker, {**self.identity, 'passwordFile': str(self.file)})
        self.progress.append('owner-marker-created')
        private_json(self.file, {**self.identity, 'password': 'Aa1!' + secrets.token_hex(28)})
        self.progress.extend(['password-file-created', 'password-set-started'])
        account_call('set', self.file)
        self.progress.extend(['password-set-confirmed', 'password-verification-started'])
        account_call('verify', self.file)
        self.progress.extend(['password-verified', 'prompt-submission-started'])
        result = call(PROMPT_JXA, ['submit', str(pid), self.file,
                                 self.identity['account'], self.identity['fullName']])
        require(result.get('submitted') is True, 'Normal OS approval input was not confirmed')
        self.progress.append('prompt-submission-confirmed')
        return {'normalOSPromptSubmitted': True, 'accountPasswordVerified': True,
                'progress': list(self.progress),
                'accountPasswordDisposition': 'Owned disposable runner account; removed with that VM',
                'trustOrPolicyBypass': False, 'keychainOperationPerformed': False}


def cleanup(output):
    identity = account()
    marker = Path(output) / 'os-approval-owner.json'
    if not marker.exists():
        return {'ok': True, 'passwordFileRemoved': True, 'passwordNotCreated': True}
    info = marker.lstat()
    require(marker.resolve() == marker and stat.S_ISREG(info.st_mode) and info.st_uid == identity['uid']
            and info.st_nlink == 1 and info.st_mode & 0o777 == 0o600 and info.st_size < 4096,
            'The OS approval cleanup receipt changed')
    saved = json.loads(marker.read_text())
    require(all(saved.get(key) == value for key, value in identity.items()),
            'OS approval belongs to another job or account')
    path = Path(saved['passwordFile'])
    require(path.parent.parent == Path(identity['home']) / 'Library/Caches/AmplifierSetupUI'
            and re.fullmatch(r'fresh-[a-f0-9]{32}', path.parent.name)
            and path.name == 'os-approval-password.json' and path.resolve() == path,
            'OS approval cleanup path changed')
    if path.exists():
        info = path.lstat()
        require(stat.S_ISREG(info.st_mode) and info.st_uid == identity['uid'] and info.st_nlink == 1
                and info.st_mode & 0o777 == 0o600, 'OS approval password is not the owned private file')
        path.unlink()
    return {'ok': True, 'passwordFileRemoved': not path.exists(),
            'accountPasswordDisposition': 'Owned disposable runner account; removed with that VM'}


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description='Compile the hosted account-password test helper; no account effects')
    parser.add_argument('action', choices=['compile'])
    parser.add_argument('--output', type=Path, required=True)
    arguments = parser.parse_args()
    compiled = compile_password_helper(arguments.output.resolve())
    print((compiled.parent / 'build.json').read_text())
