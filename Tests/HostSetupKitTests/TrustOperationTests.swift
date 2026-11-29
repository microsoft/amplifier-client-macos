#if os(macOS)
import XCTest
import Foundation
import ClientCore
@testable import HostSetupKit

final class TrustOperationTests: XCTestCase {
    private func directory() throws -> URL {
        let value = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("Amplifier-trust-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: value, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return value
    }
    func testSettledTimeoutChecksBeforeExplicitRetryIncludingRenewedOffer() throws {
        let base = try directory(); defer { try? FileManager.default.removeItem(at: base) }
        var attempts = 0
        do {
            let operation = try TrustOperation(key: "host-identity", hostname: "host.local", certificate: Data("old leaf".utf8), base: base)
            try operation.perform(retrySettled: false, verify: { _, _ in false }) { _ in
                attempts += 1; throw TransientHelper.Unconfirmed(settled: true, timedOut: true)
            }
            XCTFail("Expected check-again state")
        } catch HostSetupError.trustCheckRequired { }
        do {
            let operation = try TrustOperation(key: "host-identity", hostname: "host.local", certificate: Data("renewed leaf".utf8), base: base)
            try operation.perform(retrySettled: false, verify: { file, name in
                XCTAssertEqual(try Data(contentsOf: file), Data("old leaf".utf8)); XCTAssertEqual(name, "host.local"); return false
            }) { _ in attempts += 1 }
            XCTFail("Renewed leaf silently retried old operation")
        } catch HostSetupError.trustRetryAvailable { }
        XCTAssertEqual(attempts, 1)
        let operation = try TrustOperation(key: "host-identity", hostname: "host.local", certificate: Data("renewed leaf".utf8), base: base)
        try operation.perform(retrySettled: true, verify: { _, _ in false }) { _ in attempts += 1 }
        XCTAssertEqual(attempts, 2)
    }
    func testCompletedTrustRecoversWithoutRepeatingMutation() throws {
        let base = try directory(); defer { try? FileManager.default.removeItem(at: base) }
        do {
            let operation = try TrustOperation(key: "same-host", hostname: "host.local", certificate: Data("leaf".utf8), base: base)
            try operation.perform(retrySettled: false, verify: { _, _ in false }) { _ in
                throw TransientHelper.Unconfirmed(settled: true, timedOut: true)
            }
        } catch HostSetupError.trustCheckRequired { }
        let operation = try TrustOperation(key: "same-host", hostname: "host.local", certificate: Data("leaf".utf8), base: base)
        try operation.perform(retrySettled: false, verify: { _, _ in true }) { _ in XCTFail("Repeated trust change during recovery") }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: base.path).filter { !$0.hasSuffix(".lock") }.count, 0)
    }
    func testUnsettledOperationAndConcurrentWindowCannotStartAnotherAttempt() throws {
        let base = try directory(); defer { try? FileManager.default.removeItem(at: base) }
        do {
            let operation = try TrustOperation(key: "same-host", hostname: "host.local", certificate: Data("leaf".utf8), base: base)
            XCTAssertThrowsError(try TrustOperation(key: "same-host", hostname: "host.local", certificate: Data("new leaf".utf8), base: base))
            try operation.perform(retrySettled: false, verify: { _, _ in false }) { _ in
                throw TransientHelper.Unconfirmed(settled: false, timedOut: true)
            }
        } catch HostSetupError.trustCheckRequired { }
        let operation = try TrustOperation(key: "same-host", hostname: "host.local", certificate: Data("new leaf".utf8), base: base)
        XCTAssertThrowsError(try operation.perform(retrySettled: true, verify: { _, _ in XCTFail("Unsettled helper was treated as complete"); return false }) { _ in XCTFail("Unsettled helper retried") })
    }
}
#endif
