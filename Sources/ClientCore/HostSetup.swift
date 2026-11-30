import Foundation

public enum HostSetupError: LocalizedError {
    case unavailable, invalidPackage, wrongComputer, incomplete(String), existingInstallation, existingBrowserSetup
    case trustCheckRequired(String), trustRetryAvailable(String)
    public var errorDescription: String? {
        switch self {
        case .unavailable: return "This download does not include setup for this Mac."
        case .invalidPackage: return "This setup download could not be verified. Download Amplifier again."
        case .wrongComputer: return "This download is for a different kind of Mac."
        case .incomplete(let message): return message
        case .trustCheckRequired(let message), .trustRetryAvailable(let message): return message
        case .existingInstallation: return "Amplifier already has background setup for this Mac login. Open your existing Amplifier as usual, or choose Connect to another computer. This download leaves that installation and its updates unchanged."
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
    public func request(archive: URL, destination: URL, startup: Bool) throws -> Data {
        guard archive.isFileURL, destination.isFileURL else { throw HostSetupError.invalidPackage }
        return try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1, "archive": archive.path, "destination": destination.path,
            "version": version, "revision": source, "target": target, "startup": startup,
            "delivery": ["url": "https://github.com/microsoft/amplifier-unified/releases/download/v\(version)/\(assetName)",
                         "sha256": archiveSHA256, "manifestSha256": manifestSHA256, "target": target]
        ], options: [.sortedKeys])
    }
}

public struct HostSetupResult: Decodable {
    public let schemaVersion: Int
    public let ok: Bool
    public let status: String
    public let root: String?
    public let home: String?
    public let version: String?
    public let launcher: String?
    public let service: Service?
    public let network: Network?
    public let message: String?
    public struct Service: Decodable {
        public let requested: Bool
        public let registered: Bool?
        public let ready: Bool
        public let reason: String?
        public let message: String?
    }
    public struct Network: Decodable {
        public let origin: String
        public let caFingerprint: String
    }
    public init(data: Data, destination: URL) throws {
        guard data.count <= 1_048_576, let result = try? JSONDecoder().decode(Self.self, from: data),
              result.schemaVersion == 1 else { throw HostSetupError.invalidPackage }
        if result.ok {
            guard result.root == destination.path,
                  result.homeDirectory != nil,
                  result.launcher == destination.appendingPathComponent("bin/amplifier-unified").path,
                  let network = result.network, let url = URLComponents(string: network.origin),
                  url.scheme == "https", url.host == "localhost", let port = url.port, (1...65535).contains(port),
                  url.user == nil, url.password == nil, url.path.isEmpty, url.query == nil, url.fragment == nil,
                  network.caFingerprint.range(of: #"^(?:[0-9A-F]{2}:){31}[0-9A-F]{2}$"#, options: .regularExpression) != nil,
                  result.service?.requested == false || (result.service?.registered == true && result.service?.ready == true)
            else { throw HostSetupError.invalidPackage }
        }
        self = result
    }
    /// The verified installed owner supplies this binding; it can be outside
    /// the installation root after an existing-home adoption.
    public var homeDirectory: URL? {
        guard let home, home.hasPrefix("/"), home != "/", !home.utf8.contains(0) else { return nil }
        let url = URL(fileURLWithPath: home, isDirectory: true)
        guard url.standardizedFileURL.path == home else { return nil }
        return url
    }
    public var ready: Bool { ok && service?.requested == true && service?.registered == true && service?.ready == true }
}
