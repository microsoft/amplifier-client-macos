#if os(macOS)
import AppKit
import CryptoKit
import XCTest
import ClientCore
@testable import HostSetupKit

final class HostSetupAdmissionTests: XCTestCase {
    private func fixture() throws -> SetupFixture {
        let fixture = try SetupFixture()
        addTeardownBlock { try? FileManager.default.removeItem(at: fixture.directory) }
        return fixture
    }
    func testBundledOwnerDiscoversAndReceivesExactSelectionBeforeChanges() throws {
        let fixture = try fixture()
        var requests = [[String: Any]](), extractions = 0, commandDirectories = [URL]()
        let selection: [String: Any] = ["opaque": ["home": "backend-owned", "identity": [1, 2, 3]]]
        let session = HostSetupRunner.SetupSession(destination: fixture.root, support: fixture.support,
            chooseFreshPort: { XCTFail("Adoption must not choose another address"); return 49152 }) { executable, args, directory in
            if executable.path == "/usr/bin/ditto" { extractions += 1; try fixture.unpack(args); return (0, Data()) }
            commandDirectories.append(directory)
            XCTAssertEqual(Array(args.prefix(5)), ["-B", "-I", "-m", "amplifier_web.consumer_setup", "--request"])
            let request = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: args.last!))) as? [String: Any])
            requests.append(request)
            switch request["action"] as? String {
            case "discover": return (0, try fixture.discovery(selection: selection))
            case "prepare":
                XCTAssertEqual(request["selection"] as? NSDictionary, selection as NSDictionary)
                XCTAssertNil(request["startup"], "Adoption must retain the existing startup choice")
                XCTAssertNil(request["port"], "Adoption must retain the existing address")
                XCTAssertEqual(request["archive"] as? String, fixture.support.appendingPathComponent("host.zip").path)
                return (0, try fixture.result("prepared", canActivate: true))
            case "activate", "observe":
                XCTAssertEqual(Set(request.keys), ["schemaVersion", "action", "operation"])
                XCTAssertEqual(request["operation"] as? NSDictionary, fixture.operation as NSDictionary)
                return (0, try fixture.result("waiting", canActivate: true))
            default: XCTFail("Unexpected effect"); return (1, Data())
            }
        }
        let found = try session.discover()
        XCTAssertEqual(requests.count, 1, "Discovery is the only initial command")
        XCTAssertEqual(try Data(contentsOf: fixture.original), Data("retained chat and Stop".utf8))
        let prepared = try session.prepare(found)
        let operation = try XCTUnwrap(prepared.operation)
        _ = try session.activate(operation)
        _ = try session.observe(operation)
        XCTAssertEqual(requests.compactMap { $0["action"] as? String }, ["discover", "prepare", "activate", "observe"])
        XCTAssertEqual(extractions, 1)
        XCTAssertThrowsError(try session.prepare(found))
        XCTAssertEqual(requests.count, 4, "The same window cannot repeat preparation")
        XCTAssertTrue(commandDirectories.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) },
                      "Completed polls must not accumulate request files or logs")
        XCTAssertEqual(try Data(contentsOf: fixture.original), Data("retained chat and Stop".utf8))
    }
    func testLostPrepareResponseCanOnlyDiscoverAndObserve() throws {
        try assertLostPrepareResponse(kind: "script")
        try assertLostPrepareResponse(kind: "fresh")
        try assertLostPrepareResponse(kind: "consumer")
    }
    private func assertLostPrepareResponse(kind: String) throws {
        let fixture = try fixture()
        var attempted = false, actions = [String](), portChoices = 0
        let session = HostSetupRunner.SetupSession(destination: fixture.root, support: fixture.support,
            chooseFreshPort: { portChoices += 1; return 49152 }) { executable, args, _ in
            if executable.path == "/usr/bin/ditto" { try fixture.unpack(args); return (0, Data()) }
            let request = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: args.last!))) as? [String: Any])
            let action = try XCTUnwrap(request["action"] as? String); actions.append(action)
            if action == "prepare" {
                if kind == "fresh" { XCTAssertEqual(request["port"] as? Int, 49152) }
                else { XCTAssertNil(request["port"]) }
                attempted = true; throw HostSetupError.incomplete("Unknown result")
            }
            if action == "discover" { return (0, try fixture.discovery(kind: kind,
                status: attempted ? "unknown" : (kind == "consumer" ? "installed" : "discovered"),
                includeOperation: attempted, canRepair: kind == "consumer" && !attempted)) }
            XCTAssertEqual(action, "observe")
            return (0, try fixture.result("unknown"))
        }
        let found = try session.discover()
        XCTAssertThrowsError(try session.prepare(found))
        XCTAssertThrowsError(try session.prepare(found))
        let resumed = try session.discover()
        XCTAssertFalse(resumed.canActivate)
        _ = try session.observe(XCTUnwrap(resumed.operation))
        XCTAssertEqual(actions, ["discover", "prepare", "discover", "observe"])
        XCTAssertEqual(portChoices, kind == "fresh" ? 1 : 0,
                       "A lost result cannot choose a different address and repeat setup")
    }
    func testConsumerRepairKeepsRequestedSelectionAndUsesDiscoveredRootForOperations() throws {
        let fixture = try fixture()
        let proposed = fixture.directory.appendingPathComponent("unused-default")
        let selection: [String: Any] = ["identity": "opaque", "requestedDestination": proposed.path]
        var actions = [String]()
        let session = HostSetupRunner.SetupSession(destination: proposed, support: fixture.support,
            chooseFreshPort: { XCTFail("Repair must retain the installed address"); return 49152 }) { executable, args, _ in
            if executable.path == "/usr/bin/ditto" { try fixture.unpack(args); return (0, Data()) }
            let request = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: args.last!))) as? [String: Any])
            let action = try XCTUnwrap(request["action"] as? String); actions.append(action)
            switch action {
            case "discover":
                XCTAssertEqual(request["destination"] as? String, proposed.path)
                return (0, try fixture.discovery(kind: "consumer", status: "installed", selection: selection, canRepair: true))
            case "prepare":
                XCTAssertEqual(request["destination"] as? String, proposed.path, "The opaque selection binds this original request")
                XCTAssertEqual(request["selection"] as? NSDictionary, selection as NSDictionary)
                XCTAssertNil(request["startup"]); XCTAssertNil(request["port"])
                return (0, try fixture.result("prepared", canActivate: true))
            case "activate", "observe", "start":
                XCTAssertEqual(request["operation"] as? NSDictionary, fixture.operation as NSDictionary)
                return (0, try fixture.result(action == "start" ? "ready" : "installed", canStart: action != "start"))
            default: XCTFail("Unexpected effect"); return (1, Data())
            }
        }
        let found = try session.discover()
        XCTAssertEqual(actions, ["discover"])
        let prepared = try session.prepare(found), operation = try XCTUnwrap(prepared.operation)
        _ = try session.activate(operation); _ = try session.observe(operation); _ = try session.start(operation)
        XCTAssertEqual(actions, ["discover", "prepare", "activate", "observe", "start"])
        XCTAssertThrowsError(try session.prepare(found))
        XCTAssertEqual(try Data(contentsOf: fixture.original), Data("retained chat and Stop".utf8))
    }
    func testReopenedCustomRootRepairOnlyObservesOriginalOperation() throws {
        let fixture = try fixture(), proposed = fixture.directory.appendingPathComponent("unused-default")
        var actions = [String]()
        let session = HostSetupRunner.SetupSession(destination: proposed, support: fixture.support,
            chooseFreshPort: { XCTFail("Uncertain repair must not choose another address"); return 49152 }) { executable, args, _ in
            if executable.path == "/usr/bin/ditto" { try fixture.unpack(args); return (0, Data()) }
            let request = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: args.last!))) as? [String: Any])
            let action = try XCTUnwrap(request["action"] as? String); actions.append(action)
            if action == "discover" {
                XCTAssertEqual(request["destination"] as? String, proposed.path)
                return (0, try fixture.discovery(kind: "consumer", status: "unknown", includeOperation: true))
            }
            XCTAssertEqual(action, "observe")
            XCTAssertEqual(request["operation"] as? NSDictionary, fixture.operation as NSDictionary)
            return (0, try fixture.result("unknown"))
        }
        let found = try session.discover()
        XCTAssertThrowsError(try session.prepare(found))
        _ = try session.observe(XCTUnwrap(found.operation))
        XCTAssertEqual(actions, ["discover", "observe"])
    }
    func testEmbeddedRepairUsesCanonicalSelectionWithoutOldLauncherOrTrustPrerequisites() throws {
        let fixture = try fixture()
        let local = try ManagedLocalInstallation(root: fixture.root.path,
            home: fixture.directory.appendingPathComponent("retained-home").path, origin: "https://localhost:8941")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("bin/amplifier").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: URL(fileURLWithPath: local.home)
            .appendingPathComponent("config/tls/ca.crt").path))
        var actions = [String]()
        let session = HostSetupRunner.SetupSession(destination: fixture.root, support: fixture.support,
            repairing: local,
            chooseFreshPort: { XCTFail("Repair retains the existing port"); return 49152 }) { executable, args, _ in
            if executable.path == "/usr/bin/ditto" { try fixture.unpack(args); return (0, Data()) }
            let request = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: args.last!))) as? [String: Any])
            let action = try XCTUnwrap(request["action"] as? String); actions.append(action)
            if action == "discover" {
                XCTAssertEqual(request["destination"] as? String, local.root)
                return (0, try fixture.discovery(kind: "consumer", status: "installed", canRepair: true))
            }
            if action == "prepare" {
                XCTAssertNil(request["startup"]); XCTAssertNil(request["port"])
                XCTAssertEqual(request["selection"] as? NSDictionary, ["identity": "opaque"] as NSDictionary)
                return (0, try fixture.result("prepared", canActivate: true))
            }
            XCTAssertEqual(action, "activate")
            XCTAssertEqual(request["operation"] as? NSDictionary, fixture.operation as NSDictionary)
            return (0, try fixture.result("installed", canStart: true))
        }
        let found = try session.discover()
        XCTAssertEqual(actions, ["discover"])
        let prepared = try session.prepare(found)
        let completed = try session.activate(XCTUnwrap(prepared.operation))
        XCTAssertFalse(completed.ready); XCTAssertEqual(completed.canStart, true)
        XCTAssertEqual(actions, ["discover", "prepare", "activate"])
        XCTAssertEqual(try Data(contentsOf: fixture.original), Data("retained chat and Stop".utf8))
    }
    func testEmbeddedRepairRefusesFreshScriptOrDifferentRootWithoutEffects() throws {
        for (kind, differentRoot) in [("fresh", false), ("script", false), ("consumer", true)] {
            let fixture = try fixture()
            let root = differentRoot ? fixture.directory.appendingPathComponent("selected-other") : fixture.root
            let local = try ManagedLocalInstallation(root: root.path,
                home: root.appendingPathComponent("app").path, origin: "https://localhost:8941")
            var actions = [String]()
            let session = HostSetupRunner.SetupSession(destination: root, support: fixture.support,
                repairing: local) { executable, args, _ in
                if executable.path == "/usr/bin/ditto" { try fixture.unpack(args); return (0, Data()) }
                let request = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: args.last!))) as? [String: Any])
                actions.append(try XCTUnwrap(request["action"] as? String))
                return (0, try fixture.discovery(kind: kind, status: kind == "consumer" ? "installed" : "discovered", canRepair: kind == "consumer"))
            }
            XCTAssertThrowsError(try session.discover())
            XCTAssertEqual(actions, ["discover"])
            XCTAssertEqual(try Data(contentsOf: fixture.original), Data("retained chat and Stop".utf8))
        }
    }
    func testEmbeddedRepairKeepsCanonicalRefusalAndDoesNotRepeatPreparation() throws {
        let fixture = try fixture()
        let local = try ManagedLocalInstallation(root: fixture.root.path,
            home: fixture.root.appendingPathComponent("app").path, origin: "https://localhost:8941")
        var actions = [String]()
        let reason = "The installation changed. Check it again before continuing."
        let session = HostSetupRunner.SetupSession(destination: fixture.root, support: fixture.support,
            repairing: local) { executable, args, _ in
            if executable.path == "/usr/bin/ditto" { try fixture.unpack(args); return (0, Data()) }
            let request = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: args.last!))) as? [String: Any])
            let action = try XCTUnwrap(request["action"] as? String); actions.append(action)
            if action == "discover" { return (0, try fixture.discovery(kind: "consumer", status: "installed", canRepair: true)) }
            XCTAssertEqual(action, "prepare")
            return (1, try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "ok": false,
                "status": "setup-failed", "message": reason]))
        }
        let found = try session.discover()
        XCTAssertThrowsError(try session.prepare(found)) { error in
            XCTAssertEqual(error.localizedDescription, reason, "Keep the canonical reason instead of a generic trust refusal")
        }
        XCTAssertThrowsError(try session.prepare(found))
        XCTAssertEqual(actions, ["discover", "prepare"])
    }
    func testFreshSetupUsesItsOpaqueSelectionAndRequestsBackgroundStartup() throws {
        let fixture = try fixture()
        var portChoices = 0
        let session = HostSetupRunner.SetupSession(destination: fixture.root, support: fixture.support,
            chooseFreshPort: { portChoices += 1; return 49152 }) { executable, args, _ in
            if executable.path == "/usr/bin/ditto" { try fixture.unpack(args); return (0, Data()) }
            let request = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: args.last!))) as? [String: Any])
            if request["action"] as? String == "discover" { return (0, try fixture.discovery(kind: "fresh")) }
            XCTAssertEqual(request["action"] as? String, "prepare")
            XCTAssertEqual(request["selection"] as? NSDictionary, ["identity": "opaque"] as NSDictionary)
            XCTAssertEqual(request["startup"] as? Bool, true)
            XCTAssertEqual(request["port"] as? Int, 49152)
            return (0, try fixture.result("prepared", canActivate: true))
        }
        let found = try session.discover()
        XCTAssertEqual(portChoices, 0, "Discovery must not reserve listener sockets")
        _ = try session.prepare(found)
        XCTAssertEqual(portChoices, 1)
    }
    func testFreshPortFailureSendsNoSetupRequestAndDiscoveryStaysPassive() throws {
        let fixture = try fixture()
        var actions = [String](), portChoices = 0
        let session = HostSetupRunner.SetupSession(destination: fixture.root, support: fixture.support,
            chooseFreshPort: { portChoices += 1; throw POSIXError(.EACCES) }) { executable, args, _ in
            if executable.path == "/usr/bin/ditto" { try fixture.unpack(args); return (0, Data()) }
            let request = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: args.last!))) as? [String: Any])
            let action = try XCTUnwrap(request["action"] as? String); actions.append(action)
            XCTAssertEqual(action, "discover", "A failed local probe must not start setup")
            return (0, try fixture.discovery(kind: "fresh"))
        }
        let found = try session.discover()
        XCTAssertThrowsError(try session.prepare(found)) { error in
            XCTAssertTrue(error.localizedDescription.contains("Close Setup and try again"))
        }
        _ = try session.discover()
        XCTAssertEqual(actions, ["discover", "discover"])
        XCTAssertEqual(portChoices, 1)
        XCTAssertEqual(try Data(contentsOf: fixture.original), Data("retained chat and Stop".utf8))
    }
    func testExistingOrReopenedOperationNeverChoosesAPortOrPreparesAgain() throws {
        let fixture = try fixture()
        for kind in ["consumer", "blocked", "fresh"] {
            var actions = [String]()
            let session = HostSetupRunner.SetupSession(destination: fixture.root, support: fixture.support,
                chooseFreshPort: { XCTFail("An existing installation or operation keeps its address"); return 49152 }) { executable, args, _ in
                if executable.path == "/usr/bin/ditto" { try fixture.unpack(args); return (0, Data()) }
                let request = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: args.last!))) as? [String: Any])
                let action = try XCTUnwrap(request["action"] as? String); actions.append(action)
                XCTAssertEqual(action, "discover")
                return (0, try fixture.discovery(kind: kind, status: kind == "fresh" ? "unknown" : "discovered",
                                                includeOperation: kind == "fresh"))
            }
            let found = try session.discover()
            XCTAssertThrowsError(try session.prepare(found))
            XCTAssertEqual(actions, ["discover"])
        }
    }
    func testChangedPayloadAndChangedOperationAreRefused() throws {
        let fixture = try fixture()
        let session = HostSetupRunner.SetupSession(destination: fixture.root, support: fixture.support) { executable, args, _ in
            if executable.path == "/usr/bin/ditto" { try fixture.unpack(args); return (0, Data()) }
            return (0, try fixture.result("unknown", id: String(repeating: "c", count: 32)))
        }
        let known = try HostSetupResult(data: fixture.result("prepared", canActivate: true), destination: fixture.root)
        XCTAssertThrowsError(try session.observe(XCTUnwrap(known.operation)))
        try Data("changed".utf8).write(to: fixture.support.appendingPathComponent("host.zip"))
        let changed = HostSetupRunner.SetupSession(destination: fixture.root, support: fixture.support) { _, _, _ in
            XCTFail("Changed payload must never run"); return (0, Data())
        }
        XCTAssertThrowsError(try changed.discover())
    }
    func testStartPassesOnlyTheExactOperationToTheBundledOwner() throws {
        let fixture = try fixture()
        let session = HostSetupRunner.SetupSession(destination: fixture.root, support: fixture.support) { executable, args, _ in
            if executable.path == "/usr/bin/ditto" { try fixture.unpack(args); return (0, Data()) }
            let request = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: args.last!))) as? NSDictionary)
            XCTAssertEqual(request, ["schemaVersion": 1, "action": "start", "operation": fixture.operation] as NSDictionary)
            return (0, try fixture.result("ready"))
        }
        let stopped = try HostSetupResult(data: fixture.result("installed", canStart: true), destination: fixture.root)
        XCTAssertTrue(try session.start(XCTUnwrap(stopped.operation)).ready)
    }
    func testLocalTrustPreviewUsesVerifiedPayloadAndCanonicalRequestTransportOnly() throws {
        let fixture = try fixture()
        let request = try JSONSerialization.data(withJSONObject: ["schemaVersion": 1,
            "action": "local-browser-trust", "root": fixture.root.path, "home": fixture.directory.appendingPathComponent("retained-home").path,
            "origin": "https://localhost:8941", "caFingerprint": "expected-root", "leafFingerprint": "expected-leaf"])
        let reply = try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "action": "local-browser-trust",
            "ok": false, "trust": "not_requested", "message": "This synthetic installation is not ready."])
        var commands = 0, extractions = 0, commandDirectories = [URL]()
        let session = HostSetupRunner.SetupSession(destination: fixture.root, support: fixture.support) { executable, args, directory in
            if executable.path == "/usr/bin/ditto" { extractions += 1; try fixture.unpack(args); return (0, Data()) }
            commands += 1; commandDirectories.append(directory)
            XCTAssertTrue(executable.path.hasSuffix("/payload/python/bin/python3.13"))
            XCTAssertEqual(Array(args.prefix(5)), ["-B", "-I", "-m", "amplifier_web.consumer_setup", "--request"])
            let file = URL(fileURLWithPath: try XCTUnwrap(args.last))
            XCTAssertEqual(try Data(contentsOf: file), request)
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
            return (1, reply)
        }
        let output = try session.localBrowserTrust(request)
        XCTAssertEqual(output.0, 1); XCTAssertEqual(output.1, reply)
        XCTAssertEqual(commands, 1); XCTAssertEqual(extractions, 1)
        XCTAssertTrue(commandDirectories.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertEqual(try Data(contentsOf: fixture.original), Data("retained chat and Stop".utf8))
    }
    func testFailedOperationCanBeReopenedOnTheOwnersNonzeroExit() throws {
        let fixture = try fixture()
        let session = HostSetupRunner.SetupSession(destination: fixture.root, support: fixture.support) { executable, args, _ in
            if executable.path == "/usr/bin/ditto" { try fixture.unpack(args); return (0, Data()) }
            let request = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: args.last!))) as? [String: Any])
            XCTAssertTrue(["discover", "observe"].contains(request["action"] as? String ?? ""))
            return (1, try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "ok": false,
                "kind": "script", "status": "failed", "root": fixture.root.path, "operation": fixture.operation,
                "canActivate": false, "canStart": false, "message": "The original attempt failed; files were kept."]))
        }
        let found = try session.discover()
        XCTAssertFalse(found.ok); XCTAssertNil(found.selection); XCTAssertFalse(found.canActivate)
        let observed = try session.observe(XCTUnwrap(found.operation))
        XCTAssertFalse(observed.ok); XCTAssertEqual(observed.status, "failed")
        XCTAssertEqual(observed.message, found.message)
    }
    func testOwnerValidationFailureKeepsItsUsefulMessage() throws {
        let fixture = try fixture()
        let session = HostSetupRunner.SetupSession(destination: fixture.root, support: fixture.support) { executable, args, _ in
            if executable.path == "/usr/bin/ditto" { try fixture.unpack(args); return (0, Data()) }
            return (1, try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "ok": false,
                "status": "setup-failed", "message": "Check the existing installation's secure connection."]))
        }
        XCTAssertThrowsError(try session.discover()) { error in
            XCTAssertEqual(error.localizedDescription, "Check the existing installation's secure connection.")
        }
    }
    @MainActor private func controls(_ controller: HostSetupWindow) throws -> (NSWindow, NSButton, NSButton, NSStackView) {
        let window = try XCTUnwrap(controller.window)
        let stack = try XCTUnwrap(window.contentView?.subviews.compactMap { $0 as? NSStackView }.first)
        let buttons = stack.arrangedSubviews.compactMap { $0 as? NSButton }
        return (window, try XCTUnwrap(buttons.first), try XCTUnwrap(buttons.last), stack)
    }
    @MainActor private func wait(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(3)
        while !condition(), Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(condition(), file: file, line: line)
    }
    @MainActor func testScriptUpdateWaitsAndNeverAutomaticallyRepeatsActivation() async throws {
        _ = NSApplication.shared
        let fixture = try fixture(), probe = SetupProbe()
        let controller = HostSetupWindow(browserOnly: true,
            discoverer: { probe.record("discover"); return try HostSetupDiscovery(data: fixture.discovery(), destination: fixture.root) },
            preparer: { _ in probe.record("prepare"); return try HostSetupResult(data: fixture.result("prepared", canActivate: true), destination: fixture.root) },
            activator: { _ in probe.record("activate"); return try HostSetupResult(data: fixture.result("waiting", canActivate: true), destination: fixture.root) },
            observer: { _ in probe.record("observe"); return try HostSetupResult(data: fixture.result("waiting", canActivate: true), destination: fixture.root) },
            pollNanoseconds: 30_000_000, connect: { _ in })
        let (window, button, _, _) = try controls(controller); defer { window.close() }
        try await wait { button.title == "Update Amplifier" && button.isEnabled }
        XCTAssertEqual(probe.actions, ["discover"])
        let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        XCTAssertFalse(window.performKeyEquivalent(with: enter))
        XCTAssertEqual(probe.actions, ["discover"])
        button.performClick(nil)
        try await wait { probe.count("observe") >= 1 && button.isEnabled }
        XCTAssertEqual(probe.count("prepare"), 1); XCTAssertEqual(probe.count("activate"), 1)
        XCTAssertEqual(button.title, "Continue update")
        button.performClick(nil)
        try await wait { probe.count("activate") == 2 && button.isEnabled }
        XCTAssertEqual(probe.count("prepare"), 1)
    }
    @MainActor func testUnknownReopenedOperationOnlyObservesAndCloseRetiresPolling() async throws {
        _ = NSApplication.shared
        let fixture = try fixture(), probe = SetupProbe()
        let controller = HostSetupWindow(browserOnly: true,
            discoverer: { probe.record("discover"); return try HostSetupDiscovery(data: fixture.discovery(status: "unknown", includeOperation: true), destination: fixture.root) },
            preparer: { _ in XCTFail("Reopen must not prepare"); throw HostSetupError.invalidPackage },
            activator: { _ in XCTFail("Unknown operation must not activate"); throw HostSetupError.invalidPackage },
            observer: { _ in probe.record("observe"); return try HostSetupResult(data: fixture.result("unknown"), destination: fixture.root) },
            pollNanoseconds: 30_000_000, connect: { _ in })
        let (window, button, _, _) = try controls(controller)
        try await wait { button.title == "Check progress" && button.isEnabled }
        button.performClick(nil)
        try await wait { probe.count("observe") >= 1 && button.isEnabled }
        window.close()
        let count = probe.count("observe")
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(probe.count("observe"), count)
        XCTAssertEqual(probe.count("prepare"), 0); XCTAssertEqual(probe.count("activate"), 0)
    }
    @MainActor func testRepairIsExplicitAndUsesExistingUpdateAndStartPermissions() async throws {
        _ = NSApplication.shared
        for initial in ["installed", "ready"] {
            let fixture = try fixture(), probe = SetupProbe()
            let controller = HostSetupWindow(browserOnly: true,
                discoverer: { probe.record("discover"); return try HostSetupDiscovery(data:
                    fixture.discovery(kind: "consumer", status: initial, canRepair: true), destination: fixture.root) },
                preparer: { selected in
                    XCTAssertTrue(selected.canRepair); probe.record("prepare")
                    return try HostSetupResult(data: fixture.result("prepared", canActivate: true), destination: fixture.root)
                },
                activator: { _ in probe.record("activate"); return try HostSetupResult(data:
                    fixture.result("installed", canStart: true), destination: fixture.root) },
                starter: { _ in probe.record("start"); return try HostSetupResult(data: fixture.result("ready"), destination: fixture.root) },
                browserTrust: { _, _ in XCTFail("Repair must not approve browser trust") }, connect: { _ in })
            let (window, primary, _, stack) = try controls(controller)
            try await wait { primary.isEnabled && probe.count("discover") == 1 }
            let repair = try XCTUnwrap(stack.arrangedSubviews.compactMap { $0 as? NSButton }
                .first { $0.title == "Repair or update Amplifier" && !$0.isHidden })
            XCTAssertEqual(primary.title, initial == "ready" ? "Enable secure connection" : "Repair or update Amplifier")
            XCTAssertEqual(repair.keyEquivalent, "")
            XCTAssertEqual(probe.actions, ["discover"])
            repair.performClick(nil)
            repair.performClick(nil)
            try await wait { primary.title == "Start Amplifier" && primary.isEnabled }
            XCTAssertEqual(probe.actions, ["discover", "prepare", "activate"])
            XCTAssertFalse(stack.arrangedSubviews.compactMap { $0 as? NSButton }
                .contains { $0.title == "Repair or update Amplifier" && !$0.isHidden })
            primary.performClick(nil)
            try await wait { primary.title == "Enable secure connection" && primary.isEnabled }
            XCTAssertEqual(probe.actions, ["discover", "prepare", "activate", "start"])
            window.close()
        }
    }
    @MainActor func testSelectedEmbeddedRepairFinishesWithoutStartingOrPairingAgain() async throws {
        _ = NSApplication.shared
        for stopped in [true, false] {
            let fixture = try fixture(), probe = SetupProbe()
            let local = try ManagedLocalInstallation(root: fixture.root.path,
                home: fixture.root.appendingPathComponent("app").path, origin: "https://localhost:8941")
            var completions = 0, incompleteCloses = 0
            let controller = HostSetupWindow(browserOnly: false, repairing: local,
                discoverer: { probe.record("discover"); return try HostSetupDiscovery(data:
                    fixture.discovery(kind: "consumer", status: "ready", canRepair: true), destination: fixture.root) },
                preparer: { selected in
                    XCTAssertEqual(selected.root, local.root); probe.record("prepare")
                    return try HostSetupResult(data: fixture.result("prepared", canActivate: true), destination: fixture.root)
                }, activator: { _ in
                    probe.record("activate")
                    return try HostSetupResult(data: fixture.result(stopped ? "installed" : "ready", canStart: stopped), destination: fixture.root)
                }, starter: { _ in XCTFail("Repair preserves Stop"); throw HostSetupError.invalidPackage },
                browserTrust: { _, _ in XCTFail("Repair preserves connection settings without importing browser trust") },
                repairFinished: { completions += 1 }, didClose: { incompleteCloses += 1 },
                connect: { _ in XCTFail("Repair must retain registration") })
            let (window, primary, other, _) = try controls(controller)
            try await wait { primary.isEnabled && primary.title == "Repair Amplifier" }
            XCTAssertEqual(window.title, "Repair Amplifier"); XCTAssertTrue(other.isHidden)
            XCTAssertEqual(primary.keyEquivalent, ""); XCTAssertEqual(completions, 0)
            XCTAssertEqual(probe.actions, ["discover"])
            primary.performClick(nil); primary.performClick(nil)
            try await wait { primary.isEnabled && primary.title == "Done" }
            XCTAssertEqual(probe.actions, ["discover", "prepare", "activate"])
            XCTAssertEqual(completions, 1, "Refresh the existing Settings on confirmed completion, before Done")
            primary.performClick(nil)
            XCTAssertEqual(completions, 1)
            window.close()
            XCTAssertEqual(incompleteCloses, 0, "Closing completed Repair cannot unlock a later Settings action")
        }
    }
    @MainActor func testSelectedEmbeddedRepairUnknownResultDoesNotBecomeAnotherRepairOrConnection() async throws {
        _ = NSApplication.shared
        let fixture = try fixture(), probe = SetupProbe()
        let local = try ManagedLocalInstallation(root: fixture.root.path,
            home: fixture.root.appendingPathComponent("app").path, origin: "https://localhost:8941")
        var completions = 0
        let controller = HostSetupWindow(browserOnly: false, repairing: local,
            discoverer: { probe.record("discover"); return try HostSetupDiscovery(data:
                fixture.discovery(kind: "consumer", status: "ready", canRepair: true), destination: fixture.root) },
            preparer: { _ in probe.record("prepare"); throw HostSetupError.incomplete("Unconfirmed repair") },
            activator: { _ in XCTFail("No activation after missing preparation"); throw HostSetupError.invalidPackage },
            browserTrust: { _, _ in XCTFail("No new trust request") },
            repairFinished: { completions += 1 }, connect: { _ in XCTFail("No new pairing") })
        let (window, primary, _, _) = try controls(controller); defer { window.close() }
        try await wait { primary.isEnabled && primary.title == "Repair Amplifier" }
        primary.performClick(nil)
        try await wait { primary.isEnabled && primary.title == "Check progress" }
        primary.performClick(nil)
        try await wait { primary.isEnabled && probe.count("discover") == 2 }
        XCTAssertEqual(primary.title, "Check progress")
        XCTAssertEqual(probe.actions, ["discover", "prepare", "discover"])
        XCTAssertEqual(completions, 0)
    }
    @MainActor func testLostRepairDoesNotOfferAnotherRepairEvenIfOldHostIsStillReady() async throws {
        _ = NSApplication.shared
        let fixture = try fixture(), probe = SetupProbe()
        let controller = HostSetupWindow(browserOnly: true,
            discoverer: { probe.record("discover"); return try HostSetupDiscovery(data:
                fixture.discovery(kind: "consumer", status: "ready", canRepair: true), destination: fixture.root) },
            preparer: { _ in probe.record("prepare"); throw HostSetupError.incomplete("Repair result unknown") },
            activator: { _ in XCTFail("Uncertain repair must not activate"); throw HostSetupError.invalidPackage },
            connect: { _ in })
        let (window, primary, _, stack) = try controls(controller); defer { window.close() }
        try await wait { primary.title == "Enable secure connection" && primary.isEnabled }
        let repair = try XCTUnwrap(stack.arrangedSubviews.compactMap { $0 as? NSButton }
            .first { $0.title == "Repair or update Amplifier" })
        repair.performClick(nil)
        try await wait { primary.title == "Check progress" && primary.isEnabled }
        XCTAssertTrue(repair.isHidden)
        primary.performClick(nil)
        try await wait { probe.count("discover") == 2 && primary.isEnabled }
        XCTAssertTrue(repair.isHidden)
        repair.performClick(nil); await Task.yield()
        XCTAssertEqual(probe.actions, ["discover", "prepare", "discover"])
    }
    @MainActor func testLostActivationDoesNotReuseEarlierContinuePermission() async throws {
        _ = NSApplication.shared
        let fixture = try fixture(), probe = SetupProbe()
        let controller = HostSetupWindow(browserOnly: true,
            discoverer: { probe.record("discover"); return try HostSetupDiscovery(data: fixture.discovery(status: "waiting", includeOperation: true, canActivate: true), destination: fixture.root) },
            activator: { _ in probe.record("activate"); throw HostSetupError.incomplete("Connection interrupted") },
            observer: { _ in probe.record("observe"); return try HostSetupResult(data: fixture.result("unknown"), destination: fixture.root) },
            pollNanoseconds: 3_000_000_000, connect: { _ in })
        let (window, button, _, _) = try controls(controller); defer { window.close() }
        try await wait { button.title == "Continue update" && button.isEnabled }
        button.performClick(nil)
        try await wait { button.title == "Check progress" && button.isEnabled }
        button.performClick(nil)
        try await wait { probe.count("observe") == 1 && button.isEnabled }
        XCTAssertEqual(probe.count("activate"), 1)
    }
    @MainActor func testLostPrepareNeverOffersAnotherUpdateFromTheSameWindow() async throws {
        _ = NSApplication.shared
        let fixture = try fixture(), probe = SetupProbe()
        let controller = HostSetupWindow(browserOnly: true,
            discoverer: { probe.record("discover"); return try HostSetupDiscovery(data: fixture.discovery(), destination: fixture.root) },
            preparer: { _ in probe.record("prepare"); throw HostSetupError.incomplete("Unknown result") },
            activator: { _ in XCTFail("Unknown preparation must not activate"); throw HostSetupError.invalidPackage }, connect: { _ in })
        let (window, button, _, _) = try controls(controller); defer { window.close() }
        try await wait { button.title == "Update Amplifier" && button.isEnabled }
        button.performClick(nil)
        try await wait { button.title == "Check progress" && button.isEnabled }
        button.performClick(nil)
        try await wait { probe.count("discover") == 2 && button.isEnabled }
        XCTAssertEqual(button.title, "Check progress")
        button.performClick(nil)
        try await wait { probe.count("discover") == 3 && button.isEnabled }
        XCTAssertEqual(probe.count("prepare"), 1)
    }
    @MainActor func testClosingDuringPreparationRetiresPresentationWithoutCancellingOrReplaying() async throws {
        _ = NSApplication.shared
        let fixture = try fixture(), probe = SetupProbe(), release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let controller = HostSetupWindow(browserOnly: true,
            discoverer: { probe.record("discover"); return try HostSetupDiscovery(data: fixture.discovery(), destination: fixture.root) },
            preparer: { _ in
                probe.record("prepare")
                guard release.wait(timeout: .now() + 3) == .success else { throw HostSetupError.incomplete("Test timed out") }
                return try HostSetupResult(data: fixture.result("prepared", canActivate: true), destination: fixture.root)
            },
            activator: { _ in probe.record("activate"); return try HostSetupResult(data: fixture.result("ready"), destination: fixture.root) },
            observer: { _ in XCTFail("Closed window must not poll"); throw HostSetupError.invalidPackage },
            pollNanoseconds: 30_000_000, connect: { _ in XCTFail("Closed window must not connect") })
        let (window, button, _, stack) = try controls(controller)
        try await wait { button.title == "Update Amplifier" && button.isEnabled }
        button.performClick(nil)
        try await wait { probe.count("prepare") == 1 }
        XCTAssertTrue(try XCTUnwrap(window.standardWindowButton(.closeButton)).isEnabled)
        window.close()
        let oldText = stack.arrangedSubviews.compactMap { $0 as? NSTextField }.map(\.stringValue)
        release.signal()
        try await wait { probe.count("activate") == 1 }
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(stack.arrangedSubviews.compactMap { $0 as? NSTextField }.map(\.stringValue), oldText)
        XCTAssertEqual(probe.actions, ["discover", "prepare", "activate"])
    }
    @MainActor func testStoppedConsumerAndBlockedInstallNeverStartOrMigrate() async throws {
        _ = NSApplication.shared
        for kind in ["consumer", "blocked"] {
            let fixture = try fixture(), probe = SetupProbe()
            let controller = HostSetupWindow(browserOnly: true,
                discoverer: { probe.record("discover"); return try HostSetupDiscovery(data: fixture.discovery(kind: kind), destination: fixture.root) },
                preparer: { _ in XCTFail("No preparation for existing consumer or blocked installation"); throw HostSetupError.invalidPackage },
                activator: { _ in XCTFail("No implicit start"); throw HostSetupError.invalidPackage }, connect: { _ in })
            let (window, button, remote, _) = try controls(controller)
            try await wait { remote.isEnabled }
            XCTAssertEqual(button.isHidden, kind == "blocked")
            if kind == "consumer" {
                XCTAssertEqual(button.title, "Check progress"); button.performClick(nil)
                try await wait { probe.count("discover") == 2 && button.isEnabled }
            }
            window.close()
        }
    }
    @MainActor func testStartIsExplicitAndLostResponseCannotStartAgain() async throws {
        _ = NSApplication.shared
        for lostResponse in [false, true] {
            let fixture = try fixture(), probe = SetupProbe()
            let controller = HostSetupWindow(browserOnly: true,
                discoverer: { probe.record("discover"); return try HostSetupDiscovery(data: fixture.discovery(kind: "consumer", status: "installed",
                    includeOperation: true, canStart: true), destination: fixture.root) },
                observer: { _ in probe.record("observe"); return try HostSetupResult(data: fixture.result("unknown"), destination: fixture.root) },
                starter: { _ in
                    probe.record("start")
                    if lostResponse { throw HostSetupError.incomplete("Start result unknown") }
                    return try HostSetupResult(data: fixture.result("ready"), destination: fixture.root)
                }, connect: { _ in XCTFail("Start is not browser approval") })
            let (window, button, _, _) = try controls(controller)
            try await wait { button.title == "Start Amplifier" && button.isEnabled }
            XCTAssertEqual(probe.actions, ["discover"], "Discovery must leave a deliberately stopped host alone")
            button.performClick(nil)
            let expected = lostResponse ? "Check progress" : "Enable secure connection"
            try await wait { button.title == expected && button.isEnabled }
            if lostResponse {
                button.performClick(nil)
                try await wait { probe.count("observe") == 1 && button.isEnabled }
                XCTAssertEqual(button.title, "Check progress")
            }
            XCTAssertEqual(probe.count("start"), 1)
            window.close()
        }
    }
    @MainActor func testLegacyReadyHostKeepsExistingTrustBoundary() async throws {
        _ = NSApplication.shared
        let fixture = try fixture(), probe = SetupProbe()
        let controller = HostSetupWindow(browserOnly: true,
            discoverer: { try HostSetupDiscovery(data: fixture.discovery(kind: "consumer", status: "ready"), destination: fixture.root) },
            preparer: { _ in XCTFail("An existing consumer keeps its updater"); throw HostSetupError.invalidPackage },
            browserTrust: { _, retry in XCTAssertFalse(retry); probe.record("trust"); throw HostSetupError.existingBrowserSetup },
            connect: { _ in XCTFail("Unverified browser was opened") })
        let (window, button, remote, stack) = try controls(controller); defer { window.close() }
        try await wait { button.title == "Enable secure connection" && button.isEnabled }
        button.performClick(nil)
        try await wait { button.isHidden }
        XCTAssertTrue(remote.isEnabled)
        let text = stack.arrangedSubviews.compactMap { $0 as? NSTextField }.map(\.stringValue).joined(separator: "\n")
        XCTAssertTrue(text.contains("Amplifier is already running")); XCTAssertFalse(text.contains("Amplifier is ready"))
        button.performClick(nil); await Task.yield()
        XCTAssertEqual(probe.count("trust"), 1)
    }
    @MainActor func testValidatorFailureKeepsConnectionActionVisibleWithoutClaimingExistingBrowser() async throws {
        _ = NSApplication.shared
        let fixture = try fixture(), probe = SetupProbe()
        let controller = HostSetupWindow(browserOnly: true,
            discoverer: { try HostSetupDiscovery(data: fixture.discovery(kind: "consumer", status: "ready"), destination: fixture.root) },
            preparer: { _ in XCTFail("A connection failure must not repeat installation"); throw HostSetupError.invalidPackage },
            browserTrust: { _, _ in probe.record("trust"); throw HostSetupError.invalidPackage },
            connect: { _ in XCTFail("Unverified browser was opened") })
        let (window, button, remote, stack) = try controls(controller); defer { window.close() }
        try await wait { button.title == "Enable secure connection" && button.isEnabled }
        button.performClick(nil)
        try await wait { button.title == "Check connection again" && button.isEnabled }
        XCTAssertFalse(button.isHidden); XCTAssertTrue(remote.isEnabled)
        let text = stack.arrangedSubviews.compactMap { $0 as? NSTextField }.map(\.stringValue).joined(separator: "\n")
        XCTAssertTrue(text.contains("could not be verified"))
        XCTAssertFalse(text.contains("Amplifier is already running")); XCTAssertFalse(text.contains("Amplifier is ready"))
        XCTAssertEqual(probe.count("trust"), 1)
    }
    @MainActor func testRetainedLoopbackHTTPReadyWindowSkipsTrustWithoutClaimingTLS() async throws {
        _ = NSApplication.shared
        for browserOnly in [false, true] {
            let fixture = try fixture(), probe = SetupProbe()
            var reply = try XCTUnwrap(JSONSerialization.jsonObject(with:
                fixture.discovery(kind: "consumer", status: "ready")) as? [String: Any])
            reply["network"] = ["mode": "retained-loopback-http", "origin": "http://127.0.0.1:8941"]
            let data = try JSONSerialization.data(withJSONObject: reply)
            let controller = HostSetupWindow(browserOnly: browserOnly,
                discoverer: { try HostSetupDiscovery(data: data, destination: fixture.root) },
                preparer: { _ in XCTFail("Completed adoption keeps its updater"); throw HostSetupError.invalidPackage },
                browserTrust: { _, _ in probe.record("trust"); XCTFail("HTTP must not import or verify a CA") },
                connect: { origin in XCTAssertEqual(origin, "http://127.0.0.1:8941"); probe.record("connect") })
            let (window, button, _, stack) = try controls(controller)
            try await wait { button.title == (browserOnly ? "Open Amplifier" : "Continue") && button.isEnabled }
            let text = stack.arrangedSubviews.compactMap { $0 as? NSTextField }.map(\.stringValue).joined(separator: "\n")
            XCTAssertTrue(text.contains("Amplifier is ready")); XCTAssertFalse(text.lowercased().contains("secure"))
            XCTAssertEqual(probe.count("trust"), 0)
            if !browserOnly {
                button.performClick(nil)
                XCTAssertEqual(probe.count("connect"), 1)
            }
            window.close()
        }
    }
}

private final class SetupProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded = [String]()
    var actions: [String] { lock.lock(); defer { lock.unlock() }; return recorded }
    func record(_ action: String) { lock.lock(); defer { lock.unlock() }; recorded.append(action) }
    func count(_ action: String) -> Int { actions.filter { $0 == action }.count }
}

private final class SetupFixture: @unchecked Sendable {
    let directory: URL
    let root: URL
    let support: URL
    let original: URL
    let manifest = Data("synthetic selected manifest".utf8)
    var operation: [String: Any] { ["id": String(repeating: "b", count: 32), "root": root.path] }
    init() throws {
        directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("Amplifier-setup-test-" + UUID().uuidString)
        root = directory.appendingPathComponent("new-consumer")
        support = directory.appendingPathComponent("support")
        original = directory.appendingPathComponent("retained-chat")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try Data("retained chat and Stop".utf8).write(to: original)
        let archive = Data("synthetic selected ZIP".utf8)
        func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
        try archive.write(to: support.appendingPathComponent("host.zip"))
        try manifest.write(to: support.appendingPathComponent("host.manifest.json"))
        let selection: [String: Any] = ["schema_version": 1, "version": "1.2.3", "source": String(repeating: "a", count: 40),
            "target": HostSetupRunner.target, "asset_name": "amplifier-unified-1.2.3-\(HostSetupRunner.target).zip",
            "archive_sha256": digest(archive), "manifest_sha256": digest(manifest)]
        try JSONSerialization.data(withJSONObject: selection).write(to: support.appendingPathComponent("delivery.json"))
    }
    func unpack(_ args: [String]) throws {
        let extracted = URL(fileURLWithPath: args.last!)
        try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
        try manifest.write(to: extracted.appendingPathComponent("bundle.json"))
    }
    func discovery(kind: String = "script", status: String = "discovered", selection: [String: Any] = ["identity": "opaque"],
                   includeOperation: Bool = false, canActivate: Bool = false, canStart: Bool = false,
                   canRepair: Bool = false) throws -> Data {
        var value: [String: Any] = ["schemaVersion": 1, "ok": true, "kind": kind, "status": status, "root": root.path,
            "selection": ["script", "fresh"].contains(kind) || canRepair ? selection : NSNull(),
            "canActivate": canActivate, "canStart": canStart, "canRepair": canRepair]
        if includeOperation { value["operation"] = operation; value.removeValue(forKey: "selection") }
        if status == "ready" { value.merge(ready()) { _, new in new } }
        return try JSONSerialization.data(withJSONObject: value)
    }
    private func ready() -> [String: Any] {
        ["home": directory.appendingPathComponent("retained-home").path,
         "launcher": root.appendingPathComponent("bin/amplifier").path,
         "service": ["requested": true, "registered": true, "ready": true],
         "network": ["origin": "https://localhost:8941", "caFingerprint": Array(repeating: "AB", count: 32).joined(separator: ":")]]
    }
    func result(_ status: String, canActivate: Bool = false, canStart: Bool = false, id: String? = nil) throws -> Data {
        var value: [String: Any] = ["schemaVersion": 1, "ok": true, "status": status, "root": root.path,
                                  "operation": id.map { ["id": $0, "root": root.path] } ?? operation,
                                  "canActivate": canActivate, "canStart": canStart]
        if status == "ready" { value.merge(ready()) { _, new in new } }
        return try JSONSerialization.data(withJSONObject: value)
    }
}
#endif
