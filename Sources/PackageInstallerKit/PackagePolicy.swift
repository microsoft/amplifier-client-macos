import Foundation
import CoreFoundation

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

/// Presentation facts from the canonical setup owner, never local discovery or
/// permission to act without its matching single-use choice.
public struct BootstrapPlan: Sendable, Equatable {
    public enum Action: String, Sendable { case install, update, repair }
    public let token: String
    public let action: Action?
    public let channel: ReleaseChannel
    public let version: String
    public let installedVersion: String?
    public let canConfirm: Bool
    public let requiresPrivateFolder: Bool
    public let message: String

    public init(data: Data) throws {
        let value = try BootstrapFrame.object(data)
        guard Set(value.keys) == ["schemaVersion", "event", "token", "action", "channel", "version",
                                  "installedVersion", "canConfirm", "requiresPrivateFolder", "message"],
              BootstrapFrame.schema(value), value["event"] as? String == "plan",
              let token = value["token"] as? String,
              token.utf8.count == 32, token.range(of: "^[a-f0-9]{32}$", options: .regularExpression) != nil,
              let channel = (value["channel"] as? String).flatMap(ReleaseChannel.init(rawValue:)),
              let version = value["version"] as? String, Self.version(version),
              let allowed = BootstrapFrame.boolean(value["canConfirm"]),
              let requiresPrivateFolder = BootstrapFrame.boolean(value["requiresPrivateFolder"]),
              let message = value["message"] as? String, BootstrapFrame.message(message) else {
            throw BootstrapFrame.invalid
        }
        let action: Action?
        if value["action"] is NSNull { action = nil }
        else {
            guard let parsed = (value["action"] as? String).flatMap(Action.init(rawValue:)) else { throw BootstrapFrame.invalid }
            action = parsed
        }
        let installed: String?
        if value["installedVersion"] is NSNull { installed = nil }
        else {
            guard let text = value["installedVersion"] as? String, Self.version(text) else { throw BootstrapFrame.invalid }
            installed = text
        }
        guard allowed == (action != nil), !requiresPrivateFolder || action == .update else { throw BootstrapFrame.invalid }
        self.token = token; self.action = action; self.channel = channel; self.version = version
        installedVersion = installed; canConfirm = allowed; self.message = message
        self.requiresPrivateFolder = requiresPrivateFolder
    }
    private static func version(_ value: String) -> Bool {
        value.utf8.count <= 128 && value.range(of: "\\A[0-9]+\\.[0-9]+\\.[0-9]+\\z", options: .regularExpression) != nil
    }
}

public enum BootstrapDecision: Sendable, Equatable {
    case confirm, confirmPrivateFolder, cancel, chooseChannel(ReleaseChannel)

    func data(for plan: BootstrapPlan) throws -> Data {
        guard plan.canConfirm else { throw BootstrapFrame.invalid }
        var value: [String: Any] = ["schemaVersion": 1, "token": plan.token]
        switch self {
        case .confirm:
            guard !plan.requiresPrivateFolder else { throw BootstrapFrame.invalid }
            value["decision"] = "confirm"
        case .confirmPrivateFolder:
            guard plan.requiresPrivateFolder else { throw BootstrapFrame.invalid }
            value["decision"] = "confirm"; value["privateFolderConsent"] = true
        case .cancel: value["decision"] = "cancel"
        case .chooseChannel(let channel):
            guard channel != plan.channel else { throw BootstrapFrame.invalid }
            value["decision"] = "choose-channel"; value["channel"] = channel.rawValue
        }
        var result = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]); result.append(10)
        guard result.count <= 4096 else { throw BootstrapFrame.invalid }
        return result
    }
}

enum BootstrapFrame {
    static var invalid: PackageFailure { .refused("Setup returned an unconfirmed response. Its operation has been kept; check its result before trying again.") }
    static func object(_ data: Data) throws -> [String: Any] {
        guard !data.isEmpty, data.count <= 131_072,
              let value = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { throw invalid }
        return value
    }
    static func message(_ value: String) -> Bool {
        (1...4096).contains(value.utf8.count) &&
            !value.unicodeScalars.contains(where: { $0.value < 32 && $0.value != 10 && $0.value != 9 })
    }
    static func boolean(_ value: Any?) -> Bool? {
        guard let value = value as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
        return value.boolValue
    }
    static func schema(_ value: [String: Any]) -> Bool {
        guard let schema = value["schemaVersion"] as? NSNumber,
              CFGetTypeID(schema) != CFBooleanGetTypeID(), String(cString: schema.objCType) != "d" else { return false }
        return schema.int64Value == 1
    }
}
