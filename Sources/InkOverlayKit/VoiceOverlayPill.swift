#if os(macOS)
import AppKit
import Foundation

/// Visual state rendered by the top-center floating Voice HUD pill.
public enum VoicePillState: Equatable, Sendable {
    case hidden
    case starting
    case ready(shortcutHint: String, micMode: String, replyMode: String, muted: Bool, talking: Bool)
    case notice(String)
}

@MainActor
private final class VoicePillPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Thread-safe timer holder so `deinit` deterministically invalidates active timers.
private final class TimerBox: @unchecked Sendable {
    var timer: Timer?
    func replace(_ next: Timer?) {
        timer?.invalidate()
        timer = next
    }
    deinit {
        let existing = timer
        timer = nil
        if let existing {
            if Thread.isMainThread {
                existing.invalidate()
            } else {
                nonisolated(unsafe) let detached = existing
                DispatchQueue.main.async { detached.invalidate() }
            }
        }
    }
}

/// Animated 4-dot live audio indicator used in the top-center floating Voice pill.
@MainActor
private final class VoiceLevelDotsView: NSView {
    private var dots: [NSView] = []
    private var phase: Int = 0
    private let timerBox = TimerBox()

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 3
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        for _ in 0..<4 {
            let dot = NSView()
            dot.wantsLayer = true
            dot.layer?.cornerRadius = 2
            dot.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.55).cgColor
            dot.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                dot.widthAnchor.constraint(equalToConstant: 4),
                dot.heightAnchor.constraint(equalToConstant: 4)
            ])
            dots.append(dot)
            stack.addArrangedSubview(dot)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setAnimating(_ active: Bool) {
        if active && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            guard timerBox.timer == nil else { return }
            timerBox.replace(Timer.scheduledTimer(withTimeInterval: 0.16, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in self?.step() }
            })
            step()
        } else {
            timerBox.replace(nil)
            let alpha: CGFloat = active ? 0.85 : 0.35
            for dot in dots {
                dot.layer?.backgroundColor = NSColor.white.withAlphaComponent(alpha).cgColor
            }
        }
    }

    private func step() {
        phase = (phase + 1) % dots.count
        for (idx, dot) in dots.enumerated() {
            let active = idx == phase || idx == (phase + 2) % dots.count
            dot.layer?.backgroundColor = NSColor.white.withAlphaComponent(active ? 0.95 : 0.35).cgColor
        }
    }

    func stop() {
        setAnimating(false)
    }
}

/// Top-center frosted dark floating Voice pill inspired by native macOS HUD capsules.
/// Displays voice startup progress, live listening/ready state, mic toggle, and stop control
/// with `sharingType = .none` so screen captures remain clean.
@MainActor
public final class VoiceOverlayPillController {
    public private(set) var state: VoicePillState = .hidden
    public private(set) var panel: NSPanel?

    public var onMicAction: (() -> Void)?
    public var onReplyModeAction: (() -> Void)?
    public var onStopAction: (() -> Void)?
    public var onDismissAction: (() -> Void)?
    public var onNoticeExpired: (() -> Void)?

    public var overlayWindowID: Int? {
        guard let panel, panel.windowNumber > 0 else { return nil }
        return panel.windowNumber
    }

    private let presentsPanel: Bool
    private let dismissButton = NSButton(frame: .zero)
    private let label = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    private let dotsView = VoiceLevelDotsView(frame: .zero)
    private let micButton = NSButton(frame: .zero)
    private let speakerButton = NSButton(frame: .zero)
    private let stopButton = NSButton(frame: .zero)
    private let stack = NSStackView()
    private let noticeTimerBox = TimerBox()
    private var hasPositionedForSession = false

    public init(presentsPanel: Bool = true) {
        self.presentsPanel = presentsPanel
        ensurePanel()
    }

    public func update(_ newState: VoicePillState) {
        let wasHidden = (state == .hidden)
        guard state != newState else { return }
        state = newState
        noticeTimerBox.replace(nil)

        if case .hidden = newState {
            dotsView.stop()
            spinner.stopAnimation(nil)
            hasPositionedForSession = false
            panel?.orderOut(nil)
            return
        }

        ensurePanel()
        applyState(newState)
        layoutAndPosition(recenter: wasHidden || !hasPositionedForSession)
        hasPositionedForSession = true

        if presentsPanel {
            panel?.orderFrontRegardless()
        }

        if case .notice = newState {
            noticeTimerBox.replace(Timer.scheduledTimer(withTimeInterval: 4.5, repeats: false) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, case .notice = self.state else { return }
                    self.update(.hidden)
                    self.onNoticeExpired?()
                }
            })
        }
    }

    public func shutdown() {
        noticeTimerBox.replace(nil)
        dotsView.stop()
        spinner.stopAnimation(nil)
        hasPositionedForSession = false
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
        state = .hidden
    }

    private func ensurePanel() {
        guard panel == nil else { return }
        let frame = NSRect(x: 0, y: 0, width: 248, height: 38)
        let p = VoicePillPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isFloatingPanel = true
        p.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.hidesOnDeactivate = false
        p.sharingType = .none
        p.ignoresMouseEvents = false
        p.isMovableByWindowBackground = true

        let effect = NSVisualEffectView(frame: NSRect(origin: .zero, size: frame.size))
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.appearance = NSAppearance(named: .darkAqua)
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 19
        effect.layer?.masksToBounds = true
        effect.layer?.backgroundColor = NSColor(calibratedWhite: 0.12, alpha: 0.62).cgColor
        effect.layer?.borderWidth = 1
        effect.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor

        let smallSym = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        let medSym = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)

        dismissButton.title = ""
        dismissButton.isBordered = false
        dismissButton.imagePosition = .imageOnly
        dismissButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Dismiss")?
            .withSymbolConfiguration(smallSym)
        dismissButton.contentTintColor = .white.withAlphaComponent(0.75)
        dismissButton.target = self
        dismissButton.action = #selector(handleDismiss)
        dismissButton.toolTip = "Dismiss"
        dismissButton.setAccessibilityLabel("Dismiss")
        dismissButton.wantsLayer = true
        dismissButton.layer?.cornerRadius = 11
        dismissButton.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.12).cgColor
        dismissButton.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            dismissButton.widthAnchor.constraint(equalToConstant: 22),
            dismissButton.heightAnchor.constraint(equalToConstant: 22)
        ])

        label.font = .systemFont(ofSize: 12.5, weight: .medium)
        label.textColor = .white.withAlphaComponent(0.95)
        label.lineBreakMode = .byTruncatingTail
        label.setAccessibilityIdentifier("voice-pill-label")
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.appearance = NSAppearance(named: .darkAqua)
        spinner.isDisplayedWhenStopped = false

        micButton.title = ""
        micButton.isBordered = false
        micButton.imagePosition = .imageOnly
        micButton.image = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: "Microphone")?
            .withSymbolConfiguration(medSym)
        micButton.contentTintColor = .white
        micButton.target = self
        micButton.action = #selector(handleMic)
        micButton.setAccessibilityIdentifier("voice-pill-mic")
        micButton.wantsLayer = true
        micButton.layer?.cornerRadius = 13
        micButton.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            micButton.widthAnchor.constraint(equalToConstant: 26),
            micButton.heightAnchor.constraint(equalToConstant: 26)
        ])

        speakerButton.title = ""
        speakerButton.isBordered = false
        speakerButton.imagePosition = .imageOnly
        speakerButton.image = NSImage(systemSymbolName: "speaker.slash.fill", accessibilityDescription: "Silent Mode")?
            .withSymbolConfiguration(medSym)
        speakerButton.contentTintColor = .white.withAlphaComponent(0.85)
        speakerButton.target = self
        speakerButton.action = #selector(handleReplyMode)
        speakerButton.toolTip = "Silent mode — click to enable spoken replies"
        speakerButton.setAccessibilityIdentifier("voice-pill-speaker")
        speakerButton.setAccessibilityLabel("Enable Spoken Replies")
        speakerButton.setAccessibilityValue("Silent")
        speakerButton.wantsLayer = true
        speakerButton.layer?.cornerRadius = 13
        speakerButton.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.14).cgColor
        speakerButton.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            speakerButton.widthAnchor.constraint(equalToConstant: 26),
            speakerButton.heightAnchor.constraint(equalToConstant: 26)
        ])

        stopButton.title = ""
        stopButton.isBordered = false
        stopButton.imagePosition = .imageOnly
        stopButton.image = NSImage(systemSymbolName: "stop.fill", accessibilityDescription: "End Voice Call")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 9.5, weight: .bold))
        stopButton.contentTintColor = NSColor(calibratedWhite: 0.10, alpha: 1.0)
        stopButton.target = self
        stopButton.action = #selector(handleStop)
        stopButton.toolTip = "End voice call"
        stopButton.setAccessibilityIdentifier("voice-pill-stop")
        stopButton.setAccessibilityLabel("End Voice Call")
        stopButton.wantsLayer = true
        stopButton.layer?.cornerRadius = 13
        stopButton.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.95).cgColor
        stopButton.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stopButton.widthAnchor.constraint(equalToConstant: 26),
            stopButton.heightAnchor.constraint(equalToConstant: 26)
        ])

        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            stack.topAnchor.constraint(equalTo: effect.topAnchor),
            stack.bottomAnchor.constraint(equalTo: effect.bottomAnchor)
        ])

        for view in [dismissButton, label, spinner, dotsView, micButton, speakerButton, stopButton] as [NSView] {
            stack.addArrangedSubview(view)
        }

        p.contentView = effect
        panel = p
    }

    private func applyState(_ newState: VoicePillState) {
        let medSym = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        switch newState {
        case .hidden:
            break
        case .starting:
            dismissButton.isHidden = false
            label.stringValue = "Starting voice…"
            spinner.isHidden = false
            spinner.startAnimation(nil)
            dotsView.isHidden = true
            dotsView.stop()
            micButton.isHidden = true
            speakerButton.isHidden = true
            stopButton.isHidden = true
        case .ready(let shortcutHint, let micMode, let replyMode, let muted, let talking):
            let isSilent = (replyMode == "silent")
            dismissButton.isHidden = true
            spinner.isHidden = true
            spinner.stopAnimation(nil)
            micButton.isHidden = false
            speakerButton.isHidden = false
            stopButton.isHidden = false

            speakerButton.image = NSImage(
                systemSymbolName: isSilent ? "speaker.slash.fill" : "speaker.wave.2.fill",
                accessibilityDescription: isSilent ? "Silent Mode" : "Spoken Replies"
            )?.withSymbolConfiguration(medSym)
            speakerButton.toolTip = isSilent
                ? "Silent mode — click to enable spoken replies"
                : "Spoken replies — click to switch to silent mode"
            speakerButton.setAccessibilityLabel(isSilent ? "Enable Spoken Replies" : "Switch to Silent Mode")
            speakerButton.setAccessibilityValue(isSilent ? "Silent" : "Spoken")
            speakerButton.contentTintColor = isSilent ? .white.withAlphaComponent(0.85) : .white
            speakerButton.layer?.backgroundColor = isSilent
                ? NSColor.white.withAlphaComponent(0.14).cgColor
                : NSColor.controlAccentColor.withAlphaComponent(0.88).cgColor

            if micMode == "push_to_talk" {
                label.stringValue = talking ? "Listening…" : "Hold \(shortcutHint) to talk"
                dotsView.isHidden = !talking
                dotsView.setAnimating(talking)
                micButton.image = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: "Push to Talk")?
                    .withSymbolConfiguration(medSym)
                micButton.toolTip = talking ? "Click to send turn" : "Click to talk (or hold \(shortcutHint))"
                micButton.setAccessibilityLabel(talking ? "Stop Talking" : "Start Talking")
                micButton.layer?.backgroundColor = talking
                    ? NSColor.controlAccentColor.withAlphaComponent(0.92).cgColor
                    : NSColor.white.withAlphaComponent(0.14).cgColor
            } else {
                if isSilent {
                    label.stringValue = muted ? "Muted · Silent" : "Listening · Silent"
                } else {
                    label.stringValue = muted ? "Muted" : "Listening"
                }
                dotsView.isHidden = muted
                dotsView.setAnimating(!muted)
                micButton.image = NSImage(
                    systemSymbolName: muted ? "mic.slash.fill" : "mic.fill",
                    accessibilityDescription: muted ? "Unmute Microphone" : "Mute Microphone"
                )?.withSymbolConfiguration(medSym)
                micButton.toolTip = muted ? "Unmute microphone" : "Mute microphone"
                micButton.setAccessibilityLabel(muted ? "Unmute Microphone" : "Mute Microphone")
                micButton.layer?.backgroundColor = muted
                    ? NSColor.systemRed.withAlphaComponent(0.75).cgColor
                    : NSColor.white.withAlphaComponent(0.14).cgColor
            }
        case .notice(let message):
            dismissButton.isHidden = false
            label.stringValue = message
            spinner.isHidden = true
            spinner.stopAnimation(nil)
            dotsView.isHidden = true
            dotsView.stop()
            micButton.isHidden = true
            speakerButton.isHidden = true
            stopButton.isHidden = true
        }
    }

    private func layoutAndPosition(recenter: Bool) {
        guard let panel else { return }
        stack.layoutSubtreeIfNeeded()
        let fitting = stack.fittingSize
        let width = min(440, max(190, ceil(fitting.width) + 6))
        let height: CGFloat = 38
        let oldFrame = panel.frame
        let visible = NSScreen.screens.first?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let onAnyScreen = NSScreen.screens.contains { $0.visibleFrame.intersects(oldFrame) }
        if recenter || !onAnyScreen {
            let origin = NSPoint(
                x: visible.midX - width / 2.0,
                y: visible.maxY - height - 10.0
            )
            panel.setFrame(NSRect(origin: origin, size: NSSize(width: width, height: height)), display: true)
        } else {
            // Preserve user-dragged position while keeping horizontal center stable on resize.
            let newX = oldFrame.midX - width / 2.0
            panel.setFrame(NSRect(x: newX, y: oldFrame.minY, width: width, height: height), display: true)
        }
    }

    @objc private func handleMic() { onMicAction?() }
    @objc private func handleReplyMode() { onReplyModeAction?() }
    @objc private func handleStop() { onStopAction?() }
    @objc private func handleDismiss() { onDismissAction?() }
}
#endif
