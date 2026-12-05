#if os(macOS)
import Foundation
import Darwin

/// Only the fixed signed bundle roots reach this owner. Directory descriptors
/// retain ancestry; symbolic links are unlinked, never followed. A change or
/// unsupported entry stops the original operation, leaving remaining files.
enum SoftwareRemovalTree {
    static let maximumEntries = 200_001
    static let maximumDepth = 128
    static var refused: PackageFailure { SoftwareRemoval.refused }

    static func names(_ directory: Int32) throws -> [String] {
        let copy = openat(directory, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard copy >= 0 else { throw refused }
        guard let stream = fdopendir(copy) else { close(copy); throw refused }
        defer { closedir(stream) }
        var result: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else { guard errno == 0 else { throw refused }; break }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            if name == "." || name == ".." { continue }
            guard !name.isEmpty, !name.contains("/"), result.count < maximumEntries else { throw refused }
            result.append(name)
        }
        return result.sorted()
    }
    static func same(_ left: stat, _ right: stat) -> Bool {
        left.st_dev == right.st_dev && left.st_ino == right.st_ino && left.st_uid == right.st_uid &&
            left.st_mode == right.st_mode && left.st_flags == right.st_flags &&
            (left.st_mode & S_IFMT == S_IFDIR || left.st_nlink == right.st_nlink)
    }
    static func validate(_ info: stat, device: dev_t, owner: uid_t) throws {
        let kind = info.st_mode & S_IFMT
        guard info.st_dev == device, info.st_uid == owner, info.st_flags == 0,
              kind == S_IFDIR || kind == S_IFREG || kind == S_IFLNK,
              kind == S_IFDIR || info.st_nlink == 1,
              kind == S_IFLNK || info.st_mode & 0o022 == 0 else { throw refused }
    }
    /// `owner` is root in the sole production caller; injectable only for native
    /// tests in an owned temporary tree. Preflight and deletion share this walk.
    static func walk(_ directory: Int32, device: dev_t, owner: uid_t, deleting: Bool,
                     depth: Int = 0, count: inout Int, anchor: () throws -> Void = {}) throws {
        guard depth < maximumDepth else { throw refused }
        try anchor()
        for name in try names(directory) {
            count += 1; guard count <= maximumEntries else { throw refused }
            var original = stat()
            guard fstatat(directory, name, &original, AT_SYMLINK_NOFOLLOW) == 0 else { throw refused }
            try validate(original, device: device, owner: owner)
            let isDirectory = original.st_mode & S_IFMT == S_IFDIR
            if isDirectory {
                let child = openat(directory, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard child >= 0 else { throw refused }
                defer { close(child) }
                var opened = stat()
                guard fstat(child, &opened) == 0, same(original, opened) else { throw refused }
                try walk(child, device: device, owner: owner, deleting: deleting, depth: depth + 1, count: &count) {
                    try anchor()
                    var current = stat()
                    guard fstatat(directory, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
                          same(original, current) else { throw refused }
                }
            }
            if deleting {
                try anchor()
                var named = stat()
                guard fstatat(directory, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
                      same(original, named), unlinkat(directory, name, isDirectory ? AT_REMOVEDIR : 0) == 0 else { throw refused }
            }
        }
    }
    static func remove(_ bundle: SoftwareRemoval.BundleIdentity) throws {
        guard SoftwareUse.Target.allCases.contains(where: { $0.bundle.path == bundle.path }), geteuid() == 0 else { throw refused }
        let url = URL(fileURLWithPath: bundle.path), parentURL = url.deletingLastPathComponent()
        let parent = try SoftwareRemoval.openRootDirectory(parentURL)
        defer { close(parent) }
        var named = stat()
        guard fstatat(parent, url.lastPathComponent, &named, AT_SYMLINK_NOFOLLOW) == 0,
              UInt64(named.st_dev) == bundle.device, UInt64(named.st_ino) == bundle.inode,
              named.st_mode & S_IFMT == S_IFDIR else { throw refused }
        try validate(named, device: named.st_dev, owner: 0)
        let root = openat(parent, url.lastPathComponent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw refused }; defer { close(root) }
        var opened = stat()
        guard fstat(root, &opened) == 0, same(named, opened) else { throw refused }
        var count = 0
        let anchor = {
            var current = stat(), path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard path.withUnsafeMutableBytes({ fcntl(parent, F_GETPATH, $0.baseAddress!) }) == 0,
                  String(cString: path) == parentURL.path,
                  fstatat(parent, url.lastPathComponent, &current, AT_SYMLINK_NOFOLLOW) == 0,
                  same(named, current) else { throw refused }
        }
        try walk(root, device: opened.st_dev, owner: 0, deleting: false, count: &count, anchor: anchor)
        count = 0
        try walk(root, device: opened.st_dev, owner: 0, deleting: true, count: &count, anchor: anchor)
        try anchor()
        var final = stat()
        guard fstatat(parent, url.lastPathComponent, &final, AT_SYMLINK_NOFOLLOW) == 0,
              same(named, final), unlinkat(parent, url.lastPathComponent, AT_REMOVEDIR) == 0,
              fsync(parent) == 0 else { throw refused }
    }
}
#endif
