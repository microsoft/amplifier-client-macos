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
import pwd
import re
import signal
import subprocess
import sys
import time
import traceback
from urllib.parse import urlsplit
import uuid

REPO = 'microsoft/amplifier-client-macos'
BUNDLE = 'com.microsoft.amplifier.host-setup'
REGISTRATION = 'Library/LaunchAgents/com.microsoft.amplifier-unified.plist'
CONTINUITY = ('dataIdentity', 'tlsFingerprint', 'chatIds', 'inputIds',
              'modelSelections', 'stopStates', 'historyDigest')


def require(condition, message):
    if not condition:
        raise ValueError(message)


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


def check_continuity(before, after):
    require(all(key in before and key in after for key in CONTINUITY),
            'Missing explicit chat/input/model/Stop/identity continuity evidence')
    require(bool(before['chatIds']) and bool(before['inputIds'])
            and bool(before['modelSelections']) and bool(before['stopStates'])
            and all(before[key] for key in ('dataIdentity', 'tlsFingerprint', 'historyDigest')),
            'Legacy baseline must contain actual synthetic state, not empty comparisons')
    require(all(before[key] == after[key] for key in CONTINUITY),
            'Legacy chat/input/model/Stop/identity state changed')


def check_model(result, nonce):
    proof = result.get('chat', {})
    require(result.get('ok') is True and proof.get('inference') == 'live OpenAI API'
            and proof.get('endpoint') == 'https://api.openai.com/v1'
            and proof.get('terminal') == 'completed'
            and proof.get('providerRequestCount', 0) >= 1
            and proof.get('completedGenerations') == 1
            and proof.get('sessionId') and proof.get('inputId')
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
  if (windows.length !== 1) return JSON.stringify({present:false, pid:p.unixId()});
  const w = windows[0], buttons = [], texts = [], selected = [];
  let count = 0;
  function visit(e) {
    if (++count > 400) throw Error('Unexpected Setup accessibility tree');
    const role = e.role();
    if (role === 'AXButton') buttons.push({name:e.name(), enabled:e.enabled()});
    if (role === 'AXStaticText') texts.push(e.value());
    if (argv[1] === 'click' && role === 'AXButton' && e.name() === argv[2]) {
      selected.push(e);
    }
    for (const child of e.uiElements()) visit(child);
  }
  visit(w);
  const result = {present:true, pid:p.unixId(), frontmost:p.frontmost(),
    title:w.name(), position:w.position(), size:w.size(), buttons:buttons, texts:texts};
  if (argv[1] === 'click') {
    if (selected.length !== 1 || !selected[0].enabled()) throw Error('Setup button is not unique and enabled');
    selected[0].click(); result.clicked = true;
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
        self.app = None
        self.setup_started = False
        self.created_installation = False
        self.connection = self.private / 'connection.json'

    def run(self, args, *, input=None, timeout=120, check=True):
        self.sequence += 1
        result = subprocess.run([str(v) for v in args], input=input, text=True,
                                capture_output=True, timeout=timeout)
        # Never send helper output to Actions logs; it may contain credentials.
        for suffix, value in [('stdout', result.stdout), ('stderr', result.stderr)]:
            path = self.private / f'{self.sequence:03}.{suffix}'
            with path.open('x', opener=lambda p, flags: os.open(p, flags, 0o600)) as stream:
                stream.write(value)
        require(not check or result.returncode == 0,
                f'Operation {self.sequence} did not complete (exit {result.returncode}); inspect private evidence')
        return result

    def state(self, operation, **extra):
        baseline = self.args.case == 'legacy' and operation in {'seed', 'stop-baseline'}
        request = {'schemaVersion': 1, 'operation': operation, 'case': self.args.case,
                   'connectionFile': str(self.connection), 'privateDirectory': str(self.private),
                   'expectedVersion': self.args.legacy_version if baseline else self.metadata['host']['version'],
                   'expectedRevision': self.args.legacy_source if baseline else self.metadata['host']['source'], **extra}
        driver = self.args.state_owner / 'tests/fixtures/consumer_macos_ui_state.py'
        output = self.run([sys.executable, driver], input=json.dumps(request), timeout=900)
        value = json.loads(output.stdout)
        require(value.get('schemaVersion') == 1 and value.get('ok') is True,
                'Canonical installation-state fixture did not confirm ' + operation)
        return value

    def window(self, operation='inspect', button='', expected_pid=None):
        value = json.loads(self.run(['/usr/bin/osascript', '-l', 'JavaScript', '-',
                                    BUNDLE, operation, button, str(expected_pid or '')], input=JXA, timeout=20).stdout)
        if value.get('present') and operation != 'click':
            executable = self.run(['/bin/ps', '-p', str(value['pid']), '-o', 'comm=']).stdout.strip()
            require(Path(executable).resolve() == (self.app / 'Contents/MacOS/AmplifierHostSetup').resolve(),
                    'The visible Setup window belongs to a different executable')
        return value

    def wait_button(self, names, seconds=600):
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            value = self.window()
            if value.get('present'):
                if any(text in {'Setup needs attention', 'Recovery needs attention'} for text in value['texts']):
                    self.capture('setup-error', value)
                    raise ValueError('The actual Setup window reported an error')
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
        actual = self.run(['git', '-C', a.state_owner, 'rev-parse', 'HEAD']).stdout.strip()
        require(actual == a.qualification_source, 'Canonical qualification source changed')
        require((a.state_owner / 'tests/fixtures/consumer_macos_ui_state.py').is_file(),
                'Canonical state/provider fixture is not available; do not run a partial GUI check')
        secret = connection_input(os.environ.pop('CONSUMER_QUALIFICATION_OPENAI_API_KEY', ''),
                                  os.environ.get('QUALIFICATION_MODEL', ''),
                                  os.environ.get('QUALIFICATION_ENDPOINT', ''))
        with self.connection.open('x', opener=lambda p, flags: os.open(p, flags, 0o600)) as stream:
            json.dump(secret, stream)
        del secret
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
        require(not any(p.exists() for p in [home / '.amplifier-unified', home / REGISTRATION,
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
            self.run(['/bin/bash', legacy, '--version', a.legacy_version, '--no-open', '--anonymous'], timeout=900)
            self.phase = 'legacy-state-seed'
            seeded = self.state('seed', nonce='AMPLIFIER-SEED-' + uuid.uuid4().hex.upper())
            before = seeded['continuity']
            self.state('stop-baseline')
            self.report['events'].append({'event': 'baseline-stopped-through-normal-owner',
                                         'automaticDrain': False})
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
            if a.case == 'legacy':
                name, migrated = self.wait_button(['Start Amplifier'])
                self.capture('02-migrated-stopped', self.window('activate'))
                self.click(name)
                self.phase = 'native-explicit-start'
            name, installed = self.wait_button(['Enable secure connection', 'Open Amplifier'])
            self.capture('03-installed', self.window('activate'))
            # This performs the native trust action, not an injected trust file.
            # A system confirmation which cannot complete remains a failed UI
            # check with evidence; it is never answered by a password bypass.
            if name == 'Enable secure connection':
                self.phase = 'native-secure-connection'
                self.click(name)
                name, installed = self.wait_button(['Open Amplifier'])
                self.capture('04-secure-connection', self.window('activate'))
            self.phase = 'installed-service-observation'
            observed = self.state('observe')
            require(observed.get('authenticated') is True and observed.get('consumer') is True
                    and observed.get('serviceReady') is True
                    and observed.get('version') == self.metadata['host']['version']
                    and observed.get('revision') == self.metadata['host']['source'],
                    'The installed consumer service did not authenticate as the selected application')
            if before is not None:
                check_continuity(before, observed.get('continuity', {}))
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
            nonce = 'AMPLIFIER-UI-' + uuid.uuid4().hex.upper()
            model = self.state('chat', nonce=nonce)
            proof = check_model(model, nonce)
            self.report['realModel'] = True
            self.report['model'] = {key: proof[key] for key in ('inference', 'endpoint', 'terminal',
                                    'providerRequestCount', 'completedGenerations', 'sessionId', 'inputId', 'assistantText')}

    def finish(self):
        cleanup = {'ok': True, 'installationAttempted': self.created_installation}
        try:
            # End only the exact app this fixture opened before asking the
            # canonical state owner to remove this job's installation.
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
            if self.created_installation:
                cleanup = self.state('cleanup')
                require(all(cleanup.get(key) is True for key in ('serviceAbsent', 'registrationAbsent', 'ownedDataRemoved')),
                        'Exact installed resource cleanup is not confirmed')
            cleanup['setupProcessAbsent'] = not self.setup_started or not self.window().get('pid')
            require(cleanup['setupProcessAbsent'], 'Setup process cleanup was not confirmed')
        except Exception as error:
            cleanup = {'ok': False, 'errorType': type(error).__name__, 'message': 'Inspect private cleanup output; do not retry blindly'}
        self.connection.unlink(missing_ok=True)
        cleanup['connectionFileRemoved'] = not self.connection.exists()
        self.report['cleanup'] = cleanup
        self.report['ok'] = (self.report['nativeUI'] and self.report['realModel']
                             and self.report.get('hostsFileFixtureRemoved') is True
                             and cleanup.get('ok') is True
                             and cleanup['connectionFileRemoved'] is True
                             and not self.report.get('error'))
        (self.evidence / 'result.json').write_text(json.dumps(self.report, indent=2) + '\n')


def main():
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
        journey.report['error'] = {'type': type(error).__name__, 'operation': journey.sequence,
                                   'phase': journey.phase,
                                   'message': 'Qualification did not finish; inspect private operation evidence'}
        (journey.private / 'failure.txt').write_text(traceback.format_exc())
    finally:
        journey.finish()
    print(json.dumps({'ok': journey.report['ok'], 'result': str(journey.evidence / 'result.json')}))
    return 0 if journey.report['ok'] else 1


if __name__ == '__main__':
    raise SystemExit(main())
