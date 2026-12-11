import AppKit
import Darwin
import WebKit
import CryptoKit
import ClientCore
import HostProcess
@testable import WorkspaceKit

private enum ProgressCheckFailure: Error { case expected, stalled }
private final class InvocationCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); defer { lock.unlock() }; count += 1 }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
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
        let inventory = WorkspaceWindows()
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
                let before = Set(await inventory.fetchProfileIdentifiers())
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
                let after = Set(await inventory.fetchProfileIdentifiers())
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
        checkpoint("initial-inventory", parent: true)
        let preexisting = Set(await inventory.fetchProfileIdentifiers())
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
            let seeded = Set(await inventory.fetchProfileIdentifiers())
            guard owned.isSubset(of: seeded), preexisting.isSubset(of: seeded) else {
                throw refused("The parent cannot observe both seeded identifiers in its unchanged namespace")
            }
            var removed: [UUID] = []
            let manager = WorkspaceWindows(fetchProfileIdentifiers: {
                let identifiers = await inventory.fetchProfileIdentifiers()
                return identifiers.filter { owned.contains($0) }
            }, removeProfile: {
                guard owned.contains($0), !removed.contains($0) else { throw refused("Removal exceeded the exact seed scope") }
                removed.append($0)
                try await WKWebsiteDataStore.remove(forIdentifier: $0)
            })
            stage = "profile-removal"
            try await manager.clearNamedBrowserProfiles()
            stage = "removal-readback"
            let after = Set(await inventory.fetchProfileIdentifiers())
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

// Run these two roles consecutively against the same installed-package
// message_interactions_ui_server fixture. This is deliberately check-only:
// it uses the real page and restart owners, but does not pretend to exercise
// AppController or Sparkle. The fixture supplies its synthetic session cookie.
@MainActor private enum WorkspaceRestartCheck {
    static let mode = "--workspace-restart-check"
    static let readinessMode = "--workspace-view-readiness-check"
    struct Request: Decodable {
        let service: RegisteredService
        let cookie: String
        let hostPID: Int32
        let appVersion, appRevision, clientBuild, nonce: String
    }
    struct Host: Codable, Equatable {
        let pid: Int32
        let birthSeconds, birthMicroseconds: Int64
        let instance, revision, version, clientBuild, history: String
    }
    struct View: Codable {
        let id, client, session, draft, anchor: String
        let offset: Double
    }
    struct Seed: Codable {
        let requestDigest: String
        let pid: Int32
        let host: Host
        let profile: UUID
        let views: [View]
    }
    struct Failure: Error { let stage: String }
    static func require(_ condition: Bool, _ stage: String) throws {
        if !condition { throw Failure(stage: stage) }
    }
    static func requireFixtureCookie(_ cookie: HTTPCookie, in store: WKWebsiteDataStore) async throws {
        let cookies: [HTTPCookie] = await withCheckedContinuation { done in
            store.httpCookieStore.getAllCookies { done.resume(returning: $0) }
        }
        try require(cookies.contains {
            $0.name == cookie.name && $0.value == cookie.value
                && $0.domain == cookie.domain && $0.path == cookie.path
        }, "fixture-cookie-readback")
    }
    static func digest(_ value: Data) -> String {
        SHA256.hash(data: value).map { String(format: "%02x", $0) }.joined()
    }
    static func enter(_ arguments: [String]) -> Never {
        let readiness = Array(arguments.dropFirst()) == [readinessMode]
        guard readiness || (arguments.count == 4 && ["seed", "restore"].contains(arguments[2])) else {
            fputs("Use --workspace-restart-check seed|restore private-request.json\n", stderr); exit(2)
        }
        // A stalled renderer or fixture is a failed original, never a retry.
        DispatchQueue.global().asyncAfter(deadline: .now() + 180) {
            fputs("WORKSPACE_RESTART_CHECK_FAILED stage=deadline\n", stderr); _exit(124)
        }
        _ = PackageApplication.shared
        Task { @MainActor in
            do {
                if readiness {
                    try await checkViewReadiness()
                    print("WORKSPACE_RESTART_CHECK_PASS role=view-readiness")
                } else {
                    try await run(role: arguments[2], requestURL: URL(fileURLWithPath: arguments[3]))
                    print("WORKSPACE_RESTART_CHECK_PASS role=\(arguments[2])")
                }
                exit(0)
            } catch {
                // Synthetic text and the session cookie stay out of CI output.
                print("WORKSPACE_RESTART_CHECK_FAILED stage=\((error as? Failure)?.stage ?? "native-or-fixture")")
                exit(1)
            }
        }
        NSApplication.shared.run()
        exit(1)
    }
    static func json(_ request: Request, path: String) async throws -> [String: Any] {
        let origin = try WorkspaceDestination(service: request.service).url
        var query = URLRequest(url: origin.appendingPathComponent(path))
        query.timeoutInterval = 10
        query.setValue("Bearer fixture-browser-control-token", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: query)
        try require((response as? HTTPURLResponse)?.statusCode == 200 && response.url == query.url, "fixture-response")
        guard let result = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure(stage: "fixture-json") }
        return result
    }
    static func host(_ request: Request) async throws -> Host {
        // Read the existing process birth identity; never start/stop the host.
        var process = amplifier_software_use()
        var path = [CChar](repeating: 0, count: 4096)
        let status = amplifier_process_identity(request.hostPID, &path, 4096, &process)
        try require(status == 0 && process.pid == request.hostPID && process.uid == getuid(), "host-process")
        let health = try await json(request, path: "api/health")
        let build = try await json(request, path: "build.json")
        let source = try await json(request, path: "fixture/message-source")
        try require(health["ok"] as? Bool == true && health["version"] as? String == request.appVersion
                    && health["revision"] as? String == request.appRevision && build["id"] as? String == request.clientBuild,
                    "paired-package-identity")
        guard let instance = health["instanceId"] as? String, !instance.isEmpty,
              let sessions = source["sessions"] as? [[String: Any]], !sessions.isEmpty,
              let sends = source["sends"] as? [Any], sends.isEmpty,
              let edits = source["edits"] as? [Any], edits.isEmpty else { throw Failure(stage: "fixture-effects") }
        return Host(pid: request.hostPID, birthSeconds: Int64(process.start_seconds),
                    birthMicroseconds: Int64(process.start_microseconds), instance: instance,
                    revision: request.appRevision, version: request.appVersion, clientBuild: request.clientBuild,
                    history: digest(try JSONSerialization.data(withJSONObject: sessions, options: .sortedKeys)))
    }
    static func script(_ page: WKWebView, _ source: String, _ arguments: [String: Any] = [:]) async throws -> Any? {
        try await withCheckedThrowingContinuation { continuation in
            page.callAsyncJavaScript(source, arguments: arguments, in: nil, in: .page) { result in
                continuation.resume(with: result.map { $0 as Any? })
            }
        }
    }
    static func until(_ stage: String, _ ready: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < deadline {
            if try await ready() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw Failure(stage: stage)
    }
    static func controllers(_ service: RegisteredService) -> [WorkspaceWindow] {
        NSApp.orderedWindows.compactMap { $0.windowController as? WorkspaceWindow }
            .filter { !$0.closed && $0.destination.matches(service) }
    }
    static let observe = """
        return JSON.stringify((() => {
        const state = window.amplifier?.getState(), pane = document.querySelector('.a-messages');
        const input = document.querySelector('[role="textbox"][aria-label="Message Amplifier"]');
        if (!state?.client?.historyScope || !pane || !input || !window.amplifierViewLifecycle) return null;
        const top = pane.getBoundingClientRect().top;
        const row = [...pane.querySelectorAll('[data-message-id]')].find(n => !n.closest('[hidden]') && n.getBoundingClientRect().bottom > top);
        if (!row || pane.scrollHeight <= pane.clientHeight + 100) return null;
        return {id:window.amplifierView.id, client:state.client.id, session:state.selectedSessionId,
            draft:input.textContent, anchor:row.dataset.messageId, offset:row.getBoundingClientRect().top-top};
        })());
        """
    static func decodeView(_ value: Any?) throws -> View? {
        // WebKit's not-ready null is valid JSON, not an object for Foundation
        // to re-serialize. Decode the explicit wire text without an ObjC
        // exception escaping the check's ordinary failure handling.
        guard let text = value as? String else { throw Failure(stage: "view-encoding") }
        return try JSONDecoder().decode(View?.self, from: Data(text.utf8))
    }
    static func view(_ page: WKWebView) async throws -> View? {
        // Opening a window does not establish a loaded WebKit document. Keep
        // that readiness boundary separate from the strict observation wire.
        guard let document = page.url, !page.isLoading else { return nil }
        let value: Any?
        do { value = try await script(page, observe) }
        catch {
            if page.isLoading || page.url != document { return nil }
            throw error
        }
        guard !page.isLoading, page.url == document else { return nil }
        if !(value is String) {
            let kind = value == nil ? "missing" : (value is NSNull ? "null" : "non-text")
            print("WORKSPACE_RESTART_OBSERVATION value=\(kind) loading=false hasURL=true")
        }
        return try decodeView(value)
    }
    static func restoreDiagnostic(_ expected: View, _ actual: View?, url: URL?, loading: Bool) -> String {
        let page: String
        switch url?.path {
        case nil: page = "none"
        case "", "/": page = "root"
        case "/login": page = "login"
        default: page = "other"
        }
        func number(_ value: Double?) -> String {
            guard let value, value.isFinite else { return "none" }
            return String(value)
        }
        // Only comparisons and geometry leave the check, never view/client/chat
        // identities, draft text, URLs, cookies or arbitrary error descriptions.
        return "WORKSPACE_RESTART_COMPARISON ready=\(actual != nil)"
            + " sameView=\(actual?.id == expected.id) sameChat=\(actual?.session == expected.session)"
            + " sameDraft=\(actual?.draft == expected.draft) sameAnchor=\(actual?.anchor == expected.anchor)"
            + " expectedOffset=\(number(expected.offset)) actualOffset=\(number(actual?.offset))"
            + " offsetDelta=\(number(actual.map { $0.offset - expected.offset })) loading=\(loading) page=\(page)"
    }
    static func checkViewDecoding() throws {
        let waiting = try decodeView("null")
        precondition(waiting == nil)
        let ready = try decodeView(#"{"id":"view","client":"client","session":"chat","draft":"unsent","anchor":"message","offset":3.25}"#)
        precondition(ready?.id == "view" && ready?.client == "client" && ready?.session == "chat"
                     && ready?.draft == "unsent" && ready?.anchor == "message" && ready?.offset == 3.25)
        let invalidValues: [Any?] = [nil, NSNull(), true, [String: Any](), "true", "7", #""scalar""#, "{}", "not-json"]
        for invalid in invalidValues {
            var refused = false
            do { _ = try decodeView(invalid) } catch { refused = true }
            precondition(refused, "Malformed observation must be an ordinary failed check")
        }
        let expected = View(id: "private-view", client: "private-client", session: "private-chat",
                            draft: "private-draft", anchor: "private-anchor", offset: 3.25)
        let missing = restoreDiagnostic(expected, nil, url: nil, loading: true)
        precondition(missing == "WORKSPACE_RESTART_COMPARISON ready=false sameView=false sameChat=false"
                     + " sameDraft=false sameAnchor=false expectedOffset=3.25 actualOffset=none offsetDelta=none loading=true page=none")
        let resumed = View(id: expected.id, client: "new-private-client", session: expected.session,
                           draft: expected.draft, anchor: expected.anchor, offset: expected.offset)
        let matching = restoreDiagnostic(expected, resumed,
            url: URL(string: "https://workspace.example.test/?chat=private-chat"), loading: false)
        precondition(matching == "WORKSPACE_RESTART_COMPARISON ready=true sameView=true sameChat=true"
                     + " sameDraft=true sameAnchor=true expectedOffset=3.25 actualOffset=3.25 offsetDelta=0.0 loading=false page=root")
        let changed = View(id: expected.id, client: "new-private-client", session: "another-private-chat",
                           draft: "another-private-draft", anchor: expected.anchor, offset: 10)
        let mismatch = restoreDiagnostic(expected, changed,
            url: URL(string: "https://workspace.example.test/login?token=private-token"), loading: false)
        precondition(mismatch == "WORKSPACE_RESTART_COMPARISON ready=true sameView=true sameChat=false"
                     + " sameDraft=false sameAnchor=true expectedOffset=3.25 actualOffset=10.0 offsetDelta=6.75 loading=false page=login")
        let other = restoreDiagnostic(expected, changed,
            url: URL(string: "https://workspace.example.test/private-path?token=private-token"), loading: false)
        precondition(other.hasSuffix("page=other"))
        precondition([missing, matching, mismatch, other].allSatisfy { !$0.contains("private") && !$0.contains("example.test") })
    }
    // A held in-memory navigation makes the loading boundary deterministic;
    // no host, account profile, cookie, network server or installed app is used.
    @MainActor private final class ReadinessDocument: NSObject, WKURLSchemeHandler {
        private(set) var pending: (any WKURLSchemeTask)?
        func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
            precondition(pending == nil)
            pending = urlSchemeTask
        }
        func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) { pending = nil }
        func complete(_ url: URL) throws {
            guard let task = pending, task.request.url == url else { throw Failure(stage: "readiness-request") }
            pending = nil
            let body = Data("<!doctype html><title>View readiness check</title>".utf8)
            task.didReceive(URLResponse(url: url, mimeType: "text/html", expectedContentLength: body.count,
                                        textEncodingName: "utf-8"))
            task.didReceive(body)
            task.didFinish()
        }
    }
    static func checkViewReadiness() async throws {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let document = ReadinessDocument()
        configuration.setURLSchemeHandler(document, forURLScheme: "amplifier-readiness")
        let page = WKWebView(frame: NSRect(x: 0, y: 0, width: 480, height: 320), configuration: configuration)
        defer { page.stopLoading() }
        guard let cookie = HTTPCookie(properties: [.domain: "workspace.example.test", .path: "/",
            .name: "synthetic-restart", .value: "check-only"]) else { throw Failure(stage: "readiness-cookie") }
        var missingCookieRefused = false
        do { try await requireFixtureCookie(cookie, in: page.configuration.websiteDataStore) }
        catch let failure as Failure { missingCookieRefused = failure.stage == "fixture-cookie-readback" }
        try require(missingCookieRefused, "readiness-missing-cookie-refused")
        await configuration.websiteDataStore.httpCookieStore.setCookie(cookie)
        try await requireFixtureCookie(cookie, in: page.configuration.websiteDataStore)
        try require(page.url == nil && !page.isLoading, "readiness-initial-state")
        try require(try await view(page) == nil, "readiness-before-document")
        let url = URL(string: "amplifier-readiness://fixture/document")!
        page.load(URLRequest(url: url))
        try await until("readiness-navigation-started") { document.pending != nil && page.isLoading }
        try require(try await view(page) == nil, "readiness-during-navigation")
        try document.complete(url)
        try await until("readiness-navigation-finished") { page.url == url && !page.isLoading }
        let wire = try await script(page, observe)
        try require(wire as? String == "null", "readiness-loaded-json-text")
        try require(try await view(page) == nil, "readiness-client-not-ready")
        _ = try await script(page, """
            document.body.innerHTML = '<div class="a-messages" style="height:100px;overflow:auto">'
                + '<div data-message-id="message" style="height:1000px">Synthetic history</div></div>'
                + '<div role="textbox" aria-label="Message Amplifier">Unsent boundary check</div>';
            window.amplifier = {getState:()=>({client:{historyScope:'fixture',id:'client'},selectedSessionId:'chat'})};
            window.amplifierView = {id:'view'}; window.amplifierViewLifecycle = {};
            return true;
            """)
        guard let ready = try await view(page) else { throw Failure(stage: "readiness-loaded-view") }
        try require(ready.id == "view" && ready.client == "client" && ready.session == "chat"
                    && ready.draft == "Unsent boundary check" && ready.anchor == "message", "readiness-view-fields")
        _ = try await script(page, "JSON.stringify = () => false; return true;")
        var refused = false
        do { _ = try await view(page) }
        catch let failure as Failure { refused = failure.stage == "view-encoding" }
        try require(refused, "readiness-malformed-loaded-result")
    }
    static func run(role: String, requestURL: URL) async throws {
        let input = try Data(contentsOf: requestURL)
        let request = try JSONDecoder().decode(Request.self, from: input)
        let destination = try WorkspaceDestination(service: request.service)
        try require(destination.url.scheme == "http" && destination.url.host == "127.0.0.1"
                    && destination.url.port != nil && !request.cookie.isEmpty
                    && ViewRestartReceipt.identifier(request.nonce), "synthetic-request")
        let suite = "Amplifier-workspace-restart-check." + request.nonce
        guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(stage: "defaults") }
        let receiptURL = requestURL.deletingLastPathComponent().appendingPathComponent("workspace-restart-seed.json")
        let profile = WorkspaceWindow.profileIdentifier(destination)
        let manager = WorkspaceWindows(); manager.update([request.service])
        let original = try await host(request)
        if role == "seed" {
            let existingProfiles = await manager.fetchProfileIdentifiers()
            try require(defaults.persistentDomain(forName: suite) == nil
                        && !FileManager.default.fileExists(atPath: receiptURL.path)
                        && !existingProfiles.contains(profile), "fresh-synthetic-state")
            // Only fixture authentication is seeded. Drafts, selection and
            // reading state go through the actual client's public UI owners.
            guard let cookie = HTTPCookie(properties: [.domain: "127.0.0.1", .path: "/",
                .name: "amplifier_unified_session", .value: request.cookie, .expires: Date(timeIntervalSinceNow: 3600)])
            else { throw Failure(stage: "fixture-cookie") }
            // WebKit's cookie store does not retain its owning data store.
            // Keep this named store alive until the actual windows own it.
            let fixtureStore = WKWebsiteDataStore(forIdentifier: profile)
            defer { withExtendedLifetime(fixtureStore) {} }
            await fixtureStore.httpCookieStore.setCookie(cookie)
            try await requireFixtureCookie(cookie, in: fixtureStore)
            let source = try await json(request, path: "fixture/message-source")
            guard let sessions = source["sessions"] as? [[String: Any]],
                  let session = sessions.first(where: { (($0["messages"] as? [Any])?.count ?? 0) > 20 }),
                  let sessionID = session["id"] as? String else { throw Failure(stage: "seeded-history") }
            var views: [View] = []
            for index in 0..<2 {
                manager.open(request.service, chat: sessionID, newWindow: true)
                guard let controller = controllers(request.service).first(where: { candidate in
                    !views.contains { $0.id == candidate.restartState().activeViewID }
                }) else { throw Failure(stage: "new-window") }
                let page = controller.webView
                try await requireFixtureCookie(cookie, in: page.configuration.websiteDataStore)
                try await until("client-ready") { try await view(page)?.session == sessionID }
                let draft = "Unsent native restart check \(index)"
                _ = try await script(page, """
                    const input = document.querySelector('[role="textbox"][aria-label="Message Amplifier"]');
                    input.focus();
                    if (!input.isContentEditable || !document.execCommand('insertText', false, draft)) throw Error('Fixture editor is not editable');
                    const pane = document.querySelector('.a-messages');
                    pane.dispatchEvent(new WheelEvent('wheel', {bubbles:true, deltaY:-400}));
                    pane.scrollTop = (pane.scrollHeight-pane.clientHeight) * fraction;
                    pane.dispatchEvent(new Event('scroll'));
                    await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
                    return true;
                    """, ["draft": draft, "fraction": index == 0 ? 0.3 : 0.6])
                try await until("draft-and-reading") {
                    guard let observed = try await view(page) else { return false }
                    return observed.draft == draft && observed.session == sessionID
                }
                guard let observed = try await view(page) else { throw Failure(stage: "view-observation") }
                views.append(observed)
            }
            try require(Set(views.map(\.id)).count == 2 && Set(views.map(\.client)).count == 2, "distinct-view-identities")
            let prepared = await manager.prepareRestart(defaults: defaults)
            try require(prepared.isReady, "production-prepare")
            try require(manager.readyToExit && manager.commitRestart(), "production-commit")
            try require(try await host(request) == original, "host-unchanged-after-prepare")
            let seed = Seed(requestDigest: digest(input), pid: getpid(), host: original, profile: profile, views: views)
            try JSONEncoder().encode(seed).write(to: receiptURL, options: .withoutOverwriting)
            // exit(0) ends this native process. No close/stop/restart command
            // reaches the host, and no browser lifecycle replacement is used.
        } else {
            let seed = try JSONDecoder().decode(Seed.self, from: Data(contentsOf: receiptURL))
            try require(seed.requestDigest == digest(input) && seed.pid != getpid() && seed.host == original
                        && seed.profile == profile && seed.views.count == 2, "original-seed-and-host")
            try require(kill(seed.pid, 0) == -1 && errno == ESRCH, "seed-process-exited")
            try require(try manager.restoreRestart(defaults: defaults), "production-restore")
            let windows = controllers(request.service)
            try require(windows.count == 2 && defaults.data(forKey: WorkspaceRestartState.defaultsKey) == nil, "restored-windows")
            for expected in seed.views {
                guard let controller = windows.first(where: { $0.restartState().activeViewID == expected.id })
                else { throw Failure(stage: "restored-view-identity") }
                controller.show()
                var observed: View?
                do {
                    try await until("restored-draft-selection-reading") {
                        observed = try await view(controller.webView)
                        guard let actual = observed else { return false }
                        return actual.id == expected.id && actual.session == expected.session && actual.draft == expected.draft
                            && actual.anchor == expected.anchor && abs(actual.offset-expected.offset) <= 3
                    }
                } catch let failure as Failure where failure.stage == "restored-draft-selection-reading" {
                    print(restoreDiagnostic(expected, observed, url: controller.webView.url, loading: controller.webView.isLoading))
                    throw failure
                }
            }
            try require(try await host(request) == original, "host-and-history-unchanged-after-restore")
            defaults.removePersistentDomain(forName: suite)
            try require(defaults.synchronize(), "defaults-cleanup")
            try JSONSerialization.data(withJSONObject: ["passed": true, "twoProcesses": true, "windows": 2,
                "hostUnchanged": true, "historyUnchanged": true, "draftsRestored": true,
                "readingRestored": true, "modelCalls": 0, "sparkleQualified": false], options: .sortedKeys)
                .write(to: requestURL.deletingLastPathComponent().appendingPathComponent("workspace-restart-result.json"), options: .withoutOverwriting)
            // Named WebKit data is retained until this process exits, then
            // removed by the disposable account's existing cleanup owner.
        }
    }
}

// AppKit launch is process-global. Other tests construct windows, so exercise
// this lifecycle in its own process, like the existing native editing checks.
MainActor.assumeIsolated {
    if let mode = CommandLine.arguments.dropFirst().first,
       [WorkspaceRestartCheck.mode, WorkspaceRestartCheck.readinessMode].contains(mode) {
        WorkspaceRestartCheck.enter(CommandLine.arguments)
    }
    if Array(CommandLine.arguments.dropFirst()) == [WebKitProfileCheck.mode] {
        WebKitProfileCheck.enter()
    }
    guard CommandLine.arguments.count == 1,
          ProcessInfo.processInfo.environment[WebKitProfileCheck.requestVariable] == nil else {
        fputs("Unknown native check mode.\n", stderr); exit(2)
    }
    try! WorkspaceRestartCheck.checkViewDecoding()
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
