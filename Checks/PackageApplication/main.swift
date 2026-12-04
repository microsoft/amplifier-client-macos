import AppKit
import Darwin
import WebKit
import ClientCore
import HostProcess
import MachO
@testable import WorkspaceKit

private enum ProgressCheckFailure: Error { case expected, stalled }
private final class InvocationCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); defer { lock.unlock() }; count += 1 }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

// The diagnostic supervisor never touches AppKit/WebKit and always fails the
// qualification gate, even when its one debugged target exits successfully.
@MainActor private enum WebKitFirstStopDiagnostic {
    static let mode = "--webkit-profile-first-stop-diagnostic"
    private enum Refusal: Error { case unavailable }
    private struct Observation: Codable {
        enum Status: String, Codable { case unavailable, firstStop = "first-stop", exited, timeout }
        enum Reason: String, Codable { case none, settings, request, identity, launch, bounds, stop, driver }
        enum Stop: String, Codable { case none, exception, signal, breakpoint, other }
        struct Failure: Codable {
            enum Phase: String, Codable, Hashable { case observation, projection, settlement }
            enum Category: String, Codable {
                case missingAPI, typeMismatch = "type", osMissing = "OS-missing", osRefusal = "OS-refusal", other
            }
            enum Site: String, Codable {
                case driverBody = "driver-body", projectionBody = "projection-body", settlementBody = "settlement-body", prelaunch
                case targetLaunch = "target-launch", launchError = "launch-error", processValid = "process-valid"
                case processID = "process-id", processUnique = "process-unique", processInfo = "process-info", processUser = "process-user", processIdentity = "process-identity"
                case observationClock = "observation-clock"
                case observationEvent = "observation-event", observationWait = "observation-wait", identityCallback = "identity-callback"
                case anchorOpen = "anchor-open", anchorRead = "anchor-read", anchorDecode = "anchor-decode"
                case anchorFields = "anchor-fields", anchorClock = "anchor-clock"
                case eventProcess = "event-process", eventType = "event-type", eventProcessObject = "event-process-object"
                case eventProcessValid = "event-process-valid", eventProcessID = "event-process-id", eventProcessUnique = "event-process-unique"
                case eventIdentity = "event-identity", eventState = "event-state", eventRestarted = "event-restarted"
                case rootHeldStat = "root-held-stat", rootNamedStat = "root-named-stat", rootBinding = "root-binding"
                case executableHeldStat = "executable-held-stat", executableNamedStat = "executable-named-stat", executableBinding = "executable-binding"
                case privateHeldStat = "private-held-stat", privateNamedStat = "private-named-stat", privateBinding = "private-binding"
                case privateReadBefore = "private-read-before", privateReadBound = "private-read-bound", privateReadBytes = "private-read-bytes"
                case privateReadAfter = "private-read-after", privateReadStability = "private-read-stability"
                case threadCount = "thread-count", threadBound = "thread-bound", threadAt = "thread-at", threadValid = "thread-valid"
                case threadStop = "thread-stop", threadUnique = "thread-unique", threadSelected = "thread-selected"
                case threadSelectedValid = "thread-selected-valid", threadSelectedStop = "thread-selected-stop"
                case frameAt = "frame-at", frameValid = "frame-valid", frameModule = "frame-module", frameModuleValid = "frame-module-valid"
                case frameModuleFile = "frame-module-file", frameModulePath = "frame-module-path", frameModuleRealpath = "frame-module-realpath"
                case frameModuleUUID = "frame-module-uuid", frameSymbol = "frame-symbol", frameStaticSymbol = "frame-static-symbol", frameLineEntry = "frame-line-entry"
                case frameLineValid = "frame-line-valid", frameLineFile = "frame-line-file", frameLinePath = "frame-line-path", frameLineNumber = "frame-line-number"
                case framePC = "frame-pc", frameHeader = "frame-header", framePCModule = "frame-pc-module", framePCValid = "frame-pc-valid"
                case frameHeaderValid = "frame-header-valid", framePCModuleValid = "frame-pc-module-valid"
                case framePCFile = "frame-pc-file", framePCPath = "frame-pc-path", framePCUUID = "frame-pc-uuid"
                case framePCAddress = "frame-pc-address", frameHeaderAddress = "frame-header-address"
                case settleRecoverProcess = "settle-recover-process", settleProcessValid = "settle-process-valid", settleState = "settle-state"
                case settleKill = "settle-kill", settleKillResult = "settle-kill-result", settleClock = "settle-clock"
                case settleEvent = "settle-event", settleWait = "settle-wait", settleStateName = "settle-state-name", settleExitStatus = "settle-exit-status"
            }
            let phase: Phase
            let site: Site
            let category: Category
        }
        struct Inferior: Codable {
            enum State: String, Codable { case notLaunched = "not-launched", running, stopped, crashed, exited, unknown }
            enum Termination: String, Codable { case none, requested, confirmed, unconfirmed }
            let state: State
            let exitStatus: Int?
            let termination: Termination
            let settled: Bool
            private enum CodingKeys: String, CodingKey { case state, exitStatus, termination, settled }
            func encode(to encoder: Encoder) throws {
                var value = encoder.container(keyedBy: CodingKeys.self)
                try value.encode(state, forKey: .state)
                try value.encode(exitStatus, forKey: .exitStatus)
                try value.encode(termination, forKey: .termination)
                try value.encode(settled, forKey: .settled)
            }
        }
        struct Frame: Codable {
            enum Image: String, Codable {
                case check, webkit, javascriptcore, corefoundation, appkit, foundation, kernel, pthread, dispatch, objc
                case swiftConcurrency = "swift-concurrency", swiftCore = "swift-core", dyld, other
            }
            enum Symbol: String, Codable {
                case mainRunLoop = "main-run-loop", assertion, abort, signal, dispatch, runLoop = "run-loop", appLoop = "app-loop", other
            }
            enum Source: String, Codable { case none, check }
            let index: Int
            let image: Image
            let symbol: Symbol
            let source: Source
            let line: Int
            let uuid: String?
            let imageOffset: Int64?
            let staticSymbol: String?
            var staticSymbolIsValid: Bool {
                guard let name = staticSymbol else { return true }
                return image != .check && image != .other && uuid != nil && imageOffset != nil
                    && (1...256).contains(name.utf8.count)
                    && name.range(of: #"\A(?:[A-Za-z_$][A-Za-z0-9_$]*|[A-Za-z_][A-Za-z0-9_]*(?:::[~]?[A-Za-z_][A-Za-z0-9_]*)*)\z"#, options: .regularExpression) != nil
                    && name.range(of: #"0[xX][0-9A-Fa-f]|(?<![A-Za-z0-9])[0-9A-Fa-f]{8,}(?![A-Za-z0-9])|(?:^|::)~?operator(?=::|\(|$)"#, options: .regularExpression) == nil
            }
            private enum CodingKeys: String, CodingKey { case index, image, symbol, source, line, uuid, imageOffset, staticSymbol }
            func encode(to encoder: Encoder) throws {
                var value = encoder.container(keyedBy: CodingKeys.self)
                try value.encode(index, forKey: .index)
                try value.encode(image, forKey: .image)
                try value.encode(symbol, forKey: .symbol)
                try value.encode(source, forKey: .source)
                try value.encode(line, forKey: .line)
                try value.encode(uuid, forKey: .uuid)
                try value.encode(imageOffset, forKey: .imageOffset)
                try value.encode(staticSymbol, forKey: .staticSymbol)
            }
        }
        let schemaVersion: Int
        let status: Status
        let reason: Reason
        let launchCount: Int
        let firstStop: Stop
        let frames: [Frame]
        let failures: [Failure]
        let inferior: Inferior
    }
    static func enter(driver: String) -> Never {
        do { try run(driver: driver) }
        catch { emit(["schemaVersion": 1, "status": "diagnostic-only", "reason": "supervisor-unavailable"]) }
        // LLDB success is never direct-cold acceptance or permission to sign.
        exit(70)
    }
    private static func emit(_ value: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), data.count <= 16_384 else { return }
        FileHandle.standardOutput.write(Data("WEBKIT_FIRST_STOP_DIAGNOSTIC: ".utf8) + data + Data("\n".utf8))
    }
    private static func imageUUID() throws -> String {
        guard let header = _dyld_get_image_header(0), header.pointee.magic == UInt32(MH_MAGIC_64),
              header.pointee.filetype == UInt32(MH_EXECUTE), (1...256).contains(header.pointee.ncmds),
              (8...1_048_576).contains(header.pointee.sizeofcmds) else { throw Refusal.unavailable }
        let commands = UnsafeRawPointer(header).advanced(by: MemoryLayout<mach_header_64>.size)
        let total = Int(header.pointee.sizeofcmds)
        var offset = 0, found: UUID?
        for _ in 0..<header.pointee.ncmds {
            guard total - offset >= MemoryLayout<load_command>.size else { throw Refusal.unavailable }
            let pointer = commands.advanced(by: offset)
            let command = pointer.loadUnaligned(as: load_command.self)
            let size = Int(command.cmdsize)
            guard size >= MemoryLayout<load_command>.size, size <= total - offset, size % 4 == 0 else { throw Refusal.unavailable }
            if command.cmd == UInt32(LC_UUID) {
                guard found == nil, size == MemoryLayout<uuid_command>.size else { throw Refusal.unavailable }
                found = UUID(uuid: pointer.loadUnaligned(as: uuid_command.self).uuid)
            }
            offset += size
        }
        guard offset == total, let found else { throw Refusal.unavailable }
        return found.uuidString
    }
    private static func run(driver: String) throws {
        guard getuid() == geteuid(), let executable = Bundle.main.executableURL,
              let resolved = executable.path.withCString({ Darwin.realpath($0, nil) }) else { throw Refusal.unavailable }
        defer { Darwin.free(resolved) }
        guard let path = String(validatingCString: resolved), path.hasSuffix("/package-application-check"),
              let launchPath = CommandLine.arguments.first, launchPath.hasPrefix("/"),
              let launchResolved = launchPath.withCString({ Darwin.realpath($0, nil) }) else { throw Refusal.unavailable }
        defer { Darwin.free(launchResolved) }
        guard String(validatingCString: launchResolved) == path else { throw Refusal.unavailable }
        let rootURL = URL(fileURLWithPath: path).deletingLastPathComponent()
        let cwd = FileManager.default.currentDirectoryPath
        guard driver == cwd + "/Checks/PackageApplication/lldb_first_stop.py",
              URL(fileURLWithPath: driver).resolvingSymlinksInPath().path == driver else { throw Refusal.unavailable }
        var descriptors: [Int32] = []
        defer { descriptors.reversed().forEach { close($0) } }
        func pin(_ path: String, flags: Int32) throws -> Int32 {
            let fd = open(path, flags | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard fd >= 0 else { throw Refusal.unavailable }
            descriptors.append(fd); return fd
        }
        func same(_ fd: Int32, _ path: String, directory: Bool = false) throws -> stat {
            var held = stat(), named = stat()
            guard fstat(fd, &held) == 0, lstat(path, &named) == 0,
                  held.st_dev == named.st_dev, held.st_ino == named.st_ino,
                  held.st_uid == getuid(), held.st_mode == named.st_mode, held.st_nlink == named.st_nlink,
                  held.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG), held.st_mode & 0o022 == 0,
                  (directory ? held.st_mode & 0o777 == 0o700 : held.st_nlink == 1) else { throw Refusal.unavailable }
            return held
        }
        let rootFD = try pin(rootURL.path, flags: O_RDONLY | O_DIRECTORY)
        _ = try same(rootFD, rootURL.path, directory: true)
        let executableFD = try pin(path, flags: O_RDONLY)
        let executableInfo = try same(executableFD, path)
        guard executableInfo.st_mode & 0o100 != 0 else { throw Refusal.unavailable }
        let driverFD = try pin(driver, flags: O_RDONLY)
        _ = try same(driverFD, driver)
        func make(_ name: String) throws -> (URL, Int32) {
            let url = rootURL.appendingPathComponent(name)
            let fd = openat(rootFD, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw Refusal.unavailable }
            descriptors.append(fd)
            let info = try same(fd, url.path)
            guard info.st_mode & 0o777 == 0o600, info.st_size == 0 else { throw Refusal.unavailable }
            return (url, fd)
        }
        let (requestURL, requestFD) = try make("webkit-lldb-request.json")
        let (resultURL, resultFD) = try make("webkit-lldb-result.json")
        let originalEnvironment = ProcessInfo.processInfo.environment
        var environment: [String: String] = [:]
        for key in ["HOME", "USER", "LOGNAME", "PATH"] {
            guard let value = originalEnvironment[key], !value.isEmpty, !value.contains("\0") else { throw Refusal.unavailable }
            environment[key] = value
        }
        guard environment["PATH"] == "/usr/bin:/bin:/usr/sbin:/sbin" else { throw Refusal.unavailable }
        let request: [String: Any] = ["schemaVersion": 1, "executable": launchPath, "canonicalExecutable": path,
            "device": Int64(executableInfo.st_dev), "inode": UInt64(executableInfo.st_ino), "uuid": try imageUUID(),
            "uid": getuid(), "workingDirectory": cwd, "environment": environment]
        let data = try JSONSerialization.data(withJSONObject: request, options: [.sortedKeys])
        guard data.count <= 16_384 else { throw Refusal.unavailable }
        let input = FileHandle(fileDescriptor: requestFD, closeOnDealloc: false)
        try input.write(contentsOf: data); try input.synchronize()
        func pythonString(_ value: String) throws -> String {
            let encoded = try JSONSerialization.data(withJSONObject: [value], options: [.withoutEscapingSlashes])
            guard let text = String(data: encoded, encoding: .utf8) else { throw Refusal.unavailable }
            return String(text.dropFirst().dropLast())
        }
        let command = "script import runpy; runpy.run_path(" + (try pythonString(driver))
            + ", init_globals={'lldb_debugger': lldb.debugger, 'request_path': " + (try pythonString(requestURL.path)) + "})"
        var helper: [String: Any] = ["settled": false, "timedOut": false, "exitStatus": NSNull()]
        do {
            let status = try TransientHelper.run(URL(fileURLWithPath: "/usr/bin/xcrun"),
                ["lldb", "--batch", "--no-lldbinit", "--source-quietly", "-o", command],
                directory: rootURL, log: URL(fileURLWithPath: "/dev/null"), timeout: 75)
            helper = ["settled": true, "timedOut": false, "exitStatus": status]
        } catch let value as TransientHelper.Unconfirmed {
            helper = ["settled": value.settled, "timedOut": value.timedOut, "exitStatus": NSNull()]
        } catch { /* No arbitrary helper error is published. */ }
        var output: [String: Any] = ["schemaVersion": 1, "status": "diagnostic-only", "helper": helper,
            "brokeredProcessSettlement": "unconfirmed", "observation": NSNull()]
        do {
            _ = try same(rootFD, rootURL.path, directory: true)
            _ = try same(executableFD, path); _ = try same(driverFD, driver)
            let before = try same(resultFD, resultURL.path)
            guard before.st_mode & 0o777 == 0o600, before.st_size > 0, before.st_size <= 16_384 else { throw Refusal.unavailable }
            let bytes = try FileHandle(fileDescriptor: resultFD, closeOnDealloc: false).read(upToCount: 16_385) ?? Data()
            let after = try same(resultFD, resultURL.path)
            guard bytes.count == Int(before.st_size), before.st_size == after.st_size,
                  before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
                  before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec else { throw Refusal.unavailable }
            let value = try JSONDecoder().decode(Observation.self, from: bytes)
            guard value.schemaVersion == 1, (0...1).contains(value.launchCount), value.frames.count <= 24,
                  value.failures.count <= 3, Set(value.failures.map { $0.phase }).count == value.failures.count,
                  value.inferior.exitStatus.map({ (-1...255).contains($0) }) ?? true,
                  value.inferior.settled == (value.inferior.state == .exited || value.inferior.state == .notLaunched),
                  value.inferior.termination != .confirmed || (value.inferior.state == .exited && value.inferior.settled),
                  value.inferior.exitStatus == nil || value.inferior.state == .exited,
                  value.frames.enumerated().allSatisfy({ index, frame in
                      frame.index == index && (0...1_000_000).contains(frame.line)
                          && frame.staticSymbolIsValid
                          && (frame.source == .none ? frame.line == 0 : frame.line > 0 && frame.image == .check)
                          && ((frame.uuid == nil && frame.imageOffset == nil)
                              || (frame.image != .other && frame.uuid.map({ UUID(uuidString: $0)?.uuidString == $0 }) == true
                                  && frame.imageOffset.map({ (0...Int64(1 << 40)).contains($0) }) == true))
                  }) else { throw Refusal.unavailable }
            // Only declared typed fields reach the log, never an unknown key,
            // arbitrary string, path or raw Python/debugger error. Static system
            // symbols are separately constrained identifiers, never arguments.
            output["observation"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
        } catch { output["reason"] = "result-unavailable" }
        emit(output)
    }
}

// This separate role uses the same check executable for parent and seed child.
// XCTest and installed/signed-app qualification remain separate scopes.
@MainActor private enum WebKitProfileCheck {
    static let mode = "--webkit-profile-removal-check"
    static let requestVariable = "AMPLIFIER_WEBKIT_SEED_REQUEST"
    static let checkpointStages: Set<String> = ["child-entry", "appkit-ready", "request-validated", "initial-inventory",
                                                "cookie-completion", "seed-readback", "completion-receipt"]
    static func checkpoint(_ stage: String, parent: Bool = false) {
        guard checkpointStages.contains(stage) else { return }
        let marker = parent ? "WEBKIT_PROFILE_CHECK_PARENT" : "WEBKIT_SEED_CHECKPOINT"
        let bytes = Array("\(marker) stage=\(stage)\n".utf8)
        bytes.withUnsafeBytes { buffer in
            _ = Darwin.write(STDERR_FILENO, buffer.baseAddress, buffer.count)
        }
    }
    static func enter() -> Never {
        let seedChild = ProcessInfo.processInfo.environment[requestVariable] != nil
        let deadline = DispatchTime.now() + 60
        DispatchQueue.global().asyncAfter(deadline: deadline) {
            let bytes = Array("WEBKIT_PROFILE_CHECK_DEADLINE outcome=unconfirmed\n".utf8)
            bytes.withUnsafeBytes { buffer in
                _ = Darwin.write(STDERR_FILENO, buffer.baseAddress, buffer.count)
            }
            _exit(124)
        }
        if seedChild { checkpoint("child-entry") }
        _ = PackageApplication.shared
        checkpoint("appkit-ready", parent: !seedChild)
        Task { @MainActor in
            do {
                try await run(deadline: deadline.uptimeNanoseconds)
                if !seedChild {
                    print("PASS: cold named WebKit profiles seeded by one settled child, removed once with unrelated profiles retained")
                }
                exit(0)
            } catch {
                print("WEBKIT_PROFILE_CHECK_FAILED")
                exit(1)
            }
        }
        NSApplication.shared.run()
        print("WEBKIT_PROFILE_CHECK_EVENT_LOOP_ENDED outcome=unconfirmed")
        exit(1)
    }
    static func run(deadline: UInt64) async throws {
        struct SeedRequest: Codable, Equatable {
            let schemaVersion: Int
            let nonce: String
            let uid: UInt32
            let executable: String
            let executableDevice: Int64
            let executableInode: UInt64
            let identifiers: [UUID]
        }
        struct SeedReceipt: Codable, Equatable {
            let request: SeedRequest
            let completed: Bool
        }
        struct SeedFailure: Codable {
            let request: SeedRequest
            let completed: Bool
            let stage: String
            let domain: String
            let code: Int
        }
        let requestKeys: Set<String> = ["schemaVersion", "nonce", "uid", "executable", "executableDevice", "executableInode", "identifiers"]
        let childStages: Set<String> = ["initial-inventory", "cookie-completion", "seed-readback", "completion-receipt"]
        let diagnosticDomains: Set<String> = ["SyntheticWebKitSeed", NSPOSIXErrorDomain, NSCocoaErrorDomain, "WKWebSiteDataStore", "other"]
        func refused(_ message: String) -> NSError {
            NSError(domain: "SyntheticWebKitSeed", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
        func diagnostic(_ error: Error) -> (domain: String, code: Int) {
            let value = error as NSError
            return (diagnosticDomains.contains(value.domain) ? value.domain : "other",
                    (-1_000_000...1_000_000).contains(value.code) ? value.code : 0)
        }
        let account = try PackageAccount.current()
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath(),
              executable.isFileURL, executable.path.hasPrefix("/"),
              FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw refused("The current check executable was not established")
        }
        let executableFD = open(executable.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard executableFD >= 0 else { throw refused("Could not pin the check executable") }
        defer { close(executableFD) }
        func executableInfo() throws -> stat {
            var held = stat(), named = stat()
            guard fstat(executableFD, &held) == 0, lstat(executable.path, &named) == 0,
                  held.st_dev == named.st_dev, held.st_ino == named.st_ino,
                  held.st_uid == getuid(), held.st_mode & S_IFMT == S_IFREG,
                  held.st_nlink == 1, held.st_mode & 0o022 == 0, held.st_mode & 0o100 != 0 else {
                throw refused("The check executable changed identity or ownership")
            }
            return held
        }
        let executableIdentity = try executableInfo()
        func directory(_ url: URL) throws -> Int32 {
            let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw refused("Could not open the private seed directory") }
            var held = stat(), named = stat()
            guard fstat(fd, &held) == 0, lstat(url.path, &named) == 0,
                  held.st_dev == named.st_dev, held.st_ino == named.st_ino,
                  held.st_uid == getuid(), held.st_mode & S_IFMT == S_IFDIR,
                  held.st_mode & 0o777 == 0o700 else {
                close(fd); throw refused("The seed directory identity or ownership changed")
            }
            return fd
        }
        func fileInfo(_ fd: Int32, name: String, root: Int32) throws -> stat {
            var held = stat(), named = stat()
            guard fstat(fd, &held) == 0, fstatat(root, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
                  held.st_dev == named.st_dev, held.st_ino == named.st_ino,
                  held.st_uid == getuid(), held.st_mode & S_IFMT == S_IFREG,
                  held.st_nlink == 1, held.st_mode & 0o777 == 0o600 else {
                throw refused("A private seed file changed identity or ownership")
            }
            return held
        }
        func file(_ name: String, root: Int32, create: Bool) throws -> Int32 {
            let flags = O_RDWR | O_NOFOLLOW | O_CLOEXEC | (create ? O_CREAT | O_EXCL : 0)
            let fd = openat(root, name, flags, 0o600)
            guard fd >= 0 else { throw refused("Could not open the exact seed file") }
            do { _ = try fileInfo(fd, name: name, root: root); return fd }
            catch { close(fd); throw error }
        }
        func read(_ fd: Int32, name: String, root: Int32) throws -> Data {
            let before = try fileInfo(fd, name: name, root: root)
            guard before.st_size >= 0, before.st_size <= 8192 else { throw refused("Seed record exceeds its bound") }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            try handle.seek(toOffset: 0)
            let data = try handle.read(upToCount: 8193) ?? Data()
            let after = try fileInfo(fd, name: name, root: root)
            guard data.count == Int(before.st_size), after.st_size == before.st_size else {
                throw refused("Seed record changed while being read")
            }
            return data
        }
        func write(_ data: Data, fd: Int32, name: String, root: Int32) throws {
            guard data.count <= 8192, try fileInfo(fd, name: name, root: root).st_size == 0 else {
                throw refused("Seed output is not the original empty record")
            }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            try handle.write(contentsOf: data); try handle.synchronize()
            guard try read(fd, name: name, root: root) == data else { throw refused("Seed output readback differs") }
        }
        func request(_ data: Data) throws -> SeedRequest {
            guard let fields = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  Set(fields.keys) == requestKeys else { throw refused("Seed request has unexpected fields") }
            let value = try JSONDecoder().decode(SeedRequest.self, from: data)
            guard value.schemaVersion == 1, value.uid == account.uid, value.uid == getuid(), getuid() == geteuid(),
                  value.executable == executable.path,
                  value.executableDevice == Int64(executableIdentity.st_dev),
                  value.executableInode == UInt64(executableIdentity.st_ino),
                  UUID(uuidString: value.nonce)?.uuidString == value.nonce,
                  value.identifiers.count == 2, Set(value.identifiers).count == 2 else {
                throw refused("Seed request does not bind this account, check executable and exact two identifiers")
            }
            _ = try executableInfo()
            return value
        }
        if let path = ProcessInfo.processInfo.environment[requestVariable] {
            // Only this selected check mode runs in the contained seed child.
            // Normal exit releases child-owned objects, not necessarily
            // brokered WebKit owners; parent deletion and readback prove removal.
            let requestURL = URL(fileURLWithPath: path)
            guard requestURL.path == requestURL.resolvingSymlinksInPath().path,
                  requestURL.lastPathComponent == "request.json" else { throw refused("Invalid seed request path") }
            let rootURL = requestURL.deletingLastPathComponent()
            let root = try directory(rootURL); defer { close(root) }
            let input = try file("request.json", root: root, create: false); defer { close(input) }
            let output = try file("receipt.json", root: root, create: false); defer { close(output) }
            let original = try read(input, name: "request.json", root: root)
            let selected = try request(original)
            guard rootURL.lastPathComponent == "Amplifier-webkit-seed-" + selected.nonce,
                  try fileInfo(output, name: "receipt.json", root: root).st_size == 0 else {
                throw refused("Seed request is not bound to its original empty exchange")
            }
            checkpoint("request-validated")
            var stage = "initial-inventory"
            do {
                checkpoint(stage)
                let before = Set(await WKWebsiteDataStore.allDataStoreIdentifiers)
                guard Set(selected.identifiers).isDisjoint(with: before) else { throw refused("Seed identifiers already exist") }
                stage = "cookie-completion"
                checkpoint(stage)
                for identifier in selected.identifiers {
                    let store = WKWebsiteDataStore(forIdentifier: identifier)
                    guard let cookie = HTTPCookie(properties: [.domain: "workspace.example.test", .path: "/",
                        .name: "synthetic-profile", .value: selected.nonce]) else {
                        throw refused("Could not construct the synthetic cookie")
                    }
                    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                        store.httpCookieStore.setCookie(cookie) { done.resume() }
                    }
                }
                stage = "seed-readback"
                checkpoint(stage)
                let after = Set(await WKWebsiteDataStore.allDataStoreIdentifiers)
                guard Set(selected.identifiers).isSubset(of: after), before.isSubset(of: after),
                      try read(input, name: "request.json", root: root) == original else {
                    throw refused("The child did not retain the exact seeded identifiers and request")
                }
                stage = "completion-receipt"
                checkpoint(stage)
                try write(JSONEncoder().encode(SeedReceipt(request: selected, completed: true)),
                          fd: output, name: "receipt.json", root: root)
            } catch {
                let detail = diagnostic(error)
                do {
                    try write(JSONEncoder().encode(SeedFailure(request: selected, completed: false, stage: stage,
                        domain: detail.domain, code: detail.code)), fd: output, name: "receipt.json", root: root)
                } catch { /* A partial or unavailable receipt never becomes successful completion. */ }
                throw error
            }
            return
        }

        var service = try RegisteredService(address: "https://workspace.example.test:8941", name: "Test computer")
        service.hostIdentity = "synthetic-host"
        let target = try WorkspaceDestination(service: service)
        let owned = Set([WorkspaceWindow.profileIdentifier(target), UUID()])
        // Diagnostic ownership only. Failure to retain this record cannot
        // change the original cold API call or authorize another attempt.
        do {
            var processPath = [CChar](repeating: 0, count: 4096)
            var process = amplifier_software_use()
            let capacity = UInt32(processPath.count)
            guard amplifier_process_identity(getpid(), &processPath, capacity, &process) == 0,
                  process.pid == getpid(), process.uid == account.uid,
                  process.start_seconds > 0, process.start_microseconds < 1_000_000,
                  URL(fileURLWithPath: String(cString: processPath)).resolvingSymlinksInPath() == executable,
                  let header = _dyld_get_image_header(0), let imageName = _dyld_get_image_name(0),
                  URL(fileURLWithPath: String(cString: imageName)).resolvingSymlinksInPath() == executable,
                  header.pointee.magic == UInt32(MH_MAGIC_64), header.pointee.filetype == UInt32(MH_EXECUTE),
                  (1...256).contains(header.pointee.ncmds),
                  (8...1_048_576).contains(header.pointee.sizeofcmds) else {
                throw refused("The diagnostic process identity is unavailable")
            }
            let commands = UnsafeRawPointer(header).advanced(by: MemoryLayout<mach_header_64>.size)
            let commandBytes = Int(header.pointee.sizeofcmds)
            var offset = 0, imageUUID: UUID?
            for _ in 0..<header.pointee.ncmds {
                guard commandBytes - offset >= MemoryLayout<load_command>.size else {
                    throw refused("The diagnostic image commands are incomplete")
                }
                let pointer = commands.advanced(by: offset)
                let command = pointer.loadUnaligned(as: load_command.self)
                let size = Int(command.cmdsize)
                guard size >= MemoryLayout<load_command>.size, size <= commandBytes - offset, size % 4 == 0 else {
                    throw refused("The diagnostic image command exceeds its bound")
                }
                if command.cmd == UInt32(LC_UUID) {
                    guard imageUUID == nil, size == MemoryLayout<uuid_command>.size else {
                        throw refused("The diagnostic image identity is ambiguous")
                    }
                    imageUUID = UUID(uuid: pointer.loadUnaligned(as: uuid_command.self).uuid)
                }
                offset += size
            }
            let boundary = Date().timeIntervalSince1970 * 1_000_000
            guard offset == commandBytes, let imageUUID, boundary.isFinite,
                  boundary > 0, boundary < Double(Int64.max) else {
                throw refused("The diagnostic image identity is unavailable")
            }
            let held = try executableInfo()
            // Keep libc's spelling only for the diagnostic reader. The check's
            // original URL, child invocation and namespace remain unchanged.
            guard let resolved = executable.path.withCString({ Darwin.realpath($0, nil) }) else {
                throw refused("The diagnostic executable path is unavailable")
            }
            defer { Darwin.free(resolved) }
            let resolvedLength = strnlen(resolved, 4097)
            guard resolvedLength > 0, resolvedLength <= 4096,
                  let diagnosticExecutable = String(validatingCString: resolved),
                  diagnosticExecutable.hasPrefix("/"),
                  diagnosticExecutable.hasSuffix("/package-application-check") else {
                throw refused("The diagnostic executable path is unavailable")
            }
            func verifyDiagnosticExecutable() throws {
                let current = try executableInfo()
                var named = stat()
                guard lstat(diagnosticExecutable, &named) == 0,
                      current.st_dev == held.st_dev, current.st_ino == held.st_ino,
                      current.st_uid == held.st_uid, current.st_mode == held.st_mode,
                      current.st_nlink == held.st_nlink,
                      named.st_dev == current.st_dev, named.st_ino == current.st_ino,
                      named.st_uid == current.st_uid, named.st_mode == current.st_mode,
                      named.st_nlink == current.st_nlink else {
                    throw refused("The diagnostic executable changed identity")
                }
            }
            try verifyDiagnosticExecutable()
            let diagnosticRoot = try directory(executable.deletingLastPathComponent())
            defer { close(diagnosticRoot) }
            let output = try file("webkit-parent.json", root: diagnosticRoot, create: true)
            defer { close(output) }
            let record: [String: Any] = ["schemaVersion": 1, "pid": process.pid, "uid": process.uid,
                "startSeconds": process.start_seconds, "startMicroseconds": process.start_microseconds,
                "boundaryMicroseconds": Int64(boundary), "executable": diagnosticExecutable,
                "device": Int64(held.st_dev), "inode": UInt64(held.st_ino), "uuid": imageUUID.uuidString]
            try write(JSONSerialization.data(withJSONObject: record, options: .sortedKeys),
                      fd: output, name: "webkit-parent.json", root: diagnosticRoot)
            try verifyDiagnosticExecutable()
            FileHandle.standardError.write(Data("WEBKIT_CRASH_OWNER status=ready\n".utf8))
        } catch {
            FileHandle.standardError.write(Data("WEBKIT_CRASH_OWNER status=unavailable\n".utf8))
        }
        checkpoint("initial-inventory", parent: true)
        let preexisting = Set(await WKWebsiteDataStore.allDataStoreIdentifiers)
        guard owned.count == 2, owned.isDisjoint(with: preexisting) else {
            throw refused("The exact two unused identifiers were not established")
        }
        let selected = SeedRequest(schemaVersion: 1, nonce: UUID().uuidString, uid: account.uid,
                                   executable: executable.path, executableDevice: Int64(executableIdentity.st_dev),
                                   executableInode: UInt64(executableIdentity.st_ino),
                                   identifiers: owned.sorted { $0.uuidString < $1.uuidString })
        let rootURL = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("Amplifier-webkit-seed-" + selected.nonce, isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let root = try directory(rootURL); defer { close(root) }
        let input = try file("request.json", root: root, create: true); defer { close(input) }
        let output = try file("receipt.json", root: root, create: true); defer { close(output) }
        let log = try file("seed.log", root: root, create: true); defer { close(log) }
        let original = try JSONEncoder().encode(selected)
        try write(original, fd: input, name: "request.json", root: root)
        var stage = "child-launch"
        var childStatus: Int32?
        do {
            // This owner already bounds and reaps its exact process group. Its
            // timeout/unknown result is failure, never permission to delete.
            guard try PackageAccount.current() == account, account.uid == selected.uid else {
                throw refused("The seed account changed before launch")
            }
            _ = try executableInfo()
            // Leave the existing 30-second child timeout and its settlement
            // margin entirely inside this mode's overall deadline.
            guard (DispatchTime.now() + 40).uptimeNanoseconds < deadline else {
                throw refused("Insufficient remaining time for the contained seed child")
            }
            let status = try TransientHelper.run(URL(fileURLWithPath: "/usr/bin/env"),
                ["-i", "HOME=\(account.home)", "USER=\(account.name)", "LOGNAME=\(account.name)",
                 "PATH=/usr/bin:/bin:/usr/sbin:/sbin", requestVariable + "=" + rootURL.appendingPathComponent("request.json").path,
                 executable.path, mode],
                directory: rootURL, log: rootURL.appendingPathComponent("seed.log"),
                pidFile: rootURL.appendingPathComponent("seed.pid"), timeout: 30)
            childStatus = status; stage = "child-exit"
            // Observe only after the existing helper confirms a settled exit.
            // A missing or partial checkpoint remains unknown, never completion.
            do {
                let before = try fileInfo(log, name: "seed.log", root: root)
                guard before.st_size >= 0 else { throw refused("Invalid seed log size") }
                let handle = FileHandle(fileDescriptor: log, closeOnDealloc: false)
                try handle.seek(toOffset: 0)
                let prefix = try handle.read(upToCount: 8192) ?? Data()
                let after = try fileInfo(log, name: "seed.log", root: root)
                guard after.st_size == before.st_size, prefix.count == Int(min(before.st_size, 8192)) else {
                    throw refused("Seed log changed while being read")
                }
                var observed: [String] = []
                let marker = "WEBKIT_SEED_CHECKPOINT stage="
                // Drop the final segment so an unterminated prefix cannot match.
                for line in prefix.split(separator: 0x0A, omittingEmptySubsequences: false).dropLast() {
                    guard let text = String(data: Data(line), encoding: .utf8), text.hasPrefix(marker) else { continue }
                    let value = String(text.dropFirst(marker.count))
                    if checkpointStages.contains(value), !observed.contains(value) { observed.append(value) }
                }
                let stages = observed.isEmpty ? "unknown" : observed.joined(separator: ",")
                print("WEBKIT_SEED_CHECKPOINTS stages=\(stages) bytes=\(before.st_size) truncated=\(before.st_size > 8192)")
            } catch {
                print("WEBKIT_SEED_CHECKPOINTS stages=unknown bytes=unknown truncated=unknown")
            }
            if status != 0 {
                if let bytes = try? read(output, name: "receipt.json", root: root),
                   let fields = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                   Set(fields.keys) == ["request", "completed", "stage", "domain", "code"],
                   let requestFields = fields["request"] as? [String: Any], Set(requestFields.keys) == requestKeys,
                   let failure = try? JSONDecoder().decode(SeedFailure.self, from: bytes),
                   failure.request == selected, !failure.completed, childStages.contains(failure.stage),
                   diagnosticDomains.contains(failure.domain), (-1_000_000...1_000_000).contains(failure.code) {
                    print("WEBKIT_SEED_CHILD_FAILURE stage=\(failure.stage) domain=\(failure.domain) code=\(failure.code)")
                } else { print("WEBKIT_SEED_CHILD_FAILURE detail=unavailable") }
                throw refused("The original seed child did not exit successfully")
            }
            stage = "completion-receipt"
            let receiptData = try read(output, name: "receipt.json", root: root)
            guard let fields = try JSONSerialization.jsonObject(with: receiptData) as? [String: Any],
                  Set(fields.keys) == ["request", "completed"], let requestFields = fields["request"] as? [String: Any],
                  Set(requestFields.keys) == requestKeys,
                  try JSONDecoder().decode(SeedReceipt.self, from: receiptData) == SeedReceipt(request: selected, completed: true),
                  try read(input, name: "request.json", root: root) == original else {
                throw refused("The seed completion receipt does not match the original request")
            }
            _ = try fileInfo(log, name: "seed.log", root: root)
            _ = try executableInfo()
            guard try PackageAccount.current() == account else { throw refused("The seed account changed after child exit") }
            // A child in a different WebKit namespace must not produce an
            // empty-input success. The parent never constructs these stores.
            stage = "parent-inventory"
            let seeded = Set(await WKWebsiteDataStore.allDataStoreIdentifiers)
            guard owned.isSubset(of: seeded), preexisting.isSubset(of: seeded) else {
                throw refused("The parent cannot observe both seeded identifiers in its unchanged namespace")
            }
            var removed: [UUID] = []
            let manager = WorkspaceWindows(fetchProfileIdentifiers: {
                let identifiers = await WKWebsiteDataStore.allDataStoreIdentifiers
                return identifiers.filter { owned.contains($0) }
            }, removeProfile: {
                guard owned.contains($0), !removed.contains($0) else { throw refused("Removal exceeded the exact seed scope") }
                removed.append($0)
                try await WKWebsiteDataStore.remove(forIdentifier: $0)
            })
            stage = "profile-removal"
            try await manager.clearNamedBrowserProfiles()
            stage = "removal-readback"
            let after = Set(await WKWebsiteDataStore.allDataStoreIdentifiers)
            guard removed.count == 2, Set(removed) == owned, owned.isDisjoint(with: after), preexisting.isSubset(of: after) else {
                throw refused("Removal did not confirm exactly two owned deletions and retained unrelated identifiers")
            }
        } catch {
            // Keep the first failure and all finite child evidence. Never
            // repeat deletion after an unknown child or failed removal.
            if let unconfirmed = error as? TransientHelper.Unconfirmed {
                print("WEBKIT_SEED_FAILURE stage=\(stage) status=unknown settled=\(unconfirmed.settled) timedOut=\(unconfirmed.timedOut)")
            } else {
                let detail = diagnostic(error)
                let status = childStatus.map { String($0) } ?? "unknown"
                let settled = childStatus == nil ? "unknown" : "true"
                let timedOut = childStatus == nil ? "unknown" : "false"
                print("WEBKIT_SEED_FAILURE stage=\(stage) status=\(status) settled=\(settled) timedOut=\(timedOut) domain=\(detail.domain) code=\(detail.code)")
            }
            print("WEBKIT_SEED_EVIDENCE_RETAINED")
            throw error
        }
        do {
            let current = try directory(rootURL); defer { close(current) }
            var held = stat(), named = stat()
            guard fstat(root, &held) == 0, fstat(current, &named) == 0,
                  held.st_dev == named.st_dev, held.st_ino == named.st_ino else { throw refused("Seed cleanup directory changed") }
            try FileManager.default.removeItem(at: rootURL)
        } catch {
            let detail = diagnostic(error)
            print("WEBKIT_SEED_EXCHANGE_CLEANUP_FAILED domain=\(detail.domain) code=\(detail.code)")
            throw error
        }
    }
}

// AppKit launch is process-global. Other tests construct windows, so exercise
// this lifecycle in its own process, like the existing native editing checks.
MainActor.assumeIsolated {
    let arguments = Array(CommandLine.arguments.dropFirst())
    if arguments.count == 2, arguments[0] == WebKitFirstStopDiagnostic.mode {
        WebKitFirstStopDiagnostic.enter(driver: arguments[1])
    }
    if Array(CommandLine.arguments.dropFirst()) == [WebKitProfileCheck.mode] {
        WebKitProfileCheck.enter()
    }
    guard CommandLine.arguments.count == 1,
          ProcessInfo.processInfo.environment[WebKitProfileCheck.requestVariable] == nil else {
        fputs("Unknown native check mode.\n", stderr); exit(2)
    }
    let application = NSApplication.shared
    var launchNotifications = 0
    let observer = NotificationCenter.default.addObserver(
        forName: NSApplication.didFinishLaunchingNotification,
        object: application, queue: nil
    ) { _ in launchNotifications += 1 }
    defer { NotificationCenter.default.removeObserver(observer) }

    precondition(PackageApplication.shared === application)
    precondition(application.activationPolicy() == .regular)
    precondition(PackageApplication.shared === application)

    func modalEntry(waitForLaunch: Bool) {
        let alert = NSAlert()
        alert.messageText = "Amplifier installer launch check"
        alert.addButton(withTitle: "Cancel")
        let deadline = Date(timeIntervalSinceNow: waitForLaunch ? 2 : 0.05)
        let timer = Timer(timeInterval: 0.01, repeats: true) { _ in
            MainActor.assumeIsolated {
                if (waitForLaunch && launchNotifications != 0) || Date() >= deadline {
                    precondition(application.modalWindow === alert.window)
                    application.abortModal()
                }
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate(); alert.window.orderOut(nil) }
        precondition(alert.runModal() == .abort,
                     "The owned modal check must end through its bounded cancellation")
    }
    // Match the Installer's actual entry. A Foundation-only RunLoop does not
    // dispatch AppKit's application events like NSAlert's modal event loop.
    modalEntry(waitForLaunch: true)
    precondition(launchNotifications == 1,
                 "Package modal entry must complete AppKit launch exactly once; observed \(launchNotifications)")
    precondition(PackageApplication.shared === application)
    modalEntry(waitForLaunch: false)
    precondition(launchNotifications == 1,
                 "Another package alert must reuse the completed application launch")

    @MainActor func decision(defaultButton: Int, finalKey: UInt16, expected: NSApplication.ModalResponse) {
        let alert = NSAlert(); alert.messageText = "Owned installer decision check"
        alert.addButton(withTitle: "Open Amplifier"); alert.addButton(withTitle: "Done")
        var ticks = 0
        @MainActor func key(_ code: UInt16, repeated: Bool) -> NSEvent {
            let text = code == 53 ? "\u{1b}" : code == 76 ? "\u{3}" : "\r"
            return NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: alert.window.windowNumber, context: nil, characters: text,
                charactersIgnoringModifiers: text, isARepeat: repeated, keyCode: code)!
        }
        let timer = Timer(timeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated {
                ticks += 1
                precondition(application.modalWindow === alert.window)
                if ticks == 1 {
                    // Observe AppKit's actual modal configuration before any
                    // synthetic decision; never emit titles or responder text.
                    let defaultCell = alert.window.defaultButtonCell
                    let defaultIndex = defaultCell.flatMap { cell in alert.buttons.firstIndex { $0.cell === cell } }
                    let responder = alert.window.firstResponder
                    let responderIndex = alert.buttons.firstIndex { $0 === responder }
                    let responderKind = responder == nil ? "none" : responder is NSButton ? "button"
                        : responder is NSTextView ? "text-editor" : responder is NSView ? "view" : "other"
                    let buttons = alert.buttons.enumerated().map { index, button -> [String: Any] in
                        let equivalent = button.keyEquivalent
                        return ["index": index,
                            "keyEquivalent": equivalent.isEmpty ? "none" : equivalent == "\r" ? "return"
                                : equivalent == "\u{1b}" ? "escape" : "other",
                            "modifierMask": button.keyEquivalentModifierMask.rawValue,
                            "enabled": button.isEnabled]
                    }
                    let facts: [String: Any] = ["phase": "first-modal-tick", "applicationActive": application.isActive,
                        "defaultCell": defaultIndex.map { String($0) } ?? (defaultCell == nil ? "none" : "other"),
                        "firstResponderKind": responderKind,
                        "firstResponderRelation": responderIndex.map { "button-\($0)" }
                            ?? (responder == nil ? "none" : responder === alert.window ? "window" : "other"),
                        "buttons": buttons]
                    let record = try! JSONSerialization.data(withJSONObject: facts, options: .sortedKeys)
                    FileHandle.standardError.write(Data("MODAL_CONFIGURATION: ".utf8) + record + Data("\n".utf8))
                }
                if ticks <= 2 {
                    for code in [UInt16(36), 76, 53] {
                        precondition(PackageApplication.decisionEvent(key(code, repeated: true),
                            alert: alert, cancelButton: 1) == nil, "The product handler must consume held decisions without choosing an action")
                    }
                } else if ticks == 3 {
                    let button = alert.buttons[defaultButton]
                    precondition(alert.window.defaultButtonCell != nil
                        && alert.window.defaultButtonCell === button.cell && button.isEnabled,
                        "The displayed modal alert must retain the selected enabled default cell")
                    let event = key(finalKey, repeated: false)
                    let forwarded = PackageApplication.decisionEvent(event, alert: alert, cancelButton: 1)
                    if finalKey == 53 {
                        precondition(forwarded == nil, "Fresh Escape must use the product handler's Cancel action")
                    } else {
                        precondition(forwarded === event, "Fresh Return and Enter must pass through the product handler unchanged")
                        // Default-button actions and key-equivalent lookup are
                        // distinct AppKit paths. Exercise the selected button's
                        // normal action here, not physical Return dispatch.
                        button.performClick(nil)
                    }
                } else if ticks >= 20 { application.abortModal() }
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        // Match userInstall's activation request. The hosted executable can
        // remain inactive: qualify the product handler, displayed default cell
        // and native action, not WindowServer/local-monitor keyboard delivery.
        application.activate(ignoringOtherApps: true)
        let result = PackageApplication.present(alert, defaultButton: defaultButton, cancelButton: 1)
        precondition(ticks >= 3 && result == expected,
                     "The selected native default action or product Escape handler must return its normal modal result: default=\(defaultButton), key=\(finalKey), ticks=\(ticks), actual=\(result.rawValue), expected=\(expected.rawValue), active=\(application.isActive)")
        precondition(!alert.window.isVisible && application.modalWindow == nil)
    }
    decision(defaultButton: 0, finalKey: 36, expected: .alertFirstButtonReturn)
    decision(defaultButton: 0, finalKey: 76, expected: .alertFirstButtonReturn)
    decision(defaultButton: 0, finalKey: 53, expected: .alertSecondButtonReturn)
    decision(defaultButton: 1, finalKey: 36, expected: .alertSecondButtonReturn)
    decision(defaultButton: 1, finalKey: 76, expected: .alertSecondButtonReturn)
    decision(defaultButton: 1, finalKey: 53, expected: .alertSecondButtonReturn)

    var channelDecisions: [ReleaseChannel] = []
    let channels = PackageChannelChoice(selected: .preview) { channelDecisions.append($0) }
    let summary = channels.view.arrangedSubviews[0] as! NSTextField
    let change = channels.view.arrangedSubviews[1] as! NSPopUpButton
    precondition(channels.selected == .preview && summary.stringValue == "Channel: Preview")
    precondition(change.itemTitles == ["Change…", "Recommended", "Preview", "Experimental"],
                 "The plan displays its actual channel and offers only the three canonical choices")
    change.selectItem(at: 2); application.sendAction(change.action!, to: change.target, from: change)
    precondition(channelDecisions.isEmpty, "Selecting the actual channel keeps the original plan open")
    change.selectItem(at: 3); application.sendAction(change.action!, to: change.target, from: change)
    precondition(channelDecisions == [.experimental] && summary.stringValue == "Channel: Preview",
                 "A channel choice requests a new plan without claiming a different recipe is already confirmed")

    func progressIsClosed() {
        precondition(application.modalWindow == nil)
        precondition(!application.windows.contains {
            $0.identifier?.rawValue == "packageSetupProgress" && $0.isVisible
        }, "Progress must close after the original operation settles")
    }
    // Bound this isolated check if a completion cannot reach the modal loop.
    DispatchQueue.global().asyncAfter(deadline: .now() + 15) { _exit(124) }
    let began = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
    let invocations = InvocationCount()
    var started = false, ticks = 0, duplicateRefusals = 0
    let heartbeat = Timer(timeInterval: 0.01, repeats: true) { _ in
        MainActor.assumeIsolated {
            if !started { started = began.wait(timeout: .now()) == .success }
            guard started else { return }
            ticks += 1
            precondition(application.modalWindow?.identifier?.rawValue == "packageSetupProgress")
            precondition(application.modalWindow?.isVisible == true)
            if ticks == 1 {
                // A modal interruption must not complete or repeat setup.
                application.abortModal()
            } else if ticks == 2 {
                do {
                    _ = try PackageApplication.perform { () -> Int in
                        preconditionFailure("A second setup must never begin")
                    }
                    preconditionFailure("Reentrant setup must be refused")
                } catch { duplicateRefusals += 1 }
            } else if ticks == 3 { release.signal() }
        }
    }
    RunLoop.main.add(heartbeat, forMode: .modalPanel)
    do {
        let result = try PackageApplication.perform {
            precondition(!Thread.isMainThread, "Setup must not block the AppKit thread")
            invocations.increment(); began.signal()
            guard release.wait(timeout: .now() + 3) == .success else { throw ProgressCheckFailure.stalled }
            return 42
        }
        precondition(result == 42 && invocations.value == 1 && ticks >= 3 && duplicateRefusals == 1,
                     "The modal event loop must progress while one original operation is blocked")
    } catch { preconditionFailure("Responsive setup check failed: \(error)") }
    heartbeat.invalidate(); progressIsClosed()

    // Completion can arrive before the modal event loop starts. Success and
    // failure must both close progress and preserve the one original outcome.
    do {
        let result = try PackageApplication.perform { 17 }
        precondition(result == 17)
    } catch { preconditionFailure("Immediate completion was lost") }
    progressIsClosed()
    let failures = InvocationCount()
    do {
        _ = try PackageApplication.perform { () -> Int in
            failures.increment(); throw ProgressCheckFailure.expected
        }
        preconditionFailure("The original setup error must propagate")
    } catch ProgressCheckFailure.expected {
        precondition(failures.value == 1, "An error must not retry the operation")
    } catch { preconditionFailure("The original error was replaced") }
    progressIsClosed()
    do { _ = try PackageApplication.perform { 18 } }
    catch { preconditionFailure("Settled failure must release the presentation guard") }
    progressIsClosed()

    func plan(action: String?, channel: ReleaseChannel, version: String,
              installedVersion: String?, token: String, requiresPrivateFolder: Bool = false) -> BootstrapPlan {
        let frame: [String: Any] = ["schemaVersion": 1, "event": "plan", "token": token,
            "action": action.map { $0 as Any } ?? NSNull(), "channel": channel.rawValue,
            "version": version, "installedVersion": installedVersion.map { $0 as Any } ?? NSNull(),
            "canConfirm": action != nil, "requiresPrivateFolder": requiresPrivateFolder,
            "message": "The selected Amplifier version is ready to set up."]
        return try! BootstrapPlan(data: JSONSerialization.data(withJSONObject: frame))
    }
    @MainActor func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants($0) }
    }
    // Drive the production completion alert without a service, credential or
    // permission effect. Admission/reopen remains in InstalledAppHandoff tests.
    for (stopped, offered, enabled, response) in [
        (false, true, true, NSApplication.ModalResponse.alertFirstButtonReturn),
        (false, true, false, .alertFirstButtonReturn),
        (true, true, true, .alertSecondButtonReturn),
        (true, true, false, .alertSecondButtonReturn),
        (false, false, false, .alertFirstButtonReturn),
        (true, false, false, .alertSecondButtonReturn),
        (false, true, true, .abort)
    ] {
        var inspected = false
        let timer = Timer(timeInterval: 0.02, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let window = application.modalWindow,
                      window.identifier?.rawValue == "packageSetupCompletion" else { return }
                let views = descendants(window.contentView!)
                let buttons = views.compactMap { $0 as? NSButton }
                let open = buttons.first { $0.title == "Open Amplifier" }!
                let done = buttons.first { $0.title == "Done" }!
                precondition(window.defaultButtonCell === (stopped ? done.cell : open.cell))
                let computer = buttons.first { $0.identifier?.rawValue == "packageComputerSetupChoice" }
                precondition((computer != nil) == offered)
                if let computer {
                    precondition(computer.state == .on && computer.isEnabled)
                    if !enabled { computer.performClick(nil) }
                    precondition(computer.state == (enabled ? .on : .off))
                }
                inspected = true
                if response == .abort { application.abortModal() }
                else { (response == .alertFirstButtonReturn ? open : done).performClick(nil) }
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        let result = PackageApplication.finishInstallation(ready: !stopped, stopped: stopped,
                                                          offerComputerSetup: offered)
        timer.invalidate()
        precondition(inspected && application.modalWindow == nil)
        precondition(result.open == (response == .alertFirstButtonReturn))
        precondition(result.computerAccess == (offered && response != .abort ? enabled : nil),
                     "Only an actual completion choice can save computer access; repair and interruption supply none")
    }
    @MainActor func checkPlan(_ window: NSWindow, action: String, version: String,
                              installedVersion: String?, channel: ReleaseChannel,
                              requiresPrivateFolder: Bool = false) -> (NSButton, NSButton, NSPopUpButton) {
        precondition(window.identifier?.rawValue == "packageSetupPlan")
        precondition(!application.windows.contains {
            $0.identifier?.rawValue == "packageSetupProgress" && $0.isVisible
        }, "Progress must unwind before the plan alert starts")
        let views = descendants(window.contentView!)
        let buttons = views.compactMap { $0 as? NSButton }
        let forwardTitle = requiresPrivateFolder ? "Make private and continue" : action
        let forward = buttons.first { $0.title == forwardTitle }!
        let cancel = buttons.first { $0.title == "Cancel" }!
        precondition(forward.isEnabled && window.defaultButtonCell === forward.cell,
                     "The backend's actual action must be the displayed enabled default")
        let texts = views.compactMap { ($0 as? NSTextField)?.stringValue }
        precondition(texts.contains("\(action) for installer-check") && texts.contains("Channel: \(channel.title)"))
        let detail = texts.first { $0.contains("Version: \(version)") }!
        precondition(detail.contains("all users of this Mac"),
                     "Account and trust scope belong to the actual-action confirmation")
        if let installedVersion { precondition(detail.contains("Installed version: \(installedVersion)")) }
        else { precondition(!detail.contains("Installed version:")) }
        let chooser = views.compactMap { $0 as? NSPopUpButton }.first!
        precondition(chooser.itemTitles == ["Change…", "Recommended", "Preview", "Experimental"])
        return (forward, cancel, chooser)
    }

    let account = try! IntendedAccount(uid: 501, gid: 20, name: "installer-check", home: "/Users/installer-check")
    let initialPlan = plan(action: "install", channel: .recommended, version: "1.2.3",
                           installedVersion: nil, token: String(repeating: "a", count: 32))
    let changedPlan = plan(action: "update", channel: .preview, version: "1.2.4",
                           installedVersion: "1.2.2", token: String(repeating: "b", count: 32))
    let planInvocations = InvocationCount(), decisions = InvocationCount()
    let confirmed = DispatchSemaphore(value: 0), finishPlan = DispatchSemaphore(value: 0)
    var firstPlanTicks = 0, changedPlanTicks = 0, confirmedProgressTicks = 0, planReentryRefusals = 0
    var hasConfirmed = false
    let planTimer = Timer(timeInterval: 0.02, repeats: true) { _ in
        MainActor.assumeIsolated {
            guard let window = application.modalWindow else { return }
            if window.identifier?.rawValue == "packageSetupProgress" {
                if !hasConfirmed { hasConfirmed = confirmed.wait(timeout: .now()) == .success }
                if hasConfirmed {
                    confirmedProgressTicks += 1
                    if confirmedProgressTicks == 3 { finishPlan.signal() }
                }
                return
            }
            let isInitial = changedPlanTicks == 0 && firstPlanTicks < 2
            let controls = checkPlan(window, action: isInitial ? "Install Amplifier" : "Update Amplifier",
                version: isInitial ? "1.2.3" : "1.2.4", installedVersion: isInitial ? nil : "1.2.2",
                channel: isInitial ? .recommended : .preview)
            if isInitial { firstPlanTicks += 1 } else { changedPlanTicks += 1 }
            if (isInitial && firstPlanTicks == 1) || (!isInitial && changedPlanTicks == 1) {
                do {
                    _ = try PackageApplication.perform(account: account) { _ -> Int in
                        preconditionFailure("A confirmation must not admit a second setup operation")
                    }
                    preconditionFailure("The setup guard must remain held across plans")
                } catch { planReentryRefusals += 1 }
            }
            if isInitial && firstPlanTicks == 1 {
                controls.2.selectItem(at: 1)
                application.sendAction(controls.2.action!, to: controls.2.target, from: controls.2)
                precondition(application.modalWindow === window,
                             "Choosing the same channel must not consume the current plan")
            } else if isInitial && firstPlanTicks == 2 {
                controls.2.selectItem(at: 2)
                application.sendAction(controls.2.action!, to: controls.2.target, from: controls.2)
            } else if !isInitial && changedPlanTicks == 2 { controls.0.performClick(nil) }
        }
    }
    RunLoop.main.add(planTimer, forMode: .modalPanel)
    do {
        let result = try PackageApplication.perform(account: account) { decide in
            precondition(!Thread.isMainThread)
            planInvocations.increment()
            let firstDecision = try decide(initialPlan)
            precondition(firstDecision == .chooseChannel(.preview))
            decisions.increment()
            let secondDecision = try decide(changedPlan)
            precondition(secondDecision == .confirm)
            decisions.increment(); confirmed.signal()
            guard finishPlan.wait(timeout: .now() + 3) == .success else { throw ProgressCheckFailure.stalled }
            return 73
        }
        precondition(result == 73 && planInvocations.value == 1 && decisions.value == 2
            && firstPlanTicks == 2 && changedPlanTicks == 2 && confirmedProgressTicks >= 3
            && planReentryRefusals == 2,
            "Channel changes must use one responsive original operation and one response per displayed plan")
    } catch { preconditionFailure("Plan confirmation check failed: \(error)") }
    planTimer.invalidate(); progressIsClosed()

    let repairPlan = plan(action: "repair", channel: .experimental, version: "1.2.4",
                          installedVersion: "1.2.4", token: String(repeating: "c", count: 32))
    let cancelledInvocations = InvocationCount(), cancelledEffects = InvocationCount()
    var cancelTicks = 0
    let cancelTimer = Timer(timeInterval: 0.02, repeats: true) { _ in
        MainActor.assumeIsolated {
            guard let window = application.modalWindow,
                  window.identifier?.rawValue == "packageSetupPlan" else { return }
            let controls = checkPlan(window, action: "Repair Amplifier", version: "1.2.4",
                                     installedVersion: "1.2.4", channel: .experimental)
            cancelTicks += 1
            if cancelTicks == 2 { controls.1.performClick(nil) }
        }
    }
    RunLoop.main.add(cancelTimer, forMode: .modalPanel)
    do {
        let result = try PackageApplication.perform(account: account) { decide in
            cancelledInvocations.increment()
            let decision = try decide(repairPlan)
            if decision == .confirm { cancelledEffects.increment() }
            precondition(decision == .cancel)
            return "cancelled"
        }
        precondition(result == "cancelled" && cancelledInvocations.value == 1
            && cancelledEffects.value == 0 && cancelTicks == 2,
            "Cancel must return only the original pre-effect decision, with no second setup")
    } catch { preconditionFailure("Plan cancellation check failed: \(error)") }
    cancelTimer.invalidate(); progressIsClosed()

    // The UI consumes this offered permission; it never discovers or changes
    // folder permissions itself. A new channel gets a new, unconsented plan.
    let privateFolderPlan = plan(action: "update", channel: .preview, version: "1.2.4",
        installedVersion: "1.2.2", token: String(repeating: "e", count: 32), requiresPrivateFolder: true)
    let ordinaryFolderPlan = plan(action: "update", channel: .recommended, version: "1.2.3",
        installedVersion: "1.2.2", token: String(repeating: "f", count: 32))
    for replan in [false, true] {
        let folderInvocations = InvocationCount(), folderDecisions = InvocationCount()
        var changedChannel = false
        let folderTimer = Timer(timeInterval: 0.02, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let window = application.modalWindow,
                      window.identifier?.rawValue == "packageSetupPlan" else { return }
                let controls = checkPlan(window, action: "Update Amplifier",
                    version: changedChannel ? "1.2.3" : "1.2.4", installedVersion: "1.2.2",
                    channel: changedChannel ? .recommended : .preview, requiresPrivateFolder: !changedChannel)
                if replan && !changedChannel {
                    changedChannel = true
                    controls.2.selectItem(at: 1)
                    application.sendAction(controls.2.action!, to: controls.2.target, from: controls.2)
                } else { controls.0.performClick(nil) }
            }
        }
        RunLoop.main.add(folderTimer, forMode: .modalPanel)
        do {
            let result = try PackageApplication.perform(account: account) { decide in
                folderInvocations.increment()
                let first = try decide(privateFolderPlan); folderDecisions.increment()
                if replan {
                    precondition(first == .chooseChannel(.recommended))
                    let next = try decide(ordinaryFolderPlan); folderDecisions.increment()
                    precondition(next == .confirm, "A channel change must not carry earlier folder consent")
                    return next
                }
                precondition(first == .confirmPrivateFolder,
                             "Only the explicitly named folder action may return folder consent")
                return first
            }
            precondition(result == (replan ? .confirm : .confirmPrivateFolder)
                && folderInvocations.value == 1 && folderDecisions.value == (replan ? 2 : 1))
        } catch { preconditionFailure("Offered folder consent check failed: \(error)") }
        folderTimer.invalidate(); progressIsClosed()
    }

    let removal = try! RemovalPlan(data: JSONSerialization.data(withJSONObject: [
        "schemaVersion": 1, "event": "plan", "token": String(repeating: "a", count: 32),
        "ok": true, "kind": "consumer", "status": "planned", "action": "remove",
        "root": "/example/install", "home": "/example/data",
        "plan": ["schemaVersion": 1, "identity": String(repeating: "b", count: 64)],
        "canRemove": true, "deleteData": false, "canDeleteData": true,
        "softwarePaths": ["/example/install/bootstrap"], "dataPaths": ["/example/data/sessions.db"],
        "retainedPaths": ["/example/shared", "/example/workspace"], "scope": "per-user-host",
        "nativeApplicationRemoved": false, "message": "Remove only this account’s host.",
        "deleteDataMessage": "Only the listed local app database and session settings are optional. Shared history stays."
    ]), root: "/example/install", home: "/example/data")
    for scenario in ["cancel", "keep", "delete-cancel", "delete-confirm", "abort"] {
        var planShown = 0, confirmationShown = 0
        let timer = Timer(timeInterval: 0.01, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let window = application.modalWindow else { return }
                let buttons = descendants(window.contentView!).compactMap { $0 as? NSButton }
                if window.identifier?.rawValue == "packageRemovalPlan" {
                    planShown += 1
                    let cancel = buttons.first { $0.title == "Cancel" }!
                    let remove = buttons.first { $0.title == "Remove host" }!
                    let data = buttons.first { $0.identifier?.rawValue == "packageRemovalData" }!
                    precondition(data.state == .off && window.defaultButtonCell === cancel.cell,
                                 "Removal must keep data and default to Cancel")
                    if scenario == "abort" { application.abortModal() }
                    else if scenario == "cancel" { cancel.performClick(nil) }
                    else {
                        if scenario.hasPrefix("delete-") { data.state = .on }
                        remove.performClick(nil)
                    }
                } else if window.identifier?.rawValue == "packageRemovalDataConfirmation" {
                    confirmationShown += 1
                    let cancel = buttons.first { $0.title == "Cancel" }!
                    precondition(window.defaultButtonCell === cancel.cell)
                    if scenario == "delete-confirm" {
                        buttons.first { $0.title == "Delete listed records and remove" }!.performClick(nil)
                    } else { cancel.performClick(nil) }
                }
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        do {
            let answer = try PackageApplication.performRemoval(account: account) { decide in try decide(removal) }
            let expected: RemovalPlan.Decision = scenario == "keep" ? .keepData : scenario == "delete-confirm" ? .deleteLocalRecords : .cancel
            precondition(answer == expected && planShown == 1 && confirmationShown == (scenario.hasPrefix("delete-") ? 1 : 0),
                         "Only explicit double confirmation can authorize deleting the listed records")
        } catch { preconditionFailure("Removal presentation failed: \(error)") }
        timer.invalidate(); progressIsClosed()
    }

    // Exercise only the real app-owned confirmations. These synthetic offers
    // invoke no software removal, settings cleanup, OS approval or service.
    let softwareOffer = try! SoftwareRemovalOffer(token: String(repeating: "d", count: 32), uid: 501)
    for scenario in ["cancel", "checked-cancel", "abort", "keep", "toggle-off", "cleanup-unavailable",
                     "clear-cancel", "clear-abort", "clear-confirm"] {
        let canClearNativeSettings = scenario != "cleanup-unavailable"
        var firstShown = 0, secondShown = 0, timedOut = false
        let deadline = Date(timeIntervalSinceNow: 5)
        let timer = Timer(timeInterval: 0.01, repeats: true) { _ in
            MainActor.assumeIsolated {
                if Date() >= deadline { timedOut = true; application.abortModal(); return }
                guard let window = application.modalWindow else { return }
                let dialogKind: String
                switch window.identifier?.rawValue {
                case "sharedSoftwareRemoval": dialogKind = "shared-software"
                case "sharedSoftwareRemovalSettingsConfirmation": dialogKind = "clear-native-settings"
                default: preconditionFailure("Unexpected modal in the shared software removal check")
                }
                let views = descendants(window.contentView!)
                let buttons = views.compactMap { $0 as? NSButton }
                let texts = views.compactMap { ($0 as? NSTextField)?.stringValue }.joined(separator: "\n")
                let cancel = buttons.first { $0.title == "Cancel" }!
                let equivalent = cancel.keyEquivalent
                let facts: [String: Any] = ["dialogKind": dialogKind, "scenario": scenario,
                    "defaultCellRelation": window.defaultButtonCell == nil ? "none"
                        : window.defaultButtonCell === cancel.cell ? "cancel" : "other",
                    "cancelEnabled": cancel.isEnabled,
                    "cancelKeyEquivalent": equivalent.isEmpty ? "none" : equivalent == "\r" ? "return"
                        : equivalent == "\u{1b}" ? "escape" : "other"]
                let record = try! JSONSerialization.data(withJSONObject: facts, options: .sortedKeys)
                FileHandle.standardError.write(Data("SOFTWARE_REMOVAL_MODAL_CONFIGURATION: ".utf8) + record + Data("\n".utf8))
                precondition(window.defaultButtonCell != nil && window.defaultButtonCell === cancel.cell && cancel.isEnabled,
                             "Both shared removal choices must retain the displayed enabled Cancel default cell")
                if window.identifier?.rawValue == "sharedSoftwareRemoval" {
                    firstShown += 1
                    precondition(firstShown == 1 && secondShown == 0)
                    let remove = buttons.first { $0.title == "Remove for All Accounts" }!
                    let clear = buttons.first { $0.identifier?.rawValue == "sharedSoftwareRemovalSettings" }!
                    precondition(clear.state == .off && clear.isEnabled == canClearNativeSettings && remove.isEnabled
                        && window.defaultButtonCell !== remove.cell && remove.keyEquivalent.isEmpty,
                        "Native settings cleanup must begin unchecked; removal cannot become the default")
                    precondition(Set(buttons.filter { !$0.isHidden }.map(\.title)) == [
                        "Cancel", "Remove for All Accounts", "Also clear my native app settings and browser sign-ins"
                    ], "The displayed decision must not add an undisclosed acknowledgment control")
                    precondition(texts.contains("for every account") && texts.contains("Shared certificate trust stays")
                        && texts.contains("does not remove your host or its chats"))
                    if !canClearNativeSettings {
                        precondition(texts.contains("Pending or unconfirmed native messages")
                            && texts.contains("Native settings will stay in this account"))
                        clear.performClick(nil)
                        precondition(clear.state == .off && application.modalWindow === window,
                                     "Unavailable cleanup cannot be selected or block software-only removal")
                    }
                    if scenario.hasPrefix("clear-") || scenario == "checked-cancel" || scenario == "toggle-off" {
                        clear.performClick(nil)
                        precondition(clear.state == .on && application.modalWindow === window,
                                     "Checking the optional setting is not confirmation")
                    }
                    if scenario == "toggle-off" {
                        clear.performClick(nil)
                        precondition(clear.state == .off && application.modalWindow === window)
                    }
                    if scenario == "abort" { application.abortModal() }
                    else if scenario == "cancel" || scenario == "checked-cancel" { cancel.performClick(nil) }
                    else { remove.performClick(nil) }
                } else if window.identifier?.rawValue == "sharedSoftwareRemovalSettingsConfirmation" {
                    secondShown += 1
                    precondition(firstShown == 1 && secondShown == 1 && scenario.hasPrefix("clear-"))
                    let clear = buttons.first { $0.title == "Clear My Settings and Remove" }!
                    precondition(clear.isEnabled && window.defaultButtonCell !== clear.cell && clear.keyEquivalent.isEmpty)
                    precondition(Set(buttons.filter { !$0.isHidden }.map(\.title)) == ["Cancel", "Clear My Settings and Remove"])
                    precondition(texts.contains("for this account") && texts.contains("Pending or unconfirmed native messages and drafts prevent this option")
                        && texts.contains("Accepted native reply records may be cleared")
                        && texts.contains("host chats, workspaces, downloads, other browsers, remote grants and other accounts stay"))
                    if scenario == "clear-abort" { application.abortModal() }
                    else if scenario == "clear-confirm" { clear.performClick(nil) }
                    else { cancel.performClick(nil) }
                } else { preconditionFailure("Unexpected modal in the shared software removal check") }
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        let answer = PackageApplication.confirmSoftwareRemoval(softwareOffer, canClearNativeSettings: canClearNativeSettings)
        timer.invalidate()
        let confirmed = ["keep", "toggle-off", "cleanup-unavailable", "clear-confirm"].contains(scenario)
        precondition(!timedOut && firstShown == 1 && secondShown == (scenario.hasPrefix("clear-") ? 1 : 0)
            && application.modalWindow == nil && answer.schemaVersion == 1 && answer.token == softwareOffer.token)
        precondition(answer.removeForAllAccounts == confirmed && answer.clearNativeSettings == (scenario == "clear-confirm"),
                     "Only both actual confirmations can authorize native settings cleanup; cancellation carries no consent")
    }

    let unavailablePlan = plan(action: nil, channel: .recommended, version: "1.2.3",
                               installedVersion: nil, token: String(repeating: "d", count: 32))
    do {
        _ = try PackageApplication.perform(account: account) { decide in try decide(unavailablePlan) }
        preconditionFailure("A nonconfirmable plan cannot become a forward action")
    } catch { }
    progressIsClosed()
    precondition(launchNotifications == 1)
    print("PASS: package launch, native default-button configuration/action and decision handler, canonical action/channel confirmation, offered folder consent, shared software removal and separate unchecked native settings confirmations, same-operation channel re-plan/cancellation and responsive progress with cleanup; physical Return/Enter delivery and foreground keyboard admission not exercised")
}
