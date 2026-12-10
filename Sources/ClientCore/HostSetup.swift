import Foundation

public enum HostSetupError: LocalizedError {
    case unavailable, invalidPackage, wrongComputer, incomplete(String), existingBrowserSetup
    case trustCheckRequired(String), trustRetryAvailable(String)
    public var errorDescription: String? {
        switch self {
        case .unavailable: return "This download does not include setup for this Mac."
        case .invalidPackage: return "This setup download could not be verified. Download Amplifier again."
        case .wrongComputer: return "This download is for a different kind of Mac."
        case .incomplete(let message): return message
        case .trustCheckRequired(let message), .trustRetryAvailable(let message): return message
        case .existingBrowserSetup: return "Open your existing Amplifier app or browser shortcut to continue. This setup leaves that connection unchanged."
        }
    }
}

/// Selected by the signed native package, never by a discovered remote host.
public struct HostPayload: Decodable {
    public let schemaVersion: Int
    public let version: String
    public let source: String
    public let target: String
    public let assetName: String
    public let archiveSHA256: String
    public let manifestSHA256: String
    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version", version, source, target
        case assetName = "asset_name", archiveSHA256 = "archive_sha256", manifestSHA256 = "manifest_sha256"
    }
    public init(data: Data, target expected: String) throws {
        guard data.count <= 16_384, let value = try? JSONDecoder().decode(Self.self, from: data),
              value.schemaVersion == 1,
              value.version.range(of: #"^\d+\.\d+\.\d+$"#, options: .regularExpression) != nil,
              value.source.range(of: #"^[a-f0-9]{40}$"#, options: .regularExpression) != nil,
              [value.archiveSHA256, value.manifestSHA256].allSatisfy({ $0.range(of: #"^[a-f0-9]{64}$"#, options: .regularExpression) != nil }),
              ["darwin-aarch64", "darwin-x86_64"].contains(value.target),
              value.assetName == "amplifier-unified-\(value.version)-\(value.target).zip" else { throw HostSetupError.invalidPackage }
        guard value.target == expected else { throw HostSetupError.wrongComputer }
        self = value
    }
    public func request(archive: URL, destination: URL, startup: Bool?, selection: Data? = nil, port: Int? = nil) throws -> Data {
        guard archive.isFileURL, destination.isFileURL else { throw HostSetupError.invalidPackage }
        if let port, !(1...65535).contains(port) { throw HostSetupError.invalidPackage }
        let selected: Any
        if let selection {
            guard let object = try JSONSerialization.jsonObject(with: selection) as? [String: Any] else {
                throw HostSetupError.invalidPackage
            }
            selected = object
        } else { selected = NSNull() }
        var request: [String: Any] = [
            "schemaVersion": 1, "action": "prepare", "selection": selected,
            "archive": archive.path, "destination": destination.path,
            "version": version, "revision": source, "target": target,
            "delivery": ["url": "https://github.com/microsoft/amplifier-unified/releases/download/v\(version)/\(assetName)",
                         "sha256": archiveSHA256, "manifestSha256": manifestSHA256, "target": target]
        ]
        if let startup { request["startup"] = startup }
        if let port { request["port"] = port }
        return try JSONSerialization.data(withJSONObject: request, options: [.sortedKeys])
    }
}

/// A durable operation belongs to Unified. The client can observe it after
/// reopening without reconstructing a setup request or guessing an old home.
public struct HostSetupOperation: Codable, Equatable, Sendable {
    public let id: String
    public let root: String
    public enum Action: String, Sendable { case activate, observe, rollback, start }
    public func request(_ action: Action) throws -> Data {
        guard valid else { throw HostSetupError.invalidPackage }
        return try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "action": action.rawValue,
            "operation": ["id": id, "root": root]], options: [.sortedKeys])
    }
    public var valid: Bool {
        id.range(of: #"^[a-f0-9]{32}$"#, options: .regularExpression) != nil && normalizedSetupPath(root)
    }
}

private func normalizedSetupPath(_ path: String) -> Bool {
    path.hasPrefix("/") && path != "/" && !path.utf8.contains(0) &&
        URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path == path
}

public struct HostSetupDiscovery {
    public enum Kind: String, Decodable, Sendable { case fresh, script, consumer, blocked }
    public let kind: Kind
    public let ok: Bool
    /// Verified installation root, which can differ from the proposed fresh
    /// destination. The opaque selection still binds the original request.
    public let root: String
    /// Opaque backend selection: round-trip the complete object, not a native
    /// reconstruction of installation identity or filesystem paths.
    public let selection: Data?
    public let operation: HostSetupOperation?
    public let status: String
    public let message: String?
    public let installed: HostSetupResult?
    public let canActivate: Bool
    public let canStart: Bool
    public let canRepair: Bool
    private struct Fields: Decodable {
        let schemaVersion: Int
        let ok: Bool
        let kind: String
        let root: String
        let status: String
        let message: String?
        let operation: HostSetupOperation?
        let canActivate: Bool?
        let canStart: Bool?
        let canRepair: Bool?
    }

    public init(data: Data, destination: URL) throws {
        guard data.count <= 1_048_576,
              let fields = try? JSONDecoder().decode(Fields.self, from: data),
              let value = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              fields.schemaVersion == 1, let kind = Kind(rawValue: fields.kind),
              normalizedSetupPath(fields.root),
              fields.root == destination.path || kind == .consumer
        else { throw HostSetupError.invalidPackage }
        let status = fields.status
        let selection: Data?
        if let object = value["selection"] as? [String: Any] {
            selection = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        } else {
            guard value["selection"] == nil || value["selection"] is NSNull else { throw HostSetupError.invalidPackage }
            selection = nil
        }
        let operation = fields.operation
        if let operation {
            guard operation.valid, operation.root == fields.root else { throw HostSetupError.invalidPackage }
        }
        guard fields.ok || (operation != nil && status == "failed"),
              operation != nil || ![.script, .fresh].contains(kind) || selection != nil else {
            throw HostSetupError.invalidPackage
        }
        let canActivate = fields.canActivate ?? false
        let canStart = fields.canStart ?? false
        let canRepair = fields.canRepair ?? false
        guard !canActivate || (operation != nil && ["prepared", "waiting"].contains(status)) else {
            throw HostSetupError.invalidPackage
        }
        guard !canStart || (operation != nil && status == "installed" && !canActivate) else {
            throw HostSetupError.invalidPackage
        }
        guard !canRepair || (fields.ok && kind == .consumer && operation == nil && selection != nil &&
                             ["installed", "ready"].contains(status) && !canActivate && !canStart) else {
            throw HostSetupError.invalidPackage
        }
        self.kind = kind; self.ok = fields.ok; self.selection = selection; self.operation = operation
        self.root = fields.root
        self.status = status; self.message = fields.message
        self.canActivate = canActivate
        self.canStart = canStart
        self.canRepair = canRepair
        // Only the authenticated ready result enters browser/trust setup.
        // A discovered completed consumer installation may live somewhere other
        // than the default destination. Its verified launcher owns that root.
        self.installed = (kind == .consumer || operation != nil) && status == "ready"
            ? try HostSetupResult(data: data, destination: URL(fileURLWithPath: fields.root)) : nil
        if status == "ready", installed?.ready != true { throw HostSetupError.invalidPackage }
    }
}

public struct HostSetupResult: Decodable, Sendable {
    public let schemaVersion: Int
    public let ok: Bool
    public let kind: HostSetupDiscovery.Kind?
    public let status: String
    public let root: String?
    public let home: String?
    public let version: String?
    public let launcher: String?
    public let service: Service?
    public let network: Network?
    public let message: String?
    public let operation: HostSetupOperation?
    public let canActivate: Bool?
    public let canStart: Bool?
    public struct Service: Decodable, Sendable {
        public let requested: Bool?
        public let registered: Bool?
        public let ready: Bool
        public let reason: String?
        public let message: String?
    }
    public struct Network: Decodable, Sendable {
        public let origin: String
        public let mode: String?
        public let caFingerprint: String?
        public let caCertificate: String?
        /// Only the canonical setup owner can explicitly retain an existing
        /// loopback HTTP connection. This never selects HTTP for a new host.
        public var retainsLoopbackHTTP: Bool {
            mode == "retained-loopback-http" && hostname != nil
        }
        /// The installation's exact origin, not permission to change its
        /// address, certificates, port or server configuration.
        public var hostname: String? {
            guard let url = URLComponents(string: origin),
                  let host = url.host, !host.isEmpty,
                  url.percentEncodedHost == host,
                  host.range(of: #"^[A-Za-z0-9.\-:\[\]]+$"#, options: .regularExpression) != nil,
                  url.port == nil || (1...65535).contains(url.port!),
                  url.user == nil, url.password == nil, url.path.isEmpty,
                  url.query == nil, url.fragment == nil, url.url?.absoluteString == origin else { return nil }
            let name = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
            if mode == "retained-loopback-http" {
                let octets = name.split(separator: ".", omittingEmptySubsequences: false)
                let ipv4Loopback = octets.count == 4 && octets.first == "127" && octets.allSatisfy {
                    guard let number = Int($0), (0...255).contains(number) else { return false }
                    return String(number) == String($0)
                }
                guard url.scheme == "http", url.port != nil, caFingerprint == nil, caCertificate == nil,
                      name == "::1" || ipv4Loopback else { return nil }
            } else {
                guard mode == nil, url.scheme == "https",
                      caFingerprint?.range(of: #"^(?:[0-9A-F]{2}:){31}[0-9A-F]{2}$"#,
                                           options: .regularExpression) != nil else { return nil }
            }
            return name
        }
    }
    public init(data: Data, destination: URL) throws {
        guard data.count <= 1_048_576, let result = try? JSONDecoder().decode(Self.self, from: data),
              result.schemaVersion == 1,
              ["prepared", "ready", "waiting", "unknown", "failed", "installed", "current", "observed", "rolled-back"].contains(result.status)
        else { throw HostSetupError.invalidPackage }
        if let operation = result.operation {
            guard operation.valid, operation.root == destination.path,
                  result.root == destination.path else { throw HostSetupError.invalidPackage }
        }
        guard result.canActivate != true || (result.operation != nil && ["prepared", "waiting"].contains(result.status)) else {
            throw HostSetupError.invalidPackage
        }
        guard result.canStart != true || (result.operation != nil && result.status == "installed" &&
                                         result.service?.ready != true && result.canActivate != true) else {
            throw HostSetupError.invalidPackage
        }
        let pending = ["prepared", "waiting", "unknown", "failed", "rolled-back"].contains(result.status) ||
            (result.status == "installed" && result.operation != nil && result.service?.ready != true)
        if result.ok && pending {
            guard result.operation != nil else { throw HostSetupError.invalidPackage }
        } else if result.ok {
            guard result.root == destination.path,
                  result.homeDirectory != nil,
                  Self.acceptsLauncher(result.launcher, root: destination),
                  let network = result.network, network.hostname != nil,
                  (result.status == "installed" && result.service?.requested == false) ||
                    (result.service?.registered == true && result.service?.ready == true)
            else { throw HostSetupError.invalidPackage }
        }
        self = result
    }
    /// Unified returns the exact installed entry. A retained older name is
    /// valid only in that same root; it is never an alternate command to try.
    public static func acceptsLauncher(_ path: String?, root: URL) -> Bool {
        guard root.isFileURL, normalizedSetupPath(root.path), let path else { return false }
        return ["amplifier", "amplifier-unified"].contains {
            path == root.appendingPathComponent("bin/" + $0).path
        }
    }
    /// The verified installed owner supplies this binding; it can be outside
    /// the installation root after an existing-home adoption.
    public var homeDirectory: URL? {
        guard let home, home.hasPrefix("/"), home != "/", !home.utf8.contains(0) else { return nil }
        let url = URL(fileURLWithPath: home, isDirectory: true)
        guard url.standardizedFileURL.path == home else { return nil }
        return url
    }
    public var ready: Bool {
        !["prepared", "waiting", "unknown", "failed", "rolled-back"].contains(status) &&
            ok && service?.registered == true && service?.ready == true
    }
}
