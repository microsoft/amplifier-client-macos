import Foundation
import XCTest
@testable import ClientCore

final class WorkspaceRestartTests: XCTestCase {
    let request = String(repeating: "a", count: 32)
    func testEachWindowKeepsItsOwnViewWithoutSavingPageContent() throws {
        let service = try RegisteredService(address: "https://example.test:8941", name: "Work")
        let destination = try WorkspaceDestination(service: service)
        let first = WorkspaceViewState(id: String(repeating: "1", count: 32), destination: destination)
        let second = WorkspaceViewState(id: String(repeating: "2", count: 32), destination: destination)
        let state = WorkspaceRestartState(requestID: request, windows: [first, second].map {
            WorkspaceWindowState(views: [$0], activeViewID: $0.id, x: 0, y: 0, width: 900, height: 700)
        })
        XCTAssertTrue(state.matches([service]))
        let encoded = try JSONEncoder().encode(state)
        let decoded = try JSONDecoder().decode(WorkspaceRestartState.self, from: encoded)
        XCTAssertEqual(decoded, state)
        XCTAssertEqual(decoded.retained(in: [service]).flatMap(\.views).map(\.id), [first.id, second.id])
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["requestID", "windows"])
        let windows = try XCTUnwrap(object["windows"] as? [[String: Any]])
        let view = try XCTUnwrap((windows[0]["views"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(view.keys), ["id", "registrationID", "profileKey"])
    }
    func testChangedRegistrationNeverRetargetsTheVisibleView() throws {
        var first = try RegisteredService(address: "https://first.test:8941")
        first.hostIdentity = "original"
        let second = try RegisteredService(address: "https://second.test:8941")
        let a = try WorkspaceViewState(id: String(repeating: "1", count: 32), destination: WorkspaceDestination(service: first))
        let b = try WorkspaceViewState(id: String(repeating: "2", count: 32), destination: WorkspaceDestination(service: second))
        let state = WorkspaceRestartState(requestID: request, windows: [
            WorkspaceWindowState(views: [a, b], activeViewID: a.id, x: 0, y: 0, width: 900, height: 700)])
        first.hostIdentity = "replacement"
        XCTAssertFalse(state.matches([first, second]))
        let kept = try XCTUnwrap(state.retained(in: [first, second]).first)
        XCTAssertEqual(kept.views, [b]); XCTAssertNil(kept.activeViewID)
        XCTAssertTrue(state.retained(in: []).isEmpty)
    }
    func testInvalidMetadataNeverGrantsRestoration() throws {
        let service = try RegisteredService(address: "https://example.test")
        let view = try WorkspaceViewState(id: request, destination: WorkspaceDestination(service: service))
        let window = WorkspaceWindowState(views: [view], activeViewID: view.id, x: 0, y: 0, width: 900, height: 700)
        XCTAssertFalse(WorkspaceRestartState(requestID: "old", windows: [window]).valid)
        XCTAssertFalse(WorkspaceRestartState(requestID: request, windows: [window, window]).valid)
        XCTAssertFalse(WorkspaceRestartState(requestID: request, windows: [
            WorkspaceWindowState(views: [view], activeViewID: "foreign", x: 0, y: 0, width: 900, height: 700)]).valid)
    }
    func testRestartReceiptIsBoundAndHasOnlyClosedReadinessFacts() {
        var row: [String: Any] = ["version": 1, "viewId": request, "requestId": request, "ready": true]
        XCTAssertEqual(ViewRestartReceipt.read(row, viewID: request, requestID: request), .ready)
        for (key, value) in [("version", true as Any), ("ready", 1 as Any), ("requestId", "other" as Any),
                             ("content", "private text" as Any)] {
            var invalid = row; invalid[key] = value
            XCTAssertNil(ViewRestartReceipt.read(invalid, viewID: request, requestID: request))
        }
        row["ready"] = false
        for reason in ViewRestartReceipt.Reason.allCases {
            row["reason"] = reason.rawValue
            XCTAssertEqual(ViewRestartReceipt.read(row, viewID: request, requestID: request), .blocked(reason))
        }
        row["reason"] = "an arbitrary old chat failure"
        XCTAssertNil(ViewRestartReceipt.read(row, viewID: request, requestID: request))
        row["reason"] = "unsaved-editor"; row["requestId"] = String(repeating: "b", count: 32)
        XCTAssertNil(ViewRestartReceipt.read(row, viewID: request, requestID: request), "A real reason cannot make a foreign receipt current")
    }
    func testMaintenanceUsesCurrentOwnerOutcomeAndNeverHistoricalFailure() throws {
        let data = try JSONSerialization.data(withJSONObject: ["ok": true, "maintenance": [
            "updates": ["currentStatus": ["title": "You're up to date", "detail": ""],
                        "applicationIntent": ["id": request], "lastFailure": ["message": "old failure"]]]])
        let value = try InstalledMaintenance(data: data)
        XCTAssertEqual(value.title, "You're up to date"); XCTAssertEqual(value.detail, "")
        XCTAssertEqual(value.intentID, request)
    }
    func testAcceptedMaintenanceRequestIsNotAnInstalledResultOrReplayPermission() throws {
        let local = try ManagedLocalInstallation(root: "/tmp/test-installation", home: "/tmp/test-data", origin: "https://localhost:8941")
        let request = InstalledMaintenanceRequest(installation: local)
        // Exact public CLI shape: cli._maintenance flattens the internal command
        // and main prints that result directly for `update --json`.
        let row: [String: Any] = ["ok": true, "id": request.id, "action": "updates.install", "status": "accepted", "accepted": true, "completed": false]
        XCTAssertEqual(try request.readResult(JSONSerialization.data(withJSONObject: row)), "accepted")
        var falseSuccess = row; falseSuccess["completed"] = true
        XCTAssertThrowsError(try request.readResult(JSONSerialization.data(withJSONObject: falseSuccess)))
        var unrelated = row; unrelated["id"] = self.request
        XCTAssertThrowsError(try request.readResult(JSONSerialization.data(withJSONObject: unrelated)))
        XCTAssertThrowsError(try request.readResult(JSONSerialization.data(withJSONObject: ["ok": true, "command": row])), "The internal status response is not the public CLI result")
        for (key, value) in [("accepted", false as Any), ("accepted", 1 as Any), ("completed", 0 as Any),
                             ("ok", 1 as Any), ("ok", false as Any)] {
            var invalid = row; invalid[key] = value
            XCTAssertThrowsError(try request.readResult(JSONSerialization.data(withJSONObject: invalid)))
        }
        var unknown = row; unknown["ok"] = false; unknown["status"] = "unknown"; unknown["accepted"] = NSNull()
        XCTAssertEqual(try request.readResult(JSONSerialization.data(withJSONObject: unknown)), "unknown")
        var rejected = row; rejected["ok"] = false; rejected["status"] = "rejected"; rejected["accepted"] = false
        XCTAssertEqual(try request.readResult(JSONSerialization.data(withJSONObject: rejected)), "rejected")
        XCTAssertEqual(try request.readResult(JSONSerialization.data(withJSONObject: ["ok": false, "status": "unavailable", "service": "stopped"])), "unavailable")
    }
    func testUnansweredRequestSurvivesReopenAndAnotherClickOnlyObserves() throws {
        let name = "maintenance-test-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let local = try ManagedLocalInstallation(root: "/tmp/test-installation", home: "/tmp/test-data", origin: "https://localhost:8941")
        let request = InstalledMaintenanceRequest(installation: local)
        defaults.set(try JSONEncoder().encode(request), forKey: InstalledMaintenanceRequest.defaultsKey)
        defaults.synchronize()
        let reopened = try XCTUnwrap(UserDefaults(suiteName: name))
        let working = try maintenance(status: "checking", canInstall: false, phase: "checking")
        var submissions = 0
        for _ in 0..<2 {
            if try !InstalledMaintenanceRequest.observePending(in: reopened, installation: local, current: working) {
                submissions += 1
            }
        }
        XCTAssertEqual(submissions, 0)
        XCTAssertEqual(try JSONDecoder().decode(InstalledMaintenanceRequest.self,
            from: XCTUnwrap(reopened.data(forKey: InstalledMaintenanceRequest.defaultsKey))), request)
        // Confirmed intent settles admission, but this click still only observes.
        let accepted = try maintenance(status: "available", canInstall: true, intent: request.id)
        XCTAssertTrue(try InstalledMaintenanceRequest.observePending(in: reopened, installation: local, current: accepted))
        XCTAssertNil(reopened.data(forKey: InstalledMaintenanceRequest.defaultsKey))
    }
    func testUnknownThenCurrentEligibilityAllowsOnlyALaterExplicitNewRequest() throws {
        let name = "maintenance-test-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let local = try ManagedLocalInstallation(root: "/tmp/test-installation", home: "/tmp/test-data", origin: "https://localhost:8941")
        let original = InstalledMaintenanceRequest(installation: local)
        defaults.set(try JSONEncoder().encode(original), forKey: InstalledMaintenanceRequest.defaultsKey)
        let available = try maintenance(status: "available", canInstall: true)
        XCTAssertTrue(available.canInstall)
        // This observation does not submit or infer success for the old request.
        XCTAssertTrue(try InstalledMaintenanceRequest.observePending(in: defaults, installation: local, current: available))
        XCTAssertNil(defaults.data(forKey: InstalledMaintenanceRequest.defaultsKey))
        // A later explicit Update is a new intent, permitted by the current host.
        XCTAssertFalse(try InstalledMaintenanceRequest.observePending(in: defaults, installation: local, current: available))
        let next = InstalledMaintenanceRequest(installation: local)
        XCTAssertNotEqual(next.id, original.id)
        for state in [try maintenance(status: "available", canInstall: false),
                      try maintenance(status: "checking", canInstall: true, phase: "checking"),
                      try maintenance(status: "available", canInstall: true, activation: "waiting"),
                      try InstalledMaintenance(data: JSONSerialization.data(withJSONObject: ["ok": false])),
                      try InstalledMaintenance(data: JSONSerialization.data(withJSONObject: ["ok": true]))] {
            defaults.set(try JSONEncoder().encode(original), forKey: InstalledMaintenanceRequest.defaultsKey)
            XCTAssertFalse(state.canInstall)
            XCTAssertTrue(try InstalledMaintenanceRequest.observePending(in: defaults, installation: local, current: state))
            XCTAssertNotNil(defaults.data(forKey: InstalledMaintenanceRequest.defaultsKey))
        }
    }
    func testLaterCurrentSuccessRetiresUnknownWithoutOldIntentOrFailureDismissal() throws {
        let name = "maintenance-test-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let local = try ManagedLocalInstallation(root: "/tmp/test-installation", home: "/tmp/test-data", origin: "https://localhost:8941")
        let request = InstalledMaintenanceRequest(installation: local)
        defaults.set(try JSONEncoder().encode(request), forKey: InstalledMaintenanceRequest.defaultsKey)
        let successful = try maintenance(status: "current", canInstall: false)
        XCTAssertTrue(successful.current)
        XCTAssertTrue(try InstalledMaintenanceRequest.observePending(in: defaults, installation: local, current: successful))
        XCTAssertNil(defaults.data(forKey: InstalledMaintenanceRequest.defaultsKey))
        XCTAssertFalse(try InstalledMaintenanceRequest.observePending(in: defaults, installation: local, current: successful))
        for state in [try maintenance(status: "current", canInstall: false, phase: "checking"),
                      try maintenance(status: "current", canInstall: true),
                      try maintenance(status: "unverified", canInstall: false)] {
            XCTAssertFalse(state.current)
        }
    }
    func testAnsweredAndDifferentInstallationRequestsDoNotLeaveAStaleLocalHold() throws {
        let name = "maintenance-test-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let local = try ManagedLocalInstallation(root: "/tmp/test-installation", home: "/tmp/test-data", origin: "https://localhost:8941")
        let request = InstalledMaintenanceRequest(installation: local)
        defaults.set(try JSONEncoder().encode(request), forKey: InstalledMaintenanceRequest.defaultsKey)
        request.retire(in: defaults)
        XCTAssertNil(defaults.data(forKey: InstalledMaintenanceRequest.defaultsKey))
        let other = try ManagedLocalInstallation(root: "/tmp/other-installation", home: "/tmp/other-data", origin: "https://localhost:8942")
        defaults.set(try JSONEncoder().encode(request), forKey: InstalledMaintenanceRequest.defaultsKey)
        XCTAssertFalse(try InstalledMaintenanceRequest.observePending(in: defaults, installation: other,
            current: maintenance(status: "available", canInstall: true)))
        XCTAssertNil(defaults.data(forKey: InstalledMaintenanceRequest.defaultsKey))
    }
    private func maintenance(status: String, canInstall: Bool, phase: String = "idle", intent: String? = nil,
                             activation: String? = nil) throws -> InstalledMaintenance {
        var updates: [String: Any] = ["phase": phase, "canInstall": canInstall,
            "currentStatus": ["status": status, "title": "Current owner result", "actionRequired": false],
            "lastFailure": ["message": "old failure"]]
        if let intent { updates["applicationIntent"] = ["id": intent] }
        if let activation { updates["activation"] = activation }
        return try InstalledMaintenance(data: JSONSerialization.data(withJSONObject: ["ok": true, "maintenance": ["updates": updates]]))
    }
}
