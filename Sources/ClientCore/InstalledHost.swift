import Foundation

public struct InstalledHostSnapshot: Sendable {
    public let installation: ManagedLocalInstallation
    public let ready: Bool
    public let registered: Bool
    public let state: String
    public let caCertificate: String?
    public let caFingerprint: String?
    public init(data: Data, root: URL) throws {
        let result = try HostSetupResult(data: data, destination: root)
        guard result.root == root.path, let home = result.homeDirectory,
              result.launcher == root.appendingPathComponent("bin/amplifier-unified").path,
              let network = result.network, network.hostname != nil,
              let service = result.service,
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let fields = object["service"] as? [String: Any],
              let health = fields["health"] as? [String: Any],
              let state = health["service"] as? String else { throw HostSetupError.invalidPackage }
        installation = try ManagedLocalInstallation(root: root.path, home: home.path, origin: network.origin)
        caCertificate = network.caCertificate; caFingerprint = network.caFingerprint
        self.state = state; registered = service.registered == true
        ready = result.ok && result.ready && health["ok"] as? Bool == true && state == "running"
    }
    public var stopped: Bool { registered && state == "stopped" }
}
