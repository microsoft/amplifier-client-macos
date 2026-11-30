import Foundation
import XCTest
@testable import ClientCore

final class HostRecoveryTests: XCTestCase {
    func testResultIsBoundToExactInstallationAndKnownOutcome() throws {
        let root = URL(fileURLWithPath: "/private/owned-host", isDirectory: true)
        func reply(_ status: String, path: String = "/private/owned-host") throws -> Data {
            try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "ok": true, "status": status, "root": path])
        }
        for status in ["repaired", "unchanged"] {
            XCTAssertEqual(try HostRecoveryResult(data: reply(status), destination: root).status, status)
        }
        XCTAssertThrowsError(try HostRecoveryResult(data: reply("ready"), destination: root))
        XCTAssertThrowsError(try HostRecoveryResult(data: reply("repaired", path: "/private/another-host"), destination: root))
        let refused = Data(#"{"schemaVersion":1,"ok":false,"status":"refused","message":"Unexpected modified file"}"#.utf8)
        XCTAssertFalse(try HostRecoveryResult(data: refused, destination: root).ok)
        XCTAssertThrowsError(try HostRecoveryResult(data: Data("{}".utf8), destination: root))
    }
}
