#if os(macOS)
import AppKit
import ClientCore

/// First-run choice in the full download. Client-only downloads keep their
/// existing connection screen. Host setup runs independently of this window.
@MainActor final class HostSetupWindow: NSWindowController {
    private let heading = NSTextField(labelWithString: "Welcome to Amplifier")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let primary = NSButton(title: "Set up on this Mac", target: nil, action: nil)
    private let other = NSButton(title: "Connect to another computer…", target: nil, action: nil)
    private let progress = NSProgressIndicator()
    private let connect: (String?) -> Void
    private var result: HostSetupResult?
    private var busy = false
    private var trusted = false

    init(connect: @escaping (String?) -> Void) {
        self.connect = connect
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 300),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Set up Amplifier"; window.isReleasedWhenClosed = false
        super.init(window: window)
        let stack = NSStackView(views: [heading, detail, progress, primary, other])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        heading.font = .systemFont(ofSize: 24, weight: .semibold)
        detail.font = .systemFont(ofSize: 13); detail.maximumNumberOfLines = 0
        detail.stringValue = "Everything you need is included. Setup adds Amplifier to this Mac and keeps your chats available in the background, including after you sign in. You can also connect to a computer that already runs Amplifier."
        primary.bezelStyle = .rounded; primary.target = self; primary.action = #selector(continueSetup)
        primary.keyEquivalent = "\r"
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
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    private func working(_ text: String) {
        busy = true; primary.isEnabled = false; other.isEnabled = false
        detail.stringValue = text; progress.isHidden = false; progress.startAnimation(nil)
    }
    private func settled() {
        busy = false; primary.isEnabled = true; other.isEnabled = true
        progress.stopAnimation(nil); progress.isHidden = true
    }
    @objc private func connectElsewhere() {
        guard !busy else { return }; close(); connect(nil)
    }
    @objc private func continueSetup() {
        guard !busy else { return }
        if let result, trusted {
            close(); connect(result.network?.origin); return
        }
        if let result {
            working("Enabling this Mac’s secure connection. macOS may ask you to confirm with your password.")
            Task { [weak self] in
                do {
                    try await Task.detached { try HostSetupRunner.allowLocalBrowser(result) }.value
                    guard let self else { return }
                    self.settled(); self.trusted = true
                    self.heading.stringValue = "Amplifier is ready"
                    self.detail.stringValue = "Continue to connect this app. Your browser will ask you to approve the connection, then you can add your AI connection and start a chat."
                    self.primary.title = "Continue"
                } catch {
                    guard let self else { return }; self.settled()
                    self.detail.stringValue = error.localizedDescription
                    self.primary.title = "Enable secure connection"
                }
            }
            return
        }
        working("Setting up Amplifier and checking that it is ready. You can keep using your Mac.")
        Task { [weak self] in
            do {
                let outcome = try await Task.detached { try HostSetupRunner.install() }.value
                guard let self else { return }; self.settled(); self.result = outcome.result
                self.heading.stringValue = "Connect securely"
                self.detail.stringValue = "Allow this Mac to recognize its Amplifier connection. macOS may ask you to confirm. This lets the app and your browser open Amplifier securely."
                self.primary.title = "Enable secure connection"
            } catch {
                guard let self else { return }; self.settled()
                self.heading.stringValue = "Setup needs attention"
                self.detail.stringValue = error.localizedDescription
                // An uncertain setup result may include an active service. Do
                // not present another install as the automatic next step.
                self.primary.isEnabled = false
                self.other.title = "Open connection settings…"
            }
        }
    }
}
#endif
