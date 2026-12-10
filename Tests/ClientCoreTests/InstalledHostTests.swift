import Foundation
import XCTest
@testable import ClientCore

final class InstalledHostTests: XCTestCase {
    func observation(ready: Bool, home: String = "/example/data", launcher: String = "/example/install/bin/amplifier") throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1, "ok": ready, "status": "current", "root": "/example/install", "home": home,
            "version": "0.1.0", "launcher": launcher,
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
    func testObservationCarriesOnlyTheOwnersExactLauncher() throws {
        let root = URL(fileURLWithPath: "/example/install")
        for name in ["amplifier", "amplifier-unified"] {
            let launcher = root.appendingPathComponent("bin/" + name)
            for ready in [false, true] {
                let observed = try InstalledHostSnapshot(data: observation(ready: ready, launcher: launcher.path), root: root)
                XCTAssertEqual(observed.launcher, launcher)
                XCTAssertEqual(observed.ready, ready)
                let saved = try JSONSerialization.jsonObject(with: JSONEncoder().encode(observed.installation)) as? [String: String]
                XCTAssertEqual(Set(saved?.keys.map { $0 } ?? []), ["root", "home", "origin"])
            }
        }
        XCTAssertThrowsError(try InstalledHostSnapshot(data: observation(ready: false, launcher: "/other/bin/amplifier"), root: root))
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
