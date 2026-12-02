#if os(macOS)
import Foundation
import Darwin

/// One transient setup input, not another connection catalog. Only the app
/// writes its registry; Installer leaves this input until that write succeeds.
public struct InstalledAppHandoff: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let installation: ManagedLocalInstallation
    public init(_ installation: ManagedLocalInstallation) {
        schemaVersion = 1; self.installation = installation
    }
    public static var file: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Amplifier for Mac/installed-computer.json")
    }
    private static var unavailable: HostSetupError {
        .incomplete("Amplifier could not confirm its saved setup information. Your installation is kept; open Settings to check this Mac.")
    }
    private static func directory(_ file: URL, create: Bool) throws -> Int32 {
        let parent = file.deletingLastPathComponent()
        if create {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        }
        let descriptor = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if descriptor < 0, !create, errno == ENOENT { return -1 }
        guard descriptor >= 0 else { throw Self.unavailable }
        var value = stat()
        guard fstat(descriptor, &value) == 0, value.st_uid == getuid(), value.st_mode & 0o077 == 0 else {
            close(descriptor); throw Self.unavailable
        }
        return descriptor
    }
    private static func read(_ file: URL, directory: Int32) throws -> Self? {
        let descriptor = openat(directory, file.lastPathComponent, O_RDONLY | O_NOFOLLOW)
        if descriptor < 0, errno == ENOENT { return nil }
        guard descriptor >= 0 else { throw Self.unavailable }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var value = stat()
        guard fstat(descriptor, &value) == 0, value.st_uid == getuid(), value.st_nlink == 1,
              value.st_mode & S_IFMT == S_IFREG, value.st_mode & 0o077 == 0,
              value.st_size > 0, value.st_size <= 16_384,
              let data = try handle.read(upToCount: 16_385), data.count <= 16_384 else {
            throw Self.unavailable
        }
        let result = try JSONDecoder().decode(Self.self, from: data)
        guard result.schemaVersion == 1 else { throw Self.unavailable }
        return result
    }
    public static func pending(at file: URL = Self.file) throws -> Self? {
        let parent = try directory(file, create: false)
        guard parent >= 0 else { return nil }
        defer { close(parent) }
        return try read(file, directory: parent)
    }
    public func save(to file: URL = Self.file) throws {
        let parent = try Self.directory(file, create: true)
        defer { close(parent) }
        if let pending = try Self.read(file, directory: parent) {
            guard pending == self else { throw Self.unavailable }
            return
        }
        let temporary = ".installation-" + UUID().uuidString + ".json"
        let descriptor = openat(parent, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw Self.unavailable }
        defer { _ = unlinkat(parent, temporary, 0) }
        let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try output.write(contentsOf: JSONEncoder().encode(self))
        try output.synchronize()
        guard renameatx_np(parent, temporary, parent, file.lastPathComponent, UInt32(RENAME_EXCL)) == 0,
              fsync(parent) == 0 else { throw Self.unavailable }
    }
    public func removeAfterRegistration(at file: URL = Self.file) throws {
        let parent = try Self.directory(file, create: false)
        guard parent >= 0 else { return }
        defer { close(parent) }
        guard let pending = try Self.read(file, directory: parent) else { return }
        guard pending == self else { throw Self.unavailable }
        guard unlinkat(parent, file.lastPathComponent, 0) == 0, fsync(parent) == 0 else {
            throw Self.unavailable
        }
    }
}
#endif
