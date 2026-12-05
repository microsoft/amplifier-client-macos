#if os(macOS)
import Foundation
import Darwin

/// One lifetime lock for ordinary native state and explicit settings removal.
/// The folder and its lock remain after removal; first start cannot invent a
/// second, unlocked owner merely because the settings records are absent.
public final class NativeClientStore {
    public enum Refusal: Error { case unavailable }
    public static var location: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Amplifier for Mac", isDirectory: true)
    }
    private static let recordNames = ["journal.json", "dismissals.json", "notification-status.json"]
    private static let maximumRecordSize = 8 * 1024 * 1024

    fileprivate struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t
        let owner: uid_t
        let group: gid_t
        let mode: mode_t
        let flags: UInt32
        let birth: [Int64]
        init(_ value: stat) {
            device = value.st_dev; inode = value.st_ino
            owner = value.st_uid; group = value.st_gid; mode = value.st_mode
            flags = value.st_flags
            birth = [Int64(value.st_birthtimespec.tv_sec), Int64(value.st_birthtimespec.tv_nsec)]
        }
    }
    fileprivate struct RecordWitness: Equatable {
        let identity: Identity
        let size: off_t
        let modification: [Int64]
        let change: [Int64]
        init(_ value: stat) {
            identity = Identity(value); size = value.st_size
            modification = [Int64(value.st_mtimespec.tv_sec), Int64(value.st_mtimespec.tv_nsec)]
            change = [Int64(value.st_ctimespec.tv_sec), Int64(value.st_ctimespec.tv_nsec)]
        }
    }
    fileprivate final class Record {
        let descriptor: Int32
        let witness: RecordWitness
        let data: Data
        init(descriptor: Int32, witness: RecordWitness, data: Data) {
            self.descriptor = descriptor; self.witness = witness; self.data = data
        }
        deinit { Darwin.close(descriptor) }
    }
    public struct Snapshot {
        public let files: [String: Data]
        fileprivate let owner: UUID
        fileprivate let records: [String: Record]
        fileprivate init(owner: UUID, records: [String: Record]) {
            self.owner = owner; self.records = records
            files = records.mapValues(\.data)
        }
    }

    private let folder: URL
    private let parent: URL
    private let parentDescriptor: Int32
    private let folderDescriptor: Int32
    private let lockDescriptor: Int32
    private let parentIdentity: Identity
    private let folderIdentity: Identity
    private let lockIdentity: Identity
    private let owner = UUID()

    public init(folder: URL = NativeClientStore.location) throws {
        let parent = folder.deletingLastPathComponent()
        guard folder.isFileURL, folder.path.hasPrefix("/"),
              folder.path == folder.standardizedFileURL.path,
              folder.lastPathComponent == "Amplifier for Mac",
              parent.path == parent.resolvingSymlinksInPath().path,
              getuid() == geteuid() else { throw Refusal.unavailable }
        let parentFD = try Self.openParent(parent)
        var folderFD: Int32 = -1, lockFD: Int32 = -1, retained = false
        defer {
            if !retained {
                if lockFD >= 0 { Darwin.close(lockFD) }
                if folderFD >= 0 { Darwin.close(folderFD) }
                Darwin.close(parentFD)
            }
        }
        let parentInfo = try Self.directory(parentFD, privateOnly: false)
        try Self.namedParent(parent, descriptor: parentFD, identity: Identity(parentInfo))
        if mkdirat(parentFD, "Amplifier for Mac", 0o700) != 0, errno != EEXIST {
            throw Refusal.unavailable
        }
        folderFD = openat(parentFD, "Amplifier for Mac", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folderFD >= 0 else { throw Refusal.unavailable }
        let folderInfo = try Self.directory(folderFD, privateOnly: true)
        lockFD = openat(folderFD, "client.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard lockFD >= 0 else { throw Refusal.unavailable }
        let lockInfo = try Self.regular(lockFD)
        guard lockInfo.st_mode & 0o7777 == 0o600, lockInfo.st_size == 0,
              flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { throw Refusal.unavailable }

        self.folder = folder; self.parent = parent
        parentDescriptor = parentFD; folderDescriptor = folderFD; lockDescriptor = lockFD
        parentIdentity = Identity(parentInfo); folderIdentity = Identity(folderInfo); lockIdentity = Identity(lockInfo)
        // From this point self owns the descriptors, including a failed final
        // witness check. Never unlink a possibly shared lock on failure.
        retained = true
        try verify()
    }
    deinit {
        Darwin.close(lockDescriptor)
        Darwin.close(folderDescriptor)
        Darwin.close(parentDescriptor)
    }

    private static func openParent(_ parent: URL) throws -> Int32 {
        let existing = Darwin.open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if existing >= 0 { return existing }
        guard errno == ENOENT, parent.lastPathComponent == "Application Support" else {
            throw Refusal.unavailable
        }
        // A first native start may precede Application Support creation. Only
        // create that fixed entry in the already-owned Library; never recreate
        // missing ancestors or follow a replacement path through them.
        let library = parent.deletingLastPathComponent()
        let descriptor = Darwin.open(library.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw Refusal.unavailable }
        defer { Darwin.close(descriptor) }
        let identity = Identity(try directory(descriptor, privateOnly: false))
        try namedParent(library, descriptor: descriptor, identity: identity)
        if mkdirat(descriptor, "Application Support", 0o700) != 0, errno != EEXIST {
            throw Refusal.unavailable
        }
        let created = openat(descriptor, "Application Support", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard created >= 0 else { throw Refusal.unavailable }
        do {
            let current = Identity(try directory(created, privateOnly: false))
            try namedParent(parent, descriptor: created, identity: current)
            try namedParent(library, descriptor: descriptor, identity: identity)
            return created
        } catch {
            Darwin.close(created)
            throw error
        }
    }

    private static func directory(_ descriptor: Int32, privateOnly: Bool) throws -> stat {
        var value = stat()
        guard fstat(descriptor, &value) == 0,
              value.st_mode & S_IFMT == S_IFDIR, value.st_nlink > 0,
              value.st_uid == getuid(), value.st_mode & 0o700 == 0o700,
              value.st_mode & 0o7022 == 0,
              !privateOnly || value.st_mode & 0o077 == 0 else { throw Refusal.unavailable }
        return value
    }
    private static func regular(_ descriptor: Int32) throws -> stat {
        var value = stat()
        guard fstat(descriptor, &value) == 0,
              value.st_mode & S_IFMT == S_IFREG, value.st_nlink == 1,
              value.st_uid == getuid(), value.st_mode & 0o7077 == 0,
              value.st_mode & 0o400 != 0 else { throw Refusal.unavailable }
        return value
    }
    private static func path(_ descriptor: Int32) throws -> String {
        var bytes = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let result = bytes.withUnsafeMutableBufferPointer { fcntl(descriptor, F_GETPATH, $0.baseAddress!) }
        guard result == 0, bytes.contains(0) else { throw Refusal.unavailable }
        let observed = String(cString: bytes)
        guard observed.hasPrefix("/") else { throw Refusal.unavailable }
        // The kernel can spell the same named inode differently from Foundation.
        // Normalize only that observation; requested paths stay exact/canonical
        // and all named/opened identity and no-follow checks remain authoritative.
        return URL(fileURLWithPath: observed).resolvingSymlinksInPath().path
    }
    private static func namedParent(_ parent: URL, descriptor: Int32, identity: Identity) throws {
        var named = stat()
        guard lstat(parent.path, &named) == 0, named.st_mode & S_IFMT == S_IFDIR,
              Identity(named) == identity, try path(descriptor) == parent.path,
              parent.resolvingSymlinksInPath().path == parent.path else { throw Refusal.unavailable }
    }
    public func verify() throws {
        guard Identity(try Self.directory(parentDescriptor, privateOnly: false)) == parentIdentity,
              Identity(try Self.directory(folderDescriptor, privateOnly: true)) == folderIdentity,
              Identity(try Self.regular(lockDescriptor)) == lockIdentity else { throw Refusal.unavailable }
        try Self.namedParent(parent, descriptor: parentDescriptor, identity: parentIdentity)
        var namedFolder = stat(), namedLock = stat()
        guard fstatat(parentDescriptor, "Amplifier for Mac", &namedFolder, AT_SYMLINK_NOFOLLOW) == 0,
              Identity(namedFolder) == folderIdentity,
              fstatat(folderDescriptor, "client.lock", &namedLock, AT_SYMLINK_NOFOLLOW) == 0,
              Identity(namedLock) == lockIdentity, namedLock.st_nlink == 1, namedLock.st_size == 0,
              try Self.path(folderDescriptor) == folder.path,
              try Self.path(lockDescriptor) == folder.appendingPathComponent("client.lock").path else {
            throw Refusal.unavailable
        }
    }
    private static func contents(_ descriptor: Int32, size: off_t) throws -> Data {
        guard size >= 0, size <= off_t(maximumRecordSize) else { throw Refusal.unavailable }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 65_536)
        while data.count <= Int(size) {
            let count = min(buffer.count, Int(size) + 1 - data.count)
            let received = buffer.withUnsafeMutableBytes {
                pread(descriptor, $0.baseAddress!, count, off_t(data.count))
            }
            guard received >= 0 else { throw Refusal.unavailable }
            if received == 0 {
                guard data.count == Int(size) else { throw Refusal.unavailable }
                return data
            }
            data.append(contentsOf: buffer.prefix(received))
        }
        throw Refusal.unavailable
    }
    private func read(_ name: String) throws -> Record? {
        let descriptor = openat(folderDescriptor, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if descriptor < 0, errno == ENOENT { return nil }
        guard descriptor >= 0 else { throw Refusal.unavailable }
        var retained = false
        defer { if !retained { Darwin.close(descriptor) } }
        let value = try Self.regular(descriptor)
        let data = try Self.contents(descriptor, size: value.st_size)
        let record = Record(descriptor: descriptor, witness: RecordWitness(value), data: data)
        retained = true
        return record
    }
    private func verifyRecord(_ name: String, record: Record?) throws {
        var named = stat()
        let result = fstatat(folderDescriptor, name, &named, AT_SYMLINK_NOFOLLOW)
        guard let record else {
            guard result != 0, errno == ENOENT else { throw Refusal.unavailable }
            return
        }
        guard result == 0, named.st_nlink == 1, RecordWitness(named) == record.witness,
              RecordWitness(try Self.regular(record.descriptor)) == record.witness,
              try Self.contents(record.descriptor, size: record.witness.size) == record.data,
              RecordWitness(try Self.regular(record.descriptor)) == record.witness else {
            throw Refusal.unavailable
        }
        guard fstatat(folderDescriptor, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
              named.st_nlink == 1, RecordWitness(named) == record.witness else { throw Refusal.unavailable }
    }
    public func snapshot() throws -> Snapshot {
        try verify()
        var records = [String: Record]()
        for name in Self.recordNames { records[name] = try read(name) }
        let result = Snapshot(owner: owner, records: records)
        try verify(result)
        return result
    }
    public func verify(_ snapshot: Snapshot) throws {
        try verify(snapshot, removed: [])
    }
    private func verify(_ snapshot: Snapshot, removed: Set<String>) throws {
        guard snapshot.owner == owner else { throw Refusal.unavailable }
        try verify()
        for name in Self.recordNames {
            try verifyRecord(name, record: removed.contains(name) ? nil : snapshot.records[name])
        }
        try verify()
    }
    public func removeSettingsRecords(_ snapshot: Snapshot) throws {
        var removed = Set<String>()
        try verify(snapshot)
        for name in Self.recordNames where snapshot.records[name] != nil {
            try verify(snapshot, removed: removed)
            try verifyRecord(name, record: snapshot.records[name])
            guard unlinkat(folderDescriptor, name, 0) == 0 else { throw Refusal.unavailable }
            removed.insert(name)
            guard fsync(folderDescriptor) == 0 else { throw Refusal.unavailable }
        }
        try verify(snapshot, removed: removed)
    }
}
#endif
