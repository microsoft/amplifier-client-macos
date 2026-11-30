#if os(macOS)
import Foundation
import CryptoKit
import ClientCore

/// Native first-run adapter. Unified's installed setup owns all host lifecycle
/// decisions. This adapter never resolves packages or replaces an active host.
public enum HostSetupRunner {
    public struct Outcome { public let result: HostSetupResult; public let browserTrusted: Bool }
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
    static var serviceRegistration: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/com.microsoft.amplifier-unified.plist")
    }
    /// Presence is a conflict, not authority to run or replace that service.
    /// Only our installed launcher's authenticated observation can identify its
    /// own registration. Unified still checks ownership when starting it.
    static func checkServiceRegistration(at path: URL, belongsToInstallation: Bool = false) throws {
        guard !belongsToInstallation else { return }
        do {
            _ = try FileManager.default.attributesOfItem(atPath: path.path)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return
        } catch {
            throw HostSetupError.incomplete("Amplifier’s existing background setup could not be checked. Its files are kept. You can still connect to another computer.")
        }
        throw HostSetupError.existingInstallation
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
    public static func install() throws -> Outcome {
        try install(destination: destination, serviceRegistration: serviceRegistration, support: support)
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
        let launcher = root.appendingPathComponent("bin/amplifier-unified")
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
    static func install(destination: URL, serviceRegistration: URL, support: URL?) throws -> Outcome {
        let files = FileManager.default
        let root = destination.resolvingSymlinksInPath()
        let launcher = root.appendingPathComponent("bin/amplifier-unified")
        if !files.fileExists(atPath: launcher.path) {
            // A uv or other existing installation uses the same per-user
            // service. Explain that before unpacking a competing host.
            try checkServiceRegistration(at: serviceRegistration)
        }
        guard let support else { throw HostSetupError.unavailable }
        let selection = try HostPayload(data: read(support.appendingPathComponent("delivery.json"), limit: 16_384), target: target)
        let archive = support.appendingPathComponent("host.zip")
        let manifest = support.appendingPathComponent("host.manifest.json")
        guard try hash(archive) == selection.archiveSHA256, try hash(manifest) == selection.manifestSHA256 else { throw HostSetupError.invalidPackage }
        let stage = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("Amplifier-Setup-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { if !files.fileExists(atPath: stage.appendingPathComponent("keep-for-recovery").path) { try? files.removeItem(at: stage) } }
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
                try checkServiceRegistration(at: serviceRegistration,
                                             belongsToInstallation: result.service?.registered == true)
                // Same registration starts a stopped service; its owner
                // refuses a different definition and leaves a live host alone.
                let started = try run(launcher, ["--consumer-setup-service"], directory: stage)
                guard started.0 == 0 else { throw HostSetupError.incomplete("Amplifier could not start. Its existing installation is kept.") }
                result = try observe()
            }
            guard result.ready else { throw HostSetupError.incomplete(result.service?.message ?? "Amplifier has not finished starting. You can check setup again.") }
            return Outcome(result: result, browserTrusted: false)
        }
        try checkServiceRegistration(at: serviceRegistration)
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
                  try verify(stage.appendingPathComponent("server.pem"), "localhost") else {
                throw HostSetupError.incomplete("Browser access was not confirmed.")
            }
        }
    }
    struct LocalBrowserMaterial {
        let installationRoot: String
        let home: URL
        let ca: Data
        let leaf: Data
        let origin: String
    }
    static func localBrowserMaterial(_ result: HostSetupResult, expectedDestination: URL = destination) throws -> LocalBrowserMaterial {
        guard result.ready, let savedRoot = result.root, let network = result.network,
              savedRoot == expectedDestination.resolvingSymlinksInPath().path,
              result.launcher == expectedDestination.resolvingSymlinksInPath().appendingPathComponent("bin/amplifier-unified").path,
              let home = result.homeDirectory else { throw HostSetupError.invalidPackage }
        let root = home.appendingPathComponent("config/tls", isDirectory: true)
        let ca = try read(root.appendingPathComponent("ca.crt"), limit: 32_768)
        let leaf = try read(root.appendingPathComponent("leaf.crt"), limit: 32_768)
        guard let pem = String(data: ca, encoding: .ascii),
              let der = Data(base64Encoded: pem.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()),
              SHA256.hash(data: der).map({ String(format: "%02X", $0) }).joined(separator: ":") == network.caFingerprint
        else { throw HostSetupError.invalidPackage }
        return LocalBrowserMaterial(installationRoot: savedRoot, home: home, ca: ca, leaf: leaf, origin: network.origin)
    }
    static func localBrowserOperation(_ material: LocalBrowserMaterial, retrySettled: Bool,
                                      base: URL = TrustOperation.base,
                                      verify: (URL, String) throws -> Bool,
                                      validate: (Data) throws -> Connection = { try connection($0) },
                                      attempt: (URL) throws -> Void) throws {
        let operation = try TrustOperation(key: "local:" + material.installationRoot,
                                           hostname: "localhost", certificate: material.leaf, base: base)
        try operation.perform(retrySettled: retrySettled, verify: verify, admitAttempt: {
            // Existing browser-compatible trust is read above without changing
            // it. Every NEW import still requires the canonical constrained offer.
            do {
                try validateLocalBrowserMaterial(ca: material.ca, leaf: material.leaf,
                    identity: read(material.home.appendingPathComponent("config/consumer-network.json"), limit: 8192),
                    localOrigin: material.origin, validate: validate)
            } catch { throw HostSetupError.existingBrowserSetup }
        }, attempt: attempt)
    }
    static func browserTrustArguments(certificate: URL) -> [String] {
        let keychain = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Keychains/login.keychain-db")
        return ["add-trusted-cert", "-r", "trustRoot", "-p", "ssl", "-k", keychain.path, certificate.path]
    }
    static func validateLocalBrowserMaterial(ca: Data, leaf: Data, identity: Data, localOrigin: String,
                                            validate: (Data) throws -> Connection = { try connection($0) }) throws {
        guard let saved = try JSONSerialization.jsonObject(with: identity) as? [String: Any],
              let installationID = saved["installationId"] as? String,
              let name = saved["stableName"] as? String,
              name == "amplifier-" + installationID + ".local",
              let port = saved["port"] as? Int, (1...65535).contains(port),
              localOrigin == "https://localhost:\(port)",
              let rootPEM = String(data: ca, encoding: .ascii), let leafPEM = String(data: leaf, encoding: .ascii)
        else { throw HostSetupError.invalidPackage }
        let origin = "https://\(name):\(port)"
        let offer = try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1, "installationId": installationID, "origin": origin,
            "rootCertificate": rootPEM, "serverCertificate": leafPEM
        ], options: [.sortedKeys])
        let preview = try validate(offer)
        guard preview.ok, preview.origin == origin, preview.trust == "not_requested" else { throw HostSetupError.invalidPackage }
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
