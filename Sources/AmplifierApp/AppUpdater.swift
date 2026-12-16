#if os(macOS)
import AppKit
import Sparkle
import ClientCore
import WorkspaceKit

/// Sparkle owns verification, staging, installation, rollback and relaunch.
/// A development build without an update channel does not poll a feed.
@MainActor final class AppUpdater: NSObject, SPUUpdaterDelegate {
    private var controller: SPUStandardUpdaterController?
    private var failure: String?
    private var fullTarget: String?
    private var configurationFeed: String?
    private var admission = DesktopUpdateAdmission()
    private var channel: SavedUpdateChannel?
    var changed: (() -> Void)?
    var readChannel: ((String) async throws -> SavedUpdateChannel)?
    var prepareRelaunch: (() async -> WorkspaceRestartPreparation)?
    var cancelRelaunch: (() async -> Void)?
    var showRelaunchRefusal: ((WorkspaceRestartRefusal) -> Void)?
    private(set) var relaunchRefusal: WorkspaceRestartRefusal?
    private(set) var relaunching = false
    private(set) var summary = "Desktop app updates have not been checked."
    private(set) var available = false
    private var cycle = UUID()
    private var pendingInstall: (() -> Void)?
    private var preparing = false
    var awaitingRelaunch: Bool { pendingInstall != nil }
    var updateMenuTitle: String { awaitingRelaunch ? "Continue Update…" : "Check for Updates…" }
    init(controller: SPUStandardUpdaterController? = nil) {
        self.controller = controller
        super.init()
    }
    func start() {
        guard controller == nil else { return }
        if let resources = Bundle.main.resourceURL {
            let host = resources.appendingPathComponent("Host", isDirectory: true)
            let exists = FileManager.default.fileExists(atPath: host.path)
            let delivery = try? Data(contentsOf: host.appendingPathComponent("delivery.json"))
            let bootstrap = resources.appendingPathComponent("Bootstrap", isDirectory: true)
            let hasBootstrap = FileManager.default.fileExists(atPath: bootstrap.appendingPathComponent("bootstrap.json").path)
                && FileManager.default.fileExists(atPath: bootstrap.appendingPathComponent("amplifier-unified-bootstrap.pyz").path)
            guard UpdateDistribution.permitsFeed(info: Bundle.main.infoDictionary ?? [:],
                                                hasHostDirectory: exists, delivery: delivery,
                                                hasBootstrapDirectory: hasBootstrap) else {
                failure = "This download does not have a matching update channel. Download Amplifier from the official downloads page."
                return
            }
        }
        guard let feed = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String,
              let url = URLComponents(string: feed), url.scheme == "https", url.host != nil,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              let publicKey = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
              Data(base64Encoded: publicKey)?.count == 32 else { return }
        // This bundle URL is used only during Sparkle construction. Full and thin
        // checks first read the managed installation's saved channel locally.
        let distribution = Bundle.main.object(forInfoDictionaryKey: "AmplifierDistribution") as? String
        if distribution == "full" {
            fullTarget = Bundle.main.object(forInfoDictionaryKey: "AmplifierHostTarget") as? String
            configurationFeed = feed
        } else if distribution == "thin" {
            #if arch(arm64)
            fullTarget = "darwin-aarch64"
            #else
            fullTarget = "darwin-x86_64"
            #endif
            configurationFeed = feed
        }
        defer { configurationFeed = nil }
        let updater = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)
        do {
            try updater.updater.start()
            controller = updater
        } catch { failure = error.localizedDescription }
    }
    func feedURLString(for updater: SPUUpdater) -> String? {
        guard fullTarget != nil else { return nil } // Independent client-only feed.
        // Empty deliberately refuses configuration outside an admitted cycle;
        // nil would let Sparkle fall back to a saved or global bundle feed.
        return configurationFeed ?? channel?.feed.absoluteString ?? ""
    }
    var canCheck: Bool { !preparing && !admission.isPending && (pendingInstall != nil || (controller?.updater.canCheckForUpdates ?? true)) }
    var canCheckSilently: Bool {
        canCheck && !awaitingRelaunch && !relaunching && controller != nil && controller?.updater.sessionInProgress == false
    }
    var automaticallyChecks: Bool? { controller?.updater.automaticallyChecksForUpdates }
    func setAutomaticallyChecks(_ enabled: Bool) { controller?.updater.automaticallyChecksForUpdates = enabled }
    /// Probe only: Sparkle reports availability through the existing delegates,
    /// without its standard checking/no-update UI or resuming a deferred install.
    func checkSilently() {
        guard canCheckSilently, let updater = controller?.updater else { return }
        if fullTarget != nil {
            beginChannelRead(.information, waitingForSession: false)
            return
        }
        cycle = UUID(); available = false; summary = "Checking app updates…"; changed?()
        updater.checkForUpdateInformation()
    }
    func check(_ sender: Any? = nil) {
        if resumePendingInstall() { return }
        if let controller {
            guard !admission.isPending, controller.updater.canCheckForUpdates else { return }
            if fullTarget != nil && !controller.updater.sessionInProgress {
                // Read locally before a manual Sparkle check: declining a manual
                // check would display an error while we were merely waiting.
                beginChannelRead(.manual, waitingForSession: false)
                return
            }
            if controller.updater.sessionInProgress { controller.checkForUpdates(sender); return }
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
    private static let channelPendingDomain = "com.microsoft.amplifier.update-channel-pending"
    private func isChannelPending(_ error: Error?) -> Bool {
        guard let error else { return false }
        return (error as NSError).domain == Self.channelPendingDomain
    }
    private func kind(_ value: SPUUpdateCheck) -> DesktopUpdateAdmission.Kind? {
        switch value {
        case .updates: return .manual
        case .updatesInBackground: return .background
        case .updateInformation: return .information
        @unknown default: return nil
        }
    }
    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        guard fullTarget != nil else { return }
        guard let kind = kind(updateCheck) else { throw CompanionError.uncertain }
        if let saved = admission.admit(kind) {
            channel = saved
            cycle = UUID(); available = false; summary = "Checking app updates…"; changed?()
            return
        }
        // A new session, including one with a cached Sparkle update, needs only
        // the local saved channel. No catalog/recipe request precedes admission.
        // Sparkle owns automatic scheduling. Its gate is synchronous; decline
        // this original session before any feed access, then continue its kind
        // exactly once after both the local read and the decline have completed.
        admission.waitForSession()
        beginChannelRead(kind, waitingForSession: true)
        throw NSError(domain: Self.channelPendingDomain, code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "Reading this installation’s update channel."])
    }
    private func beginChannelRead(_ kind: DesktopUpdateAdmission.Kind, waitingForSession: Bool) {
        guard let target = fullTarget,
              let id = admission.begin(kind, waitingForSession: waitingForSession) else { return }
        summary = "Reading this installation’s update channel…"; changed?()
        Task {
            do {
                guard let readChannel else { throw CompanionError.changedService }
                let saved = try await readChannel(target)
                guard saved.target == target else { throw CompanionError.changedService }
                guard admission.receive(id, channel: saved) else { return }
                continueChannelCheck()
            } catch {
                guard admission.cancel(id) else { return }
                summary = "This installation’s update channel could not be read. You can check again."; changed?()
            }
        }
    }
    private func continueChannelCheck() {
        guard let updater = controller?.updater,
              let kind = admission.continuation(sessionInProgress: updater.sessionInProgress) else { return }
        if kind == .background && !updater.automaticallyChecksForUpdates {
            admission.cancel()
            summary = "Automatic desktop update checks are off."; changed?(); return
        }
        switch kind {
        case .manual: updater.checkForUpdates()
        case .background: updater.checkForUpdatesInBackground()
        case .information: updater.checkForUpdateInformation()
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
        postponeInstall(installHandler)
        return true
    }
    func postponeInstall(_ installHandler: @escaping () -> Void) {
        pendingInstall = installHandler; relaunchRefusal = nil
        changed?(); continueRelaunch()
    }
    /// The app menu and Settings share this original continuation. Sparkle's
    /// standard install button consumes its handler on the first click.
    @discardableResult func resumePendingInstall() -> Bool {
        guard pendingInstall != nil else { return false }
        continueRelaunch(); return true
    }
    private func continueRelaunch() {
        guard pendingInstall != nil, !preparing else { return }
        preparing = true
        let selected = cycle
        Task {
            defer { preparing = false; changed?() }
            let result = await prepareRelaunch?() ?? .blocked(WorkspaceRestartRefusal(.unavailable))
            guard cycle == selected else { return }
            guard result.isReady else {
                if case let .blocked(refusal) = result {
                    relaunchRefusal = refusal
                    summary = refusal.message + " Choose Amplifier → Continue Update when you’re ready."
                    changed?(); showRelaunchRefusal?(refusal)
                }
                return
            }
            // Channel selection governs new checks, not an already-admitted
            // signed update. Sparkle owns cached/deferred continuation and its
            // normal Cancel/Skip/Dismiss behavior; no catalog or preference
            // reread can revoke this original continuation.
            // Sparkle retains its installer, verification and rollback. This
            // callback is a continuation of this original cycle, never a retry.
            guard let installHandler = pendingInstall else { return }
            pendingInstall = nil; relaunchRefusal = nil
            summary = "Reopening Amplifier to finish the update…"
            relaunching = true; installHandler()
        }
    }
    func clearPendingInstall() {
        pendingInstall = nil; relaunchRefusal = nil; cycle = UUID()
    }
    func updaterWillRelaunchApplication(_ updater: SPUUpdater) { relaunching = true }
    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        if isChannelPending(error) { return }
        relaunching = false; clearPendingInstall()
        if !isNoUpdate(error) { summary = "The app update did not finish. You can check again." }
        changed?()
        Task { await cancelRelaunch?() }
    }
    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        if isChannelPending(error) {
            admission.sessionFinished(); continueChannelCheck(); changed?()
            return
        }
        guard !relaunching else { return }
        clearPendingInstall()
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
