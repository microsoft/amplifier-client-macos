import Foundation
import CoreFoundation

/// Display the installed owner's current result; never turn an old diagnostic
/// or an accepted request into a new failure or a completed installation.
public struct InstalledMaintenance: Sendable {
    public let ready: Bool
    public let title, detail: String
    public let intentID: String?
    public let working, canInstall, current: Bool
    public init(data: Data) throws {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ok = Self.boolean(root["ok"]) else { throw HostSetupError.invalidPackage }
        ready = ok
        let maintenance = root["maintenance"] as? [String: Any] ?? [:]
        let updates = maintenance["updates"] as? [String: Any] ?? [:]
        let status = updates["currentStatus"] as? [String: Any] ?? [:]
        title = String((status["title"] as? String ?? (ok ? "Service is running" : "Service is unavailable")).prefix(200))
        detail = String((status["detail"] as? String ?? "").prefix(1200))
        let intent = updates["applicationIntent"] as? [String: Any]
        intentID = (intent?["id"] as? String).flatMap { ViewRestartReceipt.identifier($0) ? $0 : nil }
        working = ["checking", "staging", "validating", "activating"].contains(updates["phase"] as? String ?? "")
        let noActivation = updates["activation"] == nil || updates["activation"] is NSNull
        // The host's explicit eligibility already excludes replacement/restart
        // records. Do not derive permission from a missing status or old receipt.
        canInstall = ok && !working && noActivation && Self.boolean(updates["canInstall"]) == true
        current = ok && !working && Self.boolean(updates["canInstall"]) == false && status["status"] as? String == "current"
            && Self.boolean(status["actionRequired"]) != true
            && noActivation
    }
    static func boolean(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }
}

public struct InstalledMaintenanceRequest: Codable, Equatable, Sendable {
    public static let defaultsKey = "localUpdateRequest.v1"
    public let id: String
    public let installation: ManagedLocalInstallation
    public init(installation: ManagedLocalInstallation) {
        id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        self.installation = installation
    }
    public func readResult(_ data: Data) throws -> String {
        try Self.result(data, action: "updates.install", id: id)
    }
    /// An unanswered submission belongs to the existing host, not a new local
    /// update ledger. Reopening or clicking again observes it without sending.
    /// Current success or explicit idle eligibility retires it even if a later
    /// check cleared intent. A later human click can make a new request.
    /// Return whether this click began with a pending request, including one
    /// whose admission was just confirmed: that click remains observation-only.
    public static func observePending(in defaults: UserDefaults, installation: ManagedLocalInstallation,
                                      current: InstalledMaintenance) throws -> Bool {
        guard let data = defaults.data(forKey: defaultsKey) else { return false }
        let request = try JSONDecoder().decode(Self.self, from: data)
        guard ViewRestartReceipt.identifier(request.id) else { throw HostSetupError.invalidPackage }
        guard request.installation == installation else {
            // A different selected installation does not depend on this request.
            defaults.removeObject(forKey: defaultsKey); return false
        }
        if current.ready && (current.intentID == request.id || current.current || current.canInstall) {
            defaults.removeObject(forKey: defaultsKey)
        }
        return true
    }
    public func retire(in defaults: UserDefaults) {
        guard let data = defaults.data(forKey: Self.defaultsKey),
              let saved = try? JSONDecoder().decode(Self.self, from: data), saved == self else { return }
        defaults.removeObject(forKey: Self.defaultsKey)
    }
    public static func result(_ data: Data, action: String, id: String? = nil) throws -> String {
        // cli._maintenance flattens the internal status["command"] receipt.
        // Only the public `update --json` result is accepted here.
        guard let row = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ok = InstalledMaintenance.boolean(row["ok"]), row["command"] == nil,
              ["updates.install", "updates.check"].contains(action) else { throw HostSetupError.invalidPackage }
        if !ok && row["status"] as? String == "unavailable" && row["id"] == nil && row["action"] == nil {
            return "unavailable" // The CLI did not send a command.
        }
        guard
              let returnedID = row["id"] as? String, ViewRestartReceipt.identifier(returnedID),
              (id == nil || returnedID == id), row["action"] as? String == action,
              let status = row["status"] as? String, ["accepted", "rejected", "unknown"].contains(status),
              ok == (status == "accepted"),
              InstalledMaintenance.boolean(row["completed"]) == false,
              status == "unknown" ? row["accepted"] is NSNull : InstalledMaintenance.boolean(row["accepted"]) == (status == "accepted")
        else { throw HostSetupError.invalidPackage }
        return status
    }
}
