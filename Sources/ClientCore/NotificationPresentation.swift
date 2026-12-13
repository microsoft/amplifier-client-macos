import Foundation

/// Notification appearance only. Routing and delivery identity stay with the caller.
public struct NotificationPresentation: Equatable {
    public let title: String
    public let subtitle = ""
    public let body: String
    public let threadIdentifier = "amplifier"

    public init(chatTitle: String, summary: String, preview: String? = nil,
                serviceName: String = "", serviceCount: Int = 1) {
        let name = chatTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Amplifier" : chatTitle
        title = serviceCount > 1 ? name + " · " + serviceName : name
        body = preview ?? summary
    }
}