#if os(macOS)
import XCTest
import Foundation
import Security
import CryptoKit
import ClientCore
@testable import HostSetupKit

final class BrowserTrustTests: XCTestCase {
    private let rootPEM = Data("""
-----BEGIN CERTIFICATE-----
MIIBuDCCAV6gAwIBAgIBATAKBggqhkjOPQQDAjAxMS8wLQYDVQQDDCZBbXBsaWZp
ZXIgU3ludGhldGljIEJyb3dzZXIgVHJ1c3QgVGVzdDAeFw0yMDAxMDEwMDAwMDBa
Fw00MDAxMDEwMDAwMDBaMDExLzAtBgNVBAMMJkFtcGxpZmllciBTeW50aGV0aWMg
QnJvd3NlciBUcnVzdCBUZXN0MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAER1u5
kobfpJQoxtfqN1OGvlkUmrwWawBxIbL9BDcB8LebkKPvPACqWaJDS5WsVxQtyWEX
T2oZHUQ/B1EHav1TuqNnMGUwEgYDVR0TAQH/BAgwBgEB/wIBADBPBgNVHR4BAf8E
RTBDoEEwMoIwYW1wbGlmaWVyLWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFh
YWFhLmxvY2FsMAuCCWxvY2FsaG9zdDAKBggqhkjOPQQDAgNIADBFAiEA/dTIluKG
msRm4Ma09CtkOOo37PrdVu0UVop+5zYHwmECIH70bzKa7DEUSGQUGWqlDNSkdksd
nwXbwqMJqs/neQHc
-----END CERTIFICATE-----
""".utf8)
    private var sslRule: [String: Any] { [kSecTrustSettingsPolicy as String: SecPolicyCreateSSL(true, nil)] }
    private func directory() throws -> URL {
        let value = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("Amplifier-browser-trust-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: value, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return value
    }
    func testOnlyCompatibleSSLRulesPermitReuse() {
        XCTAssertTrue(BrowserTrust.compatibleSSLRule(sslRule))
        XCTAssertTrue(BrowserTrust.compatibleSSLRule(sslRule.merging([kSecTrustSettingsResult as String: 1]) { _, new in new }))
        for (key, value) in [
            (kSecTrustSettingsPolicyString as String, "host.local" as Any),
            (kSecTrustSettingsApplication as String, "restricted application" as Any),
            (kSecTrustSettingsKeyUsage as String, 1 as Any),
            (kSecTrustSettingsAllowedError as String, -1 as Any),
            (kSecTrustSettingsResult as String, 3 as Any),
            (kSecTrustSettingsResult as String, true as Any),
            (kSecTrustSettingsPolicy as String, SecPolicyCreateBasicX509() as Any)
        ] {
            XCTAssertFalse(BrowserTrust.compatibleSSLRule(sslRule.merging([key: value]) { _, new in new }), key)
        }
        XCTAssertFalse(BrowserTrust.compatibleSSLRule([:]))
    }
    func testOldHostnameRuleReachesConfirmedRepairButCompatibleRuleDoesNotPrompt() throws {
        for oldRule in [true, false] {
            let base = try directory(); defer { try? FileManager.default.removeItem(at: base) }
            let operation = try TrustOperation(key: "host", hostname: "host.local", certificate: Data("leaf".utf8), base: base)
            var attempts = 0, leafChecks = 0, rootChecks = 0
            var rule = sslRule
            if oldRule { rule[kSecTrustSettingsPolicyString as String] = "host.local" }
            try operation.perform(retrySettled: false, verify: { leaf, hostname in
                try BrowserTrust.ready(root: self.rootPEM, leaf: leaf, hostname: hostname, settings: { certificate in
                    rootChecks += 1
                    XCTAssertEqual(SecCertificateCopyData(certificate) as Data,
                                   SecCertificateCopyData(try BrowserTrust.certificate(self.rootPEM)) as Data)
                    return [rule]
                }, verifyLeaf: { file, name in
                    leafChecks += 1; XCTAssertEqual(name, "host.local")
                    XCTAssertEqual(try Data(contentsOf: file), Data("leaf".utf8)); return true
                })
            }) { _ in attempts += 1 }
            XCTAssertEqual(rootChecks, 1)
            XCTAssertEqual(attempts, oldRule ? 1 : 0)
            XCTAssertEqual(leafChecks, oldRule ? 0 : 1)
        }
    }
    func testCompatibleRootStillRequiresActualLeafHostnameVerification() throws {
        let leaf = URL(fileURLWithPath: "/unused-test-leaf")
        var checks = 0
        XCTAssertFalse(try BrowserTrust.ready(root: rootPEM, leaf: leaf, hostname: "host.local", settings: { _ in [self.sslRule] }, verifyLeaf: { file, name in
            checks += 1; XCTAssertEqual(file, leaf); XCTAssertEqual(name, "host.local"); return false
        }))
        XCTAssertEqual(checks, 1)
    }
    func testPendingAttemptReadsTrustWithoutRepeatingUnverifiedImport() throws {
        let base = try directory(); defer { try? FileManager.default.removeItem(at: base) }
        do {
            let operation = try TrustOperation(key: "host", hostname: "host.local", certificate: Data("leaf".utf8), base: base)
            try operation.perform(retrySettled: false, verify: { _, _ in false }) { _ in
                throw TransientHelper.Unconfirmed(settled: false, timedOut: true)
            }
        } catch HostSetupError.trustCheckRequired { }
        let operation = try TrustOperation(key: "host", hostname: "host.local", certificate: Data("leaf".utf8), base: base)
        var reads = 0
        XCTAssertThrowsError(try operation.perform(retrySettled: true, verify: { leaf, name in
            try BrowserTrust.ready(root: self.rootPEM, leaf: leaf, hostname: name, settings: { _ in reads += 1; return nil }, verifyLeaf: { _, _ in XCTFail("Missing trust must not report verification"); return false })
        }) { _ in XCTFail("Unknown operation was repeated") })
        XCTAssertEqual(reads, 1, "OS approval may complete independently of the helper")
    }
    func testTrustReadFailureIsNotPermissionToRetry() throws {
        let base = try directory(); defer { try? FileManager.default.removeItem(at: base) }
        let operation = try TrustOperation(key: "host", hostname: "host.local", certificate: Data("leaf".utf8), base: base)
        XCTAssertThrowsError(try operation.perform(retrySettled: false, verify: { leaf, name in
            try BrowserTrust.ready(root: self.rootPEM, leaf: leaf, hostname: name, settings: { _ in throw HostSetupError.trustCheckRequired("Unavailable") }, verifyLeaf: { _, _ in XCTFail("No success after unavailable trust"); return true })
        }) { _ in XCTFail("A read error repeated a trust mutation") })
    }
    private func localIdentity() throws -> Data {
        let id = String(repeating: "a", count: 32)
        return try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "installationId": id,
            "stableName": "amplifier-\(id).local", "port": 8941])
    }
    private func localMaterial() -> HostSetupRunner.LocalBrowserMaterial {
        // Certificate validation belongs to the canonical owner. These native
        // tests exercise byte/identity binding and never import trust.
        HostSetupRunner.LocalBrowserMaterial(installationRoot: "/synthetic-installation",
            home: URL(fileURLWithPath: "/synthetic-home"), ca: rootPEM, leaf: rootPEM,
            origin: "https://localhost:8941", hostname: "localhost")
    }
    private func localPreview(_ request: Data, changing fields: [String: Any] = [:]) throws -> Data {
        var reply = try XCTUnwrap(JSONSerialization.jsonObject(with: request) as? [String: Any])
        let id = String(repeating: "a", count: 32)
        reply.merge(["ok": true, "trust": "not_requested", "installationId": id,
            "stableName": "amplifier-\(id).local", "port": 8941]) { _, new in new }
        reply.merge(fields) { _, new in new }
        return try JSONSerialization.data(withJSONObject: reply)
    }
    func testLocalMaterialUsesCanonicalSetupRequestWithExactPublicFingerprints() throws {
        var validations = 0
        let material = localMaterial()
        try HostSetupRunner.validateLocalBrowserMaterial(material, identity: localIdentity()) { data in
            validations += 1
            let request = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(Set(request.keys), ["schemaVersion", "action", "root", "home", "origin", "caFingerprint", "leafFingerprint"])
            XCTAssertEqual(request["schemaVersion"] as? Int, 1)
            XCTAssertEqual(request["action"] as? String, "local-browser-trust")
            XCTAssertEqual(request["root"] as? String, material.installationRoot)
            XCTAssertEqual(request["home"] as? String, material.home.path)
            XCTAssertEqual(request["origin"] as? String, material.origin)
            let fingerprint = SHA256.hash(data: SecCertificateCopyData(try BrowserTrust.certificate(self.rootPEM)) as Data)
                .map { String(format: "%02X", $0) }.joined(separator: ":")
            XCTAssertEqual(request["caFingerprint"] as? String, fingerprint)
            XCTAssertEqual(request["leafFingerprint"] as? String, fingerprint)
            return (0, try self.localPreview(data))
        }
        XCTAssertEqual(validations, 1)
    }
    func testLocalPreviewRejectsChangedBindingOrUnrecognizedResponse() throws {
        let material = localMaterial(), identity = try localIdentity()
        let changed: [String: Any] = ["schemaVersion": 2, "action": "different-action", "root": "/other-installation",
            "home": "/other-home", "origin": "https://other.example:8941", "installationId": String(repeating: "b", count: 32),
            "stableName": "other.local", "port": 8942, "caFingerprint": "different root", "leafFingerprint": "different leaf",
            "trust": "already_imported"]
        for (key, value) in changed {
            XCTAssertThrowsError(try HostSetupRunner.validateLocalBrowserMaterial(material, identity: identity) { request in
                (0, try self.localPreview(request, changing: [key: value]))
            }, key)
        }
        let outputs: [(Int32, Data)] = [(1, Data("No module named amplifier_web.consumer_setup".utf8)),
                                      (0, Data("{}".utf8)), (0, Data())]
        for (code, bytes) in outputs {
            XCTAssertThrowsError(try HostSetupRunner.validateLocalBrowserMaterial(material, identity: identity) { _ in (code, bytes) })
        }
        XCTAssertThrowsError(try HostSetupRunner.validateLocalBrowserMaterial(material, identity: identity) { request in
            (1, try self.localPreview(request))
        }, "A positive body cannot override a failed command")
    }
    func testLocalPreviewPreservesStructuredRefusalAndThrownFailure() throws {
        let material = localMaterial(), identity = try localIdentity()
        let message = "The root is not constrained to this installation."
        let refused = try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "action": "local-browser-trust",
            "ok": false, "trust": "not_requested", "message": message])
        for code in [Int32(0), Int32(1)] {
            XCTAssertThrowsError(try HostSetupRunner.validateLocalBrowserMaterial(material, identity: identity) { _ in (code, refused) }) {
                XCTAssertEqual($0.localizedDescription, message)
            }
        }
        XCTAssertThrowsError(try HostSetupRunner.validateLocalBrowserMaterial(material, identity: identity) { _ in
            throw HostSetupError.incomplete(message)
        }) { XCTAssertEqual($0.localizedDescription, message) }
    }
    func testLocalImportUsesSSLUserTrustWithoutHostnamePolicyString() {
        let certificate = URL(fileURLWithPath: "/public-test-root.pem")
        let keychain = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Keychains/login.keychain-db")
        XCTAssertEqual(HostSetupRunner.browserTrustArguments(certificate: certificate),
                       ["add-trusted-cert", "-r", "trustRoot", "-p", "ssl", "-k", keychain.path, certificate.path])
    }
    func testLocalValidatorFailureIsNotAnExistingBrowserAndNeverImportsTrust() throws {
        let base = try directory(); defer { try? FileManager.default.removeItem(at: base) }
        let home = base.appendingPathComponent("fresh-home")
        try FileManager.default.createDirectory(at: home.appendingPathComponent("config"),
            withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let id = String(repeating: "a", count: 32)
        try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "installationId": id,
            "stableName": "amplifier-\(id).local", "port": 8941])
            .write(to: home.appendingPathComponent("config/consumer-network.json"))
        let material = HostSetupRunner.LocalBrowserMaterial(installationRoot: base.appendingPathComponent("installation").path,
            home: home, ca: rootPEM, leaf: rootPEM, origin: "https://localhost:8941", hostname: "localhost")
        let errors: [HostSetupError] = [.invalidPackage, .incomplete("Connection validator unavailable")]
        for (index, failure) in errors.enumerated() {
            let operations = base.appendingPathComponent("operations-\(index)")
            var validations = 0
            XCTAssertThrowsError(try HostSetupRunner.localBrowserOperation(material, retrySettled: false,
                base: operations, verify: { _, _ in false }, validate: { _ in
                    validations += 1; throw failure
                }, attempt: { _ in XCTFail("A failed validator must never import trust") })) { error in
                switch (index, error) {
                case (0, HostSetupError.invalidPackage): break
                case (1, HostSetupError.incomplete(let message)): XCTAssertEqual(message, "Connection validator unavailable")
                default: XCTFail("Validator failure became an existing browser: \(error)")
                }
            }
            XCTAssertEqual(validations, 1)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: operations.path)
                .filter { !$0.hasSuffix(".lock") }, [], "An unstarted import must leave no retry record")
        }
    }
    func testLocalMaterialReadsOnlyTheVerifiedExternalHome() throws {
        let base = try directory(); defer { try? FileManager.default.removeItem(at: base) }
        let installation = base.appendingPathComponent("installation")
        let home = base.appendingPathComponent("retained-home")
        let tls = home.appendingPathComponent("config/tls")
        let decoy = installation.appendingPathComponent("app/config/tls")
        for path in [tls, decoy] { try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true) }
        let leaf = rootPEM
        try rootPEM.write(to: tls.appendingPathComponent("ca.crt"))
        try leaf.write(to: tls.appendingPathComponent("leaf.crt"))
        // Even an available installation-root copy is not a fallback authority.
        try rootPEM.write(to: decoy.appendingPathComponent("ca.crt"))
        try Data("wrong root/app leaf".utf8).write(to: decoy.appendingPathComponent("leaf.crt"))
        let id = String(repeating: "a", count: 32)
        let identity = try JSONSerialization.data(withJSONObject: ["schemaVersion": 1,
            "installationId": id, "stableName": "amplifier-\(id).local", "port": 8941])
        let identityPath = tls.deletingLastPathComponent().appendingPathComponent("consumer-network.json")
        try identity.write(to: identityPath)
        try JSONSerialization.data(withJSONObject: ["installationId": "wrong-root-identity"])
            .write(to: decoy.deletingLastPathComponent().appendingPathComponent("consumer-network.json"))
        let fingerprint = SHA256.hash(data: SecCertificateCopyData(try BrowserTrust.certificate(rootPEM)) as Data)
            .map { String(format: "%02X", $0) }.joined(separator: ":")
        let response: [String: Any] = ["schemaVersion": 1, "ok": true, "status": "current",
            "root": installation.path, "home": home.path,
            "launcher": installation.appendingPathComponent("bin/amplifier-unified").path,
            "service": ["requested": true, "registered": true, "ready": true],
            "network": ["origin": "https://localhost:8941", "caFingerprint": fingerprint]]
        let result = try HostSetupResult(data: JSONSerialization.data(withJSONObject: response), destination: installation)
        let material = try HostSetupRunner.localBrowserMaterial(result, expectedDestination: installation)
        let operations = base.appendingPathComponent("trust-operations")
        var validations = 0, imports = 0
        try HostSetupRunner.localBrowserOperation(material, retrySettled: false, base: operations,
            verify: { _, _ in false }, validate: { data in
            validations += 1
            let request = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(request["root"] as? String, installation.path)
            XCTAssertEqual(request["home"] as? String, home.path)
            XCTAssertEqual(request["origin"] as? String, "https://localhost:8941")
            XCTAssertEqual(request["caFingerprint"] as? String, fingerprint)
            XCTAssertEqual(request["leafFingerprint"] as? String, fingerprint)
            return (0, try self.localPreview(data))
        }, attempt: { _ in imports += 1 })
        XCTAssertEqual(validations, 1)
        XCTAssertEqual(imports, 1)
        XCTAssertEqual(material.installationRoot, installation.path)
        XCTAssertEqual(material.ca, rootPEM); XCTAssertEqual(material.leaf, leaf)
        // Discovery may find a completed consumer installation at a custom
        // location and retain an HTTPS address other than localhost.
        var existing = response
        existing["kind"] = "consumer"; existing["status"] = "ready"
        existing["network"] = ["origin": "https://host.example:9443", "caFingerprint": fingerprint]
        let found = try HostSetupDiscovery(data: JSONSerialization.data(withJSONObject: existing),
            destination: base.appendingPathComponent("unused-default"))
        let existingResult = try XCTUnwrap(found.installed)
        let existingMaterial = try HostSetupRunner.localBrowserMaterial(existingResult)
        XCTAssertEqual(existingMaterial.installationRoot, installation.path)
        XCTAssertEqual(existingMaterial.origin, "https://host.example:9443")
        for name in ["amplifier", "amplifier-unified"] {
            existing["launcher"] = installation.appendingPathComponent("bin/" + name).path
            let selected = try HostSetupResult(data: JSONSerialization.data(withJSONObject: existing), destination: installation)
            XCTAssertEqual(try HostSetupRunner.launcherForOpen(selected), installation.appendingPathComponent("bin/" + name))
        }
        XCTAssertThrowsError(try HostSetupRunner.localBrowserMaterial(existingResult,
            expectedDestination: base.appendingPathComponent("unused-default")))
        try HostSetupRunner.localBrowserOperation(existingMaterial, retrySettled: false, base: base.appendingPathComponent("existing-trust"),
            verify: { file, hostname in
                XCTAssertEqual(hostname, "host.example"); XCTAssertEqual(try Data(contentsOf: file), leaf); return true
            }, validate: { _ in XCTFail("Existing verified trust must not import again"); throw HostSetupError.invalidPackage },
            attempt: { _ in XCTFail("Existing verified trust must not import again") })
        XCTAssertThrowsError(try HostSetupRunner.localBrowserOperation(existingMaterial, retrySettled: false,
            base: base.appendingPathComponent("unverified-existing-trust"), verify: { _, _ in false },
            validate: { _ in XCTFail("An unrelated origin must not acquire the constrained installation trust"); throw HostSetupError.invalidPackage },
            attempt: { _ in XCTFail("An unverified origin must not import a CA") }))
        // Already compatible trust needs no consumer identity or new import.
        try FileManager.default.removeItem(at: identityPath)
        try HostSetupRunner.localBrowserOperation(material, retrySettled: false, base: operations,
            verify: { file, hostname in
                XCTAssertEqual(hostname, "localhost"); XCTAssertEqual(try Data(contentsOf: file), leaf); return true
            }, validate: { _ in XCTFail("Already-trusted legacy host was treated as a new import"); throw HostSetupError.invalidPackage },
            attempt: { _ in XCTFail("Already-trusted host imported again") })
        do {
            try HostSetupRunner.localBrowserOperation(material, retrySettled: false, base: operations,
                verify: { _, _ in false },
                validate: { _ in XCTFail("Missing bound identity reached validation"); throw HostSetupError.invalidPackage },
                attempt: { _ in XCTFail("Unqualified legacy material reached importer") })
            XCTFail("Unverified legacy material reported readiness")
        } catch HostSetupError.existingBrowserSetup {
            XCTAssertTrue(HostSetupError.existingBrowserSetup.localizedDescription.contains("Open your existing Amplifier"))
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: operations.path)
            .filter { !$0.hasSuffix(".lock") }, [], "No unstarted import should leave an automatic retry record")
        try identity.write(to: identityPath)
        try FileManager.default.removeItem(at: tls.appendingPathComponent("ca.crt"))
        XCTAssertThrowsError(try HostSetupRunner.localBrowserMaterial(result, expectedDestination: installation))
    }
}
#endif
