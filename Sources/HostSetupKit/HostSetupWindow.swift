#if os(macOS)
import AppKit
import ClientCore

/// First-run choice in the full download. Client-only downloads keep their
/// existing connection screen. Host setup runs independently of this window.
@MainActor public final class HostSetupWindow: NSWindowController {
    private let heading = NSTextField(labelWithString: "Welcome to Amplifier")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let primary = NSButton(title: "Set up on this Mac", target: nil, action: nil)
    private let other = NSButton(title: "Connect to another computer…", target: nil, action: nil)
    private let progress = NSProgressIndicator()
    private let connect: (String?) -> Void
    private let browserOnly: Bool
    private let installer: @Sendable () throws -> HostSetupRunner.Outcome
    private let browserTrust: @Sendable (HostSetupResult, Bool) throws -> Void
    private let recovery: (@Sendable () throws -> HostSetupRunner.RecoveryOutcome)?
    private var recoveryFinished = false
    private var result: HostSetupResult?
    private var busy = false
    private var trusted = false
    private var retryTrust = false
    private var remoteConnection: HostConnectionWindow?

    public convenience init(browserOnly: Bool = false, recoveryOnly: Bool = false, connect: @escaping (String?) -> Void) {
        let repair: (@Sendable () throws -> HostSetupRunner.RecoveryOutcome)?
        if recoveryOnly { repair = { try HostSetupRunner.recover() } }
        else { repair = nil }
        self.init(browserOnly: browserOnly, installer: { try HostSetupRunner.install() },
                  recovery: repair, connect: connect)
    }
    init(browserOnly: Bool, installer: @escaping @Sendable () throws -> HostSetupRunner.Outcome,
         browserTrust: @escaping @Sendable (HostSetupResult, Bool) throws -> Void = { try HostSetupRunner.allowLocalBrowser($0, retrySettled: $1) },
         recovery: (@Sendable () throws -> HostSetupRunner.RecoveryOutcome)? = nil,
         connect: @escaping (String?) -> Void) {
        self.connect = connect
        self.browserOnly = browserOnly
        self.installer = installer
        self.browserTrust = browserTrust
        self.recovery = recovery
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 360),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Set up Amplifier"; window.isReleasedWhenClosed = false
        super.init(window: window)
        let stack = NSStackView(views: [heading, detail, progress, primary, other])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        heading.font = .systemFont(ofSize: 24, weight: .semibold)
        detail.font = .systemFont(ofSize: 13); detail.maximumNumberOfLines = 0
        detail.stringValue = "Everything you need is included. Setup adds Amplifier to this Mac and keeps your chats available in the background, including after you sign in. You can also connect to a computer that already runs Amplifier."
        if browserOnly {
            heading.stringValue = "Set up Amplifier on this Mac"
            detail.stringValue = "Everything you need is included. Amplifier runs in the background, including after you sign in. You use it in your browser; the companion app is optional."
        }
        if recovery != nil {
            window.title = "Repair Amplifier"
            heading.stringValue = "Repair your existing Amplifier"
            detail.stringValue = "Repair a known update problem by removing only verified generated cache files. Your chats, settings and running work stay in place. Then continue the normal update in Amplifier. This download does not install a new copy."
            primary.title = "Repair Amplifier"
            other.isHidden = true
        }
        primary.bezelStyle = .rounded; primary.target = self; primary.action = #selector(continueSetup)
        // Opening/activating this choice is not permission to install locally.
        // Keep ordinary Tab/Space activation, but do not consume an incidental
        // Return intended for the previously focused application.
        primary.keyEquivalent = ""
        other.bezelStyle = .rounded; other.target = self; other.action = #selector(connectElsewhere)
        progress.style = .spinning; progress.controlSize = .small; progress.isHidden = true
        window.contentView?.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: window.contentView!.leadingAnchor, constant: 28),
            stack.trailingAnchor.constraint(equalTo: window.contentView!.trailingAnchor, constant: -28),
            stack.topAnchor.constraint(equalTo: window.contentView!.topAnchor, constant: 26),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: window.contentView!.bottomAnchor, constant: -24),
            detail.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        window.center()
    }
    public required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    private func working(_ text: String) {
        busy = true; primary.isEnabled = false; other.isEnabled = false
        window?.standardWindowButton(.closeButton)?.isEnabled = false
        detail.stringValue = text; progress.isHidden = false; progress.startAnimation(nil)
    }
    private func settled() {
        busy = false; primary.isEnabled = true; other.isEnabled = true
        window?.standardWindowButton(.closeButton)?.isEnabled = true
        progress.stopAnimation(nil); progress.isHidden = true
    }
    @objc private func connectElsewhere() {
        guard !busy else { return }
        remoteConnection = HostConnectionWindow { [weak self] origin in
            guard let self else { return }
            if self.browserOnly {
                guard let url = URL(string: origin), NSWorkspace.shared.open(url) else { return }
            }
            self.close(); self.connect(origin)
        }
        remoteConnection?.showWindow(nil)
    }
    @objc private func continueSetup() {
        guard !busy, !primary.isHidden else { return }
        if let recovery {
            if recoveryFinished { close(); connect(nil); return }
            working("Checking and repairing the existing installation. Your running work stays in place.")
            Task { [weak self] in
                do {
                    let outcome = try await Task.detached { try recovery() }.value
                    guard let self else { return }; self.settled(); self.recoveryFinished = true
                    self.heading.stringValue = outcome.result.status == "repaired" ? "Repair complete" : "No repair needed"
                    self.detail.stringValue = outcome.observed
                        ? "Open your existing Amplifier and continue its normal update. Your chats and settings are kept."
                        : "The installation files passed recovery, but the existing app’s status could not be confirmed. Open your existing Amplifier to check it and continue the normal update."
                    self.primary.title = "Done"
                } catch {
                    guard let self else { return }; self.settled(); self.recoveryFinished = true
                    self.heading.stringValue = "Recovery needs attention"
                    self.detail.stringValue = error.localizedDescription
                    self.primary.title = "Close"
                }
            }
            return
        }
        if let result, trusted {
            if browserOnly {
                do { try HostSetupRunner.open(result); close(); connect(result.network?.origin) }
                catch { detail.stringValue = error.localizedDescription }
            } else { close(); connect(result.network?.origin) }
            return
        }
        if let result {
            let retry = retryTrust; retryTrust = false
            let allowBrowser = browserTrust
            working("Enabling this Mac’s secure connection. macOS may ask you to confirm with your password.")
            Task { [weak self] in
                do {
                    try await Task.detached { try allowBrowser(result, retry) }.value
                    guard let self else { return }
                    self.settled(); self.trusted = true
                    self.heading.stringValue = "Amplifier is ready"
                    self.detail.stringValue = self.browserOnly
                        ? "Open Amplifier in your browser, add your AI connection and start a chat. You can install the browser app for easy access."
                        : "Continue to connect this app. Your browser will ask you to approve the connection, then you can add your AI connection and start a chat."
                    self.primary.title = self.browserOnly ? "Open Amplifier" : "Continue"
                } catch {
                    guard let self else { return }; self.settled()
                    self.detail.stringValue = error.localizedDescription
                    if case HostSetupError.existingBrowserSetup = error {
                        self.heading.stringValue = "Amplifier is already running"
                        self.primary.isHidden = true
                    } else if case HostSetupError.trustRetryAvailable = error {
                        self.retryTrust = true; self.primary.title = "Try connection again"
                    } else { self.primary.title = "Check connection again" }
                }
            }
            return
        }
        working("Setting up Amplifier and checking that it is ready. You can keep using your Mac.")
        let install = installer
        Task { [weak self] in
            do {
                let outcome = try await Task.detached { try install() }.value
                guard let self else { return }; self.settled(); self.result = outcome.result
                self.heading.stringValue = "Connect securely"
                self.detail.stringValue = "Allow this Mac to recognize its Amplifier connection. macOS may ask you to confirm. This lets the app and your browser open Amplifier securely."
                self.primary.title = "Enable secure connection"
            } catch {
                guard let self else { return }; self.settled()
                if case HostSetupError.existingInstallation = error {
                    self.heading.stringValue = "Amplifier is already installed"
                    self.detail.stringValue = "Open your existing Amplifier app to continue, or connect to another computer."
                    // A different registration is not a transient setup error.
                    // Keep it intact; do not offer an unchanged install retry
                    // or infer that its service is currently healthy.
                    self.primary.isHidden = true
                } else {
                    self.heading.stringValue = "Setup needs attention"
                    self.detail.stringValue = error.localizedDescription
                    // The installed owner observes/reuses completed setup; an
                    // interrupted first setup resumes only its identical payload.
                    self.primary.title = "Check setup again"
                }
                self.other.title = "Connect to another computer…"
            }
        }
    }
}
#endif
