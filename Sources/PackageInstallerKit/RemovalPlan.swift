import Foundation

/// The canonical host owner chooses paths and retains the removal operation.
/// Native code displays this exact offer; it never discovers deletion targets.
public struct RemovalPlan: Sendable, Equatable {
    public let token, root, home, identity, message, deleteDataMessage: String
    public let softwarePaths, dataPaths, retainedPaths: [String]
    public let canDeleteData: Bool

    public init(data: Data, root: String, home: String) throws {
        let value = try BootstrapFrame.object(data)
        guard BootstrapFrame.schema(value), Set(value.keys) == [
            "schemaVersion", "event", "token", "ok", "kind", "status", "action", "root", "home", "plan",
            "canRemove", "deleteData", "canDeleteData", "softwarePaths", "dataPaths", "retainedPaths",
            "scope", "nativeApplicationRemoved", "message", "deleteDataMessage"],
            value["event"] as? String == "plan", value["kind"] as? String == "consumer",
            value["status"] as? String == "planned", value["action"] as? String == "remove",
            value["scope"] as? String == "per-user-host", value["root"] as? String == root,
            value["home"] as? String == home, Self.path(root), Self.path(home),
            BootstrapFrame.boolean(value["ok"]) == true, BootstrapFrame.boolean(value["canRemove"]) == true,
            BootstrapFrame.boolean(value["deleteData"]) == false,
            BootstrapFrame.boolean(value["nativeApplicationRemoved"]) == false,
            let token = value["token"] as? String, token.utf8.count == 32,
            token.range(of: "^[a-f0-9]{32}$", options: .regularExpression) != nil,
            let plan = value["plan"] as? [String: Any], Set(plan.keys) == ["schemaVersion", "identity"],
            BootstrapFrame.schema(plan), let identity = plan["identity"] as? String, BootstrapConfiguration.hash(identity),
            let message = value["message"] as? String, BootstrapFrame.message(message),
            let detail = value["deleteDataMessage"] as? String, BootstrapFrame.message(detail),
            let canDeleteData = BootstrapFrame.boolean(value["canDeleteData"]),
            let software = value["softwarePaths"] as? [String], let data = value["dataPaths"] as? [String],
            let retained = value["retainedPaths"] as? [String], !retained.isEmpty,
            [software, data, retained].allSatisfy({ $0.count <= 1024 && $0.allSatisfy(Self.path) }),
            canDeleteData == !data.isEmpty else { throw BootstrapFrame.invalid }
        self.token = token; self.root = root; self.home = home; self.identity = identity
        self.message = message; deleteDataMessage = detail; self.canDeleteData = canDeleteData
        softwarePaths = software; dataPaths = data; retainedPaths = retained
    }
    static func path(_ value: String) -> Bool {
        value.hasPrefix("/") && value != "/" && value.utf8.count <= 4096 &&
            !value.unicodeScalars.contains { $0.value < 32 || $0.value == 127 } &&
            URL(fileURLWithPath: value).standardizedFileURL.path == value
    }
    public enum Decision: Sendable, Equatable { case keepData, deleteLocalRecords, cancel }
    func data(for decision: Decision) throws -> Data {
        var value: [String: Any] = ["schemaVersion": 1, "token": token,
                                   "decision": decision == .cancel ? "cancel" : "confirm"]
        if decision != .cancel {
            guard decision != .deleteLocalRecords || canDeleteData else { throw BootstrapFrame.invalid }
            value["deleteData"] = decision == .deleteLocalRecords
            if decision == .deleteLocalRecords { value["deleteDataConfirmation"] = identity }
        }
        var result = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]); result.append(10)
        return result
    }
}

public struct RemovalResult: Sendable {
    public let root, message: String
    public let removed, dataRemoved: Bool
    public let operationID: String
    public init(data: Data, root: String) throws {
        let value = try BootstrapFrame.object(data)
        guard BootstrapFrame.schema(value), value["kind"] as? String == "consumer",
              value["operationType"] as? String == "remove", value["scope"] as? String == "per-user-host",
              value["root"] as? String == root, BootstrapFrame.boolean(value["nativeApplicationRemoved"]) == false,
              BootstrapFrame.boolean(value["canActivate"]) == false, BootstrapFrame.boolean(value["canStart"]) == false,
              let status = value["status"] as? String, ["removed", "unknown"].contains(status),
              let removed = BootstrapFrame.boolean(value["softwareRemoved"]), removed == (status == "removed"),
              BootstrapFrame.boolean(value["ok"]) == removed,
              let dataRemoved = BootstrapFrame.boolean(value["dataRemoved"]), !dataRemoved || removed,
              let dataPaths = value["dataPaths"] as? [String], dataPaths.count <= 1024,
              dataPaths.allSatisfy(RemovalPlan.path), !dataRemoved || !dataPaths.isEmpty,
              let operation = value["operation"] as? [String: Any], Set(operation.keys) == ["id", "root"],
              operation["root"] as? String == root, let id = operation["id"] as? String, id.utf8.count == 32,
              id.range(of: "^[a-f0-9]{32}$", options: .regularExpression) != nil,
              let message = value["message"] as? String, BootstrapFrame.message(message) else { throw BootstrapFrame.invalid }
        self.root = root; self.message = message; self.removed = removed; self.dataRemoved = dataRemoved; operationID = id
    }
}
