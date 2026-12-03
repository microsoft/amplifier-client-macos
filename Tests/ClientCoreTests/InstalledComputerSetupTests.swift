#if os(macOS)
import Foundation
import Darwin
import XCTest
@testable import ClientCore

final class InstalledComputerSetupTests: XCTestCase {
    private let requestID = "769651aa-273c-49b4-92a7-ea16dfd17ee8"

    private func input(enabled: Bool = true) throws -> (URL, InstalledAppHandoff) {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("Amplifier-computer-choice-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let installation = try ManagedLocalInstallation(root: "/example/install", home: "/example/data",
                                                       origin: "https://localhost:8941")
        let operation = HostSetupOperation(id: String(repeating: "a", count: 32), root: installation.root)
        let setup = InstalledComputerSetup(operation: operation, enabled: enabled, requestId: requestID)
        return (directory.appendingPathComponent("installed-computer.json"),
                try InstalledAppHandoff(installation, computerSetup: setup))
    }
    private func result(_ input: InstalledAppHandoff, status: String = "completed", ready: Bool = true,
                        changes: [String: Any] = [:]) throws -> InstalledComputerSetupResult {
        let target = input.installation
        let object: [String: Any] = [
            "schemaVersion": 1, "action": "local-computer", "requestId": requestID,
            "installation": ["root": target.root, "home": target.home, "origin": target.origin],
            "status": status, "ready": ready, "message": "This Mac can be checked in Computers."
        ]
        return try InstalledComputerSetupResult(data: JSONSerialization.data(withJSONObject:
            object.merging(changes) { _, new in new }), installation: target, requestId: requestID)
    }

    func testOnlySavedEnabledChoiceAdmitsConnectAndLostReplyOnlyObserves() throws {
        let (file, input) = try input()
        XCTAssertThrowsError(try input.admitComputerSetup(at: file), "Creating a choice is not admission")
        try input.saveFreshChoice(at: file)
        try input.removeAfterRegistration(at: file)
        let first = try input.admitComputerSetup(at: file)
        XCTAssertEqual(first.mode, .connect)
        XCTAssertEqual(first.handoff.computerSetup?.phase, .submitted)
        XCTAssertEqual(try InstalledAppHandoff.pending(at: file), first.handoff,
                       "Submitted is durable before the caller can send")
        let reopened = try XCTUnwrap(InstalledAppHandoff.pending(at: file))
        XCTAssertEqual(try reopened.admitComputerSetup(at: file).mode, .observe)
        XCTAssertEqual(try input.admitComputerSetup(at: file).mode, .observe,
                       "An older in-memory caller cannot repeat Connect")
        XCTAssertThrowsError(try input.computerSetup!.request(installation: input.installation, mode: .connect))
        let request = try XCTUnwrap(JSONSerialization.jsonObject(with:
            first.handoff.computerSetup!.request(installation: input.installation, mode: .connect)) as? [String: Any])
        XCTAssertEqual(Set(request.keys), ["schemaVersion", "action", "operation", "home", "origin", "requestId", "mode"])
        XCTAssertEqual(request["mode"] as? String, "connect")
        XCTAssertEqual(request["requestId"] as? String, requestID)
        XCTAssertEqual(request["home"] as? String, input.installation.home)
        XCTAssertNil(request["requestPermissions"])
    }

    func testDeclinedChoiceNeverAdmitsAndFinishesAtRegistration() throws {
        let (file, input) = try input(enabled: false)
        try input.saveFreshChoice(at: file)
        XCTAssertThrowsError(try input.admitComputerSetup(at: file))
        try input.removeAfterRegistration(at: file)
        XCTAssertNil(try InstalledAppHandoff.pending(at: file))
    }

    func testRepairAndRegistrationCannotReplaceSavedDecisionOrSubmittedRequest() throws {
        for enabled in [false, true] {
            let (file, input) = try input(enabled: enabled)
            let registration = InstalledAppHandoff(input.installation)
            try registration.save(to: file)
            try input.saveFreshChoice(at: file)
            try registration.save(to: file)
            XCTAssertEqual(try InstalledAppHandoff.pending(at: file), input)
            XCTAssertThrowsError(try registration.removeAfterRegistration(at: file))
            let changed = try InstalledAppHandoff(input.installation, computerSetup:
                InstalledComputerSetup(operation: input.computerSetup!.operation, enabled: !enabled))
            XCTAssertThrowsError(try changed.saveFreshChoice(at: file))
            if enabled {
                let sent = try input.admitComputerSetup(at: file).handoff
                try registration.save(to: file)
                XCTAssertEqual(try InstalledAppHandoff.pending(at: file), sent)
                XCTAssertThrowsError(try input.saveFreshChoice(at: file))
            }
        }
    }

    func testChangedOperationOrRequestCannotConsumeOrReplaceOriginal() throws {
        let (file, input) = try input()
        try input.saveFreshChoice(at: file)
        let before = try Data(contentsOf: file)
        for (operation, request) in [
            (HostSetupOperation(id: String(repeating: "b", count: 32), root: input.installation.root), requestID),
            (input.computerSetup!.operation, UUID().uuidString.lowercased())
        ] {
            let other = try InstalledAppHandoff(input.installation, computerSetup:
                InstalledComputerSetup(operation: operation, enabled: true, requestId: request))
            XCTAssertThrowsError(try other.admitComputerSetup(at: file))
            XCTAssertThrowsError(try other.saveFreshChoice(at: file))
            XCTAssertEqual(try Data(contentsOf: file), before)
        }
    }

    func testOnlyExactCompletedAndReadyReceiptRemovesSubmittedInput() throws {
        let (file, input) = try input()
        try input.saveFreshChoice(at: file)
        let sent = try input.admitComputerSetup(at: file).handoff
        for (status, ready) in [("running", false), ("completed", false), ("unknown", false),
                                ("unknown", true), ("unavailable", false)] {
            try sent.removeAfterComputerSetup(result(sent, status: status, ready: ready), at: file)
            XCTAssertEqual(try InstalledAppHandoff.pending(at: file), sent, status)
        }
        try sent.removeAfterComputerSetup(result(sent), at: file)
        XCTAssertNil(try InstalledAppHandoff.pending(at: file))
    }

    func testSameFileLockRefusesConcurrentAdmissionWithoutChangingTheIntent() throws {
        let (file, input) = try input()
        try input.saveFreshChoice(at: file)
        let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        defer { close(descriptor) }
        XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)
        XCTAssertThrowsError(try input.admitComputerSetup(at: file))
        XCTAssertEqual(try InstalledAppHandoff.pending(at: file), input)
        XCTAssertEqual(flock(descriptor, LOCK_UN), 0)
        XCTAssertEqual(try input.admitComputerSetup(at: file).mode, .connect)
    }

    func testCanonicalRequestIdentityAndExactOperationAreRequired() throws {
        let (_, input) = try input()
        for request in [requestID.uppercased(), "{" + requestID + "}", "not-a-uuid", requestID + "\n"] {
            XCTAssertThrowsError(try InstalledAppHandoff(input.installation, computerSetup:
                InstalledComputerSetup(operation: input.computerSetup!.operation, enabled: true, requestId: request)))
        }
        for operation in [HostSetupOperation(id: String(repeating: "a", count: 32), root: "/other/install"),
                          HostSetupOperation(id: String(repeating: "a", count: 32) + "\n", root: input.installation.root)] {
            XCTAssertThrowsError(try InstalledAppHandoff(input.installation, computerSetup:
                InstalledComputerSetup(operation: operation, enabled: true, requestId: requestID)))
        }
    }

    func testResponseIsClosedAndReadinessDoesNotRewriteOriginalUnknown() throws {
        let (_, input) = try input()
        let unknown = try result(input, status: "unknown", ready: true)
        XCTAssertEqual(unknown.status, .unknown); XCTAssertTrue(unknown.ready)
        let target = input.installation
        let changes: [[String: Any]] = [
            ["requestId": UUID().uuidString.lowercased()], ["schemaVersion": true], ["schemaVersion": 2],
            ["action": "connect"], ["status": "success"], ["ready": 1], ["extra": true],
            ["message": ""], ["message": String(repeating: "x", count: 4097)],
            ["installation": ["root": "/other", "home": target.home, "origin": target.origin]],
            ["installation": ["root": target.root, "home": target.home, "origin": target.origin, "permission": true]],
            ["installation": ["root": target.root, "home": target.home, "origin": target.origin + "/"]]
        ]
        for change in changes { XCTAssertThrowsError(try result(input, changes: change)) }
        XCTAssertThrowsError(try result(input, status: "unavailable", ready: true))
    }

    func testMalformedSavedChoiceCannotBecomePermissionOrAReplayedRequest() throws {
        for failure in ["request", "operation", "extra", "phase", "declined-submitted"] {
            let (file, input) = try input()
            try input.saveFreshChoice(at: file)
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            var setup = try XCTUnwrap(object["computerSetup"] as? [String: Any])
            switch failure {
            case "request": setup["requestId"] = requestID.uppercased()
            case "operation": setup["operation"] = ["id": String(repeating: "a", count: 32), "root": "/other/root"]
            case "extra": setup["requestPermissions"] = true
            case "phase": setup["phase"] = "retry"
            default: setup["choice"] = "declined"; setup["phase"] = "submitted"
            }
            object["computerSetup"] = setup
            try JSONSerialization.data(withJSONObject: object).write(to: file)
            XCTAssertThrowsError(try InstalledAppHandoff.pending(at: file), failure)
            XCTAssertThrowsError(try input.admitComputerSetup(at: file), failure)
        }
    }
}
#endif
