import Foundation

/// Sparkle remains the updater. A full download must never subscribe to the
/// client-only archive channel and discard its bundled first-install payload.
public enum UpdateDistribution {
    public static func permitsFeed(info: [String: Any], hasHostDirectory: Bool, delivery: Data?) -> Bool {
        if !hasHostDirectory {
            return info["AmplifierDistribution"] == nil && info["AmplifierHostTarget"] == nil
        }
        guard info["AmplifierDistribution"] as? String == "full",
              let target = info["AmplifierHostTarget"] as? String,
              let delivery, (try? HostPayload(data: delivery, target: target)) != nil else { return false }
        return info["SUFeedURL"] as? String ==
            "https://github.com/microsoft/amplifier-client-macos/releases/latest/download/appcast-full-\(target).xml"
    }
}
