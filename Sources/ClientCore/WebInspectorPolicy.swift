import Foundation

/// Opt-in debug policy controlling Safari Web Inspector attachment for WKWebView.
/// Disabled by default so everyday installs never expose live web views to inspection.
public enum WebInspectorPolicy {
    public static let defaultsKey = "webInspectorEnabled"
    public static let environmentKey = "AMPLIFIER_WEB_INSPECTOR"

    /// Returns an explicit override when `AMPLIFIER_WEB_INSPECTOR` is set to a
    /// recognized boolean token; returns `nil` when unset or unrecognized.
    public static func environmentOverride(
        _ environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool? {
        guard let raw = environment[environmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
            !raw.isEmpty else {
            return nil
        }
        switch raw {
        case "1", "true", "yes", "on": return true
        case "0", "false", "no", "off": return false
        default: return nil
        }
    }

    public static func isEnabled(
        defaults: UserDefaults = .standard,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        if let override = environmentOverride(environment) { return override }
        return defaults.bool(forKey: defaultsKey)
    }

    public static func setEnabled(_ enabled: Bool, in defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: defaultsKey)
    }
}
