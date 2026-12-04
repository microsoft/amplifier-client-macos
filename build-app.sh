#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
[[ "$(uname -s)" == Darwin ]] || { echo 'Build this app on macOS.' >&2; exit 1; }
swift test
# Reuse only the debug modules/objects built by the successful native tests.
tempo_check_dir=$(mktemp -d)
trap 'rm -rf "$tempo_check_dir"' EXIT
tempo_debug_bin=$(swift build -c debug --show-bin-path)
python3 -B - "$tempo_debug_bin" "$tempo_check_dir/link-objects" <<'PY'
from pathlib import Path
import shlex
import sys

root = Path(sys.argv[1]).resolve(strict=True)
manifest = root / 'AmplifierMacPackageTests.product' / 'Objects.LinkFileList'
owners = {root / (name + '.build') for name in ('ClientCore', 'WorkspaceKit', 'HostProcess')}
objects = []
found = set()
# SwiftPM writes one shell-escaped absolute object path per line. Read that
# exact product manifest; never gather stale or unrelated objects with a glob.
for line in manifest.read_text().splitlines():
    fields = shlex.split(line)
    if len(fields) != 1 or not Path(fields[0]).is_absolute():
        raise SystemExit('Invalid native test linker input.')
    path = Path(fields[0]).resolve(strict=True)
    if path.parent not in owners:
        continue
    if path.suffix != '.o' or not path.is_file() or path in objects:
        raise SystemExit('Invalid or duplicate native check object.')
    objects.append(path)
    found.add(path.parent)
if found != owners:
    raise SystemExit('Native test linker inputs are missing a required owner.')
for name in ('ClientCore', 'WorkspaceKit'):
    if not (root / 'Modules' / (name + '.swiftmodule')).is_file():
        raise SystemExit('A required native debug module is missing.')
if not (root / 'HostProcess.build' / 'module.modulemap').is_file():
    raise SystemExit('The native process module map is missing.')
with Path(sys.argv[2]).open('xb') as output:
    for path in objects:
        output.write(str(path).encode() + b'\0')
PY
tempo_check_objects=()
while IFS= read -r -d '' tempo_object; do
    tempo_check_objects+=("$tempo_object")
done < "$tempo_check_dir/link-objects"
tempo_check_arch=$(uname -m)
case "$tempo_check_arch" in arm64|x86_64) ;; *) echo 'Unsupported native check architecture.' >&2; exit 1 ;; esac
swiftc -target "$tempo_check_arch-apple-macosx26.0" \
  -I "$tempo_debug_bin/Modules" \
  -Xcc "-fmodule-map-file=$tempo_debug_bin/HostProcess.build/module.modulemap" \
  -Xcc -I -Xcc "$PWD/Sources/HostProcess/include" \
  Sources/PackageInstallerKit/PackagePolicy.swift \
  Sources/PackageInstallerKit/RemovalPlan.swift \
  Sources/PackageInstallerKit/SoftwareRemovalPlan.swift \
  Sources/PackageInstallerKit/PackageApplication.swift \
  Sources/PackageInstallerKit/PackageAccount.swift \
  Sources/PackageInstallerKit/CertificateShape.swift \
  Sources/HostSetupKit/TransientHelper.swift \
  Checks/PackageApplication/main.swift "${tempo_check_objects[@]}" \
  -o "$tempo_check_dir/package-application-check"
"$tempo_check_dir/package-application-check"
# This cold process and its contained child share one WebKit namespace. The
# default modal suite above remains separate, including its 15-second timer.
tempo_check_user=$(id -un)
if /usr/bin/env -i HOME="$HOME" USER="$tempo_check_user" LOGNAME="$tempo_check_user" \
    PATH=/usr/bin:/bin:/usr/sbin:/sbin \
    "$tempo_check_dir/package-application-check" --webkit-profile-removal-check; then
    :
else
    tempo_check_status=$?
    # An unconfirmed child or removal must retain its executable and evidence.
    trap - EXIT
    echo 'Cold WebKit check failed; owned check files retained.' >&2
    # After one passive settlement delay, scan once for an exactly bound crash
    # report. Collection must not replace the original check status.
    if ! python3 -I -B - "$tempo_check_dir" 2>/dev/null <<'PY'
import calendar
from contextlib import contextmanager
import datetime
import errno
import json
import os
import pwd
import re
import stat
import sys
import time


class Unavailable(Exception):
    pass


def integer(value, low=0, high=(1 << 63) - 1):
    return type(value) is int and low <= value <= high


def image_uuid(value):
    if not isinstance(value, str) or not re.fullmatch(
        r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}", value
    ):
        raise Unavailable("invalid-report")
    return value.upper()


def timestamp(value):
    match = re.fullmatch(
        r"(\d{4}-\d{2}-\d{2})[ T](\d{2}:\d{2}:\d{2})(?:\.(\d{1,6}))? ?(Z|[+-]\d{4})",
        value if isinstance(value, str) else "",
    )
    if not match:
        raise Unavailable("invalid-report")
    date, clock, fraction, zone = match.groups()
    instant = datetime.datetime.strptime(date + " " + clock, "%Y-%m-%d %H:%M:%S")
    offset = 0
    if zone != "Z":
        hours, minutes = int(zone[1:3]), int(zone[3:5])
        if hours > 23 or minutes > 59:
            raise Unavailable("invalid-report")
        offset = (hours * 3600 + minutes * 60) * (1 if zone[0] == "+" else -1)
    fraction = fraction or ""
    micros = (calendar.timegm(instant.timetuple()) - offset) * 1_000_000
    return micros + int(fraction.ljust(6, "0")), 10 ** (6 - len(fraction))


def pairs(items):
    result = {}
    for key, value in items:
        if key in result:
            raise Unavailable("invalid-report")
        result[key] = value
    return result


def nonfinite(_):
    raise Unavailable("invalid-report")


DECODER = json.JSONDecoder(object_pairs_hook=pairs, parse_constant=nonfinite)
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


REFUSAL_STAGES = ("bug-type", "pid-uid", "path", "slice-uuid", "launch-binding", "capture-binding",
                  "main-image-binding", "main-image-count")


def report(raw, anchor, now, normalize, refusals):
    def reject(stage):
        refusals[stage] += 1
        return None

    if len(raw) > 2 * 1024 * 1024:
        raise Unavailable("bounds")
    text = raw.decode("utf-8").lstrip()
    header, end = DECODER.raw_decode(text)
    remainder = text[end:].lstrip()
    body, end = DECODER.raw_decode(remainder)
    if remainder[end:].strip() or not isinstance(header, dict) or not isinstance(body, dict):
        raise Unavailable("invalid-report")
    if type(header.get("bug_type")) not in (str, int) or header["bug_type"] not in (309, "309"):
        return reject("bug-type")
    if not integer(body.get("pid"), 1) or not integer(body.get("userID")):
        raise Unavailable("invalid-report")
    if (body["pid"], body["userID"]) != (anchor["pid"], anchor["uid"]):
        return reject("pid-uid")
    path = body.get("procPath")
    if not isinstance(path, str) or not path.startswith("/") or normalize(path) != anchor["executable"]:
        return reject("path")
    if image_uuid(header.get("slice_uuid")) != anchor["uuid"]:
        return reject("slice-uuid")
    launch, quantum = timestamp(body.get("procLaunch"))
    birth = anchor["startSeconds"] * 1_000_000 + anchor["startMicroseconds"]
    capture, _ = timestamp(body.get("captureTime"))
    if launch != (birth // quantum) * quantum:
        return reject("launch-binding")
    if not anchor["boundaryMicroseconds"] <= capture <= now:
        return reject("capture-binding")
    images, threads = body.get("usedImages"), body.get("threads")
    if not isinstance(images, list) or len(images) > 4096 or not all(isinstance(item, dict) for item in images):
        raise Unavailable("invalid-report")
    main = []
    for index, item in enumerate(images):
        path = item.get("path")
        if isinstance(path, str) and path.startswith("/") and os.path.basename(path) == "package-application-check":
            if normalize(path) == anchor["executable"]:
                if image_uuid(item.get("uuid")) != anchor["uuid"]:
                    return reject("main-image-binding")
                main.append(index)
    if len(main) != 1:
        return reject("main-image-count")
    fault = body.get("faultingThread")
    if not isinstance(threads, list) or len(threads) > 256 or not integer(fault, 0, len(threads) - 1):
        raise Unavailable("invalid-report")
    thread = threads[fault]
    if not isinstance(thread, dict) or not isinstance(thread.get("frames"), list):
        raise Unavailable("invalid-report")
    frames = []
    for frame in thread["frames"][:24]:
        safe = {"image": "other", "symbol": "other"}
        if isinstance(frame, dict) and integer(frame.get("imageIndex"), 0, len(images) - 1):
            index = frame["imageIndex"]
            item = images[index]
            category = "fixture" if index == main[0] else SYSTEM_IMAGES.get(item.get("path") if isinstance(item.get("path"), str) else "")
            if category and integer(item.get("size"), 1, (1 << 31) - 1) and integer(frame.get("imageOffset"), 0, item["size"] - 1):
                safe.update(image=category, uuid=image_uuid(item.get("uuid")), offset=frame["imageOffset"])
                symbol = frame.get("symbol")
                safe["symbol"] = SYMBOLS.get(symbol, "other") if isinstance(symbol, str) else "other"
        frames.append(safe)
    exception = body.get("exception")
    exception = exception if isinstance(exception, dict) else {}
    kind, signal = exception.get("type"), exception.get("signal")
    return {"schemaVersion": 1, "status": "matched", "frames": frames,
            "exception": kind if isinstance(kind, str) and kind in {"EXC_BAD_ACCESS", "EXC_CRASH", "EXC_BAD_INSTRUCTION", "EXC_BREAKPOINT", "EXC_RESOURCE", "EXC_GUARD", "EXC_SOFTWARE"} else "other",
            "signal": signal if isinstance(signal, str) and signal in {"SIGSEGV", "SIGBUS", "SIGABRT", "SIGILL", "SIGTRAP", "SIGKILL", "SIGFPE"} else "other"}


def identity(info):
    return (info.st_dev, info.st_ino, info.st_mode, info.st_uid, info.st_gid,
            info.st_nlink, info.st_size, info.st_mtime_ns, info.st_ctime_ns)


def io(context, operation, *args, **kwargs):
    # Every context is a source-owned role/operation, never a path or input key.
    try:
        return operation(*args, **kwargs)
    except OSError as error:
        kind = {errno.ENOENT: "missing", errno.EACCES: "permission", errno.EPERM: "permission",
                errno.ELOOP: "symlink", errno.ENOTDIR: "not-directory", errno.EIO: "io",
                errno.EBADF: "descriptor", errno.ESTALE: "stale", errno.EMFILE: "descriptor-limit",
                errno.ENFILE: "descriptor-limit", errno.EINTR: "interrupted"}.get(error.errno, "other")
        raise Unavailable(context + "-" + kind) from None


def finish_io(context, operation, *args):
    pending = sys.exc_info()[0] is not None
    try:
        return io(context, operation, *args)
    except Unavailable:
        if not pending:
            raise
        # A cleanup error cannot replace the first diagnostic refusal.
        return False


@contextmanager
def managed_io(context, resource):
    entered = io(context + "-enter", resource.__enter__)
    try:
        yield entered
    except BaseException:
        if not finish_io(context + "-exit", resource.__exit__, *sys.exc_info()):
            raise
    else:
        io(context + "-exit", resource.__exit__, None, None, None)


def read_at(directory, name, limit, mode=None, *, context):
    fd = io(context + "-open", os.open, name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
    with managed_io(context, io(context + "-stream", os.fdopen, fd, "rb")) as source:
        before = io(context + "-before-stat", os.fstat, source.fileno())
        if not stat.S_ISREG(before.st_mode):
            raise Unavailable(context + "-kind")
        if before.st_uid != os.getuid():
            raise Unavailable(context + "-owner")
        if before.st_nlink != 1:
            raise Unavailable(context + "-links")
        if before.st_mode & 0o022:
            raise Unavailable(context + "-writable")
        if mode is not None and stat.S_IMODE(before.st_mode) != mode:
            raise Unavailable(context + "-private-mode")
        if not 0 < before.st_size <= limit:
            raise Unavailable(context + "-size-bound")
        raw = io(context + "-read", source.read, limit + 1)
        after = io(context + "-after-stat", os.fstat, source.fileno())
        named = io(context + "-named-stat", os.stat, name, dir_fd=directory, follow_symlinks=False)
        if identity(before) != identity(after):
            raise Unavailable(context + "-read-identity")
        if identity(after) != identity(named):
            raise Unavailable(context + "-named-identity")
        if len(raw) != before.st_size:
            raise Unavailable(context + "-read-length")
        return raw


def collect(root, observation):
    held = []
    directories = []
    def directory(name, parent=None, private=False, *, context, report_container=False):
        fd = io(context + "-open", os.open, name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)
        held.append((fd, context))
        info = io(context + "-stat", os.fstat, fd)
        if info.st_uid != os.getuid():
            raise Unavailable(context + "-owner")
        if private and stat.S_IMODE(info.st_mode) != 0o700:
            raise Unavailable(context + "-private-mode")
        if info.st_mode & 0o022 and not report_container:
            raise Unavailable(context + "-writable")
        directories.append((fd, parent, name, info, context))
        return fd
    try:
        root_fd = directory(root, private=True, context="check-root")
        anchor = DECODER.decode(read_at(root_fd, "webkit-parent.json", 8192, 0o600, context="private-anchor").decode("utf-8"))
        limits = {"schemaVersion": (1, 1), "pid": (1, (1 << 31) - 1),
                  "uid": (0, (1 << 32) - 1), "device": (-(1 << 31), (1 << 31) - 1),
                  "inode": (1, (1 << 64) - 1), "startSeconds": (1, (1 << 63) - 1),
                  "startMicroseconds": (0, 999_999), "boundaryMicroseconds": (1, (1 << 63) - 1)}
        keys = set(limits) | {"executable", "uuid"}
        if not isinstance(anchor, dict):
            raise Unavailable("anchor-object")
        if set(anchor) != keys:
            raise Unavailable("anchor-keyset")
        # These names come only from the fixed schema above, never input keys
        # or values. Keep each refusal distinct without exposing the anchor.
        for key, bounds in limits.items():
            if type(anchor[key]) is not int:
                raise Unavailable("anchor-" + key + "-type")
            if not integer(anchor[key], *bounds):
                raise Unavailable("anchor-" + key + "-range")
        if anchor["uid"] != os.getuid():
            raise Unavailable("anchor-uid-mismatch")
        try:
            uuid = image_uuid(anchor["uuid"])
        except Unavailable:
            raise Unavailable("anchor-uuid-format") from None
        if uuid != anchor["uuid"]:
            raise Unavailable("anchor-uuid-canonical")
        executable = anchor["executable"]
        if not isinstance(executable, str):
            raise Unavailable("anchor-path-type")
        if not executable.startswith("/"):
            raise Unavailable("anchor-path-absolute")
        if len(executable) > 4096:
            raise Unavailable("anchor-path-bound")
        if os.path.basename(executable) != "package-application-check":
            raise Unavailable("anchor-path-name")
        if io("anchor-path-resolve", os.path.realpath, executable) != executable:
            raise Unavailable("anchor-path-canonical")
        executable_fd = io("anchor-executable-open", os.open, "package-application-check", os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=root_fd)
        held.append((executable_fd, "anchor-executable"))
        executable_info = io("anchor-executable-stat", os.fstat, executable_fd)
        if not stat.S_ISREG(executable_info.st_mode):
            raise Unavailable("anchor-executable-kind")
        if executable_info.st_uid != os.getuid():
            raise Unavailable("anchor-executable-owner")
        if executable_info.st_nlink != 1:
            raise Unavailable("anchor-executable-links")
        if executable_info.st_mode & 0o022:
            raise Unavailable("anchor-executable-mode")
        if (executable_info.st_dev, executable_info.st_ino) != (anchor["device"], anchor["inode"]):
            raise Unavailable("anchor-executable-identity")
        if identity(io("anchor-executable-named-stat", os.stat, executable, follow_symlinks=False)) != identity(executable_info):
            raise Unavailable("anchor-executable-named-identity")
        if identity(io("anchor-parent-named-stat", os.stat, os.path.dirname(executable), follow_symlinks=False)) != identity(io("anchor-parent-held-stat", os.fstat, root_fd)):
            raise Unavailable("anchor-parent-identity")
        now = time.time_ns() // 1000
        if anchor["startSeconds"] * 1_000_000 + anchor["startMicroseconds"] > anchor["boundaryMicroseconds"]:
            raise Unavailable("anchor-birth-after-boundary")
        if anchor["boundaryMicroseconds"] > now:
            raise Unavailable("anchor-boundary-after-collection")
        account = io("home-account", pwd.getpwuid, os.getuid())
        reports = directory(account.pw_dir, context="home")
        for part, context in (("Library", "library"), ("Logs", "logs")):
            reports = directory(part, reports, context=context)
        # Only the OS report container may be writable. Its held/named identity
        # and every report's private-file and exact process binding remain strict.
        reports = directory("DiagnosticReports", reports, context="diagnostic-reports", report_container=True)
        matched = []
        candidates = 0
        with managed_io("report-scan", io("report-scan-open", os.scandir, reports)) as entries:
            count = 0
            while True:
                entry = io("report-scan-next", next, entries, None)
                if entry is None:
                    break
                count += 1
                if count > 256:
                    raise Unavailable("bounds")
                if not (entry.name.startswith("package-application-check") and entry.name.endswith(".ips")):
                    continue
                candidates += 1
                if candidates > 8:
                    raise Unavailable("bounds")
                # Count only candidates admitted by the existing read bound.
                observation["candidateCount"] = candidates
                result = report(read_at(reports, entry.name, 2 * 1024 * 1024, context="report-file"), anchor, now,
                                lambda value: io("report-path-resolve", os.path.realpath, value), observation["refusalStages"])
                if result is not None:
                    matched.append(result)
        for fd, parent, name, before, context in directories:
            if identity(before) != identity(io("final-directory-" + context + "-held-stat", os.fstat, fd)):
                raise Unavailable("final-directory-" + context + "-held-identity")
            if identity(before) != identity(io("final-directory-" + context + "-named-stat", os.stat, name, dir_fd=parent, follow_symlinks=False)):
                raise Unavailable("final-directory-" + context + "-named-identity")
        if identity(executable_info) != identity(io("final-executable-held-stat", os.fstat, executable_fd)):
            raise Unavailable("final-executable-held-identity")
        if identity(executable_info) != identity(io("final-executable-named-stat", os.stat, executable, follow_symlinks=False)):
            raise Unavailable("final-executable-named-identity")
        if len(matched) != 1:
            raise Unavailable("ambiguous" if matched else "no-match")
        return matched[0]
    finally:
        for fd, context in reversed(held):
            if finish_io("final-" + context + "-close", os.close, fd) is False:
                break


if __name__ == "__main__":
    observation = {"candidateCount": 0, "refusalStages": {stage: 0 for stage in REFUSAL_STAGES}}
    try:
        # One passive observation window; the original check is never repeated.
        time.sleep(5)
        result = collect(sys.argv[1], observation)
    except Unavailable as error:
        result = {"schemaVersion": 1, "status": "unavailable", "reason": error.args[0]}
    except Exception:
        result = {"schemaVersion": 1, "status": "unavailable", "reason": "collector-error"}
    result.update(observation)
    print("WEBKIT_CRASH_DIAGNOSTIC: " + json.dumps(result, separators=(",", ":")))
PY
    then
        echo 'WEBKIT_CRASH_DIAGNOSTIC: {"schemaVersion":1,"status":"unavailable","reason":"collector-error"}' || :
    fi
    exit "$tempo_check_status"
fi
# Test keyboard routing without reading or changing the system clipboard.
swiftc Sources/AmplifierApp/LoginItemController.swift Sources/AmplifierApp/LaunchIntent.swift Checks/Login/main.swift -o "$tempo_check_dir/login-check"
"$tempo_check_dir/login-check"
swiftc Sources/AmplifierApp/EditingWindow.swift Checks/main.swift -o "$tempo_check_dir/editing-check"
"$tempo_check_dir/editing-check"
swiftc -D NATIVE_CHECK Sources/ClientCore/Services.swift Sources/ClientCore/NoticePresentation.swift Sources/ClientCore/Models.swift Sources/ClientCore/AvatarAnimation.swift Sources/AmplifierApp/SpriteView.swift Sources/AmplifierApp/LoginItemController.swift Sources/AmplifierApp/AvatarAppearance.swift Sources/AmplifierApp/TempoInteraction.swift Sources/AmplifierApp/SettingsWindow.swift Sources/AmplifierApp/TempoSurface.swift Sources/AmplifierApp/TempoBubbles.swift Sources/AmplifierApp/TempoComposer.swift Sources/AmplifierApp/EditingWindow.swift Checks/Surface/main.swift -o "$tempo_check_dir/surface-check"
"$tempo_check_dir/surface-check"
swiftc -D NATIVE_CHECK Sources/ClientCore/Models.swift Sources/ClientCore/AvatarAnimation.swift Sources/AmplifierApp/AvatarAppearance.swift Sources/AmplifierApp/SpriteView.swift Checks/Avatar/main.swift -o "$tempo_check_dir/avatar-check"
"$tempo_check_dir/avatar-check"
swift build -c release --arch arm64 --arch x86_64
companion_bin_dir=$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)
companion_app="$PWD/dist/Amplifier.app"
rm -rf "$companion_app"
python3 scripts/stage-desktop-app.py --app "$companion_app" --binaries "$companion_bin_dir" \
  --framework .build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework \
  --metadata-directory "$PWD/dist"
tempo_archs=$(lipo -archs "$companion_app/Contents/MacOS/Amplifier")
[[ " $tempo_archs " == *" arm64 "* && " $tempo_archs " == *" x86_64 "* ]] || { echo "Missing universal architecture." >&2; exit 1; }
bash sign-app.sh "$companion_app"
ditto -c -k --keepParent "$companion_app" "$PWD/dist/Amplifier-macOS.zip"
if [[ "${AMPLIFIER_REQUIRE_NOTARIZATION:-0}" == 1 ]]; then
    bash notarize-app.sh "$companion_app" "$PWD/dist/Amplifier-macOS.zip"
fi
bash scripts/package-dmg.sh
(cd dist && shasum -a 256 Amplifier-macOS.zip Amplifier-macOS.dmg > SHA256SUMS)
echo "Built: $companion_app"
echo 'Check BUILD-INFO.json and release notes for distribution qualification.'
