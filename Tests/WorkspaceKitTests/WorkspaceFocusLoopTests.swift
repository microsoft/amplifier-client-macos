#if os(macOS)
import AppKit
import WebKit
import XCTest
import ClientCore
@testable import WorkspaceKit

@MainActor final class WorkspaceFocusLoopTests: XCTestCase {
    private func service(_ name: String) throws -> RegisteredService {
        try RegisteredService(address: "https://\(name).example.test", name: name)
    }
    private func makeWindow(_ service: RegisteredService,
                            settings: Bool = false) throws -> WorkspaceWindow {
        _ = NSApplication.shared
        let local: ((NSWindow) -> WorkspaceLocalSettings)? = settings
            ? { _ in WorkspaceLocalSettings(view: NSView(), present: { _, _, _ in }) } : nil
        let controller = WorkspaceWindow(destination: try WorkspaceDestination(service: service),
                                         makeLocalSettings: local)
        controller.update([service])
        return controller
    }
    private func loopViews(_ controller: WorkspaceWindow) -> [NSView] {
        controller.window?.contentView?.subviews.filter { $0 is WorkspaceFocusLoopView } ?? []
    }

    func testAttachedPageAndInvisibleLoopViewPointAtEachOther() throws {
        let controller = try makeWindow(service("first")); defer { controller.close() }
        let loop = controller.focusLoop
        XCTAssertEqual(loopViews(controller), [loop])
        XCTAssertTrue(controller.webView.nextKeyView === loop)
        XCTAssertTrue(loop.nextKeyView === controller.webView)
        XCTAssertEqual(loop.frame, .zero)
        XCTAssertFalse(loop.isHidden)
        XCTAssertFalse(loop.isAccessibilityElement())
        XCTAssertTrue(loop.acceptsFirstResponder)
        XCTAssertTrue(loop.canBecomeKeyView)
    }

    func testShownWindowKeepsTheLoopViewAsThePagesOnlyNeighbour() throws {
        let controller = try makeWindow(service("first")); defer { controller.close() }
        // AppKit recalculates the key view loop when a window is first shown.
        controller.show()
        XCTAssertTrue(controller.webView.nextValidKeyView === controller.focusLoop)
        XCTAssertTrue(controller.webView.previousValidKeyView === controller.focusLoop)
    }

    func testReattachingMovesTheOneLoopViewToTheCurrentPage() throws {
        let first = try service("first"), second = try service("second")
        let controller = try makeWindow(first); defer { controller.close() }
        controller.update([first, second])
        let loop = controller.focusLoop, firstPage = controller.webView

        controller.select(second)
        let secondPage = controller.webView
        XCTAssertFalse(firstPage === secondPage)
        XCTAssertEqual(loopViews(controller), [loop])
        XCTAssertNil(firstPage.nextKeyView, "A detached page must leave the window's key view loop")
        XCTAssertTrue(secondPage.nextKeyView === loop)
        XCTAssertTrue(loop.nextKeyView === secondPage)

        controller.select(first)
        XCTAssertEqual(loopViews(controller), [loop])
        XCTAssertNil(secondPage.nextKeyView)
        XCTAssertTrue(firstPage.nextKeyView === loop)
        XCTAssertTrue(loop.nextKeyView === firstPage)
    }

    func testLoopViewIsNotAKeyViewWhileNativeSettingsHideThePage() throws {
        let controller = try makeWindow(service("first"), settings: true); defer { controller.close() }
        controller.show()
        controller.showNativeSettings(.privacy)
        XCTAssertTrue(controller.webView.isHidden)
        XCTAssertFalse(controller.focusLoop.acceptsFirstResponder)
        XCTAssertFalse(controller.focusLoop.canBecomeKeyView)
        controller.clearSettingsPresentation()
        XCTAssertTrue(controller.focusLoop.canBecomeKeyView)
    }

    func testReentrantSelectionStopsAfterOneHandOff() throws {
        _ = NSApplication.shared
        let window = ReentrantWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
                                     styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let loop = WorkspaceFocusLoopView(frame: .zero)
        window.contentView?.addSubview(loop)
        // A selection that leads straight back must not recurse.
        window.onSelect = { XCTAssertTrue(loop.becomeFirstResponder()) }
        XCTAssertTrue(loop.becomeFirstResponder())
        XCTAssertEqual(window.selections, 1)
        XCTAssertTrue(loop.becomeFirstResponder())
        XCTAssertEqual(window.selections, 2, "The guard must reset after each hand-off")
    }

    func testTabWrapsFromLastElementToFirstWithoutStoppingOnBody() async throws {
        try await assertWraps(from: "last", to: "first", shift: false)
    }

    func testShiftTabWrapsFromFirstElementToLastWithoutStoppingOnBody() async throws {
        try await assertWraps(from: "first", to: "last", shift: true)
    }

    func testWorkspacePagesEnableFullKeyboardTabNavigation() throws {
        let first = try service("first"), second = try service("second")
        let controller = try makeWindow(first); defer { controller.close() }
        XCTAssertTrue(controller.webView.configuration.preferences.tabFocusesLinks)

        controller.update([first, second])
        controller.select(second)
        XCTAssertTrue(controller.webView.configuration.preferences.tabFocusesLinks)

        let supplied = WKWebViewConfiguration()
        supplied.preferences.tabFocusesLinks = false
        let popup = WorkspaceWindow(destination: try WorkspaceDestination(service: first), configuration: supplied)
        defer { popup.close() }
        XCTAssertTrue(popup.webView.configuration.preferences.tabFocusesLinks)
    }

    func testTabVisitsPlainButtonsAndLinksAndRespectsPreventDefault() async throws {
        let controller = try makeWindow(service("first")); defer { controller.close() }
        controller.show()
        let page = controller.webView, window = try XCTUnwrap(controller.window)
        let original = page.navigationDelegate
        let loaded = expectation(description: "Controls document loaded")
        let delegate = LoadedDocument(loaded)
        page.stopLoading(); page.navigationDelegate = delegate
        page.loadHTMLString("""
        <!doctype html><html><body>
        <button id="first" type="button">Chat 1</button>
        <details><summary id="summary">Workspaces</summary></details>
        <input id="check" type="checkbox">
        <a id="link" href="#chat">Link</a>
        <div id="composer" contenteditable="true">hi</div>
        <button id="last" type="button">Send</button>
        <script>
        window._preventOnce = false;
        window._lastAlt = null;
        document.addEventListener('keydown', e => {
          if (e.key === 'Tab') {
            window._lastAlt = e.altKey;
            if (window._preventOnce) { window._preventOnce = false; e.preventDefault(); }
          }
        });
        </script>
        </body></html>
        """, baseURL: nil)
        await fulfillment(of: [loaded], timeout: 10)
        page.navigationDelegate = original
        XCTAssertTrue(window.makeFirstResponder(page))

        func sendTab(shift: Bool) throws {
            let character = shift ? "\u{19}" : "\t"
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: shift ? .shift : [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: character,
                charactersIgnoringModifiers: character, isARepeat: false, keyCode: 48))
            window.sendEvent(event)
        }

        _ = try await page.evaluateJavaScript("document.getElementById('composer').focus(); true")
        try await settle(page, on: "composer")
        for expected in ["last", "first", "summary", "check", "link", "composer"] {
            try sendTab(shift: false)
            try await settle(page, on: expected)
            let altKey = try await page.evaluateJavaScript("window._lastAlt") as? Bool
            XCTAssertEqual(altKey, false)
        }

        _ = try await page.evaluateJavaScript("document.getElementById('first').focus(); true")
        try await settle(page, on: "first")
        try sendTab(shift: true)
        try await settle(page, on: "last")

        _ = try await page.evaluateJavaScript("document.getElementById('composer').focus(); window._preventOnce = true; true")
        try await settle(page, on: "composer")
        try sendTab(shift: false)
        try await Task.sleep(nanoseconds: 100_000_000)
        let stayed = try await page.evaluateJavaScript("document.activeElement.id") as? String
        XCTAssertEqual(stayed, "composer")
    }

    /// Real key events through the real window and WebKit, twice around so the
    /// hand-off is also shown to work after its first use.
    private func assertWraps(from start: String, to end: String, shift: Bool) async throws {
        let controller = try makeWindow(service("first")); defer { controller.close() }
        controller.show()
        let page = controller.webView, window = try XCTUnwrap(controller.window)
        let original = page.navigationDelegate
        let loaded = expectation(description: "Synthetic document loaded")
        let delegate = LoadedDocument(loaded)
        page.stopLoading(); page.navigationDelegate = delegate
        page.loadHTMLString("<!doctype html><input id=first><input id=middle><input id=last>", baseURL: nil)
        await fulfillment(of: [loaded], timeout: 10)
        page.navigationDelegate = original
        XCTAssertTrue(window.makeFirstResponder(page))

        for pass in 1...2 {
            _ = try await page.evaluateJavaScript("document.getElementById('\(start)').focus(); true")
            try await settle(page, on: start)
            let character = shift ? "\u{19}" : "\t"
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: shift ? .shift : [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: character,
                charactersIgnoringModifiers: character, isARepeat: false, keyCode: 48))
            window.sendEvent(event)
            try await settle(page, on: end)
            XCTAssertTrue(window.firstResponder === page, "Pass \(pass) must hand focus back to the page")
        }
    }

    private func settle(_ page: WKWebView, on identifier: String) async throws {
        let deadline = Date().addingTimeInterval(5)
        var current: String?
        repeat {
            current = try await page.evaluateJavaScript("document.activeElement.id || document.activeElement.tagName") as? String
            if current == identifier { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        } while Date() < deadline
        XCTFail("Focus stayed on \(current ?? "nothing"), expected \(identifier)")
    }
}

/// Records hand-offs without moving focus.
private final class ReentrantWindow: NSWindow {
    var selections = 0
    var onSelect: (() -> Void)?
    override func selectKeyView(following view: NSView) {
        selections += 1
        if selections == 1 { onSelect?() }
    }
    override func selectKeyView(preceding view: NSView) { selectKeyView(following: view) }
}

@MainActor private final class LoadedDocument: NSObject, WKNavigationDelegate {
    private let finished: XCTestExpectation
    init(_ finished: XCTestExpectation) { self.finished = finished }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finished.fulfill() }
}
#endif
