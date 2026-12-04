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

final class OnlineContinuationTests: XCTestCase {
    private struct Fixture {
        let root, handoffFile, child, response: URL
        let pending: InstalledAppHandoff
        var marker: URL { URL(fileURLWithPath: response.path + ".started") }
        var childHandoff: URL { URL(fileURLWithPath: response.path + ".handoff") }
    }
    private func result(_ fixture: Fixture, ready: Bool) throws -> Data {
        let local = fixture.pending.installation
        let operation = try XCTUnwrap(fixture.pending.reinstalledBy)
        return try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1, "ok": true, "kind": "consumer", "status": ready ? "ready" : "installed",
            "operation": ["id": operation.id, "root": operation.root], "root": local.root, "home": local.home,
            "launcher": local.launcher.path, "canActivate": false,
            "network": ["origin": local.origin, "caFingerprint": Array(repeating: "AA", count: 32).joined(separator: ":")],
            "service": ["requested": ready, "registered": ready, "ready": ready]
        ]) + Data([10])
    }
    private func fixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("Amplifier-continuation-test-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("installed-computer.json")
        let local = try ManagedLocalInstallation(root: removalRoot, home: removalHome, origin: "https://localhost:8941")
        let input = InstalledAppHandoff(local)
        try input.save(to: file)
        let removing = try input.saveRemovalSelection(String(repeating: "b", count: 64), at: file)
        let operationData = try JSONSerialization.data(withJSONObject: ["id": String(repeating: "c", count: 32), "root": local.root])
        let operation = try JSONDecoder().decode(HostSetupOperation.self, from: operationData)
        let installed = try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1, "ok": true, "kind": "consumer", "status": "installed",
            "operation": ["id": operation.id, "root": operation.root], "root": local.root, "home": local.home,
            "launcher": local.launcher.path, "canActivate": false,
            "network": ["origin": local.origin, "caFingerprint": Array(repeating: "AA", count: 32).joined(separator: ":")],
            "service": ["requested": false, "registered": false, "ready": false]
        ])
        try removing.retireRemoval(after: operation,
            completed: HostSetupResult(data: installed, destination: URL(fileURLWithPath: local.root)), at: file)
        let value = Fixture(root: root, handoffFile: file, child: root.appendingPathComponent("child"),
            response: root.appendingPathComponent("response.json"), pending: try XCTUnwrap(InstalledAppHandoff.pending(at: file)))
        // The real child records the durable state before it reads the request.
        // Only synthetic files in this test's private folder are involved.
        let script = """
        #!/bin/sh
        set -eu
        umask 077
        printf 'started\\n' >> "$3.started"
        /bin/cat "$(/usr/bin/dirname "$3")/installed-computer.json" > "$3.handoff"
        /bin/cat "$5" > "$3.request"
        if [ -f "$3.lose-reply" ]; then exit 0; fi
        /bin/cat "$3" > "$8"
        /bin/cat "$3"
        """
        try Data(script.utf8).write(to: value.child)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: value.child.path)
        try result(value, ready: true).write(to: value.response)
        return value
    }
    private func run(_ fixture: Fixture, handoff: InstalledAppHandoff? = nil, action: HostSetupOperation.Action = .start,
        check: () throws -> Void = {}, prepare: (URL) throws -> Void = { _ in }, missingExecutable: Bool = false) throws -> HostSetupResult {
        try OnlineBootstrap.continueInstallation(handoff: handoff ?? fixture.pending, action: action, at: fixture.handoffFile,
            checkAccount: check, prepareInterpreter: { stage in
                self.addTeardownBlock { try? FileManager.default.removeItem(at: stage) }
                try prepare(stage)
                return (missingExecutable ? fixture.root.appendingPathComponent("absent-child") : fixture.child, fixture.response)
            })
    }
    func testInterpreterRequestAndLogPreparationFailuresKeepPendingWithoutChild() throws {
        enum Refused: Error { case preparation }
        for failure in ["interpreter", "continuation-request.json", "continuation.log"] {
            let value = try fixture()
            XCTAssertThrowsError(try run(value, prepare: { stage in
                if failure == "interpreter" { throw Refused.preparation }
                try Data().write(to: stage.appendingPathComponent(failure))
            }))
            XCTAssertEqual(try InstalledAppHandoff.pending(at: value.handoffFile), value.pending)
            XCTAssertFalse(FileManager.default.fileExists(atPath: value.marker.path))
        }
    }
    func testFinalAccountCheckRefusesBeforeAdmissionAndChild() throws {
        enum Refused: Error { case account }
        let value = try fixture(); var checks = 0
        XCTAssertThrowsError(try run(value, check: { checks += 1; if checks == 2 { throw Refused.account } }))
        XCTAssertEqual(checks, 2)
        XCTAssertEqual(try InstalledAppHandoff.pending(at: value.handoffFile), value.pending)
        XCTAssertFalse(FileManager.default.fileExists(atPath: value.marker.path))
    }
    func testActualChildSeesAdmissionBeforeStartAndExactReadyCompletes() throws {
        let value = try fixture()
        XCTAssertTrue(try run(value).ready)
        XCTAssertEqual(try InstalledAppHandoff.pending(at: value.childHandoff)?.reinstallStart, .submitted)
        XCTAssertEqual(try InstalledAppHandoff.pending(at: value.handoffFile)?.reinstallStart, .completed)
        let request = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: value.response.path + ".request"))) as? [String: Any]
        XCTAssertEqual(request?["action"] as? String, "start")
        XCTAssertEqual(try String(contentsOf: value.marker), "started\n")
    }
    func testLostReplyRetainsAdmissionAndReopenOnlyObserves() throws {
        let value = try fixture(), lost = URL(fileURLWithPath: value.response.path + ".lose-reply")
        try Data().write(to: lost)
        XCTAssertThrowsError(try run(value))
        let admitted = try XCTUnwrap(InstalledAppHandoff.pending(at: value.handoffFile))
        XCTAssertEqual(admitted.reinstallStart, .submitted)
        XCTAssertThrowsError(try run(value, handoff: admitted, prepare: { _ in XCTFail("Submitted Start cannot prepare another child") }))
        XCTAssertEqual(try String(contentsOf: value.marker), "started\n")
        try FileManager.default.removeItem(at: lost)
        try result(value, ready: false).write(to: value.response)
        XCTAssertFalse(try run(value, handoff: admitted, action: .observe).ready)
        XCTAssertEqual(try InstalledAppHandoff.pending(at: value.handoffFile), admitted)
        let request = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: value.response.path + ".request"))) as? [String: Any]
        XCTAssertEqual(request?["action"] as? String, "observe")
        try result(value, ready: true).write(to: value.response)
        XCTAssertTrue(try run(value, handoff: admitted, action: .observe).ready)
        XCTAssertEqual(try InstalledAppHandoff.pending(at: value.handoffFile)?.reinstallStart, .completed)
    }
    func testLaunchErrorConservativelyKeepsSubmitted() throws {
        let value = try fixture()
        XCTAssertThrowsError(try run(value, missingExecutable: true))
        XCTAssertEqual(try InstalledAppHandoff.pending(at: value.handoffFile)?.reinstallStart, .submitted)
        XCTAssertFalse(FileManager.default.fileExists(atPath: value.marker.path))
    }
}
#endif
