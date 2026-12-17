import Foundation

/// Persisted identity and layout of a past workspace window so it can be
/// rehydrated with its original retained-view IDs (`window.amplifierView.id`)
/// and screen frame. Private chat content, URLs, cookies and credentials stay
/// in the browser's origin-scoped storage.
public struct SavedWorkspaceWindow: Codable, Equatable, Identifiable {
    public let id: String
    public var window: WorkspaceWindowState
    public var label: String?
    public let closedAt: Date

    public init(id: String = UUID().uuidString.lowercased(),
                window: WorkspaceWindowState,
                label: String? = nil,
                closedAt: Date = Date()) {
        self.id = id
        self.window = window
        self.label = label.flatMap {
            let trimmed = NoticeText.plain($0, limit: 80)
            return trimmed.isEmpty ? nil : trimmed
        }
        self.closedAt = closedAt
    }

    public var valid: Bool {
        guard UUID(uuidString: id) != nil,
              window.valid,
              !window.reset,
              !window.views.isEmpty else { return false }
        let viewIDs = window.views.map(\.id)
        return viewIDs.allSatisfy(ViewRestartReceipt.identifier)
            && Set(viewIDs).count == viewIDs.count
    }

    public var activeView: WorkspaceViewState? {
        if let activeID = window.activeViewID {
            return window.views.first { $0.id == activeID }
        }
        return window.views.first
    }

    public var viewIDs: Set<String> { Set(window.views.map(\.id)) }

    public func activeDestination(in services: [RegisteredService]) -> WorkspaceDestination? {
        activeView?.destination(in: services)
    }

    public func activeService(in services: [RegisteredService]) -> RegisteredService? {
        guard let destination = activeDestination(in: services) else { return nil }
        return services.first { destination.matches($0) }
    }

    /// Returns a validated copy containing only views whose saved registration
    /// and host identity still match and whose view IDs are not already open.
    /// Never silently substitutes another computer when the active view is gone.
    public func retained(in services: [RegisteredService],
                         excludingViewIDs activeOpen: Set<String> = []) -> SavedWorkspaceWindow? {
        guard valid, let primary = activeView else { return nil }
        guard !activeOpen.contains(primary.id),
              primary.destination(in: services) != nil else { return nil }
        let keptViews = window.views.filter { view in
            !activeOpen.contains(view.id) && view.destination(in: services) != nil
        }
        guard !keptViews.isEmpty, keptViews.contains(where: { $0.id == primary.id }) else { return nil }
        let keptWindow = WorkspaceWindowState(
            views: keptViews,
            activeViewID: primary.id,
            x: window.x, y: window.y, width: window.width, height: window.height,
            reset: false,
            settings: nil
        )
        return SavedWorkspaceWindow(id: id, window: keptWindow, label: label, closedAt: closedAt)
    }

    /// Human-readable label for File -> Recent Windows.
    public func menuTitle(in services: [RegisteredService]) -> String {
        let baseName: String
        if let service = activeService(in: services) {
            let duplicate = services.filter { $0.displayName == service.displayName }.count > 1
            baseName = duplicate ? "\(service.displayName) (\(service.address))" : service.displayName
        } else {
            baseName = "Amplifier"
        }
        let extraCount = max(0, window.views.filter { $0.destination(in: services) != nil }.count - 1)
        let suffix = extraCount > 0 ? " (+\(extraCount))" : ""
        if let label, !label.isEmpty, label.caseInsensitiveCompare(baseName) != .orderedSame {
            return "\(baseName) — \(label)\(suffix)"
        }
        return baseName + suffix
    }

    /// Strips redundant app/host branding suffixes from a web page title so the
    /// Recent Windows menu shows concise chat/workspace context.
    public static func cleanLabel(_ raw: String?, serviceName: String) -> String? {
        guard let raw else { return nil }
        var value = NoticeText.plain(raw, limit: 120)
        guard !value.isEmpty else { return nil }

        let separators = [" - ", " — ", " – "]
        for sep in separators {
            if let range = value.range(of: sep, options: .backwards) {
                let tail = String(value[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                if tail.caseInsensitiveCompare("Amplifier") == .orderedSame
                    || tail.lowercased().hasPrefix("amplifier · ")
                    || tail.lowercased().hasPrefix("amplifier - ")
                    || (!serviceName.isEmpty && tail.caseInsensitiveCompare(serviceName) == .orderedSame) {
                    value = String(value[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
                    break
                }
            }
        }

        value = NoticeText.plain(value, limit: 80)
        let lower = value.lowercased()
        if value.isEmpty
            || lower == "amplifier"
            || lower == "sign in"
            || lower.hasPrefix("amplifier · ")
            || lower.hasPrefix("amplifier — ")
            || lower.hasPrefix("amplifier - ")
            || (!serviceName.isEmpty && value.caseInsensitiveCompare(serviceName) == .orderedSame) {
            return nil
        }
        return value
    }
}

/// Persisted window restoration and File -> Recent Windows history.
public struct WorkspaceWindowHistory: Codable, Equatable {
    public static let defaultsKey = "workspaceWindowHistory.v1"
    public static let maxRecent = 15

    public var version = 1
    /// Last non-empty snapshot of open workspace windows (back-to-front order so
    /// restoring brings the previously frontmost window to the top).
    public var lastOpen: [SavedWorkspaceWindow] = []
    /// Most recently closed/past workspace windows (most recent first).
    public var recent: [SavedWorkspaceWindow] = []

    public init(lastOpen: [SavedWorkspaceWindow] = [], recent: [SavedWorkspaceWindow] = []) {
        self.lastOpen = lastOpen
        self.recent = recent
    }

    public static func load(from defaults: UserDefaults) -> WorkspaceWindowHistory {
        guard let data = defaults.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(WorkspaceWindowHistory.self, from: data),
              decoded.version == 1 else {
            return WorkspaceWindowHistory()
        }
        return WorkspaceWindowHistory(
            lastOpen: deduplicate(decoded.lastOpen),
            recent: Array(deduplicate(decoded.recent).prefix(maxRecent))
        )
    }

    public func save(to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }

    /// Updates `lastOpen` with the current open workspace windows (back-to-front).
    /// Ignores an empty snapshot so closing the final window preserves the last
    /// restorable session for Reopen Last Windows.
    public mutating func recordOpenSnapshot(_ openWindows: [SavedWorkspaceWindow]) {
        let valid = Self.deduplicate(openWindows)
        guard !valid.isEmpty else { return }
        lastOpen = valid
    }

    /// Records a single closed window at the top of `recent`, deduplicating any
    /// previous entry sharing its ID or retained view IDs.
    public mutating func recordClosed(_ entry: SavedWorkspaceWindow) {
        guard entry.valid else { return }
        let ids = entry.viewIDs
        recent.removeAll { existing in
            existing.id == entry.id || !existing.viewIDs.isDisjoint(with: ids)
        }
        recent.insert(entry, at: 0)
        if recent.count > Self.maxRecent {
            recent.removeSubrange(Self.maxRecent...)
        }
    }

    /// Captures open windows (back-to-front) on quit: saves them as `lastOpen`
    /// and also pushes them into `recent` so the frontmost window lands at the top.
    public mutating func recordQuit(openWindows: [SavedWorkspaceWindow]) {
        let valid = Self.deduplicate(openWindows)
        guard !valid.isEmpty else { return }
        lastOpen = valid
        for entry in valid {
            recordClosed(entry)
        }
    }

    public mutating func removeRecent(id: String) {
        recent.removeAll { $0.id == id }
    }

    public mutating func clearRecent() {
        recent.removeAll()
    }

    /// Valid windows from `lastOpen` for the current registrations, excluding
    /// any view IDs already open in live windows.
    public func restorableLastOpen(in services: [RegisteredService],
                                   excludingViewIDs activeOpen: Set<String> = []) -> [SavedWorkspaceWindow] {
        var seen = activeOpen
        return lastOpen.compactMap { entry in
            guard let retained = entry.retained(in: services, excludingViewIDs: seen) else { return nil }
            seen.formUnion(retained.viewIDs)
            return retained
        }
    }

    /// Valid windows from `recent` (most recent first) for the current
    /// registrations, excluding any view IDs already open in live windows.
    public func restorableRecent(in services: [RegisteredService],
                                 excludingViewIDs activeOpen: Set<String> = []) -> [SavedWorkspaceWindow] {
        var seen = activeOpen
        return recent.compactMap { entry in
            guard let retained = entry.retained(in: services, excludingViewIDs: seen) else { return nil }
            seen.formUnion(retained.viewIDs)
            return retained
        }
    }

    /// Targets for File -> Reopen Last Windows (Shift-Cmd-T):
    /// 1. Unopened windows from `lastOpen` (if any),
    /// 2. Otherwise the most recently closed unopened window from `recent` (if any).
    public func reopenTargets(in services: [RegisteredService],
                              excludingViewIDs activeOpen: Set<String> = []) -> [SavedWorkspaceWindow] {
        let missingLast = restorableLastOpen(in: services, excludingViewIDs: activeOpen)
        if !missingLast.isEmpty { return missingLast }
        if let latestClosed = restorableRecent(in: services, excludingViewIDs: activeOpen).first {
            return [latestClosed]
        }
        return []
    }

    private static func deduplicate(_ entries: [SavedWorkspaceWindow]) -> [SavedWorkspaceWindow] {
        var seenIDs = Set<String>()
        var seenViews = Set<String>()
        var result: [SavedWorkspaceWindow] = []
        for entry in entries where entry.valid {
            guard !seenIDs.contains(entry.id), entry.viewIDs.isDisjoint(with: seenViews) else { continue }
            seenIDs.insert(entry.id)
            seenViews.formUnion(entry.viewIDs)
            result.append(entry)
        }
        return result
    }
}
