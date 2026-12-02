#if os(macOS)
import AppKit
import CoreFoundation

/// The package has modal entry points rather than application.run(). Complete
/// AppKit's launch once and keep its event loop running while setup works.
@MainActor public enum PackageApplication {
    public static let shared: NSApplication = {
        let application = NSApplication.shared
        application.setActivationPolicy(.regular)
        application.finishLaunching()
        return application
    }()

    private static var working = false
    private enum ProgressFailure: Error, LocalizedError {
        case alreadyWorking
        var errorDescription: String? { "Setup is already running. Wait for its result." }
    }
    @MainActor private final class Completion<Value: Sendable> {
        var result: Result<Value, Error>?
    }

    /// Presentation only: invoke the existing setup/handshake once, off the UI
    /// thread. Closing a modal session does not repeat or cancel that operation.
    public static func perform<Value: Sendable>(_ operation: @escaping @Sendable () throws -> Value) throws -> Value {
        guard !working else { throw ProgressFailure.alreadyWorking }
        working = true
        defer { working = false }
        let application = shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 160),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Amplifier Installer"; window.isReleasedWhenClosed = false
        window.identifier = NSUserInterfaceItemIdentifier("packageSetupProgress")
        window.tabbingMode = .disallowed; window.center()
        let progress = NSProgressIndicator()
        progress.style = .spinning; progress.isIndeterminate = true
        progress.controlSize = .regular; progress.setAccessibilityLabel("Setting up Amplifier")
        let title = NSTextField(labelWithString: "Setting up Amplifier…")
        title.font = .systemFont(ofSize: 15, weight: .medium)
        let detail = NSTextField(wrappingLabelWithString: "This can take a few minutes. Your chats and settings stay in place.")
        let labels = NSStackView(views: [title, detail]); labels.orientation = .vertical
        labels.alignment = .leading; labels.spacing = 8
        let content = NSStackView(views: [progress, labels]); content.spacing = 16
        content.translatesAutoresizingMaskIntoConstraints = false
        window.contentView!.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: window.contentView!.leadingAnchor, constant: 28),
            content.trailingAnchor.constraint(equalTo: window.contentView!.trailingAnchor, constant: -28),
            content.centerYAnchor.constraint(equalTo: window.contentView!.centerYAnchor)
        ])
        progress.startAnimation(nil); window.makeKeyAndOrderFront(nil)
        defer { progress.stopAnimation(nil); window.orderOut(nil); window.close() }

        let completion = Completion<Value>()
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result(catching: operation)
            // Target AppKit's modal mode explicitly: default-mode callbacks do
            // not establish progress while the synchronous entry is modal.
            RunLoop.main.perform(inModes: [.modalPanel]) {
                MainActor.assumeIsolated {
                    completion.result = result
                    application.stopModal()
                }
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
        while completion.result == nil { application.runModal(for: window) }
        return try completion.result!.get()
    }
}
#endif
