#if os(macOS)
import XCTest
import Foundation
import Darwin
@testable import HostSetupKit

final class FreshHostPortTests: XCTestCase {
    private final class HeldListener {
        let descriptor: Int32
        let port: Int
        private var open = true

        init(descriptor: Int32, port: Int) { self.descriptor = descriptor; self.port = port }
        func close() {
            if open { open = false; _ = Darwin.close(descriptor) }
        }
        deinit { close() }
    }

    // Independent occupied-port fixture. It owns only its own wildcard socket.
    private func hold(_ family: Int32, port: Int = 0) throws -> HeldListener {
        let descriptor = Darwin.socket(family, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw POSIXError(.EIO) }
        var retained = false
        defer { if !retained { _ = Darwin.close(descriptor) } }
        var enabled: Int32 = 1
        let size = socklen_t(MemoryLayout<Int32>.size)
        guard setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &enabled, size) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let selected: Int
        if family == AF_INET {
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = in_port_t(port).bigEndian
            address.sin_addr = in_addr(s_addr: INADDR_ANY)
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let result = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer -> Int32 in
                    guard Darwin.bind(descriptor, pointer, length) == 0 else { return -1 }
                    return getsockname(descriptor, pointer, &length)
                }
            }
            guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            selected = Int(UInt16(bigEndian: address.sin_port))
        } else {
            guard setsockopt(descriptor, Int32(IPPROTO_IPV6), IPV6_V6ONLY, &enabled, size) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            var address = sockaddr_in6()
            address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_port = in_port_t(port).bigEndian
            address.sin6_addr = in6addr_any
            var length = socklen_t(MemoryLayout<sockaddr_in6>.size)
            let result = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer -> Int32 in
                    guard Darwin.bind(descriptor, pointer, length) == 0 else { return -1 }
                    return getsockname(descriptor, pointer, &length)
                }
            }
            guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            selected = Int(UInt16(bigEndian: address.sin6_port))
        }
        guard Darwin.listen(descriptor, 1) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        retained = true
        return HeldListener(descriptor: descriptor, port: selected)
    }

    private func option(_ descriptor: Int32, _ name: Int32, level: Int32 = SOL_SOCKET) throws -> Int32 {
        var value: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(descriptor, level, name, &value, &size) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return value
    }

    private func waitFor(_ descriptor: Int32, _ event: Int16) throws {
        var ready = pollfd(fd: descriptor, events: event, revents: 0)
        let result = Darwin.poll(&ready, 1, 2_000)
        guard result > 0 else {
            throw POSIXError(result == 0 ? .ETIMEDOUT : (POSIXErrorCode(rawValue: errno) ?? .EIO))
        }
        guard ready.revents & event != 0 else { throw POSIXError(.EIO) }
    }

    // Darwin does not expose SO_ACCEPTCONN through getsockopt. Connect only to
    // this test's owned listener and accept on that exact descriptor instead.
    private func assertAcceptsOwnedConnection(_ listener: Int32, family: Int32, port: Int) throws {
        let client = Darwin.socket(family, SOCK_STREAM, 0)
        guard client >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { _ = Darwin.close(client) }
        let clientFlags = fcntl(client, F_GETFL)
        guard clientFlags >= 0, fcntl(client, F_SETFL, clientFlags | O_NONBLOCK) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let connected: Int32
        if family == AF_INET {
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = in_port_t(port).bigEndian
            address.sin_addr = in_addr(s_addr: in_addr_t(INADDR_LOOPBACK).bigEndian)
            connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(client, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        } else {
            var address = sockaddr_in6()
            address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_port = in_port_t(port).bigEndian
            address.sin6_addr = in6addr_loopback
            connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(client, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
        }
        let connectionError = errno
        guard connected == 0 || (connected == -1 && connectionError == EINPROGRESS) else {
            throw POSIXError(POSIXErrorCode(rawValue: connectionError) ?? .EIO)
        }
        try waitFor(client, Int16(POLLOUT))
        let pendingError = try option(client, SO_ERROR)
        guard pendingError == 0 else { throw POSIXError(POSIXErrorCode(rawValue: pendingError) ?? .EIO) }
        try waitFor(listener, Int16(POLLIN))
        let originalFlags = fcntl(listener, F_GETFL)
        guard originalFlags >= 0, fcntl(listener, F_SETFL, originalFlags | O_NONBLOCK) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { _ = fcntl(listener, F_SETFL, originalFlags) }
        let accepted = Darwin.accept(listener, nil, nil)
        guard accepted >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        _ = Darwin.close(accepted)
    }

    func testDefaultPreferenceDoesNotAssumeGlobalPortIsFree() throws {
        var requested: [Int] = []
        XCTAssertEqual(try FreshHostPort.choose(probe: { port in requested.append(port); return port }), 8941)
        XCTAssertEqual(requested, [8941])
    }

    func testFreeExplicitPortIsPreferredAndReleased() throws {
        let port = try FreshHostPort.probe(0)
        XCTAssertEqual(try FreshHostPort.choose(preferred: port), port)
        XCTAssertEqual(try FreshHostPort.probe(port), port)
    }

    func testOccupiedIPv4SelectsAnotherPortAndLeavesOriginalListener() throws {
        let original = try hold(AF_INET)
        defer { original.close() }
        let selected = try FreshHostPort.choose(preferred: original.port)
        XCTAssertNotEqual(selected, original.port)
        try assertAcceptsOwnedConnection(original.descriptor, family: AF_INET, port: original.port)
        XCTAssertEqual(try FreshHostPort.probe(selected), selected)
    }

    func testOccupiedIPv6ClosesPartialIPv4AndLeavesOriginalListener() throws {
        let original = try hold(AF_INET6)
        defer { original.close() }
        XCTAssertThrowsError(try FreshHostPort.probe(original.port)) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .EADDRINUSE)
        }
        // The failed dual-family probe must not leave its first socket behind.
        let releasedIPv4 = try hold(AF_INET, port: original.port)
        releasedIPv4.close()
        let selected = try FreshHostPort.choose(preferred: original.port)
        XCTAssertNotEqual(selected, original.port)
        try assertAcceptsOwnedConnection(original.descriptor, family: AF_INET6, port: original.port)
        XCTAssertEqual(try FreshHostPort.probe(selected), selected)
    }

    func testWildcardOptionsAndOwnedDescriptorsCloseAfterSuccess() throws {
        var descriptors: [Int32] = []
        let selected = try FreshHostPort.withListeners(port: 0) { port, sockets in
            descriptors = sockets
            XCTAssertGreaterThan(port, 0)
            XCTAssertEqual(sockets.count, 2)
            for descriptor in sockets {
                // Darwin returns the enabled option's mask, not necessarily 1.
                XCTAssertNotEqual(try option(descriptor, SO_REUSEADDR), 0)
                XCTAssertEqual(try option(descriptor, SO_REUSEPORT), 0)
                XCTAssertEqual(fcntl(descriptor, F_GETFD) & FD_CLOEXEC, FD_CLOEXEC)
            }
            XCTAssertNotEqual(try option(sockets[1], IPV6_V6ONLY, level: Int32(IPPROTO_IPV6)), 0)
            try assertAcceptsOwnedConnection(sockets[0], family: AF_INET, port: port)
            try assertAcceptsOwnedConnection(sockets[1], family: AF_INET6, port: port)
            // Either wildcard must reject another live listener at this port.
            for family in [AF_INET, AF_INET6] {
                XCTAssertThrowsError(try hold(family, port: port)) { error in
                    XCTAssertEqual((error as? POSIXError)?.code, .EADDRINUSE)
                }
            }
            return port
        }
        for descriptor in descriptors {
            let result = fcntl(descriptor, F_GETFD), code = errno
            XCTAssertEqual(result, -1)
            XCTAssertEqual(code, EBADF)
        }
        XCTAssertEqual(try FreshHostPort.probe(selected), selected)
    }

    func testOwnedDescriptorsCloseWhenBodyThrows() throws {
        var descriptors: [Int32] = []
        var selected = 0
        XCTAssertThrowsError(try FreshHostPort.withListeners(port: 0) { port, sockets -> Int in
            selected = port; descriptors = sockets
            throw POSIXError(.EIO)
        }) { error in XCTAssertEqual((error as? POSIXError)?.code, .EIO) }
        for descriptor in descriptors {
            let result = fcntl(descriptor, F_GETFD), code = errno
            XCTAssertEqual(result, -1)
            XCTAssertEqual(code, EBADF)
        }
        XCTAssertEqual(try FreshHostPort.probe(selected), selected)
    }

    func testNonConflictFailureNeverFallsBack() {
        for code in [POSIXErrorCode.EACCES, .EMFILE, .EAFNOSUPPORT, .EADDRNOTAVAIL] {
            var requested: [Int] = []
            XCTAssertThrowsError(try FreshHostPort.choose(probe: { port in
                requested.append(port); throw POSIXError(code)
            })) { error in XCTAssertEqual((error as? POSIXError)?.code, code) }
            XCTAssertEqual(requested, [8941])
        }
    }

    func testCandidateNonConflictFailureStopsImmediately() {
        var requested: [Int] = []
        XCTAssertThrowsError(try FreshHostPort.choose(probe: { port in
            requested.append(port)
            throw POSIXError(port == 0 ? .EACCES : .EADDRINUSE)
        })) { error in XCTAssertEqual((error as? POSIXError)?.code, .EACCES) }
        XCTAssertEqual(requested, [8941, 0])
    }

    func testCandidateConflictsAreBounded() {
        var requested: [Int] = []
        XCTAssertThrowsError(try FreshHostPort.choose(candidateAttempts: 3, probe: { port in
            requested.append(port); throw POSIXError(.EADDRINUSE)
        })) { error in XCTAssertEqual(error as? FreshHostPort.Failure, .unavailable) }
        XCTAssertEqual(requested, [8941, 0, 0, 0])
    }

    func testCandidateConflictCanSettleBeforeSetupStarts() throws {
        var requested: [Int] = []
        let selected = try FreshHostPort.choose(probe: { port in
            requested.append(port)
            if requested.count < 3 { throw POSIXError(.EADDRINUSE) }
            return 54321
        })
        XCTAssertEqual(selected, 54321)
        XCTAssertEqual(requested, [8941, 0, 0])
    }

    func testInvalidSelectionDoesNotOpenSockets() {
        for preferred in [0, -1, 65536] {
            XCTAssertThrowsError(try FreshHostPort.choose(preferred: preferred, probe: { _ in
                XCTFail("Invalid request reached socket probe"); return 8941
            })) { error in XCTAssertEqual(error as? FreshHostPort.Failure, .invalidSelection) }
        }
        XCTAssertThrowsError(try FreshHostPort.choose(probe: { _ in 0 })) { error in
            XCTAssertEqual(error as? FreshHostPort.Failure, .invalidSelection)
        }
    }
}
#endif
