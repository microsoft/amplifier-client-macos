import Foundation
import XCTest
@testable import ClientCore

final class WorkspaceWindowHistoryTests: XCTestCase {
    private func viewID(_ digit: Character) -> String {
        String(repeating: digit, count: 32)
    }

    private func makeWindow(service: RegisteredService,
                            id: String,
                            extra: [(RegisteredService, String)] = [],
                            x: Double = 100, y: Double = 120,
                            width: Double = 960, height: Double = 720,
                            label: String? = nil,
                            reset: Bool = false) throws -> SavedWorkspaceWindow {
        let primary = WorkspaceViewState(id: id, destination: try WorkspaceDestination(service: service))
        var views = [primary]
        for (other, otherID) in extra {
            views.append(WorkspaceViewState(id: otherID, destination: try WorkspaceDestination(service: other)))
        }
        let state = WorkspaceWindowState(views: views, activeViewID: id,
                                         x: x, y: y, width: width, height: height,
                                         reset: reset, settings: nil)
        return SavedWorkspaceWindow(window: state, label: label)
    }

    func testPersistenceRoundTripAndCorruptFallback() throws {
        let suite = "window-history-test-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let service = try RegisteredService(address: "https://host.example:8941", name: "Work")
        let first = try makeWindow(service: service, id: viewID("1"), label: "Planning chat")
        let second = try makeWindow(service: service, id: viewID("2"), x: 240, y: 180, label: "PR review")

        var history = WorkspaceWindowHistory()
        history.recordQuit(openWindows: [first, second])
        history.save(to: defaults)

        let loaded = WorkspaceWindowHistory.load(from: defaults)
        XCTAssertEqual(loaded.lastOpen.map(\.window), [first.window, second.window])
        // Back-to-front openWindows puts the frontmost window (`second`) at index 0 of recent.
        XCTAssertEqual(loaded.recent.map(\.window), [second.window, first.window])

        // Corrupt or unsupported data falls back safely to empty history.
        defaults.set(Data("not-json".utf8), forKey: WorkspaceWindowHistory.defaultsKey)
        XCTAssertEqual(WorkspaceWindowHistory.load(from: defaults), WorkspaceWindowHistory())
        defaults.set(Data(#"{"version":99,"lastOpen":[],"recent":[]}"#.utf8), forKey: WorkspaceWindowHistory.defaultsKey)
        XCTAssertEqual(WorkspaceWindowHistory.load(from: defaults), WorkspaceWindowHistory())
    }

    func testRecordOpenSnapshotPreservesLastNonEmptySession() throws {
        let service = try RegisteredService(address: "https://host.example:8941", name: "Work")
        let win = try makeWindow(service: service, id: viewID("a"), label: "Active")

        var history = WorkspaceWindowHistory()
        history.recordOpenSnapshot([win])
        XCTAssertEqual(history.lastOpen.count, 1)

        // Closing the final window must not wipe lastOpen.
        history.recordOpenSnapshot([])
        XCTAssertEqual(history.lastOpen.count, 1)
        XCTAssertEqual(history.lastOpen.first?.activeView?.id, viewID("a"))
    }

    func testRecordClosedDeduplicatesAndCapsAtMaxRecent() throws {
        let service = try RegisteredService(address: "https://host.example:8941", name: "Work")
        var history = WorkspaceWindowHistory()

        let repeated1 = try makeWindow(service: service, id: viewID("a"), label: "Old title")
        let repeated2 = try makeWindow(service: service, id: viewID("a"), x: 300, label: "New title")
        history.recordClosed(repeated1)
        history.recordClosed(repeated2)
        XCTAssertEqual(history.recent.count, 1)
        XCTAssertEqual(history.recent.first?.label, "New title")
        XCTAssertEqual(history.recent.first?.window.x, 300)

        for i in 0..<(WorkspaceWindowHistory.maxRecent + 5) {
            let id = String(format: "%032x", i + 100)
            let entry = try makeWindow(service: service, id: id, label: "Window \(i)")
            history.recordClosed(entry)
        }
        XCTAssertEqual(history.recent.count, WorkspaceWindowHistory.maxRecent)
        XCTAssertEqual(history.recent.first?.label, "Window \(WorkspaceWindowHistory.maxRecent + 4)")
    }

    func testChangedPausedOrRemovedRegistrationNeverRetargetsWindow() throws {
        var first = try RegisteredService(address: "https://first.example:8941", name: "First")
        first.hostIdentity = "host-1"
        let second = try RegisteredService(address: "https://second.example:8941", name: "Second")

        // Window whose active view is `first`, with `second` cached in background.
        let win = try makeWindow(service: first, id: viewID("1"), extra: [(second, viewID("2"))], label: "Build")
        var history = WorkspaceWindowHistory()
        history.recordQuit(openWindows: [win])

        // Pausing `first` hides the window instead of silently substituting `second`.
        first.paused = true
        XCTAssertTrue(history.restorableLastOpen(in: [first, second]).isEmpty)
        XCTAssertTrue(history.restorableRecent(in: [first, second]).isEmpty)

        // Unpausing restores eligibility without losing history.
        first.paused = false
        XCTAssertEqual(history.restorableLastOpen(in: [first, second]).count, 1)

        // Changing hostIdentity excludes it permanently from matching that host.
        first.hostIdentity = "replacement-host"
        XCTAssertTrue(history.restorableLastOpen(in: [first, second]).isEmpty)
        XCTAssertTrue(history.restorableRecent(in: [first, second]).isEmpty)

        // Removing `first` excludes it too.
        XCTAssertTrue(history.restorableLastOpen(in: [second]).isEmpty)
    }

    func testExcludesLiveViewIDsAndReopenTargetsFallsBackToMostRecentClosed() throws {
        let service = try RegisteredService(address: "https://host.example:8941", name: "Work")
        let w1 = try makeWindow(service: service, id: viewID("1"), label: "Chat 1")
        let w2 = try makeWindow(service: service, id: viewID("2"), label: "Chat 2")
        let closedEarlier = try makeWindow(service: service, id: viewID("3"), label: "Closed earlier")

        var history = WorkspaceWindowHistory()
        history.recordClosed(closedEarlier)
        history.recordQuit(openWindows: [w1, w2])

        // Nothing open -> reopenTargets restores both lastOpen windows in back-to-front order.
        XCTAssertEqual(history.reopenTargets(in: [service], excludingViewIDs: []).map { $0.activeView?.id },
                       [viewID("1"), viewID("2")])

        // w1 already open -> reopenTargets restores only missing w2.
        XCTAssertEqual(history.reopenTargets(in: [service], excludingViewIDs: [viewID("1")]).map { $0.activeView?.id },
                       [viewID("2")])

        // Both w1 and w2 open -> reopenTargets falls back to most recently closed unopened window (`closedEarlier`).
        XCTAssertEqual(history.reopenTargets(in: [service], excludingViewIDs: [viewID("1"), viewID("2")]).map { $0.activeView?.id },
                       [viewID("3")])

        // All three open -> nothing left to reopen.
        XCTAssertTrue(history.reopenTargets(in: [service], excludingViewIDs: [viewID("1"), viewID("2"), viewID("3")]).isEmpty)
        XCTAssertTrue(history.restorableRecent(in: [service], excludingViewIDs: [viewID("1"), viewID("2"), viewID("3")]).isEmpty)
    }

    func testResetWindowIsRejectedFromHistory() throws {
        let service = try RegisteredService(address: "https://host.example:8941", name: "Work")
        let resetWin = try makeWindow(service: service, id: viewID("9"), reset: true)
        XCTAssertFalse(resetWin.valid)

        var history = WorkspaceWindowHistory()
        history.recordClosed(resetWin)
        history.recordQuit(openWindows: [resetWin])
        XCTAssertTrue(history.lastOpen.isEmpty)
        XCTAssertTrue(history.recent.isEmpty)
    }

    func testCleanLabelAndMenuTitleFormatting() throws {
        XCTAssertEqual(SavedWorkspaceWindow.cleanLabel("Refactor auth - Amplifier", serviceName: "This Mac"), "Refactor auth")
        XCTAssertEqual(SavedWorkspaceWindow.cleanLabel("Investigate bug - Amplifier · host.example:8941", serviceName: "This Mac"), "Investigate bug")
        XCTAssertNil(SavedWorkspaceWindow.cleanLabel("Amplifier", serviceName: "This Mac"))
        XCTAssertNil(SavedWorkspaceWindow.cleanLabel("Amplifier · host.example:8941", serviceName: "This Mac"))
        XCTAssertNil(SavedWorkspaceWindow.cleanLabel("Sign in - Amplifier", serviceName: "This Mac"))
        XCTAssertNil(SavedWorkspaceWindow.cleanLabel("This Mac", serviceName: "This Mac"))

        let s1 = try RegisteredService(address: "https://one.example:8941", name: "Shared")
        let s2 = try RegisteredService(address: "https://two.example:8941", name: "Shared")
        let single = try makeWindow(service: s1, id: viewID("1"), label: "Chat A")
        XCTAssertEqual(single.menuTitle(in: [s1]), "Shared — Chat A")
        XCTAssertEqual(single.menuTitle(in: [s1, s2]), "Shared (https://one.example:8941) — Chat A")

        let multi = try makeWindow(service: s1, id: viewID("2"), extra: [(s2, viewID("3"))], label: "Chat B")
        XCTAssertEqual(multi.menuTitle(in: [s1, s2]), "Shared (https://one.example:8941) — Chat B (+1)")
    }
}
