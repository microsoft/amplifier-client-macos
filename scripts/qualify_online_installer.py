"""One fresh online-package journey in an explicitly disposable hosted Mac.

Uses the real signed package and Installer engine. Hosted sudo is preauthorized;
this does not prove Apple's administrator-password UI or physical Intel hardware.
The clean browser proves normal TLS and the sign-in page, without authenticating
as the runner. The canonical installed fixture separately proves a real model.
No account password, authorization policy or browser credential is changed.
Machine-trust removal requires separate administrator consent and is not part
of this hosted trial. Its exact rule remains for the disposable guest lifecycle;
the result records that removal and guest disposal were not observed.
The separately selected signed desktop app is only launched and observed in
the same disposable account. This is not an in-app update, authenticated native
chat, workspace-layout or Save-panel qualification. No desktop app is rebuilt.
The opt-in first-confirmation mode has no API credential. An optional retained
desktop selection reuses only the full journey's prelaunch verification/staging.
It never continues the Installer and keeps the product/cleanup result failed;
its one passive observation does not qualify installation or guest disposal.
An absent-window capture may sample the same user helper once within the original
deadline. Only fixed main-thread symbols survive; raw output stays private and is removed.
Desktop-only uses the exact retained signed17 app on a fresh hosted Intel account.
It never acquires or runs Installer, selects a channel or supplies a model key.
It opens the exact bundle URL through NSWorkspace once, as the shipped Open
Amplifier action does, then binds the resulting process independently. Acceptance
of the open request is not startup proof. Ordinary app launch can create native
preferences/journal and Sparkle state; no
first-run/update prompt is answered. Only observed process slice and onscreen
window presence are qualified; the last bounded window observation survives
failure. Normal Quit and owned cleanup have separate results. LaunchServices owns
the app process, so observed exit never invents a child exit status.
"""
import argparse
import ctypes
import datetime
import hashlib
import json
import os
from pathlib import Path
import platform
import plistlib
import pwd
import re
import resource
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
import uuid
import zipfile

import qualify_host_setup_ui as common

REPOSITORY = 'microsoft/amplifier-client-macos'
BUNDLE = 'com.microsoft.amplifier.online-installer'
INSTALLED = Path('/Library/Application Support/Amplifier Installer')
EXECUTABLE = INSTALLED / 'Amplifier Installer.app/Contents/MacOS/AmplifierPackageInstaller'
CHROME = Path('/Applications/Google Chrome.app/Contents/MacOS/Google Chrome')
DESKTOP_BUNDLE = 'com.microsoft.amplifier.macos'
INSTALLED_DESKTOP = Path('/Applications/Amplifier.app')
# Infrastructure only: the already-used canonical original artifact reader.
DESKTOP_READER_SOURCE = 'a7084786cf55593de8ed50dbe98afa5f4575cc53'
RETAINED_DESKTOP17 = {'runId': 47017296452, 'attempt': 1, 'artifactId': 15676823795,
    'source': 'e63a84df07f02ca1eb484ea62f52eb65c75db41d', 'version': '0.1.17', 'build': 18,
    'sha256': 'c7c6ea4ccf057bbe147d58d45a343dcc32cc146921b6afa81d9cf7db3492a652'}
DESKTOP_JXA = r'''
function run(args) {
  const matches = Application('System Events').applicationProcesses.whose({bundleIdentifier: args[0]})();
  const owned = matches.filter(app => String(app.unixId()) === args[1]);
  if (owned.length !== 1) return JSON.stringify({present:false, windowCount:0});
  return JSON.stringify({present:true, windowCount:owned[0].windows().length});
}
'''
DESKTOP_OPEN_JXA = r'''
ObjC.import('AppKit');
function run(args) {
  return JSON.stringify({opened:Boolean($.NSWorkspace.sharedWorkspace.openURL(
    $.NSURL.fileURLWithPath(args[0])))});
}
'''
DESKTOP_APPLICATIONS_JXA = r'''
ObjC.import('AppKit');
function run(args) {
  const apps = $.NSWorkspace.sharedWorkspace.runningApplications;
  const pids = [];
  for (let i = 0; i < apps.count; i++) {
    const app = apps.objectAtIndex(i);
    if (ObjC.unwrap(app.bundleIdentifier) === args[2] &&
        ObjC.unwrap(app.bundleURL.path) === args[0] &&
        ObjC.unwrap(app.executableURL.path) === args[1]) {
      pids.push(Number(app.processIdentifier));
      if (pids.length === 2) break;
    }
  }
  return JSON.stringify({pids});
}
'''
DESKTOP_QUIT_JXA = r'''
ObjC.import('AppKit');
function run(args) {
  const apps = $.NSWorkspace.sharedWorkspace.runningApplications;
  for (let i = 0; i < apps.count; i++) {
    const app = apps.objectAtIndex(i);
    if (String(app.processIdentifier) === args[0] && ObjC.unwrap(app.bundleIdentifier) === args[1])
      return JSON.stringify({requested:Boolean(app.terminate)});
  }
  return JSON.stringify({requested:false});
}
'''


def native_process_architecture(pid):
    """Observe the running slice, not lipo's available slices or runner machine.

    Darwin xnu bsd/sys/proc_info.h: PROC_PIDARCHINFO (19), proc_archinfo;
    osfmk/mach/machine.h: CPU_ARCH_ABI64 | CPU_TYPE_X86/CPU_TYPE_ARM.
    """
    require(type(pid) is int and 0 < pid <= 2147483647, 'Invalid desktop process')
    class Architecture(ctypes.Structure):
        _fields_ = [('cpu_type', ctypes.c_int32), ('cpu_subtype', ctypes.c_int32)]
    proc = ctypes.CDLL('/usr/lib/libproc.dylib')
    proc.proc_pidinfo.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_uint64,
                                 ctypes.c_void_p, ctypes.c_int]
    proc.proc_pidinfo.restype = ctypes.c_int
    value = Architecture()
    require(ctypes.sizeof(value) == 8 and
            proc.proc_pidinfo(pid, 19, 0, ctypes.byref(value), 8) == 8,
            'The running desktop architecture is unavailable')
    architecture = {0x01000007: 'x86_64', 0x0100000c: 'arm64'}.get(value.cpu_type)
    require(architecture is not None, 'The running desktop architecture is unsupported')
    return architecture


def desktop_profiles(home):
    """Exact native/Sparkle/WebKit roots; no other app or shared store is removed."""
    library = Path(home) / 'Library'
    return [library / part for part in (
        'Application Support/Amplifier for Mac',
        'Application Support/' + DESKTOP_BUNDLE,
        'Preferences/' + DESKTOP_BUNDLE + '.plist',
        'Caches/' + DESKTOP_BUNDLE,
        'WebKit/' + DESKTOP_BUNDLE,
        'HTTPStorages/' + DESKTOP_BUNDLE,
        'HTTPStorages/' + DESKTOP_BUNDLE + '.binarycookies',
        'Saved Application State/' + DESKTOP_BUNDLE + '.savedState',
        'Containers/' + DESKTOP_BUNDLE)]


def desktop_preferences(*, clear=False):
    """Use the public exact application-domain owner; retain no keys or values.

    Clear is admitted only by the caller's absent-before-launch profile witness.
    Never edit a shared global domain, keychain, notification or TCC database.
    """
    cf = ctypes.CDLL('/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation')
    pointer = ctypes.c_void_p
    cf.CFStringCreateWithCString.argtypes = [pointer, ctypes.c_char_p, ctypes.c_uint32]
    cf.CFStringCreateWithCString.restype = pointer
    cf.CFPreferencesCopyKeyList.argtypes = [pointer, pointer, pointer]
    cf.CFPreferencesCopyKeyList.restype = pointer
    cf.CFPreferencesCopyAppValue.argtypes = [pointer, pointer]
    cf.CFPreferencesCopyAppValue.restype = pointer
    cf.CFArrayGetCount.argtypes = [pointer]; cf.CFArrayGetCount.restype = ctypes.c_long
    cf.CFPreferencesSetMultiple.argtypes = [pointer, pointer, pointer, pointer, pointer]
    cf.CFPreferencesSetMultiple.restype = None
    cf.CFPreferencesSynchronize.argtypes = [pointer, pointer, pointer]
    cf.CFPreferencesSynchronize.restype = ctypes.c_bool
    cf.CFRelease.argtypes = [pointer]; cf.CFRelease.restype = None
    user = pointer.in_dll(cf, 'kCFPreferencesCurrentUser')
    host = pointer.in_dll(cf, 'kCFPreferencesAnyHost')
    app = cf.CFStringCreateWithCString(None, DESKTOP_BUNDLE.encode(), 0x08000100)
    require(app, 'The native preferences domain is unavailable')
    keys = None
    try:
        if clear:
            require(cf.CFPreferencesSynchronize(app, user, host), 'Native preferences could not be refreshed')
        keys = cf.CFPreferencesCopyKeyList(app, user, host)
        if clear:
            cf.CFPreferencesSetMultiple(None, keys, app, user, host)
            require(cf.CFPreferencesSynchronize(app, user, host), 'Native preference cleanup did not settle')
            if keys: cf.CFRelease(keys)
            keys = cf.CFPreferencesCopyKeyList(app, user, host)
        empty = not keys or cf.CFArrayGetCount(keys) == 0
        # Defaults can fall through to the global domain. Refuse effective
        # connection/update state without reading or changing its value.
        for name in ('registeredServices.v1', 'endpoint', 'connectionPaused',
                     'SUEnableAutomaticChecks', 'SUAutomaticallyUpdate', 'SUFeedURL'):
            key = cf.CFStringCreateWithCString(None, name.encode(), 0x08000100)
            require(key, 'The native preference key is unavailable')
            value = None
            try:
                value = cf.CFPreferencesCopyAppValue(key, app)
                empty = empty and not value
            finally:
                if value: cf.CFRelease(value)
                cf.CFRelease(key)
        return bool(empty)
    finally:
        if keys: cf.CFRelease(keys)
        cf.CFRelease(app)


def owned_path_identity(path):
    value = path.lstat()
    require(value.st_uid == os.getuid() and
            (stat.S_ISDIR(value.st_mode) or stat.S_ISREG(value.st_mode)) and
            not value.st_mode & 0o022 and
            (not stat.S_ISREG(value.st_mode) or value.st_nlink == 1),
            'An owned desktop path changed type or owner')
    return (value.st_dev, value.st_ino, value.st_uid, stat.S_IFMT(value.st_mode))


def remove_owned_path(path, identity):
    """Delete only a previously absent, now owned path after process exit."""
    require(owned_path_identity(path) == identity, 'An owned desktop path was replaced')
    for ancestor in path.parents:
        value = ancestor.lstat()
        require(stat.S_ISDIR(value.st_mode) and value.st_uid in (0, os.getuid()),
                'An owned desktop parent is not an ordinary account directory')
    # Do not follow a replaced parent. shutil's fd-based rmtree also checks each
    # opened directory against its original stat and unlinks symlinks as links.
    parent = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        opened, named = os.fstat(parent), path.parent.lstat()
        require((opened.st_dev, opened.st_ino, opened.st_uid, stat.S_IFMT(opened.st_mode)) ==
                (named.st_dev, named.st_ino, named.st_uid, stat.S_IFMT(named.st_mode)) and
                stat.S_ISDIR(opened.st_mode),
                'An owned desktop parent changed')
        count = 0
        if path.is_dir():
            for folder, dirs, files in os.walk(path, followlinks=False):
                for name in dirs + files:
                    value = (Path(folder) / name).lstat(); count += 1
                    require(count <= 20000 and value.st_uid == os.getuid() and
                            (stat.S_ISLNK(value.st_mode) or
                             ((stat.S_ISREG(value.st_mode) or stat.S_ISDIR(value.st_mode)) and
                              not value.st_mode & 0o022 and
                              (not stat.S_ISREG(value.st_mode) or value.st_nlink == 1))),
                            'Desktop cleanup found an unowned or unsupported entry')
            require(owned_path_identity(path) == identity and shutil.rmtree.avoids_symlink_attacks,
                    'Safe owned desktop directory removal is unavailable')
            shutil.rmtree(path.name, dir_fd=parent)
        else:
            value = os.stat(path.name, dir_fd=parent, follow_symlinks=False)
            require((value.st_dev, value.st_ino, value.st_uid, stat.S_IFMT(value.st_mode)) == identity,
                    'An owned desktop file was replaced')
            os.unlink(path.name, dir_fd=parent)
    finally:
        os.close(parent)


# Retained read-only launch reader from 12c6876; no activation or contents.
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


def native_process_identity(pid):
    """Private libproc birth/owner/path witness; never publish these fields."""
    require(type(pid) is int and 0 < pid <= 2147483647, 'Invalid sample process')
    # Darwin proc_info.h: PROC_PIDTBSDINFO (3), struct proc_bsdinfo.
    class BSDInfo(ctypes.Structure):
        _fields_ = [(name, ctypes.c_uint32) for name in (
            'flags', 'status', 'xstatus', 'pid', 'ppid', 'uid', 'gid', 'ruid',
            'rgid', 'svuid', 'svgid', 'reserved')] + [
            ('comm', ctypes.c_char * 16), ('name', ctypes.c_char * 32)] + [
            (name, ctypes.c_uint32) for name in ('nfiles', 'pgid', 'jobc', 'tdev', 'tpgid')] + [
            ('nice', ctypes.c_int32), ('startSeconds', ctypes.c_uint64),
            ('startMicroseconds', ctypes.c_uint64)]
    require(ctypes.sizeof(BSDInfo) == 136, 'Unsupported native process identity layout')
    proc = ctypes.CDLL('/usr/lib/libproc.dylib')
    proc.proc_pidinfo.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_uint64,
                                 ctypes.c_void_p, ctypes.c_int]
    proc.proc_pidinfo.restype = ctypes.c_int
    proc.proc_pidpath.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32]
    proc.proc_pidpath.restype = ctypes.c_int
    value = BSDInfo(); path = ctypes.create_string_buffer(4096)
    require(proc.proc_pidinfo(pid, 3, 0, ctypes.byref(value), ctypes.sizeof(value)) == ctypes.sizeof(value)
            and value.pid == pid and value.startSeconds > 0 and value.startMicroseconds < 1000000,
            'The native process birth identity is unavailable')
    size = proc.proc_pidpath(pid, path, len(path))
    require(0 < size < len(path), 'The native process executable is unavailable')
    return {'pid': value.pid, 'uid': value.ruid, 'euid': value.uid,
            'startedSeconds': value.startSeconds, 'startedMicroseconds': value.startMicroseconds,
            'executable': os.fsdecode(path.value)}


# Exact symbols only. Unknown symbols, addresses, paths and other threads never
# enter the result. These are observations, not inferred failure categories.
WAIT_SAMPLE_SYMBOLS = {
    'AmplifierPackageInstaller': (
        'userInstall(channel:)', 'specialized userInstall(channel:)',
        'static PackageAccount.current()', 'static PackageAccount.console()',
        'static PackageApplication.shared.getter',
        'closure #1 in variable initialization expression of static PackageApplication.shared'),
    'SystemConfiguration': ('SCDynamicStoreCopyConsoleUser',),
    'libsystem_info.dylib': ('getpwuid', 'getpwuid_r'),
    'AppKit': ('+[NSApplication sharedApplication]', '-[NSApplication init]',
        '-[NSApplication finishLaunching]', '-[NSApplication setActivationPolicy:]',
        '-[NSApplication activateIgnoringOtherApps:]', '-[NSAlert runModal]',
        '-[NSApplication runModalForWindow:]', '-[NSApplication beginModalSessionForWindow:]'),
    'CoreFoundation': ('CFRunLoopRunSpecific', '__CFRunLoopRun', '__CFRunLoopServiceMachPort',
        '_CFRunLoopRunSpecificWithOptions'),
    'libsystem_kernel.dylib': ('mach_msg2_trap', 'mach_msg_trap', '__psynch_cvwait',
        'semaphore_wait_trap', 'semaphore_timedwait_trap', '__ulock_wait', '__ulock_wait2',
        '__psynch_mutexwait', 'kevent', 'kevent64'),
    'libdispatch.dylib': ('_dispatch_sync_f_slow', '_dispatch_group_wait_slow',
        '_dispatch_semaphore_wait_slow', '_dispatch_mach_send_and_wait_for_reply',
        '__DISPATCH_WAIT_FOR_QUEUE__'),
}
WAIT_SAMPLE_MAX_BYTES = 512 * 1024


def sample_frames(text, pid):
    """Project only fixed main-thread symbols from this process's sample."""
    require(len(text) <= WAIT_SAMPLE_MAX_BYTES, 'The process sample exceeded its bound')
    headers = re.findall(r'^Process:\s+AmplifierPackageInstaller \[([0-9]+)\]\s*$', text, re.MULTILINE)
    require(headers == [str(pid)], 'The process sample identity differs')
    graph = False; main = False; found = False; frames = set()
    for line in text.splitlines():
        if line == 'Call graph:':
            graph = True
            continue
        if line.startswith(('Total number in stack', 'Sort by top of stack', 'Binary Images:')):
            graph = False
        if not graph:
            continue
        if re.match(r'^\s+[0-9]+ Thread_[0-9]+\b', line):
            main = bool(re.search(r'\bcom\.apple\.main-thread\b', line))
            found = found or main
            continue
        if main:
            frame = re.match(r'^[\s+!:|]*[0-9]+ (.{1,240}?)\s+\(in ([A-Za-z0-9_.]{1,64})\)(?: |$)', line)
            if frame:
                function, module = frame.groups()
                if function in WAIT_SAMPLE_SYMBOLS.get(module, ()):
                    frames.add((module, function))
    return {'mainThreadObserved': found,
            'frames': [{'module': module, 'function': function} for module, function in sorted(frames)]}


def sample_file_limit():
    # Child-only output bound, not a permission/entitlement change.
    resource.setrlimit(resource.RLIMIT_FSIZE, (WAIT_SAMPLE_MAX_BYTES, WAIT_SAMPLE_MAX_BYTES))


def native_window_counts(pids, user_pids, deadline):
    """The historical 12c6876 native readers, limited to AXWindows/counts."""
    pointer = ctypes.c_void_p
    cf = ctypes.CDLL('/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation')
    ax = ctypes.CDLL('/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices')
    cg = ctypes.CDLL('/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics')
    cf.CFRelease.argtypes = [pointer]; cf.CFRelease.restype = None
    cf.CFGetTypeID.argtypes = [pointer]; cf.CFGetTypeID.restype = ctypes.c_ulong
    cf.CFArrayGetTypeID.restype = ctypes.c_ulong
    cf.CFArrayGetCount.argtypes = [pointer]; cf.CFArrayGetCount.restype = ctypes.c_long
    cf.CFArrayGetValueAtIndex.argtypes = [pointer, ctypes.c_long]; cf.CFArrayGetValueAtIndex.restype = pointer
    cf.CFDictionaryGetValue.argtypes = [pointer, pointer]; cf.CFDictionaryGetValue.restype = pointer
    cf.CFStringCreateWithCString.argtypes = [pointer, ctypes.c_char_p, ctypes.c_uint32]
    cf.CFStringCreateWithCString.restype = pointer
    cf.CFNumberGetValue.argtypes = [pointer, ctypes.c_int, pointer]; cf.CFNumberGetValue.restype = ctypes.c_bool
    cf.CFBooleanGetValue.argtypes = [pointer]; cf.CFBooleanGetValue.restype = ctypes.c_bool
    ax.AXIsProcessTrusted.restype = ctypes.c_bool
    ax.AXUIElementCreateApplication.argtypes = [ctypes.c_int]; ax.AXUIElementCreateApplication.restype = pointer
    ax.AXUIElementSetMessagingTimeout.argtypes = [pointer, ctypes.c_float]
    ax.AXUIElementSetMessagingTimeout.restype = ctypes.c_int32
    ax.AXUIElementCopyAttributeValue.argtypes = [pointer, pointer, ctypes.POINTER(pointer)]
    ax.AXUIElementCopyAttributeValue.restype = ctypes.c_int32
    cg.CGPreflightScreenCaptureAccess.restype = ctypes.c_bool
    cg.CGWindowListCopyWindowInfo.argtypes = [ctypes.c_uint32, ctypes.c_uint32]
    cg.CGWindowListCopyWindowInfo.restype = pointer
    result = {'callerAXTrusted': bool(ax.AXIsProcessTrusted()), 'permissionRequested': False,
              'screenCapturePreflightAllowed': bool(cg.CGPreflightScreenCaptureAccess()),
              'directAX': [], 'directAXTruncated': len(user_pids) > 2}
    key = cf.CFStringCreateWithCString(None, b'AXWindows', 0x08000100)
    require(bool(key), 'The native window-count property is unavailable')
    try:
        for pid in user_pids[:2]:
            row = {'pid': pid, 'status': None, 'windowCount': None}; result['directAX'].append(row)
            if time.monotonic() + 0.25 >= deadline:
                row['deadlineReached'] = True
                continue
            app = ax.AXUIElementCreateApplication(pid)
            if not app:
                row['applicationCreated'] = False
                continue
            value = pointer()
            try:
                row['messagingTimeoutStatus'] = int(ax.AXUIElementSetMessagingTimeout(app, 0.25))
                if row['messagingTimeoutStatus'] != 0:
                    continue
                row['status'] = int(ax.AXUIElementCopyAttributeValue(app, key, ctypes.byref(value)))
                if row['status'] == 0 and value and cf.CFGetTypeID(value) == cf.CFArrayGetTypeID():
                    row['windowCount'] = diagnostic_number(int(cf.CFArrayGetCount(value)), minimum=0)
            finally:
                if value: cf.CFRelease(value)
                cf.CFRelease(app)
    finally:
        cf.CFRelease(key)
    if time.monotonic() >= deadline:
        result['windowListAvailable'] = None
        result['deadlineReached'] = True
        return result
    windows = cg.CGWindowListCopyWindowInfo(0, 0)
    result['windowListAvailable'] = bool(windows)
    if not windows:
        return result
    keys = []
    try:
        keys = [cf.CFStringCreateWithCString(None, name, 0x08000100)
                for name in (b'kCGWindowOwnerPID', b'kCGWindowIsOnscreen')]
        require(all(keys), 'The native window-count properties are unavailable')
        count = diagnostic_number(int(cf.CFArrayGetCount(windows)), minimum=0)
        result['windowListTruncated'] = count > 8192
        counts = {pid: {'pid': pid, 'total': 0, 'onScreen': 0} for pid in pids}
        for index in range(min(count, 8192)):
            if time.monotonic() >= deadline:
                result['windowListTruncated'] = True
                result['deadlineReached'] = True
                break
            window = cf.CFArrayGetValueAtIndex(windows, index)
            owner = cf.CFDictionaryGetValue(window, keys[0]); number = ctypes.c_longlong()
            if not owner or not cf.CFNumberGetValue(owner, 4, ctypes.byref(number)) or number.value not in counts:
                continue
            counts[number.value]['total'] += 1
            visible = cf.CFDictionaryGetValue(window, keys[1])
            counts[number.value]['onScreen'] += int(bool(visible and cf.CFBooleanGetValue(visible)))
        result['windowCounts'] = list(counts.values())
    finally:
        for key in keys:
            if key: cf.CFRelease(key)
        cf.CFRelease(windows)
    return result


def desktop_window_observation(value, pid):
    """Retain only the last already-read counts, including unavailable state."""
    require(isinstance(value, dict), 'The desktop window observation was invalid')
    result = {key: value.get(key) for key in ('windowListAvailable', 'windowListTruncated')}
    require(all(item is None or type(item) is bool for item in result.values()),
            'The desktop window availability was invalid')
    result.update(windowCount=None, onScreenWindowCount=None)
    if result['windowListAvailable'] is True and result['windowListTruncated'] is False:
        rows = [row for row in value.get('windowCounts', []) if row.get('pid') == pid]
        require(len(rows) == 1, 'The desktop window inventory was incomplete')
        total, visible = rows[0].get('total'), rows[0].get('onScreen')
        require(type(total) is int and type(visible) is int and 0 <= visible <= total <= 8192,
                'The desktop window counts were invalid')
        result.update(windowCount=total, onScreenWindowCount=visible)
    return result


class Refusal(ValueError):
    """A fixed fixture-authored explanation, safe for its finite report."""


def require(value, message):
    if not value:
        raise Refusal(message)


def os_version(value):
    require(isinstance(value, str) and re.fullmatch(r'\d+\.\d+(?:\.\d+)?', value),
            'The Mac system version is unavailable')
    return tuple(int(part) for part in value.split('.')) + (0,) * (3 - len(value.split('.')))


def intel_host(system, machine, version):
    require(system == 'darwin' and machine == 'x86_64' and os_version(version) >= (26, 0, 0),
            'Use the disposable macOS 26 Intel runner for the current signed applications')


def desktop_selection(text):
    require(isinstance(text, str) and len(text) <= 1024, 'Use a bounded original desktop selection')
    value = json.loads(text)
    require(isinstance(value, dict) and set(value) ==
            {'runId', 'attempt', 'artifactId', 'source', 'version', 'build', 'sha256'}
            and all(type(value[key]) is int and value[key] > 0
                    for key in ('runId', 'attempt', 'artifactId', 'build'))
            and re.fullmatch(r'[a-f0-9]{40}', str(value['source']))
            and re.fullmatch(r'\d+\.\d+\.\d+', str(value['version']))
            and re.fullmatch(r'[a-f0-9]{64}', str(value['sha256'])),
            'Select one exact signed desktop source, original attempt and archive')
    return value


def check_desktop(folder, proof, selected, system_version):
    """Use the release owner's validator, then bind the archived app identity."""
    require(proof.get('artifactId') == selected['artifactId'] and proof.get('source') == selected['source'],
            'The original signed desktop artifact changed')
    publisher = common.module(Path(__file__).with_name('publish-public.py'))
    build = publisher.validate(folder, 'v' + selected['version'], selected['source'])
    metadata = json.loads((folder / 'BUILD-INFO.json').read_bytes())
    archive = folder / publisher.ARCHIVE
    require(build == selected['build'] and metadata.get('architectures') == ['arm64', 'x86_64']
            and common.sha(archive) == selected['sha256'], 'The selected signed desktop bytes changed')
    with zipfile.ZipFile(archive) as package:
        info = plistlib.loads(package.read('Amplifier.app/Contents/Info.plist'))
        inner = json.loads(package.read('Amplifier.app/Contents/Resources/BUILD-INFO.json'))
    require(info.get('CFBundleIdentifier') == DESKTOP_BUNDLE
            and info.get('CFBundleExecutable') == 'Amplifier'
            and info.get('CFBundleShortVersionString') == selected['version']
            and str(info.get('CFBundleVersion')) == str(selected['build'])
            and all(inner.get(key) == metadata.get(key) for key in
                    ('sourceRevision', 'version', 'build', 'architectures', 'bundleIdentifier', 'updateFeed'))
            and os_version(info.get('LSMinimumSystemVersion')) <= os_version(system_version),
            'The retained desktop app is not compatible with this exact selection and system')
    return archive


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
    # Historical originals have no software-removal package. A newer paired
    # original must retain its own exact bytes and accepted notary record; this
    # binding is not installed removal qualification.
    publisher = common.module(Path(__file__).with_name('publish-public.py'))
    publisher.removal_records(folder / 'online-installer', receipt)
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
        intel_host(sys.platform, platform.machine(), platform.mac_ver()[0])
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
        self.desktop = None
        self.desktop_app = None
        self.installation_started = False
        self.initialized = False
        self.registration_sha256 = None
        self.phase = 'preflight'
        self.report = {'schemaVersion': 1, 'ok': False, 'target': args.target,
            'physicalHardware': False, 'adminApproval': 'hosted preauthorized sudo',
            'administratorPasswordUITested': False, 'browserAuthenticated': False,
            'desktopScope': 'Exact signed app execution/window observation only; not an update, native sign-in, chat or Save check',
            'startedAt': datetime.datetime.now(datetime.timezone.utc).isoformat()}
        self.desktop_identity = None
        self.desktop_witnesses = {}
        self.desktop_profile_admitted = False
        self.desktop_parent_identities = {}
        self.private_identity = owned_path_identity(self.private) if getattr(args, 'desktop_only', False) else None
        if getattr(args, 'desktop_only', False):
            self.report.update(desktopOnly=True, adminApproval='not requested',
                desktopScope='Retained signed app startup, observed Intel slice and onscreen window only; no host, sign-in, layout, model, Save or update qualification')
        if getattr(args, 'observe_first_confirmation', False):
            self.report['observationOnly'] = True
            self.report['desktopScope'] = (
                'Retained signed desktop preflight only; no desktop execution'
                if getattr(args, 'desktop_original', None)
                else 'Not acquired or executed in first-confirmation observation')

    def run(self, command, *, input=None, timeout=60, check=True, environment=None):
        command = [str(x) for x in command]
        options = {} if environment is None else {'env': environment}
        result = subprocess.run(command, input=input, text=True,
                                capture_output=True, timeout=timeout, **options)
        if result.returncode != 0:
            # Only identify these source-owned native checks. Their output and
            # arguments can contain private values and never enter the report.
            role = None
            if (len(command) == 5 and command[:2] == ['/bin/ps', '-p']
                    and re.fullmatch('[1-9][0-9]*', command[2])
                    and command[3:] == ['-o', 'comm='] and input is None):
                role = 'native-process-identity'
            elif (len(command) == 9 and command[:5] ==
                    ['/usr/bin/osascript', '-l', 'JavaScript', '-', BUNDLE]
                    and input == common.JXA):
                role = {'inspect': 'native-window-inspect',
                        'activate': 'native-window-activate',
                        'click': 'native-window-click'}.get(command[5])
            if role is not None:
                self.report['failedNativeCommand'] = {'role': role, 'exitCode': result.returncode}
        require(not check or result.returncode == 0,
                f'{self.phase} command did not complete (exit {result.returncode})')
        return result

    def prepare_desktop(self, handoff):
        selected = desktop_selection(self.args.desktop_original)
        folder = self.output / 'desktop-original'
        proof = handoff.Github().artifact(REPOSITORY,
            {'runId': str(selected['runId']), 'attempt': selected['attempt'], 'source': selected['source']},
            workflows=['release.yml'], name='Amplifier-macOS-signed', destination=folder)
        archive = check_desktop(folder, proof, selected, platform.mac_ver()[0])
        # ditto preserves the signed app's framework symlinks. Only the exact
        # trusted producer archive above enters this new, private destination.
        stage = self.private / 'desktop'; stage.mkdir(mode=0o700)
        self.run(['/usr/bin/ditto', '-x', '-k', archive, stage], timeout=90)
        self.desktop_app = stage / 'Amplifier.app'
        for command in [['codesign', '--verify', '--deep', '--strict', self.desktop_app],
                        ['xcrun', 'stapler', 'validate', self.desktop_app],
                        ['spctl', '--assess', '--type', 'execute', '--verbose=2', self.desktop_app]]:
            self.run(command, timeout=90)
        executable = self.desktop_app / 'Contents/MacOS/Amplifier'
        require(set(self.run(['lipo', '-archs', executable]).stdout.split()) == {'arm64', 'x86_64'},
                'The signed desktop executable lacks its original universal slices')
        self.report['desktopOriginal'] = {**selected, 'proof': proof,
            'signatureStapleGatekeeper': True, 'runnerArchitecture': platform.machine(),
            'systemVersion': platform.mac_ver()[0], 'executableSHA256': common.sha(executable)}

    def desktop_candidates(self, *, timeout=10):
        executable = self.desktop_app / 'Contents/MacOS/Amplifier'
        reply = self.run(['/usr/bin/osascript', '-l', 'JavaScript', '-',
            self.desktop_app, executable, DESKTOP_BUNDLE],
            input=DESKTOP_APPLICATIONS_JXA, timeout=timeout)
        require(len(reply.stdout) <= 4096, 'The desktop application result exceeded its bound')
        value = json.loads(reply.stdout)
        require(isinstance(value, dict) and set(value) == {'pids'}
                and isinstance(value['pids'], list) and len(value['pids']) <= 2
                and all(type(pid) is int and 0 < pid <= 2147483647 for pid in value['pids'])
                and len(set(value['pids'])) == len(value['pids']),
                'The desktop application result was invalid')
        return value['pids']

    def reconcile_desktop(self, *, timeout=10):
        pids = self.desktop_candidates(timeout=timeout)
        require(len(pids) <= 1, 'The exact desktop application is ambiguous')
        if not pids:
            return False
        identity = native_process_identity(pids[0])
        executable = self.desktop_app / 'Contents/MacOS/Amplifier'
        require(identity['uid'] == identity['euid'] == os.getuid()
                and identity['executable'] == str(executable)
                and (self.desktop_identity is None or self.desktop_identity == identity),
                'The owned desktop process identity changed')
        self.desktop_identity = identity
        return True

    def launch_desktop(self, deadline):
        def remaining():
            value = deadline - time.monotonic()
            if value <= 0:
                raise TimeoutError('The retained desktop app did not expose a native window')
            return min(10, value)
        require(not self.desktop_candidates(timeout=remaining()),
                'The exact desktop application is already running')
        environment = dict(os.environ)
        for key in ('GH_TOKEN', 'GITHUB_TOKEN', 'CONSUMER_QUALIFICATION_OPENAI_API_KEY'):
            environment.pop(key, None)
        # Match the shipped Open Amplifier action: open the verified bundle URL,
        # never a bundle-ID lookup, raw executable, activation or launch retry.
        self.report['desktopLaunch'] = {'route': 'NSWorkspace.open', 'requested': True, 'accepted': None}
        reply = self.run(['/usr/bin/osascript', '-l', 'JavaScript', '-', self.desktop_app],
            input=DESKTOP_OPEN_JXA, timeout=remaining(), environment=environment)
        require(len(reply.stdout) <= 4096, 'The desktop launch result exceeded its bound')
        value = json.loads(reply.stdout)
        require(isinstance(value, dict) and set(value) == {'opened'} and type(value['opened']) is bool,
                'The desktop launch result was invalid')
        self.report['desktopLaunch']['accepted'] = value['opened']
        require(value['opened'], 'The ordinary desktop launch was refused')
        while time.monotonic() < deadline:
            if self.reconcile_desktop(timeout=remaining()):
                return
            time.sleep(min(0.5, max(0, deadline - time.monotonic())))
        raise TimeoutError('The retained desktop app did not expose a native window')

    def desktop_execution(self, *, startup_only=False):
        executable = self.desktop_app / 'Contents/MacOS/Amplifier'
        if startup_only:
            deadline = time.monotonic() + 30
            self.report['desktopWindowObservation'] = desktop_window_observation({}, 0)
            self.launch_desktop(deadline)
            pid = self.desktop_identity['pid']
            architecture = native_process_architecture(pid)
            self.desktop_unchanged()
            require(architecture == 'x86_64', 'The retained desktop is not running its Intel slice')
            self.report['desktopProcess'] = {'identityMatched': True,
                'realEffectiveConsoleUIDMatched': True, 'birthIdentityMatched': True,
                'architecture': architecture, 'architectureObservation': 'PROC_PIDARCHINFO'}
        else:
            # Preserve the separately scoped full Installer journey unchanged.
            environment = dict(os.environ)
            for key in ('GH_TOKEN', 'GITHUB_TOKEN', 'CONSUMER_QUALIFICATION_OPENAI_API_KEY'):
                environment.pop(key, None)
            self.desktop = subprocess.Popen([str(executable)], env=environment,
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            if startup_only:
                self.desktop_unchanged()
                self.desktop_inventory()
                # Hidden Tempo panels are not visible startup evidence. Reuse
                # the exact-PID WindowServer reader without an AX permission request.
                windows = native_window_counts([pid], [], deadline)
                self.report['desktopWindowObservation'] = desktop_window_observation(windows, pid)
                rows = windows.get('windowCounts', [])
                observed = [row for row in rows if row.get('pid') == pid]
                require(not windows.get('windowListTruncated'), 'The native window inventory was incomplete')
                if windows.get('windowListAvailable') and len(observed) == 1 and observed[0]['onScreen'] > 0:
                    self.desktop_unchanged()
                    self.report['desktopExecution'] = {'processIdentityMatched': True,
                        'windowCount': observed[0]['total'], 'onScreenWindowCount': observed[0]['onScreen'],
                        'architecture': architecture, 'foregroundTested': False,
                        'authenticated': False, 'modelTestedInNativeWindow': False,
                        'savePanelTested': False, 'inAppUpdateTested': False}
                    return
                time.sleep(0.5)
                continue
            require(self.desktop.poll() is None, 'The retained desktop app exited before observation')
            require(self.run(['/bin/ps', '-p', str(self.desktop.pid), '-o', 'comm=']).stdout.strip() == str(executable),
                    'The owned desktop process identity changed')
            observed = json.loads(self.run(['/usr/bin/osascript', '-l', 'JavaScript', '-',
                DESKTOP_BUNDLE, str(self.desktop.pid)], input=DESKTOP_JXA, timeout=10).stdout)
            require(isinstance(observed, dict) and set(observed) == {'present', 'windowCount'}
                    and type(observed['present']) is bool and type(observed['windowCount']) is int
                    and 0 <= observed['windowCount'] <= 32, 'The native execution observation is invalid')
            if observed['present'] and observed['windowCount'] > 0:
                require(self.desktop.poll() is None, 'The retained desktop app exited during observation')
                self.report['desktopExecution'] = {'processIdentityMatched': True,
                    'windowCount': observed['windowCount'], 'architecture': 'x86_64',
                    'authenticated': False, 'modelTestedInNativeWindow': False,
                    'savePanelTested': False, 'inAppUpdateTested': False}
                return
            time.sleep(0.5)
        raise TimeoutError('The retained desktop app did not expose a native window')

    def desktop_unchanged(self):
        require(self.desktop_alive()
                and os.getuid() == os.geteuid() == Path('/dev/console').stat().st_uid == 501,
                'The owned desktop process or signed-in account changed')

    def desktop_alive(self, *, timeout=10):
        if self.desktop_identity is None:
            return False
        deadline = time.monotonic() + timeout
        pid = self.desktop_identity['pid']
        if not any(row[0] == pid for row in self.desktop_rows(timeout=timeout)):
            return False
        try:
            observed = native_process_identity(pid)
        except ValueError:
            # Normal exit can race the inventory. Only a second complete
            # absence observation establishes it; unavailable stays unknown.
            remaining = deadline - time.monotonic()
            if remaining > 0 and not any(row[0] == pid for row in self.desktop_rows(timeout=remaining)):
                return False
            raise
        require(observed == self.desktop_identity,
                'The owned desktop process identity changed')
        return True

    def wait_desktop_exit(self, timeout):
        deadline = time.monotonic() + timeout
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise subprocess.TimeoutExpired('owned-app', timeout)
            if not self.desktop_alive(timeout=min(10, remaining)):
                return
            time.sleep(min(0.2, max(0, deadline - time.monotonic())))

    def desktop_rows(self, *, timeout=10):
        text = self.run(['/bin/ps', '-ww', '-axo', 'pid=,ppid=,uid=,comm='], timeout=timeout).stdout
        require(len(text) <= 2 * 1024 * 1024, 'The process inventory exceeded its bound')
        result = []
        known = set(getattr(self, 'desktop_witnesses', {}))
        identity = getattr(self, 'desktop_identity', None)
        if identity is not None: known.add(identity['pid'])
        for line in text.splitlines():
            parts = line.strip().split(None, 3)
            require(len(parts) == 4 and all(p.isascii() and p.isdecimal() for p in parts[:3]),
                    'The process inventory was incomplete')
            pid, parent, uid = map(int, parts[:3])
            if uid == os.getuid() or pid in known or (self.desktop_app is not None and
                                     parts[3].startswith(str(self.desktop_app) + '/')):
                result.append((pid, parent, parts[3]))
        require(len(result) <= 8192, 'The process inventory exceeded its bound')
        return result

    def desktop_inventory(self):
        rows = self.desktop_rows()
        known = set(self.desktop_witnesses)
        if self.desktop is not None: known.add(self.desktop.pid)
        if self.desktop_identity is not None: known.add(self.desktop_identity['pid'])
        # Include reparented Sparkle executables under the exact staged app and
        # any still-descended helpers. Never act on a name/bundle-ID match alone.
        selected = {pid for pid, _, path in rows
                    if path.startswith(str(self.desktop_app) + '/') or pid in known}
        while True:
            children = {pid for pid, parent, _ in rows if parent in selected}
            if children.issubset(selected): break
            selected |= children
        for pid, _, path in rows:
            if pid not in selected: continue
            identity = native_process_identity(pid)
            require(identity['uid'] == identity['euid'] == os.getuid()
                    and identity['executable'] == path,
                    'A desktop helper changed owner or executable')
            old = self.desktop_witnesses.get(pid)
            require(old is None or old == identity, 'A desktop helper identity was reused')
            self.desktop_witnesses[pid] = identity
        return selected

    def desktop_profile_paths(self):
        paths = desktop_profiles(Path.home())
        by_host = Path.home() / 'Library/Preferences/ByHost'
        if os.path.lexists(by_host):
            owned_path_identity(by_host)
            matches = list(by_host.glob(DESKTOP_BUNDLE + '.*'))
            require(len(matches) <= 8 and all(re.fullmatch(re.escape(DESKTOP_BUNDLE) +
                    r'\.[a-fA-F0-9-]{36}\.plist', path.name) for path in matches),
                    'The native per-host preference inventory is unsupported')
            paths += matches
        return paths

    def desktop_absent_hosts(self):
        home = Path.home()
        return not any(os.path.lexists(path) for path in (
            self.root, home / 'Library/Application Support/Amplifier Host', INSTALLED, INSTALLED_DESKTOP,
            home / 'Library/LaunchAgents/com.microsoft.amplifier-unified.plist',
            home / '.amplifier-unified', home / '.amplifier'))

    def execute_desktop_only(self):
        self.phase = 'desktop-only-admission'
        require(os.getuid() == os.geteuid() == Path('/dev/console').stat().st_uid == 501,
                'Use the original nonelevated signed-in hosted account')
        require(not os.environ.get('CONSUMER_QUALIFICATION_OPENAI_API_KEY'),
                'Desktop-only qualification must not receive an API key')
        require(self.desktop_absent_hosts() and
                not any(os.path.lexists(path) for path in self.desktop_profile_paths()) and
                desktop_preferences(), 'Keep existing native profiles and installations unchanged')
        require(not any(path.endswith('/Amplifier.app/Contents/MacOS/Amplifier')
                        for _, _, path in self.desktop_rows()), 'An Amplifier desktop is already running')
        for path in self.desktop_profile_paths():
            for parent in path.parents:
                if parent == Path.home().parent: break
                if os.path.lexists(parent):
                    self.desktop_parent_identities[parent] = owned_path_identity(parent)
        self.desktop_profile_admitted = True
        self.report['freshAccount'] = {'nativeProfilesAbsent': True, 'hostRootsAbsent': True,
            'preferencesAbsent': True, 'realEffectiveConsoleUIDMatched': True}
        package_owner = common.module(Path(__file__).with_name('package-online-installer.py'))
        handoff = package_owner.shared_module(self.args.state_owner, DESKTOP_READER_SOURCE,
                                               'consumer_release_handoff')
        self.phase = 'retained-desktop-verification'
        self.prepare_desktop(handoff)
        info = plistlib.loads((self.desktop_app / 'Contents/Info.plist').read_bytes())
        require(info.get('SUAutomaticallyUpdate') is False and
                not (self.desktop_app / 'Contents/Resources/Host').exists(),
                'Use the unchanged standalone app with automatic installation disabled')
        self.phase = 'desktop-only-startup'
        self.desktop_execution(startup_only=True)
        self.report['ok'] = True

    def quit_desktop(self):
        result = {'requested': False, 'normalQuit': False, 'forcedTermination': False,
                  'exitCode': None, 'exitStatusAvailable': False, 'mainProcessExited': None}
        try:
            if self.desktop_identity is None:
                if not self.report.get('desktopLaunch', {}).get('requested'):
                    return result
                # An uncertain open is never repeated. Read its exact result
                # before attempting owned cleanup, including a refused open.
                if not self.reconcile_desktop():
                    return result
            self.desktop_unchanged()
            self.desktop_inventory()
            reply = self.run(['/usr/bin/osascript', '-l', 'JavaScript', '-',
                str(self.desktop_identity['pid']), DESKTOP_BUNDLE], input=DESKTOP_QUIT_JXA, timeout=10)
            value = json.loads(reply.stdout)
            require(isinstance(value, dict) and set(value) == {'requested'}
                    and type(value['requested']) is bool, 'The normal Quit response is invalid')
            result['requested'] = value['requested']
            require(value['requested'], 'The normal Quit request was refused')
            self.wait_desktop_exit(15)
            # LaunchServices owns this process; disappearance is observed, but
            # Python has no child exit status and must not invent a zero.
            result['normalQuit'] = True
        except Exception as error:
            result['errorType'] = type(error).__name__
        if self.desktop_identity is None:
            return result
        try:
            if self.desktop_alive():
                self.desktop_unchanged()
                result['forcedTermination'] = True
                self.stop_desktop()
            result['mainProcessExited'] = not self.desktop_alive()
        except Exception as error:
            result['forcedCleanupErrorType'] = type(error).__name__
        return result

    def finish_desktop_only(self):
        cleanup = {'normalQuit': False, 'helpersExited': False, 'profilesRemoved': False,
            'stagedFilesRemoved': False, 'hostRootsStillAbsent': False,
            'serviceActionAttempted': False, 'trustActionAttempted': False,
            'guestDisposalObservedByThisProcess': False,
            'helperScope': 'Exact staged executables and observed descendants; not shared OS services',
            'systemMetadataRemoval': 'OS notification/LaunchServices metadata and hosted account disposal unobserved'}
        try:
            cleanup.update(self.quit_desktop())
            if self.report.get('desktopLaunch', {}).get('requested'):
                require(cleanup.get('mainProcessExited') is True,
                        'The desktop launch has no confirmed process exit; keep its private files')
            deadline = time.monotonic() + 10
            while self.desktop_app is not None and self.desktop_inventory():
                require(time.monotonic() < deadline, 'Owned desktop helpers have not exited')
                time.sleep(0.2)
            cleanup['helpersExited'] = True
            require(self.desktop_profile_admitted, 'No fresh native profile cleanup authority was recorded')
            require(all(owned_path_identity(path) == identity
                        for path, identity in self.desktop_parent_identities.items()),
                    'An admitted native profile parent was replaced')
            paths = self.desktop_profile_paths()
            # Check all newly-created roots before clearing the exact fresh
            # preference domain through its owner. Unknown paths are preserved.
            identities = {path: owned_path_identity(path) for path in paths if os.path.lexists(path)}
            require(all(owned_path_identity(path) == identity for path, identity in identities.items()),
                    'The fresh native profile changed before cleanup')
            require(desktop_preferences(clear=True), 'Native preferences remain after normal cleanup')
            for path in paths:
                if os.path.lexists(path):
                    identity = owned_path_identity(path)
                    # CFPreferences may replace only its own exact plist while
                    # synchronizing the empty domain; other identities stay bound.
                    if path.name != DESKTOP_BUNDLE + '.plist':
                        require(identities.get(path) == identity, 'A fresh native profile was replaced')
                    remove_owned_path(path, identity)
            cleanup['profilesRemoved'] = (not any(os.path.lexists(path) for path in self.desktop_profile_paths())
                                          and desktop_preferences())
            cleanup['hostRootsStillAbsent'] = self.desktop_absent_hosts()
            require(cleanup['hostRootsStillAbsent'], 'A host path appeared during desktop-only qualification')
            remove_owned_path(self.private, self.private_identity)
            original = self.output / 'desktop-original'
            transport = original.with_suffix('.transport.zip')
            if os.path.lexists(transport):
                proof = self.report.get('desktopOriginal', {}).get('proof', {})
                require(common.sha(transport) == proof.get('transportSha256'),
                        'The retained desktop transport changed before cleanup')
            for path in (original, transport):
                if os.path.lexists(path): remove_owned_path(path, owned_path_identity(path))
            cleanup['stagedFilesRemoved'] = not any(os.path.lexists(path)
                                                   for path in (self.private, original, transport))
        except Exception as error:
            cleanup['errorType'] = type(error).__name__
        self.report['cleanup'] = cleanup
        self.report['ok'] = bool(self.report['ok'] and all(cleanup[key] for key in
            ('normalQuit', 'helpersExited', 'profilesRemoved', 'stagedFilesRemoved', 'hostRootsStillAbsent'))
            and cleanup.get('mainProcessExited') is True and not cleanup.get('forcedTermination'))
        self.report['finishedAt'] = datetime.datetime.now(datetime.timezone.utc).isoformat()
        (self.output / 'result.json').write_text(json.dumps(self.report, indent=2) + '\n')

    def stop_desktop(self):
        if getattr(getattr(self, 'args', None), 'desktop_only', False):
            if self.desktop_alive():
                self.desktop_unchanged()
                os.kill(self.desktop_identity['pid'], signal.SIGTERM)
                self.wait_desktop_exit(15)
            return
        if self.desktop is not None and self.desktop.poll() is None:
            # This is owned fixture-process cleanup, not a normal Quit test.
            self.desktop.terminate()
            self.desktop.wait(timeout=15)

    def window(self, action='inspect', button='', pid=None, title='', deadline=None):
        # Read only the one public native confirmation, never SecurityAgent.
        # Done terminates this process. Bind its executable before the input;
        # querying the exited PID afterward can falsely fail a successful click.
        def timeout(limit):
            if deadline is None:
                return limit
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError('The original Installer operation has not reached its expected confirmation')
            return min(limit, remaining)
        if action == 'click':
            require(type(pid) is int and pid > 0, 'Bind the native process before input')
            actual = self.run(['/bin/ps', '-p', str(pid), '-o', 'comm='], timeout=timeout(60)).stdout.strip()
            require(actual == str(EXECUTABLE), 'The native confirmation process changed')
        result = json.loads(self.run(['/usr/bin/osascript', '-l', 'JavaScript', '-',
            BUNDLE, action, button, str(pid or ''), title], input=common.JXA, timeout=timeout(20)).stdout)
        if result.get('pid') and action != 'click':
            actual = self.run(['/bin/ps', '-p', str(result['pid']), '-o', 'comm='], timeout=timeout(60)).stdout.strip()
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

    def first_confirmation_snapshot(self, deadline):
        """One bounded, passive comparison; no titles, values or permission prompts."""
        def run(command, **kwargs):
            remaining = deadline - time.monotonic()
            require(remaining > 0, 'The first-confirmation observation deadline ended')
            kwargs['timeout'] = min(kwargs.pop('timeout', 5), remaining)
            return self.run(command, **kwargs)
        uid = os.getuid()
        console_uid = Path('/dev/console').stat().st_uid
        snapshot = {'consoleMatchesCaller': console_uid == uid, 'processes': []}
        # Keep completed facts if a later API is unavailable; never invent zero.
        self.report['firstConfirmationObservation'] = snapshot
        rows = installer_processes(run(['/bin/ps', '-Aww', '-o', 'pid=,ruid=,uid=,ppid=,comm=']).stdout)
        for row in rows:
            command = run(['/bin/ps', '-ww', '-p', str(row['pid']), '-o', 'command='], check=False)
            row['role'] = installer_role(command.stdout.strip()) if command.returncode == 0 else 'exited'
            snapshot['processes'].append({'pid': row['pid'], 'role': row['role'],
                'realUidMatchesCaller': row['uid'] == uid,
                'effectiveUidMatchesCaller': row['euid'] == uid,
                'realUidMatchesConsole': row['uid'] == console_uid})
        observed = run(['/usr/bin/osascript', '-l', 'JavaScript', '-', BUNDLE],
            input=LAUNCH_OBSERVER, timeout=20, check=False)
        snapshot['observerExitCode'] = observed.returncode
        if observed.returncode == 0:
            snapshot['observer'] = observer_result(json.loads(observed.stdout))
        snapshot['native'] = native_window_counts([row['pid'] for row in rows],
            [row['pid'] for row in rows if row['uid'] == row['euid'] == uid and row['role'] == 'user-install'],
            deadline)
        return snapshot

    def sample_installer_wait(self, deadline):
        """One private, same-account sample at the existing absent-window capture."""
        result = {'observation': 'pre-deadline-no-confirmation', 'status': 'unsupported',
                  'attempted': False, 'identityStable': None, 'privateFileCleanup': 'not-created'}
        path = None; file_identity = None
        def remaining():
            return deadline - time.monotonic()
        def witness(pid):
            before = native_process_identity(pid)
            require(before['uid'] == before['euid'] == os.getuid()
                    and Path('/dev/console').stat().st_uid == os.getuid()
                    and before['executable'] == str(EXECUTABLE), 'The sample target is not the owned user helper')
            require(remaining() > 0, 'The sample observation deadline ended')
            role = self.run(['/bin/ps', '-ww', '-p', str(pid), '-o', 'command='],
                            timeout=min(0.5, remaining()), check=False)
            after = native_process_identity(pid)
            require(before == after and role.returncode == 0
                    and installer_role(role.stdout.strip()) == 'user-install',
                    'The sample target changed during its identity check')
            return before
        try:
            # Reserve one second for sampling plus bounded process startup and
            # both identity checks. Never extend the original observation bound.
            if remaining() < 4:
                result['status'] = 'no-budget'
                return result
            rows = self.report.get('firstConfirmationObservation', {}).get('processes', [])
            selected = [row for row in rows if row.get('role') == 'user-install'
                        and all(row.get(key) is True for key in (
                            'realUidMatchesCaller', 'effectiveUidMatchesCaller', 'realUidMatchesConsole'))]
            require(len(selected) == 1, 'No unique owned user helper is available for sampling')
            pid = selected[0]['pid']; before = witness(pid)
            if remaining() < 3:
                result['status'] = 'no-budget'
                return result
            with tempfile.NamedTemporaryFile(dir=self.private, prefix='wait-', suffix='.txt', delete=False) as output:
                path = Path(output.name); file_identity = os.fstat(output.fileno())
                result['privateFileCleanup'] = 'unconfirmed'
                require(file_identity.st_uid == os.getuid() and stat.S_ISREG(file_identity.st_mode)
                        and file_identity.st_nlink == 1 and stat.S_IMODE(file_identity.st_mode) == 0o600,
                        'The private process sample file is not owned')
                result['attempted'] = True
                sampled = subprocess.run(['/usr/bin/sample', str(pid), '1', '10', '-file', str(path)],
                    stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                    env={'PATH': '/usr/bin:/bin:/usr/sbin:/sbin', 'LC_ALL': 'C'},
                    timeout=min(2, remaining() - 0.5), preexec_fn=sample_file_limit, check=False)
                result['sampleExitCode'] = sampled.returncode
                after = witness(pid)
                result['identityStable'] = before == after
                if before != after:
                    result['status'] = 'identity-changed'
                    return result
                if sampled.returncode != 0:
                    return result
                current = os.fstat(output.fileno()); named = path.lstat()
                require((current.st_dev, current.st_ino) == (named.st_dev, named.st_ino)
                        and current.st_nlink == 1 and current.st_uid == os.getuid()
                        and stat.S_ISREG(named.st_mode) and stat.S_IMODE(named.st_mode) == 0o600
                        and 0 < current.st_size <= WAIT_SAMPLE_MAX_BYTES,
                        'The private process sample changed or exceeded its bound')
                projection = sample_frames(os.pread(output.fileno(), current.st_size, 0).decode('utf-8'), pid)
                result.update(projection)
                result['status'] = 'sampled' if projection['mainThreadObserved'] else 'unsupported'
        except subprocess.TimeoutExpired:
            result['status'] = 'unsupported'
            result['sampleTimedOut'] = True
        except Exception:
            # No exception text, native output, identity fields or paths escape.
            result['status'] = 'unsupported'
        finally:
            if path is not None and file_identity is not None:
                try:
                    current = path.lstat()
                    require((current.st_dev, current.st_ino, current.st_uid) ==
                            (file_identity.st_dev, file_identity.st_ino, os.getuid())
                            and stat.S_ISREG(current.st_mode) and current.st_nlink == 1,
                            'The private sample file changed before cleanup')
                    path.unlink()
                    result['privateFileCleanup'] = 'removed'
                except Exception:
                    result['privateFileCleanup'] = 'unconfirmed'
        return result

    def observe_first_confirmation(self):
        # Same 90-second first-confirmation bound. One snapshot at confirmation
        # or at 80 seconds leaves bounded native reads/sample inside that budget.
        # Polling continues after an absent-window sample; a late confirmation
        # remains success, and the earlier sample is not a terminal failure fact.
        started = time.monotonic(); deadline = started + 90; captured = False
        title = 'Install Amplifier for ' + pwd.getpwuid(os.getuid()).pw_name
        self.report['firstConfirmationObserved'] = False
        def capture(sample_wait=False):
            nonlocal captured
            if captured:
                return
            captured = True
            try:
                self.report['firstConfirmationObservation'] = self.first_confirmation_snapshot(deadline)
            except Exception as error:
                # An unavailable observation must not mask the original wait or
                # installer failure, nor expose a native error message.
                self.report['firstConfirmationObservationError'] = {'errorType': type(error).__name__}
            if sample_wait:
                self.report['firstConfirmationWaitSample'] = self.sample_installer_wait(deadline)
        try:
            while time.monotonic() < deadline:
                require(self.installer.poll() is None, 'Installer exited before its native confirmation')
                view = self.window(button='Install Amplifier', title=title, deadline=deadline)
                if view.get('present') and any(b['name'] == 'Install Amplifier' and b['enabled'] for b in view['buttons']):
                    require(title in view.get('texts', []), 'The native confirmation is for another operation')
                    self.report['firstConfirmationObserved'] = True
                    capture()
                    return
                if time.monotonic() >= started + 80:
                    capture(sample_wait=True)
                time.sleep(min(1, max(0, deadline - time.monotonic())))
            raise TimeoutError('The original Installer operation has not reached its expected confirmation')
        finally:
            capture()

    def browser(self, origin):
        status = {'timedOut': False, 'exitCode': None}
        self.report['browserCommand'] = status
        # Chrome descendants may inherit its output descriptors. Private regular
        # files let subprocess.run wait for this exact process, without also
        # waiting for descendant-held pipes to reach EOF. Keep the same timeout
        # and require the process's successful exit before accepting its DOM.
        with (tempfile.TemporaryFile(dir=self.private) as output,
              tempfile.TemporaryFile(dir=self.private) as errors):
            try:
                result = subprocess.run([str(CHROME), '--headless=new', '--no-first-run',
                    '--no-default-browser-check', '--user-data-dir=' + str(self.private / 'chrome'),
                    '--virtual-time-budget=10000', '--screenshot=' + str(self.output / 'signin.png'),
                    '--dump-dom', origin], stdout=output, stderr=errors, timeout=60)
                status['exitCode'] = result.returncode
            except subprocess.TimeoutExpired:
                status['timedOut'] = True
                raise
            finally:
                status['stdoutBytesObserved'] = os.fstat(output.fileno()).st_size
                status['stderrBytesObserved'] = os.fstat(errors.fileno()).st_size
            require(result.returncode == 0, 'The clean browser process did not exit successfully')
            require(status['stdoutBytesObserved'] <= 2 * 1024 * 1024,
                    'The clean browser DOM exceeded the bounded fixture output')
            # Do not move the shared descriptor offset while a descendant might
            # still hold it. Raw streams never leave this private temporary file.
            dom = os.pread(output.fileno(), status['stdoutBytesObserved'], 0).decode('utf-8')
        check_browser(dom)
        return dom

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
        if getattr(self.args, 'desktop_only', False):
            require(not key, 'Desktop-only qualification must not receive an API key')
            return self.execute_desktop_only()
        a = self.args
        observation = getattr(a, 'observe_first_confirmation', False)
        desktop_preflight = not observation or bool(getattr(a, 'desktop_original', None))
        common.hosted_guard(os.environ, sys.platform, os.getuid(), Path.home(),
                            pwd.getpwuid(os.getuid()).pw_dir, Path('/dev/console').stat().st_uid)
        intel_host(sys.platform, platform.machine(), platform.mac_ver()[0])
        arch = {'arm64': 'aarch64', 'x86_64': 'x86_64'}.get(platform.machine())
        require(a.target == 'darwin-' + str(arch), 'This runner has the wrong architecture')
        require(not any(os.path.lexists(p) for p in [self.root, INSTALLED, INSTALLED_DESKTOP,
            Path.home() / 'Library/LaunchAgents/com.microsoft.amplifier-unified.plist',
            Path.home() / '.amplifier-unified', Path.home() / '.amplifier']),
            'This runner already contains an installation; keep it unchanged')
        if desktop_preflight:
            require(CHROME.is_file(), 'This runner lacks the existing Chrome browser')
        common.preflight_state_owner(a.state_owner, a.qualification_source, self.run)
        require(not key if observation else bool(key),
                'First-confirmation observation needs no API key' if observation
                else 'The scoped configured API key is missing')
        self.run(['sudo', '-n', 'true'])
        package_owner = common.module(Path(__file__).with_name('package-online-installer.py'))
        handoff = package_owner.shared_module(a.state_owner, a.qualification_source, 'consumer_release_handoff')
        folder = self.output / 'original'
        proof = handoff.Github().artifact(REPOSITORY,
            {'runId': str(a.candidate_run), 'attempt': a.candidate_attempt, 'source': a.native_source},
            workflows=['online-installer-candidate.yml'], name='amplifier-online-installer-macos', destination=folder)
        metadata, package = check_candidate(folder, proof, a)
        self.report.update(original=proof, package=metadata['asset'], nativeSource=a.native_source)
        if desktop_preflight:
            self.phase = 'retained-desktop-verification'
            self.prepare_desktop(handoff)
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
        if observation:
            self.observe_first_confirmation()
            return
        # The actual offer now follows canonical discovery/preparation. Share
        # the existing setup budget across that offer and completion; don't add
        # another preparation or a second full deadline after confirmation.
        setup_deadline = time.monotonic() + 1800
        view = self.wait_button('Install Amplifier', title='Install Amplifier for ' + pwd.getpwuid(os.getuid()).pw_name,
                                seconds=max(0, setup_deadline - time.monotonic()))
        self.window('click', 'Install Amplifier', view['pid'], 'Install Amplifier for ' + pwd.getpwuid(os.getuid()).pw_name)
        self.phase = 'native-package-ready'
        view = self.wait_button('Done', title='Amplifier is ready', seconds=max(0, setup_deadline - time.monotonic()))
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
        # Authenticated installed health admits the model proof independently of
        # the browser process. A later browser failure must retain that proof.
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
        cleanup_private(self.output)
        self.phase = 'retained-desktop-execution'
        self.desktop_execution()
        self.phase = 'clean-browser-signin'
        network = json.loads(common.owned_file(self.root / 'app/config/consumer-network.json'))
        port = network.get('port'); require(type(port) is int and 1 <= port <= 65535, 'Invalid installed port')
        origin = 'https://localhost:' + str(port)
        dom = self.browser(origin)
        self.report['browser'] = {'normalTLS': True, 'cleanProfile': True, 'signInPage': True,
            'authenticated': False, 'mode': 'installed Chrome headless', 'origin': origin,
            'domSHA256': hashlib.sha256(dom.encode()).hexdigest()}
        self.report['ok'] = True

    def finish(self):
        if getattr(getattr(self, 'args', None), 'desktop_only', False):
            return self.finish_desktop_only()
        cleanup = {'privateConnectionRemoved': False, 'serviceRemoved': False, 'trustRemoved': False,
                   'trustRemoval': 'not attempted: interactive administrator consent is unavailable in this hosted trial',
                   'remainingFiles': 'assigned to original GitHub-hosted job lifecycle; disposal not observed',
                   'guestDisposalObservedByThisProcess': False}
        live = self.installer is not None and self.installer.poll() is None
        cleanup['installerStillRunning'] = live
        if getattr(getattr(self, 'args', None), 'observe_first_confirmation', False):
            # Never convert a collected observation into installed/cleanup proof.
            # The original package may still own its first modal confirmation.
            cleanup['privateConnectionRemoved'] = not self.connection.exists()
            cleanup['packageProcessesAndFiles'] = 'Hosted job lifecycle; removal unobserved'
            if getattr(self.args, 'desktop_original', None):
                cleanup['desktopCleanup'] = ('Preflight only; desktop execution not attempted. Any staged desktop files '
                    'are assigned to the hosted job lifecycle; removal unobserved')
            self.report['cleanup'] = cleanup
            self.report['ok'] = False
            self.report['finishedAt'] = datetime.datetime.now(datetime.timezone.utc).isoformat()
            (self.output / 'result.json').write_text(json.dumps(self.report, indent=2) + '\n')
            return
        try:
            self.stop_desktop()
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
                # Machine-trust removal can ask for another normal administrator
                # approval. This guest has no consent credential. Do not launch
                # that known pending operation or bypass the OS confirmation.
        except Exception as error:
            cleanup['errorType'] = type(error).__name__
        finally:
            cleanup['desktopMainProcessExited'] = self.desktop is None or self.desktop.poll() is not None
            cleanup['desktopMainProcessExitCode'] = None if self.desktop is None else self.desktop.poll()
            cleanup['desktopCleanup'] = 'Owned main process termination; app files, profiles and helper disposal assigned to hosted job lifecycle, not observed'
            try:
                cleanup_private(self.output)
            except Exception as error:
                cleanup['privateCleanupErrorType'] = type(error).__name__
            cleanup['privateConnectionRemoved'] = not self.connection.exists()
        self.report['cleanup'] = cleanup
        self.report['ok'] = (self.report['ok'] and not live and cleanup['privateConnectionRemoved']
                             and cleanup['serviceRemoved'] and cleanup['desktopMainProcessExited'])
        self.report['finishedAt'] = datetime.datetime.now(datetime.timezone.utc).isoformat()
        (self.output / 'result.json').write_text(json.dumps(self.report, indent=2) + '\n')


def parse_args(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('candidate-run', 'candidate-attempt', 'artifact'):
        parser.add_argument('--' + name, type=int)
    for name in ('native-source', 'bootstrap-source', 'bootstrap-sha256', 'qualification-source',
                 'expected-version', 'expected-source', 'target'):
        parser.add_argument('--' + name)
    parser.add_argument('--desktop-original')
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument('--observe-first-confirmation', action='store_true',
                        help='Read the first confirmation only; no setup confirmation or API credential')
    modes.add_argument('--desktop-only', action='store_true',
                       help='Launch only retained signed17 in a fresh hosted Intel account; no Installer or key')
    parser.add_argument('--state-owner', type=Path)
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args(argv)
    old_fields = ('candidate_run', 'candidate_attempt', 'artifact', 'native_source', 'bootstrap_source',
                  'bootstrap_sha256', 'qualification_source', 'expected_version', 'expected_source', 'target')
    if args.desktop_only:
        require(not any(getattr(args, name) is not None for name in old_fields),
                'Desktop-only needs no Installer, bootstrap, channel or application inputs')
        require(desktop_selection(args.desktop_original) == RETAINED_DESKTOP17,
                'Desktop-only selects the exact retained signed17 original')
        require(not os.environ.get('CONSUMER_QUALIFICATION_OPENAI_API_KEY'),
                'Desktop-only qualification must not receive an API key')
        args.state_owner = args.state_owner or Path('state-owner')
        args.qualification_source = DESKTOP_READER_SOURCE
        args.target = 'darwin-x86_64'
    else:
        require(all(getattr(args, name) not in (None, '') for name in old_fields) and args.state_owner is not None,
                'Installer qualification still requires every original, application and state-owner input')
    if not args.observe_first_confirmation or args.desktop_original:
        desktop_selection(args.desktop_original)
    return args


def main():
    if sys.argv[1:2] == ['cleanup-private']:
        parser = argparse.ArgumentParser(description='Remove only this job\'s exact private connection file')
        parser.add_argument('--output', type=Path, required=True)
        args = parser.parse_args(sys.argv[2:])
        cleanup_private(args.output)
        return 0
    args = parse_args()
    # The opt-in workflow step has no secret reference. Refuse accidental key
    # injection before creating or launching any owned resource.
    if args.observe_first_confirmation or args.desktop_only:
        require(not os.environ.get('CONSUMER_QUALIFICATION_OPENAI_API_KEY'),
                'No-key qualification must not receive an API key')
        key = ''
    else:
        key = os.environ.pop('CONSUMER_QUALIFICATION_OPENAI_API_KEY', '')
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
    print(json.dumps({'ok': journey.report['ok'], 'failure': journey.report.get('failure')}))
    return 0 if journey.report['ok'] else 1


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
