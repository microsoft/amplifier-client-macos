#if os(macOS)
import XCTest
import Foundation
import ClientCore
@testable import HostSetupKit

final class TrustOperationTests: XCTestCase {
    func testImportAdmissionRefusalDoesNotOfferRetryOrEraseAnEarlierAttempt() throws {
        let base = try directory(); defer { try? FileManager.default.removeItem(at: base) }
        do {
            let operation = try TrustOperation(key: "host", hostname: "localhost", certificate: Data("leaf".utf8), base: base)
            XCTAssertThrowsError(try operation.perform(retrySettled: false, verify: { _, _ in false }, admitAttempt: {
                throw HostSetupError.existingBrowserSetup
            }, attempt: { _ in XCTFail("Refused import started") })) { error in
                guard case HostSetupError.existingBrowserSetup = error else { return XCTFail("Refusal became retry: \(error)") }
            }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: base.path).filter { !$0.hasSuffix(".lock") }, [])
        var earlier: URL?
        do {
            let operation = try TrustOperation(key: "host", hostname: "localhost", certificate: Data("leaf".utf8), base: base)
            try operation.perform(retrySettled: false, verify: { _, _ in false }) { root in
                earlier = root
                throw TransientHelper.Unconfirmed(settled: true, timedOut: true)
            }
        } catch HostSetupError.trustCheckRequired { }
        let receipt = try XCTUnwrap(earlier).appendingPathComponent("operation.json")
        let original = try Data(contentsOf: receipt)
        let operation = try TrustOperation(key: "host", hostname: "localhost", certificate: Data("leaf".utf8), base: base)
        XCTAssertThrowsError(try operation.perform(retrySettled: false, verify: { _, _ in false }, admitAttempt: {
            throw HostSetupError.existingBrowserSetup
        }, attempt: { _ in XCTFail("Earlier refused operation retried") })) { error in
            guard case HostSetupError.existingBrowserSetup = error else { return XCTFail("Refusal became retry: \(error)") }
        }
        XCTAssertEqual(try Data(contentsOf: receipt), original)
    }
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
    func testLateApprovalAfterChildExitAndFailedReadbackNeedsNoSecondImport() throws {
        let base = try directory(); defer { try? FileManager.default.removeItem(at: base) }
        var attempts = 0, approved = false
        do {
            let operation = try TrustOperation(key: "same-host", hostname: "host.local", certificate: Data("leaf".utf8), base: base)
            try operation.perform(retrySettled: false, verify: { _, _ in approved }) { _ in
                attempts += 1
                throw TransientHelper.Unconfirmed(settled: true, timedOut: true)
            }
        } catch HostSetupError.trustCheckRequired(let message) {
            XCTAssertTrue(message.contains("macOS approval"))
        }
        do {
            let operation = try TrustOperation(key: "same-host", hostname: "host.local", certificate: Data("leaf".utf8), base: base)
            try operation.perform(retrySettled: false, verify: { _, _ in approved }) { _ in XCTFail("Readback retried import") }
            XCTFail("Unverified trust claimed success")
        } catch HostSetupError.trustRetryAvailable(let message) {
            XCTAssertTrue(message.contains("Finish or cancel any macOS approval"))
            XCTAssertFalse(message.contains("request has ended"))
        }
        // The OS commits a late approval after both requesting processes ended.
        approved = true
        let operation = try TrustOperation(key: "same-host", hostname: "host.local", certificate: Data("leaf".utf8), base: base)
        try operation.perform(retrySettled: true, verify: { _, _ in approved }) { _ in attempts += 1 }
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: base.path).filter { !$0.hasSuffix(".lock") }.count, 0)
    }
    func testVerifiedTrustWithUnknownChildRetainsFilesUntilRecordedExit() throws {
        let base = try directory(); defer { try? FileManager.default.removeItem(at: base) }
        var retained: URL?
        do {
            let operation = try TrustOperation(key: "same-host", hostname: "host.local", certificate: Data("leaf".utf8), base: base)
            try operation.perform(retrySettled: false, verify: { _, _ in false }) { root in
                retained = root
                throw TransientHelper.Unconfirmed(settled: false, timedOut: true)
            }
        } catch HostSetupError.trustCheckRequired { }
        let root = try XCTUnwrap(retained), receipt = root.appendingPathComponent("operation.json")
        let before = try Data(contentsOf: receipt)
        do {
            let operation = try TrustOperation(key: "same-host", hostname: "host.local", certificate: Data("leaf".utf8), base: base)
            try operation.perform(retrySettled: true, verify: { _, _ in true }) { _ in XCTFail("Verified trust imported again") }
        }
        XCTAssertEqual(try Data(contentsOf: receipt), before)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("server.pem").path))
        // Model the existing process owner subsequently recording that exit;
        // this test does not create or terminate a native approval process.
        var record = try JSONDecoder().decode(TrustOperation.Record.self, from: before)
        record.settled = true
        try JSONEncoder().encode(record).write(to: receipt, options: .atomic)
        let operation = try TrustOperation(key: "same-host", hostname: "host.local", certificate: Data("leaf".utf8), base: base)
        try operation.perform(retrySettled: false, verify: { _, _ in true }) { _ in XCTFail("Cleanup retried import") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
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
        var reads = 0
        XCTAssertThrowsError(try operation.perform(retrySettled: true, verify: { _, _ in reads += 1; return false }) { _ in XCTFail("Unsettled helper retried") })
        XCTAssertEqual(reads, 1, "Read actual trust without interpreting it as child completion")
    }
}
#endif
