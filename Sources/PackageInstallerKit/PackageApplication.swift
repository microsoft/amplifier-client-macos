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
        case unavailablePlan
        var errorDescription: String? {
            switch self {
            case .alreadyWorking: return "Setup is already running. Wait for its result."
            case .unavailablePlan: return "Setup could not confirm its next step. Wait for its result before trying again."
            }
        }
    }
    /// The one background operation waits here while AppKit presents its plan.
    /// This carries a decision only; the bootstrap retains installation custody.
    private final class PlanDecision: @unchecked Sendable {
        let plan: BootstrapPlan
        private let condition = NSCondition()
        private var response: Result<BootstrapDecision, Error>?
        init(_ plan: BootstrapPlan) { self.plan = plan }
        func resolve(_ result: Result<BootstrapDecision, Error>) {
            condition.lock(); defer { condition.unlock() }
            guard response == nil else { return }
            response = result; condition.signal()
        }
        func wait() throws -> BootstrapDecision {
            condition.lock(); defer { condition.unlock() }
            while response == nil { condition.wait() }
            return try response!.get()
        }
    }
    @MainActor private final class Completion<Value: Sendable> {
        var result: Result<Value, Error>?
        var pendingPlan: PlanDecision?
        var presentingPlan = false
    }

    /// Presentation only: invoke the existing setup/handshake once, off the UI
    /// thread. Closing a modal session does not repeat or cancel that operation.
    public static func perform<Value: Sendable>(_ operation: @escaping @Sendable () throws -> Value) throws -> Value {
        try performOperation(account: nil) { _ in try operation() }
    }

    /// Discovery and confirmation stay in one bootstrap process. Each callback
    /// pauses only that original operation and receives one explicit decision.
    public static func perform<Value: Sendable>(account: IntendedAccount,
        _ operation: @escaping @Sendable (@escaping @Sendable (BootstrapPlan) throws -> BootstrapDecision) throws -> Value
    ) throws -> Value {
        try performOperation(account: account, operation)
    }

    private static func performOperation<Value: Sendable>(account: IntendedAccount?,
        _ operation: @escaping @Sendable (@escaping @Sendable (BootstrapPlan) throws -> BootstrapDecision) throws -> Value
    ) throws -> Value {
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
            let result = Result {
                try operation { plan in
                    guard account != nil, plan.canConfirm, plan.action != nil else {
                        throw ProgressFailure.unavailablePlan
                    }
                    let decision = PlanDecision(plan)
                    RunLoop.main.perform(inModes: [.modalPanel]) {
                        MainActor.assumeIsolated {
                            guard completion.result == nil, completion.pendingPlan == nil,
                                  !completion.presentingPlan else {
                                decision.resolve(.failure(ProgressFailure.unavailablePlan)); return
                            }
                            completion.pendingPlan = decision
                            application.stopModal()
                        }
                    }
                    CFRunLoopWakeUp(CFRunLoopGetMain())
                    return try decision.wait()
                }
            }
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
        while completion.result == nil {
            if let request = completion.pendingPlan, let account {
                completion.pendingPlan = nil; completion.presentingPlan = true
                // End the progress modal before presenting a decision. The
                // worker cannot complete beneath this alert: it is waiting for
                // this one response, not running a second operation.
                progress.stopAnimation(nil); window.orderOut(nil)
                let decision = present(request.plan, account: account)
                completion.presentingPlan = false
                request.resolve(.success(decision))
                progress.startAnimation(nil); window.makeKeyAndOrderFront(nil)
            } else { application.runModal(for: window) }
        }
        return try completion.result!.get()
    }

    private static func present(_ plan: BootstrapPlan, account: IntendedAccount) -> BootstrapDecision {
        let action: String
        switch plan.action {
        case .install: action = "Install Amplifier"
        case .update: action = "Update Amplifier"
        case .repair: action = "Repair Amplifier"
        case nil: return .cancel
        }
        let alert = NSAlert(); alert.messageText = "\(action) for \(account.name)"
        var details = [plan.message, "Version: \(plan.version)"]
        if let installed = plan.installedVersion { details.append("Installed version: \(installed)") }
        details.append("Your chats, settings and update preferences stay in place. If needed, Installer will allow this installation’s secure local connection for all users of this Mac.")
        alert.informativeText = details.joined(separator: "\n\n")
        alert.addButton(withTitle: plan.requiresPrivateFolder ? "Make private and continue" : action)
        alert.addButton(withTitle: "Cancel")
        alert.window.identifier = NSUserInterfaceItemIdentifier("packageSetupPlan")
        var changedChannel: ReleaseChannel?
        let channels = PackageChannelChoice(selected: plan.channel) { channel in
            changedChannel = channel
            shared.stopModal(withCode: .alertThirdButtonReturn)
        }
        alert.accessoryView = channels.view
        shared.activate(ignoringOtherApps: true)
        let result = withExtendedLifetime(channels) { present(alert, cancelButton: 1) }
        if result == .alertThirdButtonReturn, let changedChannel { return .chooseChannel(changedChannel) }
        guard result == .alertFirstButtonReturn else { return .cancel }
        return plan.requiresPrivateFolder ? .confirmPrivateFolder : .confirm
    }
}

/// Display the bootstrap's actual channel. A different choice returns the
/// current plan to that same owner; native code does not preview another recipe.
@MainActor public final class PackageChannelChoice: NSObject {
    public let selected: ReleaseChannel
    public let view: NSStackView
    private let change: NSPopUpButton
    private let onChange: (ReleaseChannel) -> Void

    public init(selected: ReleaseChannel, onChange: @escaping (ReleaseChannel) -> Void) {
        self.selected = selected; self.onChange = onChange
        let summary = NSTextField(labelWithString: "Channel: \(selected.title)")
        change = NSPopUpButton(frame: .zero, pullsDown: true)
        change.addItems(withTitles: ["Change…"] + ReleaseChannel.allCases.map(\.title))
        change.setAccessibilityLabel("Change release channel")
        view = NSStackView(views: [summary, change]); view.spacing = 12
        view.frame = NSRect(x: 0, y: 0, width: 380, height: 30)
        super.init()
        change.target = self; change.action = #selector(changed)
        for (index, channel) in ReleaseChannel.allCases.enumerated() {
            change.item(at: index + 1)?.state = channel == selected ? .on : .off
        }
    }

    @objc private func changed() {
        let index = change.indexOfSelectedItem
        change.selectItem(at: 0)
        guard (1...ReleaseChannel.allCases.count).contains(index) else { return }
        let channel = ReleaseChannel.allCases[index - 1]
        if channel != selected { onChange(channel) }
    }
}
#endif
