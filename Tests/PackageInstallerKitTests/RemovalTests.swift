import Foundation
import XCTest
@testable import PackageInstallerKit

private let removalRoot = "/Users/person/Amplifier"
private let removalHome = "/Users/person/.amplifier"
private func removalPlan(_ changes: [String: Any] = [:]) throws -> Data {
    let value: [String: Any] = ["schemaVersion": 1, "event": "plan", "token": String(repeating: "a", count: 32),
        "ok": true, "kind": "consumer", "status": "planned", "action": "remove", "root": removalRoot, "home": removalHome,
        "plan": ["schemaVersion": 1, "identity": String(repeating: "b", count: 64)], "canRemove": true,
        "deleteData": false, "canDeleteData": true, "softwarePaths": [removalRoot + "/bootstrap"],
        "dataPaths": [removalHome + "/sessions.db"], "retainedPaths": [removalHome, removalHome, "/Users/person/Work"],
        "scope": "per-user-host", "nativeApplicationRemoved": false, "message": "Remove the host, keeping data by default.",
        "deleteDataMessage": "Only the listed local records will be deleted. Shared histories are kept."]
    return try JSONSerialization.data(withJSONObject: value.merging(changes) { _, new in new })
}
private func removalResult(_ changes: [String: Any] = [:]) throws -> Data {
    let value: [String: Any] = ["schemaVersion": 1, "ok": true, "kind": "consumer", "operationType": "remove",
        "operation": ["id": String(repeating: "c", count: 32), "root": removalRoot], "root": removalRoot,
        "status": "removed", "canActivate": false, "canStart": false, "scope": "per-user-host",
        "nativeApplicationRemoved": false, "softwareRemoved": true, "dataRemoved": false,
        "dataPaths": [], "message": "This account’s host was removed. The native application and retained data stay."]
    return try JSONSerialization.data(withJSONObject: value.merging(changes) { _, new in new })
}

final class RemovalPlanTests: XCTestCase {
    func testExactOwnerScopeKeepsDataUnlessSeparatelyConfirmed() throws {
        let plan = try RemovalPlan(data: removalPlan(), root: removalRoot, home: removalHome)
        XCTAssertEqual(plan.retainedPaths.count, 3, "Two roles may name the same retained folder")
        for choice in [RemovalPlan.Decision.keepData, .deleteLocalRecords, .cancel] {
            let data = try plan.data(for: choice)
            XCTAssertEqual(data.last, 10)
            let value = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(value["token"] as? String, plan.token)
            XCTAssertEqual(value["decision"] as? String, choice == .cancel ? "cancel" : "confirm")
            if choice == .cancel { XCTAssertEqual(Set(value.keys), ["schemaVersion", "token", "decision"]) }
            else { XCTAssertEqual(BootstrapFrame.boolean(value["deleteData"]), choice == .deleteLocalRecords) }
            XCTAssertEqual(value["deleteDataConfirmation"] as? String, choice == .deleteLocalRecords ? plan.identity : nil)
        }
        let noRecords = try RemovalPlan(data: removalPlan(["dataPaths": [], "canDeleteData": false]), root: removalRoot, home: removalHome)
        XCTAssertThrowsError(try noRecords.data(for: .deleteLocalRecords))
    }
    func testChangedAuthorityPathsAndMalformedFrameAreRefused() throws {
        let changes: [[String: Any]] = [["root": "/elsewhere"], ["home": "/elsewhere"], ["scope": "machine"],
            ["nativeApplicationRemoved": true], ["deleteData": true], ["canRemove": 1], ["schemaVersion": true],
            ["token": String(repeating: "A", count: 32)], ["plan": ["schemaVersion": 1, "identity": "short"]],
            ["softwarePaths": ["/Users/person/../another"]], ["retainedPaths": []], ["dataPaths": []],
            ["canDeleteData": 1], ["command": "remove-app"], ["message": "bad\u{0}text"]]
        for change in changes {
            XCTAssertThrowsError(try RemovalPlan(data: removalPlan(change), root: removalRoot, home: removalHome))
        }
    }
    func testRemovedHostCannotClaimMachineRemovalAndUnknownCannotClaimDataDeletion() throws {
        let result = try RemovalResult(data: removalResult(), root: removalRoot)
        XCTAssertTrue(result.removed); XCTAssertFalse(result.dataRemoved)
        XCTAssertTrue(try RemovalResult(data: removalResult(["dataRemoved": true,
            "dataPaths": [removalHome + "/sessions.db"]]), root: removalRoot).dataRemoved)
        let unknown: [String: Any] = ["ok": false, "status": "unknown", "softwareRemoved": false]
        XCTAssertFalse(try RemovalResult(data: removalResult(unknown), root: removalRoot).removed)
        let changes: [[String: Any]] = [["nativeApplicationRemoved": true], ["canStart": true], ["scope": "machine"],
            ["root": "/elsewhere"], ["operation": ["id": "bad", "root": removalRoot]],
            ["ok": true, "status": "unknown", "softwareRemoved": false, "dataRemoved": true]]
        for change in changes {
            XCTAssertThrowsError(try RemovalResult(data: removalResult(change), root: removalRoot))
        }
    }
}

#if os(macOS)
import ClientCore
final class OnlineRemovalTests: XCTestCase {
    private func installation() throws -> ManagedLocalInstallation {
        try ManagedLocalInstallation(root: removalRoot, home: removalHome, origin: "https://localhost:8941")
    }
    func testEntryWitnessAndPassiveRequestCannotSmuggleInstallAuthority() throws {
        let local = try installation(), witness = RemovalWitness(local)
        XCTAssertEqual(try RemovalWitness(data: Data(witness.argument().utf8)), witness)
        var value = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(witness.argument().utf8)) as? [String: Any])
        value["action"] = "install"
        XCTAssertThrowsError(try RemovalWitness(data: JSONSerialization.data(withJSONObject: value)))
        let bootstrap = URL(fileURLWithPath: "/signed/bootstrap.pyz"), result = URL(fileURLWithPath: "/private/result.json")
        let normal = OnlineBootstrap.removalArguments(bootstrap: bootstrap, result: result, installation: local)
        XCTAssertEqual(normal, ["-B", "-I", bootstrap.path, "--remove", "--destination", removalRoot, "--confirm-pipe", "--result-file", result.path])
        let observe = OnlineBootstrap.removalArguments(bootstrap: bootstrap, result: result, installation: local,
                                                       request: URL(fileURLWithPath: "/private/observe.json"))
        XCTAssertEqual(observe, ["-B", "-I", bootstrap.path, "--remove-request", "/private/observe.json", "--json", "--result-file", result.path])
        XCTAssertFalse(observe.contains("--remove")); XCTAssertFalse(observe.contains("--yes"))
    }
    private func exchange(_ frames: [Data], choice: RemovalPlan.Decision,
                          check: () throws -> Void = {}, retain: (RemovalPlan) throws -> Void = { _ in }) throws -> (Data, Data) {
        let incoming = Pipe(), outgoing = Pipe()
        defer {
            try? incoming.fileHandleForReading.close(); try? incoming.fileHandleForWriting.close()
            try? outgoing.fileHandleForReading.close(); try? outgoing.fileHandleForWriting.close()
        }
        for frame in frames { try incoming.fileHandleForWriting.write(contentsOf: frame + Data([10])) }
        try incoming.fileHandleForWriting.close()
        let result = try OnlineBootstrap.removalExchange(input: outgoing.fileHandleForWriting, output: incoming.fileHandleForReading,
            deadline: .now() + 1, running: { true }, installation: installation(), checkAccount: check,
            decide: { _ in choice }, retain: retain)
        try outgoing.fileHandleForWriting.close()
        return (result, try outgoing.fileHandleForReading.readToEnd() ?? Data())
    }
    private func frame(_ data: Data) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "event": "result",
            "result": JSONSerialization.jsonObject(with: data)])
    }
    func testKeepDataSavesOriginalBeforeConfirmationAndRequiresMatchingExitedResult() throws {
        var retained: [String] = []
        let expected = try removalResult()
        let (result, choice) = try exchange([removalPlan(), frame(expected)], choice: .keepData,
                                          retain: { retained.append($0.identity) })
        XCTAssertEqual(retained, [String(repeating: "b", count: 64)])
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: choice) as? [String: Any])
        XCTAssertEqual(BootstrapFrame.boolean(sent["deleteData"]), false)
        _ = try OnlineBootstrap.confirmedRemovalResult(frame: result, file: expected, status: 0)
        XCTAssertThrowsError(try OnlineBootstrap.confirmedRemovalResult(frame: result, file: expected, status: 1))
        XCTAssertThrowsError(try OnlineBootstrap.confirmedRemovalResult(frame: result, file: removalResult(["dataRemoved": true]), status: 0))
        XCTAssertThrowsError(try exchange([removalPlan(), frame(removalResult(["dataRemoved": true]))], choice: .keepData))
    }
    func testCancelHasNoSavedSelectionAndInterruptedResultNeverConfirms() throws {
        let cancelled = try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "ok": true,
            "status": "cancelled", "operation": NSNull(), "message": "Removal was cancelled. Nothing was changed."])
        let (result, _) = try exchange([removalPlan(), frame(cancelled)], choice: .cancel,
                                      retain: { _ in XCTFail("Cancel must not save removal intent") })
        _ = try OnlineBootstrap.confirmedRemovalResult(frame: result, file: cancelled, status: 2)
        XCTAssertThrowsError(try exchange([removalPlan(), frame(removalResult())], choice: .cancel))
        var retained = 0
        XCTAssertThrowsError(try exchange([removalPlan()], choice: .keepData, retain: { _ in retained += 1 }))
        XCTAssertEqual(retained, 1, "Lost result preserves one original selection, never another remove")
        XCTAssertThrowsError(try exchange([removalPlan(), removalPlan()], choice: .keepData))
        XCTAssertThrowsError(try exchange([frame(removalResult())], choice: .keepData))
    }
    func testAccountOrPersistenceRefusalSendsNoConfirmation() throws {
        enum Refused: Error { case expected }
        XCTAssertThrowsError(try exchange([removalPlan()], choice: .keepData,
            check: { throw Refused.expected }, retain: { _ in XCTFail("Changed account must not save intent") }))
        XCTAssertThrowsError(try exchange([removalPlan()], choice: .keepData,
            retain: { _ in throw Refused.expected }))
    }
}
#endif
