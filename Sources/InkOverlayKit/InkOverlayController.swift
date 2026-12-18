#if os(macOS)
import AppKit
import CoreGraphics

/// NotificationCenter removal is thread-safe, including final-owner destruction.
private final class ScreenObservation: @unchecked Sendable {
    var token: NSObjectProtocol?
    func cancel() {
        if let token { NotificationCenter.default.removeObserver(token) }
        token = nil
    }
    deinit { cancel() }
}

@MainActor
private final class InkOverlayPanel: NSPanel {
    var acceptsKeyInEditMode = false
    var onEscape: (() -> Void)?

    override var canBecomeKey: Bool { acceptsKeyInEditMode }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { onEscape?() }
}

@MainActor
private final class StatusPillView: NSView {
    private let dot = NSView()
    private let label = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.backgroundColor = NSColor(calibratedWhite: 0.10, alpha: 0.88).cgColor
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor

        dot.wantsLayer = true
        dot.layer?.cornerRadius = 4
        addSubview(dot)

        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = .white
        label.lineBreakMode = .byTruncatingTail
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(status: TransientStatus) -> NSSize {
        label.stringValue = status.text
        label.sizeToFit()
        let color: NSColor
        switch status.level.lowercased() {
        case "working": color = .systemTeal
        case "attention": color = .systemOrange
        case "error": color = .systemRed
        default: color = .systemBlue
        }
        dot.layer?.backgroundColor = color.cgColor
        let width = min(440, max(120, ceil(label.frame.width) + 38))
        let height: CGFloat = 28
        dot.frame = NSRect(x: 12, y: (height - 8) / 2.0, width: 8, height: 8)
        label.frame = NSRect(x: 26, y: (height - label.frame.height) / 2.0, width: width - 38, height: label.frame.height)
        return NSSize(width: width, height: height)
    }
}

/// Manages one borderless, non-activating, transparent `NSPanel` per active `NSScreen`
/// (with `sharingType = .none` and `ignoresMouseEvents = true` by default), plus
/// the explicit Edit Ink floating toolbar and the separate Transient Status pill.
@MainActor
public final class InkOverlayController {
    public let store: InkStore
    public private(set) var overlayPanels: [UInt32: NSPanel] = [:]
    public private(set) var canvasViews: [UInt32: InkCanvasView] = [:]
    public private(set) var toolbarPanel: NSPanel?
    public private(set) var statusPillPanel: NSPanel?
    public private(set) var activeDisplayID: UInt32?

    public var onModeChanged: ((InkControlMode) -> Void)?
    public var onStoreChanged: (() -> Void)?
    public var onMenuStateChanged: (() -> Void)?
    public var additionalOverlayWindowIDs: (() -> [Int])?

    private var statusPillView: StatusPillView?
    private var statusExpiryTimer: Timer?
    private let screenObservation = ScreenObservation()
    private let presentsPanels: Bool
    private var lastMode: InkControlMode = .clickThrough
    private struct MenuState: Equatable {
        var mode: InkControlMode
        var controlLeaseActive: Bool
        var hasItems: Bool
    }
    private var lastMenuState: MenuState?
    private var presentedStatus: TransientStatus?

    /// Subtle non-zero alpha backdrop used strictly in `.editInk` mode so macOS
    /// WindowServer delivers mouse hit-testing across transparent pixels instead
    /// of passing clicks through to apps underneath. Restored to `.clear` on exit.
    public static let editModeBackdropColor = NSColor(calibratedWhite: 0.0, alpha: 0.01)

    private var selectButton: NSButton?
    private var drawButton: NSButton?
    private var markerButton: NSButton?
    private var swatchButtons: [NSButton] = []
    private var copyButton: NSButton?
    private var eraseButton: NSButton?
    private var clearButton: NSButton?
    private var doneButton: NSButton?

    /// Set `presentsPanels: false` for offscreen logic tests: never order or key a panel.
    public init(store: InkStore? = nil, presentsPanels: Bool = true) {
        self.store = store ?? InkStore()
        self.presentsPanels = presentsPanels
        self.store.onChange = { [weak self] in
            self?.handleStoreChanged()
        }
        syncScreens()
        ensureToolbarPanel()
        ensureStatusPillPanel()
        syncPresentation()

        screenObservation.token = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncScreens()
                self?.syncPresentation()
            }
        }
    }

    deinit { screenObservation.cancel() }

    /// Returns every active overlay, toolbar, and status pill window ID so Reach's
    /// `SCContentFilter(display:excludingWindows:)` can exclude them reliably.
    public var overlayWindowIDs: [Int] {
        var ids = Set<Int>()
        for panel in overlayPanels.values where panel.windowNumber > 0 {
            ids.insert(panel.windowNumber)
        }
        if let toolbarPanel, toolbarPanel.windowNumber > 0 {
            ids.insert(toolbarPanel.windowNumber)
        }
        if let statusPillPanel, statusPillPanel.windowNumber > 0 {
            ids.insert(statusPillPanel.windowNumber)
        }
        if let extra = additionalOverlayWindowIDs?() {
            for id in extra where id > 0 { ids.insert(id) }
        }
        return ids.sorted()
    }

    public func syncScreens() {
        let screens = NSScreen.screens
        var desired: [(displayID: UInt32, frame: NSRect, isPrimary: Bool)] = []

        if screens.isEmpty {
            desired.append((displayID: 0, frame: NSRect(x: 0, y: 0, width: 1440, height: 900), isPrimary: true))
        } else {
            let mainID = Self.displayID(for: screens[0])
            for screen in screens {
                let id = Self.displayID(for: screen)
                desired.append((displayID: id, frame: screen.frame, isPrimary: id == mainID))
            }
        }

        syncScreens(displays: desired)
    }

    /// Shared by real screen discovery and offscreen multi-display checks.
    func syncScreens(displays desired: [(displayID: UInt32, frame: NSRect, isPrimary: Bool)]) {
        let activeIDs = Set(desired.map(\.displayID))
        for existingID in Array(overlayPanels.keys) where !activeIDs.contains(existingID) {
            overlayPanels.removeValue(forKey: existingID)?.orderOut(nil)
            canvasViews.removeValue(forKey: existingID)
        }

        for entry in desired {
            let globalFrame = InkCanvasView.globalFrame(
                screenFrame: entry.frame, primaryHeight: desired.first(where: \.isPrimary)?.frame.height ?? entry.frame.height)
            if let panel = overlayPanels[entry.displayID], let canvas = canvasViews[entry.displayID] {
                panel.setFrame(entry.frame, display: false)
                canvas.frame = NSRect(origin: .zero, size: entry.frame.size)
                canvas.isPrimaryDisplay = entry.isPrimary
                canvas.displayGlobalFrame = globalFrame
                canvas.needsDisplay = true
            } else {
                let panel = makeOverlayPanel(frame: entry.frame)
                let canvas = InkCanvasView(
                    frame: NSRect(origin: .zero, size: entry.frame.size),
                    displayID: entry.displayID,
                    isPrimaryDisplay: entry.isPrimary,
                    displayGlobalFrame: globalFrame,
                    store: store
                )
                canvas.autoresizingMask = [.width, .height]
                canvas.onRequestExitEditMode = { [weak self] in
                    _ = self?.setMode(.clickThrough)
                }
                canvas.onActivateDisplay = { [weak self] id in self?.activateDisplay(id) }
                canvas.onRequestCopy = { [weak self] itemID, displayID in
                    self?.copyInk(itemID: itemID, displayID: displayID) ?? false
                }
                panel.onEscape = { [weak self] in
                    _ = self?.setMode(.clickThrough)
                }
                panel.contentView = canvas
                overlayPanels[entry.displayID] = panel
                canvasViews[entry.displayID] = canvas
            }
        }
        // Keep a user-dragged toolbar unless the display change made it unreachable.
        if let activeDisplayID, !activeIDs.contains(activeDisplayID) { self.activeDisplayID = nil }
        if let toolbarPanel, !desired.contains(where: { $0.frame.contains(toolbarPanel.frame) }) {
            positionToolbarPanel(forDisplayID: activeDisplayID)
        }
        positionStatusPillPanel()
    }

    @discardableResult
    public func setMode(_ mode: InkControlMode) -> Bool {
        let ok = store.setMode(mode)
        syncPresentation()
        return ok
    }

    @discardableResult
    public func toggleEditMode() -> InkControlMode {
        let target: InkControlMode = (store.mode == .editInk) ? .clickThrough : .editInk
        _ = setMode(target)
        return store.mode
    }

    /// Forces every overlay panel immediately back to `ignoresMouseEvents = true`
    /// and hides the Edit Ink toolbar while a Reach control lease is active.
    public func setControlLeaseActive(_ active: Bool) {
        store.setControlLeaseActive(active)
        syncPresentation()
    }

    public func apply(event: InkEvent) {
        store.applyWireEvent(event)
        syncPresentation()
    }

    public func apply(eventData: Data) throws {
        let event = try InkCodec.makeDecoder().decode(InkEvent.self, from: eventData)
        apply(event: event)
    }

    public func clearAll() {
        store.clearAll()
        syncPresentation()
    }

    @discardableResult
    public func copyInk(itemID: String? = nil, displayID: UInt32? = nil,
                        pasteboard: NSPasteboard = .general) -> Bool {
        let targetID = itemID ?? store.selectedItemID
        let ordered = canvasViews.keys.sorted().compactMap { canvasViews[$0] }
        if let targetID {
            let canvas = activeDisplayID.flatMap { canvasViews[$0] }.flatMap {
                $0.visibleItems.contains(where: { $0.id == targetID }) ? $0 : nil
            } ?? ordered.first { $0.visibleItems.contains(where: { $0.id == targetID }) }
            return canvas?.copyToPasteboard(itemID: targetID, pasteboard: pasteboard) ?? false
        }
        let explicit = displayID.flatMap { canvasViews[$0] }
        let active = activeDisplayID.flatMap { canvasViews[$0] }.flatMap { $0.visibleItems.isEmpty ? nil : $0 }
        let cursor = displayUnderCursor().flatMap { canvasViews[$0] }.flatMap { $0.visibleItems.isEmpty ? nil : $0 }
        guard let canvas = explicit ?? active ?? cursor ?? ordered.first(where: { !$0.visibleItems.isEmpty })
                ?? primaryCanvas() else { return false }
        return canvas.copyToPasteboard(pasteboard: pasteboard)
    }

    public func shutdown() {
        statusExpiryTimer?.invalidate()
        statusExpiryTimer = nil
        screenObservation.cancel()
        for panel in overlayPanels.values {
            panel.orderOut(nil)
            panel.close()
        }
        overlayPanels.removeAll()
        canvasViews.removeAll()
        activeDisplayID = nil
        toolbarPanel?.orderOut(nil)
        toolbarPanel?.close()
        toolbarPanel = nil
        selectButton = nil
        drawButton = nil
        markerButton = nil
        swatchButtons.removeAll()
        copyButton = nil
        eraseButton = nil
        clearButton = nil
        doneButton = nil
        statusPillPanel?.orderOut(nil)
        statusPillPanel?.close()
        statusPillPanel = nil
        statusPillView = nil
    }

    // MARK: - Presentation Sync

    private func handleStoreChanged() {
        syncPresentation()
        onStoreChanged?()
    }

    private func syncPresentation() {
        let isEditing = (store.mode == .editInk) && !store.controlLeaseActive
        let enteringEdit = isEditing && lastMode != .editInk
        let hasItems = !store.items.isEmpty

        for (displayID, panel) in overlayPanels {
            panel.sharingType = .none
            panel.ignoresMouseEvents = !isEditing
            panel.backgroundColor = isEditing ? Self.editModeBackdropColor : .clear
            if let overlayPanel = panel as? InkOverlayPanel {
                overlayPanel.acceptsKeyInEditMode = isEditing
            }
            canvasViews[displayID]?.needsDisplay = true
            if !isEditing { canvasViews[displayID]?.cancelInteraction() }

            if presentsPanels && (isEditing || hasItems) {
                if !panel.isVisible {
                    panel.orderFrontRegardless()
                }
            } else if panel.isVisible {
                panel.orderOut(nil)
            }
        }

        if isEditing {
            ensureToolbarPanel()
            updateToolbarState()
            if enteringEdit {
                activeDisplayID = displayUnderCursor() ?? primaryCanvas()?.displayID
                positionToolbarPanel(forDisplayID: activeDisplayID)
            }
            if presentsPanels { toolbarPanel?.orderFrontRegardless() }
            if enteringEdit { focusActiveCanvasIfEditing() }
        } else {
            toolbarPanel?.orderOut(nil)
            if lastMode == .editInk {
                NSCursor.arrow.set()
            }
        }

        syncStatusPill()

        if lastMode != store.mode {
            lastMode = store.mode
            onModeChanged?(store.mode)
        }
        let menuState = MenuState(mode: store.mode, controlLeaseActive: store.controlLeaseActive, hasItems: hasItems)
        if lastMenuState != menuState {
            lastMenuState = menuState
            onMenuStateChanged?()
        }
    }

    private func syncStatusPill() {
        _ = store.pruneExpiredStatus()
        guard presentedStatus != store.transientStatus else { return }
        presentedStatus = store.transientStatus
        statusExpiryTimer?.invalidate()
        statusExpiryTimer = nil

        guard let status = store.transientStatus, let pillPanel = statusPillPanel, let pillView = statusPillView else {
            statusPillPanel?.orderOut(nil)
            return
        }

        let size = pillView.update(status: status)
        pillPanel.setContentSize(size)
        pillPanel.sharingType = .none
        pillPanel.ignoresMouseEvents = true
        positionStatusPillPanel()
        if presentsPanels { pillPanel.orderFrontRegardless() }

        if let expiresAt = status.expiresAt {
            let interval = max(0.05, expiresAt.timeIntervalSinceNow)
            statusExpiryTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.store.pruneExpiredStatus() {
                        self.syncStatusPill()
                    }
                }
            }
        }
    }

    // MARK: - Panel Builders

    private func makeOverlayPanel(frame: NSRect) -> InkOverlayPanel {
        let panel = InkOverlayPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.sharingType = .none
        panel.ignoresMouseEvents = true
        panel.acceptsMouseMovedEvents = true
        return panel
    }

    private func ensureToolbarPanel() {
        guard toolbarPanel == nil else { return }
        let frame = NSRect(x: 0, y: 0, width: 480, height: 40)
        let panel = InkOverlayPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.sharingType = .none
        panel.ignoresMouseEvents = false
        panel.isMovableByWindowBackground = true
        panel.onEscape = { [weak self] in _ = self?.setMode(.clickThrough) }

        let effect = NSVisualEffectView(frame: NSRect(origin: .zero, size: frame.size))
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.appearance = NSAppearance(named: .darkAqua)
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 20
        effect.layer?.masksToBounds = true
        effect.layer?.backgroundColor = NSColor(calibratedWhite: 0.08, alpha: 0.55).cgColor
        effect.layer?.borderWidth = 1
        effect.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 5, left: 8, bottom: 5, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            stack.topAnchor.constraint(equalTo: effect.topAnchor),
            stack.bottomAnchor.constraint(equalTo: effect.bottomAnchor)
        ])

        let symConfig = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .medium)
        func makeIconButton(_ symbol: String, tooltip: String, accessibility: String, action: Selector) -> NSButton {
            let button = NSButton(frame: NSRect(x: 0, y: 0, width: 30, height: 30))
            button.title = ""
            button.isBordered = false
            button.bezelStyle = .regularSquare
            button.target = self
            button.action = action
            button.imagePosition = .imageOnly
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: accessibility)?
                .withSymbolConfiguration(symConfig)
            button.contentTintColor = .white
            button.toolTip = tooltip
            button.setAccessibilityLabel(accessibility)
            button.wantsLayer = true
            button.layer?.cornerRadius = 15
            button.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                button.widthAnchor.constraint(equalToConstant: 30),
                button.heightAnchor.constraint(equalToConstant: 30)
            ])
            return button
        }

        func makeDivider() -> NSView {
            let line = NSView()
            line.wantsLayer = true
            line.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.16).cgColor
            line.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                line.widthAnchor.constraint(equalToConstant: 1),
                line.heightAnchor.constraint(equalToConstant: 18)
            ])
            return line
        }

        let select = makeIconButton("cursorarrow", tooltip: "Select & move ink",
                                    accessibility: "Select", action: #selector(chooseSelectTool))
        let draw = makeIconButton("pencil.tip", tooltip: "Draw freehand ink",
                                  accessibility: "Pen", action: #selector(chooseFreehandTool))
        let marker = makeIconButton("highlighter", tooltip: "Highlight with translucent ink",
                                    accessibility: "Marker", action: #selector(chooseMarkerTool))
        let copy = makeIconButton("doc.on.doc", tooltip: "Copy ink (⌘C)",
                                  accessibility: "Copy Ink", action: #selector(toolbarCopy))
        let erase = makeIconButton("eraser", tooltip: "Erase strokes or items",
                                   accessibility: "Eraser", action: #selector(chooseEraserTool))
        let clear = makeIconButton("xmark.bin", tooltip: "Clear all ink",
                                   accessibility: "Clear All Ink", action: #selector(toolbarClearAll))
        let done = makeIconButton("checkmark", tooltip: "Done editing ink (Esc)",
                                  accessibility: "Done", action: #selector(toolbarDone))
        done.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.92).cgColor

        selectButton = select
        drawButton = draw
        markerButton = marker
        copyButton = copy
        eraseButton = erase
        clearButton = clear
        doneButton = done

        stack.addArrangedSubview(select)
        stack.addArrangedSubview(draw)
        stack.addArrangedSubview(marker)
        stack.addArrangedSubview(erase)
        stack.addArrangedSubview(makeDivider())
        let colorNames = ["Cyan", "Yellow", "Red", "Green", "White"]
        for (index, hex) in InkStore.colorPalette.enumerated() {
            let swatch = NSButton()
            swatch.title = ""
            swatch.isBordered = false
            swatch.wantsLayer = true
            swatch.layer?.cornerRadius = 12
            swatch.layer?.backgroundColor = InkCanvasView.color(fromHex: hex).cgColor
            swatch.tag = index
            swatch.target = self
            swatch.action = #selector(chooseColor(_:))
            swatch.setAccessibilityLabel(colorNames[index])
            swatch.toolTip = colorNames[index]
            swatch.translatesAutoresizingMaskIntoConstraints = false
            swatch.widthAnchor.constraint(equalToConstant: 24).isActive = true
            swatch.heightAnchor.constraint(equalToConstant: 24).isActive = true
            swatchButtons.append(swatch)
            stack.addArrangedSubview(swatch)
        }
        stack.addArrangedSubview(makeDivider())
        stack.addArrangedSubview(copy)
        stack.addArrangedSubview(clear)
        stack.addArrangedSubview(makeDivider())
        stack.addArrangedSubview(done)

        panel.contentView = effect
        panel.setContentSize(NSSize(width: stack.fittingSize.width, height: 40))
        effect.frame = NSRect(origin: .zero, size: panel.frame.size)
        toolbarPanel = panel
    }

    private func ensureStatusPillPanel() {
        guard statusPillPanel == nil else { return }
        let frame = NSRect(x: 0, y: 0, width: 200, height: 28)
        let panel = InkOverlayPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.sharingType = .none
        panel.ignoresMouseEvents = true

        let view = StatusPillView(frame: NSRect(origin: .zero, size: frame.size))
        panel.contentView = view
        statusPillView = view
        statusPillPanel = panel
    }

    private func styleIconButton(_ button: NSButton?, active: Bool, enabled: Bool) {
        guard let button else { return }
        button.isEnabled = enabled
        button.state = (active && enabled) ? .on : .off
        button.setAccessibilityValue((active && enabled) ? 1 : 0)
        button.alphaValue = enabled ? 1.0 : 0.35
        if active && enabled {
            button.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.90).cgColor
            button.contentTintColor = .white
        } else {
            button.layer?.backgroundColor = NSColor.clear.cgColor
            button.contentTintColor = .white.withAlphaComponent(0.92)
        }
    }

    private func updateToolbarState() {
        let hasItems = !store.items.isEmpty
        styleIconButton(selectButton, active: store.editTool == .select, enabled: hasItems)
        styleIconButton(drawButton, active: store.editTool == .freehand, enabled: true)
        styleIconButton(markerButton, active: store.editTool == .marker, enabled: true)
        styleIconButton(copyButton, active: false, enabled: hasItems)
        styleIconButton(eraseButton, active: store.editTool == .eraser, enabled: true)
        for (index, swatch) in swatchButtons.enumerated() {
            let active = store.activeColorHex.uppercased() == InkStore.colorPalette[index]
            swatch.layer?.borderWidth = active ? 3 : 1
            swatch.layer?.borderColor = (active ? NSColor.controlAccentColor : NSColor.black.withAlphaComponent(0.5)).cgColor
            swatch.state = active ? .on : .off
            swatch.setAccessibilityValue(active ? 1 : 0)
        }
        styleIconButton(clearButton, active: false, enabled: hasItems)
        doneButton?.isEnabled = true
    }

    public func positionToolbarPanel(forDisplayID displayID: UInt32? = nil) {
        guard let toolbarPanel else { return }
        let id = displayID ?? activeDisplayID
        let screen = NSScreen.screens.first { Self.displayID(for: $0) == id }
        let visible = screen?.visibleFrame ?? id.flatMap { overlayPanels[$0]?.frame }
            ?? NSScreen.screens.first?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        // Sit below the top-center Voice HUD pill (maxY - 48) so both can coexist without overlap.
        let origin = NSPoint(
            x: visible.midX - toolbarPanel.frame.width / 2.0,
            y: visible.maxY - toolbarPanel.frame.height - 58.0
        )
        toolbarPanel.setFrameOrigin(origin)
    }

    private func positionStatusPillPanel() {
        guard let statusPillPanel else { return }
        let visible = NSScreen.screens.first?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let origin = NSPoint(
            x: visible.maxX - statusPillPanel.frame.width - 18.0,
            y: visible.maxY - statusPillPanel.frame.height - 18.0
        )
        statusPillPanel.setFrameOrigin(origin)
    }

    private func primaryPanel() -> NSPanel? {
        primaryCanvas().flatMap { overlayPanels[$0.displayID] }
    }

    private func primaryCanvas() -> InkCanvasView? {
        canvasViews.values.first(where: \.isPrimaryDisplay)
            ?? canvasViews.keys.sorted().first.flatMap { canvasViews[$0] }
    }

    private static func displayID(for screen: NSScreen) -> UInt32 {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }

    // MARK: - Toolbar Actions

    private func displayUnderCursor() -> UInt32? {
        overlayPanels.keys.sorted().first { overlayPanels[$0]?.frame.contains(NSEvent.mouseLocation) == true }
    }

    private func activateDisplay(_ id: UInt32) {
        guard store.mode == .editInk, canvasViews[id] != nil else { return }
        if activeDisplayID != id {
            activeDisplayID = id
            positionToolbarPanel(forDisplayID: id)
            focusActiveCanvasIfEditing()
        }
    }

    private func focusActiveCanvasIfEditing() {
        guard presentsPanels, store.mode == .editInk, !store.controlLeaseActive,
              let primary = activeDisplayID.flatMap({ overlayPanels[$0] }) ?? primaryPanel() else { return }
        primary.makeKey()
        if let canvas = primary.contentView {
            primary.makeFirstResponder(canvas)
        }
    }

    @objc private func chooseSelectTool() {
        guard !store.items.isEmpty else { return }
        store.setEditTool(.select)
        updateToolbarState()
        focusActiveCanvasIfEditing()
    }

    @objc private func chooseFreehandTool() {
        store.setEditTool(.freehand)
        updateToolbarState()
        focusActiveCanvasIfEditing()
    }

    @objc private func chooseMarkerTool() {
        store.setEditTool(.marker)
        focusActiveCanvasIfEditing()
    }

    @objc private func chooseEraserTool() {
        store.select(id: nil)
        store.setEditTool(.eraser)
        focusActiveCanvasIfEditing()
    }

    @objc private func chooseColor(_ sender: NSButton) {
        guard InkStore.colorPalette.indices.contains(sender.tag) else { return }
        store.setActiveColorHex(InkStore.colorPalette[sender.tag])
        focusActiveCanvasIfEditing()
    }

    @objc private func toolbarCopy() {
        _ = copyInk(itemID: store.selectedItemID)
    }

    @objc private func toolbarClearAll() {
        store.clearAll()
    }

    @objc private func toolbarDone() {
        _ = setMode(.clickThrough)
    }
}
#endif
