#if os(macOS)
import Foundation
import Darwin
import HostProcess

enum TransientHelper {
    // settled describes only the contained process group, not a brokered OS
    // authorization or its eventual trust effect.
    struct Unconfirmed: Error { let settled: Bool; let timedOut: Bool }
    static func groupExists(_ pid: Int32) -> Bool {
        guard pid > 1 else { return true }
        return kill(-pid, 0) == 0 || errno != ESRCH
    }
    static func run(_ executable: URL, _ arguments: [String], directory: URL,
                    log: URL, pidFile: URL? = nil, timeout: Double) throws -> Int32 {
        var environment = ProcessInfo.processInfo.environment
        for key in environment.keys where key.hasPrefix("PYTHON") { environment.removeValue(forKey: key) }
        environment["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        // Python's temporary certificate files stay in the retained operation.
        environment["TMPDIR"] = directory.path
        var argv = ([executable.path] + arguments).map { strdup($0) } + [nil]
        var env = environment.sorted(by: { $0.key < $1.key }).map { strdup($0.key + "=" + $0.value) } + [nil]
        defer { argv.forEach { free($0) }; env.forEach { free($0) } }
        var result = amplifier_helper_result()
        let error = argv.withUnsafeMutableBufferPointer { args in
            env.withUnsafeMutableBufferPointer { values in
                if let pidFile {
                    return amplifier_run_helper(executable.path, args.baseAddress!, values.baseAddress!, directory.path,
                                                log.path, pidFile.path, timeout, &result)
                }
                return amplifier_run_helper(executable.path, args.baseAddress!, values.baseAddress!, directory.path,
                                            log.path, nil, timeout, &result)
            }
        }
        if result.pid == 0 { throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO) }
        guard error == 0, result.settled == 1, result.timed_out == 0 else {
            throw Unconfirmed(settled: result.settled == 1, timedOut: result.timed_out == 1)
        }
        return result.status
    }
}
#endif
