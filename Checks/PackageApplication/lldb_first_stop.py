"""One hosted, diagnostic-only cold launch inside Xcode's embedded LLDB Python.

The existing native helper owns LLDB's 75-second lifetime. This file never
continues a stopped inferior, evaluates expressions, or prints debugger data.
An observed target exit says nothing about brokered WebKit processes.
"""
import errno
import json
import os
import re
import stat
import time
import uuid
from contextlib import ExitStack


MODE = "--webkit-profile-removal-check"
SETTINGS = (
    ("target.load-script-from-symbol-file", "false"),
    ("target.load-cwd-lldbinit", "false"),
    ("target.inherit-env", "false"),
    ("target.disable-aslr", "false"),
    ("target.detach-on-error", "false"),
    ("target.inherit-tcc", "false"),
)
SYSTEM_IMAGES = {
    "/System/Library/Frameworks/WebKit.framework/Versions/A/WebKit": "webkit",
    "/System/Library/Frameworks/WebKit.framework/WebKit": "webkit",
    "/System/Library/Frameworks/JavaScriptCore.framework/Versions/A/JavaScriptCore": "javascriptcore",
    "/System/Library/Frameworks/JavaScriptCore.framework/JavaScriptCore": "javascriptcore",
    "/System/Library/Frameworks/CoreFoundation.framework/Versions/A/CoreFoundation": "corefoundation",
    "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit": "appkit",
    "/System/Library/Frameworks/Foundation.framework/Versions/C/Foundation": "foundation",
    "/usr/lib/system/libsystem_kernel.dylib": "kernel",
    "/usr/lib/system/libsystem_pthread.dylib": "pthread",
    "/usr/lib/system/libdispatch.dylib": "dispatch",
    "/usr/lib/libobjc.A.dylib": "objc",
    "/usr/lib/swift/libswift_Concurrency.dylib": "swift-concurrency",
    "/usr/lib/swift/libswiftCore.dylib": "swift-core",
    "/usr/lib/dyld": "dyld",
}
SYMBOLS = {
    "WTF::RunLoop::main()": "main-run-loop",
    "WTFCrash": "assertion", "WTFCrashWithInfo": "assertion",
    "abort": "abort", "__pthread_kill": "signal", "pthread_kill": "signal",
    "_dispatch_call_block_and_release": "dispatch",
    "_dispatch_client_callout": "dispatch", "_dispatch_main_queue_drain": "dispatch",
    "_dispatch_main_queue_callback_4CF": "dispatch",
    "CFRunLoopRun": "run-loop", "CFRunLoopRunSpecific": "run-loop",
    "__CFRunLoopRun": "run-loop", "-[NSApplication run]": "app-loop",
}
REASONS = {"none", "settings", "request", "identity", "launch", "bounds", "stop", "driver"}
FAILURE_PHASES = {"observation", "projection", "settlement"}
FAILURE_SITES = {
    "driver-body", "projection-body", "settlement-body", "prelaunch",
    "target-launch", "launch-error", "process-valid", "process-id", "process-unique", "process-info", "process-user",
    "process-identity", "observation-clock", "observation-event", "observation-wait",
    "identity-callback", "anchor-open", "anchor-read", "anchor-decode", "anchor-fields", "anchor-clock",
    "event-process", "event-type", "event-process-object", "event-process-valid", "event-process-id",
    "event-process-unique", "event-identity", "event-state", "event-restarted",
    "root-held-stat", "root-named-stat", "root-binding", "executable-held-stat", "executable-named-stat", "executable-binding",
    "private-held-stat", "private-named-stat", "private-binding", "private-read-before", "private-read-bound",
    "private-read-bytes", "private-read-after", "private-read-stability",
    "thread-count", "thread-bound", "thread-at", "thread-valid", "thread-stop", "thread-unique",
    "thread-selected", "thread-selected-valid", "thread-selected-stop", "frame-at", "frame-valid",
    "frame-module", "frame-module-valid", "frame-module-file", "frame-module-path", "frame-module-realpath",
    "frame-module-uuid", "frame-symbol", "frame-static-symbol", "frame-line-entry", "frame-line-valid", "frame-line-file", "frame-line-path", "frame-line-number",
    "frame-pc", "frame-header", "frame-pc-module", "frame-pc-valid", "frame-header-valid", "frame-pc-module-valid",
    "frame-pc-file", "frame-pc-path", "frame-pc-uuid", "frame-pc-address", "frame-header-address",
    "settle-recover-process", "settle-process-valid", "settle-state", "settle-kill", "settle-kill-result",
    "settle-clock", "settle-event", "settle-wait", "settle-state-name", "settle-exit-status",
}


def exception_category(error):
    if isinstance(error, (AttributeError, NotImplementedError)):
        return "missingAPI"
    if isinstance(error, TypeError):
        return "type"
    if isinstance(error, OSError):
        if error.errno in (errno.ENOENT, errno.ENOTDIR, errno.ESRCH):
            return "OS-missing"
        if error.errno in (errno.EACCES, errno.EPERM):
            return "OS-refusal"
    return "other"


class FailureTrace:
    """First fixed callsite per phase; cleanup cannot replace the first error."""
    def __init__(self):
        self.records = []
        self.current = {}

    def note(self, phase, error, site=None):
        if phase not in FAILURE_PHASES:
            return
        selected = site or self.current.get(phase) or {
            "observation": "driver-body", "projection": "projection-body", "settlement": "settlement-body"}[phase]
        if selected not in FAILURE_SITES or any(item["phase"] == phase for item in self.records):
            return
        self.records.append({"phase": phase, "site": selected, "category": exception_category(error)})

    def call(self, phase, site, operation):
        require(phase in FAILURE_PHASES and site in FAILURE_SITES, "driver")
        self.current[phase] = site
        try:
            return operation()
        except Exception as error:
            self.note(phase, error, site)
            raise

    def guard(self, phase, site, value, reason):
        self.call(phase, site, lambda: require(value, reason))


class Refused(Exception):
    def __init__(self, reason):
        self.reason = reason if reason in REASONS else "driver"


def require(value, reason):
    if not value:
        raise Refused(reason)


def integer(value, low=0, high=(1 << 63) - 1):
    return type(value) is int and low <= value <= high


def initial_result():
    return {"schemaVersion": 1, "status": "unavailable", "reason": "none",
            "launchCount": 0, "firstStop": "none", "frames": [], "failures": [],
            "inferior": {"state": "not-launched", "exitStatus": None,
                         "termination": "none", "settled": True}}


def file_path(spec):
    return os.path.join(spec.GetDirectory() or "", spec.GetFilename() or "")


def image_uuid(value):
    try:
        return str(uuid.UUID(value)).upper()
    except (ValueError, TypeError, AttributeError):
        raise Refused("identity") from None


def state_name(api, state):
    return {api.eStateRunning: "running", api.eStateStopped: "stopped",
            api.eStateCrashed: "crashed", api.eStateExited: "exited"}.get(state, "unknown")


def image_location(frame, module, path, trusted, *, diagnostics=None):
    """Relative output coordinates plus a private PC for static-symbol binding."""
    if not trusted:
        return None, None, None
    trace = diagnostics if diagnostics is not None else FailureTrace()
    def P(site, operation):
        return trace.call("projection", site, operation)
    try:
        pc = P("frame-pc", lambda: frame.GetPCAddress())
        header = P("frame-header", lambda: module.GetObjectFileHeaderAddress())
        pc_module = P("frame-pc-module", lambda: pc.GetModule())
        selected_uuid = P("frame-module-uuid", lambda: image_uuid(module.GetUUIDString()))
        if not (P("frame-pc-valid", lambda: pc.IsValid())
                and P("frame-header-valid", lambda: header.IsValid())
                and P("frame-pc-module-valid", lambda: pc_module.IsValid())
                and P("frame-pc-path", lambda: file_path(P("frame-pc-file", lambda: pc_module.GetFileSpec()))) == path
                and P("frame-pc-uuid", lambda: image_uuid(pc_module.GetUUIDString())) == selected_uuid):
            return None, None, None
        address = P("frame-pc-address", lambda: pc.GetFileAddress())
        base = P("frame-header-address", lambda: header.GetFileAddress())
        if not (integer(address) and integer(base) and integer(address - base, 0, 1 << 40)):
            return None, None, None
        return selected_uuid, address - base, address
    except Exception as error:
        trace.note("projection", error)
        return None, None, None


def static_symbol_name(value, *, mangled=False):
    """Only an identifier from static metadata; discard any type signature."""
    if type(value) is not str or not 1 <= len(value) <= 512:
        return None
    if re.search(r"0[xX][0-9A-Fa-f]|(?<![A-Za-z0-9])[0-9A-Fa-f]{8,}(?![A-Za-z0-9])|(?:^|::)~?operator(?=::|\(|$)", value):
        return None
    if mangled:
        return value if len(value) <= 256 and re.fullmatch(r"[A-Za-z_$][A-Za-z0-9_$]*", value) else None
    match = re.fullmatch(
        r"([A-Za-z_][A-Za-z0-9_]*(?:::[~]?[A-Za-z_][A-Za-z0-9_]*)*)"
        r"(?:\([A-Za-z0-9_ :~*&<>,()\[\]]*\)(?: const)?)?", value)
    return match[1] if match is not None and len(match[1]) <= 256 else None


def static_symbol(frame, api, path, selected_uuid, pc, *, diagnostics):
    """An optional code-symbol name bound to the already verified system PC."""
    if path not in SYSTEM_IMAGES or selected_uuid is None or not integer(pc):
        return None
    def read():
        symbol = frame.GetSymbol()
        if not symbol.IsValid() or symbol.IsSynthetic() or symbol.GetType() != api.eSymbolTypeCode:
            return None
        start, end = symbol.GetStartAddress(), symbol.GetEndAddress()
        for address in (start, end):
            if not address.IsValid():
                return None
            module = address.GetModule()
            if (not module.IsValid() or file_path(module.GetFileSpec()) != path
                    or image_uuid(module.GetUUIDString()) != selected_uuid):
                return None
        lower, upper = start.GetFileAddress(), end.GetFileAddress()
        if not (integer(lower) and integer(upper) and lower <= pc < upper):
            return None
        mangled = symbol.GetMangledName()
        if mangled is not None and mangled != "":
            return static_symbol_name(mangled, mangled=True)
        return static_symbol_name(symbol.GetName())
    try:
        return diagnostics.call("projection", "frame-static-symbol", read)
    except Exception:
        return None


def project_frames(process, api, request, *, diagnostics=None):
    trace = diagnostics if diagnostics is not None else FailureTrace()
    def C(site, operation):
        return trace.call("observation", site, operation)
    count = C("thread-count", lambda: process.GetNumThreads())
    trace.guard("observation", "thread-bound", integer(count, 1, 256), "bounds")
    selected = None
    for index in range(count):
        thread = C("thread-at", lambda: process.GetThreadAtIndex(index))
        trace.guard("observation", "thread-valid", C("thread-valid", lambda: thread.IsValid()), "stop")
        reason = C("thread-stop", lambda: thread.GetStopReason())
        if reason in (api.eStopReasonException, api.eStopReasonSignal):
            # More than one faulting thread is not an exact first-stop witness.
            trace.guard("observation", "thread-unique", selected is None, "stop")
            selected = thread
    if selected is None:
        thread = C("thread-selected", lambda: process.GetSelectedThread())
        reason = (C("thread-selected-stop", lambda: thread.GetStopReason())
                  if C("thread-selected-valid", lambda: thread.IsValid()) else None)
        return ("breakpoint" if reason == api.eStopReasonBreakpoint else "other"), []
    kind = "exception" if C("thread-selected-stop", lambda: selected.GetStopReason()) == api.eStopReasonException else "signal"
    frames = []
    source = os.path.join(request["workingDirectory"], "Checks", "PackageApplication", "main.swift")
    for index in range(24):
        frame = C("frame-at", lambda: selected.GetFrameAtIndex(index))
        if not C("frame-valid", lambda: frame.IsValid()):
            break
        module = C("frame-module", lambda: frame.GetModule())
        path = (C("frame-module-path", lambda: file_path(C("frame-module-file", lambda: module.GetFileSpec())))
                if C("frame-module-valid", lambda: module.IsValid()) else "")
        is_check = (path and C("frame-module-realpath", lambda: os.path.realpath(path)) == request["canonicalExecutable"]
                    and C("frame-module-valid", lambda: module.IsValid())
                    and C("frame-module-uuid", lambda: image_uuid(module.GetUUIDString())) == request["uuid"])
        image = "check" if is_check else SYSTEM_IMAGES.get(path, "other")
        selected_uuid, offset, pc = image_location(frame, module, path, image != "other", diagnostics=trace)
        static_name = static_symbol(frame, api, path, selected_uuid, pc, diagnostics=trace) if not is_check else None
        symbol = SYMBOLS.get(C("frame-symbol", lambda: frame.GetFunctionName()), "other")
        line = C("frame-line-entry", lambda: frame.GetLineEntry())
        source_tag, number = "none", 0
        if (is_check and C("frame-line-valid", lambda: line.IsValid())
                and C("frame-line-path", lambda: file_path(C("frame-line-file", lambda: line.GetFileSpec()))) == source):
            candidate = C("frame-line-number", lambda: line.GetLine())
            if integer(candidate, 1, 1_000_000):
                source_tag, number = "check", candidate
        frames.append({"index": index, "image": image, "symbol": symbol,
                       "source": source_tag, "line": number,
                       "uuid": selected_uuid, "imageOffset": offset, "staticSymbol": static_name})
    return kind, frames


def execute(debugger, api, request, verify_identity, *, monotonic=time.monotonic, diagnostics=None):
    """Return only bounded, admitted metadata; never expose LLDB error text."""
    result = initial_result()
    trace = diagnostics if diagnostics is not None else FailureTrace()
    result["failures"] = trace.records
    trace.current["observation"] = "prelaunch"
    def C(site, operation):
        return trace.call("observation", site, operation)
    def S(site, operation):
        return trace.call("settlement", site, operation)
    target = process = listener = None
    def owned_event_state(event, phase):
        def E(site, operation):
            return trace.call(phase, site, operation)
        if not E("event-process", lambda: api.SBProcess.EventIsProcessEvent(event)):
            return None
        if not E("event-type", lambda: event.GetType() & api.SBProcess.eBroadcastBitStateChanged):
            return None
        owner = E("event-process-object", lambda: api.SBProcess.GetProcessFromEvent(event))
        trace.guard(phase, "event-process-valid", E("event-process-valid", lambda: owner.IsValid()), "identity")
        unique = E("process-unique", lambda: process.GetUniqueID())
        pid = E("process-id", lambda: process.GetProcessID())
        trace.guard(phase, "event-identity", integer(unique, 1) and integer(pid, 2)
                    and E("event-process-unique", lambda: owner.GetUniqueID()) == unique
                    and E("event-process-id", lambda: owner.GetProcessID()) == pid, "identity")
        state = E("event-state", lambda: api.SBProcess.GetStateFromEvent(event))
        if E("event-restarted", lambda: api.SBProcess.GetRestartedFromEvent(event)):
            return None
        return state
    try:
        environment = request["environment"]
        require(set(environment) == {"HOME", "USER", "LOGNAME", "PATH"}
                and all(isinstance(v, str) and v and "\0" not in v for v in environment.values())
                and environment["PATH"] == "/usr/bin:/bin:/usr/sbin:/sbin", "request")
        require(request["uid"] == os.getuid() == os.geteuid(), "identity")
        interpreter = debugger.GetCommandInterpreter()
        for name, value in SETTINGS:
            returned = api.SBCommandReturnObject()
            interpreter.HandleCommand("settings set " + name + " " + value, returned)
            values = debugger.GetInternalVariableValue(name, debugger.GetInstanceName())
            require(returned.Succeeded() and values.GetSize() == 1
                    and values.GetStringAtIndex(0) == value, "settings")
        debugger.SetAsync(True)
        require(debugger.GetAsync() is True, "settings")
        target = debugger.CreateTarget(request["executable"])
        require(target.IsValid() and os.path.realpath(file_path(target.GetExecutable())) == request["canonicalExecutable"], "identity")
        module = target.GetModuleAtIndex(0)
        require(module.IsValid() and image_uuid(module.GetUUIDString()) == request["uuid"], "identity")
        listener = api.SBListener("amplifier-first-stop")
        launch = api.SBLaunchInfo([request["executable"], MODE])
        launch.SetExecutableFile(api.SBFileSpec(request["executable"]), False)
        launch.SetWorkingDirectory(request["workingDirectory"])
        launch.SetEnvironmentEntries([k + "=" + environment[k] for k in sorted(environment)], False)
        launch.SetLaunchFlags(api.eLaunchFlagDebug)
        launch.SetDetachOnError(False)
        launch.SetListener(listener)
        require(launch.GetNumArguments() == 2
                and [launch.GetArgumentAtIndex(i) for i in range(2)] == [request["executable"], MODE]
                and file_path(launch.GetExecutableFile()) == request["executable"]
                and launch.GetWorkingDirectory() == request["workingDirectory"]
                and launch.GetNumEnvironmentEntries() == 4
                and {launch.GetEnvironmentEntryAtIndex(i) for i in range(4)}
                    == {k + "=" + v for k, v in environment.items()}
                and launch.GetLaunchFlags() == api.eLaunchFlagDebug
                and launch.GetDetachOnError() is False, "settings")
        # Discard both inferior and debugger output; only the fixed result leaves
        # this diagnostic. No PTY, expression, formatter or raw stack command.
        for fd in range(3):
            require(launch.AddOpenFileAction(fd, "/dev/null", fd == 0, fd != 0), "settings")
        error = api.SBError()
        result["launchCount"] = 1
        result["inferior"].update(state="unknown", settled=False)
        process = C("target-launch", lambda: target.Launch(launch, error))
        trace.guard("observation", "launch-error",
                    C("launch-error", lambda: error.Success()) and C("process-valid", lambda: process.IsValid()), "launch")
        trace.guard("observation", "process-identity",
                    C("process-id", lambda: process.GetProcessID()) > 1
                    and C("process-user", lambda: C("process-info", lambda: process.GetProcessInfo()).GetUserID()) == request["uid"], "identity")
        end = C("observation-clock", monotonic) + 60
        # Async Launch handles the entry stop internally. Public GetState may
        # still name that stop until queued events are consumed; it is not a
        # first-fault witness. Only this launch's state-change events qualify.
        for _ in range(60):
            if C("observation-clock", monotonic) >= end:
                result["status"] = "timeout"
                break
            event = C("observation-event", lambda: api.SBEvent())
            if not C("observation-wait", lambda: listener.WaitForEvent(1, event)):
                continue
            state = owned_event_state(event, "observation")
            if state == api.eStateExited:
                result["status"] = "exited"
                break
            if state in (api.eStateStopped, api.eStateCrashed):
                C("identity-callback", lambda: verify_identity(process))
                result["firstStop"], result["frames"] = C(
                    "projection-body", lambda: project_frames(process, api, request, diagnostics=trace))
                result["status"] = "first-stop"
                break
        else:
            result["status"] = "timeout"
    except Refused as error:
        result["status"], result["reason"] = "unavailable", error.reason
        trace.note("observation", error)
    except Exception as error:
        result["status"], result["reason"] = "unavailable", "driver"
        trace.note("observation", error)
    finally:
        # A failed launch may still have created our target. Recover only this
        # SBTarget's own process, never attach, scan, or signal a saved PID.
        if result["launchCount"]:
            try:
                if process is None or not S("settle-process-valid", lambda: process.IsValid()):
                    process = S("settle-recover-process", lambda: target.GetProcess())
                trace.guard("settlement", "settle-process-valid", S("settle-process-valid", lambda: process.IsValid()), "launch")
                attempted = killed = False
                if S("settle-state", lambda: process.GetState()) != api.eStateExited:
                    attempted = True
                    result["inferior"]["termination"] = "requested"
                    killed = S("settle-kill-result", lambda: S("settle-kill", lambda: process.Kill()).Success())
                    end = S("settle-clock", monotonic) + 5
                    for _ in range(5):
                        if S("settle-clock", monotonic) >= end:
                            break
                        event = S("settle-event", lambda: api.SBEvent())
                        if (S("settle-wait", lambda: listener.WaitForEvent(1, event))
                                and owned_event_state(event, "settlement") == api.eStateExited):
                            break
                # Public state can change as queued events are removed. Derive
                # the whole receipt from this one final state decision.
                state = S("settle-state", lambda: process.GetState())
                result["inferior"]["state"] = S("settle-state-name", lambda: state_name(api, state))
                result["inferior"]["settled"] = state == api.eStateExited
                result["inferior"]["termination"] = (
                    ("confirmed" if killed else "unconfirmed") if attempted and state == api.eStateExited
                    else ("none" if state == api.eStateExited else "unconfirmed"))
                if state == api.eStateExited:
                    status = S("settle-exit-status", lambda: process.GetExitStatus())
                    result["inferior"]["exitStatus"] = status if integer(status, -1, 255) else None
            except Exception as error:
                result["inferior"].update(state="unknown", exitStatus=None, termination="unconfirmed", settled=False)
                trace.note("settlement", error)
    return result


def decode(raw):
    def pairs(items):
        value = {}
        for key, item in items:
            require(key not in value, "request")
            value[key] = item
        return value
    def constant(_):
        raise Refused("request")
    return json.loads(raw, object_pairs_hook=pairs, parse_constant=constant)


def identity(info):
    return (info.st_dev, info.st_ino, info.st_uid, info.st_mode, info.st_nlink)


def directory_identity(info):
    # Creating the expected private anchor can change a directory's link count
    # on macOS. It is not stable identity; regular files retain their link guard.
    return (info.st_dev, info.st_ino, info.st_uid,
            stat.S_IFMT(info.st_mode), stat.S_IMODE(info.st_mode))


class Bindings:
    """Held private exchange and executable; no directory scans or OS reports."""
    def __init__(self, request_path):
        self.path = request_path
        self.stack = ExitStack()

    def __enter__(self):
        try:
            require(isinstance(self.path, str) and os.path.isabs(self.path)
                    and os.path.realpath(self.path) == self.path
                    and os.path.basename(self.path) == "webkit-lldb-request.json", "request")
            self.directory = os.path.dirname(self.path)
            self.root = self.open_fd(self.directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
            info = os.fstat(self.root)
            require(info.st_uid == os.getuid() and stat.S_ISDIR(info.st_mode)
                    and stat.S_IMODE(info.st_mode) == 0o700, "request")
            self.root_identity = directory_identity(info)
            self.request_fd = self.open_private("webkit-lldb-request.json")
            self.output = self.open_private("webkit-lldb-result.json", write=True)
            require(os.fstat(self.output).st_size == 0, "request")
            self.request = decode(self.read(self.request_fd, "webkit-lldb-request.json"))
            r = self.request
            require(isinstance(r, dict) and set(r) == {"schemaVersion", "executable", "canonicalExecutable", "device", "inode", "uuid", "uid", "workingDirectory", "environment"}
                    and integer(r["schemaVersion"], 1, 1) and integer(r["uid"])
                    and integer(r["device"]) and integer(r["inode"], 1)
                    and r["uid"] == os.getuid() == os.geteuid(), "request")
            require(r["canonicalExecutable"] == os.path.join(self.directory, "package-application-check")
                    and isinstance(r["executable"], str) and os.path.isabs(r["executable"])
                    and os.path.realpath(r["executable"]) == r["canonicalExecutable"]
                    and isinstance(r["workingDirectory"], str) and os.path.isabs(r["workingDirectory"])
                    and image_uuid(r["uuid"]) == r["uuid"], "identity")
            self.executable = self.open_fd("package-application-check", os.O_RDONLY | os.O_NOFOLLOW, dir_fd=self.root)
            info = os.fstat(self.executable)
            require(stat.S_ISREG(info.st_mode) and info.st_uid == r["uid"]
                    and info.st_nlink == 1 and not info.st_mode & 0o022
                    and info.st_mode & 0o100 and (info.st_dev, info.st_ino) == (r["device"], r["inode"]), "identity")
            self.executable_identity = identity(info)
            self.verify()
            # There has been no earlier cold invocation in this diagnostic.
            try:
                os.stat("webkit-parent.json", dir_fd=self.root, follow_symlinks=False)
            except FileNotFoundError:
                pass
            else:
                raise Refused("identity")
            return self
        except Exception:
            self.stack.close()
            raise

    def __exit__(self, *_):
        self.stack.close()

    def open_fd(self, path, flags, **kwargs):
        fd = os.open(path, flags | os.O_CLOEXEC | os.O_NONBLOCK, **kwargs)
        self.stack.callback(os.close, fd)
        return fd

    def open_private(self, name, write=False, *, diagnostics=None):
        fd = self.open_fd(name, (os.O_RDWR if write else os.O_RDONLY) | os.O_NOFOLLOW, dir_fd=self.root)
        self.private_info(fd, name, diagnostics=diagnostics)
        return fd

    def private_info(self, fd, name, *, diagnostics=None):
        trace = diagnostics if diagnostics is not None else FailureTrace()
        held = trace.call("observation", "private-held-stat", lambda: os.fstat(fd))
        named = trace.call("observation", "private-named-stat", lambda: os.stat(name, dir_fd=self.root, follow_symlinks=False))
        trace.call("observation", "private-binding", lambda: require(
            identity(held) == identity(named) and stat.S_ISREG(held.st_mode)
            and held.st_uid == os.getuid() and held.st_nlink == 1
            and stat.S_IMODE(held.st_mode) == 0o600, "request"))
        return held

    def read(self, fd, name, *, diagnostics=None):
        trace = diagnostics if diagnostics is not None else FailureTrace()
        def C(site, operation):
            return trace.call("observation", site, operation)
        before = C("private-read-before", lambda: self.private_info(fd, name, diagnostics=trace))
        C("private-read-bound", lambda: require(0 <= before.st_size <= 16_384, "bounds"))
        raw = C("private-read-bytes", lambda: os.pread(fd, 16_385, 0))
        after = C("private-read-after", lambda: self.private_info(fd, name, diagnostics=trace))
        C("private-read-stability", lambda: require(len(raw) == before.st_size == after.st_size
                                                  and before.st_mtime_ns == after.st_mtime_ns, "request"))
        return raw

    def verify(self, *, diagnostics=None):
        trace = diagnostics if diagnostics is not None else FailureTrace()
        def C(site, operation):
            return trace.call("observation", site, operation)
        C("root-binding", lambda: require(directory_identity(C("root-held-stat", lambda: os.fstat(self.root))) == self.root_identity
            == directory_identity(C("root-named-stat", lambda: os.stat(self.directory, follow_symlinks=False))), "identity"))
        C("executable-binding", lambda: require(identity(C("executable-held-stat", lambda: os.fstat(self.executable))) == self.executable_identity
            == identity(C("executable-named-stat", lambda: os.stat("package-application-check", dir_fd=self.root, follow_symlinks=False))), "identity"))

    def verify_process(self, process, *, diagnostics=None):
        trace = diagnostics if diagnostics is not None else FailureTrace()
        def C(site, operation):
            return trace.call("observation", site, operation)
        self.verify(diagnostics=trace)
        fd = C("anchor-open", lambda: self.open_private("webkit-parent.json", diagnostics=trace))
        anchor = C("anchor-decode", lambda: decode(C("anchor-read", lambda: self.read(fd, "webkit-parent.json", diagnostics=trace))))
        r = self.request
        C("anchor-fields", lambda: require(set(anchor) == {"schemaVersion", "pid", "uid", "startSeconds", "startMicroseconds", "boundaryMicroseconds", "executable", "device", "inode", "uuid"}
                and anchor["schemaVersion"] == 1 and anchor["pid"] == C("process-id", lambda: process.GetProcessID())
                and anchor["uid"] == r["uid"] == C("process-user", lambda: C("process-info", lambda: process.GetProcessInfo()).GetUserID())
                and anchor["executable"] == r["canonicalExecutable"]
                and all(anchor[key] == r[key] for key in ("device", "inode", "uuid"))
                and integer(anchor["startSeconds"], 1) and integer(anchor["startMicroseconds"], 0, 999_999)
                and integer(anchor["boundaryMicroseconds"], 1)
                and anchor["startSeconds"] * 1_000_000 + anchor["startMicroseconds"] <= anchor["boundaryMicroseconds"] <= C("anchor-clock", lambda: time.time_ns()) // 1000, "identity"))

    def write_result(self, result):
        self.verify()
        require(self.private_info(self.output, "webkit-lldb-result.json").st_size == 0, "request")
        raw = (json.dumps(result, separators=(",", ":"), allow_nan=False) + "\n").encode()
        require(len(raw) <= 16_384 and os.write(self.output, raw) == len(raw), "bounds")
        os.fsync(self.output)
        require(self.read(self.output, "webkit-lldb-result.json") == raw, "request")
        self.verify()


def main(debugger, request_path):
    try:
        import lldb
        with Bindings(request_path) as bound:
            trace = FailureTrace()
            result = execute(debugger, lldb, bound.request,
                             lambda process: bound.verify_process(process, diagnostics=trace), diagnostics=trace)
            bound.write_result(result)
    except Exception:
        # A missing/invalid private result is itself a fixed supervisor refusal.
        # Never let Python/LLDB print an exception, path, report or process data.
        pass


if "lldb_debugger" in globals() and "request_path" in globals():
    main(lldb_debugger, request_path)
