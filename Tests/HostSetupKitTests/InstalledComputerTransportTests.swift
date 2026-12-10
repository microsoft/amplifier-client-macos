#if os(macOS)
import Foundation
import XCTest
import ClientCore
@testable import HostSetupKit

final class InstalledComputerTransportTests: XCTestCase {
    private func fixture() throws -> (URL, InstalledAppHandoff) {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("Amplifier-computer-transport-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("bin"),
            withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let launcher = root.appendingPathComponent("bin/amplifier")
        try Data("#!/bin/sh\nexit 99\n".utf8).write(to: launcher)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
        let record = root.appendingPathComponent("consumer-installation.json")
        try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "kind": "packaged-posix-host",
            "phase": "complete", "root": root.path, "launcher": launcher.path]).write(to: record)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: record.path)
        let installation = try ManagedLocalInstallation(root: root.path, home: root.appendingPathComponent("data").path,
                                                       origin: "https://localhost:8941")
        let operation = try JSONDecoder().decode(HostSetupOperation.self, from: JSONSerialization.data(withJSONObject:
            ["id": String(repeating: "a", count: 32), "root": root.path]))
        let handoff = try InstalledAppHandoff(installation, computerSetup:
            InstalledComputerSetup(operation: operation, enabled: true))
        let file = root.appendingPathComponent("installed-computer.json")
        try handoff.saveFreshChoice(at: file)
        return (file, try handoff.admitComputerSetup(at: file).handoff)
    }
    private func snapshot(_ installation: ManagedLocalInstallation, ready: Bool = true,
                          registered: Bool = true) throws -> InstalledHostSnapshot {
        let root = URL(fileURLWithPath: installation.root)
        return try InstalledHostSnapshot(data: JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1, "ok": ready && registered, "status": "current", "root": installation.root,
            "home": installation.home, "launcher": root.appendingPathComponent("bin/amplifier").path,
            "service": ["requested": ready, "registered": registered, "ready": ready,
                        "health": ["ok": ready, "service": ready ? "running" : "stopped"]],
            "network": ["origin": installation.origin, "caFingerprint": Array(repeating: "AA", count: 32).joined(separator: ":")]
        ]), root: root)
    }
    private func response(_ handoff: InstalledAppHandoff, status: String = "completed", ready: Bool = true,
                          changes: [String: Any] = [:]) throws -> Data {
        let installation = handoff.installation
        let object: [String: Any] = ["schemaVersion": 1, "action": "local-computer",
            "requestId": handoff.computerSetup!.requestId,
            "installation": ["root": installation.root, "home": installation.home, "origin": installation.origin],
            "status": status, "ready": ready, "message": "Check this Mac in Computers."]
        return try JSONSerialization.data(withJSONObject: object.merging(changes) { _, new in new })
    }

    func testInstalledLauncherReceivesOnlyPrivateClosedRequestAndTemporaryInputIsRemoved() throws {
        let (file, handoff) = try fixture()
        for mode in [InstalledComputerSetup.Mode.connect, .observe] {
            var observations = 0, executions = 0
            var temporary: URL?
            let result = try HostSetupRunner.computerSetup(handoff, mode: mode, observe: { root in
                observations += 1
                XCTAssertEqual(root.path, handoff.installation.root)
                return try self.snapshot(handoff.installation)
            }, execute: { launcher, arguments, directory, timeout in
                executions += 1; temporary = directory
                XCTAssertEqual(launcher.path, handoff.installation.root + "/bin/amplifier")
                XCTAssertEqual(arguments.count, 2)
                XCTAssertEqual(arguments[0], "--consumer-computer-setup")
                XCTAssertEqual(timeout, mode == .connect ? 45 : 30)
                let request = URL(fileURLWithPath: arguments[1])
                XCTAssertEqual(request.deletingLastPathComponent().path, directory.path)
                XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: request.path)[.posixPermissions] as? Int, 0o600)
                XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int, 0o700)
                let value = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: request)) as? [String: Any])
                XCTAssertEqual(Set(value.keys), ["schemaVersion", "action", "operation", "home", "origin", "requestId", "mode"])
                XCTAssertEqual(value["mode"] as? String, mode.rawValue)
                XCTAssertEqual(value["requestId"] as? String, handoff.computerSetup!.requestId)
                XCTAssertEqual(try InstalledAppHandoff.pending(at: file), handoff)
                return (0, try self.response(handoff, status: "unknown", ready: true))
            })
            XCTAssertEqual(observations, 2); XCTAssertEqual(executions, 1)
            XCTAssertEqual(result.status, .unknown); XCTAssertTrue(result.ready)
            XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(temporary).path))
            XCTAssertEqual(try InstalledAppHandoff.pending(at: file), handoff)
        }
    }

    func testStoppedOrChangedInstallationRefusesBeforeTransportWithoutStarting() throws {
        let (file, handoff) = try fixture()
        let changed = try ManagedLocalInstallation(root: handoff.installation.root, home: "/another/data",
                                                  origin: handoff.installation.origin)
        let observations = [try snapshot(handoff.installation, ready: false),
                            try snapshot(handoff.installation, registered: false), try snapshot(changed)]
        for observed in observations {
            XCTAssertThrowsError(try HostSetupRunner.computerSetup(handoff, mode: .connect,
                observe: { _ in observed }, execute: { _, _, _, _ in XCTFail("Must not run or start"); return (99, Data()) }))
            XCTAssertEqual(try InstalledAppHandoff.pending(at: file), handoff)
            XCTAssertEqual(try handoff.admitComputerSetup(at: file).mode, .observe)
        }
    }

    func testUncertainTransportOrChangedReplyKeepsSubmittedCorrelationAndCleansPrivateInput() throws {
        let (file, handoff) = try fixture()
        for failure in ["timeout", "exit", "malformed", "request", "after-stopped", "after-changed"] {
            var observed = 0
            var temporary: URL?
            XCTAssertThrowsError(try HostSetupRunner.computerSetup(handoff, mode: .connect, observe: { _ in
                observed += 1
                if observed == 2 && failure == "after-stopped" { return try self.snapshot(handoff.installation, ready: false) }
                if observed == 2 && failure == "after-changed" {
                    return try self.snapshot(ManagedLocalInstallation(root: handoff.installation.root,
                        home: "/another/data", origin: handoff.installation.origin))
                }
                return try self.snapshot(handoff.installation)
            }, execute: { _, _, directory, _ in
                temporary = directory
                if failure == "timeout" { throw HostSetupError.incomplete("Synthetic unconfirmed transport") }
                if failure == "exit" { return (1, Data()) }
                if failure == "malformed" { return (0, Data("{".utf8)) }
                return (0, try self.response(handoff, changes: failure == "request" ? ["requestId": UUID().uuidString.lowercased()] : [:]))
            }), failure)
            XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(temporary).path), failure)
            XCTAssertEqual(try InstalledAppHandoff.pending(at: file), handoff, failure)
            XCTAssertEqual(try handoff.admitComputerSetup(at: file).mode, .observe, failure)
        }
    }
}
#endif
