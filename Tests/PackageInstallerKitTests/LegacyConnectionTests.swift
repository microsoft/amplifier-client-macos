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
            ["setupKind": "fresh"], ["setupOperation": ["id": String(repeating: "a", count: 32), "root": "/example"]],
            ["installation": ["root": "/example", "home": "/example/home", "origin": "https://localhost:8941"]],
            ["trust": ["schemaVersion": 1, "installationID": String(repeating: "a", count: 32),
                "root": "/example", "home": "/example/home", "origin": "https://localhost:8941",
                "caSHA256": String(repeating: "a", count: 64), "caPEM": "fixture", "leafPEM": "fixture"]]]
        for change in changes {
            let data = try JSONSerialization.data(withJSONObject: value.merging(change) { _, new in new })
            XCTAssertThrowsError(try JSONDecoder().decode(UserInstallReport.self, from: data).validate(for: account))
        }
    }

    private func installed(kind: String? = "consumer", fingerprint: String? = nil, stopped: Bool = false,
                           launcherName: String = "amplifier-unified") throws -> HostSetupResult {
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
        var value: [String: Any] = ["schemaVersion": 1, "ok": true, "status": stopped ? "installed" : "ready", "root": root.path,
            "home": home.path, "launcher": root.appendingPathComponent("bin/" + launcherName).path,
            "operation": ["id": String(repeating: "d", count: 32), "root": root.path],
            "service": ["requested": !stopped, "registered": true, "ready": !stopped],
            "network": ["origin": "https://localhost:8941", "caFingerprint": fingerprint ?? digest,
                        "caCertificate": tls.appendingPathComponent("ca.crt").path]]
        if let kind { value["kind"] = kind }
        return try HostSetupResult(data: JSONSerialization.data(withJSONObject: value), destination: root)
    }
    private func report(_ result: HostSetupResult, trusted: Bool = false) throws -> UserInstallReport {
        try OnlineBootstrap.connectionReport(result,
            account: IntendedAccount(uid: 501, gid: 20, name: "person", home: "/Users/person"),
            existingConnectionTrust: { _, _, _ in false },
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
    private func observed(_ result: HostSetupResult, stopped: Bool = false) throws -> InstalledHostSnapshot {
        let root = URL(fileURLWithPath: try XCTUnwrap(result.root)), home = try XCTUnwrap(result.home)
        return try InstalledHostSnapshot(data: JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1, "ok": !stopped, "status": "current", "root": root.path, "home": home,
            "launcher": root.appendingPathComponent("bin/amplifier-unified").path,
            "service": ["registered": true, "ready": !stopped, "requested": !stopped,
                        "health": ["ok": !stopped, "service": stopped ? "stopped" : "running"]],
            "network": ["origin": "https://localhost:8941", "caCertificate": result.network!.caCertificate!,
                        "caFingerprint": result.network!.caFingerprint!]
        ]), root: root)
    }
    func testSameAccountRepairWitnessRequiresObservedOwnerAndExistingTrust() throws {
        let result = try installed(), snapshot = try observed(result)
        let expected = try OnlineBootstrap.repairWitness(for: snapshot.installation, observed: snapshot,
            existingConnectionTrust: { _, _, hostname in XCTAssertEqual(hostname, "localhost"); return true })
        XCTAssertEqual(expected.installation, snapshot.installation)
        XCTAssertEqual(try RepairWitness(data: Data(expected.argument().utf8)), expected)
        XCTAssertEqual(try OnlineBootstrap.repairWitness(for: snapshot.installation, observed: observed(result, stopped: true),
            existingConnectionTrust: { _, _, _ in true }), expected, "Stopped setup keeps the same connection, not a new Start decision")
        XCTAssertThrowsError(try OnlineBootstrap.repairWitness(for: snapshot.installation, observed: snapshot,
            existingConnectionTrust: { _, _, _ in false }))
        for altered in [
            try ManagedLocalInstallation(root: "/another/root", home: snapshot.installation.home, origin: snapshot.installation.origin),
            try ManagedLocalInstallation(root: snapshot.installation.root, home: "/another/home", origin: snapshot.installation.origin),
            try ManagedLocalInstallation(root: snapshot.installation.root, home: snapshot.installation.home, origin: "https://localhost:8942")
        ] {
            XCTAssertThrowsError(try OnlineBootstrap.repairWitness(for: altered, observed: snapshot,
                existingConnectionTrust: { _, _, _ in XCTFail("A different target must be refused before trust checking"); return true }))
        }
        let leaf = URL(fileURLWithPath: snapshot.installation.home).appendingPathComponent("config/tls/leaf.crt")
        var bytes = try Data(contentsOf: leaf); bytes.append(10); try bytes.write(to: leaf)
        let changed = try OnlineBootstrap.repairWitness(for: snapshot.installation, observed: snapshot,
            existingConnectionTrust: { _, _, _ in true })
        XCTAssertNotEqual(changed, expected, "Even still-trusted changed leaf material cannot satisfy the captured witness")
        XCTAssertEqual(changed.caSHA256, expected.caSHA256)
        XCTAssertNotEqual(changed.leafSHA256, expected.leafSHA256)
        let args = OnlineBootstrap.bootstrapArguments(bootstrap: URL(fileURLWithPath: "/signed/bootstrap.pyz"),
            result: URL(fileURLWithPath: "/private/result.json"), channel: nil, existing: expected)
        XCTAssertTrue(args.contains("--repair")); XCTAssertTrue(args.contains("--adopt-existing"))
        XCTAssertEqual(Array(args.suffix(5)), ["--adopt-existing", "--existing-home", snapshot.installation.home, "--destination", snapshot.installation.root])
        XCTAssertFalse(args.contains("--yes")); XCTAssertFalse(args.contains("--channel"))
    }
    func testRepairCompletionRechecksExistingConnectionWithoutRequestingBroaderBrowserTrust() throws {
        for stopped in [false, true] {
            let result = try installed(stopped: stopped), snapshot = try observed(result, stopped: stopped)
            let expected = try OnlineBootstrap.repairWitness(for: snapshot.installation, observed: snapshot,
                existingConnectionTrust: { ca, leaf, hostname in
                    XCTAssertEqual(ca, try Data(contentsOf: URL(fileURLWithPath: result.network!.caCertificate!)))
                    XCTAssertEqual(leaf, try Data(contentsOf: URL(fileURLWithPath: snapshot.installation.home)
                        .appendingPathComponent("config/tls/leaf.crt")))
                    XCTAssertEqual(hostname, "localhost"); return true
                })
            let account = try IntendedAccount(uid: 501, gid: 20, name: "person", home: "/Users/person")
            var rechecks = 0
            let report = try OnlineBootstrap.connectionReport(result, account: account, existing: expected,
                verify: { witness in rechecks += 1; XCTAssertEqual(witness, expected) },
                existingBrowserTrust: { _, _, _ in
                    XCTFail("Same-connection Repair must not require a broader browser rule or import"); return false
                })
            XCTAssertEqual(rechecks, 1); XCTAssertTrue(report.ok); XCTAssertTrue(report.canOpen)
            XCTAssertEqual(report.ready, !stopped); XCTAssertEqual(report.stopped, stopped)
            XCTAssertNil(report.trust); XCTAssertEqual(report.installation, snapshot.installation)
            XCTAssertFalse(report.canOfferComputerSetup)
            XCTAssertThrowsError(try OnlineBootstrap.connectionReport(result, account: account, existing: expected,
                verify: { _ in throw OnlineBootstrap.repairUnavailable }))
            let changedFingerprint = RepairWitness(installation: expected.installation,
                caFingerprint: Array(repeating: "00", count: 32).joined(separator: ":"),
                caSHA256: expected.caSHA256, leafSHA256: expected.leafSHA256)
            let changedInstallation = RepairWitness(installation: try ManagedLocalInstallation(
                root: expected.installation.root, home: expected.installation.home, origin: "https://localhost:8942"),
                caFingerprint: expected.caFingerprint, caSHA256: expected.caSHA256, leafSHA256: expected.leafSHA256)
            for changed in [changedFingerprint, changedInstallation] {
                XCTAssertThrowsError(try OnlineBootstrap.connectionReport(result, account: account, existing: changed,
                    verify: { _ in XCTFail("A changed result binding must be refused before rechecking") }))
            }
        }
    }
    func testRepairRequestRefusesExtraAuthorityOrMalformedIdentity() throws {
        let result = try installed(), snapshot = try observed(result)
        let expected = try OnlineBootstrap.repairWitness(for: snapshot.installation, observed: snapshot,
            existingConnectionTrust: { _, _, _ in true })
        let original = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(expected.argument().utf8)) as? [String: Any])
        let changes: [[String: Any]] = [["schemaVersion": true], ["schemaVersion": 2], ["channel": "experimental"],
                                      ["resources": "/other"], ["caSHA256": "short"], ["leafSHA256": NSNull()],
                                      ["caSHA256": expected.caSHA256 + "\n"], ["caFingerprint": expected.caFingerprint + "\n"]]
        for change in changes {
            XCTAssertThrowsError(try RepairWitness(data: JSONSerialization.data(withJSONObject: original.merging(change) { _, new in new })))
        }
        var changed = original
        var target = try XCTUnwrap(original["installation"] as? [String: Any]); target["command"] = "install"
        changed["installation"] = target
        XCTAssertThrowsError(try RepairWitness(data: JSONSerialization.data(withJSONObject: changed)))
        XCTAssertThrowsError(try RepairWitness(data: Data(repeating: 32, count: 16_385)))
        XCTAssertThrowsError(try OnlineBootstrap.repairResources(bundle: URL(fileURLWithPath: "/other/Amplifier Installer.app")))
    }
    func testRepairBundleAdmitsExactFoundationExecutableButRefusesOtherURIs() throws {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("Amplifier-repair-bundle-" + UUID().uuidString, isDirectory: true)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        let app = folder.appendingPathComponent("Amplifier Installer.app", isDirectory: true)
        let macOS = app.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        let binary = macOS.appendingPathComponent("AmplifierPackageInstaller", isDirectory: false)
        try Data("synthetic executable, never launched".utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        let metadata = ["CFBundleIdentifier": "com.microsoft.amplifier.online-installer",
                        "CFBundleExecutable": "AmplifierPackageInstaller", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: metadata, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        let helper = try XCTUnwrap(Bundle(url: app)), resolved = try XCTUnwrap(helper.executableURL)
        // Use actual Bundle resolution, including its URL representation, not
        // a mocked equality result. The caller separately verifies root ownership.
        XCTAssertEqual(resolved.absoluteString, binary.absoluteString)
        for expected in [binary, try XCTUnwrap(URL(string: binary.absoluteString)),
                         try XCTUnwrap(URL(string: "AmplifierPackageInstaller", relativeTo: macOS))] {
            try OnlineBootstrap.validateRepairBundle(helper, executable: expected)
        }
        for changed in [binary.deletingLastPathComponent().appendingPathComponent("Other"),
                        try XCTUnwrap(URL(string: binary.absoluteString + "?query")),
                        try XCTUnwrap(URL(string: binary.absoluteString + "#fragment")),
                        try XCTUnwrap(URL(string: binary.absoluteString.replacingOccurrences(of: "file:///", with: "file://localhost/"))),
                        try XCTUnwrap(URL(string: "https://example.invalid/AmplifierPackageInstaller"))] {
            XCTAssertThrowsError(try OnlineBootstrap.validateRepairBundle(helper, executable: changed))
        }
        XCTAssertThrowsError(try OnlineBootstrap.validateRepairBundle(Bundle.module, executable: binary))
    }
    func testRepairChecksCapturedIdentityAfterEachConfirmNotOnCancelOrChannelChoice() throws {
        let result = try installed(), snapshot = try observed(result)
        let witness = try OnlineBootstrap.repairWitness(for: snapshot.installation, observed: snapshot,
            existingConnectionTrust: { _, _, _ in true })
        let plan = try BootstrapPlan(data: JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "event": "plan", "token": String(repeating: "a", count: 32),
            "action": "repair", "channel": "recommended", "version": "1.2.3", "installedVersion": "1.2.3",
            "canConfirm": true, "requiresPrivateFolder": false, "message": "Repair Amplifier."]))
        var calls: [String] = []
        let choice = try OnlineBootstrap.repairDecision(plan, existing: witness,
            decide: { _ in calls.append("confirmed"); return .confirm }, verify: { received in
                XCTAssertEqual(received, witness); calls.append("verified")
            })
        XCTAssertEqual(choice, .confirm); XCTAssertEqual(calls, ["confirmed", "verified"])
        XCTAssertThrowsError(try OnlineBootstrap.repairDecision(plan, existing: witness, decide: { _ in .confirm },
            verify: { _ in throw OnlineBootstrap.repairUnavailable }))
        for choice in [BootstrapDecision.cancel, .chooseChannel(.preview)] {
            XCTAssertEqual(try OnlineBootstrap.repairDecision(plan, existing: witness, decide: { _ in choice },
                verify: { _ in XCTFail("Non-effect decision must not perform Repair") }), choice)
        }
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
        for name in ["amplifier", "amplifier-unified"] {
            let installedResult = try installed(launcherName: name)
            let value = try report(installedResult, trusted: true)
            XCTAssertTrue(value.ok); XCTAssertTrue(value.ready)
            XCTAssertFalse(value.stopped); XCTAssertTrue(value.canOpen)
            XCTAssertNil(value.trust); XCTAssertNotNil(value.launcher)
            XCTAssertEqual(value.installation?.origin, "https://localhost:8941")
            XCTAssertEqual(value.launcher, installedResult.launcher)
        }
    }
    func testPackageRetainedResultReusesExactSystemConnectionWithoutBrowserRuleOrImport() throws {
        let account = try IntendedAccount(uid: 501, gid: 20, name: "person", home: "/Users/person")
        for kind in ["consumer", "script"] {
            let result = try installed(kind: kind), home = try XCTUnwrap(result.homeDirectory)
            let ca = try Data(contentsOf: home.appendingPathComponent("config/tls/ca.crt"))
            let leaf = try Data(contentsOf: home.appendingPathComponent("config/tls/leaf.crt"))
            var checks = 0
            let value = try OnlineBootstrap.connectionReport(result, account: account,
                existingConnectionTrust: { observedCA, observedLeaf, hostname in
                    checks += 1
                    XCTAssertEqual(observedCA, ca); XCTAssertEqual(observedLeaf, leaf)
                    XCTAssertEqual(hostname, "localhost")
                    return true
                }, existingBrowserTrust: { _, _, _ in
                    XCTFail("A retained trusted connection must not require a broader browser rule")
                    return false
                })
            XCTAssertEqual(checks, 1); XCTAssertTrue(value.ok); XCTAssertTrue(value.ready)
            XCTAssertFalse(value.stopped); XCTAssertTrue(value.canOpen); XCTAssertNil(value.trust)
            XCTAssertEqual(value.setupKind, kind); XCTAssertEqual(value.setupOperation, result.operation)
            XCTAssertEqual(value.installation?.root, result.root)
            XCTAssertEqual(value.installation?.home, result.home)
            XCTAssertEqual(value.installation?.origin, result.network?.origin)
            XCTAssertEqual(value.launcher, result.launcher)
            let decoded = try JSONDecoder().decode(UserInstallReport.self, from: JSONEncoder().encode(value))
            try decoded.validate(for: account)
            XCTAssertNil(decoded.trust, "The package parent receives its ordinary report without a trust request")
            XCTAssertFalse(FileManager.default.fileExists(atPath: try identity(result).path))
        }
    }
    func testPackageRetainedTrustFailureKeepsExistingRecoveryAndDoesNotHideErrors() throws {
        let account = try IntendedAccount(uid: 501, gid: 20, name: "person", home: "/Users/person")
        for kind in ["consumer", "script"] {
            let result = try installed(kind: kind)
            var checks: [String] = []
            let value = try OnlineBootstrap.connectionReport(result, account: account,
                existingConnectionTrust: { _, _, _ in checks.append("effective"); return false },
                existingBrowserTrust: { _, _, _ in checks.append("browser"); return false })
            XCTAssertEqual(checks, ["effective", "browser"])
            XCTAssertTrue(value.ok); XCTAssertFalse(value.ready); XCTAssertFalse(value.canOpen)
            XCTAssertNil(value.trust); XCTAssertEqual(value.message, HostSetupError.existingBrowserSetup.localizedDescription)
            XCTAssertThrowsError(try OnlineBootstrap.connectionReport(result, account: account,
                existingConnectionTrust: { _, _, _ in throw OnlineBootstrap.repairUnavailable },
                existingBrowserTrust: { _, _, _ in XCTFail("An effective-trust error must remain a refusal"); return true }))
        }
    }
    func testPackageFreshResultNeverUsesRetainedConnectionTrust() throws {
        let result = try installed(kind: "fresh")
        try validIdentity.write(to: identity(result))
        let value = try OnlineBootstrap.connectionReport(result,
            account: IntendedAccount(uid: 501, gid: 20, name: "person", home: "/Users/person"),
            existingConnectionTrust: { _, _, _ in XCTFail("Fresh setup must retain its browser-wide trust boundary"); return true },
            existingBrowserTrust: { _, _, _ in false })
        XCTAssertTrue(value.ready); XCTAssertNotNil(value.trust)
        XCTAssertEqual(value.setupKind, "fresh"); XCTAssertTrue(value.canOfferComputerSetup)
    }
    func testPackageRetainedResultRejectsMismatchedFingerprintOrMissingOperationBeforeTrust() throws {
        let account = try IntendedAccount(uid: 501, gid: 20, name: "person", home: "/Users/person")
        for kind in ["consumer", "script"] {
            let mismatch = try installed(kind: kind, fingerprint: Array(repeating: "00", count: 32).joined(separator: ":"))
            XCTAssertThrowsError(try OnlineBootstrap.connectionReport(mismatch, account: account,
                existingConnectionTrust: { _, _, _ in XCTFail("Mismatched CA binding must be refused first"); return true },
                existingBrowserTrust: { _, _, _ in XCTFail("Mismatched CA binding must not reach browser trust"); return true }))
            let result = try installed(kind: kind), root = URL(fileURLWithPath: try XCTUnwrap(result.root))
            let missing = try HostSetupResult(data: JSONSerialization.data(withJSONObject: [
                "schemaVersion": 1, "ok": true, "status": "ready", "kind": kind, "root": root.path,
                "home": result.home!, "launcher": result.launcher!,
                "service": ["requested": true, "registered": true, "ready": true],
                "network": ["origin": result.network!.origin, "caFingerprint": result.network!.caFingerprint!,
                            "caCertificate": result.network!.caCertificate!]
            ]), destination: root)
            XCTAssertThrowsError(try OnlineBootstrap.connectionReport(missing, account: account,
                existingConnectionTrust: { _, _, _ in XCTFail("Retained reuse needs a completed original operation"); return true },
                existingBrowserTrust: { _, _, _ in XCTFail("Missing operation is not fresh setup"); return true }))
        }
    }
    func testPackageRetainedConnectionDoesNotBypassPrivateCertificateReads() throws {
        let account = try IntendedAccount(uid: 501, gid: 20, name: "person", home: "/Users/person")
        for name in ["ca", "leaf"] {
            for unsafe in ["symlink", "writable"] {
                let result = try installed(), tls = try XCTUnwrap(result.homeDirectory).appendingPathComponent("config/tls")
                let path = tls.appendingPathComponent(name + ".crt")
                if unsafe == "symlink" {
                    let other = tls.appendingPathComponent("other.crt")
                    try FileManager.default.moveItem(at: path, to: other)
                    try FileManager.default.createSymbolicLink(at: path, withDestinationURL: other)
                } else {
                    try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: path.path)
                }
                XCTAssertThrowsError(try OnlineBootstrap.connectionReport(result, account: account,
                    existingConnectionTrust: { _, _, _ in XCTFail("Unsafe private certificate must be refused first"); return true },
                    existingBrowserTrust: { _, _, _ in XCTFail("Unsafe private certificate must not reach browser trust"); return true }), "\(name): \(unsafe)")
            }
        }
    }
    func testPackageStoppedRetainedResultKeepsStoppedStateWithoutTrustOrStart() throws {
        let account = try IntendedAccount(uid: 501, gid: 20, name: "person", home: "/Users/person")
        for kind in ["consumer", "script"] {
            let result = try installed(kind: kind, stopped: true)
            let value = try OnlineBootstrap.connectionReport(result, account: account,
                existingConnectionTrust: { _, _, _ in XCTFail("Stopped completion must not claim ready trust"); return true },
                existingBrowserTrust: { _, _, _ in XCTFail("Stopped completion must not request browser trust"); return true })
            XCTAssertTrue(value.ok); XCTAssertFalse(value.ready); XCTAssertTrue(value.stopped)
            XCTAssertTrue(value.canOpen); XCTAssertNil(value.trust); XCTAssertNil(value.launcher)
            XCTAssertEqual(value.setupOperation, result.operation)
            XCTAssertEqual(value.installation?.home, result.home)
        }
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
        XCTAssertEqual(value.setupKind, "fresh")
        XCTAssertEqual(value.setupOperation, result.operation)
        XCTAssertTrue(value.canOfferComputerSetup)
    }
    func testComputerSetupOfferRequiresActualFreshResultAndExactOperation() throws {
        let account = try IntendedAccount(uid: 501, gid: 20, name: "person", home: "/Users/person")
        let retainedKinds: [String?] = ["consumer", "script", nil]
        for kind in retainedKinds {
            let result = try installed(kind: kind)
            let value = try report(result, trusted: true)
            XCTAssertEqual(value.setupKind, kind)
            XCTAssertEqual(value.setupOperation, result.operation)
            XCTAssertTrue(value.canOpen)
            XCTAssertFalse(value.canOfferComputerSetup, "An absent repair flag does not mean a fresh installation")
            try value.validate(for: account)
        }
        let fresh = try installed(kind: "fresh")
        try validIdentity.write(to: identity(fresh))
        let original = try report(fresh)
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
        let changes: [[String: Any]] = [
            ["setupKind": "blocked"], ["setupKind": "unknown"], ["setupOperation": NSNull()],
            ["setupOperation": ["id": String(repeating: "a", count: 32), "root": "/another/install"]],
            ["setupOperation": ["id": String(repeating: "a", count: 32) + "\n", "root": fresh.root!]]
        ]
        for change in changes {
            let data = try JSONSerialization.data(withJSONObject: encoded.merging(change) { _, new in new })
            XCTAssertThrowsError(try JSONDecoder().decode(UserInstallReport.self, from: data).validate(for: account))
        }
        // A stopped installation may save a choice without starting or claiming readiness.
        var stopped = encoded
        stopped["ready"] = false; stopped["stopped"] = true; stopped["trust"] = NSNull()
        let value = try JSONDecoder().decode(UserInstallReport.self,
            from: JSONSerialization.data(withJSONObject: stopped))
        try value.validate(for: account)
        XCTAssertFalse(value.ready); XCTAssertTrue(value.stopped); XCTAssertTrue(value.canOfferComputerSetup)
    }
}
#endif
