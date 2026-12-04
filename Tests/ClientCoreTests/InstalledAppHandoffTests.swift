#if os(macOS)
import Foundation
import XCTest
@testable import ClientCore

final class InstalledAppHandoffTests: XCTestCase {
    private func input() throws -> (URL, InstalledAppHandoff) {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("Amplifier-handoff-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return (root.appendingPathComponent("installed-computer.json"),
                InstalledAppHandoff(try ManagedLocalInstallation(root: "/example/install", home: "/example/data",
                    origin: "https://localhost:8941")))
    }
    func testPrivatePendingHandoffSurvivesUntilRegistryCommitAndIsIdempotent() throws {
        let (file, input) = try input()
        XCTAssertNil(try InstalledAppHandoff.pending(at: file))
        try input.save(to: file)
        XCTAssertEqual(try InstalledAppHandoff.pending(at: file), input)
        try input.save(to: file)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
        var registry = ServiceRegistry()
        let first = try registry.adoptInstalled(input.installation)
        let reloaded = try ServiceRegistry.load(data: JSONEncoder().encode(registry), legacyAddress: nil, legacyPaused: false)
        var repeated = reloaded
        XCTAssertEqual(try repeated.adoptInstalled(input.installation), first)
        XCTAssertEqual(repeated.services.count, 1)
        try input.removeAfterRegistration(at: file)
        XCTAssertNil(try InstalledAppHandoff.pending(at: file))
        try input.removeAfterRegistration(at: file)
    }
    func testSetupCannotReplaceAnotherPendingInstallationOrDeleteChangedInput() throws {
        let (file, input) = try input()
        try input.save(to: file)
        let other = InstalledAppHandoff(try ManagedLocalInstallation(root: "/example/other", home: "/example/data",
            origin: "https://localhost:8941"))
        XCTAssertThrowsError(try other.save(to: file))
        XCTAssertThrowsError(try other.removeAfterRegistration(at: file))
        XCTAssertEqual(try InstalledAppHandoff.pending(at: file), input)
    }
    func testPendingInputRefusesAliasesPermissionsMalformedAndUnknownSchema() throws {
        for kind in ["symlink", "hardlink", "writable", "directory", "malformed", "schema"] {
            let (file, input) = try input()
            try input.save(to: file)
            switch kind {
            case "symlink":
                let original = file.appendingPathExtension("original")
                try FileManager.default.moveItem(at: file, to: original)
                try FileManager.default.createSymbolicLink(at: file, withDestinationURL: original)
            case "hardlink": try FileManager.default.linkItem(at: file, to: file.appendingPathExtension("alias"))
            case "writable": try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: file.path)
            case "directory": try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.deletingLastPathComponent().path)
            case "malformed": try Data("{".utf8).write(to: file)
            default:
                var value = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
                value["schemaVersion"] = 2
                try JSONSerialization.data(withJSONObject: value).write(to: file)
            }
            XCTAssertThrowsError(try InstalledAppHandoff.pending(at: file), kind)
            XCTAssertThrowsError(try input.save(to: file), kind)
            XCTAssertThrowsError(try input.removeAfterRegistration(at: file), kind)
        }
    }
    func testSetupPreservesExistingChoicesAndCannotRetargetManagedOwner() throws {
        let (_, input) = try input()
        var registry = ServiceRegistry()
        var local = try registry.register(address: input.installation.origin, name: "My workspace", reapproved: false)
        local.paused = true; local.workspaceHostIdentity = "existing-host"
        local.workspaceProfileID = UUID().uuidString
        registry.replace(local)
        let remote = try registry.registerWorkspace(address: "https://computer.example", name: "Remote")
        registry.preferredID = remote.id
        let saved = try registry.adoptInstalled(input.installation)
        XCTAssertEqual(saved.id, local.id); XCTAssertEqual(saved.name, "My workspace")
        XCTAssertTrue(saved.paused); XCTAssertEqual(saved.workspaceOnly, local.workspaceOnly)
        XCTAssertEqual(saved.workspaceProfileID, local.workspaceProfileID)
        XCTAssertEqual(saved.workspaceHostIdentity, local.workspaceHostIdentity)
        XCTAssertEqual(registry.preferredID, remote.id)
        XCTAssertThrowsError(try registry.adoptInstalled(ManagedLocalInstallation(root: "/other/install",
            home: "/example/data", origin: input.installation.origin)))
        XCTAssertThrowsError(try registry.adoptInstalled(ManagedLocalInstallation(root: input.installation.root,
            home: "/example/data", origin: "https://localhost:8942")))
    }
    func testRemovalSelectionPersistsForPassiveReopenAndCannotBeRetargetedOrConsumedByRegistration() throws {
        let (file, input) = try input()
        let identity = String(repeating: "b", count: 64)
        let pending = try input.saveRemovalSelection(identity, at: file)
        XCTAssertEqual(try InstalledAppHandoff.pending(at: file), pending)
        let request = try XCTUnwrap(JSONSerialization.jsonObject(with: pending.removalRequest()) as? [String: Any])
        XCTAssertEqual(Set(request.keys), ["schemaVersion", "action", "root", "plan"])
        XCTAssertEqual(request["action"] as? String, "remove-observe")
        XCTAssertEqual(request["root"] as? String, input.installation.root)
        XCTAssertEqual((request["plan"] as? [String: Any])?["identity"] as? String, identity)
        try pending.removeAfterRegistration(at: file)
        try input.save(to: file)
        XCTAssertEqual(try InstalledAppHandoff.pending(at: file), pending)
        XCTAssertEqual(try input.saveRemovalSelection(identity, at: file), pending)
        XCTAssertThrowsError(try input.saveRemovalSelection(String(repeating: "c", count: 64), at: file))
        XCTAssertThrowsError(try input.saveRemovalSelection("bad", at: file))
        let other = InstalledAppHandoff(try ManagedLocalInstallation(root: "/another/root", home: input.installation.home,
                                                                   origin: input.installation.origin))
        XCTAssertThrowsError(try other.saveRemovalSelection(identity, at: file))
    }
    func testRemovalPreservesComputerSetupChoiceWithoutGrantingConnectOrFreshChoiceReplacement() throws {
        let (file, input) = try input()
        let setup = InstalledComputerSetup(operation: HostSetupOperation(id: String(repeating: "a", count: 32),
            root: input.installation.root), enabled: true)
        let original = try InstalledAppHandoff(input.installation, computerSetup: setup)
        try original.save(to: file)
        let pending = try input.saveRemovalSelection(String(repeating: "b", count: 64), at: file)
        XCTAssertEqual(pending.computerSetup, original.computerSetup)
        XCTAssertThrowsError(try original.admitComputerSetup(at: file))
        XCTAssertThrowsError(try pending.admitComputerSetup(at: file))
        XCTAssertThrowsError(try original.saveFreshChoice(at: file))
        try pending.removeAfterRegistration(at: file)
        XCTAssertEqual(try InstalledAppHandoff.pending(at: file), pending)
    }
    func testCompletedReplacementRetiresRemovalAndExplicitStartAdmissionNeverReplays() throws {
        let (file, input) = try input()
        let oldOperation = HostSetupOperation(id: String(repeating: "a", count: 32), root: input.installation.root)
        let original = try InstalledAppHandoff(input.installation,
            computerSetup: InstalledComputerSetup(operation: oldOperation, enabled: true))
        try original.save(to: file)
        let pending = try original.saveRemovalSelection(String(repeating: "b", count: 64), at: file)
        let newOperation = HostSetupOperation(id: String(repeating: "c", count: 32), root: input.installation.root)
        func evidence(_ changes: [String: Any] = [:]) throws -> HostSetupResult {
            let local = input.installation
            let value: [String: Any] = ["schemaVersion": 1, "ok": true, "kind": "consumer", "status": "installed",
                "operation": ["id": newOperation.id, "root": newOperation.root], "root": local.root, "home": local.home,
                "launcher": local.root + "/bin/amplifier-unified", "canActivate": false,
                "network": ["origin": local.origin, "caFingerprint": Array(repeating: "AA", count: 32).joined(separator: ":")],
                "service": ["requested": false, "registered": false, "ready": false]]
            let bytes = try JSONSerialization.data(withJSONObject: value.merging(changes) { _, new in new })
            return try HostSetupResult(data: bytes, destination: URL(fileURLWithPath: local.root))
        }
        let good = try evidence()
        XCTAssertThrowsError(try pending.retireRemoval(after: oldOperation, completed: good, at: file))
        let unknown = try evidence(["status": "unknown"])
        XCTAssertThrowsError(try pending.retireRemoval(after: newOperation, completed: unknown, at: file))
        let changed = try evidence(["home": "/another/home"])
        XCTAssertThrowsError(try pending.retireRemoval(after: newOperation, completed: changed, at: file))
        XCTAssertEqual(try InstalledAppHandoff.pending(at: file), pending)
        try pending.retireRemoval(after: newOperation, completed: good, at: file)
        let reinstalled = try XCTUnwrap(InstalledAppHandoff.pending(at: file))
        XCTAssertNil(reinstalled.removalPlanIdentity); XCTAssertEqual(reinstalled.reinstalledBy, newOperation)
        XCTAssertEqual(reinstalled.reinstallStart, .pending)
        XCTAssertEqual(reinstalled.computerSetup, original.computerSetup)
        XCTAssertFalse(reinstalled.canContinueComputerSetup)
        XCTAssertThrowsError(try reinstalled.admitComputerSetup(at: file))
        XCTAssertThrowsError(try reinstalled.reinstallRequest(.start), "Start must be admitted before any transport")
        try reinstalled.removeAfterRegistration(at: file)
        XCTAssertEqual(try InstalledAppHandoff.pending(at: file), reinstalled,
                       "A replacement install never discards an uncertain earlier computer request")
        let admitted = try reinstalled.admitReinstallStart(at: file)
        XCTAssertEqual(try InstalledAppHandoff.pending(at: file), admitted)
        XCTAssertEqual(admitted.reinstallStart, .submitted)
        XCTAssertThrowsError(try reinstalled.admitReinstallStart(at: file))
        XCTAssertThrowsError(try admitted.admitReinstallStart(at: file))
        XCTAssertEqual(try admitted.reinstallRequest(.start), try newOperation.request(.start))
        XCTAssertEqual(try admitted.reinstallRequest(.observe), try newOperation.request(.observe))
        XCTAssertThrowsError(try admitted.reinstallRequest(.activate))
        XCTAssertThrowsError(try admitted.completeReinstallStart(unknown, at: file))
        XCTAssertEqual(try InstalledAppHandoff.pending(at: file), admitted)
        let ready = try evidence(["status": "ready", "service": ["requested": true, "registered": true, "ready": true]])
        try admitted.completeReinstallStart(ready, at: file)
        let completed = try XCTUnwrap(InstalledAppHandoff.pending(at: file))
        XCTAssertEqual(completed.reinstallStart, .completed)
        XCTAssertEqual(completed.computerSetup, original.computerSetup)
        XCTAssertFalse(completed.canContinueComputerSetup)
        XCTAssertThrowsError(try completed.admitReinstallStart(at: file))
        try completed.removeAfterRegistration(at: file)
        XCTAssertEqual(try InstalledAppHandoff.pending(at: file), completed)
    }
}
#endif
