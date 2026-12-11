#if os(macOS)
import Foundation
import CryptoKit
import ClientCore
import Darwin

/// Native first-run adapter. Unified's installed setup owns all host lifecycle
/// decisions. This adapter never resolves packages or replaces a host itself.
public enum HostSetupRunner {
    public struct RecoveryOutcome {
        public let result: HostRecoveryResult
        public let observed: Bool
        public let ready: Bool
    }
    public struct Connection: Decodable {
        public let ok: Bool
        public let origin: String?
        public let digest: String?
        public let comparisonCode: String?
        public let trust: String?
        public let message: String?
    }
    private struct LocalBrowserPreview: Decodable {
        let schemaVersion: Int
        let action: String
        let ok: Bool
        let trust: String
        let root, home, origin, installationId, stableName, caFingerprint, leafFingerprint: String?
        let port: Int?
        let message: String?
    }
    static var target: String {
        #if arch(arm64)
        return "darwin-aarch64"
        #else
        return "darwin-x86_64"
        #endif
    }
    static var support: URL? { Bundle.main.resourceURL?.appendingPathComponent("Host", isDirectory: true) }
    public static var available: Bool {
        guard let support else { return false }
        return FileManager.default.fileExists(atPath: support.appendingPathComponent("delivery.json").path)
    }
    static var destination: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Amplifier Host", isDirectory: true)
    }
    public static var defaultInstallation: URL {
        if available { return destination }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Amplifier", isDirectory: true)
    }
    public enum ServiceCommand: String, Sendable { case start, stop, restart }

    /// Presence is not ownership or readiness. A damaged record still goes to
    /// observation/repair instead of offering a second fresh installation.
    public static func installationExists(at root: URL) -> Bool {
        var value = stat()
        return lstat(root.appendingPathComponent("consumer-installation.json").path, &value) == 0
    }
    private struct InstalledEntry: Decodable {
        let schemaVersion: Int
        let kind, root, phase, launcher: String
    }
    private static func declaredLauncher(_ root: URL) throws -> URL {
        guard root.isFileURL, root.path != "/", root.standardizedFileURL.path == root.path else { throw HostSetupError.invalidPackage }
        for url in [root, root.appendingPathComponent("bin")] {
            var value = stat()
            guard lstat(url.path, &value) == 0, value.st_uid == getuid(), value.st_mode & 0o022 == 0,
                  value.st_mode & S_IFMT == S_IFDIR else { throw HostSetupError.invalidPackage }
        }
        let record = root.appendingPathComponent("consumer-installation.json")
        let descriptor = Darwin.open(record.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw HostSetupError.invalidPackage }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var held = stat(), named = stat()
        guard fstat(descriptor, &held) == 0, held.st_mode & S_IFMT == S_IFREG,
              held.st_uid == getuid(), held.st_nlink == 1, held.st_mode & 0o077 == 0,
              held.st_size <= 1_048_576 else { throw HostSetupError.invalidPackage }
        let data = try handle.read(upToCount: 1_048_577) ?? Data()
        guard data.count <= 1_048_576, lstat(record.path, &named) == 0,
              named.st_dev == held.st_dev, named.st_ino == held.st_ino,
              named.st_mode == held.st_mode, named.st_uid == held.st_uid, named.st_nlink == 1,
              named.st_size == held.st_size,
              let entry = try? JSONDecoder().decode(InstalledEntry.self, from: data),
              entry.schemaVersion == 1, entry.kind == "packaged-posix-host", entry.phase == "complete",
              entry.root == root.path, HostSetupResult.acceptsLauncher(entry.launcher, root: root)
        else { throw HostSetupError.invalidPackage }
        // The installed command validates the complete receipt, payload and
        // authenticated service. Native code only selects its exact transport.
        return URL(fileURLWithPath: entry.launcher)
    }
    static func installedLauncher(_ root: URL) throws -> URL {
        let launcher = try declaredLauncher(root)
        var value = stat()
        guard lstat(launcher.path, &value) == 0, value.st_uid == getuid(), value.st_mode & 0o022 == 0,
              value.st_mode & S_IFMT == S_IFREG else { throw HostSetupError.invalidPackage }
        guard FileManager.default.isExecutableFile(atPath: launcher.path) else { throw HostSetupError.invalidPackage }
        return launcher
    }
    /// This is only a transport to the installed lifecycle owner. No launchd
    /// parsing, task registration, control-token reading or PID signaling.
    public static func observeInstalled(at root: URL) throws -> InstalledHostSnapshot {
        let launcher = try installedLauncher(root)
        return try installedCall(root: root) { stage in
            let (code, data) = try run(launcher, ["--consumer-setup-observe"], directory: stage, timeout: 30)
            guard code == 0 else { throw HostSetupError.incomplete("This Mac's Amplifier could not be checked. Open its installer to repair it.") }
            let result = try InstalledHostSnapshot(data: data, root: root)
            guard result.launcher == launcher else { throw HostSetupError.invalidPackage }
            return result
        }
    }
    public static func service(_ command: ServiceCommand, installation: ManagedLocalInstallation) throws -> InstalledHostSnapshot {
        let root = URL(fileURLWithPath: installation.root, isDirectory: true)
        let before = try observeInstalled(at: root)
        guard before.installation == installation, before.registered else { throw CompanionError.changedService }
        if command == .start && before.ready || command == .stop && before.stopped { return before }
        guard before.ready || before.stopped else {
            throw HostSetupError.incomplete("Amplifier is still changing state. Check its status before trying again.")
        }
        return try installedCall(root: root) { stage in
            let launcher = try installedLauncher(root)
            guard launcher == before.launcher else { throw CompanionError.changedService }
            let (code, _) = try run(launcher, ["service", command.rawValue, "--json"], directory: stage, timeout: 90)
            let after = try observeInstalled(at: root)
            guard after.installation == installation, after.launcher == launcher else { throw CompanionError.changedService }
            guard code == 0, (command == .stop ? after.stopped : after.ready) else {
                throw HostSetupError.incomplete("Amplifier has not confirmed the change. Check its status; the action will not be repeated automatically.")
            }
            return after
        }
    }
    public static func maintenance(installation: ManagedLocalInstallation, check: Bool = false,
                                   request: InstalledMaintenanceRequest? = nil) throws -> Data {
        let root = URL(fileURLWithPath: installation.root, isDirectory: true)
        let observed = try observeInstalled(at: root)
        guard observed.installation == installation, observed.registered,
              request == nil || request?.installation == installation else { throw CompanionError.changedService }
        return try installedCall(root: root) { stage in
            let launcher = try installedLauncher(root)
            guard launcher == observed.launcher else { throw CompanionError.changedService }
            let arguments: [String]
            if let request { arguments = ["update", "--json", "--request-id", request.id] }
            else if check { arguments = ["update", "--check", "--json"] }
            else { arguments = ["service", "status", "--json"] }
            let (_, data) = try run(launcher, arguments, directory: stage, timeout: 45)
            // The installed owner carries refusal/unknown facts in JSON. No
            // second command follows an uncertain or rejected submission.
            return data
        }
    }
    /// Read the saved preference through the same exact installed owner, even
    /// while stopped. This command does not resolve a catalog or start a service.
    public static func channel(installation: ManagedLocalInstallation) throws -> Data {
        let root = URL(fileURLWithPath: installation.root, isDirectory: true)
        let before = try observeInstalled(at: root)
        guard before.installation == installation, before.registered else { throw CompanionError.changedService }
        return try installedCall(root: root) { stage in
            let launcher = try installedLauncher(root)
            guard launcher == before.launcher else { throw CompanionError.changedService }
            let (code, data) = try run(launcher, ["channel", "--json"], directory: stage, timeout: 30)
            let after = try observeInstalled(at: root)
            guard after.installation == installation, after.launcher == launcher, after.registered else {
                throw CompanionError.changedService
            }
            guard code == 0 else {
                throw HostSetupError.incomplete("This installation’s update channel is unavailable. No desktop update was started.")
            }
            return data
        }
    }
    /// A closed continuation through the exact installed owner. Native code
    /// carries no control token and never calls Reach or asks for OS grants.
    public static func computerSetup(_ handoff: InstalledAppHandoff,
                                     mode: InstalledComputerSetup.Mode) throws -> InstalledComputerSetupResult {
        try computerSetup(handoff, mode: mode, observe: observeInstalled,
            execute: { try run($0, $1, directory: $2, timeout: $3) })
    }
    static func computerSetup(_ handoff: InstalledAppHandoff, mode: InstalledComputerSetup.Mode,
        observe: (URL) throws -> InstalledHostSnapshot,
        execute: (URL, [String], URL, Double) throws -> (Int32, Data)) throws -> InstalledComputerSetupResult {
        guard handoff.canContinueComputerSetup, let setup = handoff.computerSetup else { throw HostSetupError.invalidPackage }
        let installation = handoff.installation, root = URL(fileURLWithPath: installation.root, isDirectory: true)
        let request = try setup.request(installation: installation, mode: mode)
        let launcher = try installedLauncher(root), before = try observe(root)
        guard before.installation == installation, before.launcher == launcher, before.registered, before.ready else {
            throw HostSetupError.incomplete("Open Amplifier normally before checking this Mac’s browser and app access. No access request was repeated.")
        }
        return try installedCall(root: root) { stage in
            let file = stage.appendingPathComponent("computer-setup.json")
            try privateWrite(request, to: file)
            let (code, data) = try execute(launcher, ["--consumer-computer-setup", file.path], stage,
                                          mode == .connect ? 45 : 30)
            guard code == 0 else {
                throw HostSetupError.incomplete("Browser and app access has no confirmed result. Open Amplifier again to check the original request; it will not be repeated automatically.")
            }
            let result = try InstalledComputerSetupResult(data: data, installation: installation, requestId: setup.requestId)
            let after = try observe(root)
            guard after.installation == installation, after.launcher == launcher, after.registered, after.ready else {
                throw CompanionError.changedService
            }
            return result
        }
    }
    private static func installedCall<T>(root: URL, operation: (URL) throws -> T) throws -> T {
        let files = FileManager.default
        let stage = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("Amplifier-Service-" + UUID().uuidString)
        try files.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { if !files.fileExists(atPath: stage.appendingPathComponent("keep-for-recovery").path) { try? files.removeItem(at: stage) } }
        return try operation(stage)
    }
    private static func hash(_ file: URL) throws -> String {
        let input = try FileHandle(forReadingFrom: file); defer { try? input.close() }
        var hash = SHA256()
        while let data = try input.read(upToCount: 1_048_576), !data.isEmpty { hash.update(data: data) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    private static func read(_ file: URL, limit: Int) throws -> Data {
        let facts = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard facts.isRegularFile == true, facts.isSymbolicLink != true, let size = facts.fileSize, size <= limit else { throw HostSetupError.invalidPackage }
        return try Data(contentsOf: file)
    }
    private static func privateWrite(_ data: Data, to url: URL) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600]) else { throw HostSetupError.invalidPackage }
    }
    /// Transient trust/verification helpers have their own contained process
    /// group. Host installation and service supervision never use this path.
    private static func runTransient(_ executable: URL, _ arguments: [String], directory: URL,
                                     pidFile: URL? = nil, timeout: Double = 240) throws -> (Int32, Data) {
        let log = directory.appendingPathComponent(UUID().uuidString + ".log")
        try privateWrite(Data(), to: log)
        do {
            let status = try TransientHelper.run(executable, arguments, directory: directory, log: log, pidFile: pidFile, timeout: timeout)
            return (status, try read(log, limit: 1_048_576))
        } catch {
            try privateWrite(Data(), to: directory.appendingPathComponent("keep-for-recovery"))
            throw error
        }
    }
    private static func verifyBrowserCertificate(_ certificate: URL, hostname: String) throws -> Bool {
        do {
            return try runTransient(URL(fileURLWithPath: "/usr/bin/security"),
                ["verify-cert", "-c", certificate.path, "-p", "ssl", "-s", hostname],
                directory: certificate.deletingLastPathComponent(), timeout: 20).0 == 0
        } catch {
            throw HostSetupError.trustCheckRequired("macOS has not finished checking this connection. Check again to see its result.")
        }
    }
    /// Runs off the main actor, without shell expansion or inherited Python settings.
    private static func run(_ executable: URL, _ arguments: [String], directory: URL, timeout: Double = 240) throws -> (Int32, Data) {
        let log = directory.appendingPathComponent(UUID().uuidString + ".log")
        try privateWrite(Data(), to: log)
        let output = try FileHandle(forWritingTo: log); defer { try? output.close() }
        let process = Process(); process.executableURL = executable; process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        for key in environment.keys where key.hasPrefix("PYTHON") { environment.removeValue(forKey: key) }
        environment["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        process.environment = environment; process.currentDirectoryURL = directory
        process.standardInput = FileHandle.nullDevice; process.standardOutput = output; process.standardError = output
        let ended = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in ended.signal() }
        try process.run()
        if ended.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            _ = ended.wait(timeout: .now() + 5)
            // Keep this stage if a helper has not ended; never remove files
            // underneath an uncertain setup operation or imply it was undone.
            if process.isRunning { try privateWrite(Data(), to: directory.appendingPathComponent("keep-for-recovery")) }
            throw HostSetupError.incomplete("Setup has not confirmed its result. Your files are kept. Check Amplifier's status before trying again.")
        }
        try output.synchronize()
        return (process.terminationStatus, try read(log, limit: 1_048_576))
    }
    public static func recover() throws -> RecoveryOutcome {
        try recover(destination: destination, support: support)
    }
    /// Recovery runs from the new signed download, before asking the old
    /// launcher to validate its payload. It never starts or replaces a service.
    static func recover(destination: URL, support: URL?,
                        execute customExecute: ((URL, [String], URL) throws -> (Int32, Data))? = nil) throws -> RecoveryOutcome {
        let execute = customExecute ?? { try run($0, $1, directory: $2) }
        let files = FileManager.default
        let root = destination.standardizedFileURL
        let launcher = try declaredLauncher(root)
        guard files.fileExists(atPath: launcher.path) else {
            throw HostSetupError.incomplete("No existing Amplifier installation was found. This download repairs an existing installation; it does not install Amplifier.")
        }
        guard let support else { throw HostSetupError.unavailable }
        let selection = try HostPayload(data: read(support.appendingPathComponent("delivery.json"), limit: 16_384), target: target)
        let archive = support.appendingPathComponent("host.zip")
        let manifest = support.appendingPathComponent("host.manifest.json")
        guard try hash(archive) == selection.archiveSHA256,
              try hash(manifest) == selection.manifestSHA256 else { throw HostSetupError.invalidPackage }
        let stage = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("Amplifier-Recovery-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { if !files.fileExists(atPath: stage.appendingPathComponent("keep-for-recovery").path) { try? files.removeItem(at: stage) } }
        let extracted = stage.appendingPathComponent("payload", isDirectory: true)
        let unpack = try execute(URL(fileURLWithPath: "/usr/bin/ditto"), ["-x", "-k", archive.path, extracted.path], stage)
        guard unpack.0 == 0, try hash(extracted.appendingPathComponent("bundle.json")) == selection.manifestSHA256 else {
            throw HostSetupError.invalidPackage
        }
        let output = try execute(extracted.appendingPathComponent("python/bin/python3.13"),
            ["-B", "-I", "-m", "amplifier_web.consumer_recovery", "--installation", root.path], stage)
        let result = try HostRecoveryResult(data: output.1, destination: root)
        guard output.0 == 0, result.ok else {
            throw HostSetupError.incomplete(result.message ?? "Recovery could not confirm its result. Your existing installation is kept.")
        }
        // A successful repair and the old launcher's readiness are different
        // outcomes. Never retry a completed repair merely because the app is off.
        do {
            let observed = try execute(launcher, ["--consumer-setup-observe"], stage)
            guard observed.0 == 0,
                  let last = String(data: observed.1, encoding: .utf8)?.split(separator: "\n").last else {
                return RecoveryOutcome(result: result, observed: false, ready: false)
            }
            let status = try HostSetupResult(data: Data(last.utf8), destination: root)
            return RecoveryOutcome(result: result, observed: status.ok, ready: status.ready)
        } catch {
            return RecoveryOutcome(result: result, observed: false, ready: false)
        }
    }
    /// One verified payload per window. All installation discovery and changes
    /// go through the bundled owner; native code knows no legacy home paths.
    public final class SetupSession: @unchecked Sendable {
        private let lock = NSLock()
        private let root: URL
        private var operationRoot: URL
        private let support: URL?
        private let repairing: ManagedLocalInstallation?
        private let chooseFreshPort: () throws -> Int
        private let execute: (URL, [String], URL) throws -> (Int32, Data)
        private var stage: URL?
        private var payload: HostPayload?
        private var attemptedPreparation = false
        private struct CommandFailure: Decodable {
            let schemaVersion: Int
            let ok: Bool
            let status: String
            let message: String
        }

        public convenience init() { self.init(destination: HostSetupRunner.destination, support: HostSetupRunner.support) }
        public convenience init(repairing installation: ManagedLocalInstallation) {
            self.init(destination: URL(fileURLWithPath: installation.root), support: HostSetupRunner.support,
                      repairing: installation)
        }
        init(destination: URL, support: URL?,
             repairing: ManagedLocalInstallation? = nil,
             chooseFreshPort: @escaping () throws -> Int = { try FreshHostPort.choose() },
             execute: ((URL, [String], URL) throws -> (Int32, Data))? = nil) {
            self.root = destination.resolvingSymlinksInPath()
            self.operationRoot = self.root
            self.support = support
            self.repairing = repairing
            self.chooseFreshPort = chooseFreshPort
            self.execute = execute ?? { try run($0, $1, directory: $2) }
        }
        deinit {
            if let stage, !FileManager.default.fileExists(atPath: stage.appendingPathComponent("keep-for-recovery").path) {
                try? FileManager.default.removeItem(at: stage)
            }
        }
        private func preparePayload() throws -> (HostPayload, URL) {
            if let payload, let stage { return (payload, stage) }
            if let stage, FileManager.default.fileExists(atPath: stage.appendingPathComponent("keep-for-recovery").path) {
                throw HostSetupError.incomplete("The setup helper has not finished. Its files are kept; reopen setup after it finishes.")
            }
            guard let support else { throw HostSetupError.unavailable }
            let selection = try HostPayload(data: read(support.appendingPathComponent("delivery.json"), limit: 16_384), target: target)
            let archive = support.appendingPathComponent("host.zip")
            guard try hash(archive) == selection.archiveSHA256,
                  try hash(support.appendingPathComponent("host.manifest.json")) == selection.manifestSHA256 else {
                throw HostSetupError.invalidPackage
            }
            let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appendingPathComponent("Amplifier-Setup-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            stage = directory
            let extracted = directory.appendingPathComponent("payload", isDirectory: true)
            do {
                let unpack = try execute(URL(fileURLWithPath: "/usr/bin/ditto"), ["-x", "-k", archive.path, extracted.path], directory)
                guard unpack.0 == 0, try hash(extracted.appendingPathComponent("bundle.json")) == selection.manifestSHA256 else {
                    throw HostSetupError.invalidPackage
                }
            } catch {
                if !FileManager.default.fileExists(atPath: directory.appendingPathComponent("keep-for-recovery").path) {
                    try? FileManager.default.removeItem(at: directory); stage = nil
                }
                throw error
            }
            payload = selection
            return (selection, directory)
        }
        private func call(_ request: Data, stage: URL) throws -> (Int32, Data) {
            let command = stage.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: command, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            defer {
                if FileManager.default.fileExists(atPath: command.appendingPathComponent("keep-for-recovery").path) {
                    try? privateWrite(Data(), to: stage.appendingPathComponent("keep-for-recovery"))
                } else { try? FileManager.default.removeItem(at: command) }
            }
            let file = command.appendingPathComponent("request.json")
            try privateWrite(request, to: file)
            let output = try execute(stage.appendingPathComponent("payload/python/bin/python3.13"),
                ["-B", "-I", "-m", "amplifier_web.consumer_setup", "--request", file.path], command)
            guard let last = String(data: output.1, encoding: .utf8)?.split(separator: "\n").last else {
                throw HostSetupError.incomplete("The update has not confirmed its result. Check progress to see what happened.")
            }
            let data = Data(last.utf8)
            if output.0 != 0,
               let failure = try? JSONDecoder().decode(CommandFailure.self, from: data),
               failure.schemaVersion == 1, !failure.ok, failure.status == "setup-failed" {
                throw HostSetupError.incomplete(failure.message)
            }
            return (output.0, data)
        }
        public func discover() throws -> HostSetupDiscovery {
            lock.lock(); defer { lock.unlock() }
            let (_, stage) = try preparePayload()
            let request = try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "action": "discover", "destination": root.path])
            let output = try call(request, stage: stage)
            let found = try HostSetupDiscovery(data: output.1, destination: root)
            guard output.0 == 0 || !found.ok else { throw HostSetupError.invalidPackage }
            if let repairing {
                // The saved registration selects a root. Its included installer
                // owns repair admission even when the old launcher or browser
                // connection needs repair; neither is an extra prerequisite.
                guard found.kind == .consumer, found.root == repairing.root else { throw HostSetupError.invalidPackage }
            }
            operationRoot = URL(fileURLWithPath: found.root, isDirectory: true)
            return found
        }
        public func prepare(_ discovery: HostSetupDiscovery) throws -> HostSetupResult {
            lock.lock(); defer { lock.unlock() }
            guard ([.fresh, .script].contains(discovery.kind) || discovery.canRepair),
                  discovery.root == operationRoot.path,
                  discovery.operation == nil, !attemptedPreparation else {
                throw HostSetupError.incomplete("Check the existing update’s progress before starting anything else.")
            }
            if let repairing {
                guard discovery.kind == .consumer, discovery.root == repairing.root else { throw HostSetupError.invalidPackage }
            }
            let (payload, stage) = try preparePayload()
            guard let support else { throw HostSetupError.unavailable }
            let port: Int?
            if discovery.kind == .fresh {
                do { port = try chooseFreshPort() }
                catch {
                    throw HostSetupError.incomplete("Amplifier could not choose an available address on this Mac. Close Setup and try again. Setup did not stop any running apps.")
                }
            } else { port = nil }
            let request = try payload.request(archive: support.appendingPathComponent("host.zip"), destination: root,
                                               startup: discovery.kind == .fresh ? true : nil,
                                               selection: discovery.selection, port: port)
            // The probe is advisory. Unified persists the choice and owns the
            // actual bind; a missing response must never select again or replay.
            attemptedPreparation = true
            let output = try call(request, stage: stage)
            // The selection binds the requested destination; the owner resolves
            // an existing installation to its verified root in the result.
            let result = try HostSetupResult(data: output.1, destination: operationRoot)
            if !result.ok, result.operation == nil {
                throw HostSetupError.incomplete(result.message ?? "Setup could not prepare the update. Your existing installation is kept.")
            }
            guard result.operation != nil, output.0 == 0 || !result.ok else { throw HostSetupError.invalidPackage }
            return result
        }
        public func activate(_ operation: HostSetupOperation) throws -> HostSetupResult {
            try operationCall(.activate, operation: operation)
        }
        public func observe(_ operation: HostSetupOperation) throws -> HostSetupResult {
            try operationCall(.observe, operation: operation)
        }
        public func start(_ operation: HostSetupOperation) throws -> HostSetupResult {
            try operationCall(.start, operation: operation)
        }
        func localBrowserTrust(_ request: Data) throws -> (Int32, Data) {
            lock.lock(); defer { lock.unlock() }
            let (_, stage) = try preparePayload()
            return try call(request, stage: stage)
        }
        private func operationCall(_ action: HostSetupOperation.Action, operation: HostSetupOperation) throws -> HostSetupResult {
            lock.lock(); defer { lock.unlock() }
            guard operation.valid, operation.root == operationRoot.path else { throw HostSetupError.invalidPackage }
            let (_, stage) = try preparePayload()
            let output = try call(operation.request(action), stage: stage)
            let result = try HostSetupResult(data: output.1, destination: operationRoot)
            guard result.operation == operation, output.0 == 0 || !result.ok else { throw HostSetupError.invalidPackage }
            return result
        }
    }
    public static func allowLocalBrowser(_ result: HostSetupResult, retrySettled: Bool = false) throws {
        let material = try localBrowserMaterial(result)
        let ca = material.ca
        let verify: (URL, String) throws -> Bool = { file, hostname in
            try BrowserTrust.ready(root: ca, leaf: file, hostname: hostname, verifyLeaf: verifyBrowserCertificate)
        }
        try localBrowserOperation(material, retrySettled: retrySettled, verify: verify) { stage in
            let publicRoot = stage.appendingPathComponent("root.pem")
            try privateWrite(ca, to: publicRoot)
            guard try runTransient(URL(fileURLWithPath: "/usr/bin/security"),
                browserTrustArguments(certificate: publicRoot),
                directory: stage, pidFile: stage.appendingPathComponent("active.pid")).0 == 0,
                  try verify(stage.appendingPathComponent("server.pem"), material.hostname) else {
                throw HostSetupError.incomplete("Browser access was not confirmed.")
            }
        }
    }
    /// The online package shares this read-only policy for retained HTTPS.
    /// A failed check never authorizes an import or changes a saved origin.
    public static func existingBrowserTrust(root: Data, leaf: Data, hostname: String) throws -> Bool {
        let files = FileManager.default
        let stage = files.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("Amplifier-Trust-Check-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { if !files.fileExists(atPath: stage.appendingPathComponent("keep-for-recovery").path) { try? files.removeItem(at: stage) } }
        let certificate = stage.appendingPathComponent("leaf.pem")
        try privateWrite(leaf, to: certificate)
        return try BrowserTrust.ready(root: root, leaf: certificate, hostname: hostname, verifyLeaf: verifyBrowserCertificate)
    }
    struct LocalBrowserMaterial {
        let installationRoot: String
        let home: URL
        let ca: Data
        let leaf: Data
        let origin: String
        let hostname: String
    }
    static func localBrowserMaterial(_ result: HostSetupResult, expectedDestination: URL? = nil) throws -> LocalBrowserMaterial {
        guard result.ready, let savedRoot = result.root, let network = result.network,
              !network.retainsLoopbackHTTP, let hostname = network.hostname, let fingerprint = network.caFingerprint,
              expectedDestination == nil || savedRoot == expectedDestination!.resolvingSymlinksInPath().path,
              let home = result.homeDirectory else { throw HostSetupError.invalidPackage }
        _ = try launcherForOpen(result)
        let root = home.appendingPathComponent("config/tls", isDirectory: true)
        let ca = try read(root.appendingPathComponent("ca.crt"), limit: 32_768)
        let leaf = try read(root.appendingPathComponent("leaf.crt"), limit: 32_768)
        guard try certificateFingerprint(ca) == fingerprint else { throw HostSetupError.invalidPackage }
        return LocalBrowserMaterial(installationRoot: savedRoot, home: home, ca: ca, leaf: leaf,
                                    origin: network.origin, hostname: hostname)
    }
    static func localBrowserOperation(_ material: LocalBrowserMaterial, retrySettled: Bool,
                                      base: URL = TrustOperation.base,
                                      verify: (URL, String) throws -> Bool,
                                      validate: ((Data) throws -> (Int32, Data))? = nil,
                                      attempt: (URL) throws -> Void) throws {
        let operation = try TrustOperation(key: "local:" + material.installationRoot,
                                           hostname: material.hostname, certificate: material.leaf, base: base)
        try operation.perform(retrySettled: retrySettled, verify: verify, admitAttempt: {
            // Existing browser-compatible trust is read above without changing
            // it. Every NEW import still requires the canonical constrained offer.
            let identity: Data
            do {
                identity = try read(material.home.appendingPathComponent("config/consumer-network.json"), limit: 8192)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                // An older installation without consumer identity keeps its
                // existing browser setup. A failed validator is a different
                // problem and must not hide the connection action as though
                // this freshly installed host were already usable.
                throw HostSetupError.existingBrowserSetup
            }
            try validateLocalBrowserMaterial(material, identity: identity) { request in
                if let validate { return try validate(request) }
                return try SetupSession(destination: URL(fileURLWithPath: material.installationRoot),
                    support: support).localBrowserTrust(request)
            }
        }, attempt: attempt)
    }
    static func browserTrustArguments(certificate: URL) -> [String] {
        let keychain = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Keychains/login.keychain-db")
        return ["add-trusted-cert", "-r", "trustRoot", "-p", "ssl", "-k", keychain.path, certificate.path]
    }
    private static func certificateFingerprint(_ data: Data) throws -> String {
        guard let pem = String(data: data, encoding: .ascii),
              let der = Data(base64Encoded: pem.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined())
        else { throw HostSetupError.invalidPackage }
        return SHA256.hash(data: der).map { String(format: "%02X", $0) }.joined(separator: ":")
    }
    static func validateLocalBrowserMaterial(_ material: LocalBrowserMaterial, identity: Data,
                                            validate: (Data) throws -> (Int32, Data)) throws {
        guard let saved = try JSONSerialization.jsonObject(with: identity) as? [String: Any],
              let installationID = saved["installationId"] as? String,
              installationID.range(of: #"^[a-f0-9]{32}$"#, options: .regularExpression) != nil,
              let name = saved["stableName"] as? String,
              name == "amplifier-" + installationID + ".local",
              let port = saved["port"] as? Int, (1...65535).contains(port),
              ["https://localhost:\(port)", "https://\(name):\(port)"].contains(material.origin)
        else { throw HostSetupError.invalidPackage }
        let caFingerprint = try certificateFingerprint(material.ca)
        let leafFingerprint = try certificateFingerprint(material.leaf)
        let request = try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1, "action": "local-browser-trust", "root": material.installationRoot,
            "home": material.home.path, "origin": material.origin,
            "caFingerprint": caFingerprint, "leafFingerprint": leafFingerprint
        ], options: [.sortedKeys])
        let output = try validate(request)
        guard let last = String(data: output.1, encoding: .utf8)?.split(separator: "\n").last,
              let preview = try? JSONDecoder().decode(LocalBrowserPreview.self, from: Data(last.utf8)),
              preview.schemaVersion == 1, preview.action == "local-browser-trust", preview.trust == "not_requested"
        else { throw HostSetupError.invalidPackage }
        guard output.0 == 0, preview.ok else {
            throw HostSetupError.incomplete(preview.message ?? "This Mac’s secure connection could not be verified. Check the connection again.")
        }
        guard preview.root == material.installationRoot, preview.home == material.home.path,
              preview.origin == material.origin, preview.installationId == installationID,
              preview.stableName == name, preview.port == port,
              preview.caFingerprint == caFingerprint, preview.leafFingerprint == leafFingerprint
        else { throw HostSetupError.invalidPackage }
    }
    public static func open(_ result: HostSetupResult) throws {
        let process = Process(); process.executableURL = try launcherForOpen(result)
        process.arguments = ["open"]
        process.standardInput = FileHandle.nullDevice; process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run() // Existing owner-browser entry owns the sign-in handoff.
    }
    static func launcherForOpen(_ result: HostSetupResult) throws -> URL {
        guard result.ready, let root = result.root, root.hasPrefix("/"), root != "/", !root.utf8.contains(0),
              URL(fileURLWithPath: root).standardizedFileURL.path == root,
              let launcher = result.launcher,
              HostSetupResult.acceptsLauncher(launcher, root: URL(fileURLWithPath: root))
        else { throw HostSetupError.invalidPackage }
        return URL(fileURLWithPath: launcher)
    }
    /// Inspect or confirm a public connection file with the included host's
    /// canonical validator. No host is installed or started by this helper.
    public static func connection(_ data: Data, confirmedDigest: String? = nil, retrySettled: Bool = false) throws -> Connection {
        guard data.count <= 32_768, let support else { throw HostSetupError.invalidPackage }
        let selection = try HostPayload(data: read(support.appendingPathComponent("delivery.json"), limit: 16_384), target: target)
        let archive = support.appendingPathComponent("host.zip")
        guard try hash(archive) == selection.archiveSHA256 else { throw HostSetupError.invalidPackage }
        let files = FileManager.default
        let stage = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("Amplifier-Connect-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { if !files.fileExists(atPath: stage.appendingPathComponent("keep-for-recovery").path) { try? files.removeItem(at: stage) } }
        let extracted = stage.appendingPathComponent("payload", isDirectory: true)
        guard try run(URL(fileURLWithPath: "/usr/bin/ditto"), ["-x", "-k", archive.path, extracted.path], directory: stage).0 == 0,
              try hash(extracted.appendingPathComponent("bundle.json")) == selection.manifestSHA256 else { throw HostSetupError.invalidPackage }
        let offer = stage.appendingPathComponent("connection.json")
        try privateWrite(data, to: offer)
        let arguments = ["-B", "-I", "-m", "amplifier_web.consumer_connection", "--offer-file", offer.path]
        let output = try runTransient(extracted.appendingPathComponent("python/bin/python3.13"), arguments, directory: stage)
        guard let last = String(data: output.1, encoding: .utf8)?.split(separator: "\n").last,
              let result = try? JSONDecoder().decode(Connection.self, from: Data(last.utf8)) else { throw HostSetupError.invalidPackage }
        guard output.0 == 0, result.ok else { throw HostSetupError.incomplete(result.message ?? "The secure connection was not confirmed. You can try again when you are ready.") }
        guard let origin = result.origin, let url = URLComponents(string: origin), url.scheme == "https",
              url.host?.range(of: #"^amplifier-[a-f0-9]{32}\.local$"#, options: .regularExpression) != nil,
              let port = url.port, (1...65535).contains(port), url.user == nil, url.password == nil,
              url.path.isEmpty, url.query == nil, url.fragment == nil,
              result.digest?.range(of: #"^[a-f0-9]{64}$"#, options: .regularExpression) != nil,
              result.comparisonCode?.range(of: #"^(?:[A-Z2-7]{4}-){5}[A-Z2-7]{4}$"#, options: .regularExpression) != nil,
              confirmedDigest == nil || result.digest == confirmedDigest else { throw HostSetupError.invalidPackage }
        guard let confirmedDigest else { return result }
        // Only the canonical validator's successful preview permits these
        // fields to enter the persistent operation/recovery owner.
        guard let parsed = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let leaf = parsed["serverCertificate"] as? String, let certificate = leaf.data(using: .ascii),
              let rootPEM = parsed["rootCertificate"] as? String, let rootCertificate = rootPEM.data(using: .ascii),
              let hostname = url.host else { throw HostSetupError.invalidPackage }
        let operation = try TrustOperation(key: "remote:" + hostname, hostname: hostname, certificate: certificate)
        var confirmed: Connection?
        try operation.perform(retrySettled: retrySettled, verify: { file, name in
            try BrowserTrust.ready(root: rootCertificate, leaf: file, hostname: name, verifyLeaf: verifyBrowserCertificate)
        }) { retained in
            let payload = retained.appendingPathComponent("payload", isDirectory: true)
            try files.moveItem(at: extracted, to: payload)
            let selectedOffer = retained.appendingPathComponent("connection.json")
            try privateWrite(data, to: selectedOffer)
            let answer = try runTransient(payload.appendingPathComponent("python/bin/python3.13"),
                ["-B", "-I", "-m", "amplifier_web.consumer_connection", "--offer-file", selectedOffer.path,
                 "--confirmed-digest", confirmedDigest], directory: retained, pidFile: retained.appendingPathComponent("active.pid"))
            guard answer.0 == 0, let last = String(data: answer.1, encoding: .utf8)?.split(separator: "\n").last,
                  let value = try? JSONDecoder().decode(Connection.self, from: Data(last.utf8)), value.ok,
                  value.origin == origin, value.digest == confirmedDigest, value.comparisonCode == result.comparisonCode,
                  ["added", "present"].contains(value.trust ?? "") else { throw HostSetupError.incomplete("The connection was not confirmed.") }
            confirmed = value
        }
        return confirmed ?? Connection(ok: true, origin: origin, digest: result.digest,
                                      comparisonCode: result.comparisonCode, trust: "present", message: nil)
    }
}
#endif
