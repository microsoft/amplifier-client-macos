#if os(macOS)
import Foundation
import CryptoKit
import Darwin

extension SoftwareRemoval {
    /// The installed helper's signature covers this manifest and package.
    /// Apple Installer independently verifies the PKG and asks for approval.
    public static func installedPackage() throws -> URL {
        guard Bundle.main.bundleURL == application else { throw refused }
        let team = try signature(application, identifier: "com.microsoft.amplifier.macos").0
        let app = try identity(application, identifier: "com.microsoft.amplifier.macos", team: team)
        let installer = try identity(helper, identifier: "com.microsoft.amplifier.online-installer", team: team)
        guard app.version == installer.version, app.build == installer.build else { throw refused }
        let parent = try openRootDirectory(package.deletingLastPathComponent()); defer { close(parent) }
        let manifest = try rootFile(parent, name: "software-removal-package.json", maximum: 8192)
        let fields = try BootstrapFrame.object(manifest)
        guard Set(fields.keys) == ["schemaVersion", "asset", "sha256", "size", "version", "build", "nativeSource"],
              BootstrapFrame.schema(fields), fields["asset"] as? String == package.lastPathComponent,
              fields["version"] as? String == app.version, fields["build"] as? String == app.build,
              let source = fields["nativeSource"] as? String, source.utf8.count == 40,
              source.range(of: "^[a-f0-9]{40}$", options: .regularExpression) != nil,
              Bundle(url: helper)?.object(forInfoDictionaryKey: "AmplifierRemovalSource") as? String == source,
              let checksum = fields["sha256"] as? String, checksum.utf8.count == 64,
              let size = fields["size"] as? NSNumber, size.int64Value > 0, size.int64Value <= 536_870_912,
              size.doubleValue == Double(size.int64Value) else { throw refused }
        let fd = openat(parent, package.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw refused }
        let stream = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == 0, info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o022 == 0, info.st_size == size.int64Value else { throw refused }
        var digest = SHA256(), read: Int64 = 0
        while let block = try stream.read(upToCount: 524_288), !block.isEmpty {
            read += Int64(block.count); guard read <= size.int64Value else { throw refused }; digest.update(data: block)
        }
        var named = stat()
        guard read == size.int64Value, digest.finalize().map({ String(format: "%02x", $0) }).joined() == checksum,
              fstatat(parent, package.lastPathComponent, &named, AT_SYMLINK_NOFOLLOW) == 0,
              SoftwareRemovalTree.same(info, named), named.st_size == info.st_size,
              try identity(helper, identifier: installer.identifier, team: team) == installer else { throw refused }
        return package
    }
    private static func rootFile(_ directory: Int32, name: String, maximum: Int) throws -> Data {
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw refused }
        let stream = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == 0, info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o022 == 0,
              info.st_size >= 0, info.st_size <= maximum,
              let data = try stream.read(upToCount: maximum + 1), data.count <= maximum else { throw refused }
        return data
    }
}
#endif
