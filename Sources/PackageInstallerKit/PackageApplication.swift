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

    /// Keep held Return/Escape repeats from carrying one app-owned decision
    /// into the next. This never answers a macOS consent dialog.
    public static func present(_ alert: NSAlert, defaultButton: Int = 0, cancelButton: Int? = nil) -> NSApplication.ModalResponse {
        precondition(alert.buttons.indices.contains(defaultButton))
        if let cancelButton { precondition(alert.buttons.indices.contains(cancelButton)) }
        for button in alert.buttons { button.keyEquivalent = "" }
        alert.buttons[defaultButton].keyEquivalent = "\r"
        if let cancelButton, cancelButton != defaultButton { alert.buttons[cancelButton].keyEquivalent = "\u{1b}" }
        alert.window.defaultButtonCell = alert.buttons[defaultButton].cell as? NSButtonCell
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            decisionEvent(event, alert: alert, cancelButton: cancelButton)
        }
        defer {
            if let monitor { NSEvent.removeMonitor(monitor) }
            alert.window.orderOut(nil)
        }
        return alert.runModal()
    }

    /// The local monitor's decision rule, separate from WindowServer delivery.
    static func decisionEvent(_ event: NSEvent, alert: NSAlert, cancelButton: Int?) -> NSEvent? {
        guard event.window === alert.window, RunLoop.current.currentMode != .eventTracking else { return event }
        if blocksRepeatedDecision(event) { return nil }
        if event.keyCode == 53, let cancelButton {
            alert.buttons[cancelButton].performClick(nil)
            return nil
        }
        return event
    }

    static func blocksRepeatedDecision(_ event: NSEvent) -> Bool {
        event.isARepeat && [UInt16(36), 76, 53].contains(event.keyCode)
    }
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
        let detail = NSTextField(wrappingLabelWithString: "Your chats and settings stay in place. Wait for setup to confirm its result.")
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

/// Only an explicit override is sent to Unified. The package does not inspect
/// local settings or guess a saved channel from the installation's files.
@MainActor public final class PackageChannelChoice: NSObject {
    public private(set) var selected: ReleaseChannel?
    public let view: NSStackView
    private let summary: NSTextField
    private let change: NSPopUpButton

    public init(selected: ReleaseChannel?) {
        self.selected = selected
        summary = NSTextField(labelWithString: "")
        change = NSPopUpButton(frame: .zero, pullsDown: true)
        change.addItems(withTitles: ["Change…", "Use the saved channel"] + ReleaseChannel.allCases.map(\.title))
        change.setAccessibilityLabel("Change release channel")
        let row = NSStackView(views: [summary, change]); row.spacing = 12
        let detail = NSTextField(wrappingLabelWithString: "Recommended is used for a new installation unless you choose another channel.")
        detail.textColor = .secondaryLabelColor
        view = NSStackView(views: [row, detail]); view.orientation = .vertical
        view.alignment = .leading; view.spacing = 6
        view.frame = NSRect(x: 0, y: 0, width: 380, height: 62)
        super.init()
        change.target = self; change.action = #selector(changed)
        updateSummary()
    }

    @objc private func changed() {
        let index = change.indexOfSelectedItem
        guard index >= 1 else { return }
        selected = index == 1 ? nil : ReleaseChannel.allCases[index - 2]
        updateSummary()
    }

    private func updateSummary() {
        summary.stringValue = "Channel: " + (selected?.title ?? "Use the saved channel")
        change.selectItem(at: 0)
        for (index, item) in (change.menu?.items ?? []).enumerated() {
            item.state = (index == 1 && selected == nil || index >= 2 && ReleaseChannel.allCases[index - 2] == selected) ? .on : .off
        }
    }
}
#endif
