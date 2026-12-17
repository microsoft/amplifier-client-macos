import Foundation

/// Persisted presentation identity and layout of a past workspace window so it
/// can be rehydrated with its original retained-view IDs (`window.amplifierView.id`)
/// and screen frame. Native Preferences retain only the exact `WorkspaceWindowState`
/// format already used by `WorkspaceRestartState` (opaque view IDs, exact
/// registration/profile bindings, and window frame) plus `savedAt`. Private chat
/// titles, workspace names, drafts, cookies and credentials are never persisted here.
public struct SavedWorkspaceWindow: Codable, Equatable, Identifiable {
    public var window: WorkspaceWindowState
    public let savedAt: Date

    public init(window: WorkspaceWindowState, savedAt: Date = Date()) {
        self.window = window
        self.savedAt = savedAt
    }

    public var id: String { activeView?.id ?? "" }

    public var valid: Bool {
        guard window.valid,
              !window.reset,
              window.settings == nil,
              !window.views.isEmpty,
              let primary = activeView,
              ViewRestartReceipt.identifier(primary.id) else { return false }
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
    /// is still present, unpaused, matches `profileKey` and `hostIdentity`, and
    /// whose view IDs are not already live/retained. Never silently substitutes
    /// another computer when the active view is unavailable.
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
        return SavedWorkspaceWindow(window: keptWindow, savedAt: savedAt)
    }

    /// Returns a copy with views purged for registrations that were removed or
    /// whose profile/hostIdentity changed. Paused registrations are preserved
    /// here (while hidden by `retained(in:)`) so unpausing restores eligibility.
    public func pruned(against services: [RegisteredService]) -> SavedWorkspaceWindow? {
        guard valid, let primary = activeView else { return nil }
        func stillRegistered(_ view: WorkspaceViewState) -> Bool {
            guard ViewRestartReceipt.identifier(view.id),
                  var service = services.first(where: { $0.id == view.registrationID }) else { return false }
            service.paused = false
            guard let destination = try? WorkspaceDestination(service: service) else { return false }
            return destination.profileKey == view.profileKey
                && (view.hostIdentity == nil || destination.hostIdentity == view.hostIdentity)
        }
        guard stillRegistered(primary) else { return nil }
        let keptViews = window.views.filter(stillRegistered)
        guard !keptViews.isEmpty else { return nil }
        let keptWindow = WorkspaceWindowState(
            views: keptViews,
            activeViewID: primary.id,
            x: window.x, y: window.y, width: window.width, height: window.height,
            reset: false,
            settings: nil
        )
        return SavedWorkspaceWindow(window: keptWindow, savedAt: savedAt)
    }

    /// Human-readable label for `File -> Recent Windows`, built from trusted
    /// registration metadata plus an optional volatile in-memory session label
    /// or formatted timestamp.
    public func menuTitle(in services: [RegisteredService],
                          sessionLabel: String? = nil,
                          timestamp: String? = nil) -> String {
        let baseName: String
        if let service = activeService(in: services) {
            let duplicate = services.filter { $0.displayName == service.displayName }.count > 1
            baseName = duplicate ? "\(service.displayName) (\(service.address))" : service.displayName
        } else {
            baseName = "Amplifier"
        }
        let extraCount = max(0, window.views.filter { $0.destination(in: services) != nil }.count - 1)
        let suffix = extraCount > 0 ? " (+\(extraCount))" : ""
        if let sessionLabel, !sessionLabel.isEmpty,
           sessionLabel.caseInsensitiveCompare(baseName) != .orderedSame {
            return "\(baseName) — \(sessionLabel)\(suffix)"
        }
        if let timestamp, !timestamp.isEmpty {
            return "\(baseName)\(suffix) — \(timestamp)"
        }
        return baseName + suffix
    }

    /// Sanitizes a live web page title strictly for volatile in-memory menu
    /// display during the current app process. Never persisted to Preferences.
    public static func cleanSessionLabel(_ raw: String?, serviceName: String) -> String? {
        guard let raw else { return nil }
        var value = NoticeText.plain(raw, limit: 120)
        guard !value.isEmpty else { return nil }

        for sep in [" - ", " — ", " – "] {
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

        value = NoticeText.plain(value, limit: 64)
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

/// Persisted window restoration and `File -> Recent Windows` history.
public struct WorkspaceWindowHistory: Codable, Equatable {
    public static let defaultsKey = "workspaceWindowHistory.v1"
    public static let maxRecent = 15

    public var version = 1
    /// Last non-empty snapshot of open workspace windows in back-to-front order
    /// so restoring preserves the previously frontmost window on top.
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

    public func save(to defaults: UserDefaults, synchronize: Bool = false) {
        if lastOpen.isEmpty && recent.isEmpty {
            defaults.removeObject(forKey: Self.defaultsKey)
        } else if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
        if synchronize {
            _ = defaults.synchronize()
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

    /// Records a closed window at the top of `recent`, deduplicating any entry
    /// sharing its view IDs. When other windows remain open, updates `lastOpen`
    /// deterministically in the same step so rapid vs slow closes behave identically.
    public mutating func recordClosed(_ entry: SavedWorkspaceWindow,
                                      remainingOpen: [SavedWorkspaceWindow] = []) {
        guard entry.valid else { return }
        let ids = entry.viewIDs
        recent.removeAll { existing in
            !existing.viewIDs.isDisjoint(with: ids)
        }
        recent.insert(entry, at: 0)
        if recent.count > Self.maxRecent {
            recent.removeSubrange(Self.maxRecent...)
        }
        let remaining = Self.deduplicate(remainingOpen)
        if !remaining.isEmpty {
            lastOpen = remaining
        }
    }

    /// Captures open windows (back-to-front) on quit: saves them as `lastOpen`
    /// and pushes them into `recent` so the frontmost window lands at the top.
    public mutating func recordQuit(openWindows: [SavedWorkspaceWindow]) {
        let valid = Self.deduplicate(openWindows)
        guard !valid.isEmpty else { return }
        lastOpen = valid
        for entry in valid {
            recordClosed(entry)
        }
    }

    /// Removes persisted entries for registrations that were removed or whose
    /// profile/hostIdentity changed. Returns `true` if history changed.
    @discardableResult
    public mutating func prune(against services: [RegisteredService]) -> Bool {
        let nextLast = Self.deduplicate(lastOpen.compactMap { $0.pruned(against: services) })
        let nextRecent = Array(Self.deduplicate(recent.compactMap { $0.pruned(against: services) }).prefix(Self.maxRecent))
        guard nextLast != lastOpen || nextRecent != recent else { return false }
        lastOpen = nextLast
        recent = nextRecent
        return true
    }

    /// Clears `recent` history and resets `lastOpen` to only currently-open
    /// windows (empty when no workspace windows are open).
    public mutating func clear(keepingOpen openWindows: [SavedWorkspaceWindow] = []) {
        recent.removeAll()
        lastOpen = Self.deduplicate(openWindows)
    }

    /// Valid windows from `lastOpen` for the current registrations, excluding
    /// any view IDs already live or retained (including closed download controllers).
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
    /// registrations, excluding any view IDs already live or retained.
    public func restorableRecent(in services: [RegisteredService],
                                 excludingViewIDs activeOpen: Set<String> = []) -> [SavedWorkspaceWindow] {
        var seen = activeOpen
        return recent.compactMap { entry in
            guard let retained = entry.retained(in: services, excludingViewIDs: seen) else { return nil }
            seen.formUnion(retained.viewIDs)
            return retained
        }
    }

    /// Canonical target list for `File -> Reopen Last Windows` (Shift-Cmd-T):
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
        var seenViews = Set<String>()
        var result: [SavedWorkspaceWindow] = []
        for entry in entries where entry.valid {
            guard entry.viewIDs.isDisjoint(with: seenViews) else { continue }
            seenViews.formUnion(entry.viewIDs)
            result.append(entry)
        }
        return result
    }
}
