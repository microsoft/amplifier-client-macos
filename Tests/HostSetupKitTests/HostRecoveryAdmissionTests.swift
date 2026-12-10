#if os(macOS)
import AppKit
import CryptoKit
import XCTest
import ClientCore
@testable import HostSetupKit

final class HostRecoveryAdmissionTests: XCTestCase {
    private func fixture(launcherName: String = "amplifier") throws -> (URL, URL, Data) {
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("Amplifier-recovery-test-" + UUID().uuidString, isDirectory: true)
        let root = temporary.appendingPathComponent("existing")
        let support = temporary.appendingPathComponent("support")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("bin"), withIntermediateDirectories: true,
                                              attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: temporary) }
        let launcher = root.appendingPathComponent("bin/" + launcherName)
        try Data("original launcher".utf8).write(to: launcher)
        let record = root.appendingPathComponent("consumer-installation.json")
        try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "kind": "packaged-posix-host",
            "phase": "complete", "root": root.path, "launcher": launcher.path]).write(to: record)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: record.path)
        let archive = Data("synthetic selected ZIP".utf8), manifest = Data("synthetic selected manifest".utf8)
        func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
        try archive.write(to: support.appendingPathComponent("host.zip"))
        try manifest.write(to: support.appendingPathComponent("host.manifest.json"))
        let selection: [String: Any] = ["schema_version": 1, "version": "0.137.4", "source": String(repeating: "a", count: 40),
            "target": HostSetupRunner.target, "asset_name": "amplifier-unified-0.137.4-\(HostSetupRunner.target).zip",
            "archive_sha256": digest(archive), "manifest_sha256": digest(manifest)]
        try JSONSerialization.data(withJSONObject: selection).write(to: support.appendingPathComponent("delivery.json"))
        return (root, support, manifest)
    }

    func testNewPayloadRepairsBeforeOldReaderWithoutServiceOrInstall() throws {
        try exerciseRecovery(launcherName: "amplifier")
    }
    func testRecoveryKeepsTheExactRetainedLegacyLauncher() throws {
        try exerciseRecovery(launcherName: "amplifier-unified")
    }
    private func exerciseRecovery(launcherName: String) throws {
        let (root, support, manifest) = try fixture(launcherName: launcherName)
        var calls = [[String]]()
        let outcome = try HostSetupRunner.recover(destination: root, support: support) { executable, args, stage in
            calls.append([executable.path] + args)
            if executable.path == "/usr/bin/ditto" {
                let extracted = URL(fileURLWithPath: args.last!, isDirectory: true)
                try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
                try manifest.write(to: extracted.appendingPathComponent("bundle.json"))
                return (0, Data())
            }
            if calls.count == 2 {
                XCTAssertTrue(executable.path.hasPrefix(stage.path + "/payload/"))
                XCTAssertEqual(args, ["-B", "-I", "-m", "amplifier_web.consumer_recovery", "--installation", root.path])
                return (0, try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "ok": true, "status": "repaired", "root": root.path]))
            }
            XCTAssertEqual(calls.count, 3)
            XCTAssertEqual(executable, root.appendingPathComponent("bin/" + launcherName))
            XCTAssertEqual(args, ["--consumer-setup-observe"])
            let status: [String: Any] = ["schemaVersion": 1, "ok": true, "status": "observed", "root": root.path,
                "home": root.appendingPathComponent("home").path, "launcher": executable.path,
                "service": ["requested": true, "registered": true, "ready": true],
                "network": ["origin": "https://localhost:8941", "caFingerprint": Array(repeating: "AB", count: 32).joined(separator: ":")]]
            return (0, try JSONSerialization.data(withJSONObject: status))
        }
        XCTAssertEqual(calls.count, 3)
        XCTAssertEqual(outcome.result.status, "repaired")
        XCTAssertTrue(outcome.observed); XCTAssertTrue(outcome.ready)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("bin/" + launcherName)), "original launcher")
    }

    func testRefusalStopsBeforeOldObservation() throws {
        let (root, support, manifest) = try fixture()
        var calls = 0
        XCTAssertThrowsError(try HostSetupRunner.recover(destination: root, support: support) { executable, args, _ in
            calls += 1
            if executable.path == "/usr/bin/ditto" {
                let extracted = URL(fileURLWithPath: args.last!, isDirectory: true)
                try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
                try manifest.write(to: extracted.appendingPathComponent("bundle.json"))
                return (0, Data())
            }
            return (1, Data(#"{"schemaVersion":1,"ok":false,"status":"refused","message":"Unexpected modified file"}"#.utf8))
        }) { error in XCTAssertEqual(error.localizedDescription, "Unexpected modified file") }
        XCTAssertEqual(calls, 2)
    }

    func testMissingInstallationDoesNotExtractOrLaunch() throws {
        let (root, support, _) = try fixture()
        try FileManager.default.removeItem(at: root.appendingPathComponent("bin/amplifier"))
        XCTAssertThrowsError(try HostSetupRunner.recover(destination: root, support: support) { _, _, _ in
            XCTFail("An absent installation must not launch a helper")
            return (0, Data())
        })
    }

    func testCompletedRecoveryIsRetainedWhenOldObservationFails() throws {
        let (root, support, manifest) = try fixture()
        var calls = 0
        let outcome = try HostSetupRunner.recover(destination: root, support: support) { executable, args, _ in
            calls += 1
            if executable.path == "/usr/bin/ditto" {
                let extracted = URL(fileURLWithPath: args.last!, isDirectory: true)
                try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
                try manifest.write(to: extracted.appendingPathComponent("bundle.json"))
                return (0, Data())
            }
            if calls == 2 {
                return (0, try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "ok": true, "status": "repaired", "root": root.path]))
            }
            XCTAssertEqual(args, ["--consumer-setup-observe"])
            return (1, Data("Host is unavailable".utf8))
        }
        XCTAssertEqual(calls, 3)
        XCTAssertEqual(outcome.result.status, "repaired")
        XCTAssertFalse(outcome.observed); XCTAssertFalse(outcome.ready)
    }

    func testChangedDownloadNeverExecutesRecovery() throws {
        let (root, support, _) = try fixture()
        try Data("changed".utf8).write(to: support.appendingPathComponent("host.zip"))
        XCTAssertThrowsError(try HostSetupRunner.recover(destination: root, support: support) { _, _, _ in
            XCTFail("An unverified download must not execute")
            return (0, Data())
        })
    }

    @MainActor func testRecoveryWindowNeedsExplicitActionAndHidesSetupAndTrust() async throws {
        _ = NSApplication.shared
        let root = URL(fileURLWithPath: "/private/owned-host")
        let reply = try HostRecoveryResult(data: Data(#"{"schemaVersion":1,"ok":true,"status":"unchanged","root":"/private/owned-host"}"#.utf8), destination: root)
        let called = expectation(description: "explicit repair")
        let controller = HostSetupWindow(browserOnly: true,
            discoverer: { XCTFail("Recovery must never discover or install"); throw HostSetupError.invalidPackage },
            browserTrust: { _, _ in XCTFail("Recovery must never change trust") },
            recovery: { called.fulfill(); return HostSetupRunner.RecoveryOutcome(result: reply, observed: true, ready: true) },
            connect: { _ in })
        let window = try XCTUnwrap(controller.window); defer { window.close() }
        let stack = try XCTUnwrap(window.contentView?.subviews.compactMap { $0 as? NSStackView }.first)
        let buttons = stack.arrangedSubviews.compactMap { $0 as? NSButton }
        let repair = try XCTUnwrap(buttons.first)
        XCTAssertEqual(repair.title, "Repair Amplifier"); XCTAssertEqual(repair.keyEquivalent, "")
        XCTAssertEqual(buttons.filter { !$0.isHidden }.count, 1)
        repair.performClick(nil)
        await fulfillment(of: [called], timeout: 2)
        let deadline = Date().addingTimeInterval(2)
        while repair.title != "Done" && Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(repair.title, "Done")
        XCTAssertTrue(buttons.last!.isHidden)
    }
}
#endif
