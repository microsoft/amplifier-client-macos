"""Actual signed Setup interaction, only in an opted-in disposable macOS VM.

Unified owns fixture state, real provider calls and product cleanup. This file
owns provenance, the native window and the observable GUI journey. It cannot
report success from a backend-only setup invocation or synthetic model reply.
"""
import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import platform
import plistlib
import pwd
import re
import shlex
import shutil
import signal
import stat
import subprocess
import sys
import time
import traceback
from urllib.parse import urlsplit
import uuid
import hosted_os_approval

REPO = 'microsoft/amplifier-client-macos'
BUNDLE = 'com.microsoft.amplifier.host-setup'
REGISTRATION = 'Library/LaunchAgents/com.microsoft.amplifier-unified.plist'
CONTINUITY = ('dataIdentity', 'tlsFingerprint', 'tlsFiles', 'serverSettingsSha256', 'chatIds', 'inputIds',
              'modelSelections', 'stopStates', 'historyDigest')
# Selected HostSetupRunner: fresh SetupSession unpacks and validates before
# security starts (two 240s commands). Native leaf checks allow 20s; ordinary
# command shutdown and contained helper settlement allow 5s. The final 30s is
# a fixture observation allowance for hashing and main-thread presentation.
TRUST_PRE_IMPORT_SECONDS = 2 * (240 + 5) + (20 + 5) + 30
TRUST_IMPORT_SECONDS = 240 + 5
TRUST_RESULT_SECONDS = 20 + 5 + 30


class QualificationFailure(ValueError):
    """A fixture-authored validation reason, never a helper/provider error."""


def require(condition, message):
    if not condition:
        raise QualificationFailure(message)


def public_diagnostic(text, *, secrets=(), private=None):
    """Bounded diagnostics from the public installer or our own JXA only."""
    if isinstance(text, bytes):
        text = text.decode('utf-8', errors='replace')
    text = text if isinstance(text, str) else ''
    for value in secrets:
        if value:
            text = text.replace(value, '[redacted]')
    text = re.sub(r'\x1b\[[0-?]*[ -/]*[@-~]', '', text)
    text = re.sub(r'\b(?:sk|ghp|gho|github_pat)[-_][A-Za-z0-9_-]+', '[redacted]', text)
    # A URL's path/query/userinfo can carry credentials; retain only its host.
    def origin(match):
        try:
            url = urlsplit(match[0])
            return url.scheme + '://' + (url.hostname or '[redacted]')
        except ValueError:
            return '[redacted URL]'
    text = re.sub(r'https?://[^\s<>"\']+', origin, text)
    for value in (str(private) if private else '', str(Path.home())):
        if value:
            text = text.replace(value, '<private>' if private and value == str(private) else '<home>')
    lines = []
    for line in text.splitlines()[-12:]:
        if re.search(r'authorization|token|secret|password|cookie|credential|'
                     r'(?:^|[^a-z])key(?:$|[^a-z])|(?:access|pairing|device|login|sign.in)[ -]?code|'
                     r'-----BEGIN', line, re.I):
            line = '[redacted sensitive diagnostic line]'
        lines.append(line[:240])
    return '\n'.join(lines)


def sha(path):
    with Path(path).open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def module(path):
    spec = importlib.util.spec_from_file_location(Path(path).stem, path)
    value = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(value)
    return value


def hosted_guard(environment, system, uid, home, account_home, console_uid):
    require(system == 'darwin' and uid != 0 and console_uid == uid
            and environment.get('GITHUB_ACTIONS') == 'true'
            and environment.get('RUNNER_ENVIRONMENT') == 'github-hosted'
            and environment.get('AMPLIFIER_HOST_SETUP_UI') == '1',
            'Use only an opted-in disposable hosted Mac with its signed-in account')
    require(Path(home).resolve() == Path(account_home).resolve(),
            'Use the real account home, never a redirected installation home')
    require(not any(environment.get(key) for key in
                    ('AMPLIFIER_HOME', 'AMPLIFIER_UNIFIED_HOME', 'AMPLIFIER_SHARED_HOME',
                     'HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY',
                     'http_proxy', 'https_proxy', 'all_proxy')),
            'Remove home overrides and proxies before qualification')


def check_candidate(root, run, target, run_id, attempt):
    metadata = json.loads((root / 'HOST-SETUP-CANDIDATE.json').read_text())
    require(run.get('status') == 'completed' and run.get('conclusion') == 'success'
            and str(run.get('id')) == str(run_id)
            and str(run.get('run_attempt')) == str(attempt)
            and run.get('repository', {}).get('full_name') == REPO
            and run.get('path') in {'.github/workflows/host-setup-candidate.yml',
                                    '.github/workflows/full-candidate.yml'},
            'Select the exact successful original Setup producer attempt')
    require(metadata.get('schema_version') == 1
            and metadata.get('product') == 'amplifier-host-installer'
            and metadata.get('recoveryOnly') is False
            and metadata.get('target') == target
            and metadata.get('native', {}).get('source') == run.get('head_sha')
            and metadata.get('producer', {}).get('revision') == run.get('head_sha')
            and str(metadata.get('producer', {}).get('run_id')) == str(run_id)
            and metadata.get('producer', {}).get('repository') == REPO
            and metadata.get('signing', {}).get('kind') == 'DeveloperID'
            and metadata['signing'].get('notarized') is True
            and metadata['signing'].get('diskImageNotarized') is True,
            'The selected artifact is not the exact signed standalone Setup')
    version = metadata['host']['version']
    require(re.fullmatch(r'\d+\.\d+\.\d+', version), 'Invalid application version')
    name = f'amplifier-unified-setup-{version}-{target}.zip'
    archive = root / name
    require(sha(archive) == metadata.get('assets', {}).get(name), 'Setup archive digest changed')
    module(Path(__file__).with_name('package-full-candidate.py')).validate_setup_archive(archive, metadata)
    return metadata, archive


def check_continuity(before, after, *, mode='https'):
    require(all(key in before and key in after for key in CONTINUITY),
            'Missing explicit chat/input/model/Stop/identity continuity evidence')
    require(mode in {'https', 'retained-loopback-http'}, 'Unsupported installation connection mode')
    if mode == 'retained-loopback-http':
        # The selected canonical helper admits only numeric-loopback HTTP and
        # records absent TLS explicitly; an unknown fingerprint is not enough.
        require(before['tlsFingerprint'] is None
                and before['tlsFiles'] == {'exists': False, 'files': {}},
                'The default HTTP baseline must explicitly preserve absent TLS material')
    else:
        require(bool(before['tlsFingerprint']), 'The HTTPS baseline must retain its fingerprint')
    require(bool(before['chatIds']) and bool(before['inputIds'])
            and bool(before['modelSelections']) and bool(before['stopStates'])
            and all(before[key] for key in ('dataIdentity', 'serverSettingsSha256', 'historyDigest')),
            'Legacy baseline must contain actual synthetic state, not empty comparisons')
    require(all(before[key] == after[key] for key in CONTINUITY),
            'Legacy chat/input/model/Stop/identity state changed')


def check_model(result, nonce):
    proof = result.get('chat', {})
    require(result.get('ok') is True and proof.get('inference') == 'live OpenAI API'
            and proof.get('endpoint') == 'https://api.openai.com/v1'
            and proof.get('model') == 'gpt-6.2-sol'
            and isinstance(proof.get('provider'), str) and bool(proof['provider'].strip())
            and proof.get('terminal') == 'completed'
            and proof.get('providerRequestCount', 0) >= 1
            and proof.get('completedGenerations') == 1
            and proof.get('sessionId') and proof.get('inputId')
            and proof.get('generationId') and proof.get('nonce') == nonce
            and proof.get('assistantText', '').strip() == nonce,
            'The installed app did not complete the requested real model reply')
    return proof


def connection_input(key, model, endpoint):
    parsed = urlsplit(endpoint)
    require(bool(key.strip()) and bool(model.strip()) and parsed.scheme == 'https'
            and bool(parsed.hostname) and not parsed.username and not parsed.password
            and not parsed.query and not parsed.fragment,
            'Provide the dedicated API key, model and HTTPS endpoint before dispatch')
    require(model == 'gpt-6.2-sol' and endpoint == 'https://api.openai.com/v1',
            'Use the coordinated real model and endpoint')
    return {'apiKey': key, 'model': model, 'baseUrl': endpoint}


def owned_file(path):
    path = Path(path)
    require(path.is_absolute() and path.resolve() == path, 'An installation file is aliased')
    info = path.stat()
    require(stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid() and info.st_nlink == 1
            and not info.st_mode & 0o022 and info.st_size <= 1024 * 1024,
            'An installation file is not ordinary and owned by this account')
    return path.read_bytes()


def trust_binding():
    runtime = installed_runtime(Path.home())
    require(runtime['kind'] == 'consumer', 'Trust observation requires the installed consumer binding')
    identity = json.loads(owned_file(runtime['home'] / 'config/consumer-network.json'))
    require(re.fullmatch(r'amplifier-[a-f0-9]{32}\.local', identity.get('stableName', '')),
            'The local trust identity is unavailable')
    key = 'local:' + str(runtime['root'])
    root = Path.home() / 'Library/Application Support/Amplifier Host Setup/Trust' / hashlib.sha256(key.encode()).hexdigest()
    return {'root': root, 'key': key, 'hostnames': {'localhost', identity['stableName']},
            'certificateSHA256': hashlib.sha256(owned_file(runtime['home'] / 'config/tls/leaf.crt')).hexdigest()}


def trust_progress(binding):
    """Read the native owner's existing record; never signal its saved PID."""
    root = binding['root']
    try:
        record = json.loads(owned_file(root / 'operation.json'))
    except FileNotFoundError:
        return 'not-recorded'
    require(record.get('schemaVersion') == 1 and record.get('key') == binding['key']
            and record.get('hostname') in binding['hostnames']
            and record.get('certificateSHA256') == binding['certificateSHA256']
            and type(record.get('settled')) is bool,
            'The observed native trust operation changed identity')
    try:
        pid = owned_file(root / 'active.pid').decode('ascii').strip()
    except FileNotFoundError:
        return 'recorded-before-import' if record['settled'] else 'import-admitted'
    if not pid and not record['settled']:
        return 'import-admitted'  # Native create/write/fsync is not an atomic file publication.
    require(re.fullmatch(r'[1-9][0-9]{0,9}', pid) and 1 < int(pid) < 2**31,
            'The native trust child record is invalid')
    return 'import-child-started'


def installed_runtime(home):
    """Read the generated service and saved setup binding, never PATH or cwd."""
    home = Path(home)
    registration = home / REGISTRATION
    raw = owned_file(registration)
    value = plistlib.loads(raw)
    require(value.get('Label') == 'com.microsoft.amplifier-unified'
            and value.get('AmplifierUnifiedMarker') == 'amplifier-unified launch agent v1',
            'The service is not the normal generated Amplifier service')
    command = value.get('ProgramArguments', [])
    require(isinstance(command, list) and len(command) >= 7
            and all(isinstance(item, str) for item in command), 'The installed command is unavailable')
    offset = 3 if command[1:3] == ['-m', 'amplifier_web'] else 1
    tail = command[offset:]
    require(len(tail) == 6 and tail[:2] == ['--no-open', '--data-dir']
            and tail[3] == '--workspace' and tail[5] == 'serve', 'The installed command is customized')
    app_home, workspace = Path(tail[2]), Path(tail[4])
    require(all(p.is_absolute() and p.resolve() == p and p.is_relative_to(home)
                for p in (app_home, workspace)), 'The service points outside this disposable account')
    launcher = Path(command[0])
    require(launcher.is_absolute() and launcher.is_relative_to(home), 'The launcher is outside this account')
    result = {'home': app_home, 'launcher': launcher, 'registrationSha256': hashlib.sha256(raw).hexdigest()}
    binding = app_home / 'config/consumer-installation.json'
    if binding.exists():
        root = home / 'Library/Application Support/Amplifier Host'
        bound = json.loads(owned_file(binding))
        record = json.loads(owned_file(root / 'consumer-installation.json'))
        require(bound == {'schemaVersion': 1, 'root': str(root)} and record.get('phase') == 'complete'
                and record.get('root') == str(root) and record.get('home') == str(app_home)
                and record.get('launcher') == str(launcher) and launcher == root / 'bin/amplifier-unified'
                and record.get('bootstrap') == str(root / 'bootstrap/python'),
                'The completed consumer installation differs from its service')
        python = Path(record['bootstrap']) / 'bin/python3.13'
        result.update(kind='consumer', root=root)
    else:
        require(app_home == home / '.amplifier-unified', 'The script installation has another data folder')
        if offset == 3:
            python = launcher
        else:
            entry = launcher.resolve(strict=True)
            require(entry.is_relative_to(home) and entry.name == 'amplifier-unified',
                    'The legacy entry point is outside this account')
            lines = owned_file(entry).decode().splitlines()
            require(bool(lines) and lines[0].startswith('#!/'), 'The legacy entry point has no interpreter')
            interpreter = lines[0][2:]
            if lines[0] == '#!/bin/sh':
                match = re.fullmatch(r"'''exec' (.+) \"\$0\" \"\$@\"", lines[1] if len(lines) > 1 else '')
                parts = shlex.split(match[1]) if match else []
                require(len(parts) == 1 and len(lines) > 2 and lines[2] == "' '''",
                        'The legacy entry point wrapper is customized')
                interpreter = parts[0]
            python = Path(interpreter)
            require(python.parent == entry.parent, 'The legacy interpreter does not belong to its entry point')
        result.update(kind='script', root=None)
    require(python.is_absolute() and python.is_relative_to(home) and python.is_file()
            and re.fullmatch(r'python(?:\d+(?:\.\d+)*)?', python.name),
            'The exact installed Python is unavailable')
    result['python'] = python
    return result


def state_request(operation, case, private, connection, version, revision, **extra):
    return {'schemaVersion': 1, 'operation': operation, 'case': case,
            'connectionFile': str(connection), 'privateDirectory': str(private),
            'expectedVersion': version, 'expectedRevision': revision, **extra}


def preflight_state_owner(path, source, run):
    actual = run(['git', '-C', path, 'rev-parse', 'HEAD']).stdout.strip()
    require(actual == source, 'Canonical qualification source changed')
    files = ['tests/fixtures/' + name for name in (
        'consumer_macos_ui_state.py', 'consumer_api_model.py', 'consumer_launchd_install.py')]
    require(all((path / name).is_file() for name in files), 'The complete canonical fixture selection is unavailable')
    tracked = run(['git', '-C', path, 'ls-tree', '-r', '--name-only', source, '--', *files]).stdout.splitlines()
    require(set(tracked) == set(files), 'The canonical fixtures are not all tracked at the selected commit')
    require(run(['git', '-C', path, 'diff', '--quiet', source, '--', *files], check=False).returncode == 0,
            'The canonical fixture files differ from their selected commit')


# System Events clicks an actual native button. No keyboard shortcut or backend
# command substitutes for the button. The exact process executable is checked
# outside JXA before input, and only this app's window is captured.
JXA = r'''
function run(argv) {
  const se = Application('System Events');
  const processes = se.applicationProcesses.whose({bundleIdentifier: argv[0]})();
  if (processes.length > 1) throw Error('Multiple Setup processes; leave them untouched');
  if (processes.length === 0) return JSON.stringify({present:false});
  const p = processes[0];
  if (argv[3] && p.unixId() !== Number(argv[3])) throw Error('Setup process changed before input');
  if (argv[1] !== 'inspect') p.frontmost = true;
  const windows = p.windows();
  if (windows.length > 10) throw Error('Unexpected number of Setup windows');
  function read(w) {
    const buttons = [], texts = [], selected = [];
    let count = 0;
    function visit(e) {
      if (++count > 400) throw Error('Unexpected Setup accessibility tree');
      const role = e.role();
      if (role === 'AXButton') buttons.push({name:e.name(), enabled:e.enabled()});
      if (role === 'AXStaticText') texts.push(e.value());
      if (role === 'AXButton' && e.name() === argv[2]) selected.push(e);
      for (const child of e.uiElements()) visit(child);
    }
    visit(w);
    return {w:w, buttons:buttons, texts:texts, selected:selected};
  }
  const views = windows.map(read);
  const summaries = views.map(v => ({title:v.w.name(), buttons:v.buttons, texts:v.texts}));
  let matches = views;
  if (argv[4]) {
    // The online Installer may expose an auxiliary AppKit window. Select only
    // its exact public confirmation and button, never the first window.
    if (!argv[2]) throw Error('Expected Setup button is required');
    matches = views.filter(v => v.texts.indexOf(argv[4]) !== -1 && v.selected.length > 0);
    if (matches.length > 1 || matches.some(v => v.selected.length !== 1)) {
      throw Error('Setup confirmation is ambiguous; leave it untouched');
    }
  }
  if (matches.length !== 1) return JSON.stringify({present:false, pid:p.unixId(),
    windowCount:windows.length, windowSummaries:summaries});
  const view = matches[0], w = view.w;
  const result = {present:true, pid:p.unixId(), frontmost:p.frontmost(),
    title:w.name(), position:w.position(), size:w.size(), buttons:view.buttons, texts:view.texts,
    windowCount:windows.length, windowSummaries:summaries};
  if (argv[1] === 'click') {
    if (view.selected.length !== 1 || !view.selected[0].enabled()) throw Error('Setup button is not unique and enabled');
    view.selected[0].click(); result.clicked = true;
  }
  return JSON.stringify(result);
}
'''


class Journey:
    def __init__(self, args):
        self.args = args
        self.root = args.output.resolve()
        temporary = Path(os.environ['RUNNER_TEMP']).resolve()
        require(self.root.is_relative_to(temporary) and self.root != temporary,
                'Keep qualification artifacts in this runner temporary folder')
        self.root.mkdir(parents=True, mode=0o700, exist_ok=False)
        self.private = Path.home() / 'Library/Caches/AmplifierSetupUI' / (args.case + '-' + uuid.uuid4().hex)
        self.private.mkdir(parents=True, mode=0o700, exist_ok=False)
        self.evidence = self.root / 'evidence'; self.evidence.mkdir()
        self.report = {'schemaVersion': 1, 'case': args.case, 'ok': False,
                       'nativeUI': False, 'realModel': False, 'events': [],
                       'limits': ['Disposable hosted Mac; not a physical-device pass.',
                                  'PyPI hostname blocking, not general network isolation.']}
        self.sequence = 0
        self.phase = 'admission'
        self.redactions = []
        self.app = None
        self.setup_started = False
        self.created_installation = False
        self.connection = self.private / 'connection.json'
        self.consent = None
        self.approval_input_pending = False

    def run(self, args, *, input=None, timeout=120, check=True):
        self.sequence += 1
        command = [str(v) for v in args]
        try:
            result = subprocess.run(command, input=input, text=True,
                                    capture_output=True, timeout=timeout)
        except subprocess.TimeoutExpired as error:
            self.failed_operation(command, input, None, error.stderr, stdout=error.stdout, timed_out=True)
            raise
        # Never send helper output to Actions logs; it may contain credentials.
        for suffix, value in [('stdout', result.stdout), ('stderr', result.stderr)]:
            path = self.private / f'{self.sequence:03}.{suffix}'
            with open(path, 'x', opener=lambda p, flags: os.open(p, flags, 0o600)) as stream:
                stream.write(value)
        if check and result.returncode:
            self.failed_operation(command, input, result.returncode, result.stderr, stdout=result.stdout)
        require(not check or result.returncode == 0,
                f'Operation {self.sequence} did not complete (exit {result.returncode}); inspect private evidence')
        return result

    def failed_operation(self, command, input, exit_code, stderr, *, stdout=None, timed_out=False):
        role = 'private-operation'
        if (self.phase == 'legacy-script-install' and input is None
                and command == ['/bin/bash', str(self.private / 'install.sh'), '--version',
                                self.args.legacy_version, '--no-open', '--anonymous', '--verbose']):
            role = 'public-script-installer'
        elif (len(command) == 8 and command[:5] == ['/usr/bin/osascript', '-l', 'JavaScript', '-', BUNDLE]
              and command[5] in {'inspect', 'activate', 'click'} and input == JXA):
            role = 'setup-accessibility'
        value = {'phase': self.phase, 'operation': self.sequence, 'role': role,
                 'exitCode': exit_code, 'timedOut': timed_out}
        if role != 'private-operation':
            value['stderr'] = public_diagnostic(stderr, secrets=self.redactions, private=self.private)
        if role == 'public-script-installer':
            # install.sh --verbose sends its merged command diagnostics here.
            value['stdout'] = public_diagnostic(stdout, secrets=self.redactions, private=self.private)
        # Cleanup/snapshot failures must never replace the original failure.
        self.report.setdefault('failedOperation', value)

    def state(self, operation, **extra):
        runtime = installed_runtime(Path.home())
        baseline = self.args.case == 'legacy' and (operation == 'seed'
                    or (operation == 'cleanup' and runtime['kind'] == 'script'))
        request = state_request(operation, self.args.case, self.private, self.connection,
                   self.args.legacy_version if baseline else self.metadata['host']['version'],
                   self.args.legacy_source if baseline else self.metadata['host']['source'], **extra)
        if runtime['kind'] == 'consumer':
            request['installationRoot'] = str(runtime['root'])
        driver = self.args.state_owner / 'tests/fixtures/consumer_macos_ui_state.py'
        output = self.run([runtime['python'], '-B', '-I', driver], input=json.dumps(request), timeout=900)
        value = json.loads(output.stdout)
        require(value.get('schemaVersion') == 1 and value.get('ok') is True,
                'Canonical installation-state fixture did not confirm ' + operation)
        return value

    def approve_os_certificate(self):
        """Answer only this fresh trial's normal, visible macOS consent prompt."""
        self.phase = 'native-os-approval'
        self.consent = hosted_os_approval.Consent(self.private, self.root)
        binding = trust_binding()
        started = time.monotonic()
        deadline = started + TRUST_PRE_IMPORT_SECONDS
        total_deadline = deadline + TRUST_IMPORT_SECONDS + TRUST_RESULT_SECONDS
        child_observed = submitted = prompt_closed = False
        observation = self.report['osApprovalObservation'] = {
            'preImportBudgetSeconds': TRUST_PRE_IMPORT_SECONDS, 'importBudgetSeconds': TRUST_IMPORT_SECONDS,
            'resultBudgetSeconds': TRUST_RESULT_SECONDS, 'stages': [], 'outcome': 'unconfirmed'}
        while time.monotonic() < deadline:
            progress = trust_progress(binding)
            if observation.get('lastStage') != progress:
                observation['lastStage'] = progress
                if len(observation['stages']) < 8:
                    observation['stages'].append({'stage': progress, 'elapsedSeconds': round(time.monotonic() - started, 1)})
            if progress == 'import-child-started' and not child_observed:
                child_observed = True
                deadline = min(total_deadline, time.monotonic() + TRUST_IMPORT_SECONDS)
            prompt = self.consent.inspect()
            if prompt.get('present'):
                if submitted:
                    self.approval_input_pending = True
                # The native record must name its import child before this
                # fixture answers the matching OS prompt. Never submit twice.
                if child_observed and not submitted:
                    self.approval_input_pending = True
                    submitted = True
                    self.report['osApproval'] = self.consent.submit(prompt)
                time.sleep(.5)
                continue
            if submitted:
                self.approval_input_pending = False
            if submitted and not prompt_closed:
                prompt_closed = True
                self.report['osApproval'].update(hosted_os_approval.cleanup(self.root))
                deadline = min(total_deadline, time.monotonic() + TRUST_RESULT_SECONDS)
            current = self.window()
            available = {b['name'] for b in current.get('buttons', []) if b['enabled']}
            if 'Open Amplifier' in available:
                if not submitted:
                    self.report['osApproval'] = {'normalOSPromptNotRequired': True}
                observation['outcome'] = 'native-ready'
                return
            if available & {'Check connection again', 'Try connection again', 'Check progress'}:
                observation['outcome'] = 'native-recovery-required'
                raise QualificationFailure('Native trust requires recovery; do not repeat Enable or OS approval')
            time.sleep(.5)
        raise QualificationFailure('Native trust did not confirm within its bounded observation; do not repeat it')

    def observe_legacy_baseline(self):
        """Observe the normal script install without changing its connection."""
        home = Path.home()
        runtime = installed_runtime(home)
        require(runtime['kind'] == 'script', 'The baseline is not the owned script installation')
        registration = owned_file(home / REGISTRATION)
        require(hashlib.sha256(registration).hexdigest() == runtime['registrationSha256'],
                'The baseline service changed before observation')
        cli = [runtime['python'], '-B', '-I', '-m', 'amplifier_web', '--data-dir', runtime['home']]
        observed = self.run([*cli, 'service', 'status', '--json'], check=False)
        status = json.loads(observed.stdout)
        origin = urlsplit(status.get('url', ''))
        require(observed.returncode == 0 and status.get('ok') is True
                and status.get('service') == 'running' and origin.scheme == 'http'
                and origin.hostname in {'localhost', '127.0.0.1', '::1'},
                'The untouched script service did not confirm local HTTP readiness')
        require(installed_runtime(home) == runtime, 'The baseline service binding changed during observation')
        return {'ordinaryHTTPRunningConfirmed': True, 'origin': status['url'],
                'configurationChanged': False, 'nativeTrustImported': False,
                'migrationStartsWithRunningHost': True}

    def window(self, operation='inspect', button='', expected_pid=None):
        value = json.loads(self.run(['/usr/bin/osascript', '-l', 'JavaScript', '-',
                                    BUNDLE, operation, button, str(expected_pid or '')], input=JXA, timeout=20).stdout)
        if value.get('present') and operation != 'click':
            executable = self.run(['/bin/ps', '-p', str(value['pid']), '-o', 'comm=']).stdout.strip()
            require(Path(executable).resolve() == (self.app / 'Contents/MacOS/AmplifierHostSetup').resolve(),
                    'The visible Setup window belongs to a different executable')
        if value.get('present'):
            clean = lambda text: public_diagnostic(text, secrets=self.redactions, private=self.private)
            self.report['lastObservedWindow'] = {
                'title': clean(value.get('title', '')),
                'frontmost': value.get('frontmost'),
                'buttons': [{'name': clean(b.get('name') or ''), 'enabled': b.get('enabled')}
                            for b in value.get('buttons', [])[:32]],
                'texts': [clean(text) for text in value.get('texts', [])[:16]]}
        return value

    def failure_snapshot(self):
        if not self.setup_started:
            return
        if getattr(self, 'approval_input_pending', False):
            self.report['failureSnapshot'] = {'available': False, 'reason': 'OS approval input is unresolved; no AX dump or screenshot'}
            return
        try:
            value = self.window()
            if value.get('present'):
                self.capture('failure-setup', value)
            self.report['failureSnapshot'] = {'available': bool(value.get('present'))}
        except Exception as error:
            self.report['failureSnapshot'] = {'available': False, 'errorType': type(error).__name__}

    def record_error(self, error):
        if isinstance(error, hosted_os_approval.ApprovalError):
            self.report['osApprovalFailure'] = error.public_result(
                getattr(getattr(self, 'consent', None), 'progress', ()))
        self.report['error'] = {'type': type(error).__name__, 'operation': self.sequence,
            'phase': self.phase,
            'message': (public_diagnostic(str(error), secrets=self.redactions, private=self.private)
                        if isinstance(error, QualificationFailure) else
                        'Qualification did not finish; inspect private operation evidence')}

    def wait_button(self, names, seconds=600):
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            value = self.window()
            if value.get('present'):
                if any(text in {'Setup needs attention', 'Recovery needs attention'} for text in value['texts']):
                    self.capture('setup-error', value)
                    raise QualificationFailure('The actual Setup window reported an error')
                available = {b['name'] for b in value['buttons'] if b['enabled']}
                for name in names:
                    if name in available:
                        return name, value
            time.sleep(1)
        raise TimeoutError('The actual Setup window did not reach the expected control')

    def capture(self, name, value):
        rectangle = ','.join(str(int(v)) for v in (*value['position'], *value['size']))
        path = self.evidence / (name + '.png')
        self.run(['/usr/sbin/screencapture', '-x', '-R' + rectangle, path])
        require(path.exists() and path.stat().st_size > 1000, 'Setup screenshot was not captured')
        self.report['events'].append({'event': name, 'title': value['title'],
                                     'buttons': value['buttons'], 'screenshotSha256': sha(path)})

    def click(self, name):
        current = self.window('activate')
        require(current.get('present') and current.get('frontmost')
                and any(b['name'] == name and b['enabled'] for b in current['buttons']),
                'The selected Setup button is not available in the active window')
        require(self.window('click', name, current['pid']).get('clicked') is True,
                'Native button click was not confirmed')
        self.report['events'].append({'event': 'clicked-native-button', 'name': name})

    def execute(self):
        a = self.args
        require(re.fullmatch('[0-9a-f]{40}', a.qualification_source)
                and re.fullmatch('[0-9a-f]{40}', a.legacy_source)
                and re.fullmatch(r'\d+\.\d+\.\d+', a.legacy_version), 'Select immutable sources and a stable baseline')
        key = os.environ.pop('CONSUMER_QUALIFICATION_OPENAI_API_KEY', '')
        self.redactions.append(key)
        preflight_state_owner(a.state_owner, a.qualification_source, self.run)
        secret = connection_input(key,
                                  os.environ.get('QUALIFICATION_MODEL', ''),
                                  os.environ.get('QUALIFICATION_ENDPOINT', ''))
        with open(self.connection, 'x', opener=lambda p, flags: os.open(p, flags, 0o600)) as stream:
            json.dump(secret, stream)
        del secret, key
        latest = json.loads(self.run(['gh', 'api', f'repos/{REPO}/actions/runs/{a.run}']).stdout)
        require(latest.get('run_attempt') == a.attempt,
                'The producer has a later attempt; inspect its artifacts before qualification')
        run = json.loads(self.run(['gh', 'api', f'repos/{REPO}/actions/runs/{a.run}/attempts/{a.attempt}']).stdout)
        self.metadata, archive = check_candidate(a.candidate.resolve(), run, a.target, a.run, a.attempt)
        expected_machine = 'arm64' if a.target == 'darwin-aarch64' else 'x86_64'
        require(platform.machine() == expected_machine, 'Runner architecture differs from Setup')
        self.report['candidate'] = {'run': a.run, 'attempt': a.attempt, 'target': a.target,
                                    'archiveSha256': sha(archive), 'application': self.metadata['host'],
                                    'nativeSource': self.metadata['native']['source']}
        self.report['runner'] = {'image': os.environ.get('ImageVersion'), 'macOS': platform.mac_ver()[0]}
        home = Path.home()
        require(not any(p.exists() for p in [home / '.amplifier-unified', home / '.amplifier', home / REGISTRATION,
                                             home / 'Library/Application Support/Amplifier Host']),
                'This account already has an Amplifier installation; leave it untouched')
        require(self.run(['launchctl', 'print', f'gui/{os.getuid()}/com.microsoft.amplifier-unified'], check=False).returncode != 0,
                'This account already has an Amplifier service')
        self.run(['launchctl', 'print', f'gui/{os.getuid()}'])
        unpacked = self.private / 'setup'
        self.run(['/usr/bin/ditto', '-x', '-k', archive, unpacked])
        self.app = unpacked / 'Amplifier Host Setup.app'
        self.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', self.app])
        self.run(['/usr/sbin/spctl', '--assess', '--type', 'execute', self.app])
        self.run(['xcrun', 'stapler', 'validate', self.app])
        # Check UI automation before invoking an installer or seeding data.
        require(not self.window().get('present'), 'A different Setup window is already open')
        before = None
        if a.case == 'legacy':
            self.phase = 'legacy-script-install'
            published_source = self.run(['gh', 'api',
                'repos/microsoft/amplifier-unified/commits/v' + a.legacy_version, '--jq', '.sha']).stdout.strip()
            require(published_source == a.legacy_source, 'Legacy script source is not the selected published release')
            script = self.run(['gh', 'api', '-H', 'Accept: application/vnd.github.raw+json',
                              'repos/microsoft/amplifier-unified/contents/scripts/install.sh?ref=' + a.legacy_source]).stdout
            legacy = self.private / 'install.sh'; legacy.write_text(script)
            self.report['baseline'] = {'source': a.legacy_source, 'version': a.legacy_version, 'scriptSha256': sha(legacy)}
            self.created_installation = True
            self.run(['/bin/bash', legacy, '--version', a.legacy_version,
                      '--no-open', '--anonymous', '--verbose'], timeout=900)
            self.phase = 'legacy-http-observation'
            self.report['baselineObservation'] = self.observe_legacy_baseline()
            self.phase = 'legacy-state-seed'
            seeded = self.state('seed', nonce='AMPLIFIER-SEED-' + uuid.uuid4().hex.upper())
            before = seeded['continuity']
            self.report['events'].append({'event': 'baseline-running-idle-before-native-update',
                                         'chatStopAndHeldInputKept': True})
        blocker = module(a.state_owner / 'tests/fixtures/consumer_launchd_install.py')
        with blocker.blocked_pypi(self.report):
            self.phase = 'native-setup-choice'
            self.setup_started = True
            self.run(['/usr/bin/open', '-n', self.app])
            name, initial = self.wait_button(['Update Amplifier'] if a.case == 'legacy' else ['Set up on this Mac'], seconds=45)
            initial = self.window('activate'); self.capture('01-setup-choice', initial)
            self.created_installation = True
            self.click(name)
            self.phase = 'native-installation'
            name, installed = self.wait_button(['Enable secure connection', 'Open Amplifier'])
            require(name == ('Open Amplifier' if a.case == 'legacy' else 'Enable secure connection'),
                    'Setup did not preserve the selected installation connection mode')
            self.report['connection'] = {'mode': 'retained-loopback-http' if a.case == 'legacy' else 'https',
                                         'certificateApprovalRequested': a.case == 'fresh'}
            self.capture('03-installed', self.window('activate'))
            # This performs the native trust action, not an injected trust file.
            # A system confirmation which cannot complete remains a failed UI
            # check with evidence; it is never answered by a password bypass.
            if name == 'Enable secure connection':
                self.phase = 'native-secure-connection'
                self.click(name)
                self.approve_os_certificate()
                self.phase = 'native-secure-connection'
                self.capture('04-secure-connection', self.window('activate'))
            self.phase = 'installed-service-observation'
            observed = self.state('observe')
            require(observed.get('authenticated') is True and observed.get('consumer') is True
                    and observed.get('serviceReady') is True
                    and observed.get('version') == self.metadata['host']['version']
                    and observed.get('revision') == self.metadata['host']['source'],
                    'The installed consumer service did not authenticate as the selected application')
            if before is not None:
                check_continuity(before, observed.get('continuity', {}), mode=self.report['connection']['mode'])
                self.report['continuity'] = {'before': before, 'after': observed['continuity'], 'unchanged': True}
            self.click('Open Amplifier')
            deadline = time.monotonic() + 15
            while time.monotonic() < deadline:
                if not self.window().get('pid'):
                    break
                time.sleep(.25)
            else:
                raise RuntimeError('Setup did not finish its Open Amplifier action')
            self.report['events'].append({'event': 'setup-finished-after-open-amplifier'})
            self.report['nativeUI'] = True
            self.phase = 'real-installed-model-reply'
            if a.case == 'fresh':
                initialized = self.state('initialize', nonce='AMPLIFIER-SEED-' + uuid.uuid4().hex.upper())
                self.report['freshInitialization'] = {'sessionId': initialized['chat']['sessionId'],
                    'terminal': initialized['chat']['terminal'], 'model': initialized['chat']['model']}
            nonce = 'AMPLIFIER-UI-' + uuid.uuid4().hex.upper()
            model = self.state('chat', nonce=nonce)
            proof = check_model(model, nonce)
            self.report['realModel'] = True
            self.report['model'] = {key: proof[key] for key in ('inference', 'endpoint', 'terminal',
                                    'provider', 'model', 'providerRequestCount', 'completedGenerations',
                                    'sessionId', 'inputId', 'generationId', 'nonce', 'assistantText')}

    def finish(self):
        cleanup = {'ok': True, 'installationAttempted': self.created_installation}
        try:
            if getattr(self, 'consent', None) is not None:
                cleanup['osApproval'] = hosted_os_approval.cleanup(self.root)
        except Exception as error:
            cleanup.update(ok=False, osApprovalCleanupErrorType=type(error).__name__)
        try:
            # End only the exact Setup app this fixture opened.
            if self.setup_started:
                window = self.window()
                if window.get('pid'):
                    pid = window['pid']
                    executable = self.run(['/bin/ps', '-p', str(pid), '-o', 'comm=']).stdout.strip()
                    require(Path(executable).resolve() == (self.app / 'Contents/MacOS/AmplifierHostSetup').resolve(),
                            'Setup process identity changed; leave it untouched')
                    os.kill(pid, signal.SIGTERM)
                    deadline = time.monotonic() + 10
                    while time.monotonic() < deadline:
                        if self.run(['/bin/ps', '-p', str(pid), '-o', 'pid='], check=False).returncode != 0:
                            break
                        time.sleep(.25)
                    else:
                        raise RuntimeError('Owned Setup process has not stopped')
            cleanup['setupProcessAbsent'] = not self.setup_started or not self.window().get('pid')
            require(cleanup['setupProcessAbsent'], 'Setup process cleanup was not confirmed')
        except Exception as error:
            cleanup.update(ok=False, setupErrorType=type(error).__name__)
        if self.created_installation:
            try:
                ledger_path = self.private / 'consumer-macos-ui-state.json'
                ledger = json.loads(owned_file(ledger_path)) if ledger_path.exists() else {}
                if ledger.get('baseline'):
                    chat = self.state('cleanup')
                    require(chat.get('archived') is True, 'Owned chat archive was not confirmed')
                    cleanup['chat'] = {'archived': True, 'sessionId': chat['sessionId']}
                else:
                    cleanup['chat'] = {'initialized': False,
                        'partialState': 'Any partial private state remains within the disposable job account'}
            except Exception as error:
                cleanup.update(ok=False, chatErrorType=type(error).__name__)
            try:
                registration = Path.home() / REGISTRATION
                if registration.exists():
                    runtime = installed_runtime(Path.home())
                    require(sha(registration) == runtime['registrationSha256'],
                            'The service changed before normal uninstall')
                    self.run([runtime['launcher'], '--data-dir', runtime['home'], 'service', 'uninstall'])
                domain = f'gui/{os.getuid()}'
                self.run(['launchctl', 'print', domain])
                cleanup['registrationAbsent'] = not registration.exists()
                cleanup['serviceAbsent'] = self.run(['launchctl', 'print',
                    domain + '/com.microsoft.amplifier-unified'], check=False).returncode != 0
                require(cleanup['registrationAbsent'] and cleanup['serviceAbsent'],
                        'Exact owned service removal was not confirmed')
            except Exception as error:
                cleanup.update(ok=False, serviceErrorType=type(error).__name__)
        try:
            self.connection.unlink(missing_ok=True)
        except OSError as error:
            cleanup.update(ok=False, connectionErrorType=type(error).__name__)
        cleanup['connectionFileRemoved'] = not self.connection.exists()
        # The job's disposable account owns remaining app data, browser state
        # and native trust. This is deliberately not a full-uninstaller claim.
        cleanup['remainingResources'] = {'owner': 'GitHub-hosted disposable runner lifecycle',
            'applicationDataRemoved': False, 'nativeTrustRemovalObserved': False,
            'browserCleanupObserved': False, 'disposalObservedByThisProcess': False}
        if cleanup['ok'] and not self.report.get('error'):
            try:
                require(self.private.resolve() == self.private
                        and self.private.parent == Path.home() / 'Library/Caches/AmplifierSetupUI',
                        'The owned private fixture folder changed')
                shutil.rmtree(self.private)
            except (OSError, ValueError) as error:
                cleanup.update(ok=False, privateFilesErrorType=type(error).__name__)
        cleanup['privateFixtureFilesRemoved'] = not self.private.exists()
        self.report['cleanup'] = cleanup
        self.report['ok'] = (self.report['nativeUI'] and self.report['realModel']
                             and self.report.get('hostsFileFixtureRemoved') is True
                             and cleanup.get('ok') is True
                             and cleanup['connectionFileRemoved'] is True
                             and not self.report.get('error'))
        (self.evidence / 'result.json').write_text(json.dumps(self.report, indent=2) + '\n')


def main():
    if len(sys.argv) > 1 and sys.argv[1] == 'cleanup-os-approval':
        parser = argparse.ArgumentParser(description='Remove only this hosted trial\'s private OS approval password')
        parser.add_argument('--output', type=Path, required=True)
        args = parser.parse_args(sys.argv[2:])
        root = args.output.resolve()
        temporary = Path(os.environ['RUNNER_TEMP']).resolve()
        require(root.is_relative_to(temporary) and root != temporary,
                'OS approval cleanup requires this runner temporary output')
        result = hosted_os_approval.cleanup(root)
        evidence = root / 'evidence'; evidence.mkdir(parents=True, exist_ok=True, mode=0o700)
        hosted_os_approval.private_json(evidence / 'os-approval-cleanup.json', result)
        print(json.dumps(result))
        return 0
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--candidate', type=Path, required=True)
    parser.add_argument('--run', type=int, required=True)
    parser.add_argument('--attempt', type=int, required=True)
    parser.add_argument('--target', choices=['darwin-aarch64', 'darwin-x86_64'], required=True)
    parser.add_argument('--case', choices=['fresh', 'legacy'], required=True)
    parser.add_argument('--state-owner', type=Path, required=True)
    parser.add_argument('--qualification-source', required=True)
    parser.add_argument('--legacy-source', required=True)
    parser.add_argument('--legacy-version', required=True)
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    hosted_guard(os.environ, sys.platform, os.getuid(), Path.home(),
                 pwd.getpwuid(os.getuid()).pw_dir, Path('/dev/console').stat().st_uid)
    journey = Journey(args)
    try:
        journey.execute()
    except Exception as error:
        # Neither raw helper errors nor provider settings belong in artifacts.
        journey.record_error(error)
        (journey.private / 'failure.txt').write_text(traceback.format_exc())
        journey.failure_snapshot()
    finally:
        journey.finish()
    print(json.dumps({'ok': journey.report['ok'], 'result': str(journey.evidence / 'result.json')}))
    return 0 if journey.report['ok'] else 1


if __name__ == '__main__':
    raise SystemExit(main())
