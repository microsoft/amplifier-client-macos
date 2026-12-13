import Foundation

/// Ordinary host page links. These select an existing signed-in editor; they
/// carry neither native authority nor a command to change the installation.
public enum WorkspaceSettingsSection: String, CaseIterable {
    case general = "chat-input"
    case ai = "ai-connections"
    case computers
    case appearance
    case companion
    case updates
    case privacy

    /// Presentation group names are not the host's existing page identifiers.
    public init?(presentationGroup: String) {
        switch presentationGroup {
        case "general": self = .general
        case "ai": self = .ai
        case "computers": self = .computers
        case "appearance": self = .appearance
        case "companion": self = .companion
        case "updates": self = .updates
        case "privacy": self = .privacy
        default: return nil
        }
    }

    public var presentationGroup: String {
        switch self { case .general: "general"; case .ai: "ai"; default: rawValue }
    }

    public var title: String {
        switch self {
        case .general: "General"
        case .ai: "AI & tools"
        case .computers: "Computers & connections"
        case .appearance: "Appearance & notifications"
        case .companion: "Desktop Companion"
        case .updates: "Updates & repair"
        case .privacy: "Privacy & data"
        }
    }
}

/// A workspace belongs to a saved connection and its authenticated host, never
/// the preferred connection at the time a later callback happens.
public struct WorkspaceDestination: Equatable {
    public let serviceID: String
    public let address: String
    public let hostIdentity: String?
    public let profileID: String
    public let title: String
    public init(service: RegisteredService) throws {
        guard !service.paused else {
            throw CompanionError.changedService
        }
        serviceID = service.id; address = service.address
        hostIdentity = service.workspaceHostIdentity ?? service.hostIdentity; title = service.displayName
        profileID = service.workspaceProfileID ?? service.id
    }
    public var url: URL { try! Endpoint(address).url }
    public var profileKey: String {
        // A renewed registration for another host must not inherit its cookies.
        String(data: try! JSONEncoder().encode([serviceID, address, profileID]), encoding: .utf8)!
    }
    public func matches(_ service: RegisteredService?) -> Bool {
        guard let service else { return false }
        return service.id == serviceID && service.address == address
            && (service.workspaceProfileID ?? service.id) == profileID
            && (hostIdentity == nil || (service.workspaceHostIdentity ?? service.hostIdentity) == hostIdentity) && !service.paused
    }
    public func contains(_ url: URL) -> Bool {
        guard let candidate = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let origin = URLComponents(url: self.url, resolvingAgainstBaseURL: false),
              candidate.user == nil, candidate.password == nil else { return false }
        func port(_ parts: URLComponents) -> Int? { parts.port ?? (parts.scheme == "https" ? 443 : 80) }
        return candidate.scheme?.lowercased() == origin.scheme?.lowercased()
            && candidate.host?.lowercased() == origin.host?.lowercased() && port(candidate) == port(origin)
    }
    public func chat(_ id: String) -> URL { try! Endpoint(address).chatURL(id) }
    public func settings(_ section: WorkspaceSettingsSection? = nil) -> URL {
        var link = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        link.path = "/"
        link.queryItems = [URLQueryItem(name: "settings", value: section?.rawValue ?? "")]
        link.fragment = nil
        return link.url!
    }
    /// Navigation to the host's signed-in Reset surface, never a maintenance
    /// action or permission conveyed by the native connection.
    public static func resetURL(for service: RegisteredService) throws -> URL {
        guard let local = service.managedLocal, local.origin == service.address else {
            throw CompanionError.changedService
        }
        let destination = try WorkspaceDestination(service: service)
        var url = URLComponents(url: destination.url, resolvingAgainstBaseURL: false)!
        url.path = "/"
        url.queryItems = [URLQueryItem(name: "settings", value: "reset")]
        return url.url!
    }
}

public enum WorkspaceNavigation {
    public enum Decision: Equatable { case workspace, download, browser, refuse }
    public static func decide(_ url: URL, destination: WorkspaceDestination, userInitiated: Bool,
                              download: Bool = false, source: URL? = nil) -> Decision {
        if download {
            guard let source, destination.contains(source) else { return .refuse }
            if destination.contains(url) { return .download }
            // Canvas saves use a WebKit-owned object URL after an authenticated
            // fetch. Its embedded origin is still the saved workspace's origin;
            // it is not a top-level navigation or an external-browser handoff.
            if url.scheme?.lowercased() == "blob",
               let embedded = URL(string: String(url.absoluteString.dropFirst(5))),
               destination.contains(embedded) { return .download }
            return .refuse
        }
        if destination.contains(url) { return .workspace }
        // External redirects cannot silently leave the connected computer or
        // launch another application. A deliberate link can use the browser.
        if userInitiated, ["https", "http", "mailto"].contains(url.scheme?.lowercased() ?? ""),
           url.user == nil, url.password == nil { return .browser }
        return .refuse
    }
}

public enum ClientFirstRun {
    /// Absence of the old hideTempo key meant visible. Keep that meaning for
    /// existing installs, including an empty registry or an unreadable journal.
    public static func apply(_ defaults: UserDefaults, existingFiles: Bool) {
        guard defaults.object(forKey: "workspaceDefaults.v1") == nil else { return }
        let existing = existingFiles || [ServiceRegistry.defaultsKey, "endpoint", "shape", "hideTempo"]
            .contains { defaults.object(forKey: $0) != nil }
        if !existing { defaults.set(true, forKey: "hideTempo") }
        defaults.set(true, forKey: "workspaceDefaults.v1")
    }
}
