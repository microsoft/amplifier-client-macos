import AppKit
import WebKit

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
    @MainActor func act(_ content: SettingsContent, _ name: String, _ values: [String: Any] = [:]) throws {
        var args = values; args["revision"] = content.read()["revision"]!
        try content.perform(name, args: args)
    }
    @MainActor func local(_ content: SettingsContent) -> [String: Any] { content.read()["localService"] as! [String: Any] }
    @MainActor func pref(_ content: SettingsContent) -> [String: Any] { content.read()["preferences"] as! [String: Any] }
    @MainActor func refused(_ action: () throws -> Void) {
        do { try action(); preconditionFailure("The unavailable Settings action was admitted") }
        catch { }
    }
    @MainActor func waitUntil(_ message: String, timeout: TimeInterval = 3, condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        precondition(condition(), message)
    }
    @MainActor func finishSheet(_ content: SettingsContent, answer: NSApplication.ModalResponse) {
        let sheet = content.window!.attachedSheet!
        content.window!.endSheet(sheet, returnCode: answer)
        waitUntil("Sheet did not dismiss") { content.window!.attachedSheet == nil }
    }
    var changes: [String] = []; var connections = 0; var connectionActions: [ConnectionAction] = []
    var service = try! RegisteredService(address: "http://127.0.0.1:8941", name: "Office")
    var settings: SettingsContent!
    settings = mountSettings(SettingsContent(defaults: preferences, recoveryPath: nil,
        preferenceChanged: { changes.append($0) },
        connectionAction: { action, id in
            precondition(id == service.id, "Actions capture the saved service")
            connectionActions.append(action); service.paused = action != .resume
            settings.updateServices([service], preferredID: service.id, statuses: [service.id: "Ready"])
        }, connect: { _, _, _ in connections += 1 }))
    var settingsPublications = 0
    settings.changed = { settingsPublications += 1 }
    settings.updateServices([service], preferredID: service.id, statuses: [service.id: "Ready"])
    let initialPublications = settingsPublications
    settings.updateServices([service], preferredID: service.id, statuses: [service.id: "Ready"])
    precondition(settingsPublications == initialPublications,
                 "Unchanged status observations do not render Settings again")
    let beforePresentationRevision = settings.read()["revision"] as! Int
    settings.present(section: .general, service: nil, nativeOnly: true)
    precondition(settingsPublications == initialPublications + 1
                 && settings.read()["revision"] as! Int == beforePresentationRevision,
                 "Opening a preloaded page publishes the unchanged state without invalidating it")
    let beforeStatusRevision = settings.read()["revision"] as! Int
    settings.updateServices([service], preferredID: service.id, statuses: [service.id: "Checking"])
    precondition(settingsPublications == initialPublications + 2,
                 "A changed service status publishes once")
    precondition(settings.read()["revision"] as! Int == beforeStatusRevision,
                 "Background service status polls must not invalidate Settings clicks")
    settings.updateServices([service], preferredID: service.id, statuses: [service.id: "Ready"])
    precondition(settings.window!.level == .normal && settings.window!.toolbar == nil)
    precondition(!settings.window!.styleMask.contains(.fullSizeContentView))
    precondition(settings.view is WKWebView, "Settings has one shared-client surface")
    let unchangedRevision = settings.read()["revision"] as! Int
    precondition(settings.read()["revision"] as! Int == unchangedRevision, "A read does not invalidate the current page")
    try! act(settings, "preference", ["key": "tempoShape", "value": "relay"])
    precondition(preferences.string(forKey: "shape") == "relay" && changes == ["shape"] && connections == 0)
    try! act(settings, "preference", ["key": "tempoOngoingWork", "value": true])
    try! act(settings, "preference", ["key": "tempoGroupByComputer", "value": true])
    let beforePreferencePublications = settingsPublications
    try! act(settings, "preference", ["key": "tempoComputerHeadings", "value": false])
    precondition(settingsPublications == beforePreferencePublications + 1,
                 "A changed native preference publishes once")
    try! act(settings, "preference", ["key": "tempoGroupByComputer", "value": false])
    precondition(preferences.bool(forKey: "workBubbles") && !preferences.bool(forKey: "showNoticeServiceHeadings"),
                 "Changing grouping preserves its separate heading preference")
    for mode in NoticeVisibility.allCases {
        try! act(settings, "preference", ["key": "tempoNoticeVisibility", "value": mode.rawValue])
        precondition(preferences.string(forKey: "noticeVisibility") == mode.rawValue)
    }
    preferences.set("hidden", forKey: "noticeVisibility"); settings.updateNoticeVisibility()
    precondition(pref(settings)["tempoNoticeVisibility"] as? String == "hidden")
    try! act(settings, "preference", ["key": "tempoPalette", "value": "cyan-amber"])
    try! act(settings, "preference", ["key": "tempoFinish", "value": "dark"])
    precondition(preferences.string(forKey: "palette") == "cyan-amber" && preferences.string(forKey: "finish") == "dark")
    refused { try settings.perform("preference", args: ["revision": unchangedRevision, "key": "tempoEnabled", "value": false]) }
    precondition(!preferences.bool(forKey: "hideTempo"), "An older page cannot overwrite a changed choice")
    let revBeforePoll = settings.read()["revision"] as! Int
    settings.updateServices([service], preferredID: service.id, statuses: [service.id: "2 working"])
    try! settings.perform("preference", args: ["revision": revBeforePoll, "key": "tempoEnabled", "value": false])
    precondition(preferences.bool(forKey: "hideTempo"), "Show Tempo succeeds after a background status poll")
    try! act(settings, "preference", ["key": "tempoEnabled", "value": true])
    settings.updateServices([service], preferredID: service.id, statuses: [service.id: "Ready"])
    try! act(settings, "connection-disconnect", ["id": service.id])
    waitUntil("Pause action did not complete") { connectionActions == [.pause] && service.paused && !settings.hasPendingConnectionOperation }
    try! act(settings, "connection-disconnect", ["id": service.id])
    waitUntil("Resume action did not complete") { connectionActions == [.pause, .resume] && !service.paused && !settings.hasPendingConnectionOperation }
    precondition(connectionActions == [.pause, .resume] && !service.paused && connections == 0)

    var catalog = ServiceRegistry()
    let office = try! catalog.register(address: "https://office.example", name: "Office", reapproved: false)
    let lab = try! catalog.register(address: "http://localhost:8941", name: "Local", reapproved: false)
    var localRecord = lab
    localRecord.managedLocal = try! ManagedLocalInstallation(root: "/example/installed", home: "/example/data", origin: lab.address)
    catalog.replace(localRecord); catalog.preferredID = lab.id
    var managed: SettingsContent!
    var changedIDs: [String] = [], repairIDs: [String] = [], resetIDs: [String] = [], removalIDs: [String] = []
    var opened: [(String, String)] = []
    @MainActor func refreshServices() { managed.updateServices(catalog.services, preferredID: catalog.preferredID,
        statuses: [office.id: "Ready", lab.id: "Unavailable"]) }
    managed = mountSettings(SettingsContent(defaults: preferences, recoveryPath: nil, preferenceChanged: { _ in },
        connectionAction: { action, id in
            changedIDs.append(id)
            var record = catalog.services.first { $0.id == id }!; record.paused = action == .pause
            catalog.replace(record); refreshServices()
        }, selectService: { id in catalog.preferredID = id; refreshServices() },
        renameService: { id, name in
            var record = catalog.services.first { $0.id == id }!; record.name = name; catalog.replace(record); refreshServices()
        }, openWorkspace: { address, name in opened.append((address, name)) },
        repairLocal: { repairIDs.append($0) }, resetLocal: { resetIDs.append($0) }, removeLocal: { removalIDs.append($0) },
        connect: { _, _, _ in preconditionFailure("Navigation never approves a connection") }))
    refreshServices(); managed.showWindow(nil)
    managed.present(section: .computers, service: office, nativeOnly: false)
    precondition(catalog.preferredID == lab.id && local(managed)["canRepair"] as? Bool == false,
                 "Viewing a remote computer neither retargets the default nor authorizes local maintenance")
    refused { try act(managed, "repair") }
    try! act(managed, "connection-default", ["id": office.id])
    try! act(managed, "connection-disconnect", ["id": office.id])
    waitUntil("Managed pause did not complete") { catalog.services[0].paused && !managed.hasPendingConnectionOperation }
    precondition(catalog.preferredID == office.id && changedIDs == [office.id] && catalog.services[0].paused && !catalog.services[1].paused)
    managed.present(section: .updates, service: localRecord, nativeOnly: true)
    try! act(managed, "repair"); try! act(managed, "reset"); try! act(managed, "remove-host")
    precondition(repairIDs == [lab.id] && resetIDs == [lab.id] && removalIDs == [lab.id])
    managed.updateServices(catalog.services, preferredID: catalog.preferredID, statuses: [:], catalogError: "Saved computers are unreadable")
    try! act(managed, "preference", ["key": "tempoEnabled", "value": false])
    precondition(preferences.bool(forKey: "hideTempo"), "A broken computer list does not block an app-only preference")
    let unavailableRevision = managed.read()["revision"] as! Int
    precondition(managed.read()["revision"] as! Int == unavailableRevision)
    refused { try act(managed, "repair") }; refreshServices()
    precondition(local(managed)["canRepair"] as? Bool == true)

    try! act(managed, "connection-add")
    precondition(!managed.readyForAppRestart && managed.window!.attachedSheet != nil,
                 "An unfinished native address sheet stays in this app process")
    refreshServices()
    precondition(managed.window!.attachedSheet != nil && opened.isEmpty && catalog.services.count == 2,
                 "A status refresh neither dismisses an unfinished address nor grants access")
    finishSheet(managed, answer: .alertSecondButtonReturn)
    precondition(managed.readyForAppRestart && opened.isEmpty && catalog.preferredID == office.id)
    try! act(managed, "connection-open", ["id": lab.id])
    precondition(opened.count == 1 && opened[0].0 == lab.address && catalog.preferredID == office.id)
    managed.close()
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
    let reopened = mountSettings(SettingsContent(defaults: preferences, recoveryPath: nil, preferenceChanged: {_ in}, connect: {_,_,_ in}))
    precondition(pref(reopened)["tempoPalette"] as? String == "cyan-amber", "Reopening reads the existing preference owner")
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
    var appChecks = 0, silentChecks = 0, desktopInstalls = 0, amplifierUpdates = 0; var automaticChanges: [Bool] = []
    var silentReady = true, desktopAvailable = false
    var maintenanceSummary = "You're up to date"
    let unifiedSettings = mountSettings(SettingsContent(defaults: preferences, recoveryPath: nil,
        preferenceChanged: { _ in }, localServiceAction: { serviceActions.append($0) }, checkDesktopUpdate: { desktopInstalls += 1 },
        checkDesktopUpdateSilently: { silentChecks += 1 }, checkAmplifierUpdate: {
            appChecks += 1; maintenanceSummary = "Checking Amplifier updates…"
        },
        desktopUpdateState: { (true, silentReady, desktopAvailable, false, "Desktop app is current") }, automaticDesktopUpdates: { automaticChanges.append($0) },
        updateAmplifier: { amplifierUpdates += 1; maintenanceSummary = "Starting Amplifier update…" },
        maintenanceState: { (maintenanceSummary, true) },
        connect: { _, _, _ in preconditionFailure("Settings navigation must not connect or grant access") }))
    unifiedSettings.updateServices(catalog.services, preferredID: lab.id, statuses: [:])
    unifiedSettings.setContext(localRecord); unifiedSettings.showWindow(nil)
    let openSettingsWindow = unifiedSettings.window!
    unifiedSettings.updateLocalService("This Mac: checking service…", actions: [], hostAvailable: false)
    precondition(local(unifiedSettings)["state"] as? String == "unknown" && serviceActions.isEmpty)
    refused { try act(unifiedSettings, "service-start") }
    unifiedSettings.updateLocalService("This Mac: running", actions: ["stop", "restart"], hostAvailable: true)
    precondition(local(unifiedSettings)["canStop"] as? Bool == true && local(unifiedSettings)["canStart"] as? Bool == false)
    precondition(unifiedSettings.window === openSettingsWindow && openSettingsWindow.isVisible && serviceActions.isEmpty,
                 "A status observation never reopens the window or sends a command")
    unifiedSettings.updateLocalService("This Mac: stopped", actions: ["start"], hostAvailable: false)
    try! act(unifiedSettings, "service-start"); refused { try act(unifiedSettings, "service-stop") }
    precondition(serviceActions == ["start"])
    let beforePresentation = preferences.dictionaryRepresentation() as NSDictionary
    for group in WorkspaceSettingsSection.allCases { unifiedSettings.present(section: group, service: office, nativeOnly: false) }
    precondition(beforePresentation.isEqual(to: preferences.dictionaryRepresentation()),
                 "Online Settings navigation never writes native preferences")
    refused { try act(unifiedSettings, "service-start") }
    unifiedSettings.present(section: .general, service: nil, nativeOnly: true)
    precondition(beforePresentation.isEqual(to: preferences.dictionaryRepresentation()))
    let checkingSnapshot = try! unifiedSettings.perform("update-check", args: ["revision": unifiedSettings.read()["revision"]!])
    precondition((checkingSnapshot["updates"] as! [String: Any])["summary"] as? String == "Checking Amplifier updates…",
                 "The synchronous Check reply must expose progress without waiting for maintenance completion")
    let startingSnapshot = try! unifiedSettings.perform("update-install", args: ["revision": unifiedSettings.read()["revision"]!])
    precondition((startingSnapshot["updates"] as! [String: Any])["summary"] as? String == "Starting Amplifier update…")
    try! act(unifiedSettings, "update-automatic", ["value": true])
    precondition(appChecks == 1 && amplifierUpdates == 1 && automaticChanges == [true])
    precondition((unifiedSettings.read()["updates"] as! [String: Any])["canCheckSilently"] as? Bool == true)
    let staleUpdateRevision = unifiedSettings.read()["revision"]!
    silentReady = false
    refused { try unifiedSettings.perform("update-check-silent", args: ["revision": staleUpdateRevision]) }
    refused { try act(unifiedSettings, "update-check-silent") }
    precondition(silentChecks == 0)
    silentReady = true
    try! act(unifiedSettings, "update-check-silent")
    precondition(silentChecks == 1 && appChecks == 1 && amplifierUpdates == 1,
                 "A silent desktop probe must not submit service maintenance or install")
    unifiedSettings.setContext(office)
    try! act(unifiedSettings, "update-check")
    precondition(silentChecks == 2 && desktopInstalls == 0,
                 "Desktop-only checks must be silent too")
    refused { try act(unifiedSettings, "update-install") }
    desktopAvailable = true
    try! act(unifiedSettings, "update-install")
    precondition(desktopInstalls == 1 && amplifierUpdates == 1,
                 "Only explicit desktop installation uses interactive Sparkle from a remote workspace")
    let unsupportedUpdates = settings.read()["updates"] as! [String: Any]
    precondition(unsupportedUpdates["canCheckSilently"] as? Bool == false)
    refused { try act(settings, "update-check-silent") }
    unifiedSettings.close()
    var secondLocal = try! RegisteredService(address: "https://second-local.example.test", name: "Other local installation")
    secondLocal.managedLocal = try! ManagedLocalInstallation(root: "/example/second-installation", home: "/example/second-data", origin: secondLocal.address)
    let ambiguous = mountSettings(SettingsContent(defaults: preferences, recoveryPath: nil, preferenceChanged: { _ in },
        repairLocal: { _ in preconditionFailure("An ambiguous local installation must not be guessed") }, connect: { _, _, _ in }))
    ambiguous.updateServices([office, localRecord, secondLocal], preferredID: office.id, statuses: [:])
    precondition(local(ambiguous)["canRepair"] as? Bool == false)
    refused { try act(ambiguous, "repair") }; ambiguous.close()

    // Async Settings Keychain operations: hold injected save/read/remove pending off MainActor
    // and prove the main RunLoop and Settings preferences stay responsive across all 4 flows.
    final class SurfaceKeychainGate: @unchecked Sendable {
        private let lock = NSLock()
        private var enteredFlag = false
        private let releaseSemaphore = DispatchSemaphore(value: 0)
        private var released = false
        var entered: Bool { lock.lock(); defer { lock.unlock() }; return enteredFlag }
        func enterAndBlock() {
            lock.lock(); enteredFlag = true; lock.unlock()
            releaseSemaphore.wait()
        }
        func release() {
            lock.lock(); guard !released else { lock.unlock(); return }; released = true; lock.unlock()
            releaseSemaphore.signal()
        }
    }
    final class SurfaceBlockingStore: CredentialStore, @unchecked Sendable {
        enum Op { case read, save, remove }
        private let lock = NSLock()
        private var tokens: [String: String] = [:]
        private var plans: [Op: [(SurfaceKeychainGate?, Error?)]] = [:]
        private var mainThreadViolation = false
        func seed(_ token: String, for account: String) { lock.lock(); tokens[account] = token; lock.unlock() }
        func storedValue(for account: String) -> String? { lock.lock(); defer { lock.unlock() }; return tokens[account] }
        func enqueue(_ op: Op, gate: SurfaceKeychainGate? = nil, error: Error? = nil) {
            lock.lock(); plans[op, default: []].append((gate, error)); lock.unlock()
        }
        func hadMainThreadViolation() -> Bool { lock.lock(); defer { lock.unlock() }; return mainThreadViolation }
        private func take(_ op: Op) -> (SurfaceKeychainGate?, Error?)? {
            lock.lock(); defer { lock.unlock() }
            if Thread.isMainThread { mainThreadViolation = true }
            guard var list = plans[op], !list.isEmpty else { return nil }
            let item = list.removeFirst(); plans[op] = list; return item
        }
        func read(_ account: String) throws -> String? {
            let plan = take(.read); plan?.0?.enterAndBlock()
            if let error = plan?.1 { throw error }
            lock.lock(); defer { lock.unlock() }; return tokens[account]
        }
        func save(_ token: String, for account: String) throws {
            let plan = take(.save); plan?.0?.enterAndBlock()
            if let error = plan?.1 { throw error }
            lock.lock(); tokens[account] = token; lock.unlock()
        }
        func remove(for account: String) throws {
            let plan = take(.remove); plan?.0?.enterAndBlock()
            if let error = plan?.1 { throw error }
            lock.lock(); tokens.removeValue(forKey: account); lock.unlock()
        }
    }
    let asyncStore = SurfaceBlockingStore()
    var asyncRegistry = ServiceRegistry()
    let asyncOffice = try! asyncRegistry.registerWorkspace(address: "https://async-office.example", name: "Async Office")
    let asyncLab = try! asyncRegistry.registerWorkspace(address: "https://async-lab.example", name: "Async Lab")
    var asyncConnections: Set<String> = [asyncOffice.id, asyncLab.id]
    var asyncConnectedIDs: [String] = []
    var asyncResumedIDs: [String] = []
    var asyncForgottenIDs: [String] = []
    var asyncInFlight = Set<String>()
    var asyncRollbackFailureCount = 0
    var asyncSettings: SettingsContent!
    @MainActor func syncAsyncSettings() {
        asyncSettings.updateServices(asyncRegistry.services, preferredID: asyncRegistry.preferredID, statuses: [:])
    }
    let asyncCoordinator = ConnectionCredentialCoordinator(
        store: asyncStore,
        hooks: .init(
            isReady: { (true, true, false) },
            currentRegistry: { asyncRegistry },
            hasConnection: { asyncConnections.contains($0) },
            requireIdle: { address in
                guard !asyncInFlight.contains(address) else {
                    throw NSError(domain: "Tempo", code: 3, userInfo: [NSLocalizedDescriptionKey: "Wait for this service's current message delivery to finish."])
                }
            },
            saveRegistry: { next in asyncRegistry = next; syncAsyncSettings() },
            applyConnected: { record in asyncConnections.insert(record.id); asyncConnectedIDs.append(record.id) },
            applyPaused: { _ in },
            applyResumed: { record in asyncResumedIDs.append(record.id) },
            applyForgotten: { id in asyncConnections.remove(id); asyncForgottenIDs.append(id) },
            reportRollbackFailure: { _, error in
                asyncRollbackFailureCount += 1
                asyncSettings.reportCredentialRollbackFailure(error)
            }
        )
    )
    @MainActor func waitUntilAccountSettled(_ account: String) {
        var settled = false
        Task { @MainActor in
            await asyncCoordinator.waitUntilSettled(for: account)
            settled = true
        }
        waitUntil("Account \(account) Keychain work did not settle") { settled }
    }
    asyncSettings = mountSettings(SettingsContent(
        defaults: preferences, recoveryPath: nil, preferenceChanged: { _ in },
        connectionAction: { action, id in try await asyncCoordinator.perform(action, id: id) },
        pair: { _, showCode in showCode("1234"); return "paired-synthetic-token" },
        connect: { address, token, name in try await asyncCoordinator.connect(address: address, token: token, name: name) }
    ))
    syncAsyncSettings()
    asyncSettings.showWindow(nil)

    // 1. Manual Connect ("Use token"): blocks in Keychain save while MainActor & preferences remain responsive, then cancels and rolls back cleanly.
    let manualCancelGate = SurfaceKeychainGate()
    defer { manualCancelGate.release() }
    asyncStore.enqueue(.save, gate: manualCancelGate)
    try! act(asyncSettings, "connection-tempo", ["id": asyncOffice.id])
    let manualSheet = asyncSettings.window!.attachedSheet!
    func findSecureField(in view: NSView?) -> NSSecureTextField? {
        guard let view else { return nil }
        if let field = view as? NSSecureTextField { return field }
        for sub in view.subviews { if let found = findSecureField(in: sub) { return found } }
        return nil
    }
    findSecureField(in: manualSheet.contentView)!.stringValue = "manual-synthetic-token"
    finishSheet(asyncSettings, answer: .alertSecondButtonReturn)
    waitUntil("Manual Connect should enter off-main Keychain save") { manualCancelGate.entered }
    precondition(asyncSettings.hasPendingConnectionOperation && !asyncSettings.readyForAppRestart)
    precondition(asyncSettings.read()["pairingConnectionId"] as? String == asyncOffice.id)
    // Main RunLoop and app-only preferences remain responsive while Keychain save is blocked.
    try! act(asyncSettings, "preference", ["key": "tempoFinish", "value": "clear"])
    precondition(preferences.string(forKey: "finish") == "clear", "Preferences stay responsive while Keychain is pending")
    // Cancel pending manual connect via connection-tempo on the active pairingConnectionId.
    try! act(asyncSettings, "connection-tempo", ["id": asyncOffice.id])
    waitUntil("Cancelled manual connect should clear busy state immediately") { !asyncSettings.hasPendingConnectionOperation }
    manualCancelGate.release()
    waitUntilAccountSettled(asyncOffice.address)
    precondition(asyncConnectedIDs.isEmpty && (asyncSettings.read()["notice"] as? String)?.contains("cancelled") == true)
    precondition(asyncStore.storedValue(for: asyncOffice.address) == nil,
                 "Cancelled manual Connect on empty account must roll back persistent Keychain to nil")

    // 2. Browser-pairing completion: pair completes -> blocks in Keychain readback -> denial restores prior token -> retry succeeds.
    asyncStore.seed("prior-office-token", for: asyncOffice.address)
    let pairDenyGate = SurfaceKeychainGate()
    defer { pairDenyGate.release() }
    asyncStore.enqueue(.read) // snapshot prior-office-token
    asyncStore.enqueue(.save)
    asyncStore.enqueue(.read, gate: pairDenyGate, error: NSError(domain: "SyntheticKeychain", code: -25293, userInfo: [NSLocalizedDescriptionKey: "Keychain access denied."]))
    try! act(asyncSettings, "connection-tempo", ["id": asyncOffice.id])
    finishSheet(asyncSettings, answer: .alertFirstButtonReturn)
    waitUntil("Browser pairing completion should enter off-main Keychain read") { pairDenyGate.entered }
    precondition(asyncSettings.hasPendingConnectionOperation && asyncConnectedIDs.isEmpty)
    try! act(asyncSettings, "preference", ["key": "tempoFinish", "value": "dark"])
    precondition(preferences.string(forKey: "finish") == "dark")
    pairDenyGate.release()
    waitUntil("Denied pairing Keychain read should finish and report error") { !asyncSettings.hasPendingConnectionOperation }
    waitUntilAccountSettled(asyncOffice.address)
    precondition(asyncConnectedIDs.isEmpty && (asyncSettings.read()["notice"] as? String) == "Keychain access denied.")
    precondition(asyncStore.storedValue(for: asyncOffice.address) == "prior-office-token",
                 "Denied browser-pairing readback must restore prior persistent Keychain credential")

    let pairAllowGate = SurfaceKeychainGate()
    defer { pairAllowGate.release() }
    asyncStore.enqueue(.read) // snapshot prior-office-token
    asyncStore.enqueue(.save)
    asyncStore.enqueue(.read, gate: pairAllowGate)
    try! act(asyncSettings, "connection-tempo", ["id": asyncOffice.id])
    finishSheet(asyncSettings, answer: .alertFirstButtonReturn)
    waitUntil("Approved browser pairing should enter off-main Keychain read") { pairAllowGate.entered }
    pairAllowGate.release()
    waitUntil("Approved browser pairing should complete") { !asyncSettings.hasPendingConnectionOperation && asyncConnectedIDs == [asyncOffice.id] }
    precondition((asyncSettings.read()["notice"] as? String) == "Tempo connected.")
    precondition(asyncStore.storedValue(for: asyncOffice.address) == "paired-synthetic-token")

    // 3. Resume: pause first, then Resume blocks in Keychain read; changed in-flight delivery constraint rejects; next Resume succeeds.
    try! act(asyncSettings, "connection-disconnect", ["id": asyncOffice.id])
    waitUntil("Pause before Resume check did not complete") { !asyncSettings.hasPendingConnectionOperation && asyncRegistry.service(address: asyncOffice.address)?.paused == true }
    let resumeDeliveryGate = SurfaceKeychainGate()
    defer { resumeDeliveryGate.release() }
    asyncStore.enqueue(.read, gate: resumeDeliveryGate)
    try! act(asyncSettings, "connection-disconnect", ["id": asyncOffice.id])
    waitUntil("Resume should enter off-main Keychain read") { resumeDeliveryGate.entered }
    precondition(asyncSettings.hasPendingConnectionOperation && asyncRegistry.service(address: asyncOffice.address)?.paused == true)
    asyncInFlight.insert(asyncOffice.address)
    resumeDeliveryGate.release()
    waitUntil("Resume with in-flight delivery should reject and keep paused") { !asyncSettings.hasPendingConnectionOperation }
    precondition(asyncRegistry.service(address: asyncOffice.address)?.paused == true && asyncResumedIDs.isEmpty)
    asyncInFlight.removeAll()

    let resumeAllowGate = SurfaceKeychainGate()
    defer { resumeAllowGate.release() }
    asyncStore.enqueue(.read, gate: resumeAllowGate)
    try! act(asyncSettings, "connection-disconnect", ["id": asyncOffice.id])
    waitUntil("Second Resume should enter off-main Keychain read") { resumeAllowGate.entered }
    resumeAllowGate.release()
    waitUntil("Second Resume should unpause") { !asyncSettings.hasPendingConnectionOperation && asyncRegistry.service(address: asyncOffice.address)?.paused == false }
    precondition(asyncResumedIDs == [asyncOffice.id])

    // 4. Confirmed Forget: denial & post-await delivery refusal preserve service + Keychain credential; confirmed allow forgets cleanly.
    let forgetDenyGate = SurfaceKeychainGate()
    defer { forgetDenyGate.release() }
    asyncStore.enqueue(.remove, gate: forgetDenyGate, error: NSError(domain: "SyntheticKeychain", code: -25293, userInfo: [NSLocalizedDescriptionKey: "Keychain remove denied."]))
    try! act(asyncSettings, "connection-forget", ["id": asyncOffice.id])
    finishSheet(asyncSettings, answer: .alertSecondButtonReturn)
    waitUntil("Confirmed Forget should enter off-main Keychain remove") { forgetDenyGate.entered }
    precondition(asyncSettings.hasPendingConnectionOperation && asyncRegistry.service(address: asyncOffice.address) != nil)
    forgetDenyGate.release()
    waitUntil("Denied Forget should finish and keep service") { !asyncSettings.hasPendingConnectionOperation }
    waitUntilAccountSettled(asyncOffice.address)
    precondition(asyncRegistry.service(address: asyncOffice.address) != nil && asyncForgottenIDs.isEmpty)
    precondition(asyncStore.storedValue(for: asyncOffice.address) == "paired-synthetic-token")

    let forgetDeliveryGate = SurfaceKeychainGate()
    defer { forgetDeliveryGate.release() }
    asyncStore.enqueue(.remove, gate: forgetDeliveryGate)
    try! act(asyncSettings, "connection-forget", ["id": asyncOffice.id])
    finishSheet(asyncSettings, answer: .alertSecondButtonReturn)
    waitUntil("Delivery-refused Forget should enter off-main Keychain remove") { forgetDeliveryGate.entered }
    asyncInFlight.insert(asyncOffice.address)
    forgetDeliveryGate.release()
    waitUntil("Delivery-refused Forget should finish and preserve service") { !asyncSettings.hasPendingConnectionOperation }
    waitUntilAccountSettled(asyncOffice.address)
    precondition(asyncRegistry.service(address: asyncOffice.address) != nil && asyncForgottenIDs.isEmpty)
    precondition(asyncStore.storedValue(for: asyncOffice.address) == "paired-synthetic-token",
                 "Post-await delivery-refused Forget must roll back and preserve persistent Keychain credential")
    asyncInFlight.removeAll()

    let forgetAllowGate = SurfaceKeychainGate()
    defer { forgetAllowGate.release() }
    asyncStore.enqueue(.remove, gate: forgetAllowGate)
    try! act(asyncSettings, "connection-forget", ["id": asyncOffice.id])
    finishSheet(asyncSettings, answer: .alertSecondButtonReturn)
    waitUntil("Confirmed Forget allow should enter off-main Keychain remove") { forgetAllowGate.entered }
    forgetAllowGate.release()
    waitUntil("Confirmed Forget allow should remove service") { !asyncSettings.hasPendingConnectionOperation && asyncRegistry.service(address: asyncOffice.address) == nil }
    waitUntilAccountSettled(asyncOffice.address)
    precondition(asyncForgottenIDs == [asyncOffice.id] && (asyncSettings.read()["notice"] as? String) == "Computer forgotten. Chats are kept.")
    precondition(asyncStore.storedValue(for: asyncOffice.address) == nil)

    // 5. Superseded late completion & same-account supersession through SettingsContent + coordinator.
    let supersededGate = SurfaceKeychainGate()
    defer { supersededGate.release() }
    asyncStore.enqueue(.save, gate: supersededGate)
    try! act(asyncSettings, "connection-tempo", ["id": asyncLab.id])
    finishSheet(asyncSettings, answer: .alertFirstButtonReturn)
    waitUntil("Superseded Lab Connect should enter off-main Keychain save") { supersededGate.entered }
    asyncCoordinator.cancelPending()
    waitUntil("Superseded Lab Connect should exit immediately") { !asyncSettings.hasPendingConnectionOperation }
    supersededGate.release()
    waitUntilAccountSettled(asyncLab.address)
    precondition(asyncConnectedIDs == [asyncOffice.id], "Superseded late completion must never connect Lab")
    precondition(asyncStore.storedValue(for: asyncLab.address) == nil,
                 "Superseded Lab Connect on empty account must roll back Keychain to nil")

    // 6. Same-account supersession: Connect Lab A blocked -> Connect Lab B supersedes A -> A cancels while blocked -> A releases late -> B's token wins.
    let sameAccountGateA = SurfaceKeychainGate()
    defer { sameAccountGateA.release() }
    asyncStore.enqueue(.save, gate: sameAccountGateA)
    var sameAccountACancelled = false
    var sameAccountBCommitted = false
    Task { @MainActor in
        do {
            try await asyncCoordinator.connect(address: asyncLab.address, token: "lab-token-a-stale", name: asyncLab.name)
        } catch is CancellationError {
            sameAccountACancelled = true
        } catch {}
    }
    waitUntil("Same-account Connect A should enter off-main Keychain save") { sameAccountGateA.entered }
    Task { @MainActor in
        try! await asyncCoordinator.connect(address: asyncLab.address, token: "lab-token-b-winner", name: asyncLab.name)
        sameAccountBCommitted = true
    }
    waitUntil("Same-account Connect A should cancel immediately when superseded by B") { sameAccountACancelled }
    sameAccountGateA.release()
    waitUntil("Same-account superseding Connect B should commit after A settles") { sameAccountBCommitted }
    waitUntilAccountSettled(asyncLab.address)
    precondition(asyncStore.storedValue(for: asyncLab.address) == "lab-token-b-winner",
                 "Same-account supersession must serialize Keychain mutations so B's credential is never clobbered")

    // 7. Rollback failure after cancelled Connect replaces "unchanged" notice with honest restore-failure notice.
    let rollbackFailGate = SurfaceKeychainGate()
    defer { rollbackFailGate.release() }
    asyncStore.enqueue(.save, gate: rollbackFailGate)
    asyncStore.enqueue(.save, error: NSError(domain: "SyntheticKeychain", code: -25293, userInfo: [NSLocalizedDescriptionKey: "Keychain locked on restore."]))
    try! act(asyncSettings, "connection-tempo", ["id": asyncLab.id])
    finishSheet(asyncSettings, answer: .alertFirstButtonReturn)
    waitUntil("Rollback-failure Connect should enter off-main Keychain save") { rollbackFailGate.entered }
    try! act(asyncSettings, "connection-tempo", ["id": asyncLab.id])
    waitUntil("Cancelled Connect should clear busy state immediately") { !asyncSettings.hasPendingConnectionOperation }
    let rollbackCountBefore7 = asyncRollbackFailureCount
    rollbackFailGate.release()
    waitUntilAccountSettled(asyncLab.address)
    waitUntil("Failed background rollback should notify Settings") { asyncRollbackFailureCount == rollbackCountBefore7 + 1 }
    precondition((asyncSettings.read()["notice"] as? String)?.contains("could not be restored") == true,
                 "Failed background rollback should replace unchanged notice")

    // 8. Late rollback failure from cancelled Connect A arriving while Connect B is active
    //    must be retained and surfaced when B finishes (success, error, or cancel), then cleared.
    let asyncSecond = try! asyncRegistry.registerWorkspace(address: "https://async-second.example", name: "Async Second")
    asyncConnections.insert(asyncSecond.id)
    syncAsyncSettings()

    // 8a. Connect B succeeds after A's late rollback failure arrives while B is active.
    asyncStore.seed("prior-lab-token", for: asyncLab.address)
    let overlapAGate1 = SurfaceKeychainGate()
    defer { overlapAGate1.release() }
    asyncStore.enqueue(.save, gate: overlapAGate1)
    try! act(asyncSettings, "connection-tempo", ["id": asyncLab.id])
    finishSheet(asyncSettings, answer: .alertFirstButtonReturn)
    waitUntil("Overlap A1 should enter off-main Keychain save") { overlapAGate1.entered }
    try! act(asyncSettings, "connection-tempo", ["id": asyncLab.id])
    waitUntil("Cancelled Overlap A1 should clear busy state immediately") { !asyncSettings.hasPendingConnectionOperation }

    let overlapBGate1 = SurfaceKeychainGate()
    defer { overlapBGate1.release() }
    asyncStore.enqueue(.save, gate: overlapBGate1)
    try! act(asyncSettings, "connection-tempo", ["id": asyncSecond.id])
    finishSheet(asyncSettings, answer: .alertFirstButtonReturn)
    waitUntil("Overlap B1 should enter off-main Keychain save") { overlapBGate1.entered }
    precondition(asyncSettings.hasPendingConnectionOperation)

    let rollbackCountBefore8a = asyncRollbackFailureCount
    asyncStore.enqueue(.save, error: NSError(domain: "SyntheticKeychain", code: -25293, userInfo: [NSLocalizedDescriptionKey: "Keychain locked on overlapping restore."]))
    overlapAGate1.release()
    waitUntilAccountSettled(asyncLab.address)
    waitUntil("Late rollback failure from A1 should notify Settings while B1 is active") { asyncRollbackFailureCount == rollbackCountBefore8a + 1 }
    precondition(asyncSettings.hasPendingConnectionOperation, "Connect B1 must still be active when A1's rollback failure arrives")

    overlapBGate1.release()
    waitUntil("Connect B1 should complete") { !asyncSettings.hasPendingConnectionOperation }
    waitUntilAccountSettled(asyncSecond.address)
    precondition(asyncConnectedIDs.contains(asyncSecond.id) && asyncStore.storedValue(for: asyncSecond.address) == "paired-synthetic-token")
    let overlapNotice1 = asyncSettings.read()["notice"] as? String ?? ""
    precondition(overlapNotice1.contains("could not be restored") && overlapNotice1.contains("Keychain locked on overlapping restore."),
                 "Finishing Connect B must surface A's retained rollback warning instead of erasing it with a success notice")

    // 8b. Connect B fails with its own error after A's late rollback failure arrives while B is active.
    asyncStore.seed("prior-lab-token", for: asyncLab.address)
    let overlapAGate2 = SurfaceKeychainGate()
    defer { overlapAGate2.release() }
    asyncStore.enqueue(.save, gate: overlapAGate2)
    try! act(asyncSettings, "connection-tempo", ["id": asyncLab.id])
    finishSheet(asyncSettings, answer: .alertFirstButtonReturn)
    waitUntil("Overlap A2 should enter off-main Keychain save") { overlapAGate2.entered }
    try! act(asyncSettings, "connection-tempo", ["id": asyncLab.id])
    waitUntil("Cancelled Overlap A2 should clear busy state immediately") { !asyncSettings.hasPendingConnectionOperation }

    let overlapBGate2 = SurfaceKeychainGate()
    defer { overlapBGate2.release() }
    asyncStore.enqueue(.save, gate: overlapBGate2, error: NSError(domain: "SyntheticKeychain", code: -25293, userInfo: [NSLocalizedDescriptionKey: "Keychain denied for B."]))
    try! act(asyncSettings, "connection-tempo", ["id": asyncSecond.id])
    finishSheet(asyncSettings, answer: .alertFirstButtonReturn)
    waitUntil("Overlap B2 should enter off-main Keychain save") { overlapBGate2.entered }
    precondition(asyncSettings.hasPendingConnectionOperation)

    let rollbackCountBefore8b = asyncRollbackFailureCount
    asyncStore.enqueue(.save, error: NSError(domain: "SyntheticKeychain", code: -25293, userInfo: [NSLocalizedDescriptionKey: "Keychain locked on second restore."]))
    overlapAGate2.release()
    waitUntilAccountSettled(asyncLab.address)
    waitUntil("Late rollback failure from A2 should notify Settings while B2 is active") { asyncRollbackFailureCount == rollbackCountBefore8b + 1 }
    precondition(asyncSettings.hasPendingConnectionOperation)

    overlapBGate2.release()
    waitUntil("Connect B2 should finish with error") { !asyncSettings.hasPendingConnectionOperation }
    waitUntilAccountSettled(asyncSecond.address)
    let overlapNotice2 = asyncSettings.read()["notice"] as? String ?? ""
    precondition(overlapNotice2.contains("Keychain denied for B.") && overlapNotice2.contains("Keychain locked on second restore."),
                 "Failing Connect B must preserve both its own error and A's retained rollback warning")

    // 8c. Connect B is cancelled after A's late rollback failure arrives while B is active.
    asyncStore.seed("prior-lab-token", for: asyncLab.address)
    let overlapAGate3 = SurfaceKeychainGate()
    defer { overlapAGate3.release() }
    asyncStore.enqueue(.save, gate: overlapAGate3)
    try! act(asyncSettings, "connection-tempo", ["id": asyncLab.id])
    finishSheet(asyncSettings, answer: .alertFirstButtonReturn)
    waitUntil("Overlap A3 should enter off-main Keychain save") { overlapAGate3.entered }
    try! act(asyncSettings, "connection-tempo", ["id": asyncLab.id])
    waitUntil("Cancelled Overlap A3 should clear busy state immediately") { !asyncSettings.hasPendingConnectionOperation }

    let overlapBGate3 = SurfaceKeychainGate()
    defer { overlapBGate3.release() }
    asyncStore.enqueue(.save, gate: overlapBGate3)
    try! act(asyncSettings, "connection-tempo", ["id": asyncSecond.id])
    finishSheet(asyncSettings, answer: .alertFirstButtonReturn)
    waitUntil("Overlap B3 should enter off-main Keychain save") { overlapBGate3.entered }
    precondition(asyncSettings.hasPendingConnectionOperation)

    let rollbackCountBefore8c = asyncRollbackFailureCount
    asyncStore.enqueue(.save, error: NSError(domain: "SyntheticKeychain", code: -25293, userInfo: [NSLocalizedDescriptionKey: "Keychain locked on third restore."]))
    overlapAGate3.release()
    waitUntilAccountSettled(asyncLab.address)
    waitUntil("Late rollback failure from A3 should notify Settings while B3 is active") { asyncRollbackFailureCount == rollbackCountBefore8c + 1 }
    precondition(asyncSettings.hasPendingConnectionOperation)

    try! act(asyncSettings, "connection-tempo", ["id": asyncSecond.id])
    waitUntil("Cancelled Connect B3 should clear busy state immediately") { !asyncSettings.hasPendingConnectionOperation }
    overlapBGate3.release()
    waitUntilAccountSettled(asyncSecond.address)
    let overlapNotice3 = asyncSettings.read()["notice"] as? String ?? ""
    precondition(overlapNotice3.contains("could not be restored") && overlapNotice3.contains("Keychain locked on third restore."),
                 "Cancelling Connect B must surface A's retained rollback warning instead of an unchanged notice")

    // 8d. Subsequent clean operation clears the previously surfaced rollback warning.
    try! act(asyncSettings, "connection-disconnect", ["id": asyncSecond.id])
    waitUntil("Pause after surfaced rollback warning should complete") { !asyncSettings.hasPendingConnectionOperation }
    precondition((asyncSettings.read()["notice"] as? String) == "",
                 "Retained rollback warning must be cleared once surfaced")

    precondition(!asyncStore.hadMainThreadViolation(), "Every Keychain operation in Settings must run off MainActor")
    asyncSettings.close()
    print("PASS: async Settings Keychain operations (manual Connect, browser pairing, Resume, confirmed Forget, cancellation, denial, delivery recheck, rollback and per-account serialization)")
    print("PASS: one shared Settings surface, explicit native actions, current revisions, saved connection identity and offline service controls")
    print("PASS: silent desktop capability, current revisions, unavailable probe refusal, service-independent checks and explicit desktop install")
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
            let styledComposer = TempoComposer(chats: [("chat-1", "Planning a trip")], anchor: window.frame)
            for (name, sample) in [("composer", styledComposer.window!)] {
                sample.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                sample.setFrameOrigin(NSPoint(x: -10000, y: -10000)); sample.orderFrontRegardless()
                let content = sample.contentView!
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
