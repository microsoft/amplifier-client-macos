"""One fresh online-package journey in an explicitly disposable hosted Mac.

Uses the real signed package and Installer engine. Hosted sudo is preauthorized;
this does not prove Apple's administrator-password UI or physical Intel hardware.
The clean browser proves normal TLS and the sign-in page, without authenticating
as the runner. The canonical installed fixture separately proves a real model.
No account password, authorization policy or browser credential is changed.
"""
import argparse
import ctypes
import datetime
import hashlib
import json
import os
from pathlib import Path
import platform
import pwd
import re
import stat
import subprocess
import sys
import time
import uuid

import qualify_host_setup_ui as common

REPOSITORY = 'microsoft/amplifier-client-macos'
BUNDLE = 'com.microsoft.amplifier.online-installer'
INSTALLED = Path('/Library/Application Support/Amplifier Installer')
EXECUTABLE = INSTALLED / 'Amplifier Installer.app/Contents/MacOS/AmplifierPackageInstaller'
CHROME = Path('/Applications/Google Chrome.app/Contents/MacOS/Google Chrome')

# This uses the same observer/actor as the normal button reader, but never reads
# titles, text, buttons or other window contents, and never activates or clicks.
LAUNCH_OBSERVER = r'''
function run(argv) {
  const result = {processes:[]};
  function code(error) {
    for (const name of ['errorNumber', 'number']) {
      const value = error[name];
      if (typeof value === 'number' && Number.isInteger(value) && Math.abs(value) <= 2147483647) return value;
    }
    return null;
  }
  try { ObjC.import('ApplicationServices'); result.axTrusted = Boolean($.AXIsProcessTrusted()); }
  catch (error) { result.axTrustError = code(error); }
  const se = Application('System Events');
  try { result.uiElementsEnabled = Boolean(se.UIElementsEnabled()); }
  catch (error) { result.uiElementsError = code(error); }
  try {
    const processes = se.applicationProcesses.whose({bundleIdentifier:argv[0]})();
    result.matchingProcessCount = processes.length;
    for (const p of processes.slice(0, 8)) {
      const item = {};
      try { item.pid = p.unixId(); }
      catch (error) { item.pidError = code(error); }
      try { item.windowCount = p.windows().length; }
      catch (error) { item.windowError = code(error); }
      result.processes.push(item);
    }
  } catch (error) { result.processQueryError = code(error); }
  return JSON.stringify(result);
}
'''


def observer_result(value):
    """Keep only known booleans, numeric statuses and counts from osascript."""
    require(isinstance(value, dict), 'The launch observer returned no structured result')
    result = {}
    for name in ('axTrusted', 'uiElementsEnabled'):
        if type(value.get(name)) is bool:
            result[name] = value[name]
    for name in ('axTrustError', 'uiElementsError', 'processQueryError'):
        if name in value:
            result[name] = diagnostic_number(value[name], nullable=True)
    if 'matchingProcessCount' in value:
        result['matchingProcessCount'] = diagnostic_number(value['matchingProcessCount'], minimum=0)
    rows = value.get('processes', [])
    require(isinstance(rows, list) and len(rows) <= 8, 'The launch observer exceeded its process bound')
    result['processes'] = []
    for row in rows:
        require(isinstance(row, dict), 'The launch observer returned an invalid process')
        item = {}
        for name in ('pid', 'windowCount'):
            if name in row:
                item[name] = diagnostic_number(row[name], minimum=1 if name == 'pid' else 0)
        for name in ('pidError', 'windowError'):
            if name in row:
                item[name] = diagnostic_number(row[name], nullable=True)
        result['processes'].append(item)
    return result


def diagnostic_number(value, *, minimum=-2147483648, nullable=False):
    require((nullable and value is None) or (type(value) is int and minimum <= value <= 2147483647),
            'The launch observer returned an invalid numeric status')
    return value


def installer_processes(text):
    """Filter the numeric ps inventory to this exact installed executable."""
    rows = []
    for line in text.splitlines():
        parts = line.strip().split(None, 4)
        if len(parts) != 5 or parts[4] != str(EXECUTABLE):
            continue
        require(all(p.isascii() and p.isdecimal() for p in parts[:4]),
                'The installer process identity was not numeric')
        pid, uid, euid, parent = (int(p) for p in parts[:4])
        rows.append({'pid': pid, 'uid': uid, 'euid': euid, 'parentPID': parent})
    require(len(rows) <= 8, 'The installer process inventory exceeded its bound')
    return rows


def installer_role(command):
    prefix = str(EXECUTABLE) + ' '
    if not command.startswith(prefix):
        return 'unrecognized'
    args = command[len(prefix):].strip().split()
    if args[:1] in (['install'], ['user-install']) and (len(args) == 1 or
            (len(args) == 3 and args[1] == '--channel' and args[2] in ('recommended', 'preview', 'experimental'))):
        return args[0]
    return 'unrecognized'


def direct_accessibility(cf, pids, deadline):
    """Read a small native AX shape; never values, titles or input actions."""
    ax = ctypes.CDLL('/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices')
    pointer = ctypes.c_void_p
    ax.AXIsProcessTrusted.restype = ctypes.c_bool
    ax.AXUIElementCreateApplication.argtypes = [ctypes.c_int]
    ax.AXUIElementCreateApplication.restype = pointer
    ax.AXUIElementSetMessagingTimeout.argtypes = [pointer, ctypes.c_float]
    ax.AXUIElementSetMessagingTimeout.restype = ctypes.c_int32
    ax.AXUIElementCopyAttributeValue.argtypes = [pointer, pointer, ctypes.POINTER(pointer)]
    ax.AXUIElementCopyAttributeValue.restype = ctypes.c_int32
    cf.CFGetTypeID.argtypes = [pointer]; cf.CFGetTypeID.restype = ctypes.c_ulong
    cf.CFArrayGetTypeID.restype = ctypes.c_ulong
    cf.CFStringGetTypeID.restype = ctypes.c_ulong
    cf.CFStringGetCString.argtypes = [pointer, pointer, ctypes.c_long, ctypes.c_uint32]
    cf.CFStringGetCString.restype = ctypes.c_bool
    result = {'callerAXTrusted': bool(ax.AXIsProcessTrusted()), 'permissionRequested': False,
              'candidateCount': len(pids), 'processes': []}
    labels = {'AXRole': {'AXApplication', 'AXWindow', 'AXSheet', 'AXGroup', 'AXButton', 'AXStaticText',
                         'AXPopUpButton', 'AXMenuBar', 'AXUnknown'},
              'AXSubrole': {'AXDialog', 'AXSystemDialog', 'AXStandardWindow', 'AXFloatingWindow', 'AXUnknown'}}
    keys = {name: cf.CFStringCreateWithCString(None, name.encode('ascii'), 0x08000100)
            for name in ('AXWindows', 'AXChildren', 'AXRole', 'AXSubrole')}
    try:
        require(all(keys.values()), 'Native accessibility property keys were unavailable')
        def copy(element, attribute):
            if time.monotonic() + 0.25 >= deadline:
                result['deadlineReached'] = True
                return None, pointer()
            value = pointer()
            status = int(ax.AXUIElementCopyAttributeValue(element, keys[attribute], ctypes.byref(value)))
            return status, value
        for pid in pids[:2]:
            row = {'pid': pid}; result['processes'].append(row)
            app = ax.AXUIElementCreateApplication(pid)
            if not app:
                row['applicationCreated'] = False
                continue
            try:
                row['messagingTimeoutStatus'] = int(ax.AXUIElementSetMessagingTimeout(app, 0.25))
                if row['messagingTimeoutStatus'] != 0:
                    continue
                for attribute in ('AXWindows', 'AXChildren'):
                    status, values = copy(app, attribute)
                    if status is None:
                        row[attribute] = {'attempted': False}
                        return result
                    observed = {'status': status}; row[attribute] = observed
                    try:
                        if status or not values:
                            continue
                        if cf.CFGetTypeID(values) != cf.CFArrayGetTypeID():
                            observed['valueType'] = 'not-array'
                            continue
                        count = cf.CFArrayGetCount(values)
                        observed.update(count=count, truncated=count > 4, roles=[])
                        for index in range(min(count, 4)):
                            element = cf.CFArrayGetValueAtIndex(values, index)
                            item = {'messagingTimeoutStatus': int(ax.AXUIElementSetMessagingTimeout(element, 0.25))}
                            observed['roles'].append(item)
                            if item['messagingTimeoutStatus'] != 0:
                                continue
                            for name, allowed in labels.items():
                                code, value = copy(element, name)
                                if code is None:
                                    return result
                                item[name + 'Status'] = code
                                try:
                                    if code or not value:
                                        continue
                                    buffer = ctypes.create_string_buffer(96)
                                    if cf.CFGetTypeID(value) == cf.CFStringGetTypeID() and cf.CFStringGetCString(value, buffer, len(buffer), 0x08000100):
                                        text = buffer.value.decode('utf-8', errors='replace')
                                        item[name] = text if text in allowed else 'other'
                                finally:
                                    if value: cf.CFRelease(value)
                    finally:
                        if values: cf.CFRelease(values)
            finally:
                cf.CFRelease(app)
    finally:
        for key in keys.values():
            if key: cf.CFRelease(key)
    return result


def native_launch_context(pids, *, ax_pids=(), deadline):
    """Read only native session flags and WindowServer counts, never contents."""
    cf = ctypes.CDLL('/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation')
    cg = ctypes.CDLL('/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics')
    security = ctypes.CDLL('/System/Library/Frameworks/Security.framework/Security')
    pointer = ctypes.c_void_p
    cf.CFRelease.argtypes = [pointer]
    cf.CFArrayGetCount.argtypes = [pointer]; cf.CFArrayGetCount.restype = ctypes.c_long
    cf.CFArrayGetValueAtIndex.argtypes = [pointer, ctypes.c_long]; cf.CFArrayGetValueAtIndex.restype = pointer
    cf.CFDictionaryGetValue.argtypes = [pointer, pointer]; cf.CFDictionaryGetValue.restype = pointer
    cf.CFStringCreateWithCString.argtypes = [pointer, ctypes.c_char_p, ctypes.c_uint32]
    cf.CFStringCreateWithCString.restype = pointer
    cf.CFNumberGetValue.argtypes = [pointer, ctypes.c_int, pointer]; cf.CFNumberGetValue.restype = ctypes.c_bool
    cf.CFBooleanGetValue.argtypes = [pointer]; cf.CFBooleanGetValue.restype = ctypes.c_bool
    cg.CGWindowListCopyWindowInfo.argtypes = [ctypes.c_uint32, ctypes.c_uint32]
    cg.CGWindowListCopyWindowInfo.restype = pointer
    cg.CGPreflightScreenCaptureAccess.restype = ctypes.c_bool
    security.SessionGetInfo.argtypes = [ctypes.c_uint32, pointer, pointer]
    security.SessionGetInfo.restype = ctypes.c_int32
    session, attributes = ctypes.c_uint32(), ctypes.c_uint32()
    status = security.SessionGetInfo(0xffffffff, ctypes.byref(session), ctypes.byref(attributes))
    result = {'sessionInfoStatus': int(status), 'windowCounts': [],
              'screenCapturePreflightAllowed': bool(cg.CGPreflightScreenCaptureAccess())}
    if status == 0:
        result['observerSession'] = {'id': session.value, 'hasGraphicAccess': bool(attributes.value & 0x10),
                                    'hasTTY': bool(attributes.value & 0x20), 'isRemote': bool(attributes.value & 0x1000)}
    result['directAX'] = direct_accessibility(cf, ax_pids, deadline)
    windows = cg.CGWindowListCopyWindowInfo(0, 0)
    if not windows:
        result['windowListAvailable'] = False
        return result
    keys = []
    try:
        keys = [cf.CFStringCreateWithCString(None, name, 0x08000100)
                for name in (b'kCGWindowOwnerPID', b'kCGWindowIsOnscreen')]
        require(all(keys), 'Native window property keys were unavailable')
        count = cf.CFArrayGetCount(windows)
        result.update(windowListAvailable=True, windowListTruncated=count > 8192)
        counts = {pid: {'pid': pid, 'total': 0, 'onScreen': 0} for pid in pids}
        for index in range(min(count, 8192)):
            row = cf.CFArrayGetValueAtIndex(windows, index)
            owner = cf.CFDictionaryGetValue(row, keys[0]); number = ctypes.c_longlong()
            if not owner or not cf.CFNumberGetValue(owner, 4, ctypes.byref(number)) or number.value not in counts:
                continue
            counts[number.value]['total'] += 1
            visible = cf.CFDictionaryGetValue(row, keys[1])
            counts[number.value]['onScreen'] += int(bool(visible and cf.CFBooleanGetValue(visible)))
        result['windowCounts'] = list(counts.values())
    finally:
        for key in keys:
            if key: cf.CFRelease(key)
        cf.CFRelease(windows)
    return result


class Refusal(ValueError):
    """A fixed fixture-authored explanation, safe for its finite report."""


def require(value, message):
    if not value:
        raise Refusal(message)


def check_candidate(folder, proof, args):
    receipt = json.loads((folder / 'online-installer/ONLINE-INSTALLER.json').read_bytes())
    notary = json.loads((folder / 'online-installer/NOTARY.json').read_bytes())
    package = folder / 'online-installer/Amplifier-Installer.pkg'
    require(proof['artifactId'] == args.artifact
            and proof['source'] == args.native_source
            and receipt.get('schemaVersion') == 1
            and receipt.get('kind') == 'amplifier-online-installer-macos'
            and receipt.get('nativeSource') == args.native_source
            and receipt.get('bootstrapSource') == args.bootstrap_source
            and receipt.get('bootstrapSHA256') == args.bootstrap_sha256
            and receipt.get('architectures') == ['arm64', 'x86_64']
            and receipt.get('signed') is True and receipt.get('notarized') is True
            and notary.get('status') == 'Accepted'
            and notary.get('id') == receipt.get('notaryRequest'),
            'The original signed package selection changed')
    selected = folder / 'online-installer-evidence/selected-original.json'
    original = json.loads(selected.read_bytes())
    require(receipt.get('bootstrapOriginal') == original
            and receipt.get('bootstrapOriginalSHA256') == common.sha(selected)
            and original.get('source') == args.bootstrap_source
            and original.get('bootstrapSHA256') == args.bootstrap_sha256,
            'The original bootstrap selection changed')
    require(not package.is_symlink() and package.is_file()
            and receipt.get('asset') == {'name': package.name, 'size': package.stat().st_size,
                                          'sha256': common.sha(package)},
            'The original signed package bytes changed')
    return receipt, package


def check_installed(record, root, args):
    require(record.get('phase') == 'complete' and record.get('root') == str(root)
            and record.get('home') == str(root / 'app')
            and record.get('launcher') == str(root / 'bin/amplifier-unified')
            and record.get('bootstrap') == str(root / 'bootstrap/python')
            and record.get('target') == args.target
            and record.get('version') == args.expected_version
            and record.get('revision') == args.expected_source,
            'The fresh installation differs from the selected public application')
    # This is a fresh case, never an adoption of an existing shared home.
    require(record.get('paths') in (None, {k: str(root / n) for k, n in
            [('home', 'app'), ('shared', 'shared'), ('ownership', 'ownership'), ('workspace', 'workspace')]}),
            'Fresh setup retained another installation data root')


def check_browser(dom):
    require('chrome-error://' not in dom and 'ERR_CERT_' not in dom
            and re.search(r'<form\b[^>]*action=["\']/login(?:\?[^"\']*)?["\']', dom)
            and re.search(r'<input\b[^>]*name=["\']password["\']', dom)
            and re.search(r'<input\b[^>]*name=["\']username["\']', dom),
            'The clean browser did not render the normal trusted sign-in page')


class Journey:
    def __init__(self, args):
        console_uid = Path('/dev/console').stat().st_uid if sys.platform == 'darwin' else 0
        common.hosted_guard(os.environ, sys.platform, os.getuid(), Path.home(),
                            pwd.getpwuid(os.getuid()).pw_dir, console_uid)
        require(pwd.getpwuid(os.getuid()).pw_name == 'runner' and os.getuid() == 501
                and Path.home() == Path('/Users/runner'), 'Use the original disposable hosted runner account')
        self.args = args
        self.output = args.output.resolve()
        temporary = Path(os.environ['RUNNER_TEMP']).resolve()
        require(self.output.is_relative_to(temporary) and self.output != temporary,
                'Keep evidence in this hosted job temporary directory')
        self.output.mkdir(mode=0o700, parents=True, exist_ok=False)
        self.private = Path.home() / 'Library/Caches/AmplifierOnlineQualification' / uuid.uuid4().hex
        self.private.mkdir(mode=0o700, parents=True, exist_ok=False)
        self.connection = self.private / 'connection.json'
        self.root = Path.home() / 'Library/Application Support/Amplifier'
        self.installer = None
        self.installation_started = False
        self.initialized = False
        self.registration_sha256 = None
        self.phase = 'preflight'
        self.report = {'schemaVersion': 1, 'ok': False, 'target': args.target,
            'physicalHardware': False, 'adminApproval': 'hosted preauthorized sudo',
            'administratorPasswordUITested': False, 'browserAuthenticated': False,
            'mode': 'launch-only' if args.launch_only else 'qualification',
            'productQualified': False,
            'startedAt': datetime.datetime.now(datetime.timezone.utc).isoformat()}

    def run(self, command, *, input=None, timeout=60, check=True):
        result = subprocess.run([str(x) for x in command], input=input, text=True,
                                capture_output=True, timeout=timeout)
        require(not check or result.returncode == 0,
                f'{self.phase} command did not complete (exit {result.returncode})')
        return result

    def window(self, action='inspect', button='', pid=None, title=''):
        # Read only the one public native confirmation, never SecurityAgent.
        result = json.loads(self.run(['/usr/bin/osascript', '-l', 'JavaScript', '-',
            BUNDLE, action, button, str(pid or ''), title], input=common.JXA, timeout=20).stdout)
        if result.get('pid'):
            actual = self.run(['/bin/ps', '-p', str(result['pid']), '-o', 'comm=']).stdout.strip()
            require(actual == str(EXECUTABLE), 'The native confirmation process changed')
        return result

    def wait_button(self, name, *, title, seconds):
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            require(self.installer.poll() is None, 'Installer exited before its native confirmation')
            view = self.window(button=name, title=title)
            self.report['lastNativeWindow'] = {k: view.get(k) for k in
                ('present', 'pid', 'title', 'buttons', 'texts', 'windowCount', 'windowSummaries')}
            texts = [text for window in view.get('windowSummaries', []) for text in window['texts']]
            require('Setup needs attention' not in texts,
                    'The original native Setup reported that attention is needed')
            if view.get('present') and any(b['name'] == name and b['enabled'] for b in view['buttons']):
                require(title in view.get('texts', []), 'The native confirmation is for another operation')
                active = self.window('activate', name, view['pid'], title)
                require(active.get('present') and active.get('frontmost')
                        and title in active.get('texts', []),
                        'The verified native confirmation is not active')
                self.report.setdefault('nativeWindows', []).append({'title': title, 'button': name, 'pid': view['pid']})
                return active
            time.sleep(1)
        raise TimeoutError('The original Installer operation has not reached its expected confirmation')

    def launch_snapshot(self, deadline):
        def run(command, **kwargs):
            remaining = deadline - time.monotonic()
            require(remaining > 0, 'The bounded launch observation ended')
            kwargs['timeout'] = min(kwargs.pop('timeout', 5), remaining)
            return self.run(command, **kwargs)
        snapshot = {'currentUID': os.getuid(), 'effectiveUID': os.geteuid(),
                    'consoleUID': Path('/dev/console').stat().st_uid,
                    'targetBootstrapObserved': False, 'probeStage': 'process-inventory'}
        # Preserve earlier observations even if a later native probe is refused.
        self.report.setdefault('launchDiagnostics', []).append(snapshot)
        inventory = run(['/bin/ps', '-Aww', '-o', 'pid=,ruid=,uid=,ppid=,comm='])
        rows = installer_processes(inventory.stdout)
        snapshot['installerProcesses'] = rows
        snapshot['probeStage'] = 'process-roles'
        for row in rows:
            role = run(['/bin/ps', '-ww', '-p', str(row['pid']), '-o', 'command='], check=False)
            row['role'] = installer_role(role.stdout.strip()) if role.returncode == 0 else 'exited'
            try:
                row['posixSessionID'] = os.getsid(row['pid'])
            except OSError as error:
                row['sessionError'] = error.errno
        snapshot['probeStage'] = 'observer-bootstrap'
        # No print-domain/service dictionary: it can contain environment values.
        manager_uid = run(['/bin/launchctl', 'manageruid'], check=False)
        manager_name = run(['/bin/launchctl', 'managername'], check=False)
        uid_text, name = manager_uid.stdout.strip(), manager_name.stdout.strip()
        snapshot['observerBootstrap'] = {'uidStatus': manager_uid.returncode, 'nameStatus': manager_name.returncode,
            'uid': int(uid_text) if uid_text.isascii() and uid_text.isdecimal() else None,
            'name': name if name in ('Aqua', 'System', 'Background', 'LoginWindow') else 'other'}
        remaining = deadline - time.monotonic()
        require(remaining > 0, 'The bounded launch observation ended')
        domain = subprocess.run(['/bin/launchctl', 'print', 'gui/' + str(os.getuid())],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=min(5, remaining))
        snapshot['guiDomainQueryStatus'] = domain.returncode
        snapshot['probeStage'] = 'accessibility-observer'
        probe = run(['/usr/bin/osascript', '-l', 'JavaScript', '-', BUNDLE],
            input=LAUNCH_OBSERVER, timeout=20, check=False)
        snapshot['observerExitCode'] = probe.returncode
        if probe.returncode == 0:
            snapshot['observer'] = observer_result(json.loads(probe.stdout))
        snapshot['probeStage'] = 'native-session-and-window-server'
        snapshot['native'] = native_launch_context([row['pid'] for row in rows],
            ax_pids=[row['pid'] for row in rows if row['uid'] == row['euid'] == os.getuid()
                     and row['role'] == 'user-install'], deadline=deadline)
        snapshot['probeStage'] = 'complete'
        return snapshot

    def diagnose_launch(self):
        # Same original 90-second bound; no secret, button reader or input path.
        self.phase = 'native-launch-diagnostic'
        started = time.monotonic()
        for after in (1, 30, 80):
            while time.monotonic() - started < after and self.installer.poll() is None:
                time.sleep(max(0, min(1, after - (time.monotonic() - started))))
            snapshot = self.launch_snapshot(started + 90)
            snapshot['elapsedSeconds'] = round(time.monotonic() - started, 3)
            snapshot['installerExitCode'] = self.installer.poll()
            if snapshot['installerExitCode'] is not None or any(
                    row.get('windowCount', 0) > 0 for row in snapshot.get('observer', {}).get('processes', [])):
                break
        self.report['diagnosticCompleted'] = True
        self.report['diagnosticLimits'] = [
            'No Continue, model, browser or installed-service check was attempted.',
            'Process POSIX session IDs and observer GUI context do not prove a target bootstrap namespace.',
            'WindowServer visibility can be restricted; its screen-capture preflight is reported without prompting.',
            'The original hosted guest lifecycle owns remaining package processes and files.']

    def state(self, operation, **extra):
        request = {'schemaVersion': 1, 'operation': operation, 'case': 'online-fresh',
            'privateDirectory': str(self.private), 'installationRoot': str(self.root),
            'expectedVersion': self.args.expected_version, 'expectedRevision': self.args.expected_source,
            **extra}
        result = self.run([self.root / 'bootstrap/python/bin/python3.13', '-B', '-I',
            self.args.state_owner / 'tests/fixtures/consumer_macos_ui_state.py'],
            input=json.dumps(request), timeout=900)
        value = json.loads(result.stdout)
        require(value.get('schemaVersion') == 1 and value.get('ok') is True,
                'The canonical installed helper did not confirm ' + operation)
        return value

    def trust_receipt(self):
        network = json.loads(common.owned_file(self.root / 'app/config/consumer-network.json'))
        identity = network.get('installationId')
        require(isinstance(identity, str) and re.fullmatch('[a-f0-9]{32}', identity), 'Invalid installed network identity')
        value = json.loads(self.run(['sudo', '-n', '/bin/cat', INSTALLED / 'Trust' / (identity + '.json')]).stdout)
        require(value.get('installationID') == identity and value.get('uid') == os.getuid()
                and value.get('root') == str(self.root) and value.get('home') == str(self.root / 'app'),
                'The saved trust belongs to another installation')
        return identity, {k: value[k] for k in ('installationID', 'phase', 'owned', 'derSHA256')}

    def execute(self, key):
        a = self.args
        common.hosted_guard(os.environ, sys.platform, os.getuid(), Path.home(),
                            pwd.getpwuid(os.getuid()).pw_dir, Path('/dev/console').stat().st_uid)
        arch = {'arm64': 'aarch64', 'x86_64': 'x86_64'}.get(platform.machine())
        require(a.target == 'darwin-' + str(arch), 'This runner has the wrong architecture')
        require(not any(os.path.lexists(p) for p in [self.root, INSTALLED,
            Path.home() / 'Library/LaunchAgents/com.microsoft.amplifier-unified.plist',
            Path.home() / '.amplifier-unified', Path.home() / '.amplifier']),
            'This runner already contains an installation; keep it unchanged')
        if not a.launch_only:
            require(CHROME.is_file(), 'This runner lacks the existing Chrome browser')
        common.preflight_state_owner(a.state_owner, a.qualification_source, self.run)
        require(a.launch_only or bool(key), 'The scoped configured API key is missing')
        self.run(['sudo', '-n', 'true'])
        package_owner = common.module(Path(__file__).with_name('package-online-installer.py'))
        handoff = package_owner.shared_module(a.state_owner, a.qualification_source, 'consumer_release_handoff')
        folder = self.output / 'original'
        proof = handoff.Github().artifact(REPOSITORY,
            {'runId': str(a.candidate_run), 'attempt': a.candidate_attempt, 'source': a.native_source},
            workflows=['online-installer-candidate.yml'], name='amplifier-online-installer-macos', destination=folder)
        metadata, package = check_candidate(folder, proof, a)
        self.report.update(original=proof, package=metadata['asset'], nativeSource=a.native_source)
        self.phase = 'native-package-verification'
        for command in [['pkgutil', '--check-signature', package], ['xcrun', 'stapler', 'validate', package],
                        ['spctl', '--assess', '--type', 'install', '--verbose=2', package]]:
            self.run(command, timeout=90)
        self.report['signatureStapleGatekeeper'] = True
        self.phase = 'native-package-install'
        # No raw system install log is read or uploaded. The child outputs stay
        # private to this disposable job; even an error report exposes no values.
        self.installer = subprocess.Popen(['sudo', '-n', '/usr/sbin/installer', '-pkg', str(package), '-target', '/'],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.installation_started = True
        if a.launch_only:
            self.diagnose_launch()
            return
        view = self.wait_button('Continue', title='Set up Amplifier for ' + pwd.getpwuid(os.getuid()).pw_name, seconds=90)
        self.window('click', 'Continue', view['pid'], 'Set up Amplifier for ' + pwd.getpwuid(os.getuid()).pw_name)
        self.phase = 'native-package-ready'
        view = self.wait_button('Done', title='Amplifier is ready', seconds=1800)
        self.window('click', 'Done', view['pid'], 'Amplifier is ready')
        require(self.installer.wait(timeout=30) == 0, 'The original Installer did not confirm success')
        self.report['installerCompleted'] = True
        record = json.loads(common.owned_file(self.root / 'consumer-installation.json'))
        check_installed(record, self.root, a)
        observed = self.state('observe')
        require(observed.get('authenticated') is True and observed.get('consumer') is True
                and observed.get('serviceReady') is True, 'The installed service is not authenticated and ready')
        self.report['installed'] = {k: observed.get(k) for k in ('authenticated', 'consumer', 'serviceReady', 'version', 'revision')}
        registration = Path.home() / 'Library/LaunchAgents/com.microsoft.amplifier-unified.plist'
        self.registration_sha256 = hashlib.sha256(common.owned_file(registration)).hexdigest()
        identity, receipt = self.trust_receipt()
        require(receipt['phase'] == 'installed', 'The native trust import is not confirmed')
        self.report['trust'] = receipt
        self.phase = 'clean-browser-signin'
        network = json.loads(common.owned_file(self.root / 'app/config/consumer-network.json'))
        port = network.get('port'); require(type(port) is int and 1 <= port <= 65535, 'Invalid installed port')
        origin = 'https://localhost:' + str(port)
        browser = self.run([CHROME, '--headless=new', '--no-first-run', '--no-default-browser-check',
            '--user-data-dir=' + str(self.private / 'chrome'), '--virtual-time-budget=10000',
            '--screenshot=' + str(self.output / 'signin.png'), '--dump-dom', origin], timeout=60)
        check_browser(browser.stdout)
        self.report['browser'] = {'normalTLS': True, 'cleanProfile': True, 'signInPage': True,
            'authenticated': False, 'mode': 'installed Chrome headless', 'origin': origin,
            'domSHA256': hashlib.sha256(browser.stdout.encode()).hexdigest()}
        self.phase = 'real-installed-model'
        with open(self.connection, 'x', opener=lambda p, flags: os.open(p, flags, 0o600)) as output:
            json.dump(common.connection_input(key, 'gpt-6.2-sol', 'https://api.openai.com/v1'), output)
        info = self.connection.lstat()
        (self.output / 'private-cleanup.json').write_text(json.dumps({'path': str(self.connection),
            'uid': info.st_uid, 'device': info.st_dev, 'inode': info.st_ino}) + '\n')
        nonce = 'AMPLIFIER-ONLINE-' + uuid.uuid4().hex.upper()
        self.initialized = True
        model = self.state('initialize', connectionFile=str(self.connection), nonce=nonce)
        self.report['model'] = common.check_model(model, nonce)
        self.report['ok'] = True

    def finish(self):
        cleanup = {'privateConnectionRemoved': False, 'serviceRemoved': False, 'trustRemoved': False,
                   'remainingFiles': 'disposed by original GitHub-hosted job lifecycle',
                   'guestDisposalObservedByThisProcess': False}
        live = self.installer is not None and self.installer.poll() is None
        cleanup['installerStillRunning'] = live
        try:
            if not live and self.initialized:
                cleanup['model'] = self.state('cleanup')
            if self.installation_started and not live and (self.root / 'consumer-installation.json').is_file():
                record = json.loads(common.owned_file(self.root / 'consumer-installation.json'))
                check_installed(record, self.root, self.args)
                registration = Path.home() / 'Library/LaunchAgents/com.microsoft.amplifier-unified.plist'
                require(self.registration_sha256 is not None and
                        hashlib.sha256(common.owned_file(registration)).hexdigest() == self.registration_sha256,
                        'The owned service changed before cleanup')
                self.run([self.root / 'bin/amplifier-unified', 'service', 'uninstall'], timeout=45)
                cleanup['serviceRemoved'] = not (Path.home() / 'Library/LaunchAgents/com.microsoft.amplifier-unified.plist').exists()
                identity, receipt = self.trust_receipt()
                if receipt['phase'] == 'installed':
                    self.run(['sudo', '-n', EXECUTABLE, 'remove-trust', identity], timeout=45)
                    cleanup['trustRemoved'] = self.trust_receipt()[1]['phase'] == 'removed'
        except Exception as error:
            cleanup['errorType'] = type(error).__name__
        finally:
            try:
                cleanup_private(self.output)
            except Exception as error:
                cleanup['privateCleanupErrorType'] = type(error).__name__
            cleanup['privateConnectionRemoved'] = not self.connection.exists()
        self.report['cleanup'] = cleanup
        self.report['ok'] = (self.report['ok'] and not live and cleanup['privateConnectionRemoved']
                             and cleanup['serviceRemoved'] and cleanup['trustRemoved'])
        self.report['productQualified'] = self.report['ok']
        self.report['finishedAt'] = datetime.datetime.now(datetime.timezone.utc).isoformat()
        (self.output / 'result.json').write_text(json.dumps(self.report, indent=2) + '\n')


def main():
    if sys.argv[1:2] == ['cleanup-private']:
        parser = argparse.ArgumentParser(description='Remove only this job\'s exact private connection file')
        parser.add_argument('--output', type=Path, required=True)
        args = parser.parse_args(sys.argv[2:])
        cleanup_private(args.output)
        return 0
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('candidate-run', 'candidate-attempt', 'artifact'):
        parser.add_argument('--' + name, type=int, required=True)
    for name in ('native-source', 'bootstrap-source', 'bootstrap-sha256', 'qualification-source',
                 'expected-version', 'expected-source', 'target'):
        parser.add_argument('--' + name, required=True)
    parser.add_argument('--state-owner', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--launch-only', action='store_true',
                        help='Observe package launch only; never Continue or read an API credential')
    args = parser.parse_args()
    key = '' if args.launch_only else os.environ.pop('CONSUMER_QUALIFICATION_OPENAI_API_KEY', '')
    journey = Journey(args)
    try:
        journey.execute(key)
    except Exception as error:
        journey.report['failure'] = {'phase': journey.phase, 'errorType': type(error).__name__}
        if isinstance(error, Refusal):
            journey.report['failure']['reason'] = str(error)
    finally:
        del key
        journey.finish()
    # Only finite status reaches logs. No helper stdout or raw system logs.
    print(json.dumps({'ok': journey.report['ok'], 'diagnosticCompleted': journey.report.get('diagnosticCompleted', False),
                      'failure': journey.report.get('failure')}))
    return 0 if journey.report['ok'] or (args.launch_only and journey.report.get('diagnosticCompleted')
                                        and not journey.report.get('failure')) else 1


def cleanup_private(output):
    temporary = Path(os.environ['RUNNER_TEMP']).resolve()
    output = output.resolve()
    require(output.is_relative_to(temporary) and output != temporary, 'Cleanup output is outside this job')
    marker = output / 'private-cleanup.json'
    if not marker.exists():
        return
    record = json.loads(common.owned_file(marker))
    path = Path(record['path'])
    require(path.parent.parent == Path.home() / 'Library/Caches/AmplifierOnlineQualification'
            and re.fullmatch('[a-f0-9]{32}', path.parent.name) and path.name == 'connection.json',
            'The private cleanup path differs from this fixture')
    if os.path.lexists(path):
        info = path.lstat()
        require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and info.st_uid == os.getuid()
                and not info.st_mode & 0o077 and (info.st_uid, info.st_dev, info.st_ino)
                == (record['uid'], record['device'], record['inode']), 'The private connection file changed owner')
        path.unlink()
    (output / 'private-cleanup-result.json').write_text(json.dumps({'connectionFileAbsent': True}) + '\n')


if __name__ == '__main__':
    raise SystemExit(main())
