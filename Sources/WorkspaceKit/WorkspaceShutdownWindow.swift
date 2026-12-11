#if os(macOS)
import AppKit
import CoreFoundation

/// Presentation for the app's already-confirmed Quit. The installed service
/// owner still performs and confirms each stop; this window never retries it.
@MainActor public final class WorkspaceShutdownWindow: NSWindowController {
    private struct BackgroundWindow {
        let window: NSWindow
        let content: NSView
        let alpha: CGFloat
        let accessibilityEnabled: Bool
    }
    @MainActor private final class Completion {
        var result: Result<Void, Error>?
    }
    private let progress = NSProgressIndicator()
    private var background: [BackgroundWindow] = []
    private var presented = false

    public init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 150),
            styleMask: [.titled], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "Amplifier"; window.isReleasedWhenClosed = false
        window.identifier = NSUserInterfaceItemIdentifier("workspaceShutdown")
        window.tabbingMode = .disallowed; window.center()
        window.setAccessibilityModal(true)
        progress.style = .spinning; progress.isIndeterminate = true
        progress.controlSize = .regular; progress.setAccessibilityLabel("Shutting down")
        let message = NSTextField(labelWithString: "Shutting down…")
        message.font = .systemFont(ofSize: 15, weight: .medium)
        message.setAccessibilityIdentifier("workspaceShutdownMessage")
        let detail = NSTextField(wrappingLabelWithString: "Waiting for this Mac’s service to stop. Your chats are kept.")
        let labels = NSStackView(views: [message, detail])
        labels.orientation = .vertical; labels.alignment = .leading; labels.spacing = 8
        let content = NSStackView(views: [progress, labels])
        content.spacing = 16; content.translatesAutoresizingMaskIntoConstraints = false
        window.contentView!.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: window.contentView!.leadingAnchor, constant: 28),
            content.trailingAnchor.constraint(equalTo: window.contentView!.trailingAnchor, constant: -28),
            content.centerYAnchor.constraint(equalTo: window.contentView!.centerYAnchor)
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public func show() {
        if !presented {
            presented = true
            // Keep the actual pages, editors and first responders. AppKit's
            // app-modal loop owns input exclusion; dimming explains it visually.
            background = NSApp.windows.compactMap { candidate in
                guard candidate !== window, candidate.isVisible, let content = candidate.contentView else { return nil }
                let saved = BackgroundWindow(window: candidate, content: content, alpha: content.alphaValue,
                                             accessibilityEnabled: candidate.isAccessibilityEnabled())
                content.alphaValue *= 0.45
                candidate.setAccessibilityEnabled(false)
                return saved
            }
            progress.startAnimation(nil)
        }
        showWindow(nil); window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window?.displayIfNeeded()
    }

    /// Keep AppKit's modal event handling live while one original installed
    /// stop runs off the UI thread. An interrupted modal cannot repeat the stop.
    public func waitForStop(_ operation: @escaping @Sendable () throws -> Void) throws {
        show()
        let completion = Completion()
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try operation() }
            RunLoop.main.perform(inModes: [.modalPanel]) {
                MainActor.assumeIsolated {
                    completion.result = result
                    NSApp.stopModal()
                }
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
        while completion.result == nil { NSApp.runModal(for: window!) }
        try completion.result!.get()
    }

    /// End the busy presentation before reporting a failure. This restores
    /// presentation only; it cannot claim or undo an installed stop outcome.
    public func finish() {
        progress.stopAnimation(nil); window?.orderOut(nil); close()
        for saved in background {
            if saved.window.contentView === saved.content { saved.content.alphaValue = saved.alpha }
            saved.window.setAccessibilityEnabled(saved.accessibilityEnabled)
        }
        background.removeAll(); presented = false
    }

    /// An explicit app-only exit does not confirm, retry or undo a service
    /// operation. The latest draft must still be saved before allowing exit.
    public static func confirmQuitAfterFailure(_ error: Error,
        preserveDraft: () throws -> Void
    ) throws -> Bool {
        let alert = NSAlert(); alert.alertStyle = .warning
        alert.messageText = "Amplifier couldn’t finish shutting down"
        alert.informativeText = "Work on this Mac may still be running. You can quit the app without trying to stop it again.\n\n" + error.localizedDescription
        alert.addButton(withTitle: "Keep Amplifier Open")
        alert.addButton(withTitle: "Quit Anyway")
        guard alert.runModal() == .alertSecondButtonReturn else { return false }
        try preserveDraft()
        return true
    }
}
#endif
