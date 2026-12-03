import Foundation
import XCTest
@testable import ClientCore

final class InstalledHostTests: XCTestCase {
    func observation(ready: Bool, home: String = "/example/data") throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1, "ok": ready, "status": "current", "root": "/example/install", "home": home,
            "version": "0.1.0", "launcher": "/example/install/bin/amplifier-unified",
            "service": ["requested": true, "registered": true, "ready": ready,
                        "health": ["ok": ready, "service": ready ? "running" : "stopped"]],
            "network": ["mode": "retained-loopback-http", "origin": "http://127.0.0.1:8941"]
        ])
    }
    func testStoppedObservationIsNotReadinessOrSignInPreference() throws {
        let snapshot = try InstalledHostSnapshot(data: observation(ready: false), root: URL(fileURLWithPath: "/example/install"))
        XCTAssertTrue(snapshot.stopped); XCTAssertFalse(snapshot.ready)
        XCTAssertEqual(snapshot.installation.home, "/example/data")
    }
    func testObservationCannotBindAnotherRootOrMalformedHome() throws {
        XCTAssertThrowsError(try InstalledHostSnapshot(data: observation(ready: true), root: URL(fileURLWithPath: "/other/install")))
        XCTAssertThrowsError(try InstalledHostSnapshot(data: observation(ready: true, home: "/example/../data"), root: URL(fileURLWithPath: "/example/install")))
    }
    func testRegistryDoesNotDecodeAnUnvalidatedLocalCommandPath() throws {
        let invalid = Data(#"{"root":"/example/../other","home":"/example/data","origin":"https://localhost"}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(ManagedLocalInstallation.self, from: invalid))
    }
    func testInstalledObservationRetainsCanonicalCertificateWitness() throws {
        var value = try XCTUnwrap(JSONSerialization.jsonObject(with: observation(ready: true)) as? [String: Any])
        let fingerprint = Array(repeating: "AB", count: 32).joined(separator: ":")
        value["network"] = ["origin": "https://localhost:8941", "caCertificate": "/example/data/config/tls/ca.crt",
                            "caFingerprint": fingerprint]
        let result = try InstalledHostSnapshot(data: JSONSerialization.data(withJSONObject: value), root: URL(fileURLWithPath: "/example/install"))
        XCTAssertEqual(result.caCertificate, "/example/data/config/tls/ca.crt")
        XCTAssertEqual(result.caFingerprint, fingerprint)
        XCTAssertTrue(result.ready)
    }
}
