#if os(macOS)
import XCTest
import Foundation
import Darwin
import ClientCore
@testable import PackageInstallerKit

final class LegacyConnectionTests: XCTestCase {
    func testCancellationRoundTripsWithoutReadinessTrustOrHandoff() throws {
        let account = try IntendedAccount(uid: 501, gid: 20, name: "person", home: "/Users/person")
        let report = UserInstallReport.cancellation(account: account)
        let encoded = try JSONEncoder().encode(report)
        let decoded = try JSONDecoder().decode(UserInstallReport.self, from: encoded)
        try decoded.validate(for: account)
        XCTAssertEqual(decoded.cancelled, true)
        XCTAssertFalse(decoded.ok); XCTAssertFalse(decoded.ready); XCTAssertFalse(decoded.stopped)
        XCTAssertFalse(decoded.canOpen); XCTAssertNil(decoded.trust); XCTAssertNil(decoded.installation)
        XCTAssertEqual(PackageFailure.cancelledExitStatus, 2)
        XCTAssertThrowsError(try decoded.validate(for:
            IntendedAccount(uid: 502, gid: 20, name: "other", home: "/Users/other")))
        let value = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let changes: [[String: Any]] = [["schemaVersion": 2], ["ok": true], ["ready": true],
            ["stopped": true], ["launcher": "/example/launcher"],
            ["installation": ["root": "/example", "home": "/example/home", "origin": "https://localhost:8941"]],
            ["trust": ["schemaVersion": 1, "installationID": String(repeating: "a", count: 32),
                "root": "/example", "home": "/example/home", "origin": "https://localhost:8941",
                "caSHA256": String(repeating: "a", count: 64), "caPEM": "fixture", "leafPEM": "fixture"]]]
        for change in changes {
            let data = try JSONSerialization.data(withJSONObject: value.merging(change) { _, new in new })
            XCTAssertThrowsError(try JSONDecoder().decode(UserInstallReport.self, from: data).validate(for: account))
        }
    }

    private func installed(kind: String? = "consumer", fingerprint: String? = nil) throws -> HostSetupResult {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("Amplifier-legacy-connection-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("installation"), home = base.appendingPathComponent("retained-home")
        let tls = home.appendingPathComponent("config/tls")
        try FileManager.default.createDirectory(at: tls, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        for (source, name) in [("root", "ca"), ("leaf", "leaf")] {
            let fixture = try XCTUnwrap(Bundle.module.url(forResource: source, withExtension: "pem", subdirectory: "Fixtures"))
            try Data(contentsOf: fixture).write(to: tls.appendingPathComponent(name + ".crt"))
        }
        let ca = try String(contentsOf: tls.appendingPathComponent("ca.crt"), encoding: .ascii)
        let (_, der) = try MachineTrust.certificate(ca)
        let digest = MachineTrust.digest(der).uppercased().enumerated()
            .map { ($0.offset > 0 && $0.offset % 2 == 0 ? ":" : "") + String($0.element) }.joined()
        var value: [String: Any] = ["schemaVersion": 1, "ok": true, "status": "ready", "root": root.path,
            "home": home.path, "launcher": root.appendingPathComponent("bin/amplifier-unified").path,
            "operation": ["id": String(repeating: "d", count: 32), "root": root.path],
            "service": ["requested": true, "registered": true, "ready": true],
            "network": ["origin": "https://localhost:8941", "caFingerprint": fingerprint ?? digest,
                        "caCertificate": tls.appendingPathComponent("ca.crt").path]]
        if let kind { value["kind"] = kind }
        return try HostSetupResult(data: JSONSerialization.data(withJSONObject: value), destination: root)
    }
    private func report(_ result: HostSetupResult, trusted: Bool = false) throws -> UserInstallReport {
        try OnlineBootstrap.connectionReport(result,
            account: IntendedAccount(uid: 501, gid: 20, name: "person", home: "/Users/person"),
            existingBrowserTrust: { ca, leaf, hostname in
                XCTAssertFalse(ca.isEmpty); XCTAssertFalse(leaf.isEmpty); XCTAssertEqual(hostname, "localhost")
                return trusted
            })
    }
    private func identity(_ result: HostSetupResult) throws -> URL {
        try XCTUnwrap(result.homeDirectory).appendingPathComponent("config/consumer-network.json")
    }
    private var validIdentity: Data {
        Data("{\"installationId\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\",\"stableName\":\"amplifier-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.local\"}".utf8)
    }
    func testLegacyMissingIdentityCompletesInstallationWithoutImportOrBrowserClaim() throws {
        for kind in ["script", "consumer"] {
            let result = try installed(kind: kind), record = try identity(result)
            let tls = record.deletingLastPathComponent().appendingPathComponent("tls")
            let before = try ["ca", "leaf"].map { try Data(contentsOf: tls.appendingPathComponent($0 + ".crt")) }
            let value = try report(result)
            XCTAssertTrue(value.ok); XCTAssertFalse(value.ready)
            XCTAssertFalse(value.stopped); XCTAssertFalse(value.canOpen)
            XCTAssertNil(value.trust); XCTAssertNil(value.launcher)
            XCTAssertEqual(value.message, HostSetupError.existingBrowserSetup.localizedDescription)
            XCTAssertFalse(FileManager.default.fileExists(atPath: record.path))
            XCTAssertEqual(try ["ca", "leaf"].map { try Data(contentsOf: tls.appendingPathComponent($0 + ".crt")) }, before)
        }
    }
    func testMissingFreshOrUnclassifiedIdentityStillFails() throws {
        let kinds: [String?] = ["fresh", "blocked", nil]
        for kind in kinds {
            XCTAssertThrowsError(try report(installed(kind: kind)))
        }
    }
    func testUnreadableLegacyIdentityDoesNotBecomeAbsent() throws {
        guard geteuid() != 0 else { throw XCTSkip("The permission refusal requires an ordinary account") }
        let result = try installed(), record = try identity(result)
        try validIdentity.write(to: record)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: record.path)
        XCTAssertThrowsError(try report(result))
    }
    func testExistingVerifiedBrowserConnectionNeedsNoIdentityOrNewTrust() throws {
        let value = try report(installed(), trusted: true)
        XCTAssertTrue(value.ok); XCTAssertTrue(value.ready)
        XCTAssertFalse(value.stopped); XCTAssertTrue(value.canOpen)
        XCTAssertNil(value.trust); XCTAssertNotNil(value.launcher)
        XCTAssertEqual(value.installation?.origin, "https://localhost:8941")
        XCTAssertEqual(value.installation?.launcher.path, value.launcher)
    }
    func testStoppedInstallationStillHandsOffItsExactOwnerWithoutReadinessOrTrust() throws {
        let root = URL(fileURLWithPath: "/example/installed")
        let result = try HostSetupResult(data: JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1, "ok": true, "status": "installed", "root": root.path,
            "home": "/example/data", "launcher": root.appendingPathComponent("bin/amplifier-unified").path,
            "service": ["requested": false, "registered": true, "ready": false],
            "network": ["mode": "retained-loopback-http", "origin": "http://127.0.0.1:8941"]
        ]), destination: root)
        let value = try report(result)
        XCTAssertTrue(value.ok); XCTAssertFalse(value.ready); XCTAssertNil(value.trust)
        XCTAssertTrue(value.stopped); XCTAssertTrue(value.canOpen)
        let decoded = try JSONDecoder().decode(UserInstallReport.self, from: JSONEncoder().encode(value))
        XCTAssertTrue(decoded.stopped); XCTAssertTrue(decoded.canOpen)
        XCTAssertEqual(value.installation?.root, root.path)
        XCTAssertEqual(value.installation?.home, "/example/data")
    }
    func testFingerprintMismatchCannotBecomeLegacyCompletion() throws {
        let result = try installed(fingerprint: Array(repeating: "00", count: 32).joined(separator: ":"))
        XCTAssertThrowsError(try report(result))
    }
    func testExistingMalformedOrUnsafeIdentityDoesNotBecomeAbsent() throws {
        for failure in ["malformed", "wrong-identity", "symlink", "dangling-symlink", "writable", "hardlink", "oversized"] {
            let result = try installed(), record = try identity(result)
            switch failure {
            case "malformed": try Data("{".utf8).write(to: record)
            case "wrong-identity": try Data("{}".utf8).write(to: record)
            case "symlink", "dangling-symlink":
                let target = record.deletingLastPathComponent().appendingPathComponent("other.json")
                if failure == "symlink" { try validIdentity.write(to: target) }
                try FileManager.default.createSymbolicLink(at: record, withDestinationURL: target)
            case "writable":
                try validIdentity.write(to: record)
                try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: record.path)
            case "hardlink":
                try validIdentity.write(to: record)
                try FileManager.default.linkItem(at: record, to: record.deletingLastPathComponent().appendingPathComponent("alias.json"))
            default: try Data(repeating: 32, count: 8193).write(to: record)
            }
            XCTAssertThrowsError(try report(result), failure)
        }
    }
    func testValidFreshIdentityStillRequiresAndProducesConstrainedTrustRequest() throws {
        let result = try installed(kind: "fresh")
        try validIdentity.write(to: identity(result))
        let value = try report(result)
        XCTAssertTrue(value.ok); XCTAssertTrue(value.ready)
        XCTAssertNotNil(value.trust); XCTAssertNotNil(value.launcher)
        XCTAssertEqual(value.trust?.installationID, String(repeating: "a", count: 32))
    }
}
#endif
