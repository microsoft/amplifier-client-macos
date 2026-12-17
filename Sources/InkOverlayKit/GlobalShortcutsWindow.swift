#if os(macOS)
import AppKit
import Carbon

/// Thread-safe teardown holder for the local NSEvent monitor and suspension state.
private final class RecorderMonitorBox: @unchecked Sendable {
    var monitor: Any?
    var wasRecording = false
    var onDeinitRestore: (@MainActor () -> Void)?

    func clear() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        wasRecording = false
    }

    deinit {
        let restore = wasRecording ? onDeinitRestore : nil
        if let monitor {
            if Thread.isMainThread {
                NSEvent.removeMonitor(monitor)
            } else {
                nonisolated(unsafe) let detached = monitor
                DispatchQueue.main.async { NSEvent.removeMonitor(detached) }
            }
        }
        if let restore {
            if Thread.isMainThread {
                MainActor.assumeIsolated { restore() }
            } else {
                DispatchQueue.main.async { MainActor.assumeIsolated { restore() } }
            }
        }
    }
}

/// Native macOS panel for configuring Amplifier's opt-in global shortcuts
/// (Quick Message, Edit Ink Overlay, and Push-to-Talk).
@MainActor
public final class GlobalShortcutsWindow: NSWindowController, NSWindowDelegate {
    private let defaults: UserDefaults
    private let onChanged: () -> Void
    private let onRecordingChanged: (Bool) -> Void
    private let currentFailures: () -> [String: HotkeyRegistrationError]

    private let inkEnabledCheckbox = NSButton(checkboxWithTitle: "Enable Global Ink Shortcuts (Quick Message & Edit Ink)", target: nil, action: nil)
    private let pttEnabledCheckbox = NSButton(checkboxWithTitle: "Enable Global Push-to-Talk Shortcut", target: nil, action: nil)
    private var recorderButtons: [InkHotkeyAction: NSButton] = [:]
    private let feedbackLabel = NSTextField(wrappingLabelWithString: "")

    public private(set) var recordingAction: InkHotkeyAction?
    private let monitorBox = RecorderMonitorBox()

    public init(
        defaults: UserDefaults = .standard,
        onChanged: @escaping () -> Void,
        onRecordingChanged: @escaping (Bool) -> Void,
        currentFailures: @escaping () -> [String: HotkeyRegistrationError]
    ) {
        self.defaults = defaults
        self.onChanged = onChanged
        self.onRecordingChanged = onRecordingChanged
        self.currentFailures = currentFailures

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 470, height: 310),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        panel.title = "Global Shortcuts"
        panel.isFloatingPanel = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.center()
        super.init(window: panel)
        monitorBox.onDeinitRestore = { onRecordingChanged(false) }
        panel.delegate = self
        buildUI(in: panel)
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func present() {
        refresh()
        window?.center()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    public func refresh() {
        inkEnabledCheckbox.state = GlobalHotkeyManager.inkShortcutsEnabled(in: defaults) ? .on : .off
        pttEnabledCheckbox.state = GlobalHotkeyManager.pushToTalkShortcutEnabled(in: defaults) ? .on : .off
        for action in InkHotkeyAction.allCases {
            guard let button = recorderButtons[action] else { continue }
            if recordingAction == action {
                button.title = "Press shortcut… (Esc to cancel)"
                button.bezelColor = .controlAccentColor
            } else {
                let combo = GlobalHotkeyManager.combo(for: action, in: defaults)
                button.title = combo.displayString
                button.bezelColor = nil
            }
        }
        if recordingAction == nil {
            let failures = currentFailures()
            if failures.isEmpty {
                feedbackLabel.textColor = .secondaryLabelColor
                feedbackLabel.stringValue = "Click any shortcut to record a new key combination (include ⌃, ⌥, or ⌘; avoid reserved system chords). Defaults avoid other assistants' shortcuts."
            } else {
                feedbackLabel.textColor = .systemOrange
                let detail = failures.sorted { $0.key < $1.key }
                    .map { "\(InkHotkeyAction(rawValue: $0.key)?.displayTitle ?? $0.key): \($0.value.userDescription)" }
                    .joined(separator: "; ")
                feedbackLabel.stringValue = "Shortcut unavailable — pick another combination (\(detail))."
            }
        }
    }

    private func buildUI(in panel: NSWindow) {
        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 12
        root.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 16, right: 20)
        root.translatesAutoresizingMaskIntoConstraints = false

        let heading = NSTextField(labelWithString: "Configure Amplifier Global Shortcuts")
        heading.font = .systemFont(ofSize: 15, weight: .semibold)
        root.addArrangedSubview(heading)

        inkEnabledCheckbox.target = self
        inkEnabledCheckbox.action = #selector(toggleInkEnabled)
        root.addArrangedSubview(inkEnabledCheckbox)

        pttEnabledCheckbox.target = self
        pttEnabledCheckbox.action = #selector(togglePTTEnabled)
        root.addArrangedSubview(pttEnabledCheckbox)

        let grid = NSGridView(views: InkHotkeyAction.allCases.map { action in
            let title = NSTextField(labelWithString: action.displayTitle + ":")
            title.alignment = .right
            title.font = .systemFont(ofSize: 13)
            let button = NSButton(title: "", target: self, action: #selector(recordButtonClicked(_:)))
            button.bezelStyle = .rounded
            button.tag = InkHotkeyAction.allCases.firstIndex(of: action) ?? 0
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: 210).isActive = true
            recorderButtons[action] = button
            return [title, button]
        })
        grid.rowSpacing = 10
        grid.columnSpacing = 12
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).xPlacement = .leading
        root.addArrangedSubview(grid)

        feedbackLabel.font = .systemFont(ofSize: 11.5)
        feedbackLabel.textColor = .secondaryLabelColor
        feedbackLabel.maximumNumberOfLines = 3
        feedbackLabel.preferredMaxLayoutWidth = 430
        root.addArrangedSubview(feedbackLabel)

        let footer = NSStackView()
        footer.orientation = .horizontal
        footer.spacing = 8
        let reset = NSButton(title: "Reset Defaults", target: self, action: #selector(resetDefaults))
        reset.bezelStyle = .rounded
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let done = NSButton(title: "Done", target: self, action: #selector(closeWindow))
        done.bezelStyle = .rounded
        done.keyEquivalent = "\r"
        footer.addArrangedSubview(reset)
        footer.addArrangedSubview(spacer)
        footer.addArrangedSubview(done)
        footer.widthAnchor.constraint(equalToConstant: 430).isActive = true
        root.addArrangedSubview(footer)

        let container = NSView(frame: panel.contentRect(forFrameRect: panel.frame))
        container.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            root.topAnchor.constraint(equalTo: container.topAnchor),
            root.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
        panel.contentView = container
    }

    @objc private func toggleInkEnabled() {
        stopRecording()
        defaults.set(inkEnabledCheckbox.state == .on, forKey: GlobalHotkeyManager.inkPreferenceKey)
        onChanged()
        refresh()
    }

    @objc private func togglePTTEnabled() {
        stopRecording()
        defaults.set(pttEnabledCheckbox.state == .on, forKey: GlobalHotkeyManager.pushToTalkPreferenceKey)
        onChanged()
        refresh()
    }

    @objc private func recordButtonClicked(_ sender: NSButton) {
        guard sender.tag >= 0, sender.tag < InkHotkeyAction.allCases.count else { return }
        let action = InkHotkeyAction.allCases[sender.tag]
        if recordingAction == action {
            stopRecording()
            refresh()
            return
        }
        startRecording(for: action)
    }

    public func startRecording(for action: InkHotkeyAction) {
        stopRecording()
        recordingAction = action
        monitorBox.wasRecording = true
        onRecordingChanged(true)
        feedbackLabel.textColor = .labelColor
        feedbackLabel.stringValue = "Press a new shortcut for \(action.displayTitle) (include ⌃, ⌥, or ⌘). Press Esc to cancel."
        refresh()

        monitorBox.monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            self?.handleRecordedKeyEvent(event) ?? event
        }
    }

    @discardableResult
    func handleRecordedKeyEvent(_ event: NSEvent) -> NSEvent? {
        guard let activeAction = recordingAction else { return event }
        // Strictly scope recording to this panel; never swallow keys addressed to other windows.
        guard let panel = window, event.window === panel else {
            stopRecording()
            refresh()
            return event
        }
        let relevantMods = event.modifierFlags.intersection([.control, .option, .shift, .command])
        if Int(event.keyCode) == kVK_Escape && relevantMods.isEmpty {
            stopRecording()
            refresh()
            return nil
        }
        guard let combo = HotkeyCombo.from(keyCode: event.keyCode, modifierFlags: event.modifierFlags) else {
            feedbackLabel.textColor = .systemOrange
            feedbackLabel.stringValue = "Shortcut cannot be a reserved system key or bare typing key — include ⌃, ⌥+⇧, or ⌘+⇧."
            return nil
        }
        let result = GlobalHotkeyManager.setCombo(combo, for: activeAction, in: defaults)
        switch result {
        case .saved:
            stopRecording()
            onChanged()
            refresh()
        case .invalidShortcut:
            feedbackLabel.textColor = .systemOrange
            feedbackLabel.stringValue = "Invalid or reserved shortcut — choose a different combination."
        case .conflictsWith(let other):
            feedbackLabel.textColor = .systemOrange
            feedbackLabel.stringValue = "\(combo.displayString) is already assigned to \(other.displayTitle). Choose a different shortcut."
        }
        return nil
    }

    public func stopRecording() {
        let wasRecording = recordingAction != nil || monitorBox.wasRecording
        recordingAction = nil
        monitorBox.clear()
        if wasRecording {
            onRecordingChanged(false)
        }
    }

    @objc private func resetDefaults() {
        stopRecording()
        GlobalHotkeyManager.resetCombos(in: defaults)
        onChanged()
        refresh()
    }

    @objc private func closeWindow() {
        stopRecording()
        window?.orderOut(nil)
    }

    public func windowDidResignKey(_ notification: Notification) {
        if recordingAction != nil {
            stopRecording()
            refresh()
        }
    }

    public func windowWillClose(_ notification: Notification) {
        stopRecording()
    }
}
#endif
