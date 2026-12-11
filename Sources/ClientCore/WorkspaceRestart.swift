import Foundation
import CoreFoundation

/// Native remembers presentation identities only. The web client's existing
/// origin-scoped storage owns drafts, reading positions and uncertain requests.
public struct WorkspaceViewState: Codable, Equatable {
    public let id, registrationID, profileKey: String
    public let hostIdentity: String?
    public init(id: String, destination: WorkspaceDestination) {
        self.id = id; registrationID = destination.serviceID
        profileKey = destination.profileKey; hostIdentity = destination.hostIdentity
    }
    public func destination(in services: [RegisteredService]) -> WorkspaceDestination? {
        guard ViewRestartReceipt.identifier(id),
              let service = services.first(where: { $0.id == registrationID }),
              let destination = try? WorkspaceDestination(service: service),
              destination.profileKey == profileKey,
              hostIdentity == nil || destination.hostIdentity == hostIdentity else { return nil }
        return destination
    }
}

public struct WorkspaceWindowState: Codable, Equatable {
    public var views: [WorkspaceViewState]
    public var activeViewID: String?
    public let x, y, width, height: Double
    public let reset: Bool
    public let settings: String?
    public init(views: [WorkspaceViewState], activeViewID: String?, x: Double, y: Double,
                width: Double, height: Double, reset: Bool = false, settings: String? = nil) {
        self.views = views; self.activeViewID = activeViewID
        self.x = x; self.y = y; self.width = width; self.height = height
        self.reset = reset; self.settings = settings
    }
    var valid: Bool {
        [x, y, width, height].allSatisfy(\.isFinite) && width >= 620 && height >= 440
            && (activeViewID == nil || views.contains { $0.id == activeViewID })
            && Set(views.map(\.profileKey)).count == views.count
            && (settings == nil || WorkspaceSettingsSection(rawValue: settings!) != nil)
    }
}

public struct WorkspaceRestartState: Codable, Equatable {
    public static let defaultsKey = "workspaceRestart.v1"
    public let requestID: String
    public let windows: [WorkspaceWindowState]
    public init(requestID: String, windows: [WorkspaceWindowState]) {
        self.requestID = requestID; self.windows = windows
    }
    public var valid: Bool {
        let ids = windows.flatMap(\.views).map(\.id)
        return ViewRestartReceipt.identifier(requestID) && windows.allSatisfy(\.valid)
            && ids.allSatisfy(ViewRestartReceipt.identifier) && Set(ids).count == ids.count
    }
    public func matches(_ services: [RegisteredService]) -> Bool {
        valid && windows.flatMap(\.views).allSatisfy { $0.destination(in: services) != nil }
    }
    public func retained(in services: [RegisteredService]) -> [WorkspaceWindowState] {
        guard valid else { return [] }
        return windows.compactMap { window in
            var retained = window
            retained.views = window.views.filter { $0.destination(in: services) != nil }
            if !window.views.isEmpty && retained.views.isEmpty { return nil }
            if !retained.views.contains(where: { $0.id == window.activeViewID }) {
                retained.activeViewID = nil // Never silently substitute another computer.
            }
            return retained
        }
    }
}

public enum ViewRestartReceipt {
    public enum Reason: String, CaseIterable {
        case notReady = "not-ready", unsavedEditor = "unsaved-editor", localEffect = "local-effect"
        case storageUnavailable = "storage-unavailable", preparationFailed = "preparation-failed", cancelled
    }
    public enum Readiness: Equatable {
        case ready
        case blocked(Reason)
    }
    public static func identifier(_ value: String) -> Bool {
        value.utf8.count == 32 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    public static func read(_ value: Any, viewID: String, requestID: String) -> Readiness? {
        guard identifier(viewID), identifier(requestID), let row = value as? [String: Any],
              Set(row.keys) == ["version", "viewId", "requestId", "ready"]
                || Set(row.keys) == ["version", "viewId", "requestId", "ready", "reason"],
              let version = row["version"] as? NSNumber, CFGetTypeID(version) != CFBooleanGetTypeID(), version == 1,
              row["viewId"] as? String == viewID, row["requestId"] as? String == requestID,
              let boolean = row["ready"] as? NSNumber, CFGetTypeID(boolean) == CFBooleanGetTypeID() else { return nil }
        let ready = boolean.boolValue
        if ready { return row["reason"] == nil ? .ready : nil }
        guard let value = row["reason"] as? String, let reason = Reason(rawValue: value)
        else { return nil }
        return .blocked(reason)
    }
}
