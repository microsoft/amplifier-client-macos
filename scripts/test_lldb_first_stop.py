"""Portable tests of the diagnostic driver's orchestration, not native LLDB."""

import contextlib
import errno
import importlib.util
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import time
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch


DRIVER_PATH = Path(__file__).resolve().parents[1] / "Checks" / "PackageApplication" / "lldb_first_stop.py"
SPEC = importlib.util.spec_from_file_location("lldb_first_stop_under_test", DRIVER_PATH)
DRIVER = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(DRIVER)


class Error:
    def __init__(self, success=True):
        self.success = success

    def Success(self):
        return self.success

    def Succeeded(self):
        return self.success


class FileSpec:
    def __init__(self, path):
        self.path = path

    def GetDirectory(self):
        return os.path.dirname(self.path)

    def GetFilename(self):
        return os.path.basename(self.path)


class Address:
    def __init__(self, module, value, valid=True):
        self.module, self.value, self.valid = module, value, valid

    def IsValid(self):
        return self.valid

    def GetModule(self):
        return self.module

    def GetFileAddress(self):
        return self.value


class Module:
    def __init__(self, path, uuid, valid=True, header=0x1000, header_valid=True):
        self.path, self.uuid, self.valid = path, uuid, valid
        self.header, self.header_valid = header, header_valid

    def IsValid(self):
        return self.valid

    def GetFileSpec(self):
        return FileSpec(self.path)

    def GetUUIDString(self):
        return self.uuid

    def GetObjectFileHeaderAddress(self):
        return Address(self, self.header, self.header_valid)


class Symbol:
    def __init__(self, module=None, name="", *, valid=True, synthetic=False, symbol_type=9):
        self.valid, self.synthetic, self.symbol_type = valid, synthetic, symbol_type
        self.start, self.end = Address(module, 0x1000), Address(module, 0x1100)
        self.GetMangledName = Mock(return_value=None)
        self.GetName = Mock(return_value=name)

    def IsValid(self):
        return self.valid

    def IsSynthetic(self):
        return self.synthetic

    def GetType(self):
        return self.symbol_type

    def GetStartAddress(self):
        return self.start

    def GetEndAddress(self):
        return self.end


class Frame:
    def __init__(self, module=None, symbol="PRIVATE_SENTINEL", source="", line=0, pc=None, static_symbol=None):
        self.module, self.symbol, self.source, self.line = module, symbol, source, line
        self.pc = pc if pc is not None else Address(module, 0x102A, module is not None)
        self.static_symbol = static_symbol if static_symbol is not None else Symbol(valid=False)

    def IsValid(self):
        return self.module is not None

    def GetModule(self):
        return self.module

    def GetFunctionName(self):
        return self.symbol

    def GetSymbol(self):
        return self.static_symbol

    def GetPCAddress(self):
        return self.pc

    def GetLineEntry(self):
        return SimpleNamespace(IsValid=lambda: bool(self.source), GetFileSpec=lambda: FileSpec(self.source),
                               GetLine=lambda: self.line)


class Thread:
    def __init__(self, reason, frames=(), valid=True):
        self.reason, self.frames, self.valid = reason, list(frames), valid
        self.frame_reads = []

    def IsValid(self):
        return self.valid

    def GetStopReason(self):
        return self.reason

    def GetFrameAtIndex(self, index):
        self.frame_reads.append(index)
        return self.frames[index] if index < len(self.frames) else Frame()


class Event:
    def __init__(self, process=None, state=None, *, event_type=1, is_process=True,
                 restarted=False, public_state=None):
        self.process, self.state = process, state
        self.event_type, self.is_process = event_type, is_process
        self.restarted, self.public_state = restarted, public_state

    def GetType(self):
        return self.event_type


class Process:
    def __init__(self, harness):
        self.harness = harness
        self.state = harness.api.eStateStopped
        self.uid, self.pid, self.valid = os.getuid(), 1234, True
        self.unique_id = 42
        self.exit_status = -1
        self.threads = [Thread(harness.api.eStopReasonException)]
        self.thread_count = None
        self.kill_count = 0
        self.kill_success = True
        self.kill_state = harness.api.eStateExited
        self.forbidden_calls = []

    def IsValid(self):
        return self.valid

    def GetProcessID(self):
        return self.pid

    def GetUniqueID(self):
        return self.unique_id

    def GetProcessInfo(self):
        return SimpleNamespace(GetUserID=lambda: self.uid)

    def GetState(self):
        return self.state

    def GetExitStatus(self):
        return self.exit_status

    def GetNumThreads(self):
        return len(self.threads) if self.thread_count is None else self.thread_count

    def GetThreadAtIndex(self, index):
        return self.threads[index]

    def GetSelectedThread(self):
        return self.threads[0]

    def Kill(self):
        self.kill_count += 1
        if self.kill_state is not None:
            self.state = self.kill_state
        return Error(self.kill_success)

    def Continue(self):
        self.forbidden_calls.append("Continue")
        raise AssertionError("Continuation is forbidden")

    def Detach(self):
        self.forbidden_calls.append("Detach")
        raise AssertionError("Detachment is forbidden")


class LaunchInfo:
    def __init__(self, harness, args):
        self.harness, self.args = harness, args
        self.files = []
        self.environment_append = self.executable_add_argument = None

    def SetExecutableFile(self, spec, add_argument):
        self.executable, self.executable_add_argument = spec, add_argument

    def SetWorkingDirectory(self, path):
        self.directory = path

    def SetEnvironmentEntries(self, entries, append):
        self.environment, self.environment_append = entries, append

    def SetLaunchFlags(self, flags):
        self.flags = flags

    def SetDetachOnError(self, value):
        self.detach = value

    def SetListener(self, listener):
        self.listener = listener

    def observed(self, name, value):
        return self.harness.launch_readback.get(name, value)

    def GetNumArguments(self):
        return self.observed("argument-count", len(self.args))

    def GetArgumentAtIndex(self, index):
        return self.args[index]

    def GetExecutableFile(self):
        return self.observed("executable", self.executable)

    def GetWorkingDirectory(self):
        return self.observed("directory", self.directory)

    def GetNumEnvironmentEntries(self):
        return self.observed("environment-count", len(self.environment))

    def GetEnvironmentEntryAtIndex(self, index):
        return self.observed("environment-entry", self.environment[index])

    def GetLaunchFlags(self):
        return self.observed("flags", self.flags)

    def GetDetachOnError(self):
        return self.observed("detach", self.detach)

    def AddOpenFileAction(self, fd, path, read, write):
        self.files.append((fd, path, read, write))
        return fd != self.harness.refused_file_action


class Harness:
    """Only the SB methods consumed by the driver; no native LLDB substitute."""

    def __init__(self):
        self.api = SimpleNamespace(eStateRunning=1, eStateStopped=2, eStateCrashed=3, eStateExited=4,
                                   eStopReasonException=5, eStopReasonSignal=6, eStopReasonBreakpoint=7,
                                   eLaunchFlagDebug=8, eSymbolTypeCode=9, SBCommandReturnObject=Error, SBFileSpec=FileSpec,
                                   SBError=Error, SBEvent=Event)
        self.api.SBProcess = SimpleNamespace(
            eBroadcastBitStateChanged=1,
            EventIsProcessEvent=lambda event: event.is_process,
            GetProcessFromEvent=lambda event: event.process,
            GetStateFromEvent=lambda event: event.state,
            GetRestartedFromEvent=lambda event: event.restarted)
        self.api.SBLaunchInfo = self.make_launch
        self.api.SBListener = self.make_listener
        self.request = {"executable": "/synthetic/package-application-check",
                        "canonicalExecutable": "/synthetic/package-application-check",
                        "uuid": "12345678-1234-1234-1234-123456789ABC", "uid": os.getuid(),
                        "workingDirectory": "/synthetic/source", "device": 1, "inode": 2,
                        "environment": {"HOME": "/synthetic/home", "USER": "synthetic",
                                        "LOGNAME": "synthetic", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"}}
        self.process = Process(self)
        self.module = Module(self.request["executable"], self.request["uuid"])
        self.target = SimpleNamespace(IsValid=lambda: self.target_valid,
                                      GetExecutable=lambda: FileSpec(self.target_path),
                                      GetModuleAtIndex=lambda index: self.module,
                                      Launch=self.launch, GetProcess=self.owned_process)
        self.target_valid, self.target_path = True, self.request["executable"]
        self.launch_calls, self.target_calls, self.fallback_calls = [], [], 0
        self.launch_error, self.launch_raises = False, False
        self.launch_readback = {}
        self.refused_file_action = None
        self.commands, self.setting_reads, self.async_calls = [], [], []
        self.bad_command, self.bad_setting = None, None
        self.setting_values = None
        self.clock, self.tick = 0, 1
        self.waits, self.wait_phases = [], []
        self.events = self.kill_events = None
        self.listener_names = []
        self.launch_info = None
        self.verify = Mock()
        self.diagnostics = None

    def GetCommandInterpreter(self):
        return SimpleNamespace(HandleCommand=self.command)

    def command(self, command, result):
        self.commands.append(command)
        result.success = self.bad_command not in command if self.bad_command else True

    def GetInstanceName(self):
        return "synthetic-debugger"

    def GetInternalVariableValue(self, name, instance):
        self.setting_reads.append((name, instance))
        values = self.setting_values if name == self.bad_setting else ["false"]
        return SimpleNamespace(GetSize=lambda: len(values), GetStringAtIndex=lambda index: values[index])

    def SetAsync(self, value):
        self.async_calls.append(value)

    def GetAsync(self):
        return self.launch_readback.get("async", self.async_calls[-1])

    def CreateTarget(self, path):
        self.target_calls.append(path)
        return self.target

    def make_launch(self, args):
        self.launch_info = LaunchInfo(self, args)
        return self.launch_info

    def make_listener(self, name):
        self.listener_names.append(name)
        return SimpleNamespace(WaitForEvent=self.wait)

    def wait(self, seconds, event):
        self.waits.append(seconds)
        self.wait_phases.append("settlement" if self.process.kill_count else "first-stop")
        self.clock += self.tick
        selected = "kill_events" if self.process.kill_count else "events"
        if getattr(self, selected) is None:
            setattr(self, selected, [self.process.state])
        events = getattr(self, selected)
        if events:
            queued = events.pop(0)
            if isinstance(queued, int):
                queued = Event(self.process, queued)
            event.__dict__.update(queued.__dict__)
            if queued.public_state is not None:
                self.process.state = queued.public_state
            elif queued.process is self.process:
                self.process.state = queued.state
            return True
        return False

    def launch(self, launch, error):
        self.launch_calls.append(launch)
        if self.launch_raises:
            raise RuntimeError("PRIVATE_SENTINEL")
        error.success = not self.launch_error
        return self.process

    def owned_process(self):
        self.fallback_calls += 1
        return self.process

    def run(self):
        return DRIVER.execute(self, self.api, self.request, self.verify,
                              monotonic=lambda: self.clock, diagnostics=self.diagnostics)


class ResultAssertions:
    def assert_result_shape(self, result):
        self.assertEqual(set(result), {
            "schemaVersion", "status", "reason", "launchCount", "firstStop", "frames", "inferior", "failures",
        })
        self.assertEqual(result["schemaVersion"], 1)
        self.assertIs(type(result["schemaVersion"]), int)
        self.assertIn(result["status"], {"unavailable", "first-stop", "exited", "timeout"})
        self.assertIn(result["reason"], {"none", "settings", "request", "identity", "launch", "bounds", "stop", "driver"})
        self.assertIn(result["firstStop"], {"none", "exception", "signal", "breakpoint", "other"})
        self.assertIn(result["launchCount"], {0, 1})
        self.assertIs(type(result["launchCount"]), int)
        failures = result["failures"]
        self.assertIs(type(failures), list)
        self.assertLessEqual(len(failures), 3)
        self.assertEqual(len({item["phase"] for item in failures}), len(failures))
        for item in failures:
            self.assertEqual(set(item), {"phase", "site", "category"})
            self.assertIn(item["phase"], {"observation", "projection", "settlement"})
            self.assertIn(item["site"], DRIVER.FAILURE_SITES)
            self.assertIn(item["category"], {"missingAPI", "type", "OS-missing", "OS-refusal", "other"})
        self.assertLessEqual(len(result["frames"]), 24)
        for frame in result["frames"]:
            self.assertEqual(set(frame), {"index", "image", "symbol", "staticSymbol", "source", "line", "uuid", "imageOffset"})
            self.assertIn(frame["image"], {"check", "other", "webkit", "javascriptcore", "corefoundation",
                                           "appkit", "foundation", "kernel", "pthread", "dispatch", "objc",
                                           "swift-concurrency", "swift-core", "dyld"})
            self.assertIn(frame["symbol"], {"other", "main-run-loop", "assertion", "abort", "signal",
                                            "dispatch", "run-loop", "app-loop"})
            self.assertIs(type(frame["index"]), int)
            self.assertIn(frame["index"], range(24))
            self.assertIn(frame["source"], {"none", "check"})
            self.assertIs(type(frame["line"]), int)
            self.assertGreaterEqual(frame["line"], 0)
            self.assertLessEqual(frame["line"], 1_000_000)
            if frame["uuid"] is None:
                self.assertIsNone(frame["imageOffset"])
            else:
                self.assertRegex(frame["uuid"], r"^[0-9A-F]{8}(?:-[0-9A-F]{4}){3}-[0-9A-F]{12}$")
                self.assertIs(type(frame["imageOffset"]), int)
                self.assertGreaterEqual(frame["imageOffset"], 0)
                self.assertLessEqual(frame["imageOffset"], 1 << 40)
            if frame["image"] == "other":
                self.assertIsNone(frame["uuid"])
                self.assertIsNone(frame["imageOffset"])
            if frame["staticSymbol"] is not None:
                self.assertIs(type(frame["staticSymbol"]), str)
                self.assertNotIn(frame["image"], {"check", "other"})
                self.assertIsNotNone(frame["uuid"])
                self.assertLessEqual(len(frame["staticSymbol"]), 256)
                self.assertRegex(frame["staticSymbol"],
                                 r"^(?:[A-Za-z_$][A-Za-z_0-9$]*|[A-Za-z_][A-Za-z_0-9]*(?:::~?[A-Za-z_][A-Za-z_0-9]*)*)$")
        inferior = result["inferior"]
        self.assertEqual(set(inferior), {"state", "exitStatus", "termination", "settled"})
        self.assertIn(inferior["state"], {"not-launched", "running", "stopped", "crashed", "exited", "unknown"})
        self.assertIn(inferior["termination"], {"none", "requested", "confirmed", "unconfirmed"})
        self.assertIs(type(inferior["settled"]), bool)
        if inferior["termination"] == "confirmed":
            self.assertEqual(inferior["state"], "exited")
            self.assertTrue(inferior["settled"])
        if inferior["state"] != "exited":
            self.assertIsNone(inferior["exitStatus"])
        if inferior["exitStatus"] is not None:
            self.assertIs(type(inferior["exitStatus"]), int)
            self.assertGreaterEqual(inferior["exitStatus"], -1)
            self.assertLessEqual(inferior["exitStatus"], 255)
        encoded = json.dumps(result)
        self.assertNotIn("PRIVATE_SENTINEL", encoded)
        self.assertNotIn("/synthetic/", encoded)


class DriverTests(ResultAssertions, unittest.TestCase):
    def run_case(self, harness):
        stdout, stderr = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            result = harness.run()
        self.assertEqual((stdout.getvalue(), stderr.getvalue()), ("", ""))
        self.assert_result_shape(result)
        self.assertLessEqual(len(harness.launch_calls), 1)
        self.assertLessEqual(harness.process.kill_count, 1)
        self.assertEqual(harness.process.forbidden_calls, [])
        self.assertTrue(all(seconds == 1 for seconds in harness.waits))
        return result

    def assert_not_launched(self, harness, result, reason):
        self.assertEqual((result["status"], result["reason"], result["launchCount"]), ("unavailable", reason, 0))
        self.assertEqual(result["inferior"], {"state": "not-launched", "exitStatus": None,
                                              "termination": "none", "settled": True})
        self.assertEqual(harness.launch_calls, [])
        self.assertEqual(harness.process.kill_count, 0)

    def test_single_cold_launch_has_closed_environment_and_no_continuation(self):
        h = Harness()
        result = self.run_case(h)
        self.assertEqual((result["status"], result["firstStop"]), ("first-stop", "exception"))
        self.assertEqual(h.commands, ["settings set " + key + " false" for key, _ in DRIVER.SETTINGS])
        self.assertEqual(len(h.setting_reads), 6)
        self.assertEqual(h.async_calls, [True])
        self.assertEqual(h.target_calls, [h.request["executable"]])
        self.assertEqual(h.launch_info.args, [h.request["executable"], DRIVER.MODE])
        self.assertFalse(h.launch_info.environment_append)
        self.assertFalse(h.launch_info.executable_add_argument)
        self.assertEqual(set(h.launch_info.environment), {key + "=" + value for key, value in h.request["environment"].items()})
        self.assertEqual(h.launch_info.files, [(0, "/dev/null", True, False),
                                              (1, "/dev/null", False, True), (2, "/dev/null", False, True)])
        h.verify.assert_called_once_with(h.process)
        self.assertEqual(result["inferior"]["termination"], "confirmed")
        self.assertTrue(result["inferior"]["settled"])

    def test_every_setting_must_be_set_and_read_back_before_launch(self):
        for name, _ in DRIVER.SETTINGS:
            for failure in ("command", "readback"):
                with self.subTest(setting=name, failure=failure):
                    h = Harness()
                    if failure == "command":
                        h.bad_command = name
                    else:
                        h.bad_setting, h.setting_values = name, ["true"]
                    self.assert_not_launched(h, self.run_case(h), "settings")
                    self.assertEqual(h.target_calls, [])

    def test_ambiguous_setting_values_refused(self):
        for values in ([], ["false", "false"], ["PRIVATE_SENTINEL"]):
            with self.subTest(values=values):
                h = Harness()
                h.bad_setting, h.setting_values = DRIVER.SETTINGS[0][0], values
                self.assert_not_launched(h, self.run_case(h), "settings")

    def test_environment_refused_before_debugger_commands(self):
        for mutation in (lambda env: env.update(EXTRA="PRIVATE_SENTINEL"),
                         lambda env: env.pop("HOME"), lambda env: env.update(PATH="/private/bin"),
                         lambda env: env.update(USER=""), lambda env: env.update(HOME="bad\0home"),
                         lambda env: env.update(LOGNAME=7)):
            with self.subTest(mutation=mutation):
                h = Harness()
                mutation(h.request["environment"])
                self.assert_not_launched(h, self.run_case(h), "request")
                self.assertEqual(h.commands, [])

    def test_request_and_target_identity_refused_before_launch(self):
        for mutation in (lambda h: h.request.update(uid=os.getuid() + 1),
                         lambda h: setattr(h, "target_valid", False),
                         lambda h: setattr(h, "target_path", "/synthetic/other"),
                         lambda h: setattr(h.module, "valid", False),
                         lambda h: setattr(h.module, "uuid", "22345678-1234-1234-1234-123456789ABC")):
            with self.subTest(mutation=mutation):
                h = Harness()
                mutation(h)
                self.assert_not_launched(h, self.run_case(h), "identity")

    def test_launch_configuration_readback_and_output_actions_refused(self):
        values = {"async": False, "argument-count": 3, "executable": FileSpec("/synthetic/other"),
                  "directory": "/synthetic/other", "environment-count": 5,
                  "environment-entry": "PRIVATE_SENTINEL", "flags": 0, "detach": True}
        for key, value in values.items():
            with self.subTest(field=key):
                h = Harness()
                h.launch_readback[key] = value
                self.assert_not_launched(h, self.run_case(h), "settings")
        for fd in range(3):
            with self.subTest(file_action=fd):
                h = Harness()
                h.refused_file_action = fd
                self.assert_not_launched(h, self.run_case(h), "settings")

    def test_first_stop_requires_anchor_before_projecting_frames(self):
        h = Harness()
        h.verify.side_effect = DRIVER.Refused("identity")
        with patch.object(DRIVER, "project_frames", wraps=DRIVER.project_frames) as projection:
            result = self.run_case(h)
        projection.assert_not_called()
        h.verify.assert_called_once_with(h.process)
        self.assertEqual((result["status"], result["reason"], result["frames"]), ("unavailable", "identity", []))
        self.assertEqual(result["inferior"]["termination"], "confirmed")

    def test_frame_projection_discards_private_names_paths_and_unbounded_lines(self):
        h = Harness()
        source = h.request["workingDirectory"] + "/Checks/PackageApplication/main.swift"
        own = Module(h.request["executable"], h.request["uuid"])
        system = Module("/System/Library/Frameworks/WebKit.framework/Versions/A/WebKit", h.request["uuid"])
        foreign = Module("/synthetic/PRIVATE_SENTINEL", h.request["uuid"])
        wrong_uuid = Module(h.request["executable"], "22345678-1234-1234-1234-123456789ABC")
        h.process.threads[0].frames = [Frame(own, "WTF::RunLoop::main()", source, 123),
                                       Frame(system, source=source, line=123), Frame(foreign),
                                       Frame(own, source=source, line=1_000_001),
                                       Frame(wrong_uuid, source=source, line=123)]
        result = self.run_case(h)
        self.assertEqual(result["frames"][0], {"index": 0, "image": "check", "symbol": "main-run-loop", "staticSymbol": None,
                                                "source": "check", "line": 123, "uuid": h.request["uuid"], "imageOffset": 42})
        self.assertEqual([item["image"] for item in result["frames"]], ["check", "webkit", "other", "check", "other"])
        self.assertTrue(all(item["source"] == "none" and item["line"] == 0 for item in result["frames"][1:]))

    def test_trusted_frame_address_projects_only_uuid_and_relative_offset(self):
        h = Harness()
        system_uuid = "22345678-1234-1234-1234-123456789ABC"
        system = Module("/System/Library/Frameworks/WebKit.framework/Versions/A/WebKit", system_uuid.lower(), header=0x7000000000)
        h.process.threads[0].frames = [Frame(h.module), Frame(system, pc=Address(system, 0x7000000100))]
        result = self.run_case(h)
        self.assertEqual(result["status"], "first-stop")
        self.assertEqual([(frame["image"], frame["uuid"], frame["imageOffset"]) for frame in result["frames"]],
                         [("check", h.request["uuid"], 42), ("webkit", system_uuid, 256)])

    def test_unknown_or_mismatched_pc_module_emits_no_uuid_or_offset(self):
        h = Harness()
        foreign = Module("/synthetic/PRIVATE_SENTINEL", h.request["uuid"])
        different_uuid = Module(h.request["executable"], "22345678-1234-1234-1234-123456789ABC")
        invalid = Module(h.request["executable"], h.request["uuid"], valid=False)
        h.process.threads[0].frames = [Frame(foreign), Frame(h.module, pc=Address(foreign, 0x102A)),
                                       Frame(h.module, pc=Address(different_uuid, 0x102A)),
                                       Frame(h.module, pc=Address(invalid, 0x102A))]
        result = self.run_case(h)
        self.assertEqual(result["status"], "first-stop")
        self.assertTrue(all(frame["uuid"] is None and frame["imageOffset"] is None for frame in result["frames"]))

    def test_frame_address_validity_and_offset_bounds(self):
        cases = [("invalid-pc", 0x102A, 0x1000, False, True, None),
                 ("invalid-header", 0x102A, 0x1000, True, False, None),
                 ("negative-offset", 0x0FFF, 0x1000, True, True, None),
                 ("too-large-offset", 0x1000 + (1 << 40) + 1, 0x1000, True, True, None),
                 ("boolean-pc", True, 0, True, True, None),
                 ("boolean-header", 42, False, True, True, None),
                 ("zero-offset", 0x1000, 0x1000, True, True, 0),
                 ("maximum-offset", 0x1000 + (1 << 40), 0x1000, True, True, 1 << 40)]
        for name, pc, header, pc_valid, header_valid, expected in cases:
            with self.subTest(case=name):
                h = Harness()
                h.module.header, h.module.header_valid = header, header_valid
                h.process.threads[0].frames = [Frame(h.module, pc=Address(h.module, pc, pc_valid))]
                result = self.run_case(h)
                self.assertEqual(result["status"], "first-stop")
                frame = result["frames"][0]
                self.assertEqual(frame["imageOffset"], expected)
                self.assertEqual(frame["uuid"], h.request["uuid"] if expected is not None else None)

    def test_frame_and_thread_bounds(self):
        h = Harness()
        thread = h.process.threads[0]
        thread.frames = [Frame(h.module)] * 100
        result = self.run_case(h)
        self.assertEqual(len(result["frames"]), 24)
        self.assertEqual(thread.frame_reads, list(range(24)))
        for count in (0, 257, True):
            with self.subTest(thread_count=count):
                h = Harness()
                h.process.thread_count = count
                result = self.run_case(h)
                self.assertEqual((result["status"], result["reason"]), ("unavailable", "bounds"))

    def test_faulting_thread_is_unambiguous_and_first_stop_is_not_continued(self):
        for reason, expected in ((5, "exception"), (6, "signal"), (7, "breakpoint"), (99, "other")):
            with self.subTest(reason=reason):
                h = Harness()
                h.process.threads = [Thread(reason)]
                self.assertEqual(self.run_case(h)["firstStop"], expected)
        h = Harness()
        h.process.threads = [Thread(h.api.eStopReasonSignal), Thread(h.api.eStopReasonException)]
        self.assertEqual(self.run_case(h)["reason"], "stop")

    def test_natural_target_exit_zero_is_diagnostic_not_success(self):
        for immediate in (False, True):
            with self.subTest(immediate=immediate):
                h = Harness()
                h.process.state = h.api.eStateExited if immediate else h.api.eStateRunning
                h.process.exit_status = 0
                h.events = [h.api.eStateExited]
                result = self.run_case(h)
                self.assertEqual((result["status"], result["firstStop"], result["frames"]), ("exited", "none", []))
                self.assertEqual(result["inferior"], {"state": "exited", "exitStatus": 0, "termination": "none", "settled": True})
                self.assertNotIn("success", result)
                self.assertEqual(h.process.kill_count, 0)
                self.assertEqual(h.wait_phases, ["first-stop"])
                h.verify.assert_not_called()

    def test_running_target_stops_once_and_kill_settlement_is_separate(self):
        h = Harness()
        h.process.state = h.api.eStateRunning
        h.events = [h.api.eStateStopped]
        h.process.kill_state = None
        h.kill_events = [h.api.eStateExited]
        result = self.run_case(h)
        self.assertEqual(result["status"], "first-stop")
        self.assertEqual(result["inferior"]["termination"], "confirmed")
        self.assertEqual(h.waits, [1, 1])
        self.assertEqual(h.process.kill_count, 1)

    def test_unconfirmed_kill_does_not_claim_settled(self):
        h = Harness()
        h.process.kill_state, h.process.kill_success = None, False
        result = self.run_case(h)
        self.assertEqual(result["status"], "first-stop")
        self.assertEqual(result["inferior"], {"state": "stopped", "exitStatus": None,
                                              "termination": "unconfirmed", "settled": False})
        self.assertLessEqual(h.wait_phases.count("settlement"), 5)

    def test_timeout_and_settlement_have_wait_count_bounds_even_without_clock_progress(self):
        for tick in (0, 1):
            with self.subTest(clock_tick=tick):
                h = Harness()
                h.tick = tick
                h.process.state, h.process.kill_state = h.api.eStateRunning, None
                result = self.run_case(h)
                self.assertEqual(result["status"], "timeout")
                self.assertFalse(result["inferior"]["settled"])
                self.assertLessEqual(len(h.waits), 65)
                self.assertLessEqual(h.wait_phases.count("first-stop"), 60)
                self.assertLessEqual(h.wait_phases.count("settlement"), 5)
                self.assertEqual(h.process.kill_count, 1)

    def test_failed_or_interrupted_launch_settles_only_its_own_target(self):
        for interrupted in (False, True):
            with self.subTest(interrupted=interrupted):
                h = Harness()
                h.launch_error, h.launch_raises = not interrupted, interrupted
                result = self.run_case(h)
                self.assertEqual((result["status"], result["reason"]), ("unavailable", "driver" if interrupted else "launch"))
                self.assertEqual(len(h.launch_calls), 1)
                self.assertEqual(h.fallback_calls, int(interrupted))
                self.assertEqual(result["inferior"]["termination"], "confirmed")

    def test_process_identity_refusal_still_settles_launched_target(self):
        for field, value in (("pid", 1), ("uid", os.getuid() + 1)):
            with self.subTest(field=field):
                h = Harness()
                setattr(h.process, field, value)
                result = self.run_case(h)
                self.assertEqual(result["reason"], "identity")
                self.assertEqual(h.process.kill_count, 1)
                h.verify.assert_not_called()


class StaticSymbolTests(ResultAssertions, unittest.TestCase):
    run_case = DriverTests.run_case

    def system_module(self, h):
        return Module("/System/Library/Frameworks/WebKit.framework/Versions/A/WebKit", h.request["uuid"])

    def test_name_grammar_discards_only_safe_signatures_and_bounds_both_lengths(self):
        maximum_name = "safe_" + "n" * 251
        for value, expected in (("abort", "abort"), ("_dispatch_main", "_dispatch_main"),
                                ("WTF::RunLoop::main()", "WTF::RunLoop::main"),
                                ("WTF::Function::call(int, void const*) const", "WTF::Function::call"),
                                ("Type::~Type()", "Type::~Type"), (maximum_name, maximum_name),
                                ("Safe(" + "T" * 506 + ")", "Safe")):
            with self.subTest(value=value):
                self.assertEqual(DRIVER.static_symbol_name(value), expected)
        rejected = (None, 7, "", "safe_" + "n" * 252, "Safe(" + "T" * 507 + ")",
                    "Safe(/synthetic/PRIVATE_SENTINEL)", "Safe(C:\\PRIVATE_SENTINEL)",
                    "Safe(\n)", "Safe(\t)", "Safe(\0)", 'Safe("PRIVATE_SENTINEL")',
                    "Safe('PRIVATE_SENTINEL')", "Safe(é)", "Safe(0x1234)", "Safe(0XABCD)",
                    "Namespace::deadbeef", "Safe(deadbeef)", "Namespace::abcdefABCDEF",
                    "Vector<int>::run()", "Namespace::operator()()", "operator new(unsigned long)",
                    "-[Class selector:]", "Safe() PRIVATE_SENTINEL")
        for value in rejected:
            with self.subTest(value=value):
                self.assertIsNone(DRIVER.static_symbol_name(value))

    def test_static_name_is_bound_metadata_not_function_display_text(self):
        h = Harness()
        module = self.system_module(h)
        symbol = Symbol(module, "WTF::RunLoop::main(int)")
        symbol.start.value, symbol.end.value = 0x102A, 0x102B
        h.process.threads[0].frames = [Frame(module, symbol="abort", static_symbol=symbol)]
        result = self.run_case(h)
        frame = result["frames"][0]
        self.assertEqual((frame["symbol"], frame["staticSymbol"], frame["uuid"], frame["imageOffset"]),
                         ("abort", "WTF::RunLoop::main", h.request["uuid"], 42))
        symbol.GetMangledName.assert_called_once_with()
        symbol.GetName.assert_called_once_with()
        self.assertEqual(result["failures"], [])

    def test_verified_mangled_names_take_precedence_without_unsafe_fallback(self):
        template = "_ZN3WTF6VectorIiE4growEv"
        closure = "_ZZN7Example3runEvENK3$_0clEv"
        maximum = "_Z" + "n" * 254
        cases = ((template, template), (closure, closure), (maximum, maximum),
                 (False, None), (0, None), (b"", None),
                 (maximum + "n", None), ("_Z0x1234", None), ("_Z_deadbeef", None),
                 ("_Zname()", None), ("/synthetic/PRIVATE_SENTINEL", None))
        for mangled, expected in cases:
            with self.subTest(mangled=mangled):
                h = Harness()
                module = self.system_module(h)
                symbol = Symbol(module)
                symbol.GetMangledName.return_value = mangled
                symbol.GetName.side_effect = AssertionError("Fallback must not be read")
                h.process.threads[0].frames = [Frame(module, static_symbol=symbol)]
                result = self.run_case(h)
                self.assertEqual(result["frames"][0]["staticSymbol"], expected)
                symbol.GetMangledName.assert_called_once_with()
                symbol.GetName.assert_not_called()
                self.assertEqual(result["failures"], [])

    def test_empty_mangled_name_allows_fallback_but_missing_api_stays_null(self):
        for missing_api in (False, True):
            with self.subTest(missing_api=missing_api):
                h = Harness()
                module = self.system_module(h)
                symbol = Symbol(module, "WTF::RunLoop::main()")
                symbol.GetMangledName.return_value = ""
                if missing_api:
                    symbol.GetMangledName.side_effect = AttributeError("PRIVATE_SENTINEL")
                h.process.threads[0].frames = [Frame(module, static_symbol=symbol)]
                result = self.run_case(h)
                self.assertEqual(result["frames"][0]["staticSymbol"], None if missing_api else "WTF::RunLoop::main")
                if missing_api:
                    symbol.GetName.assert_not_called()
                    self.assertEqual(result["failures"], [{"phase": "projection", "site": "frame-static-symbol", "category": "missingAPI"}])
                else:
                    symbol.GetName.assert_called_once_with()
                    self.assertEqual(result["failures"], [])

    def test_untrusted_or_unbound_frames_never_read_static_symbols(self):
        h = Harness()
        system = self.system_module(h)
        foreign = Module("/synthetic/PRIVATE_SENTINEL", h.request["uuid"])
        frames = [Frame(h.module), Frame(foreign), Frame(system, pc=Address(foreign, 0x102A))]
        for frame in frames:
            frame.GetSymbol = Mock(side_effect=AssertionError("Static metadata must not be read"))
        h.process.threads[0].frames = frames
        result = self.run_case(h)
        self.assertTrue(all(frame["staticSymbol"] is None for frame in result["frames"]))
        for frame in frames:
            frame.GetSymbol.assert_not_called()
        self.assertEqual(result["failures"], [])


    def test_symbol_kind_range_and_module_identity_are_checked_before_name(self):
        cases = ("invalid", "synthetic", "non-code", "invalid-start", "invalid-end",
                 "before-start", "at-end", "wrong-start-path", "wrong-end-uuid")
        for case in cases:
            with self.subTest(case=case):
                h = Harness()
                module = self.system_module(h)
                symbol = Symbol(module, "PRIVATE_SENTINEL")
                if case == "invalid":
                    symbol.valid = False
                elif case == "synthetic":
                    symbol.synthetic = True
                elif case == "non-code":
                    symbol.symbol_type = 0
                elif case == "invalid-start":
                    symbol.start.valid = False
                elif case == "invalid-end":
                    symbol.end.valid = False
                elif case == "before-start":
                    symbol.start.value = 0x102B
                elif case == "at-end":
                    symbol.end.value = 0x102A
                elif case == "wrong-start-path":
                    symbol.start.module = Module("/synthetic/PRIVATE_SENTINEL", module.uuid)
                else:
                    symbol.end.module = Module(module.path, "22345678-1234-1234-1234-123456789ABC")
                h.process.threads[0].frames = [Frame(module, static_symbol=symbol)]
                result = self.run_case(h)
                self.assertEqual(result["status"], "first-stop")
                self.assertIsNone(result["frames"][0]["staticSymbol"])
                symbol.GetMangledName.assert_not_called()
                symbol.GetName.assert_not_called()

    def test_optional_static_api_failures_use_one_closed_projection_site(self):
        h = Harness()
        module = self.system_module(h)
        missing = Frame(module)
        missing.GetSymbol = Mock(side_effect=AttributeError("PRIVATE_SENTINEL"))
        symbol = Symbol(module, "PRIVATE_SENTINEL")
        symbol.GetEndAddress = Mock(side_effect=TypeError("PRIVATE_SENTINEL"))
        h.process.threads[0].frames = [missing, Frame(module, static_symbol=symbol)]
        result = self.run_case(h)
        self.assertEqual(result["status"], "first-stop")
        self.assertTrue(all(frame["staticSymbol"] is None for frame in result["frames"]))
        self.assertEqual(result["failures"], [{"phase": "projection", "site": "frame-static-symbol", "category": "missingAPI"}])
        symbol.GetName.assert_not_called()

    def test_private_static_name_is_rejected_without_changing_display_category(self):
        h = Harness()
        module = self.system_module(h)
        symbol = Symbol(module, "Safe(/synthetic/PRIVATE_SENTINEL)")
        h.process.threads[0].frames = [Frame(module, symbol="abort", static_symbol=symbol)]
        result = self.run_case(h)
        self.assertEqual((result["frames"][0]["symbol"], result["frames"][0]["staticSymbol"]), ("abort", None))
        symbol.GetName.assert_called_once_with()

    def test_twenty_four_maximum_safe_names_fit_private_result_bound(self):
        h = Harness()
        module = self.system_module(h)
        name = "safe_" + "n" * 251
        symbols = [Symbol(module, name) for _ in range(30)]
        h.process.threads[0].frames = [Frame(module, static_symbol=symbol) for symbol in symbols]
        result = self.run_case(h)
        self.assertEqual(len(result["frames"]), 24)
        self.assertTrue(all(frame["staticSymbol"] == name for frame in result["frames"]))
        encoded = (json.dumps(result, separators=(",", ":"), allow_nan=False) + "\n").encode()
        self.assertLessEqual(len(encoded), 16_384)
        for symbol in symbols[:24]:
            symbol.GetName.assert_called_once_with()
        for symbol in symbols[24:]:
            symbol.GetName.assert_not_called()


class EventOrderingTests(ResultAssertions, unittest.TestCase):
    run_case = DriverTests.run_case

    def test_only_owned_state_events_trigger_anchor_and_projection(self):
        h = Harness()
        h.process.GetState = Mock(wraps=h.process.GetState)
        h.events = [Event(is_process=False), Event(h.process, h.api.eStateStopped, event_type=2),
                    Event(h.process, h.api.eStateRunning, public_state=h.api.eStateStopped),
                    Event(h.process, h.api.eStateStopped)]
        h.verify.side_effect = lambda process: self.assertEqual(
            (process, len(h.waits), h.process.GetState.call_count), (h.process, 4, 0))
        with patch.object(DRIVER, "project_frames", wraps=DRIVER.project_frames) as projection:
            result = self.run_case(h)
        self.assertEqual(result["status"], "first-stop")
        self.assertEqual(h.wait_phases.count("first-stop"), 4)
        h.verify.assert_called_once_with(h.process)
        projection.assert_called_once()
        self.assertEqual(result["failures"], [])

    def test_stale_stopped_state_without_events_times_out_without_projection(self):
        for tick in (0, 1):
            with self.subTest(clock_tick=tick):
                h = Harness()
                h.tick, h.events = tick, []
                with patch.object(DRIVER, "project_frames", wraps=DRIVER.project_frames) as projection:
                    result = self.run_case(h)
                self.assertEqual(result["status"], "timeout")
                self.assertEqual(h.wait_phases.count("first-stop"), 60)
                self.assertLessEqual(h.wait_phases.count("settlement"), 5)
                h.verify.assert_not_called()
                projection.assert_not_called()


    def test_foreign_or_invalid_process_events_are_identity_refusals(self):
        for phase in ("observation", "settlement"):
            for mismatch in ("unique", "pid", "zero-unique", "invalid"):
                with self.subTest(phase=phase, mismatch=mismatch):
                    h = Harness()
                    owner = Process(h)
                    if mismatch == "unique":
                        owner.unique_id += 1
                    elif mismatch == "pid":
                        owner.pid += 1
                    elif mismatch == "zero-unique":
                        owner.unique_id = 0
                        if phase == "observation":
                            h.process.unique_id = 0
                    else:
                        owner.valid = False
                    event = Event(owner, h.api.eStateStopped if phase == "observation" else h.api.eStateExited)
                    if phase == "observation":
                        h.events = [event]
                    else:
                        h.kill_events = [event]
                    result = self.run_case(h)
                    self.assertEqual(result["status"], "unavailable" if phase == "observation" else "first-stop")
                    if phase == "observation":
                        self.assertEqual(result["reason"], "identity")
                        h.verify.assert_not_called()
                    else:
                        self.assertFalse(result["inferior"]["settled"])
                        self.assertEqual(result["inferior"]["termination"], "unconfirmed")
                    self.assertEqual(result["failures"][0], {
                        "phase": phase, "site": "event-process-valid" if mismatch == "invalid" else "event-identity",
                        "category": "other"})

    def test_restarted_stop_is_skipped_and_matching_process_wrapper_is_accepted(self):
        h = Harness()
        owner = Process(h)
        h.events = [Event(owner, h.api.eStateStopped, restarted=True),
                    Event(owner, h.api.eStateRunning), Event(owner, h.api.eStateCrashed)]
        h.verify.side_effect = lambda process: self.assertEqual((process, len(h.waits)), (h.process, 3))
        result = self.run_case(h)
        self.assertEqual((result["status"], result["firstStop"]), ("first-stop", "exception"))
        self.assertEqual(h.wait_phases.count("first-stop"), 3)
        h.verify.assert_called_once_with(h.process)
        self.assertEqual(result["failures"], [])

    def test_one_final_state_determines_all_inferior_fields_without_replaying_kill(self):
        cases = (("stop", "exited", True, True), ("stop", "running", True, True),
                 ("stop", "unknown", True, True), ("stop", "exited", True, False),
                 ("exit", "running", True, True), ("exit", "running", False, True),
                 ("exit", "unknown", False, True), ("exit", "exited", False, True))
        for observed, final, attempted, kill_success in cases:
            with self.subTest(observed=observed, final=final, attempted=attempted, kill_success=kill_success):
                h = Harness()
                state = {"exited": h.api.eStateExited, "running": h.api.eStateRunning, "unknown": 99}[final]
                h.events = [Event(h.process, h.api.eStateStopped if observed == "stop" else h.api.eStateExited)]
                h.kill_events = [Event(h.process, h.api.eStateRunning), Event(h.process, h.api.eStateExited)]
                h.process.GetState = Mock(side_effect=[h.api.eStateStopped if attempted else h.api.eStateExited,
                                                       state, AssertionError("Unexpected extra state read")])
                h.process.kill_success, h.process.exit_status = kill_success, 0
                result = self.run_case(h)
                self.assertEqual(result["status"], "first-stop" if observed == "stop" else "exited")
                termination = "unconfirmed"
                if final == "exited":
                    termination = ("confirmed" if kill_success else "unconfirmed") if attempted else "none"
                self.assertEqual(result["inferior"], {"state": final, "exitStatus": 0 if final == "exited" else None,
                                                     "settled": final == "exited", "termination": termination})
                self.assertEqual(h.process.GetState.call_count, 2)
                self.assertEqual(h.process.kill_count, int(attempted))
                self.assertEqual(h.wait_phases.count("settlement"), 2 if attempted else 0)
                self.assertEqual(result["failures"], [])


class FailureDiagnosticsTests(ResultAssertions, unittest.TestCase):
    run_case = DriverTests.run_case

    def assert_failures(self, result, *expected):
        self.assertEqual(result["failures"], [dict(zip(("phase", "site", "category"), item))
                                              for item in expected])

    def test_categories_are_closed_and_original_error_is_rethrown(self):
        errors = [(AttributeError("PRIVATE_SENTINEL"), "missingAPI"),
                  (NotImplementedError("PRIVATE_SENTINEL"), "missingAPI"),
                  (TypeError("PRIVATE_SENTINEL"), "type"),
                  *[(OSError(code, "PRIVATE_SENTINEL", "/synthetic/private"), "OS-missing")
                    for code in (errno.ENOENT, errno.ENOTDIR, errno.ESRCH)],
                  *[(OSError(code, "PRIVATE_SENTINEL", "/synthetic/private"), "OS-refusal")
                    for code in (errno.EACCES, errno.EPERM)],
                  (OSError(errno.EIO, "PRIVATE_SENTINEL", "/synthetic/private"), "other"),
                  (RuntimeError("PRIVATE_SENTINEL"), "other")]
        for error, category in errors:
            with self.subTest(error=type(error).__name__, category=category):
                trace = DRIVER.FailureTrace()
                with self.assertRaises(type(error)) as raised:
                    trace.call("observation", "anchor-open", Mock(side_effect=error))
                self.assertIs(raised.exception, error)
                result = {**DRIVER.initial_result(), "failures": trace.records}
                self.assert_result_shape(result)
                self.assert_failures(result, ("observation", "anchor-open", category))

    def test_first_failure_per_phase_is_bounded_and_unknown_sites_are_refused(self):
        trace = DRIVER.FailureTrace()
        expected = [("observation", "identity-callback", "type"), ("projection", "frame-pc", "type"),
                    ("settlement", "settle-kill", "type")]
        for phase, site, _ in expected:
            trace.note(phase, TypeError("PRIVATE_SENTINEL"), site)
            trace.note(phase, AttributeError("PRIVATE_SENTINEL"), "driver-body")
        trace.note("PRIVATE_SENTINEL", RuntimeError(), "frame-pc")
        trace.note("projection", RuntimeError(), "PRIVATE_SENTINEL")
        result = {**DRIVER.initial_result(), "failures": trace.records}
        self.assert_result_shape(result)
        self.assert_failures(result, *expected)
        self.assertEqual(DRIVER.FailureTrace().records, [])
        for phase, site in (("observation", "PRIVATE_SENTINEL"), ("PRIVATE_SENTINEL", "frame-pc")):
            operation = Mock()
            with self.assertRaises(DRIVER.Refused):
                trace.call(phase, site, operation)
            operation.assert_not_called()
        self.assert_failures(result, *expected)

    def test_projection_body_error_does_not_reuse_identity_callback_site(self):
        h = Harness()
        with patch.object(DRIVER, "project_frames", side_effect=RuntimeError("PRIVATE_SENTINEL")):
            result = self.run_case(h)
        h.verify.assert_called_once_with(h.process)
        self.assertEqual((result["status"], result["reason"], result["frames"]), ("unavailable", "driver", []))
        self.assertTrue(result["inferior"]["settled"])
        self.assert_failures(result, ("observation", "projection-body", "other"))

    def test_optional_failures_keep_null_coordinates_and_first_projection_record(self):
        h = Harness()
        frames = [Frame(h.module), Frame(h.module)]
        frames[0].GetPCAddress = Mock(side_effect=AttributeError("PRIVATE_SENTINEL"))
        frames[1].GetPCAddress = Mock(side_effect=TypeError("PRIVATE_SENTINEL"))
        h.process.threads[0].frames = frames
        result = self.run_case(h)
        self.assertEqual(result["status"], "first-stop")
        self.assertEqual([(frame["uuid"], frame["imageOffset"]) for frame in result["frames"]],
                         [(None, None), (None, None)])
        self.assertTrue(result["inferior"]["settled"])
        self.assert_failures(result, ("projection", "frame-pc", "missingAPI"))

    def test_optional_fatal_and_settlement_failures_keep_independent_first_sites(self):
        for method, site in (("GetFunctionName", "frame-symbol"), ("GetLineEntry", "frame-line-entry")):
            for kill_failure in (False, True):
                with self.subTest(method=method, kill_failure=kill_failure):
                    h = Harness()
                    frame = Frame(h.module)
                    frame.GetPCAddress = Mock(side_effect=AttributeError("PRIVATE_SENTINEL"))
                    setattr(frame, method, Mock(side_effect=TypeError("PRIVATE_SENTINEL")))
                    h.process.threads[0].frames = [frame]
                    if kill_failure:
                        h.process.Kill = Mock(side_effect=OSError(errno.EACCES, "PRIVATE_SENTINEL"))
                    result = self.run_case(h)
                    self.assertEqual((result["status"], result["reason"], result["frames"]),
                                     ("unavailable", "driver", []))
                    expected = [("projection", "frame-pc", "missingAPI"), ("observation", site, "type")]
                    if kill_failure:
                        expected.append(("settlement", "settle-kill", "OS-refusal"))
                        h.process.Kill.assert_called_once_with()
                    self.assertEqual(result["inferior"]["settled"], not kill_failure)
                    self.assert_failures(result, *expected)

    def test_settlement_mapping_failure_does_not_erase_first_stop(self):
        h = Harness()
        with patch.object(DRIVER, "state_name", side_effect=AttributeError("PRIVATE_SENTINEL")):
            result = self.run_case(h)
        self.assertEqual((result["status"], result["firstStop"]), ("first-stop", "exception"))
        self.assertFalse(result["inferior"]["settled"])
        self.assertEqual(h.process.kill_count, 1)
        self.assert_failures(result, ("settlement", "settle-state-name", "missingAPI"))


class BindingTests(ResultAssertions, unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="lldb-exchange-test-")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.executable = self.root / "package-application-check"
        self.executable.write_bytes(b"Synthetic file; never executed.\n")
        self.executable.chmod(0o700)
        info = self.executable.stat()
        self.request = {**Harness().request, "schemaVersion": 1, "executable": str(self.executable),
                        "canonicalExecutable": str(self.executable),
                        "device": info.st_dev, "inode": info.st_ino}
        self.request_path = self.root / "webkit-lldb-request.json"
        self.result_path = self.root / "webkit-lldb-result.json"
        self.write_request()
        self.result_path.touch(mode=0o600)

    def write_request(self):
        self.request_path.write_text(json.dumps(self.request))
        self.request_path.chmod(0o600)

    def bind(self):
        return DRIVER.Bindings(str(self.request_path))

    def test_private_exchange_binds_and_result_is_written_once(self):
        with self.bind() as bound:
            self.assertEqual(bound.request, self.request)
            result = DRIVER.initial_result()
            bound.write_result(result)
            self.assertEqual(json.loads(self.result_path.read_text()), result)
            with self.assertRaises(DRIVER.Refused):
                bound.write_result(result)

    def test_root_identity_survives_regular_child_and_subdirectory_creation(self):
        with self.bind() as bound:
            before = self.root.stat()
            child = self.root / "owned-diagnostic-child"
            child.write_bytes(b"Synthetic data")
            child.chmod(0o600)
            bound.verify()
            (self.root / "owned-diagnostic-directory").mkdir(mode=0o700)
            after = self.root.stat()
            if sys.platform == "linux":
                self.assertGreater(after.st_nlink, before.st_nlink)
            self.assertEqual((before.st_dev, before.st_ino, before.st_uid, before.st_mode),
                             (after.st_dev, after.st_ino, after.st_uid, after.st_mode))
            bound.verify()

    def test_replaced_root_is_refused_despite_matching_mode_and_owner(self):
        retained = self.root.with_name(self.root.name + "-held")
        self.assertFalse(retained.exists())
        with self.bind() as bound:
            self.root.rename(retained)
            try:
                self.root.mkdir(mode=0o700)
                try:
                    with self.assertRaises(DRIVER.Refused):
                        bound.verify()
                finally:
                    self.root.rmdir()
            finally:
                retained.rename(self.root)
            bound.verify()

    def test_root_mode_change_is_refused_after_binding(self):
        with self.bind() as bound:
            self.root.chmod(0o755)
            try:
                with self.assertRaises(DRIVER.Refused):
                    bound.verify()
            finally:
                self.root.chmod(0o700)
            bound.verify()

    def test_root_uid_change_is_refused_without_changing_real_ownership(self):
        with self.bind() as bound:
            real_fstat = os.fstat

            def observed(fd):
                actual = real_fstat(fd)
                if fd != bound.root:
                    return actual
                changed = {name: getattr(actual, name) for name in
                           ("st_dev", "st_ino", "st_uid", "st_mode", "st_nlink")}
                changed["st_uid"] += 1
                return SimpleNamespace(**changed)

            with patch.object(DRIVER.os, "fstat", side_effect=observed):
                with self.assertRaises(DRIVER.Refused):
                    bound.verify()
            bound.verify()

    def test_private_request_result_and_root_modes_are_required(self):
        for target, mode in ((self.root, 0o755), (self.request_path, 0o644), (self.result_path, 0o644)):
            with self.subTest(target=target.name):
                original = target.stat().st_mode & 0o777
                target.chmod(mode)
                try:
                    with self.assertRaises(DRIVER.Refused):
                        with self.bind():
                            self.fail("Unsafe mode accepted")
                finally:
                    target.chmod(original)

    def test_hardlinked_exchange_or_executable_refused(self):
        alias = self.root / "synthetic-alias"
        for target in (self.request_path, self.result_path, self.executable):
            with self.subTest(target=target.name):
                os.link(target, alias)
                try:
                    with self.assertRaises(DRIVER.Refused):
                        with self.bind():
                            self.fail("Hardlink accepted")
                finally:
                    alias.unlink()

    def test_symlink_request_and_wrong_executable_binding_refused(self):
        alias = self.root / "request-alias"
        alias.symlink_to(self.request_path)
        with self.assertRaises(DRIVER.Refused):
            with DRIVER.Bindings(str(alias)):
                self.fail("Request alias accepted")
        self.request["inode"] += 1
        self.write_request()
        with self.assertRaises(DRIVER.Refused):
            with self.bind():
                self.fail("Different executable accepted")

    def test_stale_parent_and_nonempty_output_refused_before_launch(self):
        anchor = self.root / "webkit-parent.json"
        anchor.write_text("{}")
        anchor.chmod(0o600)
        with self.assertRaises(DRIVER.Refused):
            with self.bind():
                self.fail("Stale invocation accepted")
        anchor.unlink()
        self.result_path.write_text("old")
        with self.assertRaises(DRIVER.Refused):
            with self.bind():
                self.fail("Old output accepted")

    def test_replaced_executable_and_result_are_refused(self):
        with self.bind() as bound:
            replacement = self.root / "replacement"
            replacement.write_bytes(b"Different synthetic file")
            replacement.chmod(0o700)
            replacement.replace(self.executable)
            with self.assertRaises(DRIVER.Refused):
                bound.verify()
        # Restore the new executable's explicit binding for the separate output race.
        self.request["inode"] = self.executable.stat().st_ino
        self.write_request()
        with self.bind() as bound:
            replacement.touch(mode=0o600)
            replacement.replace(self.result_path)
            with self.assertRaises(DRIVER.Refused):
                bound.write_result(DRIVER.initial_result())

    def test_fresh_anchor_must_name_the_same_process_and_executable(self):
        process = Harness().process
        anchor_path = self.root / "webkit-parent.json"
        now = time.time_ns() // 1000
        anchor = {key: self.request[key] for key in ("schemaVersion", "uid", "executable", "device", "inode", "uuid")}
        anchor.update(pid=process.pid, startSeconds=now // 1_000_000 - 1,
                      startMicroseconds=0, boundaryMicroseconds=now)
        with self.bind() as bound:
            anchor_path.write_text(json.dumps(anchor))
            anchor_path.chmod(0o600)
            bound.verify_process(process)
            anchor["pid"] += 1
            anchor_path.write_text(json.dumps(anchor))
            with self.assertRaises(DRIVER.Refused):
                bound.verify_process(process)

    def test_launch_preserves_original_spelling_while_identity_uses_canonical_path(self):
        alias = self.root / "launch-alias"
        alias.symlink_to(self.root, target_is_directory=True)
        original = str(alias / "package-application-check")
        self.request["executable"] = original
        self.write_request()
        h = Harness()
        h.request = self.request
        h.target_path = str(self.executable)
        h.module = Module(str(self.executable), self.request["uuid"])
        h.process.threads[0].frames = [Frame(h.module)]
        with self.bind() as bound:
            now = time.time_ns() // 1000
            anchor = {key: self.request[key] for key in ("schemaVersion", "uid", "device", "inode", "uuid")}
            anchor.update(executable=str(self.executable), pid=h.process.pid,
                          startSeconds=now // 1_000_000 - 1, startMicroseconds=0, boundaryMicroseconds=now)
            parent = self.root / "webkit-parent.json"
            parent.write_text(json.dumps(anchor))
            parent.chmod(0o600)
            result = DRIVER.execute(h, h.api, bound.request, bound.verify_process, monotonic=lambda: h.clock)
        self.assert_result_shape(result)
        self.assertEqual(result["status"], "first-stop")
        self.assertEqual(result["frames"][0]["image"], "check")
        self.assertEqual(h.target_calls, [original])
        self.assertEqual(h.launch_info.args, [original, DRIVER.MODE])
        self.assertEqual(DRIVER.file_path(h.launch_info.executable), original)
        self.assertEqual(len(h.launch_calls), 1)

    def test_duplicate_and_nonfinite_request_json_refused(self):
        for text in ('{"schemaVersion":1,"schemaVersion":1}', '{"value":NaN}'):
            with self.subTest(text=text):
                self.request_path.write_text(text)
                with self.assertRaises(DRIVER.Refused):
                    with self.bind():
                        self.fail("Ambiguous request accepted")

    def test_main_writes_only_diagnostic_result_for_target_zero(self):
        h = Harness()
        h.request = self.request
        h.target_path = self.request["executable"]
        h.module = Module(h.target_path, self.request["uuid"])
        h.process.state, h.process.exit_status = h.api.eStateExited, 0
        stdout, stderr = io.StringIO(), io.StringIO()
        with patch.dict("sys.modules", {"lldb": h.api}):
            with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
                returned = DRIVER.main(h, str(self.request_path))
        self.assertIsNone(returned)
        self.assertEqual((stdout.getvalue(), stderr.getvalue()), ("", ""))
        result = json.loads(self.result_path.read_text())
        self.assert_result_shape(result)
        self.assertEqual((result["status"], result["inferior"]["exitStatus"]), ("exited", 0))
        self.assertEqual(len(h.launch_calls), 1)
        self.assertNotIn("success", result)

    def test_main_refusal_emits_no_error_text_or_output(self):
        self.request_path.chmod(0o644)
        h = Harness()
        stdout, stderr = io.StringIO(), io.StringIO()
        with patch.dict("sys.modules", {"lldb": h.api}):
            with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
                DRIVER.main(h, str(self.request_path))
        self.assertEqual((stdout.getvalue(), stderr.getvalue()), ("", ""))
        self.assertEqual(self.result_path.read_bytes(), b"")
        self.assertEqual(h.launch_calls, [])


class BindingFailureDiagnosticsTests(ResultAssertions, unittest.TestCase):
    setUp = BindingTests.setUp
    write_request = BindingTests.write_request
    bind = BindingTests.bind
    run_case = DriverTests.run_case
    assert_failures = FailureDiagnosticsTests.assert_failures

    def harness(self):
        h = Harness()
        h.request = self.request
        h.target_path = self.request["executable"]
        h.module = Module(h.target_path, self.request["uuid"])
        h.diagnostics = DRIVER.FailureTrace()
        return h

    def write_anchor(self, h):
        now = time.time_ns() // 1000
        anchor = {key: self.request[key] for key in ("schemaVersion", "uid", "executable", "device", "inode", "uuid")}
        anchor.update(pid=h.process.pid, startSeconds=now // 1_000_000 - 1,
                      startMicroseconds=0, boundaryMicroseconds=now)
        path = self.root / "webkit-parent.json"
        path.write_text(json.dumps(anchor))
        path.chmod(0o600)
        return path, anchor

    def test_valid_owned_anchor_has_no_failure_records(self):
        h = self.harness()
        with self.bind() as bound:
            self.write_anchor(h)
            h.verify = Mock(side_effect=lambda process: bound.verify_process(process, diagnostics=h.diagnostics))
            result = self.run_case(h)
        self.assertEqual(result["status"], "first-stop")
        self.assert_failures(result)
        self.assertIs(result["failures"], h.diagnostics.records)

    def test_shared_trace_keeps_inner_anchor_and_private_read_sites(self):
        cases = (("missing", "anchor-open", "OS-missing", "driver"),
                 ("malformed", "anchor-decode", "other", "driver"),
                 ("mode", "private-binding", "other", "request"),
                 ("pid", "anchor-fields", "other", "identity"),
                 ("read", "private-read-bytes", "other", "driver"),
                 ("clock", "anchor-clock", "missingAPI", "driver"))
        for case, site, category, reason in cases:
            with self.subTest(case=case):
                h = self.harness()
                anchor_path = self.root / "webkit-parent.json"
                try:
                    with self.bind() as bound:
                        if case != "missing":
                            _, anchor = self.write_anchor(h)
                            if case == "malformed":
                                anchor_path.write_text("PRIVATE_SENTINEL")
                            elif case == "mode":
                                anchor_path.chmod(0o644)
                            elif case == "pid":
                                anchor["pid"] += 1
                                anchor_path.write_text(json.dumps(anchor))
                        injection = contextlib.nullcontext()
                        if case == "read":
                            injection = patch.object(DRIVER.os, "pread", side_effect=OSError(errno.EIO, "PRIVATE_SENTINEL"))
                        elif case == "clock":
                            injection = patch.object(DRIVER.time, "time_ns", side_effect=AttributeError("PRIVATE_SENTINEL"))
                        h.verify = Mock(side_effect=lambda process: bound.verify_process(process, diagnostics=h.diagnostics))
                        with injection:
                            result = self.run_case(h)
                    self.assertEqual((result["status"], result["reason"], result["frames"]),
                                     ("unavailable", reason, []))
                    self.assertTrue(result["inferior"]["settled"])
                    self.assert_failures(result, ("observation", site, category))
                    self.assertIs(result["failures"], h.diagnostics.records)
                    self.assertNotIn(str(self.root), json.dumps(result))
                finally:
                    anchor_path.unlink(missing_ok=True)

    def test_main_serializes_shared_anchor_failure_without_private_output(self):
        h = self.harness()
        stdout, stderr = io.StringIO(), io.StringIO()
        with patch.dict("sys.modules", {"lldb": h.api}):
            with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
                DRIVER.main(h, str(self.request_path))
        self.assertEqual((stdout.getvalue(), stderr.getvalue()), ("", ""))
        result = json.loads(self.result_path.read_text())
        self.assert_result_shape(result)
        self.assert_failures(result, ("observation", "anchor-open", "OS-missing"))
        self.assertEqual((result["status"], result["reason"]), ("unavailable", "driver"))
        self.assertTrue(result["inferior"]["settled"])
        self.assertEqual((len(h.launch_calls), h.process.kill_count), (1, 1))
        self.assertNotIn(str(self.root), json.dumps(result))


if __name__ == "__main__":
    unittest.main()
