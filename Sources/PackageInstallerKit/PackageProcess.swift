#if os(macOS)
import Foundation
import Darwin

public enum PackageProcess {
    /// Only bounded public JSON uses this pipe. Child diagnostics stay in its
    /// private log; no root process reads arbitrary user-selected log paths.
    public static func readLine(_ handle: FileHandle, maximum: Int = 131_072) throws -> Data {
        var bytes = Data()
        while bytes.count <= maximum {
            guard let next = try handle.read(upToCount: 1), !next.isEmpty else {
                throw PackageFailure.refused("Setup ended without confirming its result. Its existing operation has been kept.")
            }
            if next[0] == 10 { return bytes }
            bytes.append(next)
        }
        throw PackageFailure.refused("Setup returned an invalid result.")
    }
    public static func send<T: Encodable>(_ value: T, to handle: FileHandle) throws {
        var data = try JSONEncoder().encode(value); data.append(10)
        try handle.write(contentsOf: data)
    }
    public static func run(_ executable: String, _ arguments: [String], log: URL,
                           timeout: TimeInterval = 900) throws -> Int32 {
        let descriptor = open(log.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw DER.invalid }
        let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        let process = Process(); process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = ["HOME": FileManager.default.homeDirectoryForCurrentUser.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "PYTHONDONTWRITEBYTECODE": "1"]
        process.standardInput = FileHandle.nullDevice; process.standardOutput = output; process.standardError = output
        let ended = DispatchSemaphore(value: 0); process.terminationHandler = { _ in ended.signal() }
        try process.run()
        guard ended.wait(timeout: .now() + timeout) == .success else {
            // No kill of a setup owner, no effect retry, no deletion below a
            // helper that may still be working. A later run observes its record.
            throw PackageFailure.refused("Setup has not confirmed completion. Its files and operation are kept; check its result before trying again.")
        }
        try output.synchronize()
        return process.terminationStatus
    }
    public static func readOwned(_ file: URL, limit: Int) throws -> Data {
        guard let data = try readOwnedIfPresent(file, limit: limit) else { throw DER.invalid }
        return data
    }
    /// A legacy optional record may be absent. No other refusal becomes absence.
    static func readOwnedIfPresent(_ file: URL, limit: Int) throws -> Data? {
        let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW)
        if descriptor < 0, errno == ENOENT { return nil }
        guard descriptor >= 0 else { throw DER.invalid }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == getuid(), info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o022 == 0,
              info.st_size >= 0, info.st_size <= Int64(limit),
              let data = try handle.read(upToCount: limit + 1), data.count <= limit else { throw DER.invalid }
        return data
    }
}
#endif
