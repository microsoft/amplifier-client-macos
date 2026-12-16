import Foundation

/// Sparkle remains the updater. A full download must never subscribe to the
/// client-only archive channel and discard its bundled first-install payload.
public enum UpdateDistribution {
    public static func permitsFeed(info: [String: Any], hasHostDirectory: Bool, delivery: Data?,
                                   hasBootstrapDirectory: Bool = false) -> Bool {
        if info["AmplifierDistribution"] as? String == "thin" {
            guard !hasHostDirectory, hasBootstrapDirectory,
                  info["AmplifierHostTarget"] == nil,
                  let feed = info["SUFeedURL"] as? String,
                  let url = URLComponents(string: feed), url.scheme == "https", url.host != nil,
                  url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
                  let leaf = url.url?.lastPathComponent,
                  ["appcast-full-darwin-aarch64.xml", "appcast-full-darwin-x86_64.xml", "appcast-thin.xml"].contains(leaf)
            else { return false }
            return true
        }
        if !hasHostDirectory {
            return info["AmplifierDistribution"] == nil && info["AmplifierHostTarget"] == nil
        }
        guard info["AmplifierDistribution"] as? String == "full",
              let target = info["AmplifierHostTarget"] as? String,
              let delivery, (try? HostPayload(data: delivery, target: target)) != nil else { return false }
        // This URL configures Sparkle at construction only. Complete apps admit
        // checks after reading the installation's canonical saved channel.
        guard let feed = info["SUFeedURL"] as? String,
              let url = URLComponents(string: feed), url.scheme == "https", url.host != nil,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil
        else { return false }
        return url.url?.lastPathComponent == "appcast-full-\(target).xml"
    }
}

/// The installed command owns saved preference/default handling. The fixed
/// channel feed needs no catalog or recipe lookup before Sparkle admission.
/// Sparkle owns feed/archive verification, candidate choice and cached updates.
public struct SavedUpdateChannel: Equatable, Sendable {
    public let installation: ManagedLocalInstallation?
    public let channel: String
    public let target: String
    public let feed: URL

    private struct Observation: Decodable {
        let ok: Bool
        let status, channel: String
    }
    public init(data: Data, installation: ManagedLocalInstallation, target: String) throws {
        let result = try JSONDecoder().decode(Observation.self, from: data)
        guard result.ok, result.status == "observed" else { throw CompanionError.invalidEndpoint }
        try self.init(installation: installation, channel: result.channel, target: target)
    }
    /// A thin app can update before local setup, or when used only with another
    /// computer. Never invent an installation or mask a failed saved-channel read.
    public static func defaultChannel(target: String) throws -> SavedUpdateChannel {
        try Self(installation: nil, channel: "recommended", target: target)
    }
    private init(installation: ManagedLocalInstallation?, channel: String, target: String) throws {
        guard ["recommended", "preview", "experimental"].contains(channel),
              ["darwin-aarch64", "darwin-x86_64"].contains(target)
        else { throw CompanionError.invalidEndpoint }
        self.installation = installation; self.channel = channel; self.target = target
        feed = URL(string: "https://raw.githubusercontent.com/microsoft/amplifier-unified/release-channels/macos/\(channel)/appcast-full-\(target).xml")!
    }
}

/// One in-memory asynchronous admission, not an update scheduler. Sparkle's
/// synchronous automatic gate finishes its declined session before continuation.
public struct DesktopUpdateAdmission {
    public enum Kind: Equatable, Sendable { case manual, background, information }
    private struct Pending {
        let id: UUID
        let kind: Kind
        var waitingForSession: Bool
        var channel: SavedUpdateChannel?
        var continuing = false
    }
    private var pending: Pending?
    public init() {}
    public var isPending: Bool { pending != nil }
    public mutating func begin(_ kind: Kind, waitingForSession: Bool) -> UUID? {
        guard pending == nil else { return nil }
        let id = UUID()
        pending = Pending(id: id, kind: kind, waitingForSession: waitingForSession)
        return id
    }
    public mutating func waitForSession() { pending?.waitingForSession = true }
    public mutating func sessionFinished() { pending?.waitingForSession = false }
    @discardableResult public mutating func receive(_ id: UUID, channel: SavedUpdateChannel) -> Bool {
        guard pending?.id == id, pending?.channel == nil else { return false }
        pending?.channel = channel; return true
    }
    public mutating func continuation(sessionInProgress: Bool) -> Kind? {
        guard let current = pending, current.channel != nil, !current.waitingForSession,
              !sessionInProgress, !current.continuing else { return nil }
        pending?.continuing = true; return current.kind
    }
    public mutating func admit(_ kind: Kind) -> SavedUpdateChannel? {
        guard let current = pending, current.continuing, current.kind == kind,
              let channel = current.channel else { return nil }
        pending = nil; return channel
    }
    @discardableResult public mutating func cancel(_ id: UUID? = nil) -> Bool {
        guard pending != nil, id == nil || pending?.id == id else { return false }
        pending = nil; return true
    }
}
