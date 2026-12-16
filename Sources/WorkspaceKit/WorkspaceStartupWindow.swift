#if os(macOS)
import AppKit

/// Presentation only. The app's existing local operation owns observation and
/// startup; closing this window neither cancels nor repeats that operation.
@MainActor public final class WorkspaceStartupWindow: NSWindowController {
    private let message = NSTextField(labelWithString: "Opening Amplifier…")
    private let progress = NSProgressIndicator()

    public init(status: String = "Opening Amplifier…") {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 140),
            styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "Amplifier"; window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed; window.center()
        progress.style = .spinning; progress.isIndeterminate = true; progress.controlSize = .regular
        progress.setAccessibilityLabel("Opening Amplifier"); progress.startAnimation(nil)
        message.stringValue = status
        progress.setAccessibilityLabel(status)
        message.font = .systemFont(ofSize: 15, weight: .medium)
        message.maximumNumberOfLines = 0
        message.setAccessibilityIdentifier("workspaceStartupMessage")
        let content = NSStackView(views: [progress, message])
        content.spacing = 14; content.translatesAutoresizingMaskIntoConstraints = false
        window.contentView?.addSubview(content)
        NSLayoutConstraint.activate([
            content.centerXAnchor.constraint(equalTo: window.contentView!.centerXAnchor),
            content.centerYAnchor.constraint(equalTo: window.contentView!.centerYAnchor),
            content.leadingAnchor.constraint(greaterThanOrEqualTo: window.contentView!.leadingAnchor, constant: 24),
            content.trailingAnchor.constraint(lessThanOrEqualTo: window.contentView!.trailingAnchor, constant: -24)
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public func show() {
        showWindow(nil); window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    public func starting() { serviceAction("start") }
    public func setStatus(_ status: String) {
        message.stringValue = status
        progress.setAccessibilityLabel(status)
    }
    public func serviceAction(_ action: String) {
        switch action {
        case "start": message.stringValue = "Starting Amplifier…"
        case "stop": message.stringValue = "Stopping Amplifier…"
        case "restart": message.stringValue = "Restarting Amplifier…"
        default: break
        }
        progress.setAccessibilityLabel(message.stringValue)
    }
    /// A user-closed progress window must not reopen a workspace when the
    /// background operation finishes. A later explicit Open can show it again.
    public func finish() -> Bool {
        let wasVisible = window?.isVisible == true
        close(); return wasVisible
    }
}
#endif
