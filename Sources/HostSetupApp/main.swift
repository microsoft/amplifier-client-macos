import AppKit
import HostSetupKit

/// Standalone presentation of Unified setup. No companion, connection registry,
/// Sparkle updater or second service is installed by this executable.
@MainActor final class SetupApplication: NSObject, NSApplicationDelegate {
    private var setup: HostSetupWindow?
    func applicationDidFinishLaunching(_ notification: Notification) {
        guard HostSetupRunner.available else {
            let alert = NSAlert()
            alert.messageText = "This setup download is incomplete"
            alert.informativeText = "Download the complete Amplifier Host installer for this Mac."
            alert.runModal(); NSApp.terminate(nil); return
        }
        let recovery = Bundle.main.object(forInfoDictionaryKey: "AmplifierRecoveryOnly") as? Bool == true
        setup = HostSetupWindow(browserOnly: true, recoveryOnly: recovery) { _ in NSApp.terminate(nil) }
        setup?.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

MainActor.assumeIsolated {
    let application = NSApplication.shared
    let delegate = SetupApplication()
    application.setActivationPolicy(.regular)
    application.delegate = delegate
    withExtendedLifetime(delegate) { application.run() }
}
