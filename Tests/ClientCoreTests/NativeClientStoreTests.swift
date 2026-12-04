#if os(macOS)
import Foundation
import Darwin
import XCTest
@testable import ClientCore

final class NativeClientStoreTests: XCTestCase {
    private func fixture() throws -> URL {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("Amplifier-native-store-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: base) }
        let parent = base.appendingPathComponent("Application Support", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o755])
        // Bounded admission diagnostics only: no paths, record bytes or changed assertions.
        let savedErrno = errno
        defer { errno = savedErrno }
        let descriptor = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        let openError = descriptor < 0 ? errno : 0
        var bytes = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        var pathResult: Int32 = -1, pathError: Int32 = 0
        var opened = stat(), named = stat()
        var identitiesReadable = false
        if descriptor >= 0 {
            errno = 0
            pathResult = bytes.withUnsafeMutableBufferPointer { fcntl(descriptor, F_GETPATH, $0.baseAddress!) }
            pathError = errno
            identitiesReadable = fstat(descriptor, &opened) == 0 && lstat(parent.path, &named) == 0
            close(descriptor)
        }
        let pathAvailable = pathResult == 0 && bytes.contains(0) && bytes.first != 0
        let observed = pathAvailable ? String(cString: bytes) : ""
        let resolvedEqual = pathAvailable && URL(fileURLWithPath: observed).resolvingSymlinksInPath().path == parent.resolvingSymlinksInPath().path
        let fullIdentityEqual = identitiesReadable && opened.st_dev == named.st_dev && opened.st_ino == named.st_ino
            && opened.st_uid == named.st_uid && opened.st_gid == named.st_gid && opened.st_mode == named.st_mode
            && opened.st_flags == named.st_flags && opened.st_birthtimespec.tv_sec == named.st_birthtimespec.tv_sec
            && opened.st_birthtimespec.tv_nsec == named.st_birthtimespec.tv_nsec
        print("NATIVE_STORE_PATH openOK=\(descriptor >= 0) openErrno=\(openError) fgetpathResult=\(pathResult) fgetpathErrno=\(pathError) identitiesReadable=\(identitiesReadable) deviceEqual=\(identitiesReadable && opened.st_dev == named.st_dev) inodeEqual=\(identitiesReadable && opened.st_ino == named.st_ino) fullIdentityEqual=\(fullIdentityEqual) rawEqual=\(pathAvailable && observed == parent.path) resolvedEqual=\(resolvedEqual) inputResolved=\(parent.resolvingSymlinksInPath().path == parent.path)")
        return parent.appendingPathComponent("Amplifier for Mac", isDirectory: true)
    }
    private func directory(_ folder: URL, mode: mode_t = 0o700) throws {
        guard mkdir(folder.path, mode) == 0, chmod(folder.path, mode) == 0 else {
            throw NativeClientStore.Refusal.unavailable
        }
    }
    private func write(_ file: URL, _ data: Data = Data("saved".utf8)) throws {
        let descriptor = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw NativeClientStore.Refusal.unavailable }
        let stream = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? stream.close() }
        try stream.write(contentsOf: data)
    }
    private func info(_ file: URL) throws -> stat {
        var value = stat()
        guard lstat(file.path, &value) == 0 else { throw NativeClientStore.Refusal.unavailable }
        return value
    }
    private func replacement(_ file: URL, data: Data) throws {
        let new = file.deletingLastPathComponent().appendingPathComponent("replacement-" + UUID().uuidString)
        try write(new, data)
        guard rename(new.path, file.path) == 0 else { throw NativeClientStore.Refusal.unavailable }
    }

    func testAbsentFirstStartCreatesOnePrivateLockedOwnerAndReleasesItOnExit() throws {
        let folder = try fixture()
        var first: NativeClientStore? = try NativeClientStore(folder: folder)
        XCTAssertEqual(try info(folder).st_mode & 0o7777, 0o700)
        let lock = folder.appendingPathComponent("client.lock")
        XCTAssertEqual(try info(lock).st_mode & 0o7777, 0o600)
        XCTAssertEqual(try info(lock).st_nlink, 1)
        XCTAssertTrue(try XCTUnwrap(first).snapshot().files.isEmpty)
        try withExtendedLifetime(first) {
            XCTAssertThrowsError(try NativeClientStore(folder: folder))
            let descriptor = open(lock.path, O_RDWR | O_NOFOLLOW)
            XCTAssertGreaterThanOrEqual(descriptor, 0)
            defer { if descriptor >= 0 { close(descriptor) } }
            XCTAssertNotEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)
            try first?.verify()
        }
        let originalLock = try info(lock)
        first = nil
        let next = try NativeClientStore(folder: folder)
        try next.verify()
        XCTAssertEqual(try info(lock).st_ino, originalLock.st_ino)
    }

    func testExistingOrdinaryOwnerFlockRefusesRemovalWithoutChangingRecords() throws {
        let folder = try fixture(); try directory(folder)
        let journal = folder.appendingPathComponent("journal.json"); try write(journal)
        let lock = folder.appendingPathComponent("client.lock"); try write(lock, Data())
        let descriptor = open(lock.path, O_RDWR | O_NOFOLLOW)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        defer { if descriptor >= 0 { close(descriptor) } }
        XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)
        XCTAssertThrowsError(try NativeClientStore(folder: folder))
        XCTAssertEqual(try Data(contentsOf: journal), Data("saved".utf8))
        XCTAssertEqual(flock(descriptor, LOCK_UN), 0)
        let admitted = try NativeClientStore(folder: folder)
        try admitted.verify()
    }

    func testFirstStartCreatesOnlyMissingApplicationSupportBelowExistingOwnedParent() throws {
        let folder = try fixture(), parent = folder.deletingLastPathComponent()
        try FileManager.default.removeItem(at: parent)
        let store = try NativeClientStore(folder: folder)
        try store.verify()
        XCTAssertEqual(try info(parent).st_mode & 0o7777, 0o700)
        XCTAssertEqual(try info(folder).st_mode & 0o7777, 0o700)
        try withExtendedLifetime(store) {
            XCTAssertThrowsError(try NativeClientStore(folder: folder))
            try store.verify()
        }
        let missing = parent.deletingLastPathComponent().appendingPathComponent("missing/Library/Application Support/Amplifier for Mac")
        XCTAssertThrowsError(try NativeClientStore(folder: missing))
        XCTAssertFalse(FileManager.default.fileExists(atPath: parent.deletingLastPathComponent()
            .appendingPathComponent("missing").path))
    }

    func testOnlyFixedRecordsAreRemovedAndLockFolderAndUnknownNamesRemain() throws {
        let folder = try fixture(); let store = try NativeClientStore(folder: folder)
        for name in ["journal.json", "dismissals.json", "notification-status.json", "unknown-private-record.json"] {
            try write(folder.appendingPathComponent(name), Data(name.utf8))
        }
        let snapshot = try store.snapshot()
        XCTAssertEqual(Set(snapshot.files.keys), ["journal.json", "dismissals.json", "notification-status.json"])
        let originalFolder = try info(folder), originalLock = try info(folder.appendingPathComponent("client.lock"))
        try store.removeSettingsRecords(snapshot)
        try store.verify()
        XCTAssertTrue(try store.snapshot().files.isEmpty)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("unknown-private-record.json")),
                       Data("unknown-private-record.json".utf8))
        XCTAssertEqual(try info(folder).st_ino, originalFolder.st_ino)
        XCTAssertEqual(try info(folder.appendingPathComponent("client.lock")).st_ino, originalLock.st_ino)
        XCTAssertThrowsError(try store.removeSettingsRecords(snapshot), "A prior removal snapshot is not permission to replay")
    }

    func testSameContentReplacementAfterSnapshotRefusesBeforeAnyDeletion() throws {
        let folder = try fixture(); let store = try NativeClientStore(folder: folder)
        let journal = folder.appendingPathComponent("journal.json")
        let dismissals = folder.appendingPathComponent("dismissals.json")
        try write(journal); try write(dismissals)
        let snapshot = try store.snapshot()
        try replacement(journal, data: Data("saved".utf8))
        XCTAssertThrowsError(try store.verify(snapshot))
        XCTAssertThrowsError(try store.removeSettingsRecords(snapshot))
        XCTAssertEqual(try Data(contentsOf: journal), Data("saved".utf8))
        XCTAssertEqual(try Data(contentsOf: dismissals), Data("saved".utf8))
    }

    func testAppearedPreviouslyAbsentRecordAndDisappearedRecordRefuseDeletion() throws {
        let folder = try fixture(); let store = try NativeClientStore(folder: folder)
        let journal = folder.appendingPathComponent("journal.json"); try write(journal)
        let snapshot = try store.snapshot()
        let appeared = folder.appendingPathComponent("notification-status.json"); try write(appeared)
        XCTAssertThrowsError(try store.removeSettingsRecords(snapshot))
        XCTAssertEqual(try Data(contentsOf: journal), Data("saved".utf8))
        try FileManager.default.removeItem(at: appeared)
        try FileManager.default.removeItem(at: journal)
        XCTAssertThrowsError(try store.verify(snapshot))
    }

    func testChangedBytesAndPermissionsRefuseAndDoNotRepairFiles() throws {
        let folder = try fixture(); let store = try NativeClientStore(folder: folder)
        let journal = folder.appendingPathComponent("journal.json"); try write(journal)
        let snapshot = try store.snapshot()
        let stream = try FileHandle(forWritingTo: journal)
        try stream.write(contentsOf: Data("other".utf8)); try stream.close()
        XCTAssertThrowsError(try store.verify(snapshot))
        XCTAssertEqual(chmod(journal.path, 0o644), 0)
        XCTAssertThrowsError(try store.snapshot())
        XCTAssertEqual(try info(journal).st_mode & 0o7777, 0o644)
        XCTAssertEqual(try Data(contentsOf: journal), Data("other".utf8))
    }

    func testReplacedFolderAndParentFailEvenWithMatchingPrivateModes() throws {
        for replaceParent in [false, true] {
            let folder = try fixture(); let store = try NativeClientStore(folder: folder)
            let journal = folder.appendingPathComponent("journal.json"); try write(journal)
            let snapshot = try store.snapshot()
            let moved = replaceParent ? folder.deletingLastPathComponent() : folder
            let retained = moved.deletingLastPathComponent().appendingPathComponent("retained-original")
            try FileManager.default.moveItem(at: moved, to: retained)
            if replaceParent { try directory(folder.deletingLastPathComponent(), mode: 0o755) }
            try directory(folder); try write(journal, Data("new owner".utf8))
            XCTAssertThrowsError(try store.verify())
            XCTAssertThrowsError(try store.removeSettingsRecords(snapshot))
            XCTAssertEqual(try Data(contentsOf: journal), Data("new owner".utf8))
            let old = replaceParent ? retained.appendingPathComponent("Amplifier for Mac/journal.json")
                                    : retained.appendingPathComponent("journal.json")
            XCTAssertEqual(try Data(contentsOf: old), Data("saved".utf8))
        }
    }

    func testReplacedLockCannotAuthorizeOldStoreEvenWhenEmptyAndPrivate() throws {
        let folder = try fixture(); let store = try NativeClientStore(folder: folder)
        let lock = folder.appendingPathComponent("client.lock")
        try replacement(lock, data: Data())
        XCTAssertThrowsError(try store.verify())
        XCTAssertThrowsError(try store.snapshot())
    }

    func testUnsafeParentFolderAndLockAreRefusedWithoutModeChanges() throws {
        let folder = try fixture()
        let parent = folder.deletingLastPathComponent()
        XCTAssertEqual(chmod(parent.path, 0o775), 0)
        XCTAssertThrowsError(try NativeClientStore(folder: folder))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertEqual(try info(parent).st_mode & 0o7777, 0o775)
        XCTAssertEqual(chmod(parent.path, 0o755), 0)
        try directory(folder, mode: 0o755)
        XCTAssertThrowsError(try NativeClientStore(folder: folder))
        XCTAssertEqual(try info(folder).st_mode & 0o7777, 0o755)
        XCTAssertEqual(chmod(folder.path, 0o700), 0)
        let lock = folder.appendingPathComponent("client.lock"); try write(lock, Data())
        let alias = parent.appendingPathComponent("lock-alias")
        XCTAssertEqual(link(lock.path, alias.path), 0)
        XCTAssertThrowsError(try NativeClientStore(folder: folder))
        XCTAssertEqual(try info(lock).st_nlink, 2)
    }

    func testSymlinkFolderLockAndSettingsNeverFollowTheirTargets() throws {
        let folder = try fixture(), parent = folder.deletingLastPathComponent()
        let target = parent.appendingPathComponent("unrelated-private"); try directory(target)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: target)
        XCTAssertThrowsError(try NativeClientStore(folder: folder))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
        try FileManager.default.removeItem(at: folder); try directory(folder)
        let targetFile = target.appendingPathComponent("kept"); try write(targetFile)
        let lock = folder.appendingPathComponent("client.lock")
        try FileManager.default.createSymbolicLink(at: lock, withDestinationURL: targetFile)
        XCTAssertThrowsError(try NativeClientStore(folder: folder))
        try FileManager.default.removeItem(at: lock)
        let store = try NativeClientStore(folder: folder)
        let journal = folder.appendingPathComponent("journal.json")
        try FileManager.default.createSymbolicLink(at: journal, withDestinationURL: targetFile)
        XCTAssertThrowsError(try store.snapshot())
        XCTAssertEqual(try Data(contentsOf: targetFile), Data("saved".utf8))
    }

    func testCallerParentAndAncestorAliasesAreRefusedWithoutCreatingStateAtTheirTarget() throws {
        let folder = try fixture(), parent = folder.deletingLastPathComponent()
        let base = parent.deletingLastPathComponent()
        let parentAlias = base.appendingPathComponent("support-alias", isDirectory: true)
        let ancestorAlias = base.appendingPathComponent("ancestor-alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: parentAlias, withDestinationURL: parent)
        try FileManager.default.createSymbolicLink(at: ancestorAlias, withDestinationURL: base)
        for alias in [parentAlias.appendingPathComponent("Amplifier for Mac", isDirectory: true),
                      ancestorAlias.appendingPathComponent("Application Support/Amplifier for Mac", isDirectory: true)] {
            XCTAssertNotEqual(alias.deletingLastPathComponent().path,
                              alias.deletingLastPathComponent().resolvingSymlinksInPath().path)
            XCTAssertThrowsError(try NativeClientStore(folder: alias))
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        }
        let canonical = try NativeClientStore(folder: folder)
        try canonical.verify()
        XCTAssertTrue(try canonical.snapshot().files.isEmpty)
    }

    func testRecordBoundsTypeAndHardlinkRefuseBeforeReadingOrRemoving() throws {
        let folder = try fixture(); let store = try NativeClientStore(folder: folder)
        let journal = folder.appendingPathComponent("journal.json")
        XCTAssertEqual(mkfifo(journal.path, 0o600), 0)
        XCTAssertThrowsError(try store.snapshot(), "Nonblocking open cannot hang on a FIFO")
        try FileManager.default.removeItem(at: journal)
        try write(journal, Data())
        let stream = try FileHandle(forWritingTo: journal)
        try stream.truncate(atOffset: 8 * 1024 * 1024 + 1); try stream.close()
        XCTAssertThrowsError(try store.snapshot())
        XCTAssertEqual(try info(journal).st_size, 8 * 1024 * 1024 + 1)
        try FileManager.default.removeItem(at: journal); try write(journal)
        let alias = folder.appendingPathComponent("kept-alias")
        XCTAssertEqual(link(journal.path, alias.path), 0)
        XCTAssertThrowsError(try store.snapshot())
        XCTAssertEqual(try Data(contentsOf: alias), Data("saved".utf8))
    }

    func testSnapshotFromEarlierOwnerCannotBeReplayedAfterLockReacquisition() throws {
        let folder = try fixture()
        var first: NativeClientStore? = try NativeClientStore(folder: folder)
        let journal = folder.appendingPathComponent("journal.json"); try write(journal)
        let original = try XCTUnwrap(first).snapshot()
        first = nil
        let reopened = try NativeClientStore(folder: folder)
        XCTAssertThrowsError(try reopened.removeSettingsRecords(original))
        XCTAssertEqual(try Data(contentsOf: journal), Data("saved".utf8))
        try reopened.verify(reopened.snapshot())
    }
}
#endif
