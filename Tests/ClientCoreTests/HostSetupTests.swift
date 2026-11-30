import XCTest
@testable import ClientCore

final class HostSetupTests: XCTestCase {
    let destination = URL(fileURLWithPath: "/private/example/Amplifier Host")
    func payload(_ changed: [String: Any] = [:]) throws -> Data {
        var value: [String: Any] = ["schema_version": 1, "version": "1.2.3", "source": String(repeating: "a", count: 40),
            "target": "darwin-aarch64", "asset_name": "amplifier-unified-1.2.3-darwin-aarch64.zip",
            "archive_sha256": String(repeating: "b", count: 64), "manifest_sha256": String(repeating: "c", count: 64)]
        value.merge(changed) { _, new in new }; return try JSONSerialization.data(withJSONObject: value)
    }
    func testSetupUsesTheExactEmbeddedHostWithoutAPackageResolver() throws {
        let selected = try HostPayload(data: payload(), target: "darwin-aarch64")
        let data = try selected.request(archive: URL(fileURLWithPath: "/private/example/host.zip"), destination: destination, startup: true)
        let request = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(request["destination"] as? String, destination.path)
        XCTAssertEqual(request["revision"] as? String, String(repeating: "a", count: 40))
        XCTAssertEqual((request["delivery"] as? [String: String])?["url"], "https://github.com/microsoft/amplifier-unified/releases/download/v1.2.3/amplifier-unified-1.2.3-darwin-aarch64.zip")
    }
    func testSelectionRejectsWrongComputerAndUnboundArchive() throws {
        XCTAssertThrowsError(try HostPayload(data: payload(), target: "darwin-x86_64"))
        let cases: [[String: Any]] = [["asset_name": "elsewhere.zip"], ["source": "main"], ["archive_sha256": ""], ["schema_version": 2]]
        for changes in cases {
            XCTAssertThrowsError(try HostPayload(data: payload(changes), target: "darwin-aarch64"))
        }
    }
    func response(registered: Any = true, ready: Bool = true, ok: Bool = true) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "ok": ok, "status": "installed", "root": destination.path,
            "home": destination.appendingPathComponent("app").path,
            "version": "1.2.3", "launcher": destination.appendingPathComponent("bin/amplifier-unified").path,
            "service": ["requested": true, "registered": registered, "ready": ready],
            "network": ["origin": "https://localhost:8941", "caFingerprint": Array(repeating: "DD", count: 32).joined(separator: ":")]])
    }
    func testRegistrationAloneAndUnknownOutcomeNeverEnableOpen() throws {
        XCTAssertTrue(try HostSetupResult(data: response(), destination: destination).ready)
        XCTAssertFalse(try HostSetupResult(data: response(ready: false, ok: false), destination: destination).ready)
        XCTAssertFalse(try HostSetupResult(data: response(registered: NSNull(), ready: false, ok: false), destination: destination).ready)
        XCTAssertThrowsError(try HostSetupResult(data: response(registered: NSNull()), destination: destination))
        XCTAssertThrowsError(try HostSetupResult(data: response(), destination: URL(fileURLWithPath: "/private/other")))
    }
    func testAcceptedSetupRequiresItsExplicitNormalizedHomeBinding() throws {
        var value = try XCTUnwrap(JSONSerialization.jsonObject(with: response()) as? [String: Any])
        let invalid: [Any] = [NSNull(), "", "relative/home", "~/home", "/", "/private/../home", "/private/home/", "/private/ho\u{0}me"]
        for home in invalid {
            value["home"] = home
            XCTAssertThrowsError(try HostSetupResult(data: JSONSerialization.data(withJSONObject: value), destination: destination))
        }
        value.removeValue(forKey: "home")
        XCTAssertThrowsError(try HostSetupResult(data: JSONSerialization.data(withJSONObject: value), destination: destination))
        value["home"] = "/private/existing-host-home"
        let result = try HostSetupResult(data: JSONSerialization.data(withJSONObject: value), destination: destination)
        XCTAssertTrue(result.ready)
        XCTAssertEqual(result.homeDirectory?.path, "/private/existing-host-home")
    }
}
