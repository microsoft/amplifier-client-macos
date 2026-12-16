import XCTest
@testable import PackageInstallerKit

private func offeredPlan(_ changes: [String: Any] = [:]) throws -> Data {
    let base: [String: Any] = ["schemaVersion": 1, "event": "plan", "token": String(repeating: "a", count: 32),
        "action": "install", "channel": "recommended", "version": "1.2.3", "installedVersion": NSNull(),
        "canConfirm": true, "requiresPrivateFolder": false, "message": "Install Amplifier and keep your chats and settings."]
    return try JSONSerialization.data(withJSONObject: base.merging(changes) { _, new in new }, options: [.sortedKeys])
}

final class BootstrapPlanTests: XCTestCase {
    func testCanonicalActionsAndNonconfirmablePlanUseOnlyOwnerFacts() throws {
        for action in ["install", "update", "repair"] {
            let plan = try BootstrapPlan(data: offeredPlan(["action": action, "channel": "preview", "installedVersion": "1.2.2"]))
            XCTAssertEqual(plan.action?.rawValue, action); XCTAssertEqual(plan.channel, .preview)
            XCTAssertEqual(plan.installedVersion, "1.2.2"); XCTAssertTrue(plan.canConfirm)
        }
        let unavailable = try BootstrapPlan(data: offeredPlan(["action": NSNull(), "canConfirm": false]))
        XCTAssertNil(unavailable.action); XCTAssertFalse(unavailable.canConfirm)
        XCTAssertThrowsError(try BootstrapDecision.confirm.data(for: unavailable))
    }
    func testClosedPlanRejectsMalformedTypesFieldsAndDisplayBounds() throws {
        let changes: [[String: Any]] = [["schemaVersion": true], ["schemaVersion": 2], ["event": "result"],
            ["extra": "field"], ["token": String(repeating: "A", count: 32)], ["token": "short"],
            ["action": "start"], ["action": NSNull()], ["canConfirm": false], ["canConfirm": 1],
            ["requiresPrivateFolder": 1], ["requiresPrivateFolder": true],
            ["channel": "nightly"], ["channel": NSNull()], ["version": "1.2"], ["version": "../1.2.3"],
            ["version": String(repeating: "1", count: 129) + ".2.3"], ["installedVersion": false],
            ["installedVersion": "1.2.3\n"], ["message": ""], ["message": String(repeating: "a", count: 4097)],
            ["message": "hidden\u{0}text"]]
        for change in changes { XCTAssertThrowsError(try BootstrapPlan(data: offeredPlan(change)), "\(change.keys)") }
        let valid = try XCTUnwrap(JSONSerialization.jsonObject(with: offeredPlan()) as? [String: Any])
        for key in valid.keys {
            var missing = valid; missing.removeValue(forKey: key)
            XCTAssertThrowsError(try BootstrapPlan(data: JSONSerialization.data(withJSONObject: missing)), key)
        }
        for raw in [Data("[]".utf8), Data("{".utf8), Data(repeating: 32, count: 131_073)] {
            XCTAssertThrowsError(try BootstrapPlan(data: raw))
        }
    }
    func testOneTokenChoiceHasExactClosedDecisionShape() throws {
        let plan = try BootstrapPlan(data: offeredPlan())
        for (choice, name) in [(BootstrapDecision.confirm, "confirm"), (.cancel, "cancel"), (.chooseChannel(.experimental), "choose-channel")] {
            let data = try choice.data(for: plan)
            XCTAssertEqual(data.last, 10); XCTAssertLessThanOrEqual(data.count, 4096)
            let value = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(value["token"] as? String, plan.token); XCTAssertEqual(value["decision"] as? String, name)
            XCTAssertEqual(Set(value.keys), name == "choose-channel"
                ? ["schemaVersion", "token", "decision", "channel"] : ["schemaVersion", "token", "decision"])
        }
        XCTAssertThrowsError(try BootstrapDecision.chooseChannel(.recommended).data(for: plan))
    }
    func testFolderConsentRequiresTheExactOfferedUpdateAndExplicitDecision() throws {
        let ordinary = try BootstrapPlan(data: offeredPlan())
        let privacy = try BootstrapPlan(data: offeredPlan(["action": "update", "requiresPrivateFolder": true]))
        XCTAssertThrowsError(try BootstrapDecision.confirmPrivateFolder.data(for: ordinary))
        XCTAssertThrowsError(try BootstrapDecision.confirm.data(for: privacy))
        let consent = try XCTUnwrap(JSONSerialization.jsonObject(with: BootstrapDecision.confirmPrivateFolder.data(for: privacy)) as? [String: Any])
        XCTAssertEqual(Set(consent.keys), ["schemaVersion", "token", "decision", "privateFolderConsent"])
        XCTAssertEqual(consent["decision"] as? String, "confirm")
        XCTAssertEqual(BootstrapFrame.boolean(consent["privateFolderConsent"]), true)
        for decision in [BootstrapDecision.cancel, .chooseChannel(.preview)] {
            let value = try XCTUnwrap(JSONSerialization.jsonObject(with: decision.data(for: privacy)) as? [String: Any])
            XCTAssertNil(value["privateFolderConsent"])
        }
    }
}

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
    func testThinTrustValidatesBeforeInspectionAndSkipsAlreadyTrustedConnection() throws {
        var events: [String] = []
        try OnlineBootstrap.allowUserBrowserTrust(request(), validate: {
            _ = try MachineTrust.validate($0, now: self.date); events.append("validate")
        }, verify: { _ in events.append("verify"); return true }, approve: { _, _ in
            XCTFail("An already trusted connection must not ask for approval"); return 1
        })
        XCTAssertEqual(events, ["validate", "verify"])
        XCTAssertThrowsError(try OnlineBootstrap.allowUserBrowserTrust(request(hash: "bad"),
            validate: { _ = try MachineTrust.validate($0, now: self.date) },
            verify: { _ in XCTFail("Invalid certificate must fail before trust inspection"); return false },
            approve: { _, _ in XCTFail("Invalid certificate must never be imported"); return 1 }))
    }
    func testThinTrustUsesPrivateStagingReverifiesAndRemovesTemporaryCertificate() throws {
        let trust = try request()
        var verifications = 0
        var staged: URL?
        try OnlineBootstrap.allowUserBrowserTrust(trust,
            validate: { _ = try MachineTrust.validate($0, now: self.date) },
            verify: { value in
                XCTAssertEqual(value.caSHA256, trust.caSHA256)
                verifications += 1; return verifications == 2
            }, approve: { certificate, log in
                staged = certificate.deletingLastPathComponent()
                XCTAssertEqual(try Data(contentsOf: certificate), Data(trust.caPEM.utf8))
                let permissions = try FileManager.default.attributesOfItem(atPath: staged!.path)[.posixPermissions] as? NSNumber
                XCTAssertEqual(permissions?.intValue, 0o700)
                XCTAssertEqual(log.deletingLastPathComponent(), staged)
                return 0
            })
        XCTAssertEqual(verifications, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(staged).path))
    }
    func testThinTrustRefusesDeniedOrUnconfirmedApprovalAndCleansUp() throws {
        for status: Int32 in [0, 1] {
            var staged: URL?
            XCTAssertThrowsError(try OnlineBootstrap.allowUserBrowserTrust(request(),
                validate: { _ = try MachineTrust.validate($0, now: self.date) },
                verify: { _ in false }, approve: { certificate, _ in
                    staged = certificate.deletingLastPathComponent(); return status
                })) { error in
                    XCTAssertTrue(error.localizedDescription.contains("macOS certificate approval"))
                }
            XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(staged).path))
        }
    }
    private func rootWithNames(_ names: [String], oneSet: Bool = false) throws -> Data {
        func encoded(_ tag: UInt8, _ bytes: [UInt8]) -> [UInt8] {
            let length = bytes.count
            let prefix: [UInt8] = length < 128 ? [UInt8(length)] :
                length < 256 ? [0x81, UInt8(length)] : [0x82, UInt8(length >> 8), UInt8(length & 255)]
            return [tag] + prefix + bytes
        }
        let (_, original) = try MachineTrust.certificate(fixture("root"))
        var certificate = try DER.parse(Array(original)).children(0x30)
        var body = try certificate[0].children(0x30)
        let attributes = names.map { encoded(0x30, [6, 3, 0x55, 4, 3] + encoded(0x0c, Array($0.utf8))) }
        let subject = encoded(0x30, oneSet ? encoded(0x31, attributes.flatMap { $0 }) :
            attributes.flatMap { encoded(0x31, $0) })
        body[3] = try DER.parse(subject); body[5] = try DER.parse(subject)
        certificate[0] = try DER.parse(encoded(0x30, body.flatMap(\.encoded)))
        return Data(encoded(0x30, certificate.flatMap(\.encoded)))
    }
    func testRootShapeAcceptsOnlyCurrentAndRetainedSingleCommonNames() throws {
        let stableName = try request().stableName
        for name in ["Amplifier Local CA", "Amplifier Unified Local CA"] {
            let shape = try CertificateShape(rootWithNames([name]))
            XCTAssertNoThrow(try shape.validateRoot(stableName: stableName, now: date))
            XCTAssertThrowsError(try shape.validateRoot(stableName: "other.local", now: date))
            XCTAssertThrowsError(try shape.validateRoot(stableName: stableName, now: Date(timeIntervalSince1970: 0)))
        }
        for names in [[String](), ["Amplifier Local CA "], ["amplifier Local CA"],
                      ["Other Amplifier Local CA"], ["Amplifier Unified Local CA extra"],
                      ["Amplifier Local CA", "Amplifier Unified Local CA"]] {
            for oneSet in [false, true] {
                let shape = try CertificateShape(rootWithNames(names, oneSet: oneSet))
                XCTAssertThrowsError(try shape.validateRoot(stableName: stableName, now: date), "\(names)")
            }
        }
    }
    func testCurrentRootNameDoesNotBypassTheOriginalCertificateSignature() throws {
        // Only the shape fixture is renamed; its unchanged signature must fail.
        // No keychain, trust setting or private key is created by these cases.
        let renamed = try rootWithNames(["Amplifier Local CA"])
        let pem = "-----BEGIN CERTIFICATE-----\n" + renamed.base64EncodedString() + "\n-----END CERTIFICATE-----\n"
        XCTAssertThrowsError(try MachineTrust.validate(request(root: pem), now: date))
    }
    private func evaluateFixture(_ trust: SecTrust, anchor: SecCertificate, at date: Date) -> Bool {
        // Assert production supplied no trusted anchors before using this
        // in-memory test root. This never changes a keychain or trust setting.
        var supplied: CFArray?
        XCTAssertEqual(SecTrustCopyCustomAnchorCertificates(trust, &supplied), errSecSuccess)
        XCTAssertNil(supplied)
        XCTAssertEqual(SecTrustSetAnchorCertificates(trust, [anchor] as CFArray), errSecSuccess)
        XCTAssertEqual(SecTrustSetAnchorCertificatesOnly(trust, true), errSecSuccess)
        XCTAssertEqual(SecTrustSetVerifyDate(trust, date as CFDate), errSecSuccess)
        return SecTrustEvaluateWithError(trust, nil)
    }
    func testExistingConnectionRequiresDefaultSystemTrustRatherThanItsSuppliedCA() throws {
        let root = Data(try fixture("root").utf8), leaf = Data(try fixture("leaf").utf8)
        XCTAssertFalse(try MachineTrust.existingConnectionTrust(root, leaf, "localhost"),
                       "An untrusted synthetic CA is only chain material, never permission to trust it")
        XCTAssertFalse(try MachineTrust.verifyInstalled(request()))
    }
    func testExistingConnectionBindsEvaluatedHostnameLeafAndTerminalCA() throws {
        let root = Data(try fixture("root").utf8), leaf = Data(try fixture("leaf").utf8)
        let (anchor, _) = try MachineTrust.certificate(fixture("root"))
        for hostname in ["localhost", "127.0.0.1", "::1"] {
            XCTAssertTrue(try MachineTrust.existingConnectionTrust(root, leaf, hostname) {
                self.evaluateFixture($0, anchor: anchor, at: self.date)
            })
        }
        XCTAssertFalse(try MachineTrust.existingConnectionTrust(root, leaf, "other.example") {
            self.evaluateFixture($0, anchor: anchor, at: self.date)
        }, "A valid chain cannot substitute another hostname")
        XCTAssertFalse(try MachineTrust.existingConnectionTrust(root, leaf, "localhost") {
            self.evaluateFixture($0, anchor: anchor, at: Date(timeIntervalSince1970: 0))
        }, "An invalid date cannot reuse an otherwise valid chain")
        let other = Data(try fixture("other-namespace").utf8)
        XCTAssertFalse(try MachineTrust.existingConnectionTrust(other, leaf, "localhost") { trust in
            let accepted = self.evaluateFixture(trust, anchor: anchor, at: self.date)
            XCTAssertTrue(accepted, "The leaf remains trusted through the original root")
            return accepted
        }, "Even a trusted leaf must end at the exact captured CA, not a supplied decoy")
        XCTAssertFalse(try MachineTrust.existingConnectionTrust(root, leaf, "localhost") { trust in
            XCTAssertTrue(self.evaluateFixture(trust, anchor: anchor, at: self.date))
            return false
        }, "An exposed chain cannot override a refused effective-trust evaluation")
        for (ca, certificate) in [(Data("not a CA".utf8), leaf), (root, Data("not a leaf".utf8))] {
            XCTAssertThrowsError(try MachineTrust.existingConnectionTrust(ca, certificate, "localhost") { _ in
                XCTFail("Malformed material must be refused before evaluation"); return true
            })
        }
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
        let normalized = rule.merging([MachineTrust.policyNameKey: "sslServer"]) { _, new in new }
        XCTAssertTrue(MachineTrust.exactRule([normalized]))
        XCTAssertFalse(MachineTrust.exactRule([])); XCTAssertFalse(MachineTrust.exactRule([rule, rule]))
        let changes: [[String: Any]] = [[kSecTrustSettingsResult as String: 3],
            [kSecTrustSettingsResult as String: true],
            [MachineTrust.policyNameKey: "sslClient"], [MachineTrust.policyNameKey: 1],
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
        XCTAssertEqual(arguments, ["-B", "-I", "/signed/bootstrap.pyz", "--confirm-pipe", "--repair", "--no-open", "--json",
                                    "--result-file", "/private/owned/new-result.json"])
    }
}

final class BootstrapExchangeTests: XCTestCase {
    private func folder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }
    private func encoded(_ value: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), as: UTF8.self)
    }
    private func result(_ state: String = "installed", ok: Bool = true) throws -> String {
        try encoded(["schemaVersion": 1, "ok": ok, "status": state, "operation": NSNull(), "message": "Synthetic setup result."])
    }
    private func frame(_ result: String) -> String { "{\"schemaVersion\":1,\"event\":\"result\",\"result\":\(result)}" }

    func testRealPipesKeepOneProcessAcrossChannelChoiceAndConfirmation() throws {
        let root = try folder(), file = root.appendingPathComponent("result.json"), pids = root.appendingPathComponent("pids")
        let first = try offeredPlan(), second = try offeredPlan(["token": String(repeating: "b", count: 32), "channel": "preview", "action": "update"])
        let firstChoice = try BootstrapDecision.chooseChannel(.preview).data(for: BootstrapPlan(data: first))
        let secondChoice = try BootstrapDecision.confirm.data(for: BootstrapPlan(data: second))
        let saved = try result()
        let script = """
        printf '%s\\n' "$$" >> "$8"
        printf '%s\\n' "$1"
        IFS= read -r first || exit 90
        [ "$first" = "$2" ] || exit 91
        printf '%s\\n' "$$" >> "$8"
        printf '%s\\n' "$3"
        IFS= read -r second || exit 92
        [ "$second" = "$4" ] || exit 93
        printf '%s\\n' "$5" > "$6"
        printf '%s\\n' "$7"
        """
        var decisions = 0, accountChecks = 0
        let (received, status) = try PackageProcess.exchange("/bin/sh", ["-c", script, "fixture",
            String(decoding: first, as: UTF8.self), String(decoding: firstChoice.dropLast(), as: UTF8.self),
            String(decoding: second, as: UTF8.self), String(decoding: secondChoice.dropLast(), as: UTF8.self),
            saved, file.path, frame(saved), pids.path], log: root.appendingPathComponent("stderr"), timeout: 5) { input, output, deadline, running in
                try OnlineBootstrap.exchange(input: input, output: output, deadline: deadline, running: running, channel: nil,
                    checkAccount: { accountChecks += 1 }, decide: { plan in
                        decisions += 1
                        XCTAssertEqual(plan.channel, decisions == 1 ? .recommended : .preview)
                        return decisions == 1 ? .chooseChannel(.preview) : .confirm
                    })
            }
        XCTAssertEqual(status, 0); XCTAssertEqual(decisions, 2); XCTAssertEqual(accountChecks, 5)
        let witnesses = try String(contentsOf: pids).split(separator: "\n")
        XCTAssertEqual(witnesses.count, 2); XCTAssertEqual(Set(witnesses).count, 1)
        _ = try OnlineBootstrap.confirmedResult(frame: received, file: PackageProcess.readOwned(file, limit: 131_072), status: status)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("stderr")).count, 0)
    }

    func testRealCancellationAndNonconfirmablePlanDrainOriginalResult() throws {
        for cancellation in [true, false] {
            let root = try folder(), file = root.appendingPathComponent("result.json")
            let plan = try offeredPlan(cancellation ? [:] : ["action": NSNull(), "canConfirm": false])
            let saved = try result(cancellation ? "cancelled" : "installed")
            let script = """
            printf '%s\\n' "$1"
            if [ "$5" = 2 ]; then IFS= read -r choice || exit 91; fi
            printf '%s\\n' "$2" > "$3"
            printf '%s\\n' "$4"
            exit "$5"
            """
            var decisions = 0
            let (received, status) = try PackageProcess.exchange("/bin/sh", ["-c", script, "fixture",
                String(decoding: plan, as: UTF8.self), saved, file.path, frame(saved), cancellation ? "2" : "0"],
                log: root.appendingPathComponent("stderr"), timeout: 5) { input, output, deadline, running in
                    try OnlineBootstrap.exchange(input: input, output: output, deadline: deadline, running: running,
                        channel: nil, checkAccount: {}, decide: { _ in decisions += 1; return .cancel })
                }
            XCTAssertEqual(decisions, cancellation ? 1 : 0)
            let value = try OnlineBootstrap.confirmedResult(frame: received, file: Data(contentsOf: file), status: status)
            XCTAssertEqual(value["status"] as? String, cancellation ? "cancelled" : "installed")
        }
    }

    func testUnsolicitedSuccessAndRepeatedOrStalePlansRefuseWithoutAnotherDecision() throws {
        let plan = try offeredPlan(), saved = try result()
        let cases = [frame(saved), String(decoding: plan, as: UTF8.self) + "\n" + String(decoding: plan, as: UTF8.self)]
        for (index, text) in cases.enumerated() {
            let root = try folder(); var decisions = 0
            let script = index == 0 ? "printf '%s\\n' \"$1\"" :
                "printf '%s\\n' \"$1\"; IFS= read -r choice; printf '%s\\n' \"$1\""
            XCTAssertThrowsError(try PackageProcess.exchange("/bin/sh", ["-c", script, "fixture", index == 0 ? text : String(decoding: plan, as: UTF8.self)],
                log: root.appendingPathComponent("stderr"), timeout: 5) { input, output, deadline, running in
                    try OnlineBootstrap.exchange(input: input, output: output, deadline: deadline, running: running,
                        channel: nil, checkAccount: {}, decide: { _ in decisions += 1; return .chooseChannel(.preview) })
                })
            XCTAssertEqual(decisions, index)
        }
    }

    func testAccountChangeBeforeSendingNeverConfirmsAndSavedResultMustAgree() throws {
        let root = try folder(), plan = try offeredPlan(); var checks = 0
        XCTAssertThrowsError(try PackageProcess.exchange("/bin/sh", ["-c", "printf '%s\\n' \"$1\"; IFS= read -r choice", "fixture", String(decoding: plan, as: UTF8.self)],
            log: root.appendingPathComponent("stderr"), timeout: 5) { input, output, deadline, running in
                try OnlineBootstrap.exchange(input: input, output: output, deadline: deadline, running: running,
                    channel: nil, checkAccount: { checks += 1; if checks == 2 { throw PackageFailure.cancelled } }, decide: { _ in .confirm })
            })
        XCTAssertEqual(checks, 2)
        let success = Data(try result().utf8), failure = Data(try result("failed", ok: false).utf8)
        XCTAssertThrowsError(try OnlineBootstrap.confirmedResult(frame: success, file: failure, status: 0))
        XCTAssertThrowsError(try OnlineBootstrap.confirmedResult(frame: success, file: success, status: 1))
        _ = try OnlineBootstrap.confirmedResult(frame: failure, file: failure, status: 1)
    }

    func testBoundedPipeReadsRejectOversizedTruncatedAndSilentResponses() throws {
        for (index, script) in ["printf '{'", "printf '%s' \"$1\"", "IFS= read -r choice"].enumerated() {
            let root = try folder()
            XCTAssertThrowsError(try PackageProcess.exchange("/bin/sh", ["-c", script, "fixture", String(repeating: "a", count: 131_073)],
                log: root.appendingPathComponent("stderr"), timeout: index == 2 ? 0.05 : 5) { input, output, deadline, running in
                    try OnlineBootstrap.exchange(input: input, output: output, deadline: deadline, running: running,
                        channel: nil, checkAccount: {}, decide: { _ in XCTFail("No plan was offered"); return .confirm })
                })
        }
    }

    func testResultOnlyRefusalIsAllowedButExtraOutputAndReportingFailureAreNotSuccess() throws {
        let root = try folder(), failed = try result("failed", ok: false)
        let (received, status) = try PackageProcess.exchange("/bin/sh", ["-c", "printf '%s\\n' \"$1\"; exit 1", "fixture", frame(failed)],
            log: root.appendingPathComponent("early-error"), timeout: 5) { input, output, deadline, running in
                try OnlineBootstrap.exchange(input: input, output: output, deadline: deadline, running: running,
                    channel: nil, checkAccount: {}, decide: { _ in XCTFail("The owner offered no action"); return .confirm })
            }
        _ = try OnlineBootstrap.confirmedResult(frame: received, file: Data(failed.utf8), status: status)
        let plan = try offeredPlan(["action": NSNull(), "canConfirm": false]), installed = try result()
        XCTAssertThrowsError(try PackageProcess.exchange("/bin/sh", ["-c", "printf '%s\\n' \"$1\" \"$2\" \"$2\"", "fixture",
            String(decoding: plan, as: UTF8.self), frame(installed)], log: root.appendingPathComponent("extra-result"), timeout: 5) { input, output, deadline, running in
                try OnlineBootstrap.exchange(input: input, output: output, deadline: deadline, running: running,
                    channel: nil, checkAccount: {}, decide: { _ in XCTFail("The plan cannot be confirmed"); return .confirm })
            })
        var value = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(installed.utf8)) as? [String: Any])
        value["resultFileError"] = ["failurePhase": "result-write"]
        let broken = try JSONSerialization.data(withJSONObject: value)
        XCTAssertThrowsError(try OnlineBootstrap.confirmedResult(frame: broken, file: broken, status: 1))
    }
}
#endif
