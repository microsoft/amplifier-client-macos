import Foundation

public enum PackageFailure: Error, LocalizedError {
    case refused(String)
    case cancelled
    public static let cancelledExitStatus: Int32 = 2
    public var errorDescription: String? {
        switch self {
        case .refused(let message): return message
        case .cancelled: return "Setup wasn’t completed. Your chats and settings were kept."
        }
    }
}

public enum ReleaseChannel: String, CaseIterable, Codable, Sendable {
    case recommended, preview, experimental
    public var title: String { rawValue.capitalized }
}

/// These are build inputs, carried inside the signed package. This is not a
/// second release catalogue: the pinned Python only runs Unified's bootstrap.
public struct BootstrapConfiguration: Codable {
    public struct Python: Codable {
        public let url: String
        public let sha256: String
        public let size: Int
        public let executable: String
    }
    public let schemaVersion: Int
    public let bootstrapSHA256: String
    public let python: [String: Python]

    public func selectedPython(target: String) throws -> Python {
        guard schemaVersion == 1, Self.hash(bootstrapSHA256),
              Set(python.keys) == ["darwin-aarch64", "darwin-x86_64"],
              let selected = python[target], Self.hash(selected.sha256),
              (1...200_000_000).contains(selected.size),
              let url = URLComponents(string: selected.url), url.scheme == "https",
              url.host != nil, url.user == nil, url.password == nil,
              url.fragment == nil,
              selected.executable == "python/bin/python3.13" else {
            throw PackageFailure.refused("The signed installer has incomplete download information.")
        }
        return selected
    }
    public static func hash(_ value: String) -> Bool {
        value.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil
    }
}

public struct IntendedAccount: Codable, Equatable, Sendable {
    public let uid: UInt32
    public let gid: UInt32
    public let name: String
    public let home: String

    public init(uid: UInt32, gid: UInt32, name: String, home: String) throws {
        guard uid >= 501, gid > 0, !name.isEmpty, name != "root", name != "loginwindow",
              !name.contains("/"), !name.utf8.contains(0), home.hasPrefix("/"), home != "/",
              !home.utf8.contains(0), URL(fileURLWithPath: home).standardizedFileURL.path == home else {
            throw PackageFailure.refused("Sign in to the account that will use Amplifier, then open Installer again.")
        }
        self.uid = uid; self.gid = gid; self.name = name; self.home = home
    }

    /// No inherited PATH, Python, credential or root-home settings cross the
    /// boundary. launchctl selects the signed-in user's GUI bootstrap namespace.
    public func command(executable: String, channel: ReleaseChannel?) -> [String] {
        var arguments = ["asuser", String(uid), "/usr/bin/sudo", "-n", "-H", "-u", "#\(uid)", "--",
                         "/usr/bin/env", "-i", "HOME=\(home)", "USER=\(name)", "LOGNAME=\(name)",
                         "PATH=/usr/bin:/bin:/usr/sbin:/sbin", executable, "user-install"]
        if let channel { arguments += ["--channel", channel.rawValue] }
        return arguments
    }
}

public struct PublicTrustRequest: Codable, Sendable {
    public let schemaVersion: Int
    public let installationID: String
    public let root: String
    public let home: String
    public let origin: String
    public let caSHA256: String
    public let caPEM: String
    public let leafPEM: String

    public var stableName: String { "amplifier-\(installationID).local" }
    public func hostname() throws -> String {
        guard schemaVersion == 1,
              installationID.range(of: "^[a-f0-9]{32}$", options: .regularExpression) != nil,
              BootstrapConfiguration.hash(caSHA256),
              [root, home].allSatisfy({ $0.hasPrefix("/") && $0 != "/" && !$0.utf8.contains(0)
                  && URL(fileURLWithPath: $0).standardizedFileURL.path == $0 }),
              let url = URLComponents(string: origin), url.scheme == "https",
              let hostname = url.host, ["localhost", stableName, "127.0.0.1", "::1", "[::1]"].contains(hostname),
              url.user == nil, url.password == nil, url.path.isEmpty,
              url.query == nil, url.fragment == nil, let port = url.port, (1...65535).contains(port),
              caPEM.utf8.count <= 32_768, leafPEM.utf8.count <= 32_768 else {
            throw PackageFailure.refused("Amplifier's local certificate identity could not be confirmed.")
        }
        return hostname == "[::1]" ? "::1" : hostname
    }
}
