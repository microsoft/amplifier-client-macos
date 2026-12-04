#if os(macOS)
import Foundation
import Darwin

/// Root-only receipt custody. Names are validated, opens do not follow links,
/// and fsync+rename publishes intent before a trust effect. The fd lock is held
/// for the whole caller operation; no saved PID grants ownership or a retry.
final class RootReceiptStore {
    let directory: URL
    private let folder: Int32
    private let lock: Int32
    init(directory: URL) throws {
        self.directory = directory
        guard geteuid() == 0 else { throw DER.invalid }
        // The package creates its own fixed root-owned parent. Never create an
        // arbitrary hierarchy selected by user input in this privileged owner.
        if mkdir(directory.path, 0o700) != 0 && errno != EEXIST { throw DER.invalid }
        folder = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard folder >= 0 else { throw DER.invalid }
        var info = stat()
        guard fstat(folder, &info) == 0, info.st_uid == 0, info.st_mode & 0o077 == 0 else {
            close(folder); throw DER.invalid
        }
        lock = openat(folder, ".lock", O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard lock >= 0, Self.privateFile(lock), flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            if lock >= 0 { close(lock) }; close(folder)
            throw PackageFailure.refused("Another Installer operation is still active. Check its result first.")
        }
    }
    deinit { flock(lock, LOCK_UN); close(lock); close(folder) }
    static func privateFile(_ descriptor: Int32) -> Bool {
        var info = stat()
        return fstat(descriptor, &info) == 0 && info.st_uid == 0 && info.st_nlink == 1
            && info.st_mode & S_IFMT == S_IFREG && info.st_mode & 0o077 == 0
    }
    private func check(_ name: String) throws {
        guard name == "software-removal.json" || name.range(of: "^[a-f0-9]{32}\\.json$", options: .regularExpression) != nil else { throw DER.invalid }
    }
    func read<T: Decodable>(_ name: String) throws -> T? {
        guard let data = try readData(name) else { return nil }
        return try JSONDecoder().decode(T.self, from: data)
    }
    private func readData(_ name: String) throws -> Data? {
        try check(name)
        let descriptor = openat(folder, name, O_RDONLY | O_NOFOLLOW)
        if descriptor < 0 && errno == ENOENT { return nil }
        guard descriptor >= 0 else { throw DER.invalid }
        let stream = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        guard Self.privateFile(descriptor), let data = try stream.read(upToCount: 65_537), data.count <= 65_536 else { throw DER.invalid }
        return data
    }
    func write<T: Encodable>(_ value: T, name: String) throws {
        try writeData(JSONEncoder().encode(value), name: name)
    }
    /// Preserve the exact original bytes under the operation's existing lock.
    /// A matching decoded receipt is not permission to rewrite an old archive.
    func preserve<T: Decodable & Equatable>(_ expected: T, from name: String, as archive: String) throws {
        guard name != archive, let original = try readData(name) else { throw DER.invalid }
        let existing = try readData(archive)
        let data = try Self.archiveBytes(original, expected: expected, existing: existing)
        if existing == nil { try writeData(data, name: archive) }
    }
    static func archiveBytes<T: Decodable & Equatable>(_ original: Data, expected: T, existing: Data?) throws -> Data {
        guard original.count <= 65_536,
              try JSONDecoder().decode(T.self, from: original) == expected,
              existing == nil || existing == original else { throw DER.invalid }
        return original
    }
    private func writeData(_ data: Data, name: String) throws {
        try check(name)
        let temporary = "." + UUID().uuidString
        let descriptor = openat(folder, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw DER.invalid }
        defer { close(descriptor); unlinkat(folder, temporary, 0) }
        let stream = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        try stream.write(contentsOf: data)
        guard fsync(descriptor) == 0, renameat(folder, temporary, folder, name) == 0, fsync(folder) == 0 else { throw DER.invalid }
    }
}
#endif
