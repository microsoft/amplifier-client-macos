#if os(macOS)
import Foundation
import XCTest
import Darwin
import HostProcess
@testable import PackageInstallerKit

final class SoftwareUseTests: XCTestCase {
    private func admissionBundle(executableName: String = "Amplifier",
                                 marker: Any? = SoftwareUse.admissionValue) throws -> (bundle: Bundle, executable: URL) {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("Amplifier-admission-bundle-" + UUID().uuidString, isDirectory: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent(executableName == "Amplifier" ? "Amplifier.app" : "Amplifier Installer.app",
                                              isDirectory: true)
        let macOS = app.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        let binary = macOS.appendingPathComponent(executableName, isDirectory: false)
        try Data("synthetic executable, never launched".utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: binary.path)
        var metadata: [String: Any] = ["CFBundleIdentifier": "com.example.software-use",
                                      "CFBundleExecutable": executableName, "CFBundlePackageType": "APPL"]
        if let marker { metadata[SoftwareUse.admissionKey] = marker }
        try PropertyListSerialization.data(fromPropertyList: metadata, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        return (try XCTUnwrap(Bundle(url: app)), binary)
    }

    func testAdmissionBundleAcceptsExactAbsoluteExecutableAcrossFoundationRepresentations() throws {
        for name in ["Amplifier", "AmplifierPackageInstaller"] {
            let fixture = try admissionBundle(executableName: name)
            let observed = try XCTUnwrap(fixture.bundle.executableURL)
            let relative = try XCTUnwrap(URL(string: name, relativeTo: fixture.executable.deletingLastPathComponent()))
            XCTAssertNotNil(relative.baseURL)
            XCTAssertEqual(observed.absoluteString, fixture.executable.absoluteString)
            // Actual Bundle resolution exercises Foundation's representation;
            // these synthetic files grant neither signing nor installed-path authority.
            for expected in [fixture.executable, try XCTUnwrap(URL(string: fixture.executable.absoluteString)), relative] {
                XCTAssertEqual(expected.absoluteString, observed.absoluteString)
                try SoftwareUse.validateAdmissionBundle(fixture.bundle, executable: expected)
            }
        }
    }

    func testAdmissionBundleRefusesMissingBundleAndMissingWrongOrNonStringMarker() throws {
        let fixture = try admissionBundle()
        let publicMessage = "This installed Amplifier version does not confirm safe shared-software removal. Its software and data were kept."
        var expectedReads = 0
        func expected(_ url: URL) -> URL { expectedReads += 1; return url }
        XCTAssertThrowsError(try SoftwareUse.validateAdmissionBundle(nil, executable: expected(fixture.executable))) { error in
            XCTAssertTrue(error is PackageFailure)
            XCTAssertEqual(error.localizedDescription, publicMessage)
        }
        // Each Bundle has a distinct path; never rewrite cached bundle metadata.
        let markers: [Any?] = [nil, "different-admission", true]
        for marker in markers {
            let invalid = try admissionBundle(marker: marker)
            XCTAssertThrowsError(try SoftwareUse.validateAdmissionBundle(invalid.bundle, executable: expected(invalid.executable))) { error in
                XCTAssertTrue(error is PackageFailure)
                XCTAssertEqual(error.localizedDescription, publicMessage)
            }
        }
        XCTAssertEqual(expectedReads, 0, "Missing bundles or invalid markers must refuse before evaluating the expected executable")
    }

    func testAdmissionBundleRefusesOtherExecutableURIsAndSymlinkSpelling() throws {
        let fixture = try admissionBundle(), binary = fixture.executable
        let alias = fixture.bundle.bundleURL.deletingLastPathComponent().appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: binary.deletingLastPathComponent())
        let aliasedExecutable = alias.appendingPathComponent(binary.lastPathComponent)
        XCTAssertEqual(aliasedExecutable.resolvingSymlinksInPath().path, binary.path)
        XCTAssertNotEqual(aliasedExecutable.absoluteString, binary.absoluteString)
        for changed in [binary.deletingLastPathComponent().appendingPathComponent("Other"),
                        try XCTUnwrap(URL(string: binary.absoluteString + "?query")),
                        try XCTUnwrap(URL(string: binary.absoluteString + "#fragment")),
                        try XCTUnwrap(URL(string: binary.absoluteString.replacingOccurrences(of: "file:///", with: "file://localhost/"))),
                        try XCTUnwrap(URL(string: "https://example.invalid/Amplifier")), aliasedExecutable] {
            XCTAssertThrowsError(try SoftwareUse.validateAdmissionBundle(fixture.bundle, executable: changed))
        }
        XCTAssertEqual(try Data(contentsOf: binary), Data("synthetic executable, never launched".utf8))
    }

    func testUserOwnedSharedLeaseDoesNotGrantRootOwnedRemoval() throws {
        try XCTSkipIf(getuid() == 0 || geteuid() == 0,
                      "An ordinary account is required for a non-root-owned executable.")
        let file = try executable()
        var before = stat()
        XCTAssertEqual(lstat(file.path, &before), 0)
        XCTAssertEqual(before.st_uid, geteuid())
        XCTAssertNotEqual(before.st_uid, 0)
        var shared: ExecutableLease? = try ExecutableLease(executable: file, exclusive: false, owner: nil)
        try XCTUnwrap(shared).verifyUnchanged()
        try withExtendedLifetime(shared) {
            XCTAssertThrowsError(try ExecutableLease(executable: file, exclusive: true, owner: before.st_uid)) { error in
                XCTAssertEqual(error.localizedDescription, SoftwareUse.busy.localizedDescription)
            }
        }
        shared = nil
        var refusals: [SoftwareUse.LeaseFailure] = []
        XCTAssertThrowsError(try ExecutableLease(executable: file, exclusive: true, owner: 0,
                                                 observeFailure: { refusals.append($0) })) { error in
            XCTAssertEqual(error.localizedDescription, SoftwareUse.unavailable.localizedDescription)
        }
        XCTAssertEqual(refusals.map(\.stage), [.metadata], "Removal must refuse ownership, not a leftover shared lock")
        let available = try ExecutableLease(executable: file, exclusive: true, owner: before.st_uid)
        try available.verifyUnchanged()
        var after = stat()
        XCTAssertEqual(lstat(file.path, &after), 0)
        XCTAssertEqual(after.st_dev, before.st_dev)
        XCTAssertEqual(after.st_ino, before.st_ino)
        XCTAssertEqual(after.st_uid, before.st_uid)
        XCTAssertEqual(after.st_mode, before.st_mode)
        XCTAssertEqual(after.st_nlink, before.st_nlink)
        XCTAssertEqual(try Data(contentsOf: file), Data("synthetic executable identity".utf8))
    }

    func testSharedLeaseWithoutRequiredOwnerKeepsModeAndInodeChecks() throws {
        let file = try executable()
        XCTAssertThrowsError(try ExecutableLease(executable: file, exclusive: true, owner: nil))
        let shared = try ExecutableLease(executable: file, exclusive: false, owner: nil)
        try shared.verifyUnchanged()
        try FileManager.default.setAttributes([.posixPermissions: 0o522], ofItemAtPath: file.path)
        XCTAssertThrowsError(try shared.verifyUnchanged())
        XCTAssertThrowsError(try ExecutableLease(executable: file, exclusive: false, owner: nil))
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: file.path)
        try shared.verifyUnchanged()
        let replacement = file.appendingPathExtension("replacement")
        try Data("different synthetic executable".utf8).write(to: replacement)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: replacement.path)
        XCTAssertEqual(rename(replacement.path, file.path), 0)
        XCTAssertThrowsError(try shared.verifyUnchanged())
    }

    private func executable() throws -> URL {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("Amplifier-software-use-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("program")
        try Data("synthetic executable identity".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: file.path)
        // Bounded admission diagnostics only: no paths, executable bytes or changed assertions.
        let savedErrno = errno
        defer { errno = savedErrno }
        let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        let openError = descriptor < 0 ? errno : 0
        var bytes = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        var pathResult: Int32 = -1, pathError: Int32 = 0
        var opened = stat(), named = stat()
        var identitiesReadable = false
        if descriptor >= 0 {
            errno = 0
            pathResult = bytes.withUnsafeMutableBytes { fcntl(descriptor, F_GETPATH, $0.baseAddress!) }
            pathError = errno
            identitiesReadable = fstat(descriptor, &opened) == 0 && lstat(file.path, &named) == 0
            close(descriptor)
        }
        let pathAvailable = pathResult == 0 && bytes.contains(0) && bytes.first != 0
        let observed = pathAvailable ? String(cString: bytes) : ""
        let resolvedEqual = pathAvailable && URL(fileURLWithPath: observed).resolvingSymlinksInPath().path == file.resolvingSymlinksInPath().path
        print("EXECUTABLE_LEASE_PATH openOK=\(descriptor >= 0) openErrno=\(openError) fgetpathResult=\(pathResult) fgetpathErrno=\(pathError) identitiesReadable=\(identitiesReadable) deviceEqual=\(identitiesReadable && opened.st_dev == named.st_dev) inodeEqual=\(identitiesReadable && opened.st_ino == named.st_ino) rawEqual=\(pathAvailable && observed == file.path) resolvedEqual=\(resolvedEqual) inputResolved=\(file.resolvingSymlinksInPath().path == file.path)")
        return file
    }

    func testSharedLeasesExcludeRemovalUntilEveryParticipatingOwnerExits() throws {
        let file = try executable()
        var first: ExecutableLease? = try ExecutableLease(executable: file, exclusive: false, owner: getuid())
        var second: ExecutableLease? = try ExecutableLease(executable: file, exclusive: false, owner: getuid())
        try first?.verifyUnchanged(); try second?.verifyUnchanged()
        XCTAssertThrowsError(try ExecutableLease(executable: file, exclusive: true, owner: getuid()))
        first = nil
        XCTAssertThrowsError(try ExecutableLease(executable: file, exclusive: true, owner: getuid()))
        second = nil
        let exclusive = try ExecutableLease(executable: file, exclusive: true, owner: getuid())
        try exclusive.verifyUnchanged()
        XCTAssertThrowsError(try ExecutableLease(executable: file, exclusive: false, owner: getuid()))
        XCTAssertEqual(try Data(contentsOf: file), Data("synthetic executable identity".utf8))
    }

    func testLeaseNeverTreatsReplacementAliasOrWritableFileAsSameSoftware() throws {
        let file = try executable()
        let lease = try ExecutableLease(executable: file, exclusive: true, owner: getuid())
        let replacement = file.appendingPathExtension("replacement")
        try Data("new program".utf8).write(to: replacement)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: replacement.path)
        XCTAssertEqual(rename(replacement.path, file.path), 0)
        XCTAssertThrowsError(try lease.verifyUnchanged())
        let alias = file.appendingPathExtension("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: file)
        XCTAssertThrowsError(try ExecutableLease(executable: alias, exclusive: false, owner: getuid()))
        let linked = file.appendingPathExtension("linked")
        try FileManager.default.linkItem(at: file, to: linked)
        XCTAssertThrowsError(try ExecutableLease(executable: file, exclusive: false, owner: getuid()))
        try FileManager.default.removeItem(at: linked)
        XCTAssertThrowsError(try ExecutableLease(executable: file, exclusive: false, owner: getuid() + 1))
        try FileManager.default.setAttributes([.posixPermissions: 0o522], ofItemAtPath: file.path)
        XCTAssertThrowsError(try ExecutableLease(executable: file, exclusive: false, owner: getuid()))
    }

    func testLeaseFailureObserverNamesTheOriginalOpenMetadataAndBusyRefusalsOnce() throws {
        let file = try executable()
        func assertRefusal(_ selected: URL, stage: SoftwareUse.LeaseFailure.Stage,
                           outcome: SoftwareUse.LeaseFailure.Outcome) {
            var originalMessage: String?
            XCTAssertThrowsError(try ExecutableLease(executable: selected, exclusive: true, owner: getuid())) { error in
                XCTAssertTrue(error is PackageFailure)
                originalMessage = error.localizedDescription
            }
            var observations: [SoftwareUse.LeaseFailure] = []
            XCTAssertThrowsError(try ExecutableLease(executable: selected, exclusive: true, owner: getuid(),
                observeFailure: { observations.append($0) })) { error in
                XCTAssertTrue(error is PackageFailure)
                XCTAssertEqual(error.localizedDescription, originalMessage)
                XCTAssertEqual(error.localizedDescription,
                               outcome == .busy ? SoftwareUse.busy.localizedDescription : SoftwareUse.unavailable.localizedDescription)
            }
            XCTAssertEqual(observations.count, 1)
            XCTAssertEqual(observations.first?.stage, stage)
            XCTAssertEqual(observations.first?.outcome, outcome)
            XCTAssertEqual(observations.first?.diagnostic,
                           "lease-check=\(stage.rawValue) lease-outcome=\(outcome.rawValue)")
        }
        assertRefusal(file.appendingPathExtension("missing"), stage: .open, outcome: .unavailable)
        var consumer: ExecutableLease? = try ExecutableLease(executable: file, exclusive: false, owner: getuid())
        withExtendedLifetime(consumer) { assertRefusal(file, stage: .lock, outcome: .busy) }
        consumer = nil
        try FileManager.default.setAttributes([.posixPermissions: 0o522], ofItemAtPath: file.path)
        assertRefusal(file, stage: .metadata, outcome: .unavailable)
        XCTAssertEqual(try Data(contentsOf: file), Data("synthetic executable identity".utf8))
    }

    func testCallerAncestorAliasIsRefusedWhileCanonicalExecutableStillAcquiresLease() throws {
        let file = try executable(), root = file.deletingLastPathComponent()
        let alias = root.appendingPathComponent("ancestor-alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        let selected = alias.appendingPathComponent("program")
        XCTAssertNotEqual(selected.path, selected.resolvingSymlinksInPath().path)
        for exclusive in [false, true] {
            XCTAssertThrowsError(try ExecutableLease(executable: selected, exclusive: exclusive, owner: getuid()))
        }
        let canonical = try ExecutableLease(executable: file, exclusive: true, owner: getuid())
        try canonical.verifyUnchanged()
        XCTAssertEqual(try Data(contentsOf: file), Data("synthetic executable identity".utf8))
    }

    func testUnavailableOrMalformedObservationIsNeverAbsence() throws {
        try SoftwareUse.requireNoActiveConsumers { _ in 0 }
        for status in [EACCES, EPERM, EIO, ENOENT, ESRCH, EAGAIN, ETIMEDOUT, EOVERFLOW] {
            XCTAssertThrowsError(try SoftwareUse.requireNoActiveConsumers { _ in status })
        }
        XCTAssertThrowsError(try SoftwareUse.requireNoActiveConsumers { value in value.pid = 42; return 0 })
        XCTAssertThrowsError(try SoftwareUse.requireNoActiveConsumers { _ in EBUSY })
        for use in Int32(1)...Int32(3) {
            XCTAssertThrowsError(try SoftwareUse.requireNoActiveConsumers { value in
                value.pid = 42; value.uid = getuid(); value.start_seconds = 1; value.use = use
                return EBUSY
            })
        }
    }

    func testSuccessfulScanReadsOnceAndDoesNotPublishFailureObservation() throws {
        var reads = 0, observations = 0
        try SoftwareUse.requireNoActiveConsumers(inspect: { _ in
            reads += 1
            return 0
        }, observeFailure: { _ in observations += 1 })
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(observations, 0)
    }

    func testFailureObservationPreservesTheOriginalRefusalWithOneReadAndCallback() {
        typealias Outcome = SoftwareUse.ScanFailure.Outcome
        var cases: [(Int32, amplifier_software_use, Outcome)] = []
        let statuses: [Int32] = [EACCES, EPERM, EIO, ENOENT, ESRCH, EAGAIN, ETIMEDOUT,
                                 EOVERFLOW, EINVAL, ENOMEM, ENOTSUP, Int32.min, Int32.max]
        for status in statuses { cases.append((status, amplifier_software_use(), .unavailable)) }
        let malformedSuccesses: [(inout amplifier_software_use) -> Void] = [
            { $0.pid = 42 }, { $0.uid = 501 }, { $0.use = 1 },
            { $0.start_seconds = 123 }, { $0.start_microseconds = 456 }
        ]
        for change in malformedSuccesses {
            var value = amplifier_software_use(); change(&value)
            cases.append((0, value, .unavailable))
        }
        var busy = amplifier_software_use()
        busy.pid = 42; busy.uid = 501; busy.start_seconds = 123; busy.start_microseconds = 456
        for use in Int32(1)...Int32(3) {
            busy.use = use
            cases.append((EBUSY, busy, .busy))
        }
        let malformedConsumers: [(inout amplifier_software_use) -> Void] = [
            { $0.pid = 0 }, { $0.pid = -1 }, { $0.use = 0 }, { $0.use = 4 },
            { $0.start_seconds = 0 }, { $0.start_microseconds = 1_000_000 }
        ]
        for change in malformedConsumers {
            var value = busy; change(&value)
            cases.append((EBUSY, value, .unavailable))
        }
        cases.append((EBUSY, amplifier_software_use(), .unavailable))

        for (status, value, expected) in cases {
            var reads = 0
            let inspect: (inout amplifier_software_use) -> Int32 = { result in
                reads += 1; result = value; return status
            }
            var originalMessage: String?
            XCTAssertThrowsError(try SoftwareUse.requireNoActiveConsumers(inspect: inspect)) { error in
                XCTAssertTrue(error is PackageFailure)
                originalMessage = error.localizedDescription
            }
            XCTAssertEqual(reads, 1)
            reads = 0
            var observations: [SoftwareUse.ScanFailure] = []
            XCTAssertThrowsError(try SoftwareUse.requireNoActiveConsumers(inspect: inspect,
                observeFailure: { observations.append($0) })) { error in
                XCTAssertTrue(error is PackageFailure)
                XCTAssertEqual(error.localizedDescription, originalMessage)
                XCTAssertEqual(error.localizedDescription,
                               expected == .busy ? SoftwareUse.busy.localizedDescription : SoftwareUse.unavailable.localizedDescription)
            }
            XCTAssertEqual(reads, 1)
            XCTAssertEqual(observations.count, 1)
            XCTAssertEqual(observations.first?.outcome, expected)
        }
    }

    func testScanFailureProjectionKeepsDistinctClosedRefusalFactsWithoutIdentity() throws {
        var result = amplifier_software_use()
        result.pid = 731_947; result.uid = 918_273
        result.start_seconds = 123_456_789; result.start_microseconds = 654_321
        result.refusal.origin.site = Int32(AMPLIFIER_SCAN_FIRST_PATH.rawValue)
        result.refusal.origin.error = ENOENT
        result.refusal.origin.path_recheck = Int32(AMPLIFIER_RECHECK_SAME_LIVE.rawValue)
        result.refusal.final_identity = Int32(AMPLIFIER_RECHECK_CHANGED.rawValue)
        result.refusal.final_read.site = Int32(AMPLIFIER_SCAN_EXECUTION_CHANGED.rawValue)
        result.refusal.final_read.error = EAGAIN
        result.refusal.final_read.path_recheck = Int32(AMPLIFIER_RECHECK_REFUSED.rawValue)
        result.refusal.final_read.path_recheck_error = EACCES
        result.refusal.supplemental.site = Int32(AMPLIFIER_SCAN_PLATFORM_ADMISSION.rawValue)
        result.refusal.supplemental.error = EPERM
        result.refusal.platform.phase = Int32(AMPLIFIER_PLATFORM_BEFORE_ARGUMENTS.rawValue)
        result.refusal.platform.observed = 1
        result.refusal.platform.platform_binary = 0; result.refusal.platform.signed_code = 1
        result.refusal.platform.valid = 1; result.refusal.platform.debugged = 0
        var captured: SoftwareUse.ScanFailure?
        XCTAssertThrowsError(try SoftwareUse.requireNoActiveConsumers(inspect: { value in
            value = result; return EAGAIN
        }, observeFailure: { captured = $0 }))
        let line = try XCTUnwrap(captured).diagnostic
        for field in ["status=EAGAIN", "outcome=unavailable", "origin=first-path/ENOENT",
                      "path-recheck=same-live/none", "final-identity=changed",
                      "final-read=execution-changed/EAGAIN", "final-path-recheck=read-refused/EACCES",
                      "supplemental=platform-admission/EPERM", "platform-phase=before-arguments",
                      "platform=false", "signed=true", "valid=true", "debugged=false"] {
            XCTAssertTrue(line.contains(field), "Missing closed observation field: \(field)")
        }
        XCTAssertLessThan(line.utf8.count, 1024)
        XCTAssertFalse(line.contains("\n"))
        XCTAssertNil(line.rangeOfCharacter(from: .decimalDigits), "Process identities must never reach the projection")
        for privateField in ["pid=", "uid=", "start", "argv", "/Users/"] { XCTAssertFalse(line.contains(privateField)) }
    }

    func testScanFailureProjectionMapsExtremeValuesToClosedOtherTokens() {
        for unknown in [Int32.min, -1, Int32.max] {
            var refusal = amplifier_software_scan_refusal()
            refusal.origin.site = unknown; refusal.origin.error = unknown
            refusal.origin.path_recheck = unknown; refusal.origin.path_recheck_error = unknown
            refusal.final_identity = unknown
            refusal.final_read.site = unknown; refusal.final_read.error = unknown
            refusal.final_read.path_recheck = unknown; refusal.final_read.path_recheck_error = unknown
            refusal.supplemental.site = unknown; refusal.supplemental.error = unknown
            refusal.platform.phase = unknown; refusal.platform.observed = unknown
            refusal.platform.platform_binary = unknown; refusal.platform.signed_code = unknown
            refusal.platform.valid = unknown; refusal.platform.debugged = unknown
            let line = SoftwareUse.ScanFailure(outcome: .unavailable, status: unknown, refusal: refusal).diagnostic
            for field in ["status=other", "origin=other/other", "path-recheck=other/other",
                          "final-identity=other", "final-read=other/other", "final-path-recheck=other/other",
                          "supplemental=other/other", "platform-phase=other", "platform=other",
                          "signed=other", "valid=other", "debugged=other"] {
                XCTAssertTrue(line.contains(field), "Unknown values must remain closed: \(field)")
            }
            XCTAssertLessThan(line.utf8.count, 1024)
            XCTAssertNil(line.rangeOfCharacter(from: .decimalDigits))
            XCTAssertFalse(line.contains("\n"))
        }
    }

    func testReadFailureMeansGoneOnlyAfterIdentityConfirmsExit() {
        // A successful BSD read alone does not resolve a failed executable
        // path. Zero also covers a saved argument error after the caller's
        // existing final identity read succeeded and matched.
        let cases: [(Int32, Int32, Int32)] = [
            (ESRCH, 0, EIO), (ESRCH, EACCES, EIO), (ESRCH, EPERM, EIO), (ESRCH, EAGAIN, EIO),
            (ESRCH, ESRCH, ESRCH), (ENOENT, ESRCH, ESRCH), (EACCES, ESRCH, ESRCH),
            (ENOENT, 0, ENOENT), (ENOENT, EACCES, ENOENT), (ENOENT, EAGAIN, ENOENT),
            (EACCES, 0, EACCES), (EIO, EPERM, EIO), (EINVAL, EAGAIN, EINVAL)
        ]
        for (readError, identityStatus, expected) in cases {
            XCTAssertEqual(amplifier_software_read_status(readError, identityStatus), expected,
                           "read error \(readError), identity status \(identityStatus)")
        }
    }

    func testOnlyValidSignedUndebuggedPlatformCodeCanSupplementAMissingPath() {
        // XNU cs_blobs.h flags; a platform PATH bit is deliberately insufficient.
        let valid: UInt32 = 0x1, platform: UInt32 = 0x04000000, signed: UInt32 = 0x20000000
        let debugged: UInt32 = 0x10000000, platformPath: UInt32 = 0x08000000
        XCTAssertEqual(amplifier_software_platform_status(valid | platform | signed), 0)
        XCTAssertEqual(amplifier_software_platform_status(valid | platform | signed | platformPath), 0)
        for flags in [0, valid, platform, signed, valid | signed | platformPath,
                      platform | signed, valid | platform, valid | signed,
                      valid | platform | signed | debugged, UInt32.max] {
            XCTAssertEqual(amplifier_software_platform_status(flags), EPERM)
        }
    }

    func testPlatformFailureProjectionSeparatesAllPredicatesAndBothReadPhases() {
        let bits: [UInt32] = [0x04000000, 0x20000000, 0x1, 0x10000000]
        for combination in 0..<16 {
            let expected = (0..<4).map { Int32((combination >> $0) & 1) }
            let flags = zip(bits, expected).reduce(UInt32(0)) { $0 | ($1.1 == 1 ? $1.0 : 0) }
            let before = amplifier_software_platform_status(flags)
            for phase in [AMPLIFIER_PLATFORM_BEFORE_ARGUMENTS, AMPLIFIER_PLATFORM_AFTER_ARGUMENTS] {
                var facts = amplifier_software_platform_facts()
                amplifier_software_platform_observation(flags, Int32(phase.rawValue), &facts)
                XCTAssertEqual(facts.phase, Int32(phase.rawValue)); XCTAssertEqual(facts.observed, 1)
                XCTAssertEqual([facts.platform_binary, facts.signed_code, facts.valid, facts.debugged], expected)
                XCTAssertEqual(amplifier_software_platform_status(flags), before)
            }
        }
        XCTAssertEqual(String(cString: amplifier_software_platform_phase_name(Int32(AMPLIFIER_PLATFORM_NONE.rawValue))), "none")
        XCTAssertEqual(String(cString: amplifier_software_platform_phase_name(Int32(AMPLIFIER_PLATFORM_BEFORE_ARGUMENTS.rawValue))), "before-arguments")
        XCTAssertEqual(String(cString: amplifier_software_platform_phase_name(Int32(AMPLIFIER_PLATFORM_AFTER_ARGUMENTS.rawValue))), "after-arguments")
        for unknown in [Int32.min, -1, Int32.max] {
            XCTAssertEqual(String(cString: amplifier_software_platform_phase_name(unknown)), "other")
            XCTAssertEqual(String(cString: amplifier_software_predicate_name(unknown, 0)), "other")
            XCTAssertEqual(String(cString: amplifier_software_predicate_name(1, unknown)), "other")
        }
        XCTAssertEqual(String(cString: amplifier_software_predicate_name(0, 0)), "unobserved")
        XCTAssertEqual(String(cString: amplifier_software_predicate_name(0, Int32.max)), "unobserved")
        XCTAssertEqual(String(cString: amplifier_software_predicate_name(1, 0)), "false")
        XCTAssertEqual(String(cString: amplifier_software_predicate_name(1, 1)), "true")
    }

    func testExecutionWitnessRefusesExecReuseAndEveryChangedIdentityField() {
        var original = amplifier_software_execution()
        original.pid = 42; original.uid = 501; original.start_seconds = 123
        original.start_microseconds = 456; original.uniqueid = 789; original.idversion = 3
        var same = original
        XCTAssertEqual(amplifier_software_same_execution(&original, &same), 1)
        let changes: [(inout amplifier_software_execution) -> Void] = [
            { $0.pid += 1 }, { $0.uid += 1 }, { $0.start_seconds += 1 },
            { $0.start_microseconds += 1 }, { $0.uniqueid += 1 }, { $0.idversion += 1 }
        ]
        for change in changes {
            var changed = original; change(&changed)
            XCTAssertEqual(amplifier_software_same_execution(&original, &changed), 0)
        }
        let invalid: [(inout amplifier_software_execution) -> Void] = [
            { $0.pid = 0 }, { $0.pid = -1 }, { $0.start_seconds = 0 },
            { $0.start_microseconds = 1_000_000 }, { $0.uniqueid = 0 }, { $0.idversion = 0 }
        ]
        for change in invalid {
            var missing = original; change(&missing)
            var copy = missing
            XCTAssertEqual(amplifier_software_same_execution(&missing, &copy), 0)
        }
        XCTAssertEqual(amplifier_software_same_execution(nil, &original), 0)
        XCTAssertEqual(amplifier_software_same_execution(&original, nil), 0)
    }

    func testActualUnlinkedAppleProcessKeepsKernelIdentityAndBootstrapExclusion() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("Amplifier-platform-use-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        var rootMayBeRemoved = true
        defer { if rootMayBeRemoved { try? FileManager.default.removeItem(at: root) } }
        // The existing readable-path branch inspects Python-named interpreters.
        // This copied Apple executable makes that branch testable without an
        // installed Python dependency or any bootstrap code execution.
        let executable = root.appendingPathComponent("python3.13")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/cat"), to: executable)
        let marker = root.appendingPathComponent("synthetic-bootstrap.pyz").path
        guard mkfifo(marker, 0o600) == 0 else { XCTFail("Could not create owned input FIFO"); return }
        let input = open(marker, O_RDWR | O_NONBLOCK | O_CLOEXEC)
        guard input >= 0 else { XCTFail("Could not open owned input FIFO"); return }
        var inputOpen = true
        defer { if inputOpen { close(input) } }
        let child = Process(), output = Pipe()
        child.executableURL = executable
        // One owned direct process reads a synthetic FIFO, not a .pyz program.
        child.arguments = [marker]
        child.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C"]
        child.standardInput = FileHandle.nullDevice; child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        try child.run()
        rootMayBeRemoved = false
        defer {
            close(input); inputOpen = false // Normal EOF ends this exact cat.
            let deadline = Date().addingTimeInterval(5)
            while child.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
            XCTAssertFalse(child.isRunning, "Owned native fixture did not settle after input EOF")
            rootMayBeRemoved = !child.isRunning
            try? output.fileHandleForReading.close(); try? output.fileHandleForWriting.close()
        }
        var byte: UInt8 = 82
        guard write(input, &byte, 1) == 1 else { XCTFail("Owned input readiness write failed"); return }
        var ready = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&ready, 1, 5_000) == 1,
              try output.fileHandleForReading.read(upToCount: 1) == Data([82]) else {
            XCTFail("Owned Apple process did not read its synthetic input"); return
        }
        XCTAssertTrue(child.isRunning)
        try FileManager.default.removeItem(at: executable) // Only this task-owned copy.
        var path = [CChar](repeating: 0, count: 4096), identity = amplifier_software_use()
        let capacity = UInt32(path.count)
        let pathStatus = amplifier_process_identity(child.processIdentifier, &path, capacity, &identity)
        guard pathStatus == 0 || pathStatus == ENOENT else {
            XCTFail("Owned process identity refused at a different boundary"); return
        }
        if pathStatus == 0 {
            // This runner can still return a valid kernel pathname after unlink.
            // Do not manufacture an ENOENT or claim the exceptional path ran.
            XCTAssertEqual(String(cString: path), executable.path)
            print("SOFTWARE_USE_UNLINKED_PATH route=readable-path")
        } else {
            XCTAssertEqual(path[0], 0) // Generic identity never invents a pathname.
            XCTAssertEqual(identity.refusal.origin.path_recheck, Int32(AMPLIFIER_RECHECK_SAME_LIVE.rawValue))
            print("SOFTWARE_USE_UNLINKED_PATH route=missing-path")
        }
        for (bootstrap, expected) in [(marker + "-other", Int32(0)), (marker, Int32(3))] {
            var observed = amplifier_software_use()
            let status = amplifier_process_software_use(child.processIdentifier,
                "/nonexistent-app", "/nonexistent-installer", bootstrap, &observed)
            XCTAssertEqual(status, 0, "Native process/bootstrap classification refused")
            XCTAssertEqual(observed.use, expected)
            XCTAssertEqual(observed.pid, child.processIdentifier)
            XCTAssertEqual(observed.uid, getuid())
            XCTAssertEqual(observed.refusal.supplemental.site, Int32(AMPLIFIER_SCAN_NONE.rawValue))
            if observed.refusal.origin.error == ENOENT {
                XCTAssertTrue([Int32(AMPLIFIER_SCAN_FIRST_PATH.rawValue), Int32(AMPLIFIER_SCAN_SECOND_PATH.rawValue)]
                    .contains(observed.refusal.origin.site))
                XCTAssertEqual(observed.refusal.origin.path_recheck, Int32(AMPLIFIER_RECHECK_SAME_LIVE.rawValue))
                XCTAssertEqual(observed.refusal.final_identity, Int32(AMPLIFIER_RECHECK_SAME_LIVE.rawValue))
                print("SOFTWARE_USE_BOOTSTRAP route=missing-path expectedUse=\(expected)")
            } else {
                XCTAssertEqual(observed.refusal.origin.site, Int32(AMPLIFIER_SCAN_NONE.rawValue))
                XCTAssertEqual(observed.refusal.origin.error, 0)
                XCTAssertEqual(observed.refusal.final_identity, Int32(AMPLIFIER_RECHECK_NONE.rawValue))
                print("SOFTWARE_USE_BOOTSTRAP route=readable-path expectedUse=\(expected)")
            }
        }
    }

    func testScanDiagnosticNamesAreClosedAndUnknownValuesStayOther() {
        let sites: [(amplifier_software_site, String)] = [
            (AMPLIFIER_SCAN_NONE, "none"), (AMPLIFIER_SCAN_INPUT, "input"),
            (AMPLIFIER_SCAN_PROCESS_LIST, "process-list"), (AMPLIFIER_SCAN_LIST_BOUND, "process-list-bound"),
            (AMPLIFIER_SCAN_ALLOCATION, "allocation"), (AMPLIFIER_SCAN_DEADLINE, "deadline"),
            (AMPLIFIER_SCAN_BSD_BEFORE, "bsd-before"), (AMPLIFIER_SCAN_FIRST_PATH, "first-path"),
            (AMPLIFIER_SCAN_BSD_AFTER_FIRST, "bsd-after-first-path"),
            (AMPLIFIER_SCAN_IDENTITY_AFTER_FIRST, "identity-after-first-path"),
            (AMPLIFIER_SCAN_SECOND_PATH, "second-path"), (AMPLIFIER_SCAN_PATH_CONSISTENCY, "path-consistency"),
            (AMPLIFIER_SCAN_BSD_FINAL, "bsd-final"), (AMPLIFIER_SCAN_IDENTITY_FINAL, "identity-final"),
            (AMPLIFIER_SCAN_BOOTSTRAP_ARGUMENTS, "bootstrap-arguments"),
            (AMPLIFIER_SCAN_ARGUMENT_BOUND, "argument-bound"), (AMPLIFIER_SCAN_ARGUMENT_SHAPE, "argument-shape"),
            (AMPLIFIER_SCAN_IDENTITY_RECHECK, "identity-recheck"), (AMPLIFIER_SCAN_CONSUMER, "consumer"),
            (AMPLIFIER_SCAN_EXECUTION_READ, "execution-read"), (AMPLIFIER_SCAN_EXECUTION_CHANGED, "execution-changed"),
            (AMPLIFIER_SCAN_PLATFORM_READ, "platform-read"), (AMPLIFIER_SCAN_PLATFORM_ADMISSION, "platform-admission")
        ]
        for (site, name) in sites {
            XCTAssertEqual(String(cString: amplifier_software_site_name(Int32(site.rawValue))), name)
        }
        let errors: [(Int32, String)] = [
            (0, "none"), (EACCES, "EACCES"), (EAGAIN, "EAGAIN"), (EBUSY, "EBUSY"),
            (EINVAL, "EINVAL"), (EIO, "EIO"), (ENOENT, "ENOENT"), (ENOMEM, "ENOMEM"),
            (ENOTSUP, "ENOTSUP"), (EOVERFLOW, "EOVERFLOW"), (EPERM, "EPERM"),
            (ESRCH, "ESRCH"), (ETIMEDOUT, "ETIMEDOUT")
        ]
        for (error, name) in errors {
            XCTAssertEqual(String(cString: amplifier_software_errno_name(error)), name)
        }
        let rechecks: [(amplifier_software_recheck, String)] = [
            (AMPLIFIER_RECHECK_NONE, "none"), (AMPLIFIER_RECHECK_SAME_LIVE, "same-live"),
            (AMPLIFIER_RECHECK_GONE, "gone"), (AMPLIFIER_RECHECK_CHANGED, "changed"),
            (AMPLIFIER_RECHECK_REFUSED, "read-refused")
        ]
        for (recheck, name) in rechecks {
            XCTAssertEqual(String(cString: amplifier_software_recheck_name(Int32(recheck.rawValue))), name)
        }
        for unknown in [Int32.min, -1, Int32.max] {
            XCTAssertEqual(String(cString: amplifier_software_site_name(unknown)), "other")
            XCTAssertEqual(String(cString: amplifier_software_errno_name(unknown)), "other")
            XCTAssertEqual(String(cString: amplifier_software_recheck_name(unknown)), "other")
        }
    }

    func testInvalidIdentityInputPreservesResultAndRecordsOnlyFixedRefusal() {
        var result = amplifier_software_use()
        result.pid = 42; result.uid = 501; result.use = 3
        result.start_seconds = 123; result.start_microseconds = 456
        result.refusal.origin.site = Int32.max
        result.refusal.final_read.error = Int32.max
        result.refusal.final_identity = Int32.max
        result.refusal.supplemental.site = Int32.max
        // Invalid input returns before any kernel read; diagnostics must not
        // erase the caller's original identity fields or retain stale facts.
        XCTAssertEqual(amplifier_process_identity(0, nil, 0, &result), EINVAL)
        XCTAssertEqual(result.pid, 42); XCTAssertEqual(result.uid, 501); XCTAssertEqual(result.use, 3)
        XCTAssertEqual(result.start_seconds, 123); XCTAssertEqual(result.start_microseconds, 456)
        XCTAssertEqual(result.refusal.origin.site, Int32(AMPLIFIER_SCAN_INPUT.rawValue))
        XCTAssertEqual(result.refusal.origin.error, EINVAL)
        XCTAssertEqual(result.refusal.supplemental.site, 0)
        XCTAssertEqual([result.refusal.origin.path_recheck, result.refusal.origin.path_recheck_error,
            result.refusal.final_read.site, result.refusal.final_read.error,
            result.refusal.final_read.path_recheck, result.refusal.final_read.path_recheck_error,
            result.refusal.final_identity], [Int32](repeating: 0, count: 7))
    }

    func testActualKernelIdentityNamesOnlyCurrentProcessAndPathBoundary() throws {
        var path = [CChar](repeating: 0, count: 4096), identity = amplifier_software_use()
        let capacity = UInt32(path.count)
        XCTAssertEqual(amplifier_process_identity(getpid(), &path, capacity, &identity), 0)
        XCTAssertEqual(identity.pid, getpid()); XCTAssertEqual(identity.uid, geteuid())
        XCTAssertGreaterThan(identity.start_seconds, 0)
        XCTAssertLessThan(identity.start_microseconds, 1_000_000)
        let actual = String(cString: path)
        XCTAssertTrue(actual.hasPrefix("/"))
        var matching = amplifier_software_use()
        XCTAssertEqual(amplifier_process_software_use(getpid(), actual,
            "/nonexistent-installer", "/nonexistent-bootstrap", &matching), 0)
        XCTAssertEqual(matching.use, 1)
        XCTAssertEqual(matching.start_seconds, identity.start_seconds)
        XCTAssertEqual(matching.start_microseconds, identity.start_microseconds)
        var unrelated = amplifier_software_use()
        XCTAssertEqual(amplifier_process_software_use(getpid(), actual + "-other",
            "/nonexistent-installer", "/nonexistent-bootstrap", &unrelated), 0)
        XCTAssertEqual(unrelated.use, 0)
        for observation in [identity, matching, unrelated] {
            let facts = observation.refusal
            XCTAssertEqual([facts.origin.site, facts.origin.error,
                facts.origin.path_recheck, facts.origin.path_recheck_error,
                facts.final_read.site, facts.final_read.error,
                facts.final_read.path_recheck, facts.final_read.path_recheck_error,
                facts.final_identity], [Int32](repeating: 0, count: 9))
        }
    }

    func testCurrentDevelopmentProcessDoesNotClaimInstalledAdmission() throws {
        XCTAssertFalse(SoftwareUse.Target.allCases.contains { $0.bundle.path == Bundle.main.bundleURL.path })
        XCTAssertNil(try SoftwareUse.sharedAdmissionForCurrentExecutable())
        XCTAssertEqual(SoftwareUse.Target.application.executable.path, "/Applications/Amplifier.app/Contents/MacOS/Amplifier")
        XCTAssertEqual(SoftwareUse.Target.installer.executable.path,
            "/Library/Application Support/Amplifier Installer/Amplifier Installer.app/Contents/MacOS/AmplifierPackageInstaller")
        XCTAssertEqual(SoftwareUse.admissionKey, "AmplifierSoftwareRemovalAdmission")
        XCTAssertEqual(SoftwareUse.admissionValue, "executable-flock-v1")
    }
}
#endif
