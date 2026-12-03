import Foundation

/// Unsent native editing state, not a command or permission to deliver it.
public struct ComposerDraft: Codable, Equatable {
    public let target: ServiceTarget
    public let text: String
    public init(target: ServiceTarget, text: String) { self.target = target; self.text = text }
}

public struct PendingReply: Codable, Identifiable {
    public let id: String
    public let notificationID: String
    public let endpoint: String
    public let hostIdentity: String
    public let sessionID: String
    public let text: String
    public var status: String
    public let createdAt: Date
    public var createCommandID: String? = nil
}

public struct Journal: Codable {
    public var clientID = "mac-" + UUID().uuidString
    public var seen: [String: [String]] = [:]
    public var replies: [PendingReply] = []
    public var composerDraft: ComposerDraft? = nil
    public init() {}

    /// First contact establishes a baseline, not a burst of historical alerts.
    /// Host process restarts do not reset identity. Device preferences do not
    /// acknowledge the host's shared unread state.
    public mutating func observe(_ snapshot: ObservationSnapshot, endpoint: String,
                                 enabled: Bool, pinnedOnly: Bool) -> [AttentionItem] {
        let scope = endpoint + "|" + snapshot.hostIdentity
        let previous = seen[scope].map(Set.init)
        let fresh = snapshot.items.filter { !(previous?.contains($0.key) ?? true) }
        let current = snapshot.items.map(\.key)
        seen[scope] = Array((current + (seen[scope] ?? []).filter { !current.contains($0) }).prefix(2048))
        return enabled ? fresh.filter { $0.dismissal?.dismissed != true && (!pinnedOnly || $0.pinned || follows($0.sessionId, endpoint: endpoint, hostIdentity: snapshot.hostIdentity)) } : []
    }

    public mutating func enqueue(notificationID: String, endpoint: String, hostIdentity: String,
                                 sessionID: String, text: String) -> (PendingReply, Bool) {
        if let existing = replies.first(where: { $0.notificationID == notificationID && $0.text == text && $0.endpoint == endpoint && $0.hostIdentity == hostIdentity && $0.sessionID == sessionID }) {
            return (existing, false)
        }
        let reply = PendingReply(id: UUID().uuidString, notificationID: notificationID,
            endpoint: endpoint, hostIdentity: hostIdentity, sessionID: sessionID,
            text: text, status: "saved", createdAt: Date())
        replies.append(reply)
        return (reply, true)
    }
    public func follows(_ sessionID: String, endpoint: String, hostIdentity: String) -> Bool {
        replies.contains { $0.sessionID == sessionID && $0.endpoint == endpoint && $0.hostIdentity == hostIdentity }
    }
    public mutating func compose(endpoint: String, hostIdentity: String, sessionID: String?, text: String) -> PendingReply {
        var reply = PendingReply(id: UUID().uuidString.lowercased(), notificationID: "composer-" + UUID().uuidString,
            endpoint: endpoint, hostIdentity: hostIdentity, sessionID: sessionID ?? UUID().uuidString.lowercased(),
            text: text, status: "saved", createdAt: Date())
        if sessionID == nil { reply.createCommandID = UUID().uuidString.lowercased() }
        replies.append(reply)
        // The explicit Send saves this transition atomically before delivery.
        // An uncertain pending reply must never reopen as a new unsent draft.
        composerDraft = nil
        return reply
    }
    public mutating func mark(_ id: String, _ status: String) {
        if let i = replies.firstIndex(where: { $0.id == id }) { replies[i].status = status }
    }
    public func save(to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
            withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(self).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
    public static func load(from file: URL) throws -> Journal {
        guard FileManager.default.fileExists(atPath: file.path) else { return Journal() }
        return try JSONDecoder().decode(Journal.self, from: Data(contentsOf: file))
    }
}
