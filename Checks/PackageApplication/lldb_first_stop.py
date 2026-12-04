"""One hosted, diagnostic-only cold launch inside Xcode's embedded LLDB Python.

The existing native helper owns LLDB's 75-second lifetime. This file never
continues a stopped inferior, evaluates expressions, or prints debugger data.
An observed target exit says nothing about brokered WebKit processes.
"""
import json
import os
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
            "launchCount": 0, "firstStop": "none", "frames": [],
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


def image_location(frame, module, path, trusted):
    """A relative image coordinate, never an absolute address or raw symbol."""
    if not trusted:
        return None, None
    try:
        pc = frame.GetPCAddress()
        header = module.GetObjectFileHeaderAddress()
        pc_module = pc.GetModule()
        selected_uuid = image_uuid(module.GetUUIDString())
        if not (pc.IsValid() and header.IsValid() and pc_module.IsValid()
                and file_path(pc_module.GetFileSpec()) == path
                and image_uuid(pc_module.GetUUIDString()) == selected_uuid):
            return None, None
        address, base = pc.GetFileAddress(), header.GetFileAddress()
        if not (integer(address) and integer(base) and integer(address - base, 0, 1 << 40)):
            return None, None
        return selected_uuid, address - base
    except Exception:
        return None, None


def project_frames(process, api, request):
    count = process.GetNumThreads()
    require(integer(count, 1, 256), "bounds")
    selected = None
    for index in range(count):
        thread = process.GetThreadAtIndex(index)
        require(thread.IsValid(), "stop")
        reason = thread.GetStopReason()
        if reason in (api.eStopReasonException, api.eStopReasonSignal):
            # More than one faulting thread is not an exact first-stop witness.
            require(selected is None, "stop")
            selected = thread
    if selected is None:
        thread = process.GetSelectedThread()
        reason = thread.GetStopReason() if thread.IsValid() else None
        return ("breakpoint" if reason == api.eStopReasonBreakpoint else "other"), []
    kind = "exception" if selected.GetStopReason() == api.eStopReasonException else "signal"
    frames = []
    source = os.path.join(request["workingDirectory"], "Checks", "PackageApplication", "main.swift")
    for index in range(24):
        frame = selected.GetFrameAtIndex(index)
        if not frame.IsValid():
            break
        module = frame.GetModule()
        path = file_path(module.GetFileSpec()) if module.IsValid() else ""
        is_check = (path and os.path.realpath(path) == request["canonicalExecutable"] and module.IsValid()
                    and image_uuid(module.GetUUIDString()) == request["uuid"])
        image = "check" if is_check else SYSTEM_IMAGES.get(path, "other")
        selected_uuid, offset = image_location(frame, module, path, image != "other")
        symbol = SYMBOLS.get(frame.GetFunctionName(), "other")
        line = frame.GetLineEntry()
        source_tag, number = "none", 0
        if is_check and line.IsValid() and file_path(line.GetFileSpec()) == source:
            candidate = line.GetLine()
            if integer(candidate, 1, 1_000_000):
                source_tag, number = "check", candidate
        frames.append({"index": index, "image": image, "symbol": symbol,
                       "source": source_tag, "line": number,
                       "uuid": selected_uuid, "imageOffset": offset})
    return kind, frames


def execute(debugger, api, request, verify_identity, *, monotonic=time.monotonic):
    """Return only closed, source-owned facts; never expose LLDB error text."""
    result = initial_result()
    target = process = listener = None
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
        process = target.Launch(launch, error)
        require(error.Success() and process.IsValid(), "launch")
        require(process.GetProcessID() > 1 and process.GetProcessInfo().GetUserID() == request["uid"], "identity")
        end = monotonic() + 60
        for waited in range(61):
            state = process.GetState()
            if state == api.eStateExited:
                result["status"] = "exited"
                break
            if state in (api.eStateStopped, api.eStateCrashed):
                verify_identity(process)
                result["firstStop"], result["frames"] = project_frames(process, api, request)
                result["status"] = "first-stop"
                break
            if monotonic() >= end or waited == 60:
                result["status"] = "timeout"
                break
            listener.WaitForEvent(1, api.SBEvent())
        else:
            result["status"] = "timeout"
    except Refused as error:
        result["status"], result["reason"] = "unavailable", error.reason
    except Exception:
        result["status"], result["reason"] = "unavailable", "driver"
    finally:
        # A failed launch may still have created our target. Recover only this
        # SBTarget's own process, never attach, scan, or signal a saved PID.
        if result["launchCount"]:
            try:
                if process is None or not process.IsValid():
                    process = target.GetProcess()
                require(process.IsValid(), "launch")
                if process.GetState() != api.eStateExited:
                    result["inferior"]["termination"] = "requested"
                    killed = process.Kill().Success()
                    end = monotonic() + 5
                    for waited in range(6):
                        if process.GetState() == api.eStateExited or monotonic() >= end or waited == 5:
                            break
                        listener.WaitForEvent(1, api.SBEvent())
                    result["inferior"]["termination"] = (
                        "confirmed" if killed and process.GetState() == api.eStateExited else "unconfirmed")
                state = process.GetState()
                result["inferior"]["state"] = state_name(api, state)
                result["inferior"]["settled"] = state == api.eStateExited
                if state == api.eStateExited:
                    status = process.GetExitStatus()
                    result["inferior"]["exitStatus"] = status if integer(status, -1, 255) else None
            except Exception:
                result["inferior"].update(state="unknown", exitStatus=None, termination="unconfirmed", settled=False)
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

    def open_private(self, name, write=False):
        fd = self.open_fd(name, (os.O_RDWR if write else os.O_RDONLY) | os.O_NOFOLLOW, dir_fd=self.root)
        self.private_info(fd, name)
        return fd

    def private_info(self, fd, name):
        held = os.fstat(fd)
        named = os.stat(name, dir_fd=self.root, follow_symlinks=False)
        require(identity(held) == identity(named) and stat.S_ISREG(held.st_mode)
                and held.st_uid == os.getuid() and held.st_nlink == 1
                and stat.S_IMODE(held.st_mode) == 0o600, "request")
        return held

    def read(self, fd, name):
        before = self.private_info(fd, name)
        require(0 <= before.st_size <= 16_384, "bounds")
        raw = os.pread(fd, 16_385, 0)
        after = self.private_info(fd, name)
        require(len(raw) == before.st_size == after.st_size
                and before.st_mtime_ns == after.st_mtime_ns, "request")
        return raw

    def verify(self):
        require(directory_identity(os.fstat(self.root)) == self.root_identity
                == directory_identity(os.stat(self.directory, follow_symlinks=False)), "identity")
        require(identity(os.fstat(self.executable)) == self.executable_identity
                == identity(os.stat("package-application-check", dir_fd=self.root, follow_symlinks=False)), "identity")

    def verify_process(self, process):
        self.verify()
        fd = self.open_private("webkit-parent.json")
        anchor = decode(self.read(fd, "webkit-parent.json"))
        r = self.request
        require(set(anchor) == {"schemaVersion", "pid", "uid", "startSeconds", "startMicroseconds", "boundaryMicroseconds", "executable", "device", "inode", "uuid"}
                and anchor["schemaVersion"] == 1 and anchor["pid"] == process.GetProcessID()
                and anchor["uid"] == r["uid"] == process.GetProcessInfo().GetUserID()
                and anchor["executable"] == r["canonicalExecutable"]
                and all(anchor[key] == r[key] for key in ("device", "inode", "uuid"))
                and integer(anchor["startSeconds"], 1) and integer(anchor["startMicroseconds"], 0, 999_999)
                and integer(anchor["boundaryMicroseconds"], 1)
                and anchor["startSeconds"] * 1_000_000 + anchor["startMicroseconds"] <= anchor["boundaryMicroseconds"] <= time.time_ns() // 1000, "identity")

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
            result = execute(debugger, lldb, bound.request, bound.verify_process)
            bound.write_result(result)
    except Exception:
        # A missing/invalid private result is itself a fixed supervisor refusal.
        # Never let Python/LLDB print an exception, path, report or process data.
        pass


if "lldb_debugger" in globals() and "request_path" in globals():
    main(lldb_debugger, request_path)
