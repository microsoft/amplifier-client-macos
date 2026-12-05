import Foundation
import XCTest
@testable import PackageInstallerKit

final class SoftwareRemovalPlanTests: XCTestCase {
    private let token = String(repeating: "a", count: 32)
    private let otherToken = String(repeating: "b", count: 32)
    private func data(_ fields: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: fields)
    }
    private func offer() throws -> SoftwareRemovalOffer { try SoftwareRemovalOffer(token: token, uid: 501) }
    private func fields<T: Encodable>(_ value: T) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
    }
    private func rejectsMissingAndExtraKeys(_ valid: [String: Any], decode: (Data) throws -> Void) throws {
        for key in valid.keys {
            var missing = valid; missing.removeValue(forKey: key)
            XCTAssertThrowsError(try decode(data(missing)), "Missing \(key) must be refused")
        }
        for extra in ["path", "command", "acknowledged", "otherAccount"] {
            var changed = valid; changed[extra] = true
            XCTAssertThrowsError(try decode(data(changed)), "Unknown \(extra) must be refused")
        }
    }
    func testOfferRoundTripBindsOnlySchemaTokenAndIntendedAccount() throws {
        for uid in [UInt32(501), UInt32(1001)] {
            let original = try SoftwareRemovalOffer(token: token, uid: uid)
            let encoded = try JSONEncoder().encode(original)
            XCTAssertEqual(try SoftwareRemovalOffer(data: encoded), original)
            XCTAssertEqual(Set(try fields(original).keys), ["schemaVersion", "token", "uid"])
            XCTAssertEqual(original.uid, uid)
        }
    }
    func testOfferRefusesMissingOrUnknownFieldsAndChangedSchemaOrAccountType() throws {
        let valid = try fields(offer())
        try rejectsMissingAndExtraKeys(valid) { _ = try SoftwareRemovalOffer(data: $0) }
        let changes: [[String: Any]] = [
            ["schemaVersion": true], ["schemaVersion": 0], ["schemaVersion": 2], ["schemaVersion": 1.5],
            ["schemaVersion": "1"], ["schemaVersion": NSNull()],
            ["uid": true], ["uid": false], ["uid": "501"], ["uid": NSNull()],
            ["uid": 0], ["uid": -1], ["uid": 500], ["uid": 501.5], ["uid": UInt64(UInt32.max) + 1],
            ["token": 1], ["token": true], ["token": NSNull()]
        ]
        for change in changes {
            XCTAssertThrowsError(try SoftwareRemovalOffer(data: data(valid.merging(change) { _, new in new })))
        }
        XCTAssertThrowsError(try SoftwareRemovalOffer(token: token, uid: 0))
        XCTAssertThrowsError(try SoftwareRemovalOffer(token: token, uid: 500))
    }
    func testTokenMustBeExactlyThirtyTwoLowercaseHexCharacters() throws {
        for invalid in ["", String(repeating: "a", count: 31), String(repeating: "a", count: 33),
                        String(repeating: "A", count: 32), String(repeating: "g", count: 32),
                        token + "\n", token + "\r\n", " " + token, token + " ", token + "\u{0}"] {
            XCTAssertThrowsError(try SoftwareRemovalOffer(token: invalid, uid: 501))
            XCTAssertThrowsError(try SoftwareRemovalOffer(data: data(["schemaVersion": 1, "token": invalid, "uid": 501])))
        }
    }
    func testWireReadersRejectMalformedAndOversizedObjects() throws {
        let offer = try offer()
        let decision = SoftwareRemovalDecision(offer: offer, confirmed: true)
        for invalid in [Data(), Data("null".utf8), Data("[]".utf8), Data("true".utf8),
                        Data("{}{}".utf8), Data("{\"schemaVersion\":".utf8), Data(repeating: 32, count: 131_073)] {
            XCTAssertThrowsError(try SoftwareRemovalOffer(data: invalid))
            XCTAssertThrowsError(try SoftwareRemovalDecision(data: invalid, offer: offer))
            XCTAssertThrowsError(try decision.validatePermission(invalid))
            XCTAssertThrowsError(try SoftwareRemovalUserResult(data: invalid, offer: offer, decision: decision))
        }
    }
    func testCancelNeverCarriesOptionalCleanupAndConfirmedChoicesRemainDistinct() throws {
        let offer = try offer()
        for confirmed in [false, true] {
            for clear in [false, true] {
                let decision = SoftwareRemovalDecision(offer: offer, confirmed: confirmed, clearNativeSettings: clear)
                XCTAssertEqual(decision.removeForAllAccounts, confirmed)
                XCTAssertEqual(decision.clearNativeSettings, confirmed && clear)
                XCTAssertEqual(decision.token, offer.token)
                let encoded = try JSONEncoder().encode(decision)
                XCTAssertEqual(try SoftwareRemovalDecision(data: encoded, offer: offer), decision)
                XCTAssertEqual(Set(try fields(decision).keys),
                               ["schemaVersion", "token", "removeForAllAccounts", "clearNativeSettings"])
            }
        }
    }
    func testDecisionRejectsChangedOfferNumericConsentAndContradictoryCancel() throws {
        let offer = try offer()
        let valid = try fields(SoftwareRemovalDecision(offer: offer, confirmed: true))
        try rejectsMissingAndExtraKeys(valid) { _ = try SoftwareRemovalDecision(data: $0, offer: offer) }
        let changes: [[String: Any]] = [
            ["schemaVersion": true], ["schemaVersion": 2], ["token": otherToken], ["token": NSNull()],
            ["removeForAllAccounts": 1], ["removeForAllAccounts": 0], ["removeForAllAccounts": "true"],
            ["removeForAllAccounts": NSNull()], ["clearNativeSettings": 0], ["clearNativeSettings": 1],
            ["clearNativeSettings": "false"], ["clearNativeSettings": NSNull()],
            ["removeForAllAccounts": false, "clearNativeSettings": true]
        ]
        for change in changes {
            XCTAssertThrowsError(try SoftwareRemovalDecision(data: data(valid.merging(change) { _, new in new }), offer: offer))
        }
    }
    func testOnlyConfirmedDecisionCanIssueOrAcceptItsExactPermission() throws {
        let offer = try offer()
        for clear in [false, true] {
            let decision = SoftwareRemovalDecision(offer: offer, confirmed: true, clearNativeSettings: clear)
            let permission = try decision.permission()
            try decision.validatePermission(permission)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: permission) as? [String: Any])
            XCTAssertEqual(Set(object.keys), ["schemaVersion", "token", "proceed"])
            XCTAssertEqual(object["token"] as? String, offer.token)
            XCTAssertEqual(BootstrapFrame.boolean(object["proceed"]), true)
            let cancelled = SoftwareRemovalDecision(offer: offer, confirmed: false)
            XCTAssertThrowsError(try cancelled.permission())
            XCTAssertThrowsError(try cancelled.validatePermission(permission))
        }
    }
    func testPermissionRejectsChangedTokenRefusalNumericBooleanAndExtraAuthority() throws {
        let decision = SoftwareRemovalDecision(offer: try offer(), confirmed: true)
        let valid: [String: Any] = ["schemaVersion": 1, "token": token, "proceed": true]
        try rejectsMissingAndExtraKeys(valid) { try decision.validatePermission($0) }
        let changes: [[String: Any]] = [
            ["schemaVersion": true], ["schemaVersion": 2], ["token": otherToken], ["token": NSNull()],
            ["proceed": false], ["proceed": 1], ["proceed": 0], ["proceed": "true"], ["proceed": NSNull()]
        ]
        for change in changes {
            XCTAssertThrowsError(try decision.validatePermission(data(valid.merging(change) { _, new in new })))
        }
    }
    func testUserResultBindsTheOriginalOfferAndItsConfirmedCleanupChoice() throws {
        let offer = try offer()
        let other = try SoftwareRemovalOffer(token: otherToken, uid: 501)
        for clear in [false, true] {
            let result = SoftwareRemovalUserResult(offer: offer, settingsCleared: clear)
            let encoded = try JSONEncoder().encode(result)
            let decision = SoftwareRemovalDecision(offer: offer, confirmed: true, clearNativeSettings: clear)
            let accepted = try SoftwareRemovalUserResult(data: encoded, offer: offer, decision: decision)
            XCTAssertEqual(accepted.token, offer.token)
            XCTAssertTrue(accepted.ready)
            XCTAssertEqual(accepted.settingsCleared, clear)
            XCTAssertEqual(Set(try fields(result).keys), ["schemaVersion", "token", "ready", "settingsCleared"])
            XCTAssertThrowsError(try SoftwareRemovalUserResult(data: encoded, offer: offer,
                decision: SoftwareRemovalDecision(offer: offer, confirmed: false)))
            XCTAssertThrowsError(try SoftwareRemovalUserResult(data: encoded, offer: offer,
                decision: SoftwareRemovalDecision(offer: other, confirmed: true, clearNativeSettings: clear)))
            XCTAssertThrowsError(try SoftwareRemovalUserResult(data: encoded, offer: offer,
                decision: SoftwareRemovalDecision(offer: offer, confirmed: true, clearNativeSettings: !clear)))
        }
    }
    func testUserResultRequiresClosedFieldsTrueReadyAndRealBooleans() throws {
        let offer = try offer()
        let decision = SoftwareRemovalDecision(offer: offer, confirmed: true)
        let valid = try fields(SoftwareRemovalUserResult(offer: offer, settingsCleared: false))
        try rejectsMissingAndExtraKeys(valid) { _ = try SoftwareRemovalUserResult(data: $0, offer: offer, decision: decision) }
        let changes: [[String: Any]] = [
            ["schemaVersion": true], ["schemaVersion": 2], ["token": otherToken], ["token": NSNull()],
            ["ready": false], ["ready": 1], ["ready": "true"], ["ready": NSNull()],
            ["settingsCleared": true], ["settingsCleared": 0], ["settingsCleared": "false"], ["settingsCleared": NSNull()]
        ]
        for change in changes {
            XCTAssertThrowsError(try SoftwareRemovalUserResult(data: data(valid.merging(change) { _, new in new }),
                                                              offer: offer, decision: decision))
        }
    }
}
