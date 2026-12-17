#if os(macOS)
import AppKit
import XCTest
import ClientCore
@testable import WorkspaceKit

@MainActor final class WorkspaceWindowHistoryIntegrationTests: XCTestCase {
    func testCloseRecordsSnapshotAndRestoreRehydratesViewIDAndFrameWithoutDuplicatingLiveWindow() throws {
        _ = NSApplication.shared
        let firstService = try RegisteredService(address: "https://first.example:8941", name: "First")
        let secondService = try RegisteredService(address: "https://second.example:8941", name: "Second")
        let manager = WorkspaceWindows()
        manager.update([firstService, secondService])

        var closedSnapshots: [SavedWorkspaceWindow] = []
        manager.onWindowClosed = { closedSnapshots.append($0) }

        manager.open(firstService, newWindow: true)
        manager.open(secondService, newWindow: true)
        let initialSnapshots = manager.openWorkSnapshots()
        XCTAssertEqual(initialSnapshots.count, 2)

        // Reposition the second window to a distinct frame inside the visible screen before closing it.
        let openWindows = NSApp.windows.compactMap { $0.windowController as? WorkspaceWindow }
        let secondWindow = try XCTUnwrap(openWindows.first { $0.destination.matches(secondService) })
        let visible = secondWindow.window?.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1024, height: 768)
        let targetWidth = max(620, min(860, visible.width - 80))
        let targetHeight = max(440, min(520, visible.height - 80))
        let expectedFrame = NSRect(
            x: visible.minX + min(40, max(0, visible.width - targetWidth)),
            y: visible.minY + min(40, max(0, visible.height - targetHeight)),
            width: targetWidth,
            height: targetHeight
        )
        secondWindow.window?.setFrame(expectedFrame, display: false)
        let actualBeforeClose = try XCTUnwrap(secondWindow.window?.frame)
        let savedViewID = try XCTUnwrap(secondWindow.historySnapshot()?.activeView?.id)

        secondWindow.close()
        XCTAssertEqual(closedSnapshots.count, 1)
        let closed = try XCTUnwrap(closedSnapshots.first)
        XCTAssertEqual(closed.activeView?.id, savedViewID)
        XCTAssertEqual(closed.window.x, actualBeforeClose.minX, accuracy: 1)
        XCTAssertEqual(closed.window.y, actualBeforeClose.minY, accuracy: 1)
        XCTAssertEqual(closed.window.width, actualBeforeClose.width, accuracy: 1)
        XCTAssertEqual(closed.window.height, actualBeforeClose.height, accuracy: 1)
        XCTAssertFalse(manager.containsOpenView(for: closed))
        XCTAssertFalse(manager.activeViewIDs.contains(savedViewID))

        // Rehydrating restores the exact viewID AND frame geometry.
        XCTAssertTrue(manager.restore(closed))
        XCTAssertTrue(manager.containsOpenView(for: closed))
        XCTAssertTrue(manager.activeViewIDs.contains(savedViewID))
        let restoredSnapshots = manager.openWorkSnapshots()
        XCTAssertEqual(restoredSnapshots.count, 2)
        let restored = try XCTUnwrap(restoredSnapshots.first { $0.activeView?.id == savedViewID })
        XCTAssertEqual(restored.window.x, closed.window.x, accuracy: 2)
        XCTAssertEqual(restored.window.y, closed.window.y, accuracy: 2)
        XCTAssertEqual(restored.window.width, closed.window.width, accuracy: 2)
        XCTAssertEqual(restored.window.height, closed.window.height, accuracy: 2)

        // Calling restore again on an already-open view focuses it rather than duplicating the viewID.
        XCTAssertTrue(manager.restore(closed))
        XCTAssertEqual(manager.openWorkSnapshots().count, 2)

        // Software removal closes windows without recording them as user-closed recent windows.
        try manager.closeForSoftwareRemoval()
        XCTAssertEqual(closedSnapshots.count, 1)
    }

    func testClosedWindowRetainedForActiveDownloadDoesNotDuplicateViewID() throws {
        _ = NSApplication.shared
        let service = try RegisteredService(address: "https://download.example:8941", name: "Downloads")
        let manager = WorkspaceWindows()
        manager.update([service])

        var closedSnapshots: [SavedWorkspaceWindow] = []
        manager.onWindowClosed = { closedSnapshots.append($0) }

        manager.open(service, newWindow: true)
        let controller = try XCTUnwrap(NSApp.windows.compactMap { $0.windowController as? WorkspaceWindow }
            .first { !$0.closed && $0.destination.matches(service) })
        let snapshot = try XCTUnwrap(controller.historySnapshot())
        let viewID = try XCTUnwrap(snapshot.activeView?.id)

        // Simulate an active download keeping the closed controller alive in `windows`.
        let page = try XCTUnwrap(controller.retainedPages.first)
        page.expectDownload()
        controller.close()

        // While the download is still active, the controller stays retained:
        // - onWindowClosed has not emitted yet,
        // - activeViewIDs still owns the viewID,
        // - restore(snapshot) refuses to create a second live WKWebView with the same viewID.
        XCTAssertTrue(closedSnapshots.isEmpty)
        XCTAssertTrue(manager.activeViewIDs.contains(viewID))
        XCTAssertFalse(manager.restore(snapshot))
        XCTAssertTrue(manager.openWorkSnapshots().isEmpty)
    }

    func testRetiredPageAfterPauseResumeStillOwnsViewIDUntilWindowCloses() throws {
        _ = NSApplication.shared
        let service = try RegisteredService(address: "https://pause-resume.example:8941", name: "PauseResume")
        var paused = service
        paused.paused = true
        let manager = WorkspaceWindows()
        manager.update([service])

        manager.open(service, newWindow: true)
        let controller = try XCTUnwrap(NSApp.windows.compactMap { $0.windowController as? WorkspaceWindow }
            .first { !$0.closed && $0.destination.matches(service) })
        let snapshot = try XCTUnwrap(controller.historySnapshot())
        let viewID = try XCTUnwrap(snapshot.activeView?.id)

        // Pause retires the live page while keeping its window open, then resume makes the registration eligible again.
        manager.update([paused])
        manager.update([service])
        XCTAssertTrue(controller.retired)
        XCTAssertTrue(manager.activeViewIDs.contains(viewID))
        // Must refuse to create a second live document with the same view ID while the retired window is still open.
        XCTAssertFalse(manager.restore(snapshot))

        // Once the retired window closes, the view ID is released and restore succeeds cleanly.
        controller.close()
        XCTAssertFalse(manager.activeViewIDs.contains(viewID))
        XCTAssertTrue(manager.restore(snapshot))
        XCTAssertTrue(manager.containsOpenView(for: snapshot))
    }

    func testDeferredDownloadCloseDoesNotResurrectRemovedRegistration() throws {
        _ = NSApplication.shared
        let service = try RegisteredService(address: "https://removed-dl.example:8941", name: "RemovedDL")
        let manager = WorkspaceWindows()
        manager.update([service])

        var closedSnapshots: [SavedWorkspaceWindow] = []
        manager.onWindowClosed = { closedSnapshots.append($0) }

        manager.open(service, newWindow: true)
        let controller = try XCTUnwrap(NSApp.windows.compactMap { $0.windowController as? WorkspaceWindow }
            .first { !$0.closed && $0.destination.matches(service) })
        let snapshot = try XCTUnwrap(controller.historySnapshot())
        controller.close()
        closedSnapshots.removeAll()

        // Simulate a deferred download finishing AFTER the registration was removed from services.
        manager.update([])
        controller.pendingClosedSnapshot = snapshot
        controller.onDownloadsChanged?()
        XCTAssertTrue(closedSnapshots.isEmpty)
        XCTAssertNil(controller.pendingClosedSnapshot)
    }

    func testResetWindowIsExcludedFromOpenSnapshotsAndCloseHistory() throws {
        _ = NSApplication.shared
        var local = try RegisteredService(address: "https://localhost:8941", name: "This Mac")
        local.managedLocal = try ManagedLocalInstallation(
            root: "/tmp/test-installation",
            home: "/tmp/test-data",
            origin: "https://localhost:8941"
        )
        let manager = WorkspaceWindows()
        manager.update([local])

        var closedSnapshots: [SavedWorkspaceWindow] = []
        manager.onWindowClosed = { closedSnapshots.append($0) }

        manager.openReset(local)
        XCTAssertTrue(manager.openWorkSnapshots().isEmpty)
        let resetWindow = try XCTUnwrap(NSApp.windows.compactMap { $0.windowController as? WorkspaceWindow }
            .first { !$0.closed && $0.purpose == .reset })
        resetWindow.close()
        XCTAssertTrue(closedSnapshots.isEmpty)
    }

    func testMultiMonitorClampingChoosesGreatestIntersectionArea() throws {
        let primary = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let secondary = NSRect(x: 1440, y: 0, width: 1920, height: 1080)
        // Window is mostly on `secondary` (width 880 there) with only a 20pt sliver on `primary`.
        let desired = NSRect(x: 1420, y: 100, width: 900, height: 700)
        let clamped = try XCTUnwrap(WorkspaceWindow.clampedFrame(desired, screens: [primary, secondary], fallback: primary))
        // Must clamp onto `secondary`, not jump onto `primary`.
        XCTAssertEqual(clamped.minX, 1440, accuracy: 0.5)
        XCTAssertEqual(clamped.minY, 100, accuracy: 0.5)
        XCTAssertEqual(clamped.width, 900, accuracy: 0.5)
        XCTAssertEqual(clamped.height, 700, accuracy: 0.5)

        // Completely off-screen frame falls back cleanly to fallback display.
        let offscreen = NSRect(x: 9000, y: 9000, width: 800, height: 600)
        let fallbackClamped = try XCTUnwrap(WorkspaceWindow.clampedFrame(offscreen, screens: [primary, secondary], fallback: primary))
        XCTAssertTrue(primary.contains(fallbackClamped))
    }

    func testOrderedBackToFrontPlacesAbsentWindowsAtBackAndPreservesInterleavedOrder() {
        // Front-to-back indices: "remoteFront" = 0 (frontmost), "localMid" = 1, "remoteBack" = 2, "minimized" = nil.
        let items = ["remoteFront", "minimized", "localMid", "remoteBack"]
        let indices: [String: Int] = ["remoteFront": 0, "localMid": 1, "remoteBack": 2]
        let backToFront = WorkspaceWindows.orderedBackToFront(items) { indices[$0] }
        XCTAssertEqual(backToFront, ["minimized", "remoteBack", "localMid", "remoteFront"])
    }
}
#endif
