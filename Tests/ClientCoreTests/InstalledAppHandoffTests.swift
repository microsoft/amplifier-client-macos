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
}
#endif
