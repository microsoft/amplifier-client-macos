import Foundation
import XCTest
@testable import ClientCore

final class UpdateDistributionTests: XCTestCase {
    func delivery(_ target: String = "darwin-aarch64") throws -> Data {
        try JSONSerialization.data(withJSONObject: ["schema_version": 1, "version": "1.2.3",
            "source": String(repeating: "a", count: 40), "target": target,
            "asset_name": "amplifier-unified-1.2.3-\(target).zip",
            "archive_sha256": String(repeating: "b", count: 64),
            "manifest_sha256": String(repeating: "c", count: 64)])
    }
    func testIndependentClientKeepsItsExistingChannel() {
        XCTAssertTrue(UpdateDistribution.permitsFeed(info: ["SUFeedURL": "https://example.invalid/qualification.xml"], hasHostDirectory: false, delivery: nil))
        XCTAssertFalse(UpdateDistribution.permitsFeed(info: ["AmplifierDistribution": "full"], hasHostDirectory: false, delivery: nil))
    }
    func testFullPackageCannotFallIntoClientOnlyOrOtherArchitectureFeed() throws {
        var info: [String: Any] = ["AmplifierDistribution": "full", "AmplifierHostTarget": "darwin-aarch64",
            "SUFeedURL": "https://github.com/microsoft/amplifier-client-macos/releases/latest/download/appcast-full-darwin-aarch64.xml"]
        XCTAssertTrue(UpdateDistribution.permitsFeed(info: info, hasHostDirectory: true, delivery: try delivery()))
        info["SUFeedURL"] = "https://github.com/microsoft/amplifier-client-macos/releases/latest/download/appcast.xml"
        XCTAssertFalse(UpdateDistribution.permitsFeed(info: info, hasHostDirectory: true, delivery: try delivery()))
        info["AmplifierHostTarget"] = "darwin-x86_64"
        info["SUFeedURL"] = "https://github.com/microsoft/amplifier-client-macos/releases/latest/download/appcast-full-darwin-x86_64.xml"
        XCTAssertFalse(UpdateDistribution.permitsFeed(info: info, hasHostDirectory: true, delivery: try delivery()))
        XCTAssertFalse(UpdateDistribution.permitsFeed(info: info, hasHostDirectory: true, delivery: Data("invalid".utf8)))
    }
}
