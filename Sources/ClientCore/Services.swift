import Foundation

public struct RegisteredService: Codable, Equatable, Identifiable {
    public let id: String
    public let address: String
    public var name: String
    public var paused: Bool
    public var hostIdentity: String?
    public var workspaceOnly: Bool?
    public var workspaceProfileID: String?
    public var workspaceHostIdentity: String?
    /// Set only by explicit local adoption after the installed owner verifies it.
    public var managedLocal: ManagedLocalInstallation?
    public var endpoint: Endpoint { try! Endpoint(address) } // Validated on registry load/add.
    public var displayName: String {
        if !name.isEmpty { return name }
        let url = endpoint.url
        return (url.host ?? address) + (url.port.map { ":\($0)" } ?? "")
    }
    public init(address: String, name: String = "", paused: Bool = false) throws {
        self.id = UUID().uuidString.lowercased()
        self.address = try Endpoint(address).url.absoluteString
        self.name = NoticeText.plain(name, limit: 60); self.paused = paused
    }
}

/// Nonsecret registration catalog. Credentials remain in the endpoint's Keychain account.
public struct ServiceRegistry: Codable, Equatable {
    public var version = 1
    public private(set) var services: [RegisteredService] = []
    public var preferredID: String?
    public init() {}
    public static let defaultsKey = "registeredServices.v1"
    public static func load(data: Data?, legacyAddress: String?, legacyPaused: Bool) throws -> ServiceRegistry {
        if let data {
            let result = try JSONDecoder().decode(Self.self, from: data)
            guard result.version == 1, Set(result.services.map(\.id)).count == result.services.count,
                  Set(try result.services.map { try origin($0.address) }).count == result.services.count,
                  result.services.allSatisfy({ UUID(uuidString: $0.id) != nil }),
                  result.services.allSatisfy({ $0.workspaceProfileID == nil || UUID(uuidString: $0.workspaceProfileID!) != nil }),
                  result.services.allSatisfy({ $0.managedLocal == nil || $0.managedLocal?.origin == $0.address }),
                  result.preferredID == nil || result.services.contains(where: { $0.id == result.preferredID }) else {
                throw CompanionError.incompatibleHost
            }
            return result
        }
        var result = Self()
        if let legacyAddress {
            let service = try RegisteredService(address: legacyAddress, paused: legacyPaused)
            result.services = [service]; result.preferredID = service.id
        }
        return result
    }
    private static func origin(_ address: String) throws -> String {
        let endpoint = try Endpoint(address)
        var parts = URLComponents(url: endpoint.url, resolvingAgainstBaseURL: false)!
        if parts.scheme == "https" && parts.port == 443 || parts.scheme == "http" && parts.port == 80 { parts.port = nil }
        return parts.string!
    }
    public func service(address: String) -> RegisteredService? {
        guard let key = try? Self.origin(address) else { return nil }
        return services.first { (try? Self.origin($0.address)) == key }
    }
    /// Use the explicitly saved installation, including a retained custom root.
    /// A local-looking address or preferred remote computer grants no ownership.
    public func managedWorkspace() throws -> RegisteredService? {
        let managed = services.filter { $0.managedLocal != nil }
        guard managed.count <= 1 else {
            throw NSError(domain: "Amplifier.InstalledComputer", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "More than one local installation is saved. Choose the computer you want to open in Settings."])
        }
        return managed.first
    }
    @discardableResult public mutating func register(address: String, name: String, reapproved: Bool) throws -> RegisteredService {
        var service = try self.service(address: address) ?? RegisteredService(address: address)
        service.name = NoticeText.plain(name, limit: 60); service.paused = false
        if reapproved {
            service.workspaceHostIdentity = service.workspaceHostIdentity ?? service.hostIdentity
            service.hostIdentity = nil
        }
        service.workspaceOnly = false
        replace(service); if preferredID == nil { preferredID = services.first?.id }
        return service
    }
    @discardableResult public mutating func registerWorkspace(address: String, name: String,
        local: ManagedLocalInstallation? = nil) throws -> RegisteredService {
        var service: RegisteredService
        if let saved = self.service(address: address) { service = saved }
        else { service = try RegisteredService(address: address); service.workspaceOnly = true }
        service.name = NoticeText.plain(name, limit: 60); service.paused = false
        if let local {
            guard local.origin == service.address else { throw CompanionError.changedService }
            service.managedLocal = local
        }
        replace(service); if preferredID == nil { preferredID = services.first?.id }; return service
    }
    /// Successful integrated setup binds the local owner without changing a
    /// saved name, pause choice, preferred computer, web profile or companion.
    @discardableResult public mutating func adoptInstalled(_ local: ManagedLocalInstallation) throws -> RegisteredService {
        let mismatch = NSError(domain: "Amplifier.InstalledComputer", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "The saved computer no longer matches this installation. Check it in Settings; your existing connections are kept."])
        guard !services.contains(where: { $0.managedLocal?.root == local.root && $0.address != local.origin }) else {
            throw mismatch
        }
        var saved = try service(address: local.origin) ?? RegisteredService(address: local.origin, name: "This Mac")
        if let previous = saved.managedLocal, previous != local { throw mismatch }
        if service(address: local.origin) == nil { saved.workspaceOnly = true }
        saved.managedLocal = local
        replace(saved)
        if preferredID == nil { preferredID = saved.id }
        return saved
    }
    public mutating func replace(_ service: RegisteredService) {
        if let index = services.firstIndex(where: { $0.id == service.id }) { services[index] = service }
        else { services.append(service) }
    }
    /// First companion approval adds no workspace sign-in. Only an observed
    /// different durable host retires that connection's previous web session.
    public mutating func identify(_ id: String, hostIdentity: String) -> RegisteredService? {
        guard var service = services.first(where: { $0.id == id }) else { return nil }
        if let previous = service.workspaceHostIdentity ?? service.hostIdentity, previous != hostIdentity {
            service.workspaceProfileID = UUID().uuidString.lowercased()
        }
        service.hostIdentity = hostIdentity; service.workspaceHostIdentity = hostIdentity
        replace(service); return service
    }
    public mutating func remove(_ id: String) {
        services.removeAll { $0.id == id }
        if preferredID == id { preferredID = services.first?.id }
    }
}

/// Every action captures its original service and durable host, including new-chat sends.
public struct ServiceTarget: Codable, Equatable, Hashable {
    public let serviceID: String
    public let address: String
    public let hostIdentity: String
    public let sessionID: String?
    public init(service: RegisteredService, hostIdentity: String, sessionID: String?) {
        self.serviceID = service.id; self.address = service.address
        self.hostIdentity = hostIdentity; self.sessionID = sessionID
    }
    private enum CodingKeys: String, CodingKey { case serviceID, address, hostIdentity, sessionID }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        serviceID = try values.decode(String.self, forKey: .serviceID)
        address = try values.decode(String.self, forKey: .address)
        hostIdentity = try values.decode(String.self, forKey: .hostIdentity)
        sessionID = try values.decodeIfPresent(String.self, forKey: .sessionID)
        guard UUID(uuidString: serviceID) != nil, !hostIdentity.isEmpty,
              (try? Endpoint(address).url.absoluteString) == address else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                debugDescription: "Saved draft destination is invalid"))
        }
    }
    public var key: String {
        // Length-safe even when host/session identifiers contain separators.
        let data = try! JSONEncoder().encode([serviceID, address, hostIdentity, sessionID] as [String?])
        return data.base64EncodedString()
    }
    public var url: URL { sessionID.map { try! Endpoint(address).chatURL($0) } ?? (try! Endpoint(address).url) }
    public func matches(service: RegisteredService, hostIdentity: String?) -> Bool {
        serviceID == service.id && address == service.address && self.hostIdentity == hostIdentity && !service.paused
    }
}

extension AttentionItem {
    public func scoped(to scope: String) -> AttentionItem {
        AttentionItem(id: scope + ":" + id, fingerprint: fingerprint, sessionId: sessionId,
                      title: title, kind: kind, summary: summary, pinned: pinned, agentCreated: agentCreated, dismissal: dismissal, requiresAction: requiresAction, read: read)
    }
}

/// Binding returned by the installed owner and explicitly adopted by this app.
/// It lives on its existing connection record; an ordinary local URL grants no
/// service ownership, and remote-only registrations have no such value.
public struct ManagedLocalInstallation: Codable, Equatable, Sendable {
    public let root: String
    public let home: String
    public let origin: String
    public var launcher: URL { URL(fileURLWithPath: root).appendingPathComponent("bin/amplifier-unified") }
    public init(root: String, home: String, origin: String) throws {
        for path in [root, home] {
            guard path.hasPrefix("/"), path != "/", !path.utf8.contains(0),
                  URL(fileURLWithPath: path).standardizedFileURL.path == path else { throw CompanionError.invalidEndpoint }
        }
        self.root = root; self.home = home; self.origin = try Endpoint(origin).url.absoluteString
    }
    private enum CodingKeys: String, CodingKey { case root, home, origin }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(root: values.decode(String.self, forKey: .root), home: values.decode(String.self, forKey: .home),
                      origin: values.decode(String.self, forKey: .origin))
    }
}
