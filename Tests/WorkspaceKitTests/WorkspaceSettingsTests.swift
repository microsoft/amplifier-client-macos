#if os(macOS)
import XCTest
import Foundation
@testable import WorkspaceKit

final class WorkspaceSettingsTests: XCTestCase {
    func testSilentUpdateCheckIsRevisionBoundAndCannotNameAnotherTarget() {
        XCTAssertNotNil(WorkspaceSettingsRequest.read("update-check-silent", arguments: ["revision": 1]))
        XCTAssertNil(WorkspaceSettingsRequest.read("update-check-silent", arguments: [:]))
        XCTAssertNil(WorkspaceSettingsRequest.read("update-check-silent", arguments: ["revision": true]))
        XCTAssertNil(WorkspaceSettingsRequest.read("update-check-silent", arguments: ["revision": 1, "url": "https://other.example.test"]))
        XCTAssertNil(WorkspaceSettingsRequest.read("update-check-silent", arguments: ["revision": 1, "root": "/another-installation"]))
    }
    func testClosedSettingsRequestsRefuseCommandsCredentialsAndExtraTargets() {
        XCTAssertNotNil(WorkspaceSettingsRequest.read("service-stop", arguments: ["revision": 1]))
        XCTAssertNotNil(WorkspaceSettingsRequest.read("connection-open", arguments: ["revision": 1, "id": "saved-connection"]))
        XCTAssertNil(WorkspaceSettingsRequest.read("run", arguments: ["revision": 1, "command": "echo example"]))
        XCTAssertNil(WorkspaceSettingsRequest.read("service-stop", arguments: ["revision": 1, "root": "/another-installation"]))
        XCTAssertNil(WorkspaceSettingsRequest.read("connection-add", arguments: ["revision": 1, "token": "synthetic-secret"]))
        XCTAssertNil(WorkspaceSettingsRequest.read("connection-open", arguments: ["revision": 1, "url": "https://other.example.test"]))
        let invalidRevisions: [Any] = [true, -1, 1.2, "1", NSNumber(value: Double.infinity), 9007199254740992]
        for invalid in invalidRevisions {
            XCTAssertNil(WorkspaceSettingsRequest.read("service-stop", arguments: ["revision": invalid]))
        }
    }
    func testPreferencesUseOnlyExistingTypedChoices() {
        XCTAssertNotNil(WorkspaceSettingsRequest.read("preference", arguments: ["revision": 1, "key": "tempoEnabled", "value": true]))
        XCTAssertNotNil(WorkspaceSettingsRequest.read("preference", arguments: ["revision": 1, "key": "tempoFinish", "value": "dark"]))
        XCTAssertNil(WorkspaceSettingsRequest.read("preference", arguments: ["revision": 1, "key": "tempoEnabled", "value": 1]))
        XCTAssertNil(WorkspaceSettingsRequest.read("preference", arguments: ["revision": 1, "key": "tempoFinish", "value": "unknown"]))
        XCTAssertNil(WorkspaceSettingsRequest.read("preference", arguments: ["revision": 1, "key": "credential", "value": "secret"]))
        XCTAssertNil(WorkspaceSettingsRequest.read("update-automatic", arguments: ["revision": 1, "value": "true"]))
    }
}
#endif
