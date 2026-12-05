#if os(macOS)
import Foundation
import Darwin
import XCTest
@testable import PackageInstallerKit

final class SoftwareRemovalTreeTests: XCTestCase {
    func testStockApplicationsParentUsesOnlyTheFixedAdministratorAllowance() throws {
        var actual = stat()
        XCTAssertEqual(lstat("/Applications", &actual), 0)
        XCTAssertTrue(SoftwareRemoval.rootDirectoryAllowed(actual, at: "/Applications"),
                      "Observe the actual ordinary native runner parent, without changing it")
        guard let admin = getgrnam("admin") else { return XCTFail("macOS admin group is unavailable") }
        var standard = stat(); standard.st_uid = 0; standard.st_gid = admin.pointee.gr_gid
        standard.st_mode = mode_t(S_IFDIR) | 0o775
        XCTAssertTrue(SoftwareRemoval.rootDirectoryAllowed(standard, at: "/Applications"))
        XCTAssertFalse(SoftwareRemoval.rootDirectoryAllowed(standard, at: "/Library"))
        XCTAssertFalse(SoftwareRemoval.rootDirectoryAllowed(standard, at: "/Applications/Amplifier.app"))
        standard.st_mode |= 0o002
        XCTAssertFalse(SoftwareRemoval.rootDirectoryAllowed(standard, at: "/Applications"))
        standard.st_mode = mode_t(S_IFDIR) | 0o775; standard.st_gid += 1
        XCTAssertFalse(SoftwareRemoval.rootDirectoryAllowed(standard, at: "/Applications"))
        standard.st_gid = admin.pointee.gr_gid; standard.st_uid = 501
        XCTAssertFalse(SoftwareRemoval.rootDirectoryAllowed(standard, at: "/Applications"))
    }
    private struct Tree {
        let container, subject, sibling: URL
        let descriptor: Int32
        let identity: stat
    }
    private func withTree(_ body: (Tree) throws -> Void) throws {
        let files = FileManager.default
        let container = files.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("software-removal-tree-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: container, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: container) }
        let subject = container.appendingPathComponent("Synthetic.app", isDirectory: true)
        let sibling = container.appendingPathComponent("retained", isDirectory: true)
        for directory in [subject, sibling] {
            try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        let descriptor = open(subject.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { close(descriptor) }
        var identity = stat()
        guard fstat(descriptor, &identity) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        XCTAssertEqual(identity.st_uid, getuid())
        try body(Tree(container: container, subject: subject, sibling: sibling, descriptor: descriptor, identity: identity))
    }
    private func write(_ text: String, to file: URL, mode: mode_t = 0o600) throws {
        try Data(text.utf8).write(to: file)
        guard chmod(file.path, mode) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    }
    private func directory(_ url: URL, mode: Int = 0o700) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: mode])
    }
    private func walk(_ tree: Tree, deleting: Bool, count: inout Int, depth: Int = 0) throws {
        try SoftwareRemovalTree.walk(tree.descriptor, device: tree.identity.st_dev, owner: getuid(),
                                     deleting: deleting, depth: depth, count: &count)
    }
    func testPreflightThenNestedDeletionKeepsRootDescriptorAndSiblingData() throws {
        try withTree { tree in
            let contents = tree.subject.appendingPathComponent("Contents")
            let resources = contents.appendingPathComponent("Resources")
            try directory(contents); try directory(resources)
            try write("synthetic metadata", to: contents.appendingPathComponent("Info.plist"))
            try write("synthetic resource", to: resources.appendingPathComponent("icon"))
            let retained = tree.sibling.appendingPathComponent("keep.txt")
            try write("keep this exact sibling", to: retained)
            var count = 0
            try walk(tree, deleting: false, count: &count)
            XCTAssertEqual(count, 4)
            XCTAssertEqual(try Data(contentsOf: resources.appendingPathComponent("icon")), Data("synthetic resource".utf8))
            count = 0
            try walk(tree, deleting: true, count: &count)
            XCTAssertEqual(count, 4)
            XCTAssertEqual(try SoftwareRemovalTree.names(tree.descriptor), [])
            XCTAssertTrue(FileManager.default.fileExists(atPath: tree.subject.path), "The internal walk removes children, not an arbitrary root")
            XCTAssertEqual(try Data(contentsOf: retained), Data("keep this exact sibling".utf8))
        }
    }
    func testSymlinksAreUnlinkedWithoutFollowingAbsoluteRelativeOrMissingTargets() throws {
        try withTree { tree in
            let nested = tree.sibling.appendingPathComponent("nested")
            try directory(nested)
            let retained = nested.appendingPathComponent("keep.txt")
            try write("not part of the deletion", to: retained)
            for (name, target) in [("absolute", tree.sibling.path), ("relative", "../retained"), ("dangling", "missing")] {
                XCTAssertEqual(symlink(target, tree.subject.appendingPathComponent(name).path), 0)
            }
            var count = 0
            try walk(tree, deleting: false, count: &count)
            XCTAssertEqual(count, 3, "A linked directory contributes one link, not its target tree")
            count = 0
            try walk(tree, deleting: true, count: &count)
            XCTAssertEqual(count, 3)
            XCTAssertTrue(try SoftwareRemovalTree.names(tree.descriptor).isEmpty)
            XCTAssertEqual(try Data(contentsOf: retained), Data("not part of the deletion".utf8))
        }
    }
    func testHardlinkedFileIsRefusedBeforeEitherLinkIsDeleted() throws {
        try withTree { tree in
            let outside = tree.sibling.appendingPathComponent("shared-file")
            let inside = tree.subject.appendingPathComponent("alias")
            try write("two links must remain", to: outside)
            XCTAssertEqual(link(outside.path, inside.path), 0)
            for deleting in [false, true] {
                var count = 0
                XCTAssertThrowsError(try walk(tree, deleting: deleting, count: &count))
                XCTAssertEqual(try Data(contentsOf: inside), Data("two links must remain".utf8))
                XCTAssertEqual(try Data(contentsOf: outside), Data("two links must remain".utf8))
                var info = stat(); XCTAssertEqual(lstat(outside.path, &info), 0)
                XCTAssertEqual(info.st_nlink, 2)
            }
        }
    }
    func testWritableFileAndDirectoryAreRefusedWithoutRemovingThem() throws {
        for isDirectory in [false, true] {
            try withTree { tree in
                let entry = tree.subject.appendingPathComponent("unsafe")
                if isDirectory { try directory(entry); XCTAssertEqual(chmod(entry.path, 0o777), 0) }
                else { try write("retain unsafe file", to: entry, mode: 0o666) }
                var count = 0
                XCTAssertThrowsError(try walk(tree, deleting: false, count: &count))
                count = 0
                XCTAssertThrowsError(try walk(tree, deleting: true, count: &count))
                XCTAssertTrue(FileManager.default.fileExists(atPath: entry.path))
                if !isDirectory { XCTAssertEqual(try Data(contentsOf: entry), Data("retain unsafe file".utf8)) }
            }
        }
    }
    func testDirectoryEnumerationIsRepeatableSortedAndDoesNotFollowEntries() throws {
        try withTree { tree in
            for name in ["z", ".hidden", "a", "résumé"] { try write("entry", to: tree.subject.appendingPathComponent(name)) }
            let expected = ["z", ".hidden", "a", "résumé"].sorted()
            XCTAssertEqual(try SoftwareRemovalTree.names(tree.descriptor), expected)
            XCTAssertEqual(try SoftwareRemovalTree.names(tree.descriptor), expected,
                           "Enumeration must not consume the caller's directory position")
            XCTAssertThrowsError(try SoftwareRemovalTree.names(-1))
        }
    }
    func testCountAndDepthBoundsRefuseBeforeDeletingTheNextEntry() throws {
        try withTree { tree in
            let leaf = tree.subject.appendingPathComponent("leaf")
            try write("bounded", to: leaf)
            var count = SoftwareRemovalTree.maximumEntries
            XCTAssertThrowsError(try walk(tree, deleting: true, count: &count))
            XCTAssertEqual(try Data(contentsOf: leaf), Data("bounded".utf8))
            count = 0
            XCTAssertThrowsError(try walk(tree, deleting: true, count: &count, depth: SoftwareRemovalTree.maximumDepth))
            XCTAssertEqual(count, 0)
            XCTAssertTrue(FileManager.default.fileExists(atPath: leaf.path))
            count = SoftwareRemovalTree.maximumEntries - 1
            try walk(tree, deleting: true, count: &count, depth: SoftwareRemovalTree.maximumDepth - 1)
            XCTAssertEqual(count, SoftwareRemovalTree.maximumEntries)
            XCTAssertTrue(try SoftwareRemovalTree.names(tree.descriptor).isEmpty)
        }
        try withTree { tree in
            let child = tree.subject.appendingPathComponent("child")
            try directory(child); try write("not reached", to: child.appendingPathComponent("leaf"))
            var count = 0
            XCTAssertThrowsError(try walk(tree, deleting: true, count: &count, depth: SoftwareRemovalTree.maximumDepth - 1))
            XCTAssertEqual(try Data(contentsOf: child.appendingPathComponent("leaf")), Data("not reached".utf8))
        }
    }
    func testStatValidationRejectsMountOwnerFlagsLinksAndUnsupportedTypes() throws {
        var regular = stat()
        regular.st_dev = 7; regular.st_uid = getuid(); regular.st_ino = 12
        regular.st_mode = mode_t(S_IFREG) | 0o600; regular.st_nlink = 1
        try SoftwareRemovalTree.validate(regular, device: 7, owner: getuid())
        var invalid: [stat] = []
        var changed = regular; changed.st_dev = 8; invalid.append(changed)
        changed = regular; changed.st_uid = getuid() == 0 ? 1 : 0; invalid.append(changed)
        changed = regular; changed.st_flags = UInt32(UF_IMMUTABLE); invalid.append(changed)
        changed = regular; changed.st_nlink = 2; invalid.append(changed)
        changed = regular; changed.st_nlink = 0; invalid.append(changed)
        for mode in [mode_t(0o620), mode_t(0o602)] {
            changed = regular; changed.st_mode = mode_t(S_IFREG) | mode; invalid.append(changed)
        }
        for kind in [S_IFIFO, S_IFSOCK, S_IFCHR, S_IFBLK] {
            changed = regular; changed.st_mode = mode_t(kind) | 0o600; invalid.append(changed)
        }
        for info in invalid { XCTAssertThrowsError(try SoftwareRemovalTree.validate(info, device: 7, owner: getuid())) }
        var symbolic = regular; symbolic.st_mode = mode_t(S_IFLNK) | 0o777
        try SoftwareRemovalTree.validate(symbolic, device: 7, owner: getuid())
        var directory = regular; directory.st_mode = mode_t(S_IFDIR) | 0o700; directory.st_nlink = 3
        try SoftwareRemovalTree.validate(directory, device: 7, owner: getuid())
        changed = directory; changed.st_nlink = 2
        XCTAssertTrue(SoftwareRemovalTree.same(directory, changed), "Deleting a child directory can change its parent's link count")
        changed = regular; changed.st_nlink = 2
        XCTAssertFalse(SoftwareRemovalTree.same(regular, changed))
        changed = directory; changed.st_ino += 1
        XCTAssertFalse(SoftwareRemovalTree.same(directory, changed), "A replacement directory is never the held object")
    }
    func testProductionRemovalRejectsAnArbitraryRootEvenWithItsExactStatIdentity() throws {
        try withTree { tree in
            let leaf = tree.subject.appendingPathComponent("keep")
            try write("not a production bundle", to: leaf)
            let identity = SoftwareRemoval.BundleIdentity(path: tree.subject.path, identifier: "com.microsoft.amplifier.macos",
                team: "ABCDEFGHIJ", codeHash: String(repeating: "a", count: 40), version: "1.0.0", build: "1",
                device: UInt64(tree.identity.st_dev), inode: UInt64(tree.identity.st_ino))
            XCTAssertThrowsError(try SoftwareRemovalTree.remove(identity))
            XCTAssertEqual(try Data(contentsOf: leaf), Data("not a production bundle".utf8))
            XCTAssertEqual(try SoftwareRemovalTree.names(tree.descriptor), ["keep"])
        }
    }
}
#endif
