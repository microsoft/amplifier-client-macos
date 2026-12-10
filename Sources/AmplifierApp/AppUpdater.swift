#if os(macOS)
import AppKit
import Sparkle
import ClientCore

/// Sparkle owns verification, staging, installation, rollback and relaunch.
/// A development build without an update channel does not poll a feed.
@MainActor final class AppUpdater: NSObject, SPUUpdaterDelegate {
    private var controller: SPUStandardUpdaterController?
    private var failure: String?
    private var fullFeed: String?
    func start() {
        guard controller == nil else { return }
        if let resources = Bundle.main.resourceURL {
            let host = resources.appendingPathComponent("Host", isDirectory: true)
            let exists = FileManager.default.fileExists(atPath: host.path)
            let delivery = try? Data(contentsOf: host.appendingPathComponent("delivery.json"))
            guard UpdateDistribution.permitsFeed(info: Bundle.main.infoDictionary ?? [:],
                                                hasHostDirectory: exists, delivery: delivery) else {
                failure = "This complete download does not have a matching update channel. Download the complete version for your Mac from the official downloads page."
                return
            }
        }
        guard let feed = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String,
              let url = URLComponents(string: feed), url.scheme == "https", url.host != nil,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              let publicKey = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
              Data(base64Encoded: publicKey)?.count == 32 else { return }
        // Sparkle otherwise prefers a persisted SUFeedURL over Info.plist. A
        // previous client-only override must not strip this full package.
        if Bundle.main.object(forInfoDictionaryKey: "AmplifierDistribution") as? String == "full" {
            fullFeed = feed
        }
        let updater = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)
        do {
            try updater.updater.start()
            controller = updater
        } catch { failure = error.localizedDescription }
    }
    func feedURLString(for updater: SPUUpdater) -> String? { fullFeed }
    var canCheck: Bool { controller?.updater.canCheckForUpdates ?? true }
    var automaticallyChecks: Bool? { controller?.updater.automaticallyChecksForUpdates }
    func setAutomaticallyChecks(_ enabled: Bool) { controller?.updater.automaticallyChecksForUpdates = enabled }
    func check(_ sender: Any? = nil) {
        if let controller { controller.checkForUpdates(sender); return }
        let alert = NSAlert()
        alert.messageText = "Preview updates"
        alert.informativeText = failure ?? "This preview does not have an automatic update channel yet. Official downloads are available on GitHub."
        alert.addButton(withTitle: "Open Downloads"); alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.open(URL(string: "https://github.com/microsoft/amplifier-client-macos/releases")!)
        }
    }
}
#endif
