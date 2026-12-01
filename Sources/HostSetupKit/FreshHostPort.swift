#if os(macOS)
import Foundation
import Darwin

enum FreshHostPort {
    enum Failure: Error, Equatable, LocalizedError {
        case invalidSelection
        case unavailable

        var errorDescription: String? {
            switch self {
            case .invalidSelection: return "The installation address is invalid."
            case .unavailable: return "An available address could not be confirmed. Try setup again before installing."
            }
        }
    }

    // This is advisory and runs only before fresh setup. The host owns its
    // actual bind; a later conflict must not change a saved installation port.
    static func choose(preferred: Int = 8941, candidateAttempts: Int = 8,
                       probe: (Int) throws -> Int = FreshHostPort.probe) throws -> Int {
        guard (1...65535).contains(preferred), (0...8).contains(candidateAttempts) else {
            throw Failure.invalidSelection
        }
        func attempt(_ requested: Int) throws -> Int {
            let selected = try probe(requested)
            guard (1...65535).contains(selected), requested == 0 || selected == requested else {
                throw Failure.invalidSelection
            }
            return selected
        }
        do { return try attempt(preferred) }
        catch let error as POSIXError where error.code == .EADDRINUSE { }
        for _ in 0..<candidateAttempts {
            do { return try attempt(0) }
            catch let error as POSIXError where error.code == .EADDRINUSE { }
        }
        throw Failure.unavailable
    }

    static func probe(_ port: Int) throws -> Int {
        try withListeners(port: port) { selected, _ in selected }
    }

    // Both families remain reserved until the body returns. Port zero is used
    // only to ask the OS for a candidate, then IPv6 must accept that same port.
    static func withListeners<Value>(port: Int, _ body: (Int, [Int32]) throws -> Value) throws -> Value {
        guard (0...65535).contains(port) else { throw Failure.invalidSelection }
        var descriptors: [Int32] = []
        defer { descriptors.forEach { _ = Darwin.close($0) } }
        let first = try listener(family: AF_INET, port: port)
        descriptors.append(first.descriptor)
        let second = try listener(family: AF_INET6, port: first.port)
        descriptors.append(second.descriptor)
        return try body(first.port, descriptors)
    }

    private static func lastError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private static func listener(family: Int32, port: Int) throws -> (descriptor: Int32, port: Int) {
        let descriptor = Darwin.socket(family, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw lastError() }
        var transferred = false
        defer { if !transferred { _ = Darwin.close(descriptor) } }
        guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else { throw lastError() }
        var enabled: Int32 = 1
        let optionSize = socklen_t(MemoryLayout<Int32>.size)
        guard setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &enabled, optionSize) == 0 else {
            throw lastError()
        }
        var selected = port
        if family == AF_INET {
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = in_port_t(port).bigEndian
            address.sin_addr = in_addr(s_addr: INADDR_ANY)
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard result == 0 else { throw lastError() }
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let observed = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(descriptor, $0, &size)
                }
            }
            guard observed == 0 else { throw lastError() }
            selected = Int(UInt16(bigEndian: address.sin_port))
            guard selected > 0 else { throw Failure.invalidSelection }
        } else {
            guard setsockopt(descriptor, Int32(IPPROTO_IPV6), IPV6_V6ONLY, &enabled, optionSize) == 0 else {
                throw lastError()
            }
            var address = sockaddr_in6()
            address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_port = in_port_t(port).bigEndian
            address.sin6_addr = in6addr_any
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
            guard result == 0 else { throw lastError() }
        }
        // Never enable SO_REUSEPORT: an existing listener must remain a conflict.
        guard Darwin.listen(descriptor, 128) == 0 else { throw lastError() }
        transferred = true
        return (descriptor, selected)
    }
}
#endif
