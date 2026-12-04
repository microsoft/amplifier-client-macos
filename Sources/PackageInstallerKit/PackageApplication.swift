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

    public struct CompletionChoice: Equatable {
        public let open: Bool
        /// Nil means no new choice was offered. It must not replace a saved
        /// decision when repairing or reopening an existing installation.
        public let computerAccess: Bool?
    }

    public static func confirmSoftwareRemoval(_ offer: SoftwareRemovalOffer, canClearNativeSettings: Bool = true) -> SoftwareRemovalDecision {
        let alert = NSAlert(); alert.messageText = "Remove Amplifier for all accounts?"
        alert.informativeText = "Amplifier and its Installer will be removed from this Mac for every account. Other accounts’ data, credentials, services and running work stay. Shared certificate trust stays. This does not remove your host or its chats."
        alert.addButton(withTitle: "Cancel"); alert.addButton(withTitle: "Remove for All Accounts")
        alert.window.identifier = NSUserInterfaceItemIdentifier("sharedSoftwareRemoval")
        let clear = NSButton(checkboxWithTitle: "Also clear my native app settings and browser sign-ins", target: nil, action: nil)
        clear.state = .off; clear.identifier = NSUserInterfaceItemIdentifier("sharedSoftwareRemovalSettings")
        clear.isEnabled = canClearNativeSettings
        if !canClearNativeSettings {
            alert.informativeText += "\n\nPending or unconfirmed native messages, a draft, an unfinished operation or unreadable native state must be kept. Native settings will stay in this account."
        }
        clear.frame = NSRect(x: 0, y: 0, width: 440, height: 24); alert.accessoryView = clear
        guard present(alert, cancelButton: 0) == .alertSecondButtonReturn else {
            return SoftwareRemovalDecision(offer: offer, confirmed: false)
        }
        if canClearNativeSettings && clear.state == .on {
            let second = NSAlert(); second.messageText = "Clear this account’s native settings too?"
            second.informativeText = "Removes saved native connections and credentials, native preferences, login startup and named embedded-browser profiles for this account. Pending or unconfirmed native messages and drafts prevent this option. Accepted native reply records may be cleared; host chats, workspaces, downloads, other browsers, remote grants and other accounts stay."
            second.addButton(withTitle: "Cancel"); second.addButton(withTitle: "Clear My Settings and Remove")
            second.window.identifier = NSUserInterfaceItemIdentifier("sharedSoftwareRemovalSettingsConfirmation")
            guard present(second, cancelButton: 0) == .alertSecondButtonReturn else {
                return SoftwareRemovalDecision(offer: offer, confirmed: false)
            }
        }
        return SoftwareRemovalDecision(offer: offer, confirmed: true, clearNativeSettings: canClearNativeSettings && clear.state == .on)
    }

    /// Present the installed owner's confirmed result. This returns a choice;
    /// the caller keeps the existing durable handoff and opening authorities.
    public static func finishInstallation(ready: Bool, stopped: Bool,
                                          offerComputerSetup: Bool) -> CompletionChoice {
        let finish = NSAlert(); finish.messageText = ready ? "Amplifier is ready" : "Amplifier is installed"
        finish.informativeText = ready
            ? "Amplifier is in Applications. Closing a window keeps work running; Quit stops this Mac’s service after confirmation."
            : "Open Amplifier to start this Mac’s service. Choose Done to leave it stopped."
        finish.addButton(withTitle: "Open Amplifier"); finish.addButton(withTitle: "Done")
        finish.window.identifier = NSUserInterfaceItemIdentifier("packageSetupCompletion")
        let computer = NSButton(checkboxWithTitle: "Use this Mac’s browser and apps", target: nil, action: nil)
        if offerComputerSetup {
            computer.state = .on
            computer.identifier = NSUserInterfaceItemIdentifier("packageComputerSetupChoice")
            computer.frame = NSRect(x: 0, y: 0, width: 390, height: 24)
            finish.accessoryView = computer
            finish.informativeText += "\n\nWhen you open Amplifier, macOS will ask for any needed access. Uncheck this to connect later in Computers."
        }
        // Starting a stopped installation remains the explicit Open choice,
        // never a trailing setup keystroke. Done saves a choice without acting.
        let response = present(finish, defaultButton: stopped ? 1 : 0, cancelButton: 1)
        let confirmed = response == .alertFirstButtonReturn || response == .alertSecondButtonReturn
        return CompletionChoice(open: response == .alertFirstButtonReturn,
                                computerAccess: offerComputerSetup && confirmed ? computer.state == .on : nil)
    }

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
    private enum NativePlan: Sendable { case setup(BootstrapPlan), removal(RemovalPlan) }
    private enum NativeDecision: Sendable { case setup(BootstrapDecision), removal(RemovalPlan.Decision) }
    private final class PlanDecision: @unchecked Sendable {
        let plan: NativePlan
        private let condition = NSCondition()
        private var response: Result<NativeDecision, Error>?
        init(_ plan: NativePlan) { self.plan = plan }
        func resolve(_ result: Result<NativeDecision, Error>) {
            condition.lock(); defer { condition.unlock() }
            guard response == nil else { return }
            response = result; condition.signal()
        }
        func wait() throws -> NativeDecision {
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
        try performOperation(account: account) { choose in
            try operation { plan in
                guard plan.canConfirm, plan.action != nil,
                      case .setup(let answer) = try choose(.setup(plan)) else { throw ProgressFailure.unavailablePlan }
                return answer
            }
        }
    }
    public static func performRemoval<Value: Sendable>(account: IntendedAccount,
        _ operation: @escaping @Sendable (@escaping @Sendable (RemovalPlan) throws -> RemovalPlan.Decision) throws -> Value
    ) throws -> Value {
        try performOperation(account: account, removing: true) { choose in
            try operation { plan in
                guard case .removal(let answer) = try choose(.removal(plan)) else { throw ProgressFailure.unavailablePlan }
                return answer
            }
        }
    }

    private static func performOperation<Value: Sendable>(account: IntendedAccount?, removing: Bool = false,
        _ operation: @escaping @Sendable (@escaping @Sendable (NativePlan) throws -> NativeDecision) throws -> Value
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
        progress.controlSize = .regular; progress.setAccessibilityLabel(removing ? "Checking removal" : "Setting up Amplifier")
        let title = NSTextField(labelWithString: removing ? "Checking Amplifier removal…" : "Setting up Amplifier…")
        title.font = .systemFont(ofSize: 15, weight: .medium)
        let detail = NSTextField(wrappingLabelWithString: removing
            ? "Wait for the original operation to confirm its result. Closing this window does not repeat removal."
            : "Your chats and settings stay in place. Wait for setup to confirm its result.")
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
                    guard account != nil else {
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
                let decision: NativeDecision
                switch request.plan {
                case .setup(let plan): decision = .setup(present(plan, account: account))
                case .removal(let plan): decision = .removal(presentRemoval(plan, account: account))
                }
                completion.presentingPlan = false
                request.resolve(.success(decision))
                progress.startAnimation(nil); window.makeKeyAndOrderFront(nil)
            } else { application.runModal(for: window) }
        }
        return try completion.result!.get()
    }

    private static func presentRemoval(_ plan: RemovalPlan, account: IntendedAccount) -> RemovalPlan.Decision {
        let alert = NSAlert(); alert.messageText = "Remove Amplifier for \(account.name)?"
        alert.informativeText = plan.message +
            "\n\nThe shared Mac application and Installer are a separate removal step. Other computers are unchanged."
        alert.addButton(withTitle: "Cancel"); alert.addButton(withTitle: "Remove host")
        alert.window.identifier = NSUserInterfaceItemIdentifier("packageRemovalPlan")
        let paths = NSTextView(frame: NSRect(x: 0, y: 0, width: 460, height: 160))
        paths.isEditable = false; paths.isSelectable = true; paths.font = .systemFont(ofSize: 12)
        var pathSections: [String] = [
            "Removes:\n" + plan.softwarePaths.joined(separator: "\n"),
            "Keeps:\n" + plan.retainedPaths.joined(separator: "\n")
        ]
        if plan.canDeleteData {
            pathSections.append("Optional local records:\n" + plan.dataPaths.joined(separator: "\n"))
        }
        paths.string = pathSections.joined(separator: "\n\n")
        paths.setAccessibilityLabel("Removal paths")
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 460, height: 160))
        scroll.hasVerticalScroller = true; scroll.borderType = .bezelBorder; scroll.documentView = paths
        paths.isVerticallyResizable = true; paths.autoresizingMask = [.width]
        paths.textContainer?.widthTracksTextView = true
        let deletion = NSButton(checkboxWithTitle: "Also delete the listed local app database and session settings", target: nil, action: nil)
        let accessory = NSStackView(views: [scroll]); accessory.orientation = .vertical; accessory.alignment = .leading
        if plan.canDeleteData {
            deletion.identifier = NSUserInterfaceItemIdentifier("packageRemovalData")
            deletion.state = .off
            let detail = NSTextField(wrappingLabelWithString: plan.deleteDataMessage)
            accessory.addArrangedSubview(deletion); accessory.addArrangedSubview(detail)
        }
        accessory.frame = NSRect(x: 0, y: 0, width: 460, height: plan.canDeleteData ? 240 : 160)
        scroll.widthAnchor.constraint(equalToConstant: 460).isActive = true
        scroll.heightAnchor.constraint(equalToConstant: 160).isActive = true
        alert.accessoryView = accessory
        shared.activate(ignoringOtherApps: true)
        guard present(alert, cancelButton: 0) == .alertSecondButtonReturn else { return .cancel }
        guard plan.canDeleteData && deletion.state == .on else { return .keepData }
        let confirm = NSAlert(); confirm.messageText = "Delete these local Amplifier records?"
        confirm.informativeText = plan.deleteDataMessage + "\n\n" + plan.dataPaths.joined(separator: "\n")
        confirm.addButton(withTitle: "Cancel"); confirm.addButton(withTitle: "Delete listed records and remove")
        confirm.window.identifier = NSUserInterfaceItemIdentifier("packageRemovalDataConfirmation")
        return present(confirm, cancelButton: 0) == .alertSecondButtonReturn ? .deleteLocalRecords : .cancel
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
