import XCTest
@testable import ClientCore

final class HostSetupTests: XCTestCase {
    let destination = URL(fileURLWithPath: "/private/example/Amplifier Host")
    func payload(_ changed: [String: Any] = [:]) throws -> Data {
        var value: [String: Any] = ["schema_version": 1, "version": "1.2.3", "source": String(repeating: "a", count: 40),
            "target": "darwin-aarch64", "asset_name": "amplifier-unified-1.2.3-darwin-aarch64.zip",
            "archive_sha256": String(repeating: "b", count: 64), "manifest_sha256": String(repeating: "c", count: 64)]
        value.merge(changed) { _, new in new }; return try JSONSerialization.data(withJSONObject: value)
    }
    func testSetupUsesTheExactEmbeddedHostWithoutAPackageResolver() throws {
        let selected = try HostPayload(data: payload(), target: "darwin-aarch64")
        let data = try selected.request(archive: URL(fileURLWithPath: "/private/example/host.zip"), destination: destination, startup: true)
        let request = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(request["destination"] as? String, destination.path)
        XCTAssertEqual(request["revision"] as? String, String(repeating: "a", count: 40))
        XCTAssertEqual((request["delivery"] as? [String: String])?["url"], "https://github.com/microsoft/amplifier-unified/releases/download/v1.2.3/amplifier-unified-1.2.3-darwin-aarch64.zip")
    }
    func testSelectionRejectsWrongComputerAndUnboundArchive() throws {
        XCTAssertThrowsError(try HostPayload(data: payload(), target: "darwin-x86_64"))
        let cases: [[String: Any]] = [["asset_name": "elsewhere.zip"], ["source": "main"], ["archive_sha256": ""], ["schema_version": 2]]
        for changes in cases {
            XCTAssertThrowsError(try HostPayload(data: payload(changes), target: "darwin-aarch64"))
        }
    }
    func response(registered: Any = true, ready: Bool = true, ok: Bool = true) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "ok": ok, "status": "installed", "root": destination.path,
            "home": destination.appendingPathComponent("app").path,
            "version": "1.2.3", "launcher": destination.appendingPathComponent("bin/amplifier-unified").path,
            "service": ["requested": true, "registered": registered, "ready": ready],
            "network": ["origin": "https://localhost:8941", "caFingerprint": Array(repeating: "DD", count: 32).joined(separator: ":")]])
    }
    func testRegistrationAloneAndUnknownOutcomeNeverEnableOpen() throws {
        XCTAssertTrue(try HostSetupResult(data: response(), destination: destination).ready)
        XCTAssertFalse(try HostSetupResult(data: response(ready: false, ok: false), destination: destination).ready)
        XCTAssertFalse(try HostSetupResult(data: response(registered: NSNull(), ready: false, ok: false), destination: destination).ready)
        XCTAssertThrowsError(try HostSetupResult(data: response(registered: NSNull()), destination: destination))
        XCTAssertThrowsError(try HostSetupResult(data: response(), destination: URL(fileURLWithPath: "/private/other")))
    }
    func testAcceptedSetupRequiresItsExplicitNormalizedHomeBinding() throws {
        var value = try XCTUnwrap(JSONSerialization.jsonObject(with: response()) as? [String: Any])
        let invalid: [Any] = [NSNull(), "", "relative/home", "~/home", "/", "/private/../home", "/private/home/", "/private/ho\u{0}me"]
        for home in invalid {
            value["home"] = home
            XCTAssertThrowsError(try HostSetupResult(data: JSONSerialization.data(withJSONObject: value), destination: destination))
        }
        value.removeValue(forKey: "home")
        XCTAssertThrowsError(try HostSetupResult(data: JSONSerialization.data(withJSONObject: value), destination: destination))
        value["home"] = "/private/existing-host-home"
        let result = try HostSetupResult(data: JSONSerialization.data(withJSONObject: value), destination: destination)
        XCTAssertTrue(result.ready)
        XCTAssertEqual(result.homeDirectory?.path, "/private/existing-host-home")
    }
    func discovery(_ changes: [String: Any] = [:]) throws -> Data {
        var value: [String: Any] = ["schemaVersion": 1, "ok": true, "kind": "script", "status": "discovered",
            "root": destination.path, "selection": ["identity": "opaque", "home": "/private/retained-home",
                "nested": ["keepAllFields": [1, 2, 3]]], "operation": NSNull()]
        value.merge(changes) { _, new in new }
        return try JSONSerialization.data(withJSONObject: value)
    }
    func operation(_ id: String = String(repeating: "d", count: 32)) -> [String: Any] {
        ["id": id, "root": destination.path]
    }
    func pending(_ changes: [String: Any] = [:]) throws -> Data {
        var value: [String: Any] = ["schemaVersion": 1, "ok": true, "status": "prepared", "root": destination.path,
                                   "operation": operation(), "canActivate": true]
        value.merge(changes) { _, new in new }
        return try JSONSerialization.data(withJSONObject: value)
    }
    func testScriptDiscoveryRoundTripsOpaqueSelectionInPrepare() throws {
        let found = try HostSetupDiscovery(data: discovery(), destination: destination)
        let selected = try HostPayload(data: payload(), target: "darwin-aarch64")
        let request = try selected.request(archive: URL(fileURLWithPath: "/private/host.zip"),
            destination: destination, startup: true, selection: found.selection)
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: request) as? [String: Any])
        let original = try XCTUnwrap(JSONSerialization.jsonObject(with: discovery()) as? [String: Any])
        XCTAssertEqual(sent["action"] as? String, "prepare")
        XCTAssertEqual(sent["selection"] as? NSDictionary, original["selection"] as? NSDictionary)
        let fresh = try HostSetupDiscovery(data: discovery(["kind": "fresh"]), destination: destination)
        XCTAssertEqual(fresh.selection, found.selection)
    }
    func testDiscoveryRejectsUnboundAndUnrecognizedChoices() throws {
        let invalid: [[String: Any]] = [["kind": "other"], ["kind": "fresh", "selection": NSNull()], ["selection": []],
            ["selection": NSNull()], ["root": "/private/other"], ["schemaVersion": true], ["ok": 1],
            ["operation": ["id": "bad", "root": destination.path]],
            ["operation": ["id": String(repeating: "d", count: 32), "root": "/private/other"]]]
        for changed in invalid {
            XCTAssertThrowsError(try HostSetupDiscovery(data: discovery(changed), destination: destination))
        }
    }
    func testPreparedOperationDoesNotPretendTheHostIsReady() throws {
        let result = try HostSetupResult(data: pending(), destination: destination)
        XCTAssertFalse(result.ready); XCTAssertEqual(result.canActivate, true)
        let command = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(result.operation).request(.observe)) as? NSDictionary)
        XCTAssertEqual(command, ["schemaVersion": 1, "action": "observe", "operation": operation()] as NSDictionary)
        XCTAssertThrowsError(try HostSetupResult(data: pending(["operation": NSNull()]), destination: destination))
    }
    func testOnlyKnownNoEffectStatesCanOfferActivation() throws {
        for state in ["unknown", "failed", "ready"] {
            XCTAssertThrowsError(try HostSetupResult(data: pending(["status": state]), destination: destination))
            XCTAssertThrowsError(try HostSetupDiscovery(data: discovery(["status": state, "operation": operation(),
                "canActivate": true]), destination: destination))
        }
        let waiting = try HostSetupResult(data: pending(["status": "waiting"]), destination: destination)
        XCTAssertEqual(waiting.canActivate, true)
        let unknown = try HostSetupResult(data: pending(["status": "unknown", "canActivate": false]), destination: destination)
        XCTAssertFalse(unknown.ready); XCTAssertEqual(unknown.canActivate, false)
    }
    func testOperationRequestsRetainIdentityAndNeverIncludeInputOrStopChanges() throws {
        let handle = try XCTUnwrap(HostSetupResult(data: pending(), destination: destination).operation)
        for action in [HostSetupOperation.Action.activate, .observe, .rollback, .start] {
            let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: handle.request(action)) as? [String: Any])
            XCTAssertEqual(Set(sent.keys), ["schemaVersion", "action", "operation"])
            XCTAssertEqual(sent["operation"] as? NSDictionary, operation() as NSDictionary)
        }
        for changed in [["id": "../elsewhere", "root": destination.path],
                        ["id": String(repeating: "a", count: 32), "root": "/private/../other"]] {
            XCTAssertThrowsError(try HostSetupResult(data: pending(["operation": changed]), destination: destination))
        }
    }
    func testInstalledButStoppedIsNotReadinessOrPermissionToActivate() throws {
        let result = try HostSetupResult(data: pending(["status": "installed", "canActivate": false]), destination: destination)
        XCTAssertFalse(result.ready); XCTAssertEqual(result.canActivate, false)
        XCTAssertNil(result.network)
    }
    func testStartPermissionRequiresAStoppedInstalledOperation() throws {
        let stopped = try HostSetupResult(data: pending(["status": "installed", "canActivate": false, "canStart": true]), destination: destination)
        XCTAssertFalse(stopped.ready); XCTAssertEqual(stopped.canStart, true)
        for status in ["prepared", "waiting", "unknown", "failed", "ready"] {
            XCTAssertThrowsError(try HostSetupResult(data: pending(["status": status, "canActivate": false, "canStart": true]), destination: destination))
            XCTAssertThrowsError(try HostSetupDiscovery(data: discovery(["status": status, "operation": operation(), "canStart": true]), destination: destination))
        }
        XCTAssertThrowsError(try HostSetupResult(data: pending(["status": "installed", "canActivate": false,
            "canStart": true, "operation": NSNull()]), destination: destination))
    }

    func testReopenedOperationNeedsItsHandleNotANewSelection() throws {
        for state in ["prepared", "waiting", "unknown", "failed", "rolled-back"] {
            var value = try XCTUnwrap(JSONSerialization.jsonObject(with: pending()) as? [String: Any])
            value["kind"] = "script"; value["status"] = state; value["ok"] = state != "failed"
            value["canActivate"] = ["prepared", "waiting"].contains(state)
            value["message"] = "Original operation message"
            if state == "waiting" { value["service"] = ["state": "running", "ready": false] }
            let data = try JSONSerialization.data(withJSONObject: value)
            let found = try HostSetupDiscovery(data: data, destination: destination)
            let result = try HostSetupResult(data: data, destination: destination)
            XCTAssertNil(found.selection); XCTAssertEqual(found.operation, result.operation)
            XCTAssertEqual(found.message, "Original operation message")
            XCTAssertEqual(found.ok, state != "failed"); XCTAssertFalse(result.ready)
        }
    }

    func testMigratedOperationReadyUsesActualHealthNotOriginalStartIntent() throws {
        var value = try XCTUnwrap(JSONSerialization.jsonObject(with: response()) as? [String: Any])
        value["kind"] = "script"; value["status"] = "ready"; value["operation"] = operation()
        value["service"] = ["requested": false, "registered": true, "ready": true]
        let found = try HostSetupDiscovery(data: JSONSerialization.data(withJSONObject: value), destination: destination)
        XCTAssertNil(found.selection); XCTAssertTrue(try XCTUnwrap(found.installed).ready)
        value["service"] = ["requested": false, "registered": true, "ready": false]
        XCTAssertThrowsError(try HostSetupDiscovery(data: JSONSerialization.data(withJSONObject: value), destination: destination))
    }

    func testOnlyCompletedConsumerDiscoveryCanBindAnotherInstallationRoot() throws {
        var value = try XCTUnwrap(JSONSerialization.jsonObject(with: response()) as? [String: Any])
        value["kind"] = "consumer"; value["status"] = "ready"
        value["selection"] = ["schemaVersion": 1, "identity": String(repeating: "e", count: 64)]
        let defaultDestination = URL(fileURLWithPath: "/private/other-default")
        let data = try JSONSerialization.data(withJSONObject: value)
        let found = try HostSetupDiscovery(data: data, destination: defaultDestination)
        XCTAssertEqual(found.installed?.root, destination.path)
        XCTAssertTrue(try XCTUnwrap(found.installed).ready)
        XCTAssertThrowsError(try HostSetupResult(data: data, destination: defaultDestination))
        for kind in ["fresh", "script"] {
            value["kind"] = kind
            XCTAssertThrowsError(try HostSetupDiscovery(data: JSONSerialization.data(withJSONObject: value), destination: defaultDestination))
        }
        value["kind"] = "consumer"; value["operation"] = operation()
        XCTAssertThrowsError(try HostSetupDiscovery(data: JSONSerialization.data(withJSONObject: value), destination: defaultDestination))
        value.removeValue(forKey: "operation"); value["launcher"] = "/private/unrelated/bin/amplifier-unified"
        XCTAssertThrowsError(try HostSetupDiscovery(data: JSONSerialization.data(withJSONObject: value), destination: defaultDestination))
    }

    func testExistingHTTPSOriginIsPreservedWithoutAcceptingAURLWithOtherEffects() throws {
        var value = try XCTUnwrap(JSONSerialization.jsonObject(with: response()) as? [String: Any])
        let fingerprint = Array(repeating: "DD", count: 32).joined(separator: ":")
        for origin in ["https://host.example:9443", "https://host.example", "https://127.0.0.1:8941", "https://[::1]:8941"] {
            value["network"] = ["origin": origin, "caFingerprint": fingerprint]
            let result = try HostSetupResult(data: JSONSerialization.data(withJSONObject: value), destination: destination)
            XCTAssertEqual(result.network?.origin, origin); XCTAssertTrue(result.ready)
            XCTAssertNotNil(result.network?.hostname)
        }
        for origin in ["http://localhost:8941", "https://user@host.example:9443", "https://host.example/path",
                       "https://host.example?secret=x", "https://host.example#fragment", "https://host.example:0",
                       "https://host.example:65536", "https://host%2eexample:9443", " https://host.example:9443"] {
            value["network"] = ["origin": origin, "caFingerprint": fingerprint]
            XCTAssertThrowsError(try HostSetupResult(data: JSONSerialization.data(withJSONObject: value), destination: destination), origin)
        }
    }

}
