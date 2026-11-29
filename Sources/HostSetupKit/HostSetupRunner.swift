#if os(macOS)
import Foundation
import CryptoKit
import ClientCore

/// Native first-run adapter. Unified's installed setup owns all host lifecycle
/// decisions. This adapter never resolves packages or replaces an active host.
public enum HostSetupRunner {
    public struct Outcome { public let result: HostSetupResult; public let browserTrusted: Bool }
    public struct Connection: Decodable {
        public let ok: Bool
        public let origin: String?
        public let digest: String?
        public let comparisonCode: String?
        public let trust: String?
        public let message: String?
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
    public static func install() throws -> Outcome {
        guard let support else { throw HostSetupError.unavailable }
        let selection = try HostPayload(data: read(support.appendingPathComponent("delivery.json"), limit: 16_384), target: target)
        let archive = support.appendingPathComponent("host.zip")
        let manifest = support.appendingPathComponent("host.manifest.json")
        guard try hash(archive) == selection.archiveSHA256, try hash(manifest) == selection.manifestSHA256 else { throw HostSetupError.invalidPackage }
        let files = FileManager.default
        let stage = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("Amplifier-Setup-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { if !files.fileExists(atPath: stage.appendingPathComponent("keep-for-recovery").path) { try? files.removeItem(at: stage) } }
        let root = destination.resolvingSymlinksInPath()
        let launcher = root.appendingPathComponent("bin/amplifier-unified")
        if files.fileExists(atPath: launcher.path) {
            // An existing host keeps its own version, data and updater. Read
            // authenticated readiness through that host's verified launcher.
            func observe() throws -> HostSetupResult {
                let output = try run(launcher, ["--consumer-setup-observe"], directory: stage)
                guard output.0 == 0, let last = String(data: output.1, encoding: .utf8)?.split(separator: "\n").last else {
                    throw HostSetupError.incomplete("The existing Amplifier installation could not be checked. Your files and settings are kept.")
                }
                return try HostSetupResult(data: Data(last.utf8), destination: root)
            }
            var result = try observe()
            if !result.ready {
                // Same registration starts a stopped service; its owner
                // refuses a different definition and leaves a live host alone.
                let started = try run(launcher, ["--consumer-setup-service"], directory: stage)
                guard started.0 == 0 else { throw HostSetupError.incomplete("Amplifier could not start. Its existing installation is kept.") }
                result = try observe()
            }
            guard result.ready else { throw HostSetupError.incomplete(result.service?.message ?? "Amplifier has not finished starting. You can check setup again.") }
            return Outcome(result: result, browserTrusted: false)
        }
        let extracted = stage.appendingPathComponent("payload", isDirectory: true)
        let unpack = try run(URL(fileURLWithPath: "/usr/bin/ditto"), ["-x", "-k", archive.path, extracted.path], directory: stage)
        guard unpack.0 == 0, try hash(extracted.appendingPathComponent("bundle.json")) == selection.manifestSHA256 else { throw HostSetupError.invalidPackage }
        let request = stage.appendingPathComponent("request.json")
        try files.createDirectory(at: root.deletingLastPathComponent(), withIntermediateDirectories: true)
        try privateWrite(selection.request(archive: archive, destination: root, startup: true), to: request)
        let output = try run(extracted.appendingPathComponent("python/bin/python3.13"),
            ["-B", "-I", "-m", "amplifier_web.consumer_setup", "--request", request.path], directory: stage)
        guard let last = String(data: output.1, encoding: .utf8)?.split(separator: "\n").last else { throw HostSetupError.invalidPackage }
        let result = try HostSetupResult(data: Data(last.utf8), destination: root)
        guard output.0 == 0, result.ready else {
            throw HostSetupError.incomplete(result.service?.message ?? result.message ?? "Amplifier is installed but has not finished starting.")
        }
        // Trust is a separate user action. Merely preparing or starting a host
        // never changes the Keychain or opens an untrusted browser page.
        return Outcome(result: result, browserTrusted: false)
    }
    public static func allowLocalBrowser(_ result: HostSetupResult) throws {
        guard result.ready, let savedRoot = result.root, let network = result.network,
              savedRoot == destination.resolvingSymlinksInPath().path else { throw HostSetupError.invalidPackage }
        let root = URL(fileURLWithPath: savedRoot).appendingPathComponent("app/config/tls", isDirectory: true)
        let ca = try read(root.appendingPathComponent("ca.crt"), limit: 32_768)
        let leaf = try read(root.appendingPathComponent("leaf.crt"), limit: 32_768)
        guard let pem = String(data: ca, encoding: .ascii),
              let der = Data(base64Encoded: pem.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()),
              SHA256.hash(data: der).map({ String(format: "%02X", $0) }).joined(separator: ":") == network.caFingerprint
        else { throw HostSetupError.invalidPackage }
        let files = FileManager.default
        let stage = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("Amplifier-Connection-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { if !files.fileExists(atPath: stage.appendingPathComponent("keep-for-recovery").path) { try? files.removeItem(at: stage) } }
        let publicRoot = stage.appendingPathComponent("root.pem"), publicLeaf = stage.appendingPathComponent("server.pem")
        try privateWrite(ca, to: publicRoot); try privateWrite(leaf, to: publicLeaf)
        let security = URL(fileURLWithPath: "/usr/bin/security")
        let verification = ["verify-cert", "-c", publicLeaf.path, "-p", "ssl", "-s", "localhost"]
        if try run(security, verification, directory: stage, timeout: 20).0 == 0 { return }
        let keychain = files.homeDirectoryForCurrentUser.appendingPathComponent("Library/Keychains/login.keychain-db")
        guard try run(security, ["add-trusted-cert", "-r", "trustRoot", "-p", "ssl", "-s", "localhost", "-k", keychain.path, publicRoot.path], directory: stage).0 == 0,
              try run(security, verification, directory: stage, timeout: 20).0 == 0 else {
            throw HostSetupError.incomplete("Browser access was not enabled. You can try again when you are ready to allow the connection.")
        }
    }
    public static func open(_ result: HostSetupResult) throws {
        guard result.ready, let launcher = result.launcher,
              launcher == destination.resolvingSymlinksInPath().appendingPathComponent("bin/amplifier-unified").path else { throw HostSetupError.invalidPackage }
        let process = Process(); process.executableURL = URL(fileURLWithPath: launcher)
        process.arguments = ["open"]
        process.standardInput = FileHandle.nullDevice; process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run() // Existing owner-browser entry owns the sign-in handoff.
    }
    /// Inspect or confirm a public connection file with the included host's
    /// canonical validator. No host is installed or started by this helper.
    public static func connection(_ data: Data, confirmedDigest: String? = nil) throws -> Connection {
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
        var arguments = ["-B", "-I", "-m", "amplifier_web.consumer_connection", "--offer-file", offer.path]
        if let confirmedDigest { arguments += ["--confirmed-digest", confirmedDigest] }
        let output = try run(extracted.appendingPathComponent("python/bin/python3.13"), arguments, directory: stage)
        guard let last = String(data: output.1, encoding: .utf8)?.split(separator: "\n").last,
              let result = try? JSONDecoder().decode(Connection.self, from: Data(last.utf8)) else { throw HostSetupError.invalidPackage }
        guard output.0 == 0, result.ok else { throw HostSetupError.incomplete(result.message ?? "The secure connection was not confirmed. You can try again when you are ready.") }
        guard let origin = result.origin, let url = URLComponents(string: origin), url.scheme == "https",
              url.host?.range(of: #"^amplifier-[a-f0-9]{32}\.local$"#, options: .regularExpression) != nil,
              let port = url.port, (1...65535).contains(port), url.user == nil, url.password == nil,
              url.path.isEmpty, url.query == nil, url.fragment == nil,
              result.digest?.range(of: #"^[a-f0-9]{64}$"#, options: .regularExpression) != nil,
              result.comparisonCode?.range(of: #"^(?:[A-Z2-7]{4}-){5}[A-Z2-7]{4}$"#, options: .regularExpression) != nil,
              confirmedDigest == nil || (result.digest == confirmedDigest && ["added", "present"].contains(result.trust ?? "")) else { throw HostSetupError.invalidPackage }
        return result
    }
}
#endif
