import XCTest
@testable import PackageInstallerKit

final class PackagePolicyTests: XCTestCase {
    func testAccountBoundaryDropsRootEnvironmentAndNamesExactUser() throws {
        let account = try IntendedAccount(uid: 501, gid: 20, name: "person", home: "/Users/person")
        let command = account.command(executable: "/fixed signed executable", channel: nil)
        XCTAssertEqual(Array(command.prefix(9)), ["asuser", "501", "/usr/bin/sudo", "-n", "-H", "-u", "#501", "--", "/usr/bin/env"])
        XCTAssertTrue(command.contains("-i")); XCTAssertTrue(command.contains("HOME=/Users/person"))
        XCTAssertFalse(command.contains("--channel"), "Repair preserves the canonical saved channel")
        XCTAssertEqual(Array(account.command(executable: "/fixed", channel: .preview).suffix(2)), ["--channel", "preview"])
        XCTAssertThrowsError(try IntendedAccount(uid: 0, gid: 0, name: "root", home: "/var/root"))
        XCTAssertThrowsError(try IntendedAccount(uid: 501, gid: 20, name: "person", home: "/Users/person/../another"))
    }
    func testInterpreterPinRequiresBothArchitecturesAndExactExecutable() throws {
        let pin: [String: Any] = ["url": "https://example.com/pinned.tar.gz", "sha256": String(repeating: "a", count: 64),
                                  "size": 42, "executable": "python/bin/python3.13"]
        let good: [String: Any] = ["schemaVersion": 1, "bootstrapSHA256": String(repeating: "b", count: 64),
                                  "python": ["darwin-aarch64": pin, "darwin-x86_64": pin]]
        func decode(_ value: [String: Any]) throws -> BootstrapConfiguration {
            try JSONDecoder().decode(BootstrapConfiguration.self, from: JSONSerialization.data(withJSONObject: value))
        }
        XCTAssertEqual(try decode(good).selectedPython(target: "darwin-aarch64").size, 42)
        var missing = good; missing["python"] = ["darwin-aarch64": pin]
        XCTAssertThrowsError(try decode(missing).selectedPython(target: "darwin-aarch64"))
        let changes: [[String: Any]] = [["url": "http://example.com/python"], ["size": 0],
                                      ["executable": "../../somewhere"], ["sha256": "bad"]]
        for change in changes {
            let bad = pin.merging(change) { _, new in new }
            var value = good; value["python"] = ["darwin-aarch64": bad, "darwin-x86_64": pin]
            XCTAssertThrowsError(try decode(value).selectedPython(target: "darwin-aarch64"))
        }
    }
    func testDERRejectsTrailingDataIndefiniteAndOverlongLengths() {
        let cases: [[UInt8]] = [[0x30, 0x80, 0, 0], [0x30, 0x81, 0], [0x30, 0, 0], [0x30, 0x82, 0, 128]]
        for bytes in cases {
            XCTAssertThrowsError(try DER.parse(bytes))
        }
    }
}

#if os(macOS)
import Security
import Darwin
final class MachineTrustTests: XCTestCase {
    private let date = Date(timeIntervalSince1970: 1_796_083_200) // 2026-12-01 UTC.
    private func fixture(_ name: String) throws -> String {
        try String(contentsOf: XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "pem", subdirectory: "Fixtures")), encoding: .ascii)
    }
    private func request(root: String? = nil, origin: String = "https://localhost:8941", hash: String? = nil) throws -> PublicTrustRequest {
        let ca = try root ?? fixture("root")
        return PublicTrustRequest(schemaVersion: 1, installationID: String(repeating: "a", count: 32),
            root: "/Users/person/Amplifier", home: "/Users/person/.amplifier", origin: origin,
            caSHA256: hash ?? MachineTrust.digest(Data(ca.utf8)), caPEM: ca, leafPEM: try fixture("leaf"))
    }
    func testActualSyntheticConstrainedChainValidatesWithoutTrustMutation() throws {
        let certificate = try MachineTrust.validate(request(), now: date)
        XCTAssertNotNil(SecCertificateCopyKey(certificate))
        _ = try MachineTrust.validate(request(origin: "https://127.0.0.1:8941"), now: date)
        _ = try MachineTrust.validate(request(origin: "https://[::1]:8941"), now: date)
    }
    func testAnotherNamespaceFingerprintAndHostnameCannotAcquireTrust() throws {
        XCTAssertThrowsError(try MachineTrust.validate(request(root: fixture("other-namespace")), now: date))
        XCTAssertThrowsError(try MachineTrust.validate(request(origin: "https://example.com:8941"), now: date))
        XCTAssertThrowsError(try MachineTrust.validate(request(hash: String(repeating: "0", count: 64)), now: date))
        XCTAssertThrowsError(try MachineTrust.validate(request(), now: Date(timeIntervalSince1970: 0)))
    }
    func testSignatureSubstitutionIsRejectedEvenWithUpdatedFileHash() throws {
        let (_, der) = try MachineTrust.certificate(fixture("root"))
        var corrupt = der; corrupt[corrupt.count - 1] ^= 1
        let pem = "-----BEGIN CERTIFICATE-----\n" + corrupt.base64EncodedString() + "\n-----END CERTIFICATE-----\n"
        XCTAssertThrowsError(try MachineTrust.validate(request(root: pem), now: date))
    }
    func testSystemCertificateLookupIsReadOnlyAndDoesNotInventASyntheticEntry() throws {
        let (certificate, _) = try MachineTrust.certificate(fixture("root"))
        XCTAssertNil(try MachineTrust.storedCertificate(certificate, in: MachineTrust.systemKeychain()))
    }
    func testTrustMutationRefusesAnUnelevatedProcessBeforeCreatingAReceipt() throws {
        guard geteuid() != 0 else { throw XCTSkip("This boundary case requires the ordinary test account") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let account = try IntendedAccount(uid: 501, gid: 20, name: "person", home: "/Users/person")
        XCTAssertThrowsError(try MachineTrust.install(request(), account: account, directory: root))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }
    func testOnlyExactSSLAdminRuleMayBeRemovedOrReused() {
        let rule: [String: Any] = [kSecTrustSettingsPolicy as String: SecPolicyCreateSSL(true, nil),
                                  kSecTrustSettingsResult as String: 1]
        XCTAssertTrue(MachineTrust.exactRule([rule]))
        let normalized = rule.merging([kSecTrustSettingsPolicyName as String: "sslServer"]) { _, new in new }
        XCTAssertTrue(MachineTrust.exactRule([normalized]))
        XCTAssertFalse(MachineTrust.exactRule([])); XCTAssertFalse(MachineTrust.exactRule([rule, rule]))
        let changes: [[String: Any]] = [[kSecTrustSettingsResult as String: 3],
            [kSecTrustSettingsResult as String: true],
            [kSecTrustSettingsPolicyName as String: "sslClient"], [kSecTrustSettingsPolicyName as String: 1],
            [kSecTrustSettingsPolicy as String: SecPolicyCreateSSL(false, nil)],
            [kSecTrustSettingsPolicy as String: SecPolicyCreateBasicX509()],
            [kSecTrustSettingsPolicyString as String: "localhost"], [kSecTrustSettingsApplication as String: "other"],
            [kSecTrustSettingsAllowedError as String: 0], ["unknown": "value"]]
        for change in changes {
            XCTAssertFalse(MachineTrust.exactRule([rule.merging(change) { _, new in new }]))
            XCTAssertFalse(MachineTrust.exactRule([normalized.merging(change) { _, new in new }]))
        }
    }
    func testOlderTrustReceiptWithoutDiagnosticStatusStillDecodes() throws {
        let data = Data("""
        {"schemaVersion":1,"uid":501,"installationID":"fixture","root":"/fixture","home":"/fixture/home",
         "derSHA256":"fixture","certificatePEM":"fixture","phase":"importing","owned":true}
        """.utf8)
        let receipt = try JSONDecoder().decode(MachineTrust.Receipt.self, from: data)
        XCTAssertNil(receipt.trustSettingsStatus)
        XCTAssertEqual(receipt.phase, "importing", "Missing status must not change the existing recovery state")
    }
    func testBootstrapUsesOneFreshResultAndNoImplicitFolderOrChannelMutation() {
        let arguments = OnlineBootstrap.bootstrapArguments(bootstrap: URL(fileURLWithPath: "/signed/bootstrap.pyz"),
            result: URL(fileURLWithPath: "/private/owned/new-result.json"), channel: nil)
        XCTAssertEqual(arguments, ["-B", "-I", "/signed/bootstrap.pyz", "--yes", "--repair", "--no-open", "--json",
                                    "--result-file", "/private/owned/new-result.json"])
    }
}
#endif
