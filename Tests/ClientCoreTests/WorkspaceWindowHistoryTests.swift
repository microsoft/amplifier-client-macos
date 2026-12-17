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
                            savedAt: Date = Date(timeIntervalSince1970: 1_700_000_000),
                            reset: Bool = false) throws -> SavedWorkspaceWindow {
        let primary = WorkspaceViewState(id: id, destination: try WorkspaceDestination(service: service))
        var views = [primary]
        for (other, otherID) in extra {
            views.append(WorkspaceViewState(id: otherID, destination: try WorkspaceDestination(service: other)))
        }
        let state = WorkspaceWindowState(views: views, activeViewID: id,
                                         x: x, y: y, width: width, height: height,
                                         reset: reset, settings: nil)
        return SavedWorkspaceWindow(window: state, savedAt: savedAt)
    }

    func testPersistenceRoundTripPrivacyAndCorruptFallback() throws {
        let suite = "window-history-test-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let service = try RegisteredService(address: "https://host.example:8941", name: "Work")
        let first = try makeWindow(service: service, id: viewID("1"))
        let second = try makeWindow(service: service, id: viewID("2"), x: 240, y: 180)

        var history = WorkspaceWindowHistory()
        history.recordQuit(openWindows: [first, second])
        history.save(to: defaults, synchronize: true)

        // Serialized payload must not include any label/title field or private text.
        let rawData = try XCTUnwrap(defaults.data(forKey: WorkspaceWindowHistory.defaultsKey))
        let rawJSON = try XCTUnwrap(String(data: rawData, encoding: .utf8))
        XCTAssertFalse(rawJSON.contains("\"label\""))
        XCTAssertFalse(rawJSON.contains("\"title\""))

        let loaded = WorkspaceWindowHistory.load(from: defaults)
        XCTAssertEqual(loaded.lastOpen.map(\.window), [first.window, second.window])
        // Back-to-front openWindows puts the frontmost window (`second`) at index 0 of recent.
        XCTAssertEqual(loaded.recent.map(\.window), [second.window, first.window])
        // Stable entry ID is the opaque active view ID.
        XCTAssertEqual(loaded.recent.map(\.id), [viewID("2"), viewID("1")])

        // Corrupt or unsupported data falls back safely to empty history.
        defaults.set(Data("not-json".utf8), forKey: WorkspaceWindowHistory.defaultsKey)
        XCTAssertEqual(WorkspaceWindowHistory.load(from: defaults), WorkspaceWindowHistory())
        defaults.set(Data(#"{"version":99,"lastOpen":[],"recent":[]}"#.utf8), forKey: WorkspaceWindowHistory.defaultsKey)
        XCTAssertEqual(WorkspaceWindowHistory.load(from: defaults), WorkspaceWindowHistory())
    }

    func testRecordOpenSnapshotAndDeterministicCloseUpdates() throws {
        let service = try RegisteredService(address: "https://host.example:8941", name: "Work")
        let winA = try makeWindow(service: service, id: viewID("a"))
        let winB = try makeWindow(service: service, id: viewID("b"), x: 220)

        var history = WorkspaceWindowHistory()
        history.recordOpenSnapshot([winA, winB])
        XCTAssertEqual(history.lastOpen.map(\.id), [viewID("a"), viewID("b")])

        // Closing winA while winB stays open updates lastOpen deterministically in the same step.
        history.recordClosed(winA, remainingOpen: [winB])
        XCTAssertEqual(history.recent.map(\.id), [viewID("a")])
        XCTAssertEqual(history.lastOpen.map(\.id), [viewID("b")])

        // Closing the final window preserves lastOpen so Reopen Last Window can restore it.
        history.recordClosed(winB, remainingOpen: [])
        XCTAssertEqual(history.recent.map(\.id), [viewID("b"), viewID("a")])
        XCTAssertEqual(history.lastOpen.map(\.id), [viewID("b")])

        history.recordOpenSnapshot([])
        XCTAssertEqual(history.lastOpen.map(\.id), [viewID("b")])
    }

    func testRecordClosedDeduplicatesAndCapsAtMaxRecent() throws {
        let service = try RegisteredService(address: "https://host.example:8941", name: "Work")
        var history = WorkspaceWindowHistory()

        let repeated1 = try makeWindow(service: service, id: viewID("a"), x: 100)
        let repeated2 = try makeWindow(service: service, id: viewID("a"), x: 300)
        history.recordClosed(repeated1)
        history.recordClosed(repeated2)
        XCTAssertEqual(history.recent.count, 1)
        XCTAssertEqual(history.recent.first?.window.x, 300)

        for i in 0..<(WorkspaceWindowHistory.maxRecent + 5) {
            let id = String(format: "%032x", i + 100)
            let entry = try makeWindow(service: service, id: id)
            history.recordClosed(entry)
        }
        XCTAssertEqual(history.recent.count, WorkspaceWindowHistory.maxRecent)
        XCTAssertEqual(history.recent.first?.id, String(format: "%032x", WorkspaceWindowHistory.maxRecent + 104))
    }

    func testChangedPausedOrRemovedRegistrationNeverRetargetsAndPrunesPersistedEntries() throws {
        var first = try RegisteredService(address: "https://first.example:8941", name: "First")
        first.hostIdentity = "host-1"
        let second = try RegisteredService(address: "https://second.example:8941", name: "Second")

        // Window whose active view is `first`, with `second` cached in background.
        let win = try makeWindow(service: first, id: viewID("1"), extra: [(second, viewID("2"))])
        var history = WorkspaceWindowHistory()
        history.recordQuit(openWindows: [win])

        // Pausing `first` hides the window without pruning or silently substituting `second`.
        first.paused = true
        XCTAssertTrue(history.restorableLastOpen(in: [first, second]).isEmpty)
        XCTAssertTrue(history.restorableRecent(in: [first, second]).isEmpty)
        XCTAssertFalse(history.prune(against: [first, second]))
        XCTAssertEqual(history.lastOpen.count, 1)

        // Unpausing restores eligibility without losing history.
        first.paused = false
        XCTAssertEqual(history.restorableLastOpen(in: [first, second]).count, 1)

        // Changing hostIdentity excludes it and prunes it from persisted history.
        var replaced = first
        replaced.hostIdentity = "replacement-host"
        XCTAssertTrue(history.restorableLastOpen(in: [replaced, second]).isEmpty)
        var prunedChanged = history
        XCTAssertTrue(prunedChanged.prune(against: [replaced, second]))
        XCTAssertTrue(prunedChanged.lastOpen.isEmpty)
        XCTAssertTrue(prunedChanged.recent.isEmpty)

        // Removing `first` prunes it from persisted history too.
        var prunedRemoved = history
        XCTAssertTrue(prunedRemoved.prune(against: [second]))
        XCTAssertTrue(prunedRemoved.lastOpen.isEmpty)
        XCTAssertTrue(prunedRemoved.recent.isEmpty)
    }

    func testClearRemovesPersistedKeyWhenNoWindowsOpen() throws {
        let suite = "window-history-clear-test-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let service = try RegisteredService(address: "https://host.example:8941", name: "Work")
        let win = try makeWindow(service: service, id: viewID("1"))
        var history = WorkspaceWindowHistory()
        history.recordQuit(openWindows: [win])
        history.save(to: defaults)
        XCTAssertNotNil(defaults.data(forKey: WorkspaceWindowHistory.defaultsKey))

        history.clear(keepingOpen: [])
        history.save(to: defaults)
        XCTAssertTrue(history.lastOpen.isEmpty)
        XCTAssertTrue(history.recent.isEmpty)
        XCTAssertNil(defaults.data(forKey: WorkspaceWindowHistory.defaultsKey))
    }

    func testExcludesLiveViewIDsAndReopenTargetsFallsBackToMostRecentClosed() throws {
        let service = try RegisteredService(address: "https://host.example:8941", name: "Work")
        let w1 = try makeWindow(service: service, id: viewID("1"))
        let w2 = try makeWindow(service: service, id: viewID("2"))
        let closedEarlier = try makeWindow(service: service, id: viewID("3"))

        var history = WorkspaceWindowHistory()
        history.recordClosed(closedEarlier)
        history.recordQuit(openWindows: [w1, w2])

        // Nothing open -> reopenTargets restores both lastOpen windows in back-to-front order.
        XCTAssertEqual(history.reopenTargets(in: [service], excludingViewIDs: []).map(\.id),
                       [viewID("1"), viewID("2")])

        // w1 already open -> reopenTargets restores only missing w2.
        XCTAssertEqual(history.reopenTargets(in: [service], excludingViewIDs: [viewID("1")]).map(\.id),
                       [viewID("2")])

        // Both w1 and w2 open -> reopenTargets falls back to most recently closed unopened window (`closedEarlier`).
        XCTAssertEqual(history.reopenTargets(in: [service], excludingViewIDs: [viewID("1"), viewID("2")]).map(\.id),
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

    func testCleanSessionLabelAndMenuTitleFormatting() throws {
        XCTAssertEqual(SavedWorkspaceWindow.cleanSessionLabel("Refactor auth - Amplifier", serviceName: "This Mac"), "Refactor auth")
        XCTAssertEqual(SavedWorkspaceWindow.cleanSessionLabel("Investigate bug - Amplifier · host.example:8941", serviceName: "This Mac"), "Investigate bug")
        XCTAssertNil(SavedWorkspaceWindow.cleanSessionLabel("Amplifier", serviceName: "This Mac"))
        XCTAssertNil(SavedWorkspaceWindow.cleanSessionLabel("Amplifier · host.example:8941", serviceName: "This Mac"))
        XCTAssertNil(SavedWorkspaceWindow.cleanSessionLabel("Sign in - Amplifier", serviceName: "This Mac"))
        XCTAssertNil(SavedWorkspaceWindow.cleanSessionLabel("This Mac", serviceName: "This Mac"))

        let s1 = try RegisteredService(address: "https://one.example:8941", name: "Shared")
        let s2 = try RegisteredService(address: "https://two.example:8941", name: "Shared")
        let single = try makeWindow(service: s1, id: viewID("1"))
        XCTAssertEqual(single.menuTitle(in: [s1], sessionLabel: "Chat A"), "Shared — Chat A")
        XCTAssertEqual(single.menuTitle(in: [s1, s2], sessionLabel: "Chat A"), "Shared (https://one.example:8941) — Chat A")
        XCTAssertEqual(single.menuTitle(in: [s1], timestamp: "Today, 10:42 AM"), "Shared — Today, 10:42 AM")

        let multi = try makeWindow(service: s1, id: viewID("2"), extra: [(s2, viewID("3"))])
        XCTAssertEqual(multi.menuTitle(in: [s1, s2], sessionLabel: "Chat B"), "Shared (https://one.example:8941) — Chat B (+1)")
        XCTAssertEqual(multi.menuTitle(in: [s1, s2], timestamp: "Today, 10:42 AM"), "Shared (https://one.example:8941) (+1) — Today, 10:42 AM")
    }
}
