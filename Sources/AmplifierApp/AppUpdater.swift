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
    var changed: (() -> Void)?
    var prepareRelaunch: (() async -> Bool)?
    var cancelRelaunch: (() async -> Void)?
    private(set) var relaunching = false
    private(set) var summary = "Desktop app updates have not been checked."
    private var available = false
    private var cycle = UUID()
    private var pendingInstall: (() -> Void)?
    private var preparing = false
    var awaitingRelaunch: Bool { pendingInstall != nil }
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
    var canCheck: Bool { !preparing && (pendingInstall != nil || (controller?.updater.canCheckForUpdates ?? true)) }
    var automaticallyChecks: Bool? { controller?.updater.automaticallyChecksForUpdates }
    func setAutomaticallyChecks(_ enabled: Bool) { controller?.updater.automaticallyChecksForUpdates = enabled }
    func check(_ sender: Any? = nil) {
        if pendingInstall != nil { continueRelaunch(); return }
        if let controller {
            guard controller.updater.canCheckForUpdates else { return }
            cycle = UUID(); available = false; summary = "Checking app updates…"; changed?()
            controller.checkForUpdates(sender); return
        }
        let alert = NSAlert()
        alert.messageText = "Preview updates"
        alert.informativeText = failure ?? "This preview does not have an automatic update channel yet. Official downloads are available on GitHub."
        alert.addButton(withTitle: "Open Downloads"); alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.open(URL(string: "https://github.com/microsoft/amplifier-client-macos/releases")!)
        }
    }
    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        available = true; summary = "An app update is available."; changed?()
    }
    func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        available = false; summary = "Desktop app is up to date."; changed?()
    }
    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        pendingInstall = installHandler; continueRelaunch()
        return true
    }
    private func continueRelaunch() {
        guard pendingInstall != nil, !preparing else { return }
        preparing = true
        let selected = cycle
        Task {
            defer { preparing = false; changed?() }
            let ready = await prepareRelaunch?() == true
            guard cycle == selected else { return }
            guard ready else {
                summary = "Save unfinished edits or finish signing in before reopening the app."; changed?()
                return
            }
            // Sparkle retains its installer, verification and rollback. This
            // callback is a continuation of this original cycle, never a retry.
            guard let installHandler = pendingInstall else { return }
            pendingInstall = nil; relaunching = true; installHandler()
        }
    }
    func updaterWillRelaunchApplication(_ updater: SPUUpdater) { relaunching = true }
    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        relaunching = false; pendingInstall = nil; cycle = UUID()
        if !isNoUpdate(error) { summary = "The app update did not finish. You can check again." }
        changed?()
        Task { await cancelRelaunch?() }
    }
    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        guard !relaunching else { return }
        pendingInstall = nil; cycle = UUID()
        if let error, !isNoUpdate(error) { summary = "The app update did not finish. You can check again." }
        if error == nil && available { summary = "An app update is available." }
        changed?()
        Task { await cancelRelaunch?() }
    }
    private func isNoUpdate(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == SUSparkleErrorDomain && error.code == Int(SUError.noUpdateError.rawValue)
    }
}
#endif
