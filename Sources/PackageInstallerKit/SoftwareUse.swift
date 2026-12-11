#if os(macOS)
import Foundation
import Darwin
import HostProcess

/// Admission belongs to the exact installed executable, not a saved PID or a
/// second lock-file catalogue. Only this candidate's marked entrypoints honour
/// the shared lease. A process snapshot alone is not an atomic exclusion rule.
public enum SoftwareUse {
    public static let admissionKey = "AmplifierSoftwareRemovalAdmission"
    public static let admissionValue = "executable-flock-v1"

    public enum Target: String, CaseIterable, Hashable {
        case application, installer
        public var bundle: URL {
            URL(fileURLWithPath: self == .application ? "/Applications/Amplifier.app" :
                "/Library/Application Support/Amplifier Installer/Amplifier Installer.app")
        }
        public var executable: URL {
            bundle.appendingPathComponent("Contents/MacOS/" + (self == .application ? "Amplifier" : "AmplifierPackageInstaller"))
        }
    }

    static var unavailable: PackageFailure {
        .refused("Amplifier could not confirm that its shared software is unused and unchanged. Nothing more was removed.")
    }
    static var busy: PackageFailure {
        .refused("Amplifier or its Installer is still in use. Close it in the account using it, then review removal again. No other account’s work was stopped.")
    }

    /// A closed projection of the result already read by the admission guard.
    /// No process identity, arguments or arbitrary error text cross this boundary.
    struct ScanFailure {
        enum Outcome: String { case busy, unavailable }
        let outcome: Outcome
        let diagnostic: String

        init(outcome: Outcome, status: Int32, refusal: amplifier_software_scan_refusal) {
            self.outcome = outcome
            let origin = refusal.origin, finalRead = refusal.final_read
            let supplemental = refusal.supplemental, platform = refusal.platform
            diagnostic = [
                "status=\(String(cString: amplifier_software_errno_name(status)))",
                "outcome=\(outcome.rawValue)",
                "origin=\(String(cString: amplifier_software_site_name(origin.site)))/\(String(cString: amplifier_software_errno_name(origin.error)))",
                "path-recheck=\(String(cString: amplifier_software_recheck_name(origin.path_recheck)))/\(String(cString: amplifier_software_errno_name(origin.path_recheck_error)))",
                "final-identity=\(String(cString: amplifier_software_recheck_name(refusal.final_identity)))",
                "final-read=\(String(cString: amplifier_software_site_name(finalRead.site)))/\(String(cString: amplifier_software_errno_name(finalRead.error)))",
                "final-path-recheck=\(String(cString: amplifier_software_recheck_name(finalRead.path_recheck)))/\(String(cString: amplifier_software_errno_name(finalRead.path_recheck_error)))",
                "supplemental=\(String(cString: amplifier_software_site_name(supplemental.site)))/\(String(cString: amplifier_software_errno_name(supplemental.error)))",
                "platform-phase=\(String(cString: amplifier_software_platform_phase_name(platform.phase)))",
                "platform=\(String(cString: amplifier_software_predicate_name(platform.observed, platform.platform_binary)))",
                "signed=\(String(cString: amplifier_software_predicate_name(platform.observed, platform.signed_code)))",
                "valid=\(String(cString: amplifier_software_predicate_name(platform.observed, platform.valid)))",
                "debugged=\(String(cString: amplifier_software_predicate_name(platform.observed, platform.debugged)))"
            ].joined(separator: " ")
        }
    }

    struct LeaseFailure {
        enum Stage: String, CaseIterable {
            case admissionContract, path, open, metadata, kernelPath, kernelPathIdentity, lock, namedIdentity
        }
        enum Outcome: String { case busy, unavailable }
        let stage: Stage
        let outcome: Outcome
        var diagnostic: String { "lease-check=\(stage.rawValue) lease-outcome=\(outcome.rawValue)" }
    }

    /// Called at normal app/helper entry and retained until that process exits.
    /// The signed package's extracted remover and development copies are not
    /// consumers of the two installed bundles and acquire no installed lease.
    public static func sharedAdmissionForCurrentExecutable() throws -> ExecutableLease? {
        guard let target = Target.allCases.first(where: { $0.bundle.path == Bundle.main.bundleURL.path }) else { return nil }
        try requireAdmissionContract(target)
        guard Bundle.main.executableURL?.absoluteString == target.executable.absoluteString else { throw unavailable }
        // Finder copies can belong to the installing account. Running takes a
        // lease on that exact file; root-owned software is required for removal.
        return try ExecutableLease(executable: target.executable, exclusive: false, owner: nil)
    }

    /// Caller first verifies the exact signed bundles. The marker is a versioned
    /// entrypoint contract, not a substitute for that signature/ownership check.
    /// Keep returned leases through every deletion boundary, rechecking identity
    /// and live consumers before deleting. Old unmarked software is refused.
    public static func exclusiveAdmissionForRemoval(targets: Set<Target> = Set(Target.allCases)) throws -> [ExecutableLease] {
        try exclusiveAdmissionForRemoval(targets: targets, observeFailure: nil)
    }
    static func exclusiveAdmissionForRemovalReportingFailure(_ observeFailure: @escaping (Target, LeaseFailure) -> Void) throws -> [ExecutableLease] {
        try exclusiveAdmissionForRemoval(targets: Set(Target.allCases), observeFailure: observeFailure)
    }
    static func exclusiveAdmissionForRemoval(targets: Set<Target>,
                                             observeFailure: ((Target, LeaseFailure) -> Void)?) throws -> [ExecutableLease] {
        guard geteuid() == 0, !targets.isEmpty else { throw unavailable }
        var leases: [ExecutableLease] = []
        for target in Target.allCases where targets.contains(target) {
            do { try requireAdmissionContract(target) }
            catch {
                observeFailure?(target, LeaseFailure(stage: .admissionContract, outcome: .unavailable))
                throw error
            }
            leases.append(try ExecutableLease(executable: target.executable, exclusive: true, owner: 0,
                                              observeFailure: { observeFailure?(target, $0) }))
        }
        return leases
    }

    static func requireAdmissionContract(_ target: Target) throws {
        try validateAdmissionBundle(Bundle(url: target.bundle), executable: target.executable)
    }
    static func validateAdmissionBundle(_ bundle: Bundle?, executable: @autoclosure () -> URL) throws {
        // Bundle may return a base-relative URL for the exact executable. Keep
        // the repair owner's absolute spelling rule, without resolving aliases.
        guard let bundle,
              bundle.object(forInfoDictionaryKey: admissionKey) as? String == admissionValue,
              bundle.executableURL?.absoluteString == executable().absoluteString else {
            throw PackageFailure.refused("This installed Amplifier version does not confirm safe shared-software removal. Its software and data were kept.")
        }
    }

    public static func requireNoActiveConsumers() throws {
        try requireNoActiveConsumers { result in amplifier_shared_software_use(&result) }
    }
    static func requireNoActiveConsumers(inspect: (inout amplifier_software_use) -> Int32) throws {
        try requireNoActiveConsumers(inspect: inspect, observeFailure: nil)
    }
    static func requireNoActiveConsumersReportingFailure(_ observeFailure: @escaping (ScanFailure) -> Void) throws {
        try requireNoActiveConsumers(inspect: { result in amplifier_shared_software_use(&result) },
                                     observeFailure: observeFailure)
    }
    static func requireNoActiveConsumers(inspect: (inout amplifier_software_use) -> Int32,
                                        observeFailure: ((ScanFailure) -> Void)?) throws {
        var result = amplifier_software_use()
        let status = inspect(&result)
        if status == 0 {
            guard result.pid == 0, result.use == 0, result.uid == 0,
                  result.start_seconds == 0, result.start_microseconds == 0 else {
                observeFailure?(ScanFailure(outcome: .unavailable, status: status, refusal: result.refusal))
                throw unavailable
            }
            return
        }
        if status == EBUSY, result.pid > 0, (1...3).contains(result.use),
           result.start_seconds > 0, result.start_microseconds < 1_000_000 {
            observeFailure?(ScanFailure(outcome: .busy, status: status, refusal: result.refusal))
            throw busy
        }
        observeFailure?(ScanFailure(outcome: .unavailable, status: status, refusal: result.refusal))
        throw unavailable
    }
}

/// A shared admission lease fences participating current app/helper entrypoints;
/// removal's exclusive lease covers the same inode. It never modifies the file,
/// changes permissions, creates a lock file, or signals a process.
public final class ExecutableLease {
    public let executable: URL
    private let descriptor: Int32
    private let device: dev_t
    private let inode: ino_t
    private let owner: uid_t

    init(executable: URL, exclusive: Bool, owner: uid_t?,
         observeFailure: ((SoftwareUse.LeaseFailure) -> Void)? = nil) throws {
        guard !exclusive || owner != nil else {
            observeFailure?(SoftwareUse.LeaseFailure(stage: .metadata, outcome: .unavailable))
            throw SoftwareUse.unavailable
        }
        guard executable.isFileURL, executable.path.hasPrefix("/"),
              executable.standardizedFileURL.path == executable.path,
              executable.resolvingSymlinksInPath().path == executable.path else {
            observeFailure?(SoftwareUse.LeaseFailure(stage: .path, outcome: .unavailable))
            throw SoftwareUse.unavailable
        }
        let fd = open(executable.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            observeFailure?(SoftwareUse.LeaseFailure(stage: .open, outcome: .unavailable))
            throw SoftwareUse.unavailable
        }
        var keep = false
        defer { if !keep { close(fd) } }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == (owner ?? info.st_uid), info.st_nlink == 1, info.st_mode & 0o022 == 0 else {
            observeFailure?(SoftwareUse.LeaseFailure(stage: .metadata, outcome: .unavailable))
            throw SoftwareUse.unavailable
        }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard path.withUnsafeMutableBytes({ fcntl(fd, F_GETPATH, $0.baseAddress!) }) == 0,
              path.contains(0) else {
            observeFailure?(SoftwareUse.LeaseFailure(stage: .kernelPath, outcome: .unavailable))
            throw SoftwareUse.unavailable
        }
        let observed = String(cString: path)
        // Resolve only the kernel's spelling, never a caller's alias. Exact
        // named/opened inode, owner, mode and link checks still bind the lease.
        guard observed.hasPrefix("/"),
              URL(fileURLWithPath: observed).resolvingSymlinksInPath().path == executable.path else {
            observeFailure?(SoftwareUse.LeaseFailure(stage: .kernelPathIdentity, outcome: .unavailable))
            throw SoftwareUse.unavailable
        }
        guard flock(fd, (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB) == 0 else {
            if errno == EWOULDBLOCK || errno == EAGAIN {
                observeFailure?(SoftwareUse.LeaseFailure(stage: .lock, outcome: .busy))
                throw SoftwareUse.busy
            }
            observeFailure?(SoftwareUse.LeaseFailure(stage: .lock, outcome: .unavailable))
            throw SoftwareUse.unavailable
        }
        var named = stat()
        guard lstat(executable.path, &named) == 0, named.st_dev == info.st_dev, named.st_ino == info.st_ino,
              named.st_uid == info.st_uid, named.st_nlink == 1, named.st_mode & S_IFMT == S_IFREG,
              named.st_mode & 0o022 == 0 else {
            observeFailure?(SoftwareUse.LeaseFailure(stage: .namedIdentity, outcome: .unavailable))
            throw SoftwareUse.unavailable
        }
        self.executable = executable; descriptor = fd; device = info.st_dev; inode = info.st_ino; self.owner = info.st_uid
        keep = true
    }
    deinit { flock(descriptor, LOCK_UN); close(descriptor) }

    public func verifyUnchanged() throws {
        var opened = stat(), named = stat()
        guard fstat(descriptor, &opened) == 0, lstat(executable.path, &named) == 0,
              opened.st_dev == device, opened.st_ino == inode,
              named.st_dev == device, named.st_ino == inode,
              opened.st_uid == owner, named.st_uid == owner,
              opened.st_nlink == 1, named.st_nlink == 1,
              opened.st_mode & S_IFMT == S_IFREG, named.st_mode & S_IFMT == S_IFREG,
              opened.st_mode & 0o022 == 0, named.st_mode & 0o022 == 0 else { throw SoftwareUse.unavailable }
    }
}
#endif
