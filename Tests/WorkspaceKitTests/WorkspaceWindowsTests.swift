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
    func testRefusedSoftwareRemoverOpenKeepsTheSameActiveAndRetiredPagesUsable() throws {
        _ = NSApplication.shared
        let (first, _) = try destination()
        let (second, _) = try destination()
        var reads = 0, deletes = 0, opens = 0
        let manager = WorkspaceWindows(fetchProfileIdentifiers: { reads += 1; return [] },
                                       removeProfile: { _ in deletes += 1 })
        manager.update([first, second])
        let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
        func owned() -> [WorkspaceWindow] {
            NSApp.windows.filter { !prior.contains(ObjectIdentifier($0)) }
                .compactMap { $0.windowController as? WorkspaceWindow }
        }
        defer { owned().forEach { $0.close() } }
        manager.open(first)
        let controller = try XCTUnwrap(owned().first)
        let window = try XCTUnwrap(controller.window)
        let retired = try XCTUnwrap(controller.webView.navigationDelegate as? WorkspacePage)
        controller.select(second)
        let active = try XCTUnwrap(controller.webView.navigationDelegate as? WorkspacePage)
        manager.update([second])
        XCTAssertTrue(retired.retired)
        active.webView.pageZoom = 1.4
        active.message("Synthetic retained page state")
        let retiredStatus = retired.status

        let accepted = try manager.openSoftwareRemover {
            opens += 1
            XCTAssertTrue(controller.window === window && controller.webView === active.webView)
            XCTAssertTrue(active.webView.navigationDelegate === active)
            manager.open(second, newWindow: true); manager.newWindow()
            XCTAssertEqual(owned().count, 1, "New windows are fenced only while the opener owns this decision")
            return false
        }
        XCTAssertFalse(accepted)
        XCTAssertEqual(opens, 1)
        XCTAssertTrue(controller.window === window && controller.webView === active.webView)
        XCTAssertFalse(controller.closed)
        XCTAssertTrue(manager.hasVisibleWindow)
        XCTAssertTrue(active.owner === controller && retired.owner === controller)
        XCTAssertTrue(active.webView.navigationDelegate === active && active.webView.uiDelegate === active)
        XCTAssertTrue(retired.webView.navigationDelegate === retired && retired.webView.uiDelegate === retired)
        XCTAssertTrue(retired.retired)
        XCTAssertEqual(retired.status, retiredStatus)
        XCTAssertFalse(active.retired)
        XCTAssertEqual(active.status, "Synthetic retained page state")
        XCTAssertEqual(active.webView.pageZoom, 1.4, accuracy: 0.0001)
        manager.open(second)
        XCTAssertEqual(owned().count, 1)
        XCTAssertTrue(controller.webView === active.webView)
        manager.newWindow()
        XCTAssertEqual(owned().count, 2, "The same owner can open normal windows after a false result")
        XCTAssertEqual(opens, 1, "Restoring usability cannot retry the package open")
        XCTAssertEqual(reads, 0); XCTAssertEqual(deletes, 0)
    }

    func testDownloadPreflightRefusesSoftwareRemoverBeforeCallingTheOpener() throws {
        _ = NSApplication.shared
        let (service, _) = try destination()
        var opens = 0
        let manager = WorkspaceWindows(fetchProfileIdentifiers: { XCTFail("No profile enumeration is authorized"); return [] },
                                       removeProfile: { _ in XCTFail("No profile removal is authorized") })
        manager.update([service])
        let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
        func owned() -> [WorkspaceWindow] {
            NSApp.windows.filter { !prior.contains(ObjectIdentifier($0)) }
                .compactMap { $0.windowController as? WorkspaceWindow }
        }
        defer { owned().forEach { $0.close() } }
        manager.open(service)
        let controller = try XCTUnwrap(owned().first)
        let window = controller.window
        let page = try XCTUnwrap(controller.webView.navigationDelegate as? WorkspacePage)
        page.expectDownload()
        XCTAssertThrowsError(try manager.openSoftwareRemover { opens += 1; return true }) {
            XCTAssertEqual($0 as? WorkspaceWindows.RemovalError, .downloadsInProgress)
        }
        XCTAssertEqual(opens, 0)
        XCTAssertTrue(controller.window === window && controller.webView === page.webView)
        XCTAssertTrue(page.hasActiveDownloads && manager.hasVisibleWindow)
        XCTAssertFalse(page.retired)
        manager.newWindow()
        XCTAssertEqual(owned().count, 2, "A preflight refusal must leave the existing owner usable")
    }

    func testAcceptedSoftwareRemoverOpenClosesAndFencesWithoutDeletingBrowserProfiles() throws {
        _ = NSApplication.shared
        let (service, _) = try destination()
        var reads = 0, deletes = 0, opens = 0
        let manager = WorkspaceWindows(fetchProfileIdentifiers: { reads += 1; return [] },
                                       removeProfile: { _ in deletes += 1 })
        manager.update([service])
        let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
        func owned() -> [WorkspaceWindow] {
            NSApp.windows.filter { !prior.contains(ObjectIdentifier($0)) }
                .compactMap { $0.windowController as? WorkspaceWindow }
        }
        defer { owned().forEach { $0.close() } }
        manager.open(service)
        let controller = try XCTUnwrap(owned().first)
        let page = try XCTUnwrap(controller.webView.navigationDelegate as? WorkspacePage)
        let window = controller.window
        XCTAssertTrue(try manager.openSoftwareRemover {
            opens += 1
            XCTAssertTrue(controller.window === window && page.owner === controller)
            XCTAssertTrue(page.webView.navigationDelegate === page)
            XCTAssertTrue(manager.hasVisibleWindow, "The package open must be accepted before any page closes")
            return true
        })
        XCTAssertEqual(opens, 1)
        XCTAssertNil(controller.window)
        XCTAssertTrue(controller.closed && page.retired)
        XCTAssertNil(page.owner)
        XCTAssertNil(page.webView.navigationDelegate); XCTAssertNil(page.webView.uiDelegate)
        XCTAssertNil(page.webView.superview)
        XCTAssertFalse(manager.hasVisibleWindow)
        manager.update([service]); manager.open(service); manager.newWindow()
        XCTAssertFalse(manager.hasVisibleWindow)
        XCTAssertFalse(owned().contains { $0.window?.isVisible == true })
        XCTAssertEqual(reads, 0); XCTAssertEqual(deletes, 0, "Opening the remover is not optional profile-cleanup consent")
    }

    func testDownloadAdmittedDuringAcceptedOpenKeepsWindowsAndDoesNotOpenAgain() throws {
        _ = NSApplication.shared
        let (service, _) = try destination()
        var opens = 0
        let manager = WorkspaceWindows(fetchProfileIdentifiers: { XCTFail("No profile enumeration is authorized"); return [] },
                                       removeProfile: { _ in XCTFail("No profile removal is authorized") })
        manager.update([service])
        let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
        func owned() -> [WorkspaceWindow] {
            NSApp.windows.filter { !prior.contains(ObjectIdentifier($0)) }
                .compactMap { $0.windowController as? WorkspaceWindow }
        }
        defer { owned().forEach { $0.close() } }
        manager.open(service)
        let controller = try XCTUnwrap(owned().first)
        let window = controller.window
        let page = try XCTUnwrap(controller.webView.navigationDelegate as? WorkspacePage)
        XCTAssertThrowsError(try manager.openSoftwareRemover {
            opens += 1; page.expectDownload(); return true
        }) {
            XCTAssertEqual($0 as? WorkspaceWindows.RemovalError, .downloadsInProgress)
        }
        XCTAssertEqual(opens, 1)
        XCTAssertTrue(controller.window === window && controller.webView === page.webView)
        XCTAssertTrue(page.owner === controller && page.webView.navigationDelegate === page)
        XCTAssertTrue(page.hasActiveDownloads && manager.hasVisibleWindow)
        XCTAssertFalse(page.retired)
        manager.open(service); manager.newWindow()
        XCTAssertEqual(owned().count, 2)
        XCTAssertEqual(opens, 1, "An accepted external open is never repeated after the second download check refuses")
    }

    func testNamedProfileRemovalIncludesForgottenIdentifiersAndChecksAgain() async throws {
        let current = UUID(), forgotten = UUID()
        var reads = 0
        var removed: [UUID] = []
        let manager = WorkspaceWindows(fetchProfileIdentifiers: {
            reads += 1
            return reads == 1 ? [forgotten, current, forgotten] : []
        }, removeProfile: { removed.append($0) })
        manager.update([])
        try await manager.clearNamedBrowserProfiles()
        XCTAssertEqual(Set(removed), [current, forgotten])
        XCTAssertEqual(removed.count, 2)
        XCTAssertEqual(reads, 2, "Successful delete callbacks alone do not establish an empty enumeration")
    }
    func testNamedProfileRemovalRefusesOversizedEnumerationBeforeDeletingAnything() async {
        let identifiers = (0...WorkspaceWindows.maximumProfilesForRemoval).map { _ in UUID() }
        var deletes = 0
        let manager = WorkspaceWindows(fetchProfileIdentifiers: { identifiers }, removeProfile: { _ in deletes += 1 })
        do {
            try await manager.clearNamedBrowserProfiles()
            XCTFail("Unbounded enumeration must not start deletion")
        } catch {
            XCTAssertEqual(error as? WorkspaceWindows.RemovalError, .tooManyProfiles)
        }
        XCTAssertEqual(deletes, 0)
    }
    func testNamedProfileRemovalReportsTheOriginalOSErrorWithoutRetry() async {
        let original = NSError(domain: "SyntheticProfileRemoval", code: 7)
        var reads = 0, deletes = 0
        let manager = WorkspaceWindows(fetchProfileIdentifiers: { reads += 1; return [UUID()] },
                                       removeProfile: { _ in deletes += 1; throw original })
        do {
            try await manager.clearNamedBrowserProfiles()
            XCTFail("An OS failure is not completed removal")
        } catch {
            XCTAssertTrue((error as NSError) === original)
        }
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(deletes, 1)
    }
    func testNamedProfileRemovalRefusesResidualAndNewProfilesWithoutAnotherDelete() async {
        let original = UUID()
        for residual in [original, UUID()] {
            var reads = 0
            var removed: [UUID] = []
            let manager = WorkspaceWindows(fetchProfileIdentifiers: {
                reads += 1; return reads == 1 ? [original] : [residual]
            }, removeProfile: { removed.append($0) })
            do {
                try await manager.clearNamedBrowserProfiles()
                XCTFail("A remaining or concurrently created profile must stay incomplete")
            } catch {
                XCTAssertEqual(error as? WorkspaceWindows.RemovalError, .profilesRemain)
            }
            XCTAssertEqual(reads, 2)
            XCTAssertEqual(removed, [original], "Readback never begins another deletion pass")
        }
    }
    func testSoftwareRemovalReleasesRetiredPagesAndFreezesEveryWorkspaceEntry() async throws {
        _ = NSApplication.shared
        let local = try ManagedLocalInstallation(root: "/example/installed", home: "/example/data",
                                                origin: "https://workspace.example.test:8941")
        var registry = ServiceRegistry()
        let first = try registry.adoptInstalled(local)
        let second = try registry.registerWorkspace(address: "https://other.example.test", name: "Other computer")
        let manager = WorkspaceWindows(fetchProfileIdentifiers: { [] }, removeProfile: { _ in XCTFail("No profiles were enumerated") })
        manager.update(registry.services)
        var manageCalls = 0
        manager.manageConnections = { manageCalls += 1 }
        let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
        func owned() -> [WorkspaceWindow] {
            NSApp.windows.filter { !prior.contains(ObjectIdentifier($0)) }
                .compactMap { $0.windowController as? WorkspaceWindow }
        }
        defer { owned().forEach { $0.close() } }
        manager.open(first)
        var controller: WorkspaceWindow? = try XCTUnwrap(owned().first)
        weak var retiredPage = controller?.webView
        controller?.select(second)
        weak var activePage = controller?.webView
        manager.update([second])
        manager.open(second, newWindow: true)
        controller = nil

        try await manager.clearNamedBrowserProfiles()
        XCTAssertFalse(manager.hasVisibleWindow)
        XCTAssertNil(retiredPage?.navigationDelegate)
        XCTAssertNil(retiredPage?.uiDelegate)
        XCTAssertNil(retiredPage?.superview)
        XCTAssertNil(activePage?.navigationDelegate)
        XCTAssertNil(activePage?.superview)
        manager.update(registry.services)
        manager.open(first); manager.openReset(first); manager.newWindow(); manager.showComputers()
        XCTAssertFalse(manager.hasVisibleWindow)
        XCTAssertFalse(owned().contains { $0.window?.isVisible == true })
        XCTAssertEqual(manageCalls, 0)
        XCTAssertEqual(registry.services.count, 2, "The browser owner does not remove connections")
    }
    func testPendingDownloadOnRetiredClosedPageRefusesRemovalBeforeOtherWindowsClose() async throws {
        _ = NSApplication.shared
        let (first, _) = try destination()
        let (second, _) = try destination()
        var reads = 0
        let manager = WorkspaceWindows(fetchProfileIdentifiers: { reads += 1; return [] },
                                       removeProfile: { _ in XCTFail("Download refusal cannot delete profiles") })
        manager.update([first, second])
        let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
        func owned() -> [WorkspaceWindow] {
            NSApp.windows.filter { !prior.contains(ObjectIdentifier($0)) }
                .compactMap { $0.windowController as? WorkspaceWindow }
        }
        defer { owned().forEach { $0.close() } }
        manager.open(first)
        let controller = try XCTUnwrap(owned().first)
        let page = try XCTUnwrap(controller.webView.navigationDelegate as? WorkspacePage)
        // This is the interval after WebKit accepts .download and before its
        // didBecome callback. An absent callback must not be treated as idle.
        page.expectDownload()
        controller.select(second)
        var renewed = first; renewed.hostIdentity = "renewed-host"
        manager.update([renewed, second])
        XCTAssertTrue(page.retired)
        controller.select(renewed)
        XCTAssertFalse(controller.webView === page.webView, "A replacement page must retain the old download's admission")
        controller.close()
        XCTAssertTrue(controller.closed)
        manager.open(second, newWindow: true)
        XCTAssertTrue(manager.hasVisibleWindow)
        do {
            try await manager.clearNamedBrowserProfiles()
            XCTFail("Closing or retiring a page cannot hide its pending download")
        } catch {
            XCTAssertEqual(error as? WorkspaceWindows.RemovalError, .downloadsInProgress)
        }
        XCTAssertEqual(reads, 0)
        XCTAssertTrue(manager.hasVisibleWindow, "Refusal must precede closing unrelated pages")
        XCTAssertTrue(page.hasActiveDownloads)
    }
    func testConcurrentProfileRemovalIsRefusedWhileTheOriginalEnumerationWaits() async throws {
        let entered = expectation(description: "Original enumeration admitted")
        var reply: CheckedContinuation<[UUID], Never>?
        var reads = 0
        let manager = WorkspaceWindows(fetchProfileIdentifiers: {
            reads += 1
            if reads != 1 { return [] }
            return await withCheckedContinuation { reply = $0; entered.fulfill() }
        }, removeProfile: { _ in XCTFail("The empty original needs no deletion") })
        let original = Task { try await manager.clearNamedBrowserProfiles() }
        await fulfillment(of: [entered], timeout: 5)
        do {
            try await manager.clearNamedBrowserProfiles()
            XCTFail("A suspended original must retain admission")
        } catch {
            XCTAssertEqual(error as? WorkspaceWindows.RemovalError, .removalInProgress)
        }
        reply?.resume(returning: []); reply = nil
        try await original.value
        XCTAssertEqual(reads, 2)
    }
    func testActualWebKitEnumerationAndRemovalOfForgottenNamedProfiles() async throws {
        _ = NSApplication.shared
        let (service, target) = try destination()
        let owned = Set([WorkspaceWindow.profileIdentifier(target), UUID()])
        weak var seedOwner: WorkspaceWindows?
        weak var seedPage: WKWebView?
        let seedStores = NSHashTable<WKWebsiteDataStore>.weakObjects()
        func cleanOwned() async throws {
            let identifiers = await WKWebsiteDataStore.allDataStoreIdentifiers
            for identifier in identifiers where owned.contains(identifier) {
                try await WKWebsiteDataStore.remove(forIdentifier: identifier)
            }
        }
        func seedCookie(_ identifier: UUID) async throws {
            var store: WKWebsiteDataStore? = autoreleasepool { WKWebsiteDataStore(forIdentifier: identifier) }
            seedStores.add(store!)
            defer { autoreleasepool { store = nil } }
            let cookie = try XCTUnwrap(HTTPCookie(properties: [.domain: "workspace.example.test", .path: "/",
                .name: "synthetic-profile", .value: "test-only"]))
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                autoreleasepool {
                    store!.httpCookieStore.setCookie(cookie) { done.resume() }
                }
            }
        }
        func seedProfiles() async throws {
            var manager: WorkspaceWindows? = WorkspaceWindows()
            seedOwner = manager
            defer {
                autoreleasepool {
                    do { try manager?.closeForSoftwareRemoval() }
                    catch { XCTFail("Seed owner teardown also failed: \(error)") }
                    manager = nil
                }
            }
            let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
            autoreleasepool {
                manager?.update([service]); manager?.open(service)
                let controller = NSApp.windows.filter { !prior.contains(ObjectIdentifier($0)) }
                    .compactMap { $0.windowController as? WorkspaceWindow }.first
                seedPage = controller?.webView
            }
            XCTAssertNotNil(seedPage)
            for identifier in owned {
                try await seedCookie(identifier)
            }
            let before = await WKWebsiteDataStore.allDataStoreIdentifiers
            XCTAssertTrue(owned.isSubset(of: Set(before)))
        }
        var firstError: Error?
        do {
            try await seedProfiles()
            // NativeSettingsRemoval uses a fresh owner in its separate app
            // entry. Release this fixture's seed owners before exercising that
            // path; neither elapsed time nor a repeated delete proves release.
            let released = autoreleasepool {
                (owner: seedOwner == nil, page: seedPage == nil, stores: seedStores.allObjects.isEmpty)
            }
            print("WEBKIT_SEED_RELEASE ownerReleased=\(released.owner) pageReleased=\(released.page) storesReleased=\(released.stores)")
            guard released.owner && released.page else {
                throw NSError(domain: "SyntheticWebKitFixtureLifetime", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "The seed owner or page remains alive"])
            }
            // Other tests' or users' stores are never cleanup targets,
            // including the default store.
            var lifetimeError: NSError?
            let manager = WorkspaceWindows(fetchProfileIdentifiers: {
                guard lifetimeError == nil else { return [] }
                let identifiers = await WKWebsiteDataStore.allDataStoreIdentifiers
                // Observe store release at the existing API boundary, after
                // enumeration completes and before any deletion is attempted.
                guard autoreleasepool(invoking: { seedStores.allObjects.isEmpty }) else {
                    lifetimeError = NSError(domain: "SyntheticWebKitFixtureLifetime", code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "The seed data store remains alive after identifier enumeration"])
                    return []
                }
                return identifiers.filter { owned.contains($0) }
            }, removeProfile: { try await WKWebsiteDataStore.remove(forIdentifier: $0) })
            try await manager.clearNamedBrowserProfiles()
            if let lifetimeError { throw lifetimeError }
            let after = await WKWebsiteDataStore.allDataStoreIdentifiers
            XCTAssertTrue(owned.isDisjoint(with: Set(after)))
        } catch { firstError = error }
        do { try await cleanOwned() }
        catch {
            if firstError != nil { XCTFail("Owned profile cleanup also failed: \(error)") }
            else { throw error }
        }
        if let firstError { throw firstError }
    }
    func testCancellationDuringFinalReadbackCannotReportCompleteRemoval() async {
        let entered = expectation(description: "Final enumeration started")
        var reply: CheckedContinuation<[UUID], Never>?
        var reads = 0
        let manager = WorkspaceWindows(fetchProfileIdentifiers: {
            reads += 1
            if reads == 1 { return [] }
            return await withCheckedContinuation { reply = $0; entered.fulfill() }
        }, removeProfile: { _ in XCTFail("Empty enumeration cannot delete profiles") })
        let original = Task { try await manager.clearNamedBrowserProfiles() }
        await fulfillment(of: [entered], timeout: 5)
        original.cancel(); reply?.resume(returning: []); reply = nil
        do {
            try await original.value
            XCTFail("Cancellation while observing completion is not a completed operation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(reads, 2)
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
