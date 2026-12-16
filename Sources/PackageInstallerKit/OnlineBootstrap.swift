#if os(macOS)
import Foundation
import Darwin
import HostSetupKit
import ClientCore

public struct UserInstallReport: Codable, Sendable {
    public let schemaVersion: Int
    public let account: IntendedAccount
    public let ok: Bool
    public let ready: Bool
    public let message: String
    public let trust: PublicTrustRequest?
    public let launcher: String?
    public var installation: ManagedLocalInstallation? = nil
    public var setupKind: String? = nil
    public var setupOperation: HostSetupOperation? = nil
    public var stopped = false
    public var cancelled: Bool? = nil
    public var canOpen: Bool { cancelled != true && ok && installation != nil && (ready || stopped) }
    public var canOfferComputerSetup: Bool {
        canOpen && setupKind == "fresh" && setupOperation?.valid == true && setupOperation?.id.utf8.count == 32 &&
            setupOperation?.root == installation?.root
    }

    public static func cancellation(account: IntendedAccount) -> UserInstallReport {
        var result = UserInstallReport(schemaVersion: 1, account: account, ok: false, ready: false,
            message: PackageFailure.cancelled.localizedDescription, trust: nil, launcher: nil)
        result.cancelled = true
        return result
    }

    /// Cancellation is a pre-effect result, never an alternative trust or app
    /// handoff. Validate it before the privileged parent acts on any report.
    public func validate(for intendedAccount: IntendedAccount) throws {
        guard schemaVersion == 1, account == intendedAccount else {
            throw PackageFailure.refused("Setup returned a result for another account. No trust change was made.")
        }
        if cancelled == true {
            guard !ok, !ready, !stopped, trust == nil, launcher == nil, installation == nil,
                  setupKind == nil, setupOperation == nil else {
                throw PackageFailure.refused("Setup returned an invalid cancellation result. No trust change was made.")
            }
        }
        if let setupKind {
            guard ["fresh", "script", "consumer"].contains(setupKind), ok, installation != nil else {
                throw PackageFailure.refused("Setup returned an invalid installation identity. No computer access was requested.")
            }
        }
        if let setupOperation {
            guard ok, setupOperation.valid, setupOperation.id.utf8.count == 32,
                  setupOperation.root == installation?.root else {
                throw PackageFailure.refused("Setup returned an operation for another installation. No computer access was requested.")
            }
        }
        if setupKind == "fresh", setupOperation == nil {
            throw PackageFailure.refused("Setup did not confirm its original installation operation. No computer access was requested.")
        }
    }
}

public struct TrustReply: Codable {
    public let ok: Bool
    public let message: String
    public init(ok: Bool, message: String) { self.ok = ok; self.message = message }
}

/// A nonsecret, freshly observed connection witness, not a setup selection or
/// authority grant. The helper checks it again before each actual confirmation.
public struct RepairWitness: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let installation: ManagedLocalInstallation
    public let caFingerprint, caSHA256, leafSHA256: String

    public init(data: Data) throws {
        guard data.count <= 16_384,
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == ["schemaVersion", "installation", "caFingerprint", "caSHA256", "leafSHA256"],
              BootstrapFrame.schema(object),
              let local = object["installation"] as? [String: Any], Set(local.keys) == ["root", "home", "origin"] else {
            throw OnlineBootstrap.repairUnavailable
        }
        let value = try JSONDecoder().decode(Self.self, from: data)
        guard value.installation.origin.hasPrefix("https://"), value.caFingerprint.utf8.count == 95,
              value.caFingerprint.range(of: #"^(?:[0-9A-F]{2}:){31}[0-9A-F]{2}$"#, options: .regularExpression) != nil,
              value.caSHA256.utf8.count == 64, value.leafSHA256.utf8.count == 64,
              BootstrapConfiguration.hash(value.caSHA256), BootstrapConfiguration.hash(value.leafSHA256) else {
            throw OnlineBootstrap.repairUnavailable
        }
        self = value
    }
    init(installation: ManagedLocalInstallation, caFingerprint: String, caSHA256: String, leafSHA256: String) {
        schemaVersion = 1; self.installation = installation; self.caFingerprint = caFingerprint
        self.caSHA256 = caSHA256; self.leafSHA256 = leafSHA256
    }
    public func argument() throws -> String {
        let data = try JSONEncoder().encode(self)
        _ = try Self(data: data)
        guard let text = String(data: data, encoding: .utf8) else { throw OnlineBootstrap.repairUnavailable }
        return text
    }
}

public enum OnlineBootstrap {
    public static let installedInstaller = URL(fileURLWithPath: "/Library/Application Support/Amplifier Installer/Amplifier Installer.app")
    /// Thin universal Amplifier.app bundles carry only bootstrap.json + amplifier-unified-bootstrap.pyz
    /// inside Contents/Resources/Bootstrap/ instead of an embedded ~600 MB host archive.
    public static var bundledResources: URL? {
        guard let dir = Bundle.main.resourceURL?.appendingPathComponent("Bootstrap", isDirectory: true) else { return nil }
        let configURL = dir.appendingPathComponent("bootstrap.json")
        let archiveURL = dir.appendingPathComponent("amplifier-unified-bootstrap.pyz")
        guard let configData = try? Data(contentsOf: configURL),
              let config = try? JSONDecoder().decode(BootstrapConfiguration.self, from: configData),
              (try? config.selectedPython(target: target)) != nil,
              let archiveData = try? Data(contentsOf: archiveURL),
              MachineTrust.digest(archiveData) == config.bootstrapSHA256 else { return nil }
        return dir
    }
    /// Run canonical online host setup or repair using bundled thin bootstrap resources.
    public static func installThin(resources: URL, existing: RepairWitness? = nil,
        decide: @escaping @Sendable (BootstrapPlan) throws -> BootstrapDecision = { _ in .confirm }) throws -> UserInstallReport {
        let account = try PackageAccount.current()
        return try install(resources: resources, channel: nil, account: account, existing: existing, decide: decide)
    }
    /// Thin apps request only this account's SSL trust, through macOS approval.
    /// Existing trusted connections need no additional prompt or trust change.
    public static func allowUserBrowserTrust(_ trust: PublicTrustRequest) throws {
        try allowUserBrowserTrust(trust, validate: { _ = try MachineTrust.validate($0) },
            verify: MachineTrust.verifyInstalled, approve: { certificate, log in
                let keychain = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent("Library/Keychains/login.keychain-db")
                return try PackageProcess.run("/usr/bin/security",
                    ["add-trusted-cert", "-r", "trustRoot", "-p", "ssl", "-k", keychain.path, certificate.path],
                    log: log, timeout: 180)
            })
    }
    static func allowUserBrowserTrust(_ trust: PublicTrustRequest,
        validate: (PublicTrustRequest) throws -> Void,
        verify: (PublicTrustRequest) throws -> Bool,
        approve: (URL, URL) throws -> Int32) throws {
        try validate(trust)
        if try verify(trust) { return }
        let stage = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("Amplifier-Trust-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: stage) }
        let certificate = stage.appendingPathComponent("ca.pem")
        try Data(trust.caPEM.utf8).write(to: certificate)
        _ = try approve(certificate, stage.appendingPathComponent("trust.log"))
        guard try verify(trust) else {
            throw PackageFailure.refused("Amplifier is installed, but macOS certificate approval is needed to open Amplifier securely. Allow the secure local connection when macOS asks, then try again.")
        }
    }
    public static var repairUnavailable: PackageFailure {
        .refused("This Mac’s installation or existing secure connection could not be confirmed. Open the signed Amplifier package with Apple Installer to check it. Setup will not run again automatically.")
    }
    /// Only the fixed, root-owned package helper can consume this role. Normal
    /// NSWorkspace launch retains macOS's application/signature checks.
    public static func repairResources(bundle: URL = installedInstaller) throws -> URL {
        guard bundle.isFileURL, bundle.path == installedInstaller.path else { throw repairUnavailable }
        let resources = bundle.appendingPathComponent("Contents/Resources")
        let binary = bundle.appendingPathComponent("Contents/MacOS/AmplifierPackageInstaller")
        let files = [binary, bundle.appendingPathComponent("Contents/Info.plist"),
                     resources.appendingPathComponent("bootstrap.json"), resources.appendingPathComponent("amplifier-unified-bootstrap.pyz")]
        let folders = [URL(fileURLWithPath: "/Library"), URL(fileURLWithPath: "/Library/Application Support"),
                       bundle.deletingLastPathComponent(), bundle, bundle.appendingPathComponent("Contents"),
                       bundle.appendingPathComponent("Contents/MacOS"), resources]
        for item in folders + files {
            var info = stat()
            guard lstat(item.path, &info) == 0, info.st_uid == 0, info.st_mode & 0o022 == 0,
                  info.st_mode & S_IFMT == (files.contains(item) ? S_IFREG : S_IFDIR),
                  !files.contains(item) || info.st_nlink == 1 else { throw repairUnavailable }
        }
        guard FileManager.default.isExecutableFile(atPath: binary.path), let helper = Bundle(url: bundle) else { throw repairUnavailable }
        try validateRepairBundle(helper, executable: binary)
        return resources
    }
    static func validateRepairBundle(_ helper: Bundle, executable: URL) throws {
        // Foundation can return a differently represented URL for the same
        // executable. Require its exact absolute spelling, without normalizing
        // or resolving another location after the fixed-path checks above.
        guard helper.bundleIdentifier == "com.microsoft.amplifier.online-installer",
              helper.executableURL?.absoluteString == executable.absoluteString else { throw repairUnavailable }
    }
    public static func repairEntry(for installation: ManagedLocalInstallation) throws -> (application: URL, arguments: [String]) {
        let account = try PackageAccount.current()
        _ = try repairResources()
        let witness = try repairWitness(for: installation)
        guard try PackageAccount.current() == account else { throw repairUnavailable }
        return (installedInstaller, ["repair", try witness.argument()])
    }
    public static func repairWitness(for installation: ManagedLocalInstallation) throws -> RepairWitness {
        do { return try repairWitness(for: installation, observed: HostSetupRunner.observeInstalled(at: URL(fileURLWithPath: installation.root))) }
        catch { throw repairUnavailable }
    }
    static func repairWitness(for installation: ManagedLocalInstallation, observed: InstalledHostSnapshot,
        existingConnectionTrust: (Data, Data, String) throws -> Bool = MachineTrust.existingConnectionTrust) throws -> RepairWitness {
        guard observed.installation == installation, observed.registered, observed.ready || observed.stopped,
              let origin = URLComponents(string: installation.origin), origin.scheme == "https", let hostname = origin.host,
              let fingerprint = observed.caFingerprint,
              let caPath = observed.caCertificate,
              caPath == URL(fileURLWithPath: installation.home).appendingPathComponent("config/tls/ca.crt").path else { throw repairUnavailable }
        let ca = try PackageProcess.readOwned(URL(fileURLWithPath: caPath), limit: 32_768)
        let leaf = try PackageProcess.readOwned(URL(fileURLWithPath: installation.home).appendingPathComponent("config/tls/leaf.crt"), limit: 32_768)
        guard let pem = String(data: ca, encoding: .ascii) else { throw repairUnavailable }
        let (_, der) = try MachineTrust.certificate(pem)
        let actual = MachineTrust.digest(der).uppercased().enumerated()
            .map { ($0.offset > 0 && $0.offset % 2 == 0 ? ":" : "") + String($0.element) }.joined()
        let host = hostname.hasPrefix("[") && hostname.hasSuffix("]") ? String(hostname.dropFirst().dropLast()) : hostname
        guard actual == fingerprint, try existingConnectionTrust(ca, leaf, host) else { throw repairUnavailable }
        return RepairWitness(installation: installation, caFingerprint: fingerprint,
                             caSHA256: MachineTrust.digest(ca), leafSHA256: MachineTrust.digest(leaf))
    }
    public static func verifyRepair(_ expected: RepairWitness) throws {
        guard try repairWitness(for: expected.installation) == expected else { throw repairUnavailable }
    }
    static func repairDecision(_ plan: BootstrapPlan, existing: RepairWitness?,
        decide: (BootstrapPlan) throws -> BootstrapDecision,
        verify: (RepairWitness) throws -> Void = verifyRepair) throws -> BootstrapDecision {
        let choice = try decide(plan)
        // Check after the person chooses Confirm, including after any channel
        // re-plan. Choosing or cancelling a plan never performs setup.
        if let existing, choice == .confirm || choice == .confirmPrivateFolder { try verify(existing) }
        return choice
    }
    public static var target: String {
        #if arch(arm64)
        return "darwin-aarch64"
        #else
        return "darwin-x86_64"
        #endif
    }
    public static func bootstrapArguments(bootstrap: URL, result: URL, channel: ReleaseChannel?, existing: RepairWitness? = nil) -> [String] {
        var arguments = ["-B", "-I", bootstrap.path, "--confirm-pipe", "--repair", "--no-open", "--json", "--result-file", result.path]
        if let channel { arguments += ["--channel", channel.rawValue] }
        if let existing { arguments += ["--adopt-existing", "--existing-home", existing.installation.home,
                                        "--destination", existing.installation.root] }
        return arguments
    }
    static func preparedInterpreter(resources: URL, stage: URL, account: IntendedAccount) throws -> (URL, URL) {
        let configuration = try JSONDecoder().decode(BootstrapConfiguration.self,
            from: Data(contentsOf: resources.appendingPathComponent("bootstrap.json")))
        let selected = try configuration.selectedPython(target: target)
        let bootstrap = resources.appendingPathComponent("amplifier-unified-bootstrap.pyz")
        guard try MachineTrust.digest(Data(contentsOf: bootstrap)) == configuration.bootstrapSHA256 else { throw DER.invalid }
        let archive = stage.appendingPathComponent("python.tar.gz")
        guard try PackageProcess.run("/usr/bin/curl", ["--fail", "--silent", "--show-error", "--location",
            "--proto", "=https", "--proto-redir", "=https", "--max-time", "600", "--max-filesize", String(selected.size),
            "--output", archive.path, "--url", selected.url], log: stage.appendingPathComponent("download.log"), timeout: 660) == 0 else {
            throw PackageFailure.refused("The Python download did not complete. Amplifier has not changed your installation.")
        }
        let bytes = try PackageProcess.readOwned(archive, limit: selected.size)
        guard bytes.count == selected.size, MachineTrust.digest(bytes) == selected.sha256 else { throw DER.invalid }
        let listing = stage.appendingPathComponent("archive-list.log")
        guard try PackageProcess.run("/usr/bin/tar", ["-tzf", archive.path], log: listing, timeout: 30) == 0,
              let paths = String(data: try PackageProcess.readOwned(listing, limit: 8_388_608), encoding: .utf8),
              !paths.isEmpty,
              paths.split(separator: "\n").allSatisfy({ name in
                  name.hasPrefix("python/") && !name.split(separator: "/").contains("..") && !name.contains("\\")
              }) else { throw DER.invalid }
        guard try PackageProcess.run("/usr/bin/tar", ["-xzf", archive.path, "-C", stage.path, "--no-same-owner"],
            log: stage.appendingPathComponent("extract.log"), timeout: 120) == 0 else { throw DER.invalid }
        let interpreter = stage.appendingPathComponent(selected.executable).resolvingSymlinksInPath()
        guard interpreter.path.hasPrefix(stage.appendingPathComponent("python").path + "/"),
              FileManager.default.isExecutableFile(atPath: interpreter.path), try PackageAccount.current() == account else { throw DER.invalid }
        return (interpreter, bootstrap)
    }
    public static func install(resources: URL, channel: ReleaseChannel?, account: IntendedAccount, existing: RepairWitness? = nil,
        decide: @escaping @Sendable (BootstrapPlan) throws -> BootstrapDecision) throws -> UserInstallReport {
        guard try PackageAccount.current() == account else { throw DER.invalid }
        if let existing { try verifyRepair(existing) }
        let prior = try InstalledAppHandoff.pending()
        let priorRemoval = prior?.removalPlanIdentity == nil ? nil : prior
        let stage = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("Amplifier-Online-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        // Keep uncertain operation material. Delete only after the invoked owner
        // has ended and returned a parseable canonical result.
        var confirmed = false
        defer { if confirmed { try? FileManager.default.removeItem(at: stage) } }
        let (interpreter, bootstrap) = try preparedInterpreter(resources: resources, stage: stage, account: account)
        let resultFile = stage.appendingPathComponent("result.json")
        let (frame, status) = try PackageProcess.exchange(interpreter.path,
            bootstrapArguments(bootstrap: bootstrap, result: resultFile, channel: channel, existing: existing),
            log: stage.appendingPathComponent("setup.log"), timeout: 10800) { input, output, deadline, running in
                try exchange(input: input, output: output, deadline: deadline, running: running,
                    channel: channel, checkAccount: {
                        guard try PackageAccount.current() == account else {
                            throw PackageFailure.refused("The signed-in account changed. Setup has kept its existing operation.")
                        }
                    }, decide: { plan in
                        try repairDecision(plan, existing: existing, decide: decide)
                    })
            }
        let data = try PackageProcess.readOwned(resultFile, limit: 1_048_576)
        let result = try confirmedResult(frame: frame, file: data, status: status)
        let state = result["status"] as! String
        if state == "cancelled" { confirmed = true; return UserInstallReport.cancellation(account: account) }
        guard status == 0, BootstrapFrame.boolean(result["ok"]) == true,
              ["ready", "installed"].contains(state) else {
            confirmed = !["unknown", "waiting", "preparing", "activating", "starting"].contains(state)
            return UserInstallReport(schemaVersion: 1, account: account, ok: false, ready: false,
                message: result["message"] as? String ?? "Setup needs attention. Open Installer again to inspect the saved operation.",
                trust: nil, launcher: nil)
        }
        guard let root = result["root"] as? String, root.hasPrefix("/"), root != "/",
              URL(fileURLWithPath: root).standardizedFileURL.path == root else { throw DER.invalid }
        // Share the native setup decoder's root, home, readiness, operation and
        // network validation. Extra online release fields do not weaken it.
        let installed = try HostSetupResult(data: data, destination: URL(fileURLWithPath: root))
        var report = try connectionReport(installed, account: account, existing: existing)
        if let priorRemoval {
            guard report.installation == priorRemoval.installation, let operation = installed.operation else { throw DER.invalid }
            guard try PackageAccount.current() == account else { throw DER.invalid }
            try priorRemoval.retireRemoval(after: operation, completed: installed)
            // Reinstall deliberately leaves an absent service unregistered.
            // Open uses its saved canonical operation, never service.start.
            report.stopped = installed.status == "installed" && installed.service?.requested == false &&
                installed.service?.ready == false
        }
        confirmed = true
        return report
    }

    /// One process owns preparation and every re-plan. This loop only validates
    /// frames and returns the person's current-token choice; it never installs.
    static func exchange(input: FileHandle, output: FileHandle, deadline: DispatchTime,
        running: () -> Bool, channel: ReleaseChannel?, checkAccount: () throws -> Void,
        decide: (BootstrapPlan) throws -> BootstrapDecision) throws -> Data {
        var expectedChannel = channel, seen = Set<String>()
        var acceptsPlan = true, plan: BootstrapPlan?, decision: BootstrapDecision?
        while true {
            let data = try PackageProcess.readLine(output, deadline: deadline)
            let value = try BootstrapFrame.object(data)
            guard BootstrapFrame.schema(value) else { throw BootstrapFrame.invalid }
            switch value["event"] as? String {
            case "plan":
                guard acceptsPlan else { throw BootstrapFrame.invalid }
                let next = try BootstrapPlan(data: data)
                guard seen.insert(next.token).inserted,
                      expectedChannel == nil || next.channel == expectedChannel else { throw BootstrapFrame.invalid }
                try checkAccount()
                plan = next; decision = nil; acceptsPlan = false
                if next.canConfirm {
                    guard running(), DispatchTime.now() < deadline else { throw BootstrapFrame.invalid }
                    let choice = try decide(next)
                    try checkAccount()
                    guard running(), DispatchTime.now() < deadline else { throw BootstrapFrame.invalid }
                    let bytes = try choice.data(for: next)
                    try input.write(contentsOf: bytes)
                    decision = choice
                    if case .chooseChannel(let selected) = choice { expectedChannel = selected; acceptsPlan = true }
                }
            case "result":
                guard Set(value.keys) == ["schemaVersion", "event", "result"],
                      let result = value["result"] as? [String: Any], BootstrapFrame.schema(result),
                      let ok = BootstrapFrame.boolean(result["ok"]), let state = result["status"] as? String else {
                    throw BootstrapFrame.invalid
                }
                if let message = result["message"] {
                    guard let message = message as? String, BootstrapFrame.message(message) else { throw BootstrapFrame.invalid }
                }
                if state == "cancelled" {
                    guard decision == .cancel, ok, result["operation"] is NSNull,
                          Set(result.keys) == ["schemaVersion", "ok", "status", "operation", "message"] else { throw BootstrapFrame.invalid }
                } else if ok && ["ready", "installed"].contains(state) {
                    guard let plan, !acceptsPlan,
                          !plan.canConfirm || decision == .confirm || decision == .confirmPrivateFolder else { throw BootstrapFrame.invalid }
                } else if decision == .cancel && ok { throw BootstrapFrame.invalid }
                try checkAccount()
                return try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
            default: throw BootstrapFrame.invalid
            }
        }
    }

    static func confirmedResult(frame: Data, file: Data, status: Int32) throws -> [String: Any] {
        let result = try BootstrapFrame.object(frame), saved = try BootstrapFrame.object(file)
        guard BootstrapFrame.schema(result), let ok = BootstrapFrame.boolean(result["ok"]),
              let state = result["status"] as? String, result["resultFileError"] == nil,
              try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]) ==
                  JSONSerialization.data(withJSONObject: saved, options: [.sortedKeys]) else { throw BootstrapFrame.invalid }
        let expected: Int32 = !ok ? 1 : (["ready", "installed"].contains(state) ? 0 : 2)
        guard status == expected else { throw BootstrapFrame.invalid }
        return result
    }
    static func connectionReport(_ installed: HostSetupResult, account: IntendedAccount, existing: RepairWitness? = nil,
        verify: (RepairWitness) throws -> Void = verifyRepair,
        existingConnectionTrust: (Data, Data, String) throws -> Bool = MachineTrust.existingConnectionTrust,
        existingBrowserTrust: (Data, Data, String) throws -> Bool = HostSetupRunner.existingBrowserTrust) throws -> UserInstallReport {
        guard let root = installed.root, let home = installed.homeDirectory, let origin = installed.network?.origin,
              HostSetupResult.acceptsLauncher(installed.launcher, root: URL(fileURLWithPath: root)) else {
            throw DER.invalid
        }
        let installation = try ManagedLocalInstallation(root: root, home: home.path, origin: origin)
        var report: UserInstallReport
        if let existing {
            guard installation == existing.installation, installed.network?.caFingerprint == existing.caFingerprint,
                  installed.network?.caCertificate == home.appendingPathComponent("config/tls/ca.crt").path else { throw repairUnavailable }
            // Same-account Repair preserves the exact existing connection. It
            // cannot request broader browser trust after the host was repaired.
            try verify(existing)
            report = UserInstallReport(schemaVersion: 1, account: account, ok: true, ready: installed.ready,
                message: installed.ready ? "Amplifier is ready with its existing secure connection." :
                    installed.message ?? "Amplifier is installed and stopped. Start it normally when you are ready.",
                trust: nil, launcher: installed.ready ? installed.launcher : nil)
        } else {
            report = try browserReport(installed, account: account,
                existingConnectionTrust: existingConnectionTrust, existingBrowserTrust: existingBrowserTrust)
        }
        report.installation = installation
        report.setupKind = installed.kind?.rawValue
        report.setupOperation = installed.operation
        report.stopped = installed.status == "installed" && installed.service?.requested == false &&
            installed.service?.registered == true && installed.service?.ready == false
        try report.validate(for: account)
        return report
    }
    private static func browserReport(_ installed: HostSetupResult, account: IntendedAccount,
        existingConnectionTrust: (Data, Data, String) throws -> Bool,
        existingBrowserTrust: (Data, Data, String) throws -> Bool) throws -> UserInstallReport {
        guard installed.ready else {
            return UserInstallReport(schemaVersion: 1, account: account, ok: true, ready: false,
                message: installed.message ?? "Amplifier is installed and stopped. Start it normally when you are ready.",
                trust: nil, launcher: nil)
        }
        guard let root = installed.root, let home = installed.homeDirectory?.path, let launcher = installed.launcher,
              let network = installed.network, let hostname = network.hostname else { throw DER.invalid }
        let origin = network.origin
        if network.retainsLoopbackHTTP {
            return UserInstallReport(schemaVersion: 1, account: account, ok: true, ready: true,
                                     message: "Amplifier is ready with its existing local connection.", trust: nil, launcher: launcher)
        }
        guard let caPath = network.caCertificate, let fingerprint = network.caFingerprint,
              caPath == URL(fileURLWithPath: home).appendingPathComponent("config/tls/ca.crt").path else { throw DER.invalid }
        let ca = try PackageProcess.readOwned(URL(fileURLWithPath: caPath), limit: 32_768)
        let leaf = try PackageProcess.readOwned(URL(fileURLWithPath: home).appendingPathComponent("config/tls/leaf.crt"), limit: 32_768)
        guard let caPEM = String(data: ca, encoding: .ascii), let leafPEM = String(data: leaf, encoding: .ascii) else { throw DER.invalid }
        let (_, caDER) = try MachineTrust.certificate(caPEM)
        let actualFingerprint = MachineTrust.digest(caDER).uppercased().enumerated()
            .map { ($0.offset > 0 && $0.offset % 2 == 0 ? ":" : "") + String($0.element) }.joined()
        guard fingerprint == actualFingerprint else { throw DER.invalid }
        if installed.kind == .consumer || installed.kind == .script {
            // The canonical completed operation, not a native registration or
            // a plan's action label, identifies the retained connection. Its
            // owner preserves network settings while replacing program files.
            guard installed.operation != nil else { throw DER.invalid }
            if try existingConnectionTrust(ca, leaf, hostname) {
                return UserInstallReport(schemaVersion: 1, account: account, ok: true, ready: true,
                    message: "Amplifier is ready with its existing secure connection.", trust: nil, launcher: launcher)
            }
        }
        if try existingBrowserTrust(ca, leaf, hostname) {
            return UserInstallReport(schemaVersion: 1, account: account, ok: true, ready: true,
                message: "Amplifier is ready with its existing secure connection.", trust: nil, launcher: launcher)
        }
        guard let identity = try PackageProcess.readOwnedIfPresent(URL(fileURLWithPath: home).appendingPathComponent("config/consumer-network.json"), limit: 8192) else {
            // Unified's saved operation kind identifies a retained installation.
            // Missing fresh identity is still a failure; missing old identity
            // never authorizes a new import or claims browser readiness.
            guard installed.kind == .script || installed.kind == .consumer else { throw DER.invalid }
            return UserInstallReport(schemaVersion: 1, account: account, ok: true, ready: false,
                message: HostSetupError.existingBrowserSetup.localizedDescription,
                trust: nil, launcher: nil)
        }
        guard let saved = try JSONSerialization.jsonObject(with: identity) as? [String: Any],
              let installationID = saved["installationId"] as? String,
              saved["stableName"] as? String == "amplifier-\(installationID).local" else { throw DER.invalid }
        let request = PublicTrustRequest(schemaVersion: 1, installationID: installationID, root: root, home: home,
            origin: origin, caSHA256: MachineTrust.digest(ca), caPEM: caPEM, leafPEM: leafPEM)
        _ = try MachineTrust.validate(request)
        return UserInstallReport(schemaVersion: 1, account: account, ok: true, ready: true,
                                 message: "Amplifier is ready.", trust: request, launcher: launcher)
    }
}
#endif
