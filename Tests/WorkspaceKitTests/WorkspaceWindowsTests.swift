#if os(macOS)
import AppKit
import WebKit
import XCTest
import ClientCore
@testable import WorkspaceKit

@MainActor final class WorkspaceWindowsTests: XCTestCase {
    func destination(identity: String = "synthetic-host") throws -> (RegisteredService, WorkspaceDestination) {
        var service = try RegisteredService(address: "https://workspace.example.test:8941", name: "Test computer")
        service.hostIdentity = identity
        return (service, try WorkspaceDestination(service: service))
    }
    func testWindowProfilesShareOnlyWithinExactConnection() throws {
        _ = NSApplication.shared
        let (service, target) = try destination()
        let first = WorkspaceWindow(destination: target), second = WorkspaceWindow(destination: target)
        first.update([service]); second.update([service])
        defer { first.close(); second.close() }
        XCTAssertTrue(first.webView.configuration.websiteDataStore.isPersistent)
        XCTAssertEqual(first.webView.configuration.websiteDataStore.identifier, second.webView.configuration.websiteDataStore.identifier)
        var replaced = service; replaced.hostIdentity = "different-host"; replaced.workspaceProfileID = UUID().uuidString
        let replacement = try WorkspaceDestination(service: replaced)
        XCTAssertNotEqual(WorkspaceWindow.profileIdentifier(target), WorkspaceWindow.profileIdentifier(replacement))
        XCTAssertNotEqual(first.webView, second.webView)
        let scripts = first.webView.configuration.userContentController.userScripts
        XCTAssertEqual(scripts.count, 2)
        XCTAssertTrue(scripts.allSatisfy(\.isForMainFrameOnly))
        XCTAssertFalse(first.chromeIntegrated)
        XCTAssertFalse(first.window!.styleMask.contains(.fullSizeContentView))
    }
    func testConnectionRemovalRetiresPageWithoutRetargetingIt() throws {
        _ = NSApplication.shared
        let (service, target) = try destination()
        let window = WorkspaceWindow(destination: target); defer { window.close() }
        window.update([service]); XCTAssertFalse(window.retired)
        window.update([]); XCTAssertTrue(window.retired); XCTAssertTrue(window.webView.isHidden)
        window.update([service]); XCTAssertTrue(window.retired); XCTAssertTrue(window.webView.isHidden)
        XCTAssertEqual(window.destination, target)
    }
    func testComputerMenuKeepsDuplicateNamesAndSelectsTheExactRegistration() throws {
        _ = NSApplication.shared
        let remote = try RegisteredService(address: "https://remote.example.test", name: "Remote")
        let first = try RegisteredService(address: "https://127.0.0.1:8941", name: "This Mac")
        let installed = try RegisteredService(address: "https://localhost:8941", name: "This Mac")
        let actionName = try RegisteredService(address: "https://named.example.test", name: "Manage Computers…")
        let controller = WorkspaceWindow(destination: try WorkspaceDestination(service: installed))
        defer { controller.close() }
        let services = [remote, first, installed, actionName]
        controller.update(services)
        let menu = controller.computerMenu
        XCTAssertFalse(controller.window!.contentView!.subviews.contains { $0 is NSStackView })

        XCTAssertEqual(menu.items.compactMap { $0.representedObject as? String }, services.map(\.id))
        XCTAssertEqual(menu.numberOfItems, services.count + 2)
        XCTAssertEqual(menu.item(at: 1)?.title, "This Mac — " + first.address)
        XCTAssertEqual(menu.item(at: 2)?.title, "This Mac — " + installed.address)
        XCTAssertEqual(menu.items.first(where: { $0.state == .on })?.representedObject as? String, installed.id)
        XCTAssertEqual(menu.items.first(where: { $0.state == .on })?.title, "This Mac — " + installed.address)
        XCTAssertNil(menu.items.last?.representedObject)
        XCTAssertEqual(menu.items.last?.title, "Manage Computers…")

        controller.update([installed, actionName, remote, first])
        XCTAssertEqual(menu.items.first(where: { $0.state == .on })?.representedObject as? String, installed.id)
        XCTAssertEqual(menu.items.firstIndex(where: { $0.state == .on }), 0)
        XCTAssertEqual(controller.destination.serviceID, installed.id)
        menu.performActionForItem(at: 2)
        XCTAssertEqual(controller.destination.serviceID, remote.id)
        var managed = false; controller.onManage = { managed = true }
        menu.performActionForItem(at: menu.numberOfItems - 1)
        XCTAssertTrue(managed)
        XCTAssertEqual(controller.destination.serviceID, remote.id)
    }
    func testSwitchKeepsEachComputersDraftInTheSameWindow() async throws {
        _ = NSApplication.shared
        let (first, target) = try destination()
        let second = try RegisteredService(address: "https://other.example.test:8941", name: "Other computer")
        let controller = WorkspaceWindow(destination: target); defer { controller.close() }
        controller.update([first, second])
        let window = controller.window, firstPage = controller.webView
        try await loadDocument(firstPage)
        _ = try await firstPage.evaluateJavaScript("document.querySelector('textarea').value = 'unsent first draft'; window.name = 'first navigation state'")
        controller.zoomIn(nil)

        controller.select(second)
        XCTAssertTrue(controller.window === window)
        XCTAssertEqual(controller.destination.serviceID, second.id)
        let secondPage = controller.webView
        XCTAssertFalse(firstPage === secondPage)
        XCTAssertNil(firstPage.superview)
        try await loadDocument(secondPage)
        _ = try await secondPage.evaluateJavaScript("document.querySelector('textarea').value = 'unsent second draft'")

        controller.select(first)
        XCTAssertTrue(controller.window === window)
        XCTAssertTrue(controller.webView === firstPage)
        XCTAssertNil(secondPage.superview)
        XCTAssertEqual(controller.webView.pageZoom, 1.1, accuracy: 0.0001)
        let firstDraft = try await controller.webView.evaluateJavaScript("document.querySelector('textarea').value") as? String
        let navigation = try await controller.webView.evaluateJavaScript("window.name") as? String
        XCTAssertEqual(firstDraft, "unsent first draft")
        XCTAssertEqual(navigation, "first navigation state")

        controller.select(second)
        let secondDraft = try await controller.webView.evaluateJavaScript("document.querySelector('textarea').value") as? String
        XCTAssertEqual(secondDraft, "unsent second draft")
        XCTAssertEqual(controller.webView.pageZoom, 1)
        controller.update([second])
        XCTAssertFalse(controller.retired)
        XCTAssertFalse(controller.webView.isHidden)
        controller.select(first)
        XCTAssertEqual(controller.destination.serviceID, second.id)
    }
    func testResetOpensOnlySelectedLocalProfileWithoutReplacingTheExistingDraftPage() async throws {
        _ = NSApplication.shared
        let local = try ManagedLocalInstallation(root: "/example/installed", home: "/example/data",
                                                origin: "https://workspace.example.test:8941")
        var registry = ServiceRegistry()
        let service = try registry.adoptInstalled(local)
        let remote = try registry.registerWorkspace(address: "https://remote.example.test", name: "Remote")
        let manager = WorkspaceWindows(); manager.update(registry.services)
        let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
        func owned() -> [WorkspaceWindow] {
            NSApp.windows.filter { !prior.contains(ObjectIdentifier($0)) }
                .compactMap { $0.windowController as? WorkspaceWindow }
        }
        defer { owned().forEach { $0.close() } }
        manager.open(service)
        let original = try XCTUnwrap(owned().first)
        let page = original.webView
        try await loadDocument(page)
        _ = try await page.evaluateJavaScript("document.querySelector('textarea').value = 'keep this draft'")
        manager.openReset(remote)
        XCTAssertEqual(owned().count, 1, "Local recovery cannot navigate a remote registration")
        manager.openReset(service)
        let reset = try XCTUnwrap(owned().first { $0 !== original })
        XCTAssertEqual(owned().count, 2)
        XCTAssertEqual(reset.destination.serviceID, service.id)
        XCTAssertEqual(reset.webView.configuration.websiteDataStore.identifier,
                       page.configuration.websiteDataStore.identifier)
        XCTAssertTrue(original.webView === page)
        let draft = try await page.evaluateJavaScript("document.querySelector('textarea').value") as? String
        XCTAssertEqual(draft, "keep this draft")
        XCTAssertEqual(registry.services.first { $0.id == service.id }, service)
    }
    func testComputerMenuAnchorUsesWebKitCoordinatesAtNormalAndEnlargedZoom() throws {
        _ = NSApplication.shared
        let (_, target) = try destination()
        let controller = WorkspaceWindow(destination: target); defer { controller.close() }
        let window = try XCTUnwrap(controller.window)
        let content = try XCTUnwrap(window.contentView)
        let page = controller.webView
        // Separate the screen, window and WebKit origins. The popup's `in:`
        // view, not the screen or content view, owns its coordinate system.
        NSLayoutConstraint.deactivate(content.constraints)
        page.translatesAutoresizingMaskIntoConstraints = true
        for windowOrigin in [NSPoint(x: 300, y: 190), NSPoint(x: 70, y: 310)] {
            window.setFrameOrigin(windowOrigin)
            page.frame = NSRect(x: 37, y: 59, width: 820, height: 600)
            for zoom in [1.0, 2.0] {
                page.pageZoom = zoom
                let anchor = WorkspaceChromeRect(x: 80 / zoom, y: 4 / zoom,
                                                 width: 92 / zoom, height: 28 / zoom)
                let point = controller.computerMenuPoint(anchor: anchor)
                let onScreen = window.convertPoint(toScreen: page.convert(point, to: nil))
                let viewport = window.convertToScreen(page.convert(page.bounds, to: nil))
                XCTAssertEqual(onScreen.x, viewport.minX + 80, accuracy: 0.01)
                XCTAssertEqual(onScreen.y, viewport.maxY - 32, accuracy: 0.01,
                               "The menu belongs below the header button, not at the viewport's bottom")
            }
        }
    }
    private func loadDocument(_ page: WKWebView) async throws {
        let loaded = expectation(description: "Synthetic WebKit document loaded")
        let delegate = DocumentLoad(loaded)
        let original = page.navigationDelegate
        page.stopLoading(); page.navigationDelegate = delegate
        defer { page.navigationDelegate = original }
        page.loadHTMLString("<!doctype html><textarea></textarea>", baseURL: nil)
        await fulfillment(of: [loaded], timeout: 10)
        if let error = delegate.error { throw error }
    }
    func testActualWebKitCookiesAreSharedOnlyByTheSameRegistration() async throws {
        _ = NSApplication.shared
        let (_, first) = try destination()
        let (_, other) = try destination()
        let one = WorkspaceWindow(destination: first), same = WorkspaceWindow(destination: first)
        let separate = WorkspaceWindow(destination: other)
        defer { one.close(); same.close(); separate.close() }
        let name = "synthetic-" + UUID().uuidString
        let cookie = try XCTUnwrap(HTTPCookie(properties: [.domain: "workspace.example.test", .path: "/", .name: name, .value: "test-only"]))
        let store = one.webView.configuration.websiteDataStore.httpCookieStore
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in store.setCookie(cookie) { done.resume() } }
        let shared: [HTTPCookie] = await withCheckedContinuation { done in
            same.webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { done.resume(returning: $0) }
        }
        let isolated: [HTTPCookie] = await withCheckedContinuation { done in
            separate.webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { done.resume(returning: $0) }
        }
        XCTAssertTrue(shared.contains { $0.name == name })
        XCTAssertFalse(isolated.contains { $0.name == name })
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in store.delete(cookie) { done.resume() } }
    }
    func testZoomAndCloseAreWindowLocal() throws {
        _ = NSApplication.shared
        let (_, target) = try destination()
        let first = WorkspaceWindow(destination: target), second = WorkspaceWindow(destination: target)
        defer { first.close(); second.close() }
        for _ in 0..<10 { first.zoomIn(nil) }
        XCTAssertEqual(first.webView.pageZoom, 2, accuracy: 0.0001)
        XCTAssertEqual(second.webView.pageZoom, 1)
        first.actualSize(nil); XCTAssertEqual(first.webView.pageZoom, 1)
        var closed = false; first.onClose = { closed = true }; first.close()
        XCTAssertTrue(closed)
        XCTAssertEqual(second.webView.pageZoom, 1)
    }
    func testNoticeHasItsOwnReadableRowAndRejectsAnInflightChromeLayout() throws {
        _ = NSApplication.shared
        let (service, target) = try destination()
        let controller = WorkspaceWindow(destination: target); defer { controller.close() }
        controller.update([service])
        let window = try XCTUnwrap(controller.window)
        let content = try XCTUnwrap(window.contentView)
        let page = try XCTUnwrap(controller.webView.navigationDelegate as? WorkspacePage)
        let notice = try XCTUnwrap(content.subviews.compactMap { $0 as? NSTextField }
            .first { $0.accessibilityIdentifier() == "workspaceNotice" })
        controller.integrateChrome(regions: [], background: "#102030")
        controller.integrateChrome(regions: [], background: "#102030")
        XCTAssertTrue(controller.chromeIntegrated)
        for zoom in [1.0, 2.0] {
            controller.webView.pageZoom = zoom
            page.message("The download didn't finish. Try again from the page when you're ready.")
            content.layoutSubtreeIfNeeded()
            XCTAssertFalse(controller.chromeIntegrated)
            XCTAssertFalse(window.styleMask.contains(.fullSizeContentView))
            XCTAssertFalse(notice.isHidden)
            XCTAssertEqual(notice.textColor, .labelColor)
            XCTAssertGreaterThan(notice.frame.height, 0)
            XCTAssertTrue(content.bounds.contains(notice.frame))
            XCTAssertFalse(notice.frame.intersects(controller.webView.frame))
            XCTAssertEqual(notice.frame.minY - controller.webView.frame.maxY, 12, accuracy: 0.5)

            // A valid old layout callback cannot cover the native notice again.
            controller.integrateChrome(regions: [], background: "#102030")
            XCTAssertFalse(controller.chromeIntegrated)
            XCTAssertFalse(window.styleMask.contains(.fullSizeContentView))
            page.message("")
            XCTAssertTrue(notice.isHidden)
            XCTAssertEqual(controller.webView.frame.maxY, content.bounds.maxY, accuracy: 0.5)
        }
    }
}

@MainActor private final class DocumentLoad: NSObject, WKNavigationDelegate {
    let finished: XCTestExpectation
    var error: Error?
    init(_ finished: XCTestExpectation) { self.finished = finished }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finished.fulfill() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if (error as NSError).code == NSURLErrorCancelled { return }
        self.error = error; finished.fulfill()
    }
}
#endif
