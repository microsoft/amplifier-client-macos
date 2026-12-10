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
        XCTAssertNil(request["port"])
        XCTAssertEqual((request["delivery"] as? [String: String])?["url"], "https://github.com/microsoft/amplifier-unified/releases/download/v1.2.3/amplifier-unified-1.2.3-darwin-aarch64.zip")
    }
    func testFreshPortIsExplicitAndCannotRequestAnEphemeralOrInvalidSavedAddress() throws {
        let selected = try HostPayload(data: payload(), target: "darwin-aarch64")
        for port in [1, 8941, 49152, 65535] {
            let data = try selected.request(archive: URL(fileURLWithPath: "/private/example/host.zip"),
                                            destination: destination, startup: true, port: port)
            let request = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(request["port"] as? Int, port)
        }
        for port in [-1, 0, 65536, Int.max] {
            XCTAssertThrowsError(try selected.request(archive: URL(fileURLWithPath: "/private/example/host.zip"),
                                                     destination: destination, startup: true, port: port))
        }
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
    func testResultKeepsExactCurrentOrRetainedLauncherWithoutChoosingAnAlias() throws {
        var value = try XCTUnwrap(JSONSerialization.jsonObject(with: response()) as? [String: Any])
        for name in ["amplifier", "amplifier-unified"] {
            let path = destination.appendingPathComponent("bin/" + name).path
            value["launcher"] = path
            let result = try HostSetupResult(data: JSONSerialization.data(withJSONObject: value), destination: destination)
            XCTAssertTrue(result.ready); XCTAssertEqual(result.launcher, path)
        }
        for path in ["/private/other/bin/amplifier", destination.path + "/bin/../bin/amplifier",
                     destination.path + "/bin/amplifier/", destination.path + "/bin/Amplifier",
                     destination.path + "/bin/python", "amplifier", destination.path + "/bin/amplifier\u{0}"] {
            value["launcher"] = path
            XCTAssertThrowsError(try HostSetupResult(data: JSONSerialization.data(withJSONObject: value), destination: destination), path)
        }
    }
    func testResultRetainsCanonicalInstallationKindWithoutGuessingLegacyState() throws {
        var value = try XCTUnwrap(JSONSerialization.jsonObject(with: response()) as? [String: Any])
        XCTAssertNil(try HostSetupResult(data: response(), destination: destination).kind)
        for kind in ["fresh", "script", "consumer"] {
            value["kind"] = kind
            let result = try HostSetupResult(data: JSONSerialization.data(withJSONObject: value), destination: destination)
            XCTAssertEqual(result.kind?.rawValue, kind)
        }
        for kind in ["legacy" as Any, 1, true, ["consumer"]] {
            value["kind"] = kind
            XCTAssertThrowsError(try HostSetupResult(data: JSONSerialization.data(withJSONObject: value), destination: destination))
        }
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
        XCTAssertNil(sent["port"], "Adoption keeps its existing address")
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
    func testRepairRequiresTheOwnersExplicitCompletedConsumerSelection() throws {
        let found = try HostSetupDiscovery(data: discovery([
            "kind": "consumer", "status": "installed", "canRepair": true]), destination: destination)
        XCTAssertTrue(found.canRepair)
        XCTAssertEqual(found.root, destination.path)
        XCTAssertNotNil(found.selection)
        XCTAssertNil(found.installed, "Repair permission is not authenticated readiness")
        XCTAssertFalse(try HostSetupDiscovery(data: discovery([
            "kind": "consumer", "status": "installed"]), destination: destination).canRepair)
        let invalid: [[String: Any]] = [
            ["kind": "script"], ["kind": "fresh"], ["kind": "blocked"],
            ["selection": NSNull()], ["operation": operation()], ["ok": false],
            ["status": "unknown"], ["status": "prepared"], ["status": "waiting"],
            ["status": "failed"], ["canRepair": "true"], ["canStart": true], ["canActivate": true]]
        for change in invalid {
            var fields: [String: Any] = ["kind": "consumer", "status": "installed", "canRepair": true]
            fields.merge(change) { _, new in new }
            XCTAssertThrowsError(try HostSetupDiscovery(data: discovery(fields), destination: destination), "\(change)")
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

    func testOnlyConsumerDiscoveryCanBindAnotherInstallationRoot() throws {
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
        let reopened = try HostSetupDiscovery(data: JSONSerialization.data(withJSONObject: value), destination: defaultDestination)
        XCTAssertEqual(reopened.operation?.root, destination.path)
        value["operation"] = ["id": String(repeating: "d", count: 32), "root": defaultDestination.path]
        XCTAssertThrowsError(try HostSetupDiscovery(data: JSONSerialization.data(withJSONObject: value), destination: defaultDestination))
        value.removeValue(forKey: "operation"); value["launcher"] = "/private/unrelated/bin/amplifier-unified"
        XCTAssertThrowsError(try HostSetupDiscovery(data: JSONSerialization.data(withJSONObject: value), destination: defaultDestination))
    }
    func testCustomRootRepairKeepsOpaqueSelectionAndReopensUnknownWithoutPermission() throws {
        let proposed = URL(fileURLWithPath: "/private/default-destination")
        let data = try discovery(["kind": "consumer", "status": "installed", "canRepair": true])
        let found = try HostSetupDiscovery(data: data, destination: proposed)
        let selected = try HostPayload(data: payload(), target: "darwin-aarch64")
        let request = try XCTUnwrap(JSONSerialization.jsonObject(with: selected.request(
            archive: URL(fileURLWithPath: "/private/host.zip"), destination: proposed,
            startup: nil, selection: found.selection)) as? [String: Any])
        XCTAssertEqual(request["destination"] as? String, proposed.path)
        XCTAssertEqual(found.root, destination.path)
        XCTAssertEqual(request["selection"] as? NSDictionary,
                       (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["selection"] as? NSDictionary)
        XCTAssertNil(request["startup"]); XCTAssertNil(request["port"])
        let reopened = try HostSetupDiscovery(data: discovery(["kind": "consumer", "status": "unknown",
            "selection": NSNull(), "operation": operation()]), destination: proposed)
        XCTAssertEqual(reopened.operation?.root, destination.path)
        XCTAssertFalse(reopened.canRepair); XCTAssertFalse(reopened.canActivate); XCTAssertFalse(reopened.canStart)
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

    func testExplicitRetainedLoopbackHTTPKeepsTheExactConnectionWithoutCertificates() throws {
        var value = try XCTUnwrap(JSONSerialization.jsonObject(with: response()) as? [String: Any])
        for origin in ["http://127.0.0.1:8941", "http://127.2.3.4:9443", "http://[::1]:8941"] {
            for nullCertificates in [false, true] {
                var network: [String: Any] = ["mode": "retained-loopback-http", "origin": origin]
                if nullCertificates { network["caFingerprint"] = NSNull(); network["caCertificate"] = NSNull() }
                value["network"] = network
                let result = try HostSetupResult(data: JSONSerialization.data(withJSONObject: value), destination: destination)
                XCTAssertTrue(result.ready); XCTAssertEqual(result.network?.origin, origin)
                XCTAssertEqual(result.network?.retainsLoopbackHTTP, true)
                XCTAssertNil(result.network?.caFingerprint); XCTAssertNil(result.network?.caCertificate)
                value["kind"] = "consumer"; value["status"] = "ready"
                let found = try HostSetupDiscovery(data: JSONSerialization.data(withJSONObject: value), destination: destination)
                XCTAssertEqual(found.installed?.network?.retainsLoopbackHTTP, true)
                value["kind"] = "script"; value["operation"] = operation()
                XCTAssertTrue(try XCTUnwrap(HostSetupDiscovery(data: JSONSerialization.data(withJSONObject: value),
                                                             destination: destination).installed).ready)
                value.removeValue(forKey: "operation")
            }
        }
    }

    func testRetainedHTTPNeverAcceptsImplicitModeRemoteHostOrCertificateDowngrade() throws {
        var value = try XCTUnwrap(JSONSerialization.jsonObject(with: response()) as? [String: Any])
        let valid: [String: Any] = ["mode": "retained-loopback-http", "origin": "http://127.0.0.1:8941"]
        let origins = ["http://localhost:8941", "http://host.example:8941", "http://192.168.1.2:8941",
                       "http://0.0.0.0:8941", "http://[::]:8941", "http://[::ffff:127.0.0.1]:8941",
                       "http://127.1:8941", "http://127.000.0.1:8941", "http://2130706433:8941",
                       "http://127.0.0.1", "http://127.0.0.1:0", "http://127.0.0.1:65536",
                       "http://user@127.0.0.1:8941", "http://127.0.0.1:8941/", "http://127.0.0.1:8941?x=1",
                       "http://127.0.0.1:8941#x", "http://127%2e0.0.1:8941", "https://127.0.0.1:8941"]
        var cases = origins.map { ["origin": $0] as [String: Any] }
        cases += [["mode": NSNull()], ["mode": "http"], ["mode": "https"],
                  ["caFingerprint": ""], ["caFingerprint": Array(repeating: "DD", count: 32).joined(separator: ":")],
                  ["caCertificate": ""], ["caCertificate": "/private/old-ca.crt"]]
        for changes in cases {
            value["network"] = valid.merging(changes) { _, new in new }
            XCTAssertThrowsError(try HostSetupResult(data: JSONSerialization.data(withJSONObject: value),
                                                    destination: destination), String(describing: changes))
        }
        value["network"] = ["origin": "http://127.0.0.1:8941"]
        XCTAssertThrowsError(try HostSetupResult(data: JSONSerialization.data(withJSONObject: value), destination: destination))
        let invalidTLS: [[String: Any]] = [["origin": "https://localhost:8941"],
            ["origin": "https://localhost:8941", "caFingerprint": "invalid"],
            ["mode": "unknown", "origin": "https://localhost:8941",
             "caFingerprint": Array(repeating: "DD", count: 32).joined(separator: ":")]]
        for network in invalidTLS {
            value["network"] = network
            XCTAssertThrowsError(try HostSetupResult(data: JSONSerialization.data(withJSONObject: value), destination: destination))
        }
    }

}
