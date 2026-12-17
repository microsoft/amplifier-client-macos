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

        // Reposition the second window to a distinct frame before closing it.
        let openWindows = NSApp.windows.compactMap { $0.windowController as? WorkspaceWindow }
        let secondWindow = try XCTUnwrap(openWindows.first { $0.destination.matches(secondService) })
        let expectedFrame = NSRect(x: 140, y: 160, width: 920, height: 640)
        secondWindow.window?.setFrame(expectedFrame, display: false)
        let savedViewID = try XCTUnwrap(secondWindow.historySnapshot()?.activeView?.id)

        secondWindow.close()
        XCTAssertEqual(closedSnapshots.count, 1)
        let closed = try XCTUnwrap(closedSnapshots.first)
        XCTAssertEqual(closed.activeView?.id, savedViewID)
        XCTAssertEqual(closed.window.width, expectedFrame.width, accuracy: 1)
        XCTAssertEqual(closed.window.height, expectedFrame.height, accuracy: 1)
        XCTAssertFalse(manager.containsOpenView(for: closed))

        // Rehydrating restores the exact viewID and frame.
        XCTAssertTrue(manager.restore(closed))
        XCTAssertTrue(manager.containsOpenView(for: closed))
        XCTAssertTrue(manager.activeViewIDs.contains(savedViewID))
        let countAfterRestore = manager.openWorkSnapshots().count
        XCTAssertEqual(countAfterRestore, 2)

        // Calling restore again on an already-open view focuses it rather than duplicating the viewID.
        XCTAssertTrue(manager.restore(closed))
        XCTAssertEqual(manager.openWorkSnapshots().count, 2)

        // Software removal closes windows without recording them as user-closed recent windows.
        try manager.closeForSoftwareRemoval()
        XCTAssertEqual(closedSnapshots.count, 1)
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
        let resetWindow = NSApp.windows.compactMap { $0.windowController as? WorkspaceWindow }
            .first { $0.purpose == .reset }
        resetWindow?.close()
        XCTAssertTrue(closedSnapshots.isEmpty)
    }
}
#endif
