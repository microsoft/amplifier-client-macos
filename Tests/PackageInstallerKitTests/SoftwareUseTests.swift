#if os(macOS)
import Foundation
import XCTest
import Darwin
import HostProcess
@testable import PackageInstallerKit

final class SoftwareUseTests: XCTestCase {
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
        for status in [EACCES, EPERM, ESRCH, EAGAIN, ETIMEDOUT, EOVERFLOW] {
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
