import Foundation

/// The canonical recovery command owns the allowed files and backup policy.
/// The native window binds its result to the installation it explicitly chose.
public struct HostRecoveryResult: Decodable {
    public let schemaVersion: Int
    public let ok: Bool
    public let status: String
    public let root: String?
    public let message: String?

    public init(data: Data, destination: URL) throws {
        guard data.count <= 1_048_576,
              let value = try? JSONDecoder().decode(Self.self, from: data),
              value.schemaVersion == 1 else { throw HostSetupError.invalidPackage }
        if value.ok {
            guard ["repaired", "unchanged"].contains(value.status),
                  value.root == destination.path else { throw HostSetupError.invalidPackage }
        } else {
            guard value.status == "refused", let message = value.message, !message.isEmpty else {
                throw HostSetupError.invalidPackage
            }
        }
        self = value
    }
}
