import AppKit

@MainActor private var settingsCheckWindows: [NSWindow] = []
@MainActor private func mountSettings(_ content: SettingsContent) -> SettingsContent {
    let window = EditingWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 680),
        styleMask: [.titled, .closable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false; window.title = "Test workspace"
    window.contentView = content.view; settingsCheckWindows.append(window)
    return content
}
@MainActor private extension SettingsContent {
    func showWindow(_ sender: Any?) { refreshForPresentation(); window?.makeKeyAndOrderFront(nil) }
    func close() { window?.close() }
}
import QuartzCore
setbuf(stdout, nil)

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    app.finishLaunching()
    let window = TempoPanel(contentRect: NSRect(x: -10000, y: -10000, width: 720, height: 300),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    let root = NSView(frame: window.contentView!.bounds)
    window.contentView = root
    let art = NSView()
    let surface = TempoSurface(artwork: art)
    root.addSubview(surface)
    window.makeKeyAndOrderFront(nil)
    precondition(!surface.expanded, "Controls must rest quietly")
    precondition(art.frame.width == 96 && art.frame.height == 104, "Artwork must retain the reduced size")
    surface.handle.performClick(nil)
    precondition(surface.expanded, "Handle must reveal controls")
    var actions: [String] = []
    surface.onChat = { actions.append("chat") }
    surface.onActivity = { _ in actions.append("activity") }
    let menuSuite = "AmplifierNoticeMenuCheck-" + UUID().uuidString
    let menuDefaults = UserDefaults(suiteName: menuSuite)!
    defer { menuDefaults.removePersistentDomain(forName: menuSuite) }
    menuDefaults.set(true, forKey: "noticeListExpanded")
    menuDefaults.set(245.0, forKey: "noticeListMaximum")
    let quickMenu = NSMenu()
    var selections = 0
    let noticeMenu = TempoNoticeMenu(menu: quickMenu, defaults: menuDefaults) { selections += 1 }
    for mode in [NoticeVisibility.hover, .hidden, .visible] {
        let choice = quickMenu.items.first { $0.representedObject as? String == mode.rawValue }!
        noticeMenu.selectMode(choice); noticeMenu.menuNeedsUpdate(quickMenu)
        precondition(choice.state == .on && quickMenu.items.filter { $0.state == .on }.count == 1)
        precondition(menuDefaults.string(forKey: "noticeVisibility") == mode.rawValue)
        precondition(menuDefaults.bool(forKey: "noticeListExpanded") && menuDefaults.double(forKey: "noticeListMaximum") == 245)
    }
    menuDefaults.set("hover", forKey: "noticeVisibility")
    noticeMenu.menuNeedsUpdate(quickMenu)
    precondition(selections == 3 && quickMenu.items.first { $0.title == "On hover" }?.state == .on)
    let context = NSMenu()
    context.addItem(withTitle: "Settings…", action: nil, keyEquivalent: "")
    context.addItem(withTitle: "Hide Tempo", action: nil, keyEquivalent: "")
    surface.installContextMenu(context)
    precondition(surface.activityButton.isHidden && surface.strip.frame.width == 52)
    precondition(surface.artwork.menu === context && surface.strip.menu === context && surface.chatButton.menu === context)
    precondition(surface.strip.content.subviews.compactMap { $0 as? NSButton }.count == 2, "No ellipsis button")
    surface.updateStatus(connected: true, working: 0, unread: 3, detail: "3 updates")
    precondition(!surface.activityButton.isHidden && surface.strip.frame.width == 102)
    if #available(macOS 26.0, *) { precondition(surface.strip.usesLiquidGlass) }
    else { precondition(!surface.strip.usesLiquidGlass) }
    surface.chatButton.performClick(nil)
    surface.activityButton.performClick(nil)
    precondition(actions == ["chat", "activity"], "All native actions must dispatch")
    surface.updateStatus(connected: true, working: 0, unread: 3, detail: "3 updates")
    // Clicking through the decorative badge must still reach the activity button.
    let target = surface.strip.hitTest(NSPoint(x: surface.strip.frame.minX + 85, y: 27))
    precondition(target === surface.activityButton, "Badge must not intercept the activity button")
    precondition(surface.strip.hitTest(NSPoint(x: surface.strip.frame.minX + 51, y: 27)) === surface.strip, "Capsule decoration must route dragging to the material")
    let badge = surface.strip.content.subviews.compactMap { $0 as? BadgeLabel }.first!
    precondition(badge.frame.width == badge.frame.height, "Notification badge must be circular")
    surface.updateStatus(connected: true, working: 1, unread: 12, detail: "12 updates")
    precondition(badge.stringValue == "12" && badge.frame.width == badge.frame.height)
    precondition(badge.glyphBounds.width <= badge.frame.width - 8)
    precondition(surface.handle.title == "━", "Collapsed handle must never show an unread number")
    precondition(surface.handle.frame.midY == 39, "Collapsed handle must sit close to the artwork")
    if #available(macOS 26.0, *) { precondition(surface.handle.material.usesLiquidGlass, "Resting pill uses native glass") }
    surface.dismissControls()
    let pillHit = surface.handle.hitTest(NSPoint(x: surface.handle.frame.midX, y: surface.handle.frame.midY))
    precondition(pillHit === surface.handle, "Glass must route clicks and dragging to the resting handle")
    precondition(!surface.expanded)
    surface.setPresenting(true)
    precondition(surface.expanded, "Open activity/settings must keep controls visible")
    surface.setPresenting(false)
    surface.updateStatus(connected: false, working: 0, unread: 3, detail: "Not connected")
    precondition(surface.handle.toolTip?.contains("Not connected") == true)
    precondition(surface.handle.title == "━", "Old host badges must disappear while offline")
    window.onEscape = { surface.dismissControls() }
    window.cancelOperation(nil)
    precondition(!surface.expanded, "Escape must dismiss controls")
    print("PASS: quiet/expanded states, button dispatch, badge hit target, offline state, artwork size, Escape")

    let hover = NSEvent.mouseEvent(with: .mouseMoved, location: .zero, modifierFlags: [], timestamp: 0,
        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)!
    surface.mouseEntered(with: hover)
    precondition(surface.expanded)
    surface.setBubblesVisible(true)
    // AppKit timers can fire late on shared CI runners. Observe the actual state
    // transition with a bounded deadline instead of giving a 0.65s timer only
    // 0.1s of scheduling slack. A missing collapse still fails this check.
    @MainActor func requireCollapse(_ message: String) {
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while surface.expanded && ProcessInfo.processInfo.systemUptime < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        precondition(!surface.expanded, message)
    }
    surface.mouseExited(with: hover)
    requireCollapse("Open bubbles must not prevent hover collapse")
    surface.handle.performClick(nil)
    requireCollapse("Clicking the handle must not latch the pill open")
    precondition(surface.strip.acceptsFirstMouse(for: nil) && surface.handle.acceptsFirstMouse(for: nil))
    precondition(surface.chatButton.acceptsFirstMouse(for: nil))
    print("PASS: hover collapse with bubbles, no permanent click latch, first-click controls and drag surfaces")

    precondition(!window.canBecomeKey && !window.canBecomeMain, "Avatar controls must not take keyboard focus")
    let noticeDomain = "amplifier-notice-check-" + UUID().uuidString
    let noticeDefaults = UserDefaults(suiteName: noticeDomain)!
    defer { noticeDefaults.removePersistentDomain(forName: noticeDomain) }
    let bubbles = TempoBubbles(defaults: noticeDefaults)
    precondition(!bubbles.window.canBecomeKey && !bubbles.window.canBecomeMain, "Notice controls must not take keyboard focus")
    bubbles.openChat = { actions.append($0) }
    bubbles.update([.init(key: "a", title: "Planning the next release", detail: "Response ready", sessionID: "chat-1")], anchor: window, keepExisting: false)
    let scroll = bubbles.window.contentView!.subviews.compactMap { $0 as? NSScrollView }.first!
    let stack = scroll.documentView as! NSStackView
    let row = (stack.arrangedSubviews[0] as! TempoMaterial).content.subviews[0] as! NSButton
    let detailLabel = (stack.arrangedSubviews[0] as! TempoMaterial).content.subviews.compactMap { $0 as? NSTextField }.first!
    precondition(detailLabel.frame.width > row.frame.width, "Detail uses room below the status and dismiss icons")
    precondition(detailLabel.frame.maxY <= row.frame.minY, "Title and detail cannot overlap")
    precondition(detailLabel.hitTest(detailLabel.frame.origin) == nil, "Detail leaves card click/drag routing intact")
    row.performClick(nil)
    precondition(actions.last == "chat-1", "Bubble must open its own chat")
    @MainActor func clickPadding(_ material: NSView) {
        let point = NSPoint(x: 8, y: material.bounds.midY)
        let hit = material.hitTest(material.convert(point, to: material.superview))!
        precondition(!(hit is NSButton), "Exercise the card outside the text button")
        let position = material.convert(point, to: nil)
        let up = NSEvent.mouseEvent(with: .leftMouseUp, location: position, modifierFlags: [], timestamp: 0,
            windowNumber: bubbles.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0)!
        let down = NSEvent.mouseEvent(with: .leftMouseDown, location: position, modifierFlags: [], timestamp: 0,
            windowNumber: bubbles.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        app.postEvent(up, atStart: true); hit.mouseDown(with: down)
    }
    let beforePadding = actions.count
    clickPadding(stack.arrangedSubviews[0])
    precondition(actions.count == beforePadding + 1 && actions.last == "chat-1", "Card padding must open the chat too")
    precondition(bubbles.window.anchor === window && bubbles.window.parent == nil, "Bubbles must follow the avatar")
    bubbles.update([], anchor: window, keepExisting: true)
    precondition(!bubbles.window.isVisible, "No empty or stale bubble when activity clears")
    surface.updateStatus(connected: true, working: 0, unread: 0, detail: "Ready")
    precondition(surface.activityButton.isHidden && surface.strip.frame.width == 52)
    bubbles.close()
    precondition(!bubbles.window.isVisible && bubbles.window.anchor == nil)
    let many: [TempoBubbles.Row] = (0..<12).map { .init(key: "row-\($0)", title: "Chat \($0)", detail: "Response ready", sessionID: "chat-\($0)") }
    bubbles.update(many, anchor: window, keepExisting: false)
    precondition(!bubbles.listExpanded && bubbles.window.frame.height == 54, "Many notices start in a compact single-line stack")
    let front = bubbles.window.contentView!.subviews.compactMap { $0 as? TempoMaterial }.last!
    clickPadding(front)
    precondition(bubbles.listExpanded && bubbles.window.frame.height == 210)
    let list = bubbles.window.contentView!.subviews.compactMap { $0 as? NoticeScrollView }.first!
    list.layoutSubtreeIfNeeded()
    let document = list.documentView as! NSStackView
    document.layoutSubtreeIfNeeded()
    let firstCard = document.arrangedSubviews[0], secondCard = document.arrangedSubviews[1]
    let gap = NSPoint(x: 160, y: (firstCard.frame.minY + secondCard.frame.maxY) / 2)
    precondition(document.hitTest(gap) != nil, "Gaps must be part of the scroll surface")
    precondition(!list.isOpaque && !list.contentView.isOpaque && !list.drawsBackground)
    precondition(firstCard.frame.height == 54, "Notices use compact two-line cards")
    let header = bubbles.window.contentView!.subviews.compactMap { $0 as? TempoMaterial }.first!
    let collapseList = header.content.subviews.compactMap { $0 as? NoticeButton }.first!
    precondition(collapseList.acceptsFirstMouse(for: nil))
    precondition(collapseList.title.hasPrefix("12 chats"), "Header counts every listed chat")
    // Fades belong to the scrolling content, never its event-catching clip view
    // or fixed header. At a list end the complete edge must remain opaque.
    @MainActor func checkFade(_ y: CGFloat, lower: CGFloat, upper: CGFloat) {
        list.contentView.scroll(to: NSPoint(x: 0, y: y))
        list.reflectScrolledClipView(list.contentView)
        let mask = document.layer!.mask as! CAGradientLayer
        let colors = mask.colors as! [CGColor]
        precondition(colors.first!.alpha == lower && colors.last!.alpha == upper)
        precondition(mask.frame == list.documentVisibleRect, "Fade stays at the viewport as the document scrolls")
        precondition(list.contentView.layer?.mask == nil && header.layer?.mask == nil)
        precondition(mask.animationKeys()?.isEmpty ?? true, "Scrolling must not animate or lag the fade")
    }
    checkFade(0, lower: 1, upper: 0)
    checkFade(200, lower: 0, upper: 0)
    checkFade(document.bounds.height - list.contentSize.height, lower: 0, upper: 1)
    if let directory = ProcessInfo.processInfo.environment["AMPLIFIER_FADE_CAPTURE_DIR"], let screen = NSScreen.main {
        window.setFrameOrigin(NSPoint(x: screen.visibleFrame.midX - 360, y: screen.visibleFrame.midY - 200))
        bubbles.position(window); bubbles.window.orderFrontRegardless()
        for (name, y) in [("top", document.bounds.height - list.contentSize.height), ("middle", CGFloat(200)), ("bottom", CGFloat(0))] {
            list.contentView.scroll(to: NSPoint(x: 0, y: y)); list.reflectScrolledClipView(list.contentView)
            app.updateWindows(); bubbles.window.displayIfNeeded(); CATransaction.flush()
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
            try! String(bubbles.window.windowNumber).write(toFile: directory + "/" + name + "-window", atomically: true, encoding: .utf8)
            let deadline = Date().addingTimeInterval(30)
            while !FileManager.default.fileExists(atPath: directory + "/" + name + ".png") && Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            }
            precondition(FileManager.default.fileExists(atPath: directory + "/" + name + ".png"), "Native fade capture missing")
        }
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000)); bubbles.position(window)
    }
    checkFade(document.bounds.height - list.contentSize.height, lower: 0, upper: 1)
    print("PASS: conditional top/middle/bottom fades track scrolling without masking the header or wheel coverage")
    // Optional real WindowServer routing check: a wheel over a transparent gap
    // must reach this panel and scroll it just like a wheel over a card.
    if CommandLine.arguments.contains("--wheel-check"), CGPreflightPostEventAccess(), let screen = NSScreen.main {
        let previousMouse = NSEvent.mouseLocation
        window.setFrameOrigin(NSPoint(x: screen.visibleFrame.midX - 360, y: screen.visibleFrame.midY - 200))
        // Start inside the range so either wheel direction can actually move.
        list.contentView.scroll(to: NSPoint(x: 0, y: 200)); list.reflectScrolledClipView(list.contentView)
        bubbles.position(window); bubbles.window.orderFrontRegardless(); app.updateWindows(); bubbles.window.displayIfNeeded(); CATransaction.flush()
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        let visible = document.visibleRect
        let cards = document.arrangedSubviews.sorted { $0.frame.minY < $1.frame.minY }
        let gaps = zip(cards, cards.dropFirst()).map { NSPoint(x: 160, y: ($0.frame.maxY + $1.frame.minY) / 2) }
        let point = gaps.first { visible.insetBy(dx: 0, dy: 10).contains($0) }!
        let cardPoint = NSPoint(x: point.x, y: point.y + 16)
        if let directory = ProcessInfo.processInfo.environment["AMPLIFIER_CAPTURE_DIR"] {
            try! String(bubbles.window.windowNumber).write(toFile: directory + "/window-id", atomically: true, encoding: .utf8)
            // Capture from the authorized desktop harness, not this unsigned process.
            let deadline = Date().addingTimeInterval(30)
            while !FileManager.default.fileExists(atPath: directory + "/notices.png") && Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            }
            let image = NSBitmapImageRep(data: try! Data(contentsOf: URL(fileURLWithPath: directory + "/notices.png")))!
            let inWindow = document.convert(point, to: nil)
            let sx = CGFloat(image.pixelsWide) / bubbles.window.frame.width
            let sy = CGFloat(image.pixelsHigh) / bubbles.window.frame.height
            let color = image.colorAt(x: Int(inWindow.x * sx), y: Int((bubbles.window.frame.height - inWindow.y) * sy))!
            print("Captured gap alpha", color.alphaComponent)
            fflush(stdout)
            precondition(color.alphaComponent <= 0.01, "The gap must stay visually transparent, never an opaque scroll backing")
        }

        for target in ["gap", "card", "faded edge"] {
            let local = target == "gap" ? point : target == "card" ? cardPoint :
                NSPoint(x: 160, y: list.documentVisibleRect.minY + 1)
            let before = list.contentView.bounds.origin
            let onScreen = bubbles.window.convertPoint(toScreen: document.convert(local, to: nil))
            let quartz = NSPoint(x: onScreen.x, y: screen.frame.maxY - onScreen.y)
            CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: quartz, mouseButton: .left)?.post(tap: .cghidEventTap)
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 24, wheel2: 0, wheel3: 0)!
            print("Wheel target", local, quartz, "window", bubbles.window.frame, "viewport", list.contentView.bounds)
            fflush(stdout)
            wheel.location = quartz; wheel.post(tap: .cghidEventTap)
            guard let delivered = app.nextEvent(matching: .scrollWheel, until: Date().addingTimeInterval(2), inMode: .default, dequeue: true) else { fatalError("Wheel was not delivered to the test process") }
            precondition(delivered.window === bubbles.window, "WindowServer must route gaps to the notice panel")
            app.sendEvent(delivered)
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            precondition(list.contentView.bounds.origin != before, "Wheel events over \(target) must scroll the list")
        }
        CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
            mouseCursorPosition: NSPoint(x: previousMouse.x, y: screen.frame.maxY - previousMouse.y), mouseButton: .left)?.post(tap: .cghidEventTap)
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        print("PASS: real WindowServer wheel routing over gaps, cards and faded edges")
    }
    // Detail refresh must preserve the reading location, not return to row one.
    list.contentView.scroll(to: NSPoint(x: 0, y: 200)); list.reflectScrolledClipView(list.contentView)
    let beforeRefresh = list.documentVisibleRect
    let updated = many.map { row -> TempoBubbles.Row in var row = row; row.detail = "Thinking…"; return row }
    bubbles.update(updated, anchor: window, keepExisting: false)
    let refreshed = bubbles.window.contentView!.subviews.compactMap { $0 as? NoticeScrollView }.first!
    precondition(abs(refreshed.documentVisibleRect.minY - beforeRefresh.minY) < 1, "Detail refresh preserves scroll")
    let refreshedStack = refreshed.documentView as! NSStackView
    let survivor = refreshedStack.arrangedSubviews[6]
    let offset = survivor.frame.maxY - refreshed.documentVisibleRect.maxY
    bubbles.update(Array(updated.dropFirst(2)), anchor: window, keepExisting: true)
    let removed = bubbles.window.contentView!.subviews.compactMap { $0 as? NoticeScrollView }.first!
    let surviving = (removed.documentView as! NSStackView).arrangedSubviews[4]
    precondition(abs(surviving.frame.maxY - removed.documentVisibleRect.maxY - offset) < 1, "Removing earlier rows preserves the visible survivor")
    var dismissed: String?
    bubbles.dismiss = { dismissed = $0.key }
    let firstMaterial = (removed.documentView as! NSStackView).arrangedSubviews[0] as! TempoMaterial
    let dismissButton = firstMaterial.content.subviews.compactMap { $0 as? FirstClickButton }.last!
    dismissButton.performClick(nil)
    precondition(dismissed == "row-2", "Dismiss addresses the current row")
    bubbles.availableHeightOverride = 700
    bubbles.update(Array(updated.prefix(2)), anchor: window, keepExisting: true)
    bubbles.resizeList(to: 2000)
    precondition(bubbles.fitsContents && bubbles.listHeight == 116, "Cannot drag past all contents")
    let fitted = bubbles.window.contentView!.subviews.compactMap { $0 as? NoticeScrollView }.first!
    precondition(fitted.documentView?.layer?.mask == nil, "Fit-all contents must be completely unfaded")
    bubbles.update(updated, anchor: window, keepExisting: true)
    precondition(bubbles.listHeight == 700, "Fit-all grows until the screen bound")
    bubbles.update(Array(updated.prefix(2)), anchor: window, keepExisting: true)
    precondition(bubbles.listHeight == 116, "Fit-all shrinks with contents")
    bubbles.resizeList(to: 80)
    bubbles.update(updated, anchor: window, keepExisting: true)
    precondition(!bubbles.fitsContents && bubbles.listHeight == 80, "Dragging down replaces fit-all with remembered cap")
    precondition(noticeDefaults.double(forKey: "noticeListMaximum") == 80 && !noticeDefaults.bool(forKey: "noticeListFitsContents"))
    bubbles.resizeList(to: 178)
    let resizeHeader = bubbles.window.contentView!.subviews.compactMap { $0 as? TempoMaterial }.first!
    let resizeButton = resizeHeader.content.subviews.compactMap { $0 as? NoticeResizeButton }.first!
    let at = resizeButton.convert(NSPoint(x: 80, y: 12), to: nil)
    func event(_ type: NSEvent.EventType, _ delta: CGFloat) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: NSPoint(x: at.x, y: at.y + delta), modifierFlags: [], timestamp: 0,
            windowNumber: bubbles.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }
    app.postEvent(event(.leftMouseUp,62), atStart: true)
    app.postEvent(event(.leftMouseDragged,62), atStart: true)
    resizeButton.mouseDown(with: event(.leftMouseDown,0))
    precondition(bubbles.listHeight == 240 && bubbles.listExpanded, "Header drag resizes rather than collapsing or moving avatar")
    precondition(resizeButton.accessibilityCustomActions()?.count == 3, "Resize has accessible alternatives")
    bubbles.resizeList(to: 178); bubbles.availableHeightOverride = nil
    print("PASS: refreshed scroll anchor, removed rows, dismiss target, resize cap, fit-all growth/shrink and persistence")
    collapseList.performClick(nil)
    precondition(!bubbles.listExpanded && bubbles.window.frame.height == 54)
    bubbles.close()
    bubbles.update(Array(many.prefix(2)), anchor: window, keepExisting: false)
    let workingFront = bubbles.window.contentView!.subviews.compactMap { $0 as? TempoMaterial }.last!
    let workingTitle = (workingFront.content.subviews.first as! NSButton).attributedTitle.string
    precondition(workingTitle.hasPrefix("2 chats"), "Working chats are included in the visible list count")
    bubbles.close()
    print("PASS: twelve chat rows, work-only count, stack, bounded scroll and collapse")
    surface.setBubblesVisible(true)
    precondition(surface.activityButton.toolTip == "Hide updates")
    surface.setBubblesVisible(false)
    print("PASS: empty activity hidden, exact chat action, parent attachment and collapse")

    let visibility = TempoNoticeVisibility(defaults: noticeDefaults)
    visibility.regions = { [NSRect(x: 0, y: 0, width: 160, height: 154),
                            NSRect(x: -100, y: 162, width: 320, height: 210)] }
    @MainActor func presentNotices() {
        if visibility.isVisible { bubbles.update(many, anchor: window, keepExisting: false) }
        else { bubbles.hide() }
    }
    visibility.onChange = { presentNotices() }
    noticeDefaults.set("hover", forKey: "noticeVisibility")
    visibility.synchronize(enabled: true); presentNotices()
    precondition(!bubbles.window.isVisible && visibility.isMonitoring)
    visibility.sample(point: NSPoint(x: 80, y: 80), now: 0)
    precondition(bubbles.window.isVisible && !bubbles.listExpanded)
    clickPadding(bubbles.window.contentView!.subviews.compactMap { $0 as? TempoMaterial }.last!)
    let hoverList = bubbles.window.contentView!.subviews.compactMap { $0 as? NSScrollView }.first!
    hoverList.contentView.scroll(to: NSPoint(x: 0, y: 200)); hoverList.reflectScrolledClipView(hoverList.contentView)
    let hoverPosition = hoverList.documentVisibleRect
    visibility.sample(point: NSPoint(x: 80, y: 158), now: 0.1) // gap
    visibility.sample(point: NSPoint(x: 80, y: 200), now: 0.4) // notice
    precondition(bubbles.window.isVisible, "Crossing the avatar/list gap must not hide notices")
    let outside = NSPoint(x: 600, y: 600)
    visibility.sample(point: outside, now: 0.5)
    visibility.sample(point: outside, now: 1.2)
    precondition(!bubbles.window.isVisible && bubbles.listExpanded)
    visibility.sample(point: NSPoint(x: 80, y: 80), now: 1.3)
    let reshown = bubbles.window.contentView!.subviews.compactMap { $0 as? NSScrollView }.first!
    precondition(bubbles.window.isVisible && bubbles.listExpanded && reshown.documentVisibleRect == hoverPosition,
                 "Hover-out/in preserves expansion and scroll")
    visibility.dismiss(); visibility.sample(point: NSPoint(x: 80, y: 80), now: 1.4); presentNotices()
    precondition(!bubbles.window.isVisible, "A refresh cannot undo Escape during a hover visit")
    visibility.sample(point: outside, now: 1.5); visibility.sample(point: outside, now: 2.2)
    visibility.sample(point: NSPoint(x: 80, y: 80), now: 2.3)
    visibility.sample(point: outside, now: 2.4, dragging: true)
    precondition(bubbles.window.isVisible, "Dragging or resizing holds the list open")
    visibility.sample(point: outside, now: 2.5); visibility.sample(point: outside, now: 3.2)
    precondition(!bubbles.window.isVisible)
    noticeDefaults.set("hidden", forKey: "noticeVisibility"); visibility.synchronize(enabled: true); presentNotices()
    precondition(!visibility.isMonitoring && !visibility.isVisible)
    visibility.toggle(); precondition(visibility.isVisible && noticeDefaults.string(forKey: "noticeVisibility") == "visible")
    visibility.synchronize(enabled: false); presentNotices()
    precondition(!visibility.isVisible && !visibility.isMonitoring)
    precondition(TempoBubbles(defaults: noticeDefaults).listExpanded, "Expansion is an independent persisted choice")
    bubbles.close()
    print("PASS: visible/hidden/hover modes, gap grace, notice hover, drag hold, Escape, reconnect gating and preserved expansion/scroll")

    if CommandLine.arguments.contains("--hover-check"), CGPreflightPostEventAccess(), let screen = NSScreen.main {
        let pointer = NSEvent.mouseLocation
        let foreground = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let domain = "amplifier-hover-physical-" + UUID().uuidString
        let prefs = UserDefaults(suiteName: domain)!
        prefs.set("hover", forKey: "noticeVisibility"); prefs.set(true, forKey: "noticeListExpanded")
        let anchor = TempoPanel(contentRect: NSRect(x: screen.visibleFrame.midX - 80, y: screen.visibleFrame.midY - 230, width: 160, height: 154),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        anchor.isOpaque = false; anchor.backgroundColor = .clear; anchor.hasShadow = false
        let fixture = TempoSurface(artwork: NSImageView(image: NSImage(systemSymbolName: "sparkles", accessibilityDescription: "Synthetic avatar")!))
        anchor.contentView = fixture; anchor.orderFrontRegardless()
        let notices = TempoBubbles(defaults: prefs), controller = TempoNoticeVisibility(defaults: prefs)
        controller.regions = { [anchor.frame] + (notices.window.isVisible ? [notices.window.frame] : []) }
        controller.onChange = {
            if controller.isVisible { notices.update(many, anchor: anchor, keepExisting: false) }
            else { notices.hide() }
        }
        @MainActor func movePointer(_ point: NSPoint, wait: Double) {
            CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                    mouseCursorPosition: NSPoint(x: point.x, y: screen.frame.maxY - point.y), mouseButton: .left)?.post(tap: .cghidEventTap)
            RunLoop.current.run(until: Date().addingTimeInterval(wait))
        }
        let away = NSPoint(x: screen.visibleFrame.minX + 20, y: screen.visibleFrame.minY + 20)
        movePointer(away, wait: 0.1); controller.synchronize(enabled: true)
        movePointer(NSPoint(x: anchor.frame.midX, y: anchor.frame.midY), wait: 0.25)
        precondition(notices.window.isVisible && notices.listExpanded, "Actual pointer reveals saved expanded view")
        let scrolling = notices.window.contentView!.subviews.compactMap { $0 as? NSScrollView }.first!
        scrolling.contentView.scroll(to: NSPoint(x: 0, y: 200)); scrolling.reflectScrolledClipView(scrolling.contentView)
        movePointer(NSPoint(x: anchor.frame.midX, y: anchor.frame.maxY + 4), wait: 0.2)
        movePointer(NSPoint(x: notices.window.frame.midX, y: notices.window.frame.midY), wait: 0.8)
        precondition(notices.window.isVisible, "Actual pointer can cross the gap and stay over cards")
        movePointer(away, wait: 0.85); precondition(!notices.window.isVisible)
        movePointer(NSPoint(x: anchor.frame.midX, y: anchor.frame.midY), wait: 0.25)
        let returned = notices.window.contentView!.subviews.compactMap { $0 as? NSScrollView }.first!
        precondition(notices.window.isVisible && notices.listExpanded && abs(returned.documentVisibleRect.minY - 200) < 1)
        precondition(NSWorkspace.shared.frontmostApplication?.processIdentifier == foreground, "Hover must not activate the native app")
        controller.synchronize(enabled: false); controller.onChange = nil; notices.close(); anchor.orderOut(nil)
        movePointer(pointer, wait: 0.1); prefs.removePersistentDomain(forName: domain)
        print("PASS: actual Mac pointer hover, gap traversal, card stay, leave/reenter, scroll preservation and unchanged foreground app")
    }

    // Screen geometry: all corners, display origins, varying input height, and
    // progressive recentering after leaving either edge.
    for screen in [NSRect(x: 0, y: 25, width: 1440, height: 850), NSRect(x: -1920, y: -400, width: 1920, height: 1080)] {
        for x in [screen.minX - 70, screen.minX, screen.midX, screen.maxX - 160, screen.maxX + 30] {
            for y in [screen.minY - 100, screen.midY, screen.maxY] {
                for height: CGFloat in [88, 120, 240] {
                    let avatar = TempoPlacement.avatar(NSRect(x: x, y: y, width: 160, height: 154), visible: screen, composerHeight: height)
                    let input = TempoPlacement.composer(anchor: avatar, size: NSSize(width: 360, height: height), visible: screen)
                    precondition(screen.contains(avatar) && screen.contains(input), "Whole arrangement must stay visible")
                    precondition(input.maxY < avatar.minY + 46, "Input must stay below artwork")
                    let expectedCenter = min(max(avatar.midX, screen.minX + TempoPlacement.margin + 180), screen.maxX - TempoPlacement.margin - 180)
                    precondition(input.midX == expectedCenter, "Input must recenter as avatar leaves edge")
                }
            }
        }
    }
    print("PASS: 90 screen-edge, bottom, recentering, resizing and secondary-display cases")

    let tightAnchor = NSRect(x: 200, y: 200, width: 160, height: 112)
    let tightBubble = TempoPlacement.bubbles(anchor: tightAnchor, size: NSSize(width: 320, height: 70), visible: NSRect(x: 0, y: 0, width: 1200, height: 1000))
    precondition(tightBubble.minY == tightAnchor.maxY + 8, "Place notices just above the ink envelope")
    let opaque = CGContext(data: nil, width: 20, height: 20, bitsPerComponent: 8, bytesPerRow: 80, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    opaque.setFillColor(NSColor.white.cgColor); opaque.fill(CGRect(x: 4, y: 2, width: 12, height: 6))
    let ink = AvatarAppearance.inkBounds(opaque.makeImage()!)
    precondition(abs(ink.minX - 0.2) < 0.001 && abs(ink.minY - 0.1) < 0.001 && abs(ink.maxY - 0.4) < 0.001)
    var lastX: CGFloat?
    let dragScreen = NSRect(x: -1000, y: -100, width: 1600, height: 1000)
    for x in stride(from: CGFloat(-1100), through: 650, by: 1) {
        let frame = TempoPlacement.bubbles(anchor: NSRect(x: x, y: 200, width: 160, height: 154),
            size: NSSize(width: 320, height: 258), visible: dragScreen)
        precondition(TempoPlacement.inset(dragScreen).contains(frame), "Notices need screen margins")
        if let lastX { precondition(frame.minX >= lastX && frame.minX - lastX <= 1, "Edge recentering must track every pixel smoothly") }
        lastX = frame.minX
    }
    print("PASS: inset bubble placement and continuous edge-to-center drag")

    // Fractional artwork bounds and both sides of the old below-avatar threshold.
    for screen in [NSRect(x: 0, y: 25, width: 1440, height: 850), NSRect(x: -1920, y: -400, width: 1920, height: 1080)] {
        let safe = TempoPlacement.inset(screen)
        for room: CGFloat in [500.75, 200.25, 86.75, 85.75, 42.75, 32.75, 0] {
            let reference = NSRect(x: safe.midX, y: safe.maxY - 8 - room - 115.75, width: 160, height: 115.75)
            let frame = TempoPlacement.bubbles(anchor: reference, size: NSSize(width: 320, height: 1000), visible: screen)
            precondition(frame.minY == ceil(reference.maxY + 8) && frame.height == floor(room), "Screen limits reduce height, never move the bottom anchor")
            precondition(frame.maxY <= safe.maxY, "Fractional bounds cannot overflow the screen")
        }
    }
    let edgeDomain = "amplifier-notice-edge-check-" + UUID().uuidString
    let edgeDefaults = UserDefaults(suiteName: edgeDomain)!
    defer { edgeDefaults.removePersistentDomain(forName: edgeDomain) }
    let edgeAnchor = TempoPanel(contentRect: NSRect(x: NSScreen.main!.visibleFrame.midX, y: NSScreen.main!.visibleFrame.minY + 60, width: 160, height: 154),
                               styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    let edge = TempoBubbles(defaults: edgeDefaults)
    edge.artworkFrame = { NSRect(x: edgeAnchor.frame.minX, y: edgeAnchor.frame.minY, width: 160, height: 115.75) }
    let edgeRows: [TempoBubbles.Row] = (0..<40).map { .init(key: "edge-\($0)", title: "Example \($0)", detail: "Thinking…", sessionID: "example-\($0)") }
    edge.update(edgeRows, anchor: edgeAnchor, keepExisting: false)
    let edgeFront = edge.window.contentView!.subviews.compactMap { $0 as? TempoMaterial }.last!
    (edgeFront.content.subviews.first as! NSButton).performClick(nil)
    edge.resizeList(to: 10000)
    precondition(edge.fitsContents)
    let safeTop = TempoPlacement.inset(edgeAnchor.screen!.visibleFrame).maxY
    let originalOrigin = edgeAnchor.frame.origin
    for room: CGFloat in [500.75, 200.25, 86.75, 85.75, 42.75, 32.75, 31.75, 5.75, 200.25] {
        edgeAnchor.setFrameOrigin(NSPoint(x: originalOrigin.x, y: safeTop - 8 - room - 115.75))
        edge.position(edgeAnchor)
        let top = edge.artworkFrame!()!.maxY
        let available = max(0, floor(safeTop - top - 8))
        precondition(edge.listHeight == max(0, available - 32), "Moving upward shrinks the actual native viewport")
        if available >= 32 {
            precondition(edge.window.isVisible && abs(edge.window.frame.minY - ceil(top + 8)) < 0.01, "Native panel stays above artwork, including after space returns")
            precondition(edge.window.frame.maxY <= safeTop + 0.01, "Native panel cannot cross the screen margin")
        } else { precondition(!edge.window.isVisible, "No room for the header temporarily hides the list instead of flipping it") }
    }
    edgeAnchor.setFrameOrigin(originalOrigin); edge.position(edgeAnchor); edge.resizeList(to: 200)
    edgeAnchor.setFrameOrigin(NSPoint(x: originalOrigin.x, y: safeTop - 8 - 80.75 - 115.75)); edge.position(edgeAnchor)
    precondition(edge.listHeight < 200 && edgeDefaults.double(forKey: "noticeListMaximum") == 200 && !edge.fitsContents)
    edgeAnchor.setFrameOrigin(originalOrigin); edge.position(edgeAnchor)
    precondition(edge.listHeight == 200, "Screen clipping must not erase the user's saved height cap")
    edge.update(Array(edgeRows.prefix(2)), anchor: edgeAnchor, keepExisting: true)
    precondition(edge.listHeight == 116 && edgeDefaults.double(forKey: "noticeListMaximum") == 200)
    edge.close(); edgeAnchor.orderOut(nil)
    print("PASS: native top-edge resize/drag, fractional ink bounds, fixed bottom anchor, hidden/recovered header and remembered cap")

    noticeDefaults.set(false, forKey: "noticeListExpanded") // Independent grouping fixture starts collapsed.
    let grouped = TempoBubbles(defaults: noticeDefaults); grouped.availableHeightOverride = 700
    let groupRows: [TempoBubbles.Row] = (0..<8).map {
        .init(key: "group-\($0)", title: "Example \($0)", detail: "Response ready", sessionID: "route-\($0)",
              serviceID: $0 < 4 ? "a" : "b", serviceName: $0 < 4 ? "Office" : "Lab")
    }
    grouped.update(groupRows, anchor: window, keepExisting: false, showServiceHeadings: true)
    let groupFront = grouped.window.contentView!.subviews.compactMap { $0 as? TempoMaterial }.last!
    (groupFront.content.subviews.first as! NSButton).performClick(nil)
    grouped.resizeList(to: 10000)
    precondition(grouped.listHeight == 552, "Fit-all accounts for two group headings without counting them as notices")
    grouped.resizeList(to: 178)
    func groupScroll() -> NSScrollView { grouped.window.contentView!.subviews.compactMap { $0 as? NSScrollView }.first! }
    let groupList = groupScroll(), groupStack = groupList.documentView as! NSStackView
    precondition(groupStack.arrangedSubviews.count == 10)
    groupList.contentView.scroll(to: NSPoint(x: 0, y: 120))
    let marked = groupStack.arrangedSubviews.compactMap { $0 as? TempoMaterial }.first { $0.frame.intersects(groupList.documentVisibleRect) }!
    let markedIndex = (marked.content.subviews.first as! NSButton).tag
    let markedOffset = groupList.documentVisibleRect.maxY - marked.frame.maxY
    grouped.update(groupRows, anchor: window, keepExisting: false, showServiceHeadings: false)
    let newList = groupScroll(), newStack = newList.documentView as! NSStackView
    precondition(newStack.arrangedSubviews.count == 8)
    let sameCard = newStack.arrangedSubviews[markedIndex] as! TempoMaterial
    precondition(abs(newList.documentVisibleRect.maxY - sameCard.frame.maxY - markedOffset) < 0.01, "Removing group headings preserves the visible card and scroll offset")
    var groupRoute = "", groupDismiss = ""
    grouped.openChat = { groupRoute = $0 }; grouped.dismiss = { groupDismiss = $0.key }
    (sameCard.content.subviews.first as! NSButton).performClick(nil)
    sameCard.content.subviews.compactMap { $0 as? NSButton }.first { $0.toolTip == "Hide on all devices; keep unread" }!.performClick(nil)
    precondition(groupRoute == "route-\(markedIndex)" && groupDismiss == "group-\(markedIndex)", "Headings never offset chat or dismiss targets")
    grouped.close()
    print("PASS: optional group headings, fit-all content size, scroll anchor and card action identity")
    let composer = TempoComposer(chats: [("chat-1", "Existing chat")], anchor: window.frame)
    let send = composer.sendButton
    precondition(!send.isEnabled, "Empty messages must not send")
    precondition(composer.editor.frame.height > 0 && composer.editor.acceptsFirstMouse(for: nil))
    precondition(!composer.window!.styleMask.contains(.titled) && composer.window!.level.rawValue > NSWindow.Level.floating.rawValue)
    precondition(composer.window!.frame.height == 88, "Composer must start compact")
    composer.editor.string = "   "
    composer.textDidChange(Notification(name: NSText.didChangeNotification))
    precondition(!send.isEnabled)
    composer.editor.string = "Hello from Tempo"
    composer.textDidChange(Notification(name: NSText.didChangeNotification))
    precondition(send.isEnabled)
    var submitted = false
    composer.onSend = { target, text in
        precondition(target == nil && text == "Hello from Tempo")
        submitted = true
        return "new-chat"
    }
    send.performClick(nil)
    RunLoop.current.run(until: Date().addingTimeInterval(0.2))
    precondition(submitted && composer.editor.string.isEmpty, "Composer must send without opening a browser")
    let picker = composer.target
    precondition(picker.titleOfSelectedItem == "This chat", "Follow-ups must stay in the newly created chat")
    print("PASS: empty composer, direct submission and follow-up target")
    let suite = "tempo-check-" + UUID().uuidString
    let preferences = UserDefaults(suiteName: suite)!
    preferences.set("http://127.0.0.1:8941", forKey: "endpoint")
    defer { preferences.removePersistentDomain(forName: suite) }
    var changes: [String] = []; var connections = 0; var connectionActions: [ConnectionAction] = []
    var service = try! RegisteredService(address: "http://127.0.0.1:8941", name: "Office")
    var settings: SettingsContent!
    settings = mountSettings(SettingsContent(defaults: preferences, recoveryPath: nil, artwork: { _, _, _ in nil },
        preferenceChanged: { changes.append($0) },
        connectionAction: { action, id in
            precondition(id == service.id, "Actions must capture the selected service")
            connectionActions.append(action)
            service.paused = action != .resume
            settings.updateServices([service], preferredID: service.id, statuses: [service.id: "Ready"])
        }, connect: { _, _, _ in connections += 1 }))
    settings.updateServices([service], preferredID: service.id, statuses: [service.id: "Ready"])
    precondition(settings.window!.level == .normal, "Settings must not float over other apps")
    precondition(!settings.window!.styleMask.contains(.fullSizeContentView), "Sidebar must stay below the title bar")
    let tabs = settings.window!.contentView!.subviews.compactMap { $0 as? NSTabView }.first!
    let appearance = tabs.tabViewItems[0].view!
    let relay = appearance.subviews.compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "relay" }!
    relay.performClick(nil)
    precondition(preferences.string(forKey: "shape") == "relay" && changes == ["shape"] && connections == 0)
    let work = tabs.tabViewItems[3].view!.subviews.compactMap { $0 as? NSSwitch }.first { $0.identifier?.rawValue == "workBubbles" }!
    work.state = .on; NSApp.sendAction(work.action!, to: work.target, from: work)
    precondition(preferences.bool(forKey: "workBubbles") && connections == 0)
    let grouping = tabs.tabViewItems[3].view!.subviews.compactMap { $0 as? NSSwitch }.first { $0.identifier?.rawValue == "groupNoticesByService" }!
    let visibilityChoice = tabs.tabViewItems[3].view!.subviews.compactMap { $0 as? NSSegmentedControl }.first!
    precondition(visibilityChoice.segmentCount == 3 && visibilityChoice.selectedSegment == 0)
    for (index, mode) in NoticeVisibility.allCases.enumerated() {
        visibilityChoice.selectedSegment = index; NSApp.sendAction(visibilityChoice.action!, to: visibilityChoice.target, from: visibilityChoice)
        precondition(preferences.string(forKey: "noticeVisibility") == mode.rawValue && changes.last == "noticeVisibility" && connections == 0)
    }
    preferences.set("hidden", forKey: "noticeVisibility"); settings.updateNoticeVisibility()
    precondition(visibilityChoice.selectedSegment == 1, "An explicit avatar action updates the open Settings choice")
    let headings = tabs.tabViewItems[3].view!.subviews.compactMap { $0 as? NSSwitch }.first { $0.identifier?.rawValue == "showNoticeServiceHeadings" }!
    precondition(grouping.state == .off && headings.state == .on && !headings.isEnabled, "Default is a global attention sort; headings require grouping")
    grouping.state = .on; NSApp.sendAction(grouping.action!, to: grouping.target, from: grouping)
    precondition(headings.isEnabled && preferences.bool(forKey: "groupNoticesByService"))
    headings.state = .off; NSApp.sendAction(headings.action!, to: headings.target, from: headings)
    precondition(!preferences.bool(forKey: "showNoticeServiceHeadings") && changes.last == "showNoticeServiceHeadings")
    grouping.state = .off; NSApp.sendAction(grouping.action!, to: grouping.target, from: grouping)
    precondition(!headings.isEnabled && headings.state == .off, "Turning grouping off preserves the separate heading choice")
    let fields = tabs.tabViewItems[2].view!.subviews.compactMap { $0 as? NSTextField }
    fields.first { $0.isEditable && !($0 is NSSecureTextField) }!.stringValue = "https://example.invalid"
    precondition(connections == 0 && preferences.string(forKey: "endpoint") == "http://127.0.0.1:8941")
    let color = appearance.subviews.compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "palette:cyan-amber" }!
    color.performClick(nil)
    precondition(preferences.string(forKey: "palette") == "cyan-amber" && changes.last == "palette" && connections == 0)
    let swatches = appearance.subviews.compactMap { $0 as? NSButton }.filter { $0.identifier?.rawValue.hasPrefix("palette:") == true }
    precondition(swatches.count == 8 && swatches.filter { $0.state == .on }.count == 1)
    precondition(appearance.subviews.compactMap { $0 as? NSPopUpButton }.isEmpty, "Appearance choices must not hide behind menus")
    let cards = appearance.subviews.compactMap { $0 as? NSButton }.filter { AvatarAppearance.shapes.contains($0.identifier?.rawValue ?? "") }
    precondition(cards.count == 6 && !AvatarAppearance.shapes.contains("fold"))
    precondition(Set(cards.map { $0.frame.minX }).count == 3 && Set(cards.map { $0.frame.minY }).count == 2)
    let finish = appearance.subviews.compactMap { $0 as? NSSegmentedControl }.first!
    precondition(finish.segmentCount == 2 && finish.selectedSegment == 0, "Default to Clear in a native segmented control")
    finish.selectedSegment = 1; NSApp.sendAction(finish.action!, to: finish.target, from: finish)
    precondition(preferences.string(forKey: "finish") == "dark" && changes.last == "finish" && connections == 0)
    precondition((cards + swatches).allSatisfy { !$0.isBordered && $0.bezelColor == nil }, "Content choices should not be prominent glass tiles")
    let sectionChoice = settings.view.subviews.compactMap { $0 as? NSPopUpButton }
        .first { $0.accessibilityIdentifier() == "localSettingsGroups" }!
    precondition(sectionChoice.itemTitles == WorkspaceSettingsSection.allCases.map(\.title))
    precondition(settings.window!.toolbar == nil, "The native content does not add a second toolbar")
    settings.showConnection()
    precondition(tabs.selectedTabViewItem?.identifier as? String == "connection" && preferences.integer(forKey: "settingsPane") == 2)
    let connectionButtons = tabs.tabViewItems[2].view!.subviews.compactMap { $0 as? NSButton }
    let pause = connectionButtons.first { $0.title == "Disconnect" }!
    pause.performClick(nil)
    precondition(service.paused && pause.title == "Resume")
    pause.performClick(nil)
    precondition(!service.paused && pause.title == "Disconnect")
    precondition(connectionActions == [.pause, .resume] && connections == 0,
                 "Connection actions must target saved settings, never the edited address draft")
    // Independent registrations: polling must preserve an unfinished Add draft,
    // and connection controls capture the selected saved service, not text fields.
    var catalog = ServiceRegistry()
    let office = try! catalog.register(address: "https://office.example", name: "Office", reapproved: false)
    let lab = try! catalog.register(address: "http://localhost:8941", name: "Local", reapproved: false)
    var localRecord = lab
    localRecord.managedLocal = try! ManagedLocalInstallation(root: "/example/installed", home: "/example/data", origin: lab.address)
    catalog.replace(localRecord)
    precondition(catalog.preferredID == office.id, "Adding a computer must preserve the existing default")
    catalog.preferredID = lab.id
    var managed: SettingsContent!
    var changedIDs: [String] = []
    var repairIDs: [String] = []
    var resetIDs: [String] = []
    var removalIDs: [String] = []
    @MainActor func refreshServices() { managed.updateServices(catalog.services, preferredID: catalog.preferredID, statuses: [office.id: "Ready", lab.id: "Unavailable"]) }
    managed = mountSettings(SettingsContent(defaults: preferences, recoveryPath: nil, artwork: { _, _, _ in nil }, preferenceChanged: { _ in },
        connectionAction: { action, id in
            changedIDs.append(id)
            var record = catalog.services.first { $0.id == id }!
            record.paused = action == .pause; catalog.replace(record); refreshServices()
        }, selectService: { id in catalog.preferredID = id; refreshServices() },
        renameService: { id, name in
            var record = catalog.services.first { $0.id == id }!; record.name = name
            catalog.replace(record); refreshServices()
        }, repairLocal: { id in repairIDs.append(id) }, resetLocal: { id in resetIDs.append(id) }, removeLocal: { id in removalIDs.append(id) }, connect: { address, _, name in
            try catalog.register(address: address, name: name, reapproved: false); refreshServices()
        }))
    refreshServices(); managed.showConnection()
    let managedTabs = managed.window!.contentView!.subviews.compactMap { $0 as? NSTabView }.first!
    let page = managedTabs.tabViewItems[2].view!
    let servicePicker = page.subviews.compactMap { $0 as? NSPopUpButton }.first!
    let serviceButtons = page.subviews.compactMap { $0 as? NSButton }
    let repair = managedTabs.tabViewItems[6].view!.subviews.compactMap { $0 as? NSButton }.first { $0.title == "Repair Amplifier…" }!
    let privacyButtons = managedTabs.tabViewItems[7].view!.subviews.compactMap { $0 as? NSButton }
    let reset = privacyButtons.first { $0.title == "Reset…" }!
    let remove = privacyButtons.first { $0.title == "Remove this account’s host…" }!
    precondition(remove.isEnabled)
    remove.performClick(nil)
    precondition(removalIDs == [lab.id] && catalog.preferredID == lab.id)
    precondition(reset.isEnabled)
    reset.performClick(nil)
    precondition(resetIDs == [lab.id] && catalog.preferredID == lab.id)
    precondition(repair.isEnabled)
    repair.performClick(nil)
    precondition(repairIDs == [lab.id] && catalog.preferredID == lab.id && !catalog.services[1].paused,
                 "Repair captures only the managed local selection, without changing its preferences")
    managed.updateServices(catalog.services, preferredID: catalog.preferredID, statuses: [:], catalogError: "Saved computers are unavailable.")
    NSApp.sendAction(repair.action!, to: repair.target, from: repair)
    NSApp.sendAction(reset.action!, to: reset.target, from: reset)
    NSApp.sendAction(remove.action!, to: remove.target, from: remove)
    precondition(!remove.isEnabled && removalIDs == [lab.id])
    precondition(!reset.isEnabled && resetIDs == [lab.id])
    precondition(!repair.isEnabled && repairIDs == [lab.id], "Unreadable saved computers cannot authorize Repair")
    refreshServices()
    precondition(repair.isEnabled)
    precondition(serviceButtons.first { $0.title == "Use an access token…" }!.isEnabled &&
                 serviceButtons.first { $0.title == "Connect" }!.isEnabled,
                 "A fresh catalog read restores the ordinary connection controls")
    let addressField = page.subviews.compactMap { $0 as? NSTextField }.first { $0.accessibilityLabel() == "Amplifier address" }!
    let nameField = page.subviews.compactMap { $0 as? NSTextField }.first { $0.accessibilityLabel() == "Service name" }!
    precondition(servicePicker.numberOfItems == 2 && !addressField.isEnabled)
    let makeDefault = serviceButtons.first { $0.accessibilityLabel() == "Make this computer the default" }!
    precondition(catalog.preferredID == lab.id && !makeDefault.isEnabled)
    servicePicker.selectItem(at: 0); NSApp.sendAction(servicePicker.action!, to: servicePicker.target, from: servicePicker)
    precondition(repair.isEnabled && reset.isEnabled && remove.isEnabled)
    NSApp.sendAction(remove.action!, to: remove.target, from: remove)
    NSApp.sendAction(reset.action!, to: reset.target, from: reset)
    NSApp.sendAction(repair.action!, to: repair.target, from: repair)
    precondition(removalIDs == [lab.id, lab.id] && resetIDs == [lab.id, lab.id] && repairIDs == [lab.id, lab.id],
                 "Actions explicitly labeled On this Mac keep the unique managed local target while viewing a remote computer")
    precondition(catalog.preferredID == lab.id && addressField.stringValue == office.address && makeDefault.isEnabled,
                 "Inspecting another computer must not change the default destination")
    refreshServices()
    precondition(catalog.preferredID == lab.id && servicePicker.indexOfSelectedItem == 0,
                 "A status refresh preserves the management selection independently of the default")
    makeDefault.performClick(nil)
    precondition(catalog.preferredID == office.id && !makeDefault.isEnabled && makeDefault.title == "Default")
    let servicePause = serviceButtons.first { $0.title == "Disconnect" }!
    servicePause.performClick(nil)
    precondition(changedIDs == [office.id] && catalog.services[0].paused && !catalog.services[1].paused)
    servicePause.performClick(nil)
    serviceButtons.first { $0.title == "Add…" }!.performClick(nil)
    precondition(repair.isEnabled, "Editing an address cannot replace the unique managed local Repair target")
    addressField.stringValue = "https://third.example"; nameField.stringValue = "Third service"
    refreshServices()
    precondition(addressField.stringValue == "https://third.example" && nameField.stringValue == "Third service" && addressField.isEnabled)
    precondition(!servicePause.isEnabled && !serviceButtons.first { $0.title == "Forget…" }!.isEnabled && !makeDefault.isEnabled)
    serviceButtons.first { $0.title == "Use an access token…" }!.performClick(nil)
    serviceButtons.first { $0.title == "Connect" }!.performClick(nil)
    precondition(catalog.services.count == 3 && servicePicker.indexOfSelectedItem == 2 && !addressField.isEnabled)
    precondition(catalog.preferredID == office.id, "Adding through Settings must not change the default")
    precondition(catalog.services[0].id == office.id && catalog.services[1].id == lab.id)
    nameField.stringValue = "Renamed"; serviceButtons.first { $0.title == "Rename" }!.performClick(nil)
    precondition(catalog.services[2].name == "Renamed" && catalog.services[2].address == "https://third.example")
    precondition(catalog.preferredID == office.id, "Renaming must not change the default")
    let multiComposer = TempoComposer(chats: [("a", "Office · New chat"), ("b", "Local · New chat")], anchor: window.frame, includesDefaultNewChat: false)
    multiComposer.target.selectItem(at: 1); multiComposer.editor.string = "Unsent draft"
    multiComposer.updateChoices([("a", "Office · New chat"), ("c", "Third · New chat")])
    precondition(multiComposer.target.titleOfSelectedItem == "Local · New chat" && multiComposer.editor.string == "Unsent draft")
    var unavailableReplyHandled = false
    multiComposer.onSend = { id, _ in
        unavailableReplyHandled = true
        precondition(id == "b", "A disappearing service must not silently retarget a draft")
        throw ComposerError.unavailable("Local is unavailable; draft kept")
    }
    multiComposer.textDidChange(Notification(name: NSText.didChangeNotification))
    multiComposer.sendButton.performClick(nil)
    let replyDeadline = Date().addingTimeInterval(3)
    while Date() < replyDeadline && (!unavailableReplyHandled || !multiComposer.sendButton.isEnabled) {
        RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
    precondition(unavailableReplyHandled && multiComposer.editor.isEditable && multiComposer.editor.string == "Unsent draft" && multiComposer.sendButton.isEnabled,
                 "Unavailable send must complete and preserve an editable draft, not depend on a fixed animation delay")
    print("PASS: independent service selection/pause/add/rename; polling preserves drafts; unavailable compose retains exact destination and text")
    let savedComposer = TempoComposer(chats: [("current", "Current computer")], anchor: window.frame, includesDefaultNewChat: false)
    let savedText = "  Unsent draft\nKeep this spacing.  "
    savedComposer.restoreDraft(text: savedText, target: "original", title: "Previous destination")
    precondition(savedComposer.window?.isVisible == false && savedComposer.unsentInput?.key == "original"
                 && savedComposer.unsentInput?.text == savedText && !savedComposer.canDiscardOnClose,
                 "Restoring a native draft must retain its exact target and text without showing or sending it")
    savedComposer.updateChoices([("other", "Another computer")])
    precondition(savedComposer.unsentInput?.key == "original" && savedComposer.editor.string == savedText)
    var allowDraftClose = false, closedDrafts = 0, draftSends = 0
    savedComposer.onSend = { _, _ in draftSends += 1; return "never-sent" }
    savedComposer.shouldClose = {
        if !allowDraftClose { savedComposer.draftSaveFailed() }
        else { savedComposer.draftSaved() }
        return allowDraftClose
    }
    savedComposer.onClose = { closedDrafts += 1 }
    savedComposer.present(); savedComposer.close()
    precondition(savedComposer.window?.isVisible == true && closedDrafts == 0 && savedComposer.editor.string == savedText,
                 "A failed draft save must keep the current editor and its text available")
    allowDraftClose = true; savedComposer.close()
    precondition(savedComposer.window?.isVisible == false && closedDrafts == 1 && savedComposer.editor.string == savedText)
    let savedDraftLabels = (savedComposer.window!.contentView as! TempoMaterial).content.subviews.compactMap { $0 as? NSTextField }
    precondition(!savedDraftLabels.contains { $0.stringValue.contains("couldn't be saved") },
                 "A confirmed draft save clears its earlier failure feedback")
    savedComposer.present()
    precondition(savedComposer.window?.isVisible == true && savedComposer.unsentInput?.key == "original" && draftSends == 0,
                 "Only explicit reopen shows the retained draft; it never sends it")
    savedComposer.editor.string = ""; savedComposer.textDidChange(Notification(name: NSText.didChangeNotification))
    precondition(savedComposer.unsentInput?.text == "" && savedComposer.canDiscardOnClose)
    savedComposer.close(); savedComposer.shouldClose = nil

    let uncertainComposer = TempoComposer(chats: [("original", "Original computer")], anchor: window.frame, includesDefaultNewChat: false)
    uncertainComposer.restoreDraft(text: "Explicit send", target: "original", title: "Original computer")
    var uncertainSends = 0
    uncertainComposer.onSend = { _, _ in
        uncertainSends += 1
        throw NSError(domain: "OwnedDraftCheck", code: 1)
    }
    uncertainComposer.sendButton.performClick(nil)
    precondition(uncertainComposer.unsentInput == nil, "In-flight delivery is not an unsent draft")
    let uncertainDeadline = Date().addingTimeInterval(3)
    while Date() < uncertainDeadline && !uncertainComposer.canDiscardOnClose {
        RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
    precondition(uncertainSends == 1 && uncertainComposer.canDiscardOnClose && uncertainComposer.unsentInput == nil
                 && uncertainComposer.editor.string == "Explicit send",
                 "Unconfirmed delivery belongs to the pending journal entry, never a new unsent draft")
    uncertainComposer.close()
    print("PASS: hidden native draft restoration, exact destination, save refusal, explicit reopen and no delivery replay")
    let reopened = mountSettings(SettingsContent(defaults: preferences, recoveryPath: nil, artwork: { _, _, _ in nil }, preferenceChanged: {_ in}, connect: {_,_,_ in}))
    precondition(reopened.view.subviews.compactMap { $0 as? NSTabView }.first?.selectedTabViewItem?.identifier as? String == "connection", "Restore last settings pane")
    preferences.removeObject(forKey: "endpoint"); preferences.set(0, forKey: "settingsPane")
    let catalogOnlySettings = mountSettings(SettingsContent(defaults: preferences, recoveryPath: nil, artwork: { _, _, _ in nil }, preferenceChanged: { _ in }, connect: { _, _, _ in }))
    catalogOnlySettings.updateServices(catalog.services, preferredID: catalog.preferredID, statuses: [:])
    precondition(catalogOnlySettings.view.subviews.compactMap { $0 as? NSTabView }.first?.selectedTabViewItem?.identifier as? String == "appearance", "Catalog-only users retain their last pane")
    precondition(TempoControls.statusSymbol(attention: false, working: false) == nil)
    precondition(TempoControls.statusSymbol(attention: true, working: false) != TempoControls.statusSymbol(attention: false, working: true))
    precondition(TempoControls.statusImage(attention: true, working: true) != nil)
    precondition(AttentionDot().hitTest(.zero) == nil, "Menu badge must preserve menu clicks")
    for shape in AvatarAppearance.shapes {
        precondition(AvatarAppearance.resourceName(shape, finish: "dark") == shape + "-dark")
        precondition(AvatarAppearance.resourceName(shape, finish: "clear") == shape)
    }
    surface.handle.isHidden = false
    for palette in AvatarAppearance.palettes {
        surface.handle.setTheme("relay", palette: palette.id)
        surface.handle.update(connected: true, working: false, attention: false)
        precondition(surface.handle.statusColor == .systemGray)
        surface.handle.update(connected: true, working: true, attention: false)
        precondition(surface.handle.statusColor == .systemTeal)
        surface.handle.update(connected: true, working: true, attention: true)
        precondition(surface.handle.statusColor == .systemBlue)
        surface.handle.update(connected: true, working: true, attention: true, error: true)
        precondition(surface.handle.statusColor == .systemRed)
        surface.handle.update(connected: false, working: true, attention: true, error: true)
        precondition(surface.handle.statusColor == .systemOrange)
    }
    surface.handle.update(connected: true, working: true, attention: true)
    if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
        precondition(surface.handle.activeAnimations == ["flow", "attention"], "Working and attention compose independently")
        surface.handle.update(connected: true, working: true, attention: false)
        precondition(surface.handle.activeAnimations == ["flow"], "Clearing attention must preserve work animation")
    }
    surface.handle.refreshAnimation(reduceMotion: true)
    precondition(surface.handle.activeAnimations.isEmpty, "Reduce Motion keeps the indicators still")
    surface.handle.animationsEnabled = false
    precondition(surface.handle.activeAnimations.isEmpty, "Hidden avatar must not keep animating")
    surface.handle.animationsEnabled = true
    surface.handle.update(connected: false, working: true, attention: true)
    precondition(surface.handle.activeAnimations.isEmpty, "Offline must clear stale work and attention")
    var serviceActions: [String] = []
    var appChecks = 0, amplifierUpdates = 0; var automaticChanges: [Bool] = []
    let unifiedSettings = mountSettings(SettingsContent(defaults: preferences, recoveryPath: nil, artwork: { _, _, _ in nil },
        preferenceChanged: { _ in },
        localServiceAction: { serviceActions.append($0) }, checkDesktopUpdate: { appChecks += 1 },
        desktopUpdateState: { (true, false) }, automaticDesktopUpdates: { automaticChanges.append($0) },
        updateAmplifier: { amplifierUpdates += 1 }, maintenanceState: { ("You're up to date", true) },
        connect: { _, _, _ in preconditionFailure("Settings navigation must not connect or grant access") }))
    unifiedSettings.updateServices([], preferredID: nil, statuses: [:])
    unifiedSettings.updateLocalService("This Mac: no managed local service", actions: [], hostAvailable: false)
    unifiedSettings.showWindow(nil)
    let openSettingsWindow = unifiedSettings.window!
    unifiedSettings.updateServices(catalog.services, preferredID: lab.id, statuses: [:])
    unifiedSettings.setContext(localRecord)
    unifiedSettings.showSection(.updates)
    let integratedTabs = unifiedSettings.window!.contentView!.subviews.compactMap { $0 as? NSTabView }.first!
    let updatesPage = integratedTabs.tabViewItems[6].view!
    let updateButtons = updatesPage.subviews.compactMap { $0 as? NSButton }
    let start = updateButtons.first { $0.identifier?.rawValue == "start" }!
    let stop = updateButtons.first { $0.identifier?.rawValue == "stop" }!
    let restart = updateButtons.first { $0.identifier?.rawValue == "restart" }!
    precondition(start.isHidden && stop.isHidden && restart.isHidden,
                 "Saving a local registration alone never claims its service is ready")
    unifiedSettings.updateLocalService("This Mac: checking service…", actions: [], hostAvailable: false)
    precondition(serviceActions.isEmpty)
    unifiedSettings.updateLocalService("This Mac: running", actions: ["stop", "restart"], hostAvailable: true)
    precondition(unifiedSettings.window === openSettingsWindow && openSettingsWindow.isVisible
                 && integratedTabs.selectedTabViewItem?.identifier as? String == "updates"
                 && start.isHidden && !stop.isHidden && !restart.isHidden && serviceActions.isEmpty,
                 "A status observation refreshes embedded controls without reopening or sending a command")
    unifiedSettings.updateLocalService("This Mac: stopped", actions: ["start"], hostAvailable: false)
    precondition(!start.isHidden && stop.isHidden && restart.isHidden)
    start.performClick(nil)
    NSApp.sendAction(stop.action!, to: stop.target, from: stop)
    precondition(serviceActions == ["start"], "Only the applicable explicit service action is admitted")
    let beforePresentation = preferences.dictionaryRepresentation() as NSDictionary
    for group in WorkspaceSettingsSection.allCases {
        unifiedSettings.present(section: group, service: office, nativeOnly: false)
    }
    precondition(beforePresentation.isEqual(to: preferences.dictionaryRepresentation()),
                 "Mounted group presentation never writes settingsPane or any native preference")
    let onlineChoice = unifiedSettings.view.subviews.compactMap { $0 as? NSPopUpButton }
        .first { $0.accessibilityIdentifier() == "localSettingsGroups" }!
    precondition(onlineChoice.isHidden, "Only the web sidebar chooses online groups")
    onlineChoice.selectItem(at: 0); NSApp.sendAction(onlineChoice.action!, to: onlineChoice.target, from: onlineChoice)
    precondition(integratedTabs.selectedTabViewItem?.identifier as? String == "privacy",
                 "A hidden native chooser cannot override mounted web presentation")
    unifiedSettings.present(section: .general, service: nil, nativeOnly: true)
    precondition(!onlineChoice.isHidden && integratedTabs.selectedTabViewItem?.identifier as? String == "general")
    precondition(beforePresentation.isEqual(to: preferences.dictionaryRepresentation()))
    unifiedSettings.showSection(.updates)
    updateButtons.first { $0.title == "Check for updates" }!.performClick(nil)
    precondition(appChecks == 1)
    updateButtons.first { $0.title == "Update Amplifier" }!.performClick(nil)
    precondition(amplifierUpdates == 1)
    precondition(unifiedSettings.readyForAppRestart)
    unifiedSettings.enterAddress()
    let computersPage = integratedTabs.tabViewItems[2].view!
    let restartAddress = computersPage.subviews.compactMap { $0 as? NSTextField }
        .first { $0.accessibilityLabel() == "Amplifier address" }!
    restartAddress.stringValue = "https://unfinished.example.test"
    precondition(!unifiedSettings.readyForAppRestart, "Unsubmitted connection edits stay in this app process")
    restartAddress.stringValue = ""
    precondition(unifiedSettings.readyForAppRestart)
    let automatic = updateButtons.first { $0.title == "Automatically check for desktop app updates" }!
    automatic.performClick(nil)
    precondition(automaticChanges == [true])
    unifiedSettings.updateServices([], preferredID: nil, statuses: [:])
    unifiedSettings.close()
    var secondLocal = try! RegisteredService(address: "https://second-local.example.test", name: "Other local installation")
    secondLocal.managedLocal = try! ManagedLocalInstallation(root: "/example/second-installation", home: "/example/second-data", origin: secondLocal.address)
    let ambiguous = mountSettings(SettingsContent(defaults: preferences, recoveryPath: nil, artwork: { _, _, _ in nil }, preferenceChanged: { _ in },
        repairLocal: { _ in preconditionFailure("An ambiguous local installation must not be guessed") }, connect: { _, _, _ in }))
    ambiguous.updateServices([office, localRecord, secondLocal], preferredID: office.id, statuses: [:])
    ambiguous.setContext(office); ambiguous.showSection(.updates)
    let ambiguousTabs = ambiguous.window!.contentView!.subviews.compactMap { $0 as? NSTabView }.first!
    let ambiguousRepair = ambiguousTabs.tabViewItems[6].view!.subviews.compactMap { $0 as? NSButton }.first { $0.title == "Repair Amplifier…" }!
    precondition(!ambiguousRepair.isEnabled)
    NSApp.sendAction(ambiguousRepair.action!, to: ambiguousRepair.target, from: ambiguousRepair)
    ambiguous.close()
    print("PASS: same-window native content, six offline groups, read-only mounted groups, service controls and ambiguous-owner refusal")
    print("PASS: six shapes, exposed color swatches and glass choices, combined work/attention, hidden/offline animation suspension")
    print("PASS: avatar and preferences apply immediately; editing connection fields does not connect")
    window.orderOut(nil)

    // Optional visual review: render actual controls with the approved atlas art.
    // This harness never loads credentials, connects to a host, or reads the desktop.
    if CommandLine.arguments.count == 3 {
        let atlasURL = URL(fileURLWithPath: CommandLine.arguments[1])
        let destination = URL(fileURLWithPath: CommandLine.arguments[2])
        let source = NSImage(contentsOf: atlasURL)!.cgImage(forProposedRect: nil, context: nil, hints: nil)!
        let frame = source.cropping(to: CGRect(x: 0, y: 0, width: 192, height: 208))!
        for dark in [false, true] {
            let canvas = NSView(frame: NSRect(x: 0, y: 0, width: 1000, height: 330))
            canvas.wantsLayer = true
            canvas.layer?.backgroundColor = (dark ? NSColor(calibratedWhite: 0.12, alpha: 1) : NSColor(calibratedWhite: 0.95, alpha: 1)).cgColor
            canvas.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let preview = TempoPanel(contentRect: canvas.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
            preview.setFrameOrigin(NSPoint(x: -10000, y: -10000))
            preview.contentView = canvas
            for (index, label) in ["At rest", "Unread at rest", "Quick controls", "New activity"].enumerated() {
                let image = NSImageView(); image.image = NSImage(cgImage: frame, size: NSSize(width: 192, height: 208))
                let controls = TempoSurface(artwork: image)
                controls.handle.setTheme("relay", palette: "blue")
                controls.frame.origin = NSPoint(x: 50 + index * 245, y: 70)
                canvas.addSubview(controls)
                if index > 1 { controls.handle.performClick(nil) }
                if index == 1 || index == 3 { controls.updateStatus(connected: true, working: 0, unread: 3, detail: "3 updates") }
                let title = NSTextField(labelWithString: label)
                title.font = .systemFont(ofSize: 15, weight: .medium)
                title.frame = NSRect(x: 35 + index * 245, y: 28, width: 190, height: 24)
                title.alignment = .center; canvas.addSubview(title)
            }
            preview.orderFrontRegardless()
            canvas.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
            let rep = canvas.bitmapImageRepForCachingDisplay(in: canvas.bounds)!
            canvas.cacheDisplay(in: canvas.bounds, to: rep)
            try! rep.representation(using: .png, properties: [:])!.write(to: destination.appendingPathComponent(dark ? "tempo-controls-dark.png" : "tempo-controls-light.png"))
            preview.orderOut(nil)
            let styledSettings = mountSettings(SettingsContent(defaults: preferences, recoveryPath: nil, artwork: { name, palette, finish in
                let url = atlasURL.deletingLastPathComponent().appendingPathComponent(AvatarAppearance.resourceName(name, finish: finish) + ".png")
                guard let atlas = NSImage(contentsOf: url)?.cgImage(forProposedRect: nil, context: nil, hints: nil),
                      let image = Optional(AvatarAppearance.thumbnail(atlas, palette: palette, shape: name)) else { return nil }
                return image
            }, preferenceChanged: { _ in }, connect: { _, _, _ in }))
            styledSettings.updateServices(catalog.services, preferredID: catalog.preferredID, statuses: [office.id: "Ready", lab.id: "Unavailable"])
            styledSettings.showConnection()
            let styledComposer = TempoComposer(chats: [("chat-1", "Planning a trip")], anchor: window.frame)
            for (name, sample) in [("settings", styledSettings.window!), ("composer", styledComposer.window!)] {
                sample.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                sample.setFrameOrigin(NSPoint(x: -10000, y: -10000)); sample.orderFrontRegardless()
                let content = sample.contentView!
                if name == "settings" {
                    sample.backgroundColor = .windowBackgroundColor
                }
                content.layoutSubtreeIfNeeded()
                RunLoop.current.run(until: Date().addingTimeInterval(0.1))
                let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds)!
                content.cacheDisplay(in: content.bounds, to: bitmap)
                try! bitmap.representation(using: .png, properties: [:])!.write(to: destination.appendingPathComponent("tempo-" + name + (dark ? "-dark.png" : "-light.png")))
                sample.orderOut(nil)
            }
        }
    }
}
