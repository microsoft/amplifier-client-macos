#if os(macOS)
import Foundation
import Security
import Darwin

public enum SoftwareRemoval {
    public static let application = URL(fileURLWithPath: "/Applications/Amplifier.app")
    public static let helper = OnlineBootstrap.installedInstaller
    public static let package = helper.appendingPathComponent("Contents/Resources/Amplifier-Uninstaller.pkg")
    static let receiptName = "software-removal.json"
    static let directory = URL(fileURLWithPath: "/Library/Application Support/Amplifier Installer/Trust")
    static var refused: PackageFailure { .refused("Shared software removal could not confirm the signed apps or current activity. Remaining files are kept.") }
    struct AdmissionFailure: Error, LocalizedError {
        enum Role: String, CaseIterable { case resource, application, installedHelper }
        enum Stage: String, CaseIterable {
            case effectiveUser, realUser, bundleIdentifier, resourceMarker, resourceLocation
            case ancestorRead, ancestorOwner, ancestorType, ancestorWrite
            case staticCode, requirement, validity, signingInformation, signingDictionary
            case signingIdentifier, signingTeam, signingHash, teamMismatch
            case pairVersion, pairBuild, resourceVersion, resourceBuild, resourceSource, pairSource
        }
        enum Ancestor: String, CaseIterable {
            case bundle = "0", parent = "1", second = "2", third = "3", fourth = "4"
            case fifth = "5", sixth = "6", seventh = "7", further = "8plus"
            var next: Self {
                let values = Self.allCases
                return values[min(values.firstIndex(of: self)! + 1, values.count - 1)]
            }
        }
        let stage: Stage
        let role: Role
        var status: Int32? = nil
        var ancestor: Ancestor? = nil
        var errorDescription: String? { SoftwareRemoval.refused.localizedDescription }
        var diagnostic: String {
            var value = "AmplifierRemovalAdmission stage=\(stage.rawValue) role=\(role.rawValue)"
            if let status { value += " status=\(status)" }
            if let ancestor { value += " ancestor=\(ancestor.rawValue)" }
            return value
        }
    }
    /// Only source-owned tokens and numeric call results reach the existing log.
    /// Never project arbitrary error text, bundle fields or filesystem paths.
    public static func admissionDiagnostic(_ error: Error) -> String? {
        (error as? AdmissionFailure)?.diagnostic
    }
    struct GuardDiagnostic {
        enum Stage: String, CaseIterable {
            case childExchange, childSettlement, childDecision, childExit
            case accountFence, exclusiveLeases, consumerScan, leaseIdentity, bundleIdentity
        }
        enum Role: String, CaseIterable { case application, installedHelper, pair }
        let stage: Stage
        let role: Role
        var scan: SoftwareUse.ScanFailure? = nil
        var lease: SoftwareUse.LeaseFailure? = nil
        var diagnostic: String {
            let detail: String
            if stage == .consumerScan, let scan { detail = scan.diagnostic }
            else if stage == .exclusiveLeases, let lease { detail = "status=refused " + lease.diagnostic }
            else { detail = "status=refused" }
            return "AmplifierRemovalAdmission stage=\(stage.rawValue) role=\(role.rawValue) " +
                detail
        }
    }
    static func admissionDiagnostic(_ error: Error, guardDiagnostic: GuardDiagnostic?) -> String? {
        admissionDiagnostic(error) ?? guardDiagnostic?.diagnostic
    }
    private static func admissionRole(_ url: URL) -> AdmissionFailure.Role {
        url == application ? .application : url == helper ? .installedHelper : .resource
    }
    struct BundleIdentity: Codable, Equatable {
        let path, identifier, team, codeHash, version, build: String
        let device, inode: UInt64
    }
    struct Receipt: Codable, Equatable {
        let schemaVersion: Int
        let kind, id: String
        let uid: UInt32
        let bundles: [BundleIdentity]
        var phase: String
        var clearNativeSettings: Bool?
        var settingsCleared: Bool
        var removed: [String]
    }
    static func signature(_ url: URL, identifier: String) throws -> (String, String) {
        var code: SecStaticCode?, requirement: SecRequirement?, information: CFDictionary?
        let role = admissionRole(url)
        var status = SecStaticCodeCreateWithPath(url as CFURL, [], &code)
        guard status == errSecSuccess, let code else { throw AdmissionFailure(stage: .staticCode, role: role, status: status) }
        status = SecRequirementCreateWithString("anchor apple generic" as CFString, [], &requirement)
        guard status == errSecSuccess else { throw AdmissionFailure(stage: .requirement, role: role, status: status) }
        status = SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures), requirement)
        guard status == errSecSuccess else { throw AdmissionFailure(stage: .validity, role: role, status: status) }
        status = SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information)
        guard status == errSecSuccess else { throw AdmissionFailure(stage: .signingInformation, role: role, status: status) }
        guard let values = information as? [String: Any] else { throw AdmissionFailure(stage: .signingDictionary, role: role) }
        guard values[kSecCodeInfoIdentifier as String] as? String == identifier else { throw AdmissionFailure(stage: .signingIdentifier, role: role) }
        guard let team = values[kSecCodeInfoTeamIdentifier as String] as? String,
              team.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil else { throw AdmissionFailure(stage: .signingTeam, role: role) }
        guard let digest = values[kSecCodeInfoUnique as String] as? Data else { throw AdmissionFailure(stage: .signingHash, role: role) }
        return (team, digest.map { String(format: "%02x", $0) }.joined())
    }
    static func identity(_ url: URL, identifier: String, team: String) throws -> BundleIdentity {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_uid == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_mode & 0o022 == 0, let bundle = Bundle(url: url), bundle.bundleIdentifier == identifier,
              bundle.object(forInfoDictionaryKey: "AmplifierSoftwareRemovalAdmission") as? String == "executable-flock-v1",
              let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String else {
            throw PackageFailure.refused("This app and Installer do not support this removal path. Update the matching pair using the signed Amplifier Installer first.")
        }
        let signed = try signature(url, identifier: identifier)
        guard signed.0 == team else { throw AdmissionFailure(stage: .teamMismatch, role: admissionRole(url)) }
        return BundleIdentity(path: url.path, identifier: identifier, team: team, codeHash: signed.1,
                              version: version, build: build, device: UInt64(info.st_dev), inode: UInt64(info.st_ino))
    }
    static func packageAuthority() throws -> String {
        guard geteuid() == 0 else { throw AdmissionFailure(stage: .effectiveUser, role: .resource) }
        guard getuid() == 0 else { throw AdmissionFailure(stage: .realUser, role: .resource) }
        guard Bundle.main.bundleIdentifier == "com.microsoft.amplifier.online-installer" else { throw AdmissionFailure(stage: .bundleIdentifier, role: .resource) }
        guard Bundle.main.object(forInfoDictionaryKey: "AmplifierRemovalPackageResource") as? Bool == true else { throw AdmissionFailure(stage: .resourceMarker, role: .resource) }
        guard Bundle.main.bundleURL != helper else { throw AdmissionFailure(stage: .resourceLocation, role: .resource) }
        var ancestor = AdmissionFailure.Ancestor.bundle
        for current in try packageResourceAncestors(Bundle.main.bundleURL.path) {
            var info = stat()
            guard lstat(current, &info) == 0 else {
                let status = errno
                throw AdmissionFailure(stage: .ancestorRead, role: .resource, status: status, ancestor: ancestor)
            }
            guard info.st_uid == 0 else { throw AdmissionFailure(stage: .ancestorOwner, role: .resource, ancestor: ancestor) }
            guard info.st_mode & S_IFMT == S_IFDIR else { throw AdmissionFailure(stage: .ancestorType, role: .resource, ancestor: ancestor) }
            guard info.st_mode & 0o022 == 0 || (current == "/private/tmp" && info.st_mode & S_ISVTX != 0) else {
                throw AdmissionFailure(stage: .ancestorWrite, role: .resource, ancestor: ancestor)
            }
            ancestor = ancestor.next
        }
        return try signature(Bundle.main.bundleURL, identifier: "com.microsoft.amplifier.online-installer").0
    }
    static func packageResourceAncestors(_ path: String) throws -> [String] {
        // Foundation can shorten resolved /private/tmp back to the /tmp alias.
        // Resolve only this extracted resource, then keep POSIX path spelling
        // through lexical parent traversal. Deletion targets never use this.
        guard let resolved = realpath(path, nil) else {
            let status = errno
            throw AdmissionFailure(stage: .ancestorRead, role: .resource, status: status, ancestor: .bundle)
        }
        defer { free(resolved) }
        var current = String(cString: resolved), paths: [String] = []
        while current != "/" {
            paths.append(current)
            let separator = current.lastIndex(of: "/")!
            current = separator == current.startIndex ? "/" : String(current[..<separator])
        }
        return paths
    }
    static func openRootDirectory(_ url: URL) throws -> Int32 {
        guard url.isFileURL, url.standardizedFileURL.path == url.path else { throw refused }
        var current = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard current >= 0 else { throw refused }
        do {
            var path = URL(fileURLWithPath: "/")
            for name in url.pathComponents.dropFirst() {
                let next = openat(current, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard next >= 0 else { throw refused }
                close(current); current = next
                path.appendPathComponent(name)
                var info = stat()
                guard fstat(current, &info) == 0, rootDirectoryAllowed(info, at: path.path) else { throw refused }
            }
            return current
        } catch { close(current); throw error }
    }
    static func rootDirectoryAllowed(_ info: stat, at path: String) -> Bool {
        guard info.st_uid == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_mode & 0o7002 == 0 else { return false }
        if info.st_mode & 0o020 == 0 { return true }
        // macOS' fixed Applications directory normally permits administrators
        // to install apps. This is not an allowance for any other ancestor or
        // for writable target bundles; those retain their stricter checks.
        guard path == "/Applications", let admin = getgrnam("admin") else { return false }
        return info.st_gid == admin.pointee.gr_gid
    }
    public static func run() throws {
        let team = try packageAuthority()
        let fence = try AccountFence(); try fence.check()
        let store = try RootReceiptStore(directory: directory)
        let previous: Receipt? = try store.read(receiptName)
        if let previous {
            guard previous.schemaVersion == 1, previous.kind == "shared-software-removal",
                  previous.bundles.map(\.path) == [application.path, helper.path], previous.id.utf8.count == 32,
                  previous.id.range(of: "^[a-f0-9]{32}$", options: .regularExpression) != nil else { throw refused }
            if previous.phase == "removed" && previous.removed == [application.path, helper.path] &&
                previous.bundles.allSatisfy({ var value = stat(); return lstat($0.path, &value) != 0 && errno == ENOENT }) {
                print(completion(settingsCleared: previous.settingsCleared)); return
            }
        }
        let app = try identity(application, identifier: "com.microsoft.amplifier.macos", team: team)
        let installer = try identity(helper, identifier: "com.microsoft.amplifier.online-installer", team: team)
        guard app.version == installer.version else { throw AdmissionFailure(stage: .pairVersion, role: .installedHelper) }
        guard app.build == installer.build else { throw AdmissionFailure(stage: .pairBuild, role: .installedHelper) }
        guard Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String == app.version else { throw AdmissionFailure(stage: .resourceVersion, role: .resource) }
        guard Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String == app.build else { throw AdmissionFailure(stage: .resourceBuild, role: .resource) }
        guard let source = Bundle.main.object(forInfoDictionaryKey: "AmplifierRemovalSource") as? String,
              source.utf8.count == 40 else { throw AdmissionFailure(stage: .resourceSource, role: .resource) }
        guard Bundle(url: helper)?.object(forInfoDictionaryKey: "AmplifierRemovalSource") as? String == source else { throw AdmissionFailure(stage: .pairSource, role: .installedHelper) }
        if let previous, !mayBeginAgain(previous: previous, current: [app, installer]) {
            throw PackageFailure.refused("The earlier removal is partial or unconfirmed for this software. Its original receipt and remaining files are kept. Opening this package does not repeat it. A new removal requires both apps to have been replaced by a matching signed Installer.")
        }
        try SoftwareUse.requireNoActiveConsumers()
        var saved = Receipt(schemaVersion: 1, kind: "shared-software-removal", id: UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
                            uid: fence.account.uid, bundles: [app, installer], phase: "confirming", clearNativeSettings: nil,
                            settingsCleared: false, removed: [])
        let offer = try SoftwareRemovalOffer(token: saved.id, uid: saved.uid)
        var admitted = false
        var confirmedWithoutCleanup = false
        var removalAdmitted = false
        var guardDiagnostic: GuardDiagnostic? = .init(stage: .childExchange, role: .application)
        do {
            var choice: SoftwareRemovalDecision?
            let (_, status) = try PackageProcess.exchange("/bin/launchctl", userArguments(fence.account),
                log: directory.appendingPathComponent("software-" + saved.id + ".log"), timeout: 900,
                beforeLaunch: {
                    guardDiagnostic = .init(stage: .accountFence, role: .pair)
                    try fence.check()
                    guardDiagnostic = .init(stage: .childExchange, role: .application)
                    if let previous {
                        try store.preserve(previous, from: receiptName, as: previous.id + ".json")
                    }
                    admitted = true; try store.write(saved, name: receiptName)
                }) { input, output, deadline, _ in
                    try PackageProcess.send(offer, to: input)
                    let decision = try SoftwareRemovalDecision(data: PackageProcess.readLine(output, maximum: 8192, deadline: deadline), offer: offer)
                    choice = decision
                    guardDiagnostic = .init(stage: .accountFence, role: .pair)
                    try fence.check()
                    guardDiagnostic = .init(stage: .childExchange, role: .application)
                    if !decision.removeForAllAccounts {
                        guardDiagnostic = .init(stage: .childSettlement, role: .application)
                        return
                    }
                    saved.phase = decision.clearNativeSettings ? "cleaning" : "confirmed"
                    saved.clearNativeSettings = decision.clearNativeSettings
                    try store.write(saved, name: receiptName)
                    var permission = try decision.permission(); permission.append(10); try input.write(contentsOf: permission)
                    let result = try SoftwareRemovalUserResult(data: PackageProcess.readLine(output, maximum: 8192, deadline: deadline), offer: offer, decision: decision)
                    saved.settingsCleared = result.settingsCleared
                    guardDiagnostic = .init(stage: .childSettlement, role: .application)
                }
            guardDiagnostic = .init(stage: .childDecision, role: .application)
            guard let choice else { throw refused }
            if !choice.removeForAllAccounts {
                guardDiagnostic = .init(stage: .childExit, role: .application)
                guard status == PackageFailure.cancelledExitStatus else { throw refused }
                guardDiagnostic = nil
                saved.phase = "cancelled"; try store.write(saved, name: receiptName); throw PackageFailure.cancelled
            }
            guardDiagnostic = .init(stage: .childExit, role: .application)
            guard status == 0 else { throw refused }
            confirmedWithoutCleanup = !choice.clearNativeSettings
            guardDiagnostic = .init(stage: .accountFence, role: .pair)
            try fence.check()
            guardDiagnostic = .init(stage: .exclusiveLeases, role: .pair)
            let leases = try SoftwareUse.exclusiveAdmissionForRemovalReportingFailure { target, failure in
                guardDiagnostic = .init(stage: .exclusiveLeases,
                                        role: target == .application ? .application : .installedHelper,
                                        lease: failure)
            }
            try withExtendedLifetime(leases) {
                for bundle in saved.bundles {
                    guardDiagnostic = .init(stage: .accountFence, role: .pair)
                    try fence.check()
                    guardDiagnostic = .init(stage: .consumerScan, role: .pair)
                    try SoftwareUse.requireNoActiveConsumersReportingFailure { guardDiagnostic?.scan = $0 }
                    // A successfully removed earlier target is no longer at its
                    // old name; its open lease remains held until both finish.
                    for lease in leases where !saved.removed.contains(where: { lease.executable.path.hasPrefix($0 + "/") }) {
                        guardDiagnostic = .init(stage: .leaseIdentity,
                                                role: lease.executable == SoftwareUse.Target.application.executable ? .application : .installedHelper)
                        try lease.verifyUnchanged()
                    }
                    guardDiagnostic = .init(stage: .bundleIdentity,
                                            role: bundle.path == application.path ? .application : .installedHelper)
                    guard try identity(URL(fileURLWithPath: bundle.path), identifier: bundle.identifier, team: team) == bundle else { throw refused }
                    // Durable intent immediately precedes the first destructive
                    // participant. Admission refusal above has no bundle effect.
                    guardDiagnostic = nil
                    removalAdmitted = true
                    saved.phase = "removing"; try store.write(saved, name: receiptName)
                    try SoftwareRemovalTree.remove(bundle)
                    saved.removed.append(bundle.path); try store.write(saved, name: receiptName)
                }
            }
            saved.phase = "removed"; try store.write(saved, name: receiptName)
            print(completion(settingsCleared: saved.settingsCleared))
        } catch PackageFailure.cancelled { throw PackageFailure.cancelled }
        catch {
            // Keep the original guard separate from the public outcome below.
            if let diagnostic = admissionDiagnostic(error, guardDiagnostic: guardDiagnostic) { fputs(diagnostic + "\n", stderr) }
            if admitted {
                saved.phase = interruptionPhase(confirmedWithoutCleanup: confirmedWithoutCleanup, removalAdmitted: removalAdmitted)
                try? store.write(saved, name: receiptName)
            }
            if saved.phase == "unchanged" {
                throw PackageFailure.refused("The apps are still in use or their identity changed. Software and native settings were not removed. Close the active app or Installer, then review a new removal. The earlier result is kept.")
            }
            if !admitted { throw PackageFailure.refused("Removal did not start. Software and native settings are unchanged. Review a new attempt after the current blocker ends.") }
            throw PackageFailure.refused("Removal is partial or unconfirmed, including any selected native-settings cleanup. The original receipt and remaining files are kept. Host chats, other accounts’ data and certificate trust were not removed. No operation was repeated.")
        }
    }
    static func completion(settingsCleared: Bool) -> String {
        "Amplifier and Installer were removed for all accounts. " +
        (settingsCleared ? "This account’s selected native settings were cleared. " : "Native settings were kept. ") +
        "Host services, chats, other accounts’ data and certificate trust were retained."
    }
    static func interruptionPhase(confirmedWithoutCleanup: Bool, removalAdmitted: Bool) -> String {
        confirmedWithoutCleanup && !removalAdmitted ? "unchanged" : "unknown"
    }
    static func mayBeginAgain(phase: String) -> Bool { ["cancelled", "unchanged", "removed"].contains(phase) }
    /// The caller has validated both current signed bundles against the
    /// extracted remover. A new pair is a new intent, never a retry of the
    /// earlier unknown operation. Version/CDHash alone proves no replacement.
    static func mayBeginAgain(previous: Receipt, current: [BundleIdentity]) -> Bool {
        let paths = [application.path, helper.path]
        guard previous.schemaVersion == 1, previous.kind == "shared-software-removal",
              previous.bundles.map(\.path) == paths, current.map(\.path) == paths else { return false }
        if mayBeginAgain(phase: previous.phase) { return true }
        guard ["confirming", "confirmed", "cleaning", "removing", "unknown"].contains(previous.phase) else { return false }
        return zip(previous.bundles, current).allSatisfy { prior, selected in
            prior.identifier == selected.identifier &&
                (prior.device != selected.device || prior.inode != selected.inode)
        }
    }
    static func userArguments(_ account: IntendedAccount) -> [String] {
        ["asuser", String(account.uid), "/usr/bin/sudo", "-n", "-H", "-u", "#\(account.uid)", "--", "/usr/bin/env", "-i",
         "HOME=\(account.home)", "USER=\(account.name)", "LOGNAME=\(account.name)", "PATH=/usr/bin:/bin:/usr/sbin:/sbin",
         application.appendingPathComponent("Contents/MacOS/Amplifier").path, "--software-removal-user"]
    }
}
#endif
