import Foundation
import XCTest
@testable import InkOverlayKit
#if os(macOS)
import AppKit
#endif

final class InkOverlayKitTests: XCTestCase {
    // MARK: - Persistence & Transient Status Invariants

    func testPersistentInkSurvivesTransientStatusExpiryAndEphemeralClear() {
        let store = InkStore()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        let persistent = InkItem(
            id: "answer-1",
            kind: .callout(text: "Keep this explanation on screen"),
            bounds: InkRect(x: 100, y: 120, width: 320, height: 90),
            createdAt: t0,
            updatedAt: t0
        )
        let ephemeral = InkItem(
            id: "hint-1",
            kind: .box(label: "Temporary"),
            bounds: InkRect(x: 40, y: 40, width: 120, height: 60),
            createdAt: t0,
            updatedAt: t0,
            ephemeral: true
        )
        store.upsert(persistent)
        store.upsert(ephemeral)

        store.setStatus(TransientStatus(
            id: "status-1",
            text: "Working on analysis…",
            level: "working",
            expiresAt: t0.addingTimeInterval(5)
        ))

        // Before expiry: status and both items remain.
        XCTAssertFalse(store.pruneExpiredStatus(now: t0.addingTimeInterval(4)))
        XCTAssertNotNil(store.transientStatus)
        XCTAssertEqual(store.items.count, 2)

        // At/after expiry: transient status expires cleanly, persistent ink untouched.
        XCTAssertTrue(store.pruneExpiredStatus(now: t0.addingTimeInterval(5)))
        XCTAssertNil(store.transientStatus)
        XCTAssertEqual(store.item(id: "answer-1"), persistent)
        XCTAssertFalse(persistent.ephemeral)

        // Explicit ephemeral clear removes only ephemeral items, never persistent answer ink.
        store.clearEphemeral()
        XCTAssertEqual(store.items.map(\.id), ["answer-1"])
    }

    // MARK: - Window Anchor Tracking & Drift Invariant

    func testWindowAnchorTracksTranslationAndMarksStaleWithoutDeleting() {
        let store = InkStore()
        let originWin = InkRect(x: 200, y: 100, width: 800, height: 600)
        let anchoredArrow = InkItem(
            id: "win-arrow",
            kind: .arrow(from: InkPoint(x: 240, y: 150), to: InkPoint(x: 340, y: 210), label: "Click here"),
            bounds: InkRect(x: 240, y: 150, width: 100, height: 60),
            anchor: .window(windowID: 42, pid: 1001, originBounds: originWin, spaceVisible: true)
        )
        let anchoredBox = InkItem(
            id: "win-box",
            kind: .box(label: "Form"),
            bounds: InkRect(x: 260, y: 180, width: 200, height: 120),
            anchor: .window(windowID: 99, pid: 1002, originBounds: originWin, spaceVisible: true)
        )
        store.upsert(anchoredArrow)
        store.upsert(anchoredBox)

        // 1. Window 42 moves by (+150, +40) with same size and stays visible -> offset updates cleanly, stays active.
        let movedWin42 = InkRect(x: 350, y: 140, width: 800, height: 600)
        store.reconcileWindows([
            ObservedWindowGeometry(windowID: 42, pid: 1001, bounds: movedWin42, spaceVisible: true),
            ObservedWindowGeometry(windowID: 99, pid: 1002, bounds: originWin, spaceVisible: true)
        ])
        let movedItem = try! XCTUnwrap(store.item(id: "win-arrow"))
        XCTAssertEqual(movedItem.anchorStatus, .active)
        XCTAssertEqual(movedItem.bounds, InkRect(x: 390, y: 190, width: 100, height: 60))
        XCTAssertEqual(movedItem.kind, .arrow(from: InkPoint(x: 390, y: 190), to: InkPoint(x: 490, y: 250), label: "Click here"))

        // 2. Window 42 goes off-Space -> marked stale, NOT deleted.
        store.reconcileWindows([
            ObservedWindowGeometry(windowID: 42, pid: 1001, bounds: movedWin42, spaceVisible: false),
            ObservedWindowGeometry(windowID: 99, pid: 1002, bounds: originWin, spaceVisible: true)
        ])
        XCTAssertEqual(store.item(id: "win-arrow")?.anchorStatus, .stale)
        XCTAssertEqual(store.items.count, 2)

        // 3. Window 42 returns to Space at same size -> restored to active.
        store.reconcileWindows([
            ObservedWindowGeometry(windowID: 42, pid: 1001, bounds: movedWin42, spaceVisible: true),
            ObservedWindowGeometry(windowID: 99, pid: 1002, bounds: originWin, spaceVisible: true)
        ])
        XCTAssertEqual(store.item(id: "win-arrow")?.anchorStatus, .active)

        // 4. Window 42 resizes -> marked stale, NOT deleted.
        let resizedWin42 = InkRect(x: 350, y: 140, width: 960, height: 640)
        store.reconcileWindows([
            ObservedWindowGeometry(windowID: 42, pid: 1001, bounds: resizedWin42, spaceVisible: true),
            ObservedWindowGeometry(windowID: 99, pid: 1002, bounds: originWin, spaceVisible: true)
        ])
        XCTAssertEqual(store.item(id: "win-arrow")?.anchorStatus, .stale)
        XCTAssertNotNil(store.item(id: "win-arrow"))

        // 5. Window 99 scrolls -> marked stale, NOT deleted; stays stale on next tick.
        store.reconcileWindows([
            ObservedWindowGeometry(windowID: 99, pid: 1002, bounds: originWin, spaceVisible: true, contentScrollChanged: true)
        ])
        XCTAssertEqual(store.item(id: "win-box")?.anchorStatus, .stale)
        store.reconcileWindows([
            ObservedWindowGeometry(windowID: 99, pid: 1002, bounds: originWin, spaceVisible: true, contentScrollChanged: false)
        ])
        XCTAssertEqual(store.item(id: "win-box")?.anchorStatus, .stale)

        // 6. Window closes (omitted from observed windows) -> remains visible as stale until cleared.
        store.reconcileWindows([])
        XCTAssertEqual(store.item(id: "win-arrow")?.anchorStatus, .stale)
        XCTAssertEqual(store.item(id: "win-box")?.anchorStatus, .stale)
        XCTAssertEqual(store.items.count, 2)
    }

    // MARK: - Interactive Mutations & Export

    func testSelectMoveResizeFreehandSelectiveEraseClearAndCopyExport() throws {
        let store = InkStore()
        let diagram = InkItem(
            id: "diag-1",
            kind: .diagram(
                title: "Pipeline",
                nodes: [
                    InkDiagramNode(id: "a", label: "Capture", frame: InkRect(x: 10, y: 40, width: 100, height: 40)),
                    InkDiagramNode(id: "b", label: "Render", frame: InkRect(x: 150, y: 40, width: 100, height: 40))
                ],
                edges: [InkDiagramEdge(fromNodeID: "a", toNodeID: "b", label: "events")]
            ),
            bounds: InkRect(x: 50, y: 50, width: 280, height: 120)
        )
        store.upsert(diagram)

        store.select(id: "diag-1")
        XCTAssertEqual(store.selectedItemID, "diag-1")

        XCTAssertTrue(store.move(id: "diag-1", dx: 25, dy: -10))
        XCTAssertEqual(store.item(id: "diag-1")?.bounds, InkRect(x: 75, y: 40, width: 280, height: 120))

        XCTAssertTrue(store.resize(id: "diag-1", to: InkRect(x: 75, y: 40, width: 560, height: 240)))
        let resized = try XCTUnwrap(store.item(id: "diag-1"))
        XCTAssertEqual(resized.bounds, InkRect(x: 75, y: 40, width: 560, height: 240))
        if case let .diagram(_, nodes, _) = resized.kind {
            XCTAssertEqual(nodes[0].frame.x, 20, accuracy: 0.01)
            XCTAssertEqual(nodes[0].frame.width, 200, accuracy: 0.01)
        } else {
            XCTFail("Expected diagram kind")
        }

        // Add freehand stroke
        let freehand = try XCTUnwrap(store.addFreehand(
            id: "stroke-1",
            points: [InkPoint(x: 10, y: 10), InkPoint(x: 40, y: 30), InkPoint(x: 80, y: 20)],
            displayID: 7,
            colorHex: "#F59E0B"
        ))
        XCTAssertEqual(freehand.anchor, .display(displayID: 7))
        XCTAssertFalse(freehand.ephemeral)
        XCTAssertEqual(store.items.count, 2)

        // Export copy payload for single item & all items
        let singlePayload = try XCTUnwrap(store.exportCopyPayload(id: "diag-1"))
        XCTAssertEqual(singlePayload.itemID, "diag-1")
        XCTAssertTrue(singlePayload.summaryText.contains("Pipeline"))
        XCTAssertTrue(singlePayload.summaryText.contains("Capture"))
        XCTAssertTrue(singlePayload.json.contains("\"diag-1\""))

        let allPayload = try XCTUnwrap(store.exportCopyPayload(id: nil))
        XCTAssertNil(allPayload.itemID)
        XCTAssertTrue(allPayload.summaryText.contains("Pipeline"))
        XCTAssertTrue(allPayload.summaryText.contains("Freehand (stroke-1): 3 points"))

        // Selective erase removes only the chosen item
        XCTAssertTrue(store.remove(id: "diag-1"))
        XCTAssertNil(store.selectedItemID)
        XCTAssertEqual(store.items.map(\.id), ["stroke-1"])

        // Clear all removes remaining items
        store.clearAll()
        XCTAssertTrue(store.items.isEmpty)
        XCTAssertNil(store.exportCopyPayload(id: nil))
    }

    // MARK: - Control Lease Invariant

    func testControlLeaseForcesClickThroughAndBlocksEditModeUntilReleased() {
        let store = InkStore()
        XCTAssertEqual(store.mode, .clickThrough)
        XCTAssertTrue(store.setMode(.editInk))
        XCTAssertEqual(store.mode, .editInk)
        store.setEditTool(.freehand)

        // Activating control lease immediately forces clickThrough and resets tool.
        store.setControlLeaseActive(true)
        XCTAssertTrue(store.controlLeaseActive)
        XCTAssertEqual(store.mode, .clickThrough)
        XCTAssertEqual(store.editTool, .select)

        // Attempting to enter editInk while lease is active is refused.
        XCTAssertFalse(store.setMode(.editInk))
        XCTAssertEqual(store.mode, .clickThrough)

        // Releasing lease allows editInk again.
        store.setControlLeaseActive(false)
        XCTAssertTrue(store.setMode(.editInk))
        XCTAssertEqual(store.mode, .editInk)
    }

    // MARK: - InkEvent JSON Round-Trip

    func testInkEventJSONRoundTripForAllVariants() throws {
        let t = Date(timeIntervalSince1970: 1_750_000_000)
        let events: [InkEvent] = [
            .upsert(InkItem(
                id: "c1",
                kind: .callout(text: "Hello"),
                bounds: InkRect(x: 10, y: 20, width: 200, height: 80),
                colorHex: "#38BDF8",
                strokeWidth: 2.0,
                anchor: .display(displayID: 1),
                anchorStatus: .active,
                createdAt: t,
                updatedAt: t,
                ephemeral: false
            )),
            .upsert(InkItem(
                id: "b1",
                kind: .box(label: "Region"),
                bounds: InkRect(x: 5, y: 6, width: 100, height: 50),
                anchor: .window(windowID: 55, pid: 777, originBounds: InkRect(x: 0, y: 0, width: 500, height: 400), spaceVisible: true),
                anchorStatus: .stale,
                createdAt: t,
                updatedAt: t
            )),
            .upsert(InkItem(
                id: "a1",
                kind: .arrow(from: InkPoint(x: 1, y: 2), to: InkPoint(x: 30, y: 40), label: "Next"),
                bounds: InkRect(x: 1, y: 2, width: 29, height: 38),
                createdAt: t,
                updatedAt: t
            )),
            .upsert(InkItem(
                id: "f1",
                kind: .freehand(points: [InkPoint(x: 0, y: 0), InkPoint(x: 10, y: 12)]),
                bounds: InkRect(x: 0, y: 0, width: 24, height: 24),
                createdAt: t,
                updatedAt: t
            )),
            .upsert(InkItem(
                id: "d1",
                kind: .diagram(
                    title: "Flow",
                    nodes: [InkDiagramNode(id: "n1", label: "Start", frame: InkRect(x: 8, y: 28, width: 80, height: 32), colorHex: "#10B981")],
                    edges: [InkDiagramEdge(fromNodeID: "n1", toNodeID: "n1", label: "loop")]
                ),
                bounds: InkRect(x: 0, y: 0, width: 200, height: 120),
                createdAt: t,
                updatedAt: t
            )),
            .remove(id: "c1"),
            .clear,
            .status(TransientStatus(id: "s1", text: "Syncing", level: "working", expiresAt: t.addingTimeInterval(10))),
            .status(nil),
            .mode(.editInk),
            .lease(active: true)
        ]

        let encoder = InkCodec.makeEncoder()
        let decoder = InkCodec.makeDecoder()

        for event in events {
            let encoded = try encoder.encode(event)
            let decoded = try decoder.decode(InkEvent.self, from: encoded)
            XCTAssertEqual(decoded, event)
        }
    }

    // MARK: - LiveStateStream SSE Parser & Backoff

    func testSSEParserHandlesMultilineCommentsEventTypesIDsAndPartialChunks() throws {
        var parser = SSEParser()

        // Feed arbitrary partial chunks, comments, CRLF, multi-line data, and split multi-byte UTF-8.
        let raw = """
        : heartbeat comment\r
        id: evt-1\r
        event: host.state\r
        retry: 2500\r
        data: line one\r
        data: line two — café\r
        \r
        id: evt-2\n\
        event: ink.clear\n\
        data: {}\n\
        \n
        """
        let fullData = Data(raw.utf8)
        var messages: [SSEMessage] = []
        var offset = 0
        // Feed 5-byte chunks to force splits mid-line and mid-UTF-8 character ("—" is 3 bytes, "é" is 2 bytes).
        while offset < fullData.count {
            let end = min(fullData.count, offset + 5)
            messages.append(contentsOf: parser.feed(fullData.subdata(in: offset..<end)))
            offset = end
        }
        messages.append(contentsOf: parser.finish())

        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages[0], SSEMessage(
            id: "evt-1",
            event: "host.state",
            data: "line one\nline two — café",
            retryMilliseconds: 2500
        ))
        XCTAssertEqual(messages[1], SSEMessage(
            id: "evt-2",
            event: "ink.clear",
            data: "{}",
            retryMilliseconds: nil
        ))
        XCTAssertEqual(parser.lastEventID, "evt-2")
        XCTAssertEqual(parser.lastRetryMilliseconds, 2500)

        // Verify LiveStreamEvent decoding for both generic state updates and ink.* events.
        let stateEvent = LiveStreamEvent.decode(from: messages[0])
        XCTAssertEqual(stateEvent, .stateUpdate(eventName: "host.state", data: "line one\nline two — café", id: "evt-1"))

        let inkEvent = LiveStreamEvent.decode(from: messages[1])
        XCTAssertEqual(inkEvent, .ink(.clear, id: "evt-2"))

        // Verify bounded exponential backoff calculation.
        let config = LiveStateStreamConfiguration(
            url: URL(string: "https://example.invalid/events")!,
            initialReconnectDelay: 0.5,
            maxReconnectDelay: 5.0,
            backoffMultiplier: 2.0
        )
        XCTAssertEqual(config.reconnectDelay(attempt: 0), 0.5, accuracy: 0.001)
        XCTAssertEqual(config.reconnectDelay(attempt: 1), 1.0, accuracy: 0.001)
        XCTAssertEqual(config.reconnectDelay(attempt: 2), 2.0, accuracy: 0.001)
        XCTAssertEqual(config.reconnectDelay(attempt: 3), 4.0, accuracy: 0.001)
        XCTAssertEqual(config.reconnectDelay(attempt: 4), 5.0, accuracy: 0.001)
        XCTAssertEqual(config.reconnectDelay(attempt: 20), 5.0, accuracy: 0.001)
    }

    // MARK: - AppKit Overlay Controller Smoke Test

    #if os(macOS)
    @MainActor
    func testOverlayControllerDefaultsClickThroughNoneSharingWindowIDsEditModeAndControlLease() throws {
        _ = NSApplication.shared
        let controller = InkOverlayController()
        defer { controller.shutdown() }

        XCTAssertFalse(controller.overlayPanels.isEmpty)
        for panel in controller.overlayPanels.values {
            XCTAssertTrue(panel.ignoresMouseEvents, "Overlay panel must default to 100% click-through")
            XCTAssertEqual(panel.sharingType, .none, "Overlay panel must default to sharingType = .none")
            XCTAssertEqual(panel.level, .floating)
            XCTAssertFalse(panel.isOpaque)
        }
        XCTAssertEqual(controller.toolbarPanel?.sharingType, NSWindow.SharingType.none)
        XCTAssertEqual(controller.statusPillPanel?.sharingType, NSWindow.SharingType.none)
        XCTAssertTrue(controller.statusPillPanel?.ignoresMouseEvents ?? false)
        XCTAssertFalse(controller.overlayWindowIDs.isEmpty, "Controller must export active overlay CGWindowIDs")

        // Add persistent ink and verify Retina image rendering + private pasteboard copy (PNG + text + JSON).
        let item = InkItem(
            id: "smoke-callout",
            kind: .callout(text: "Verified answer"),
            bounds: InkRect(x: 40, y: 40, width: 220, height: 80)
        )
        controller.apply(event: .upsert(item))
        let canvas = try XCTUnwrap(controller.canvasViews.values.first)
        let rendered = try XCTUnwrap(canvas.renderItemImage(id: "smoke-callout"))
        XCTAssertGreaterThan(rendered.size.width, 200)

        let privatePB = NSPasteboard(name: NSPasteboard.Name("InkOverlayKitTests-\(UUID().uuidString)"))
        defer { privatePB.releaseGlobally() }
        XCTAssertTrue(controller.copyInk(itemID: "smoke-callout", pasteboard: privatePB))
        XCTAssertTrue(privatePB.string(forType: .string)?.contains("Verified answer") == true)
        XCTAssertNotNil(privatePB.string(forType: InkCanvasView.copyJSONPasteboardType))
        XCTAssertNotNil(privatePB.data(forType: .png))

        // Switch to editInk -> panels accept mouse events and toolbar becomes visible.
        XCTAssertTrue(controller.setMode(.editInk))
        XCTAssertEqual(controller.store.mode, .editInk)
        for panel in controller.overlayPanels.values {
            XCTAssertFalse(panel.ignoresMouseEvents)
            XCTAssertEqual(panel.sharingType, .none)
        }

        // Control lease immediately forces clickThrough and refuses editInk.
        controller.setControlLeaseActive(true)
        XCTAssertEqual(controller.store.mode, .clickThrough)
        for panel in controller.overlayPanels.values {
            XCTAssertTrue(panel.ignoresMouseEvents)
        }
        XCTAssertFalse(controller.setMode(.editInk))
        for panel in controller.overlayPanels.values {
            XCTAssertTrue(panel.ignoresMouseEvents)
        }

        // Release lease -> editInk works again.
        controller.setControlLeaseActive(false)
        XCTAssertTrue(controller.setMode(.editInk))
    }

    @MainActor
    func testGlobalHotkeyManagerHandlesDuplicateIDAndCleanupGracefully() {
        let manager = GlobalHotkeyManager()
        defer { manager.unregisterAll() }

        // Use an obscure key combo so it doesn't collide with macOS defaults.
        let combo = HotkeyCombo(keyCode: 105 /* F13 */, modifiers: UInt32(0x1000 | 0x0800 | 0x0200))
        let first = manager.register(id: "test-hotkey", combo: combo) {}
        if case .success = first {
            XCTAssertTrue(manager.registeredIDs.contains("test-hotkey"))
            let duplicate = manager.register(id: "test-hotkey", combo: combo) {}
            if case .failure(let error) = duplicate {
                XCTAssertEqual(error, .duplicateIdentifier("test-hotkey"))
            } else {
                XCTFail("Expected duplicateIdentifier failure")
            }
            manager.unregister(id: "test-hotkey")
            XCTAssertFalse(manager.registeredIDs.contains("test-hotkey"))
        } else {
            // Even in restricted headless sessions where Carbon hotkey registration returns an error,
            // it must fail gracefully without crashing and leave registeredIDs empty.
            XCTAssertTrue(manager.registeredIDs.isEmpty)
        }
    }
    #endif
}
