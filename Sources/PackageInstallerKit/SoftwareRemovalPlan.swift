import Foundation

/// Closed public messages; no paths, commands or credentials cross this seam.
public struct SoftwareRemovalOffer: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let token: String
    public let uid: UInt32
    public init(token: String, uid: UInt32) throws {
        guard token.utf8.count == 32, token.range(of: "^[a-f0-9]{32}$", options: .regularExpression) != nil, uid >= 501 else { throw BootstrapFrame.invalid }
        schemaVersion = 1; self.token = token; self.uid = uid
    }
    public init(data: Data) throws {
        let fields = try BootstrapFrame.object(data)
        guard Set(fields.keys) == ["schemaVersion", "token", "uid"], BootstrapFrame.schema(fields),
              let token = fields["token"] as? String, let number = fields["uid"] as? NSNumber,
              String(cString: number.objCType) != "c", number.doubleValue == Double(number.uint32Value) else { throw BootstrapFrame.invalid }
        try self.init(token: token, uid: number.uint32Value)
    }
}

public struct SoftwareRemovalDecision: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let token: String
    public let removeForAllAccounts: Bool
    public let clearNativeSettings: Bool
    public init(offer: SoftwareRemovalOffer, confirmed: Bool, clearNativeSettings: Bool = false) {
        schemaVersion = 1; token = offer.token; removeForAllAccounts = confirmed
        self.clearNativeSettings = confirmed && clearNativeSettings
    }
    public init(data: Data, offer: SoftwareRemovalOffer) throws {
        let fields = try BootstrapFrame.object(data)
        guard Set(fields.keys) == ["schemaVersion", "token", "removeForAllAccounts", "clearNativeSettings"],
              BootstrapFrame.schema(fields), fields["token"] as? String == offer.token,
              let confirmed = BootstrapFrame.boolean(fields["removeForAllAccounts"]),
              let clear = BootstrapFrame.boolean(fields["clearNativeSettings"]), confirmed || !clear else { throw BootstrapFrame.invalid }
        self.init(offer: offer, confirmed: confirmed, clearNativeSettings: clear)
    }
    public func permission() throws -> Data {
        guard removeForAllAccounts else { throw BootstrapFrame.invalid }
        return try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "token": token, "proceed": true])
    }
    public func validatePermission(_ data: Data) throws {
        let fields = try BootstrapFrame.object(data)
        guard removeForAllAccounts, Set(fields.keys) == ["schemaVersion", "token", "proceed"], BootstrapFrame.schema(fields),
              fields["token"] as? String == token, BootstrapFrame.boolean(fields["proceed"]) == true else { throw BootstrapFrame.invalid }
    }
}

public struct SoftwareRemovalUserResult: Codable, Sendable {
    public let schemaVersion: Int
    public let token: String
    public let ready: Bool
    public let settingsCleared: Bool
    public init(offer: SoftwareRemovalOffer, settingsCleared: Bool) {
        schemaVersion = 1; token = offer.token; ready = true; self.settingsCleared = settingsCleared
    }
    public init(data: Data, offer: SoftwareRemovalOffer, decision: SoftwareRemovalDecision) throws {
        let fields = try BootstrapFrame.object(data)
        guard decision.removeForAllAccounts, decision.token == offer.token,
              Set(fields.keys) == ["schemaVersion", "token", "ready", "settingsCleared"], BootstrapFrame.schema(fields),
              fields["token"] as? String == offer.token, BootstrapFrame.boolean(fields["ready"]) == true,
              let cleared = BootstrapFrame.boolean(fields["settingsCleared"]), cleared == decision.clearNativeSettings else { throw BootstrapFrame.invalid }
        self.init(offer: offer, settingsCleared: cleared)
    }
}
