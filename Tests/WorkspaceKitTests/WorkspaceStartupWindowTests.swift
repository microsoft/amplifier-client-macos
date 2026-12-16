#if os(macOS)
import AppKit
import XCTest
@testable import WorkspaceKit

@MainActor final class WorkspaceStartupWindowTests: XCTestCase {
    func testOpeningFeedbackExistsBeforeTheServiceReturnsAndReusesItsWindow() throws {
        _ = NSApplication.shared
        let progress = WorkspaceStartupWindow(); defer { progress.close() }
        progress.show()
        let window = try XCTUnwrap(progress.window)
        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(window.styleMask.contains(.closable))
        let content = try XCTUnwrap(window.contentView?.subviews.first as? NSStackView)
        let label = try XCTUnwrap(content.views.compactMap { $0 as? NSTextField }.first)
        XCTAssertEqual(label.stringValue, "Opening Amplifier…")
        XCTAssertTrue(try XCTUnwrap(content.views.compactMap { $0 as? NSProgressIndicator }.first).isIndeterminate)

        progress.starting(); progress.show()
        XCTAssertTrue(progress.window === window)
        XCTAssertEqual(label.stringValue, "Starting Amplifier…")
        XCTAssertTrue(progress.finish())
        XCTAssertFalse(window.isVisible)
    }

    func testClosedProgressDoesNotReopenOnServiceProgressOrCompletion() throws {
        _ = NSApplication.shared
        let progress = WorkspaceStartupWindow(); defer { progress.close() }
        progress.show(); progress.close()
        progress.starting()
        XCTAssertFalse(try XCTUnwrap(progress.window).isVisible)
        XCTAssertFalse(progress.finish(), "Completion must not reopen a user-closed workspace")

        // A fresh explicit Open may show the same pending operation again.
        progress.show()
        XCTAssertTrue(progress.finish())
    }
    func testServiceActionPresentationKeepsTheSameProgressWindow() throws {
        _ = NSApplication.shared
        let progress = WorkspaceStartupWindow(); defer { progress.close() }
        let window = try XCTUnwrap(progress.window)
        let content = try XCTUnwrap(window.contentView?.subviews.first as? NSStackView)
        let label = try XCTUnwrap(content.views.compactMap { $0 as? NSTextField }.first)
        for (action, title) in [("start", "Starting Amplifier…"), ("stop", "Stopping Amplifier…"), ("restart", "Restarting Amplifier…")] {
            progress.serviceAction(action)
            XCTAssertTrue(progress.window === window)
            XCTAssertEqual(label.stringValue, title)
            XCTAssertFalse(window.isVisible, "Updating progress must not reopen a closed window")
        }
    }
    func testThinSetupShowsDownloadAndTrustStatusWithoutReopeningClosedProgress() throws {
        _ = NSApplication.shared
        let status = "Setting up Amplifier… Downloading the latest version."
        let progress = WorkspaceStartupWindow(status: status); defer { progress.close() }
        let window = try XCTUnwrap(progress.window)
        let content = try XCTUnwrap(window.contentView?.subviews.first as? NSStackView)
        let label = try XCTUnwrap(content.views.compactMap { $0 as? NSTextField }.first)
        XCTAssertEqual(label.stringValue, status)
        XCTAssertEqual(label.maximumNumberOfLines, 0)
        progress.close()
        let trust = "Enabling secure local connection… macOS may ask for Touch ID or your password."
        progress.setStatus(trust)
        XCTAssertEqual(label.stringValue, trust)
        XCTAssertFalse(window.isVisible)
    }
}
#endif
