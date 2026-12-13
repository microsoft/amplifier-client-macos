#if os(macOS)
import AppKit
import WebKit
import Network
import XCTest
import ClientCore
@testable import WorkspaceKit

@MainActor final class WorkspaceChromeTests: XCTestCase {
    let geometry = WorkspaceChromeGeometry(
        viewport: WorkspaceChromeRect(x: 0, y: 0, width: 1160, height: 800),
        title: WorkspaceChromeRect(x: 80, y: 0, width: 1080, height: 48), scale: 1)
    var layout: [String: Any] {
        ["version": 1, "type": "layout", "revision": 1,
         "viewport": ["width": 1160, "height": 800],
         "dragRegions": [["x": 300, "y": 0, "width": 200, "height": 48]],
         "background": "#18202A"]
    }
    func testRejectsGeometryOutsideTitleAndInteractiveControlBoundary() {
        XCTAssertNotNil(WorkspaceChromeMessage.read(layout, geometry: geometry))
        let invalidRegions: [[String: Any]] = [
            ["x": 0, "y": 0, "width": 80, "height": 48],
            ["x": 300, "y": 48, "width": 200, "height": 20],
            ["x": 1150, "y": 0, "width": 20, "height": 20],
            ["x": 300, "y": 0, "width": 0, "height": 48],
            ["x": true, "y": 0, "width": 200, "height": 48],
            ["x": Double.nan, "y": 0, "width": 200, "height": 48]
        ]
        for region in invalidRegions {
            var value = layout; value["dragRegions"] = [region]
            XCTAssertNil(WorkspaceChromeMessage.read(value, geometry: geometry))
        }
        var value = layout
        value["dragRegions"] = Array(repeating: ["x": 300, "y": 0, "width": 200, "height": 48], count: 65)
        XCTAssertNil(WorkspaceChromeMessage.read(value, geometry: geometry))
    }
    func testRefusesArbitraryNativeMessagesAndMalformedState() {
        let invalidFields: [(String, Any)] = [
            ("version", true), ("version", 2), ("type", "execute"),
            ("background", "red"), ("background", "#ff000080"),
            ("background", "#１２３４５６"), ("serviceID", "other-registration"),
            ("viewport", ["width": Double.infinity, "height": 800]),
            ("viewport", ["width": 0, "height": 800])
        ]
        for (key, value) in invalidFields {
            var message = layout; message[key] = value
            XCTAssertNil(WorkspaceChromeMessage.read(message, geometry: geometry))
        }
        var message = layout; message["background"] = NSNull()
        XCTAssertNotNil(WorkspaceChromeMessage.read(message, geometry: geometry))
        XCTAssertNil(WorkspaceChromeMessage.read(["version": 1, "type": "computers", "revision": 1,
            "anchor": ["x": 1150, "y": 0, "width": 100, "height": 32]], geometry: geometry))
    }
    func testVersionTwoSettingsHasClosedShapeAndNeverChangesVersionOne() {
        var value = layout; value["version"] = 2; value["settings"] = NSNull()
        XCTAssertNil(WorkspaceChromeMessage.read(value, geometry: geometry))
        XCTAssertNotNil(WorkspaceChromeMessage.read(value, geometry: geometry, version: 2))
        for group in [NSNull() as Any, "general", "ai", "computers", "appearance", "updates", "privacy"] {
            value["settings"] = ["group": group]
            XCTAssertNotNil(WorkspaceChromeMessage.read(value, geometry: geometry, version: 2))
        }
        let invalids: [Any] = [true, "updates", [String: Any](), ["group": "chat-input"], ["group": "reset"],
                              ["group": "updates", "command": "start"], ["group": true]]
        for invalid in invalids {
            value["settings"] = invalid
            XCTAssertNil(WorkspaceChromeMessage.read(value, geometry: geometry, version: 2))
        }
        value.removeValue(forKey: "settings")
        XCTAssertNil(WorkspaceChromeMessage.read(value, geometry: geometry, version: 2))
        XCTAssertNil(WorkspaceChromeMessage.read(layout, geometry: geometry, version: 2))
        let computers: [String: Any] = ["version": 2, "type": "computers", "revision": 1,
            "anchor": ["x": 90, "y": 8, "width": 100, "height": 32]]
        XCTAssertNotNil(WorkspaceChromeMessage.read(computers, geometry: geometry, version: 2))
        XCTAssertNil(WorkspaceChromeMessage.read(computers.merging(["settings": NSNull()]) { _, new in new },
                                               geometry: geometry, version: 2))
    }
    func testWellFormedPriorViewportIsDiscardedWithoutBecomingInvalidInput() {
        var message = layout; message["viewport"] = ["width": 1100, "height": 800]
        guard case .staleLayout? = WorkspaceChromeMessage.read(message, geometry: geometry) else {
            return XCTFail("A valid prior viewport is an ordinary resize race")
        }
        message["background"] = "not a color"
        XCTAssertNil(WorkspaceChromeMessage.read(message, geometry: geometry))
    }
    func testFullscreenHasNoDraggableWebRegions() {
        let fullscreen = WorkspaceChromeGeometry(viewport: geometry.viewport, title: nil, scale: 1)
        XCTAssertNil(WorkspaceChromeMessage.read(layout, geometry: fullscreen))
        var message = layout; message["dragRegions"] = []
        XCTAssertNotNil(WorkspaceChromeMessage.read(message, geometry: fullscreen))
        XCTAssertNotNil(WorkspaceChromeMessage.read(["version": 1, "type": "computers", "revision": 1,
            "anchor": ["x": 12, "y": 8, "width": 100, "height": 32]], geometry: fullscreen))
    }
    func testNativeHitTestingLeavesControlsAndPageEditingToTheirOwners() {
        let parent = NSView(frame: NSRect(x: 0, y: 0, width: 1000, height: 800))
        let overlay = WorkspaceDragView(frame: parent.bounds); parent.addSubview(overlay)
        overlay.regions = [NSRect(x: 300, y: 0, width: 200, height: 48)]
        XCTAssertTrue(overlay.hitTest(parent.convert(NSPoint(x: 350, y: 20), from: overlay)) === overlay)
        XCTAssertNil(overlay.hitTest(parent.convert(NSPoint(x: 20, y: 20), from: overlay)))
        XCTAssertNil(overlay.hitTest(parent.convert(NSPoint(x: 350, y: 200), from: overlay)))
    }

    func testTitlebarDoubleClickUsesNativeActionsAndSystemChoice() {
        _ = NSApplication.shared
        let name = "workspace-titlebar-tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let window = TitlebarActionWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let overlay = WorkspaceDragView(frame: window.contentView!.bounds)
        window.contentView!.addSubview(overlay); defer { window.close() }
        defaults.set("Maximize", forKey: "AppleActionOnDoubleClick")
        overlay.performDoubleClick(defaults: defaults)
        XCTAssertEqual(window.zoomActions, 1); XCTAssertEqual(window.minimizeActions, 0)
        defaults.set("Minimize", forKey: "AppleActionOnDoubleClick")
        overlay.performDoubleClick(defaults: defaults)
        XCTAssertEqual(window.zoomActions, 1); XCTAssertEqual(window.minimizeActions, 1)
        defaults.set("None", forKey: "AppleActionOnDoubleClick")
        overlay.performDoubleClick(defaults: defaults)
        XCTAssertEqual(window.zoomActions, 1); XCTAssertEqual(window.minimizeActions, 1)
    }

    func testFinishRetriesMissedCommitBindingWithoutResettingOrRevivingAnInvalidDocument() async throws {
        _ = NSApplication.shared
        let server = try PresentationServer(); defer { server.stop() }
        let port = try await server.start()
        let service = try RegisteredService(address: "http://127.0.0.1:\(port)")
        let controller = WorkspaceWindow(destination: try WorkspaceDestination(service: service))
        controller.update([service]); controller.show(); defer { controller.close() }
        let web = controller.webView
        let page = try XCTUnwrap(web.navigationDelegate as? WorkspacePage)
        // Load the real document-start scripts without automatic delegate callbacks.
        web.navigationDelegate = nil
        defer { web.navigationDelegate = page }
        web.load(URLRequest(url: URL(string: service.address)!))
        try await eventually(page: web, controller: controller) {
            try await web.evaluateJavaScript("document.readyState === 'complete' && !!window.amplifierWindow") as? Bool == true
        }
        // A commit-time activation can be unavailable while the document remains
        // committed. Finish must recover it through the same validated binding.
        page.owner = nil; page.chrome.didCommit(); page.owner = controller
        let beforeFinish = try await state(web)
        XCTAssertNil(beforeFinish)
        page.webView(web, didFinish: nil)
        try await eventually(page: web, controller: controller) {
            try await self.state(web) != nil && page.chrome.publishedGeometry == controller.chromeGeometry()
        }
        let revision = page.chrome.revision
        for _ in 0..<3 { page.webView(web, didFinish: nil) }
        let unchanged = try await state(web)
        XCTAssertEqual(unchanged?["revision"] as? Int, revision, "Finish is idempotent for a bound document")

        // A pending finish-time lookup may not cross an invalidation generation.
        page.chrome.deactivate(); page.webView(web, didFinish: nil); page.chrome.invalidate()
        _ = try await state(web)
        let invalidated = try await state(web)
        XCTAssertNil(invalidated); XCTAssertNil(page.chrome.publishedGeometry)
        page.webView(web, didFinish: nil)
        let afterLateFinish = try await state(web)
        XCTAssertNil(afterLateFinish, "Finish alone cannot declare an invalid document committed")
    }

    func testFailedGeometryPublicationIsRetriedOnTheNextOrdinaryUpdate() async throws {
        _ = NSApplication.shared
        let server = try PresentationServer(); defer { server.stop() }
        let port = try await server.start()
        let service = try RegisteredService(address: "http://127.0.0.1:\(port)")
        let controller = WorkspaceWindow(destination: try WorkspaceDestination(service: service))
        controller.update([service]); controller.show(); defer { controller.close() }
        let web = controller.webView
        web.load(URLRequest(url: URL(string: service.address)!))
        let page = try XCTUnwrap(web.navigationDelegate as? WorkspacePage)
        try await eventually(page: web, controller: controller) {
            try await self.state(web) != nil && page.chrome.publishedGeometry == controller.chromeGeometry()
        }
        let originalRevision = page.chrome.revision
        // Fail the actual isolated-world evaluation, not a mock transport.
        _ = try await isolated(web, """
        window.savedPresentationDispatch = window.dispatchEvent;
        window.failedPublications = 0;
        window.dispatchEvent = () => { window.failedPublications += 1; throw new Error('Synthetic publication failure'); };
        true;
        """)
        page.chrome.updateGeometry(force: true)
        try await eventually(page: web, controller: controller) {
            let failures = try await self.isolated(web, "window.failedPublications") as? Int
            return failures == 1 && page.chrome.publishedGeometry == nil
        }
        let failedRevision = page.chrome.revision
        XCTAssertGreaterThan(failedRevision, originalRevision)
        let undelivered = try await state(web)
        XCTAssertEqual(undelivered?["revision"] as? Int, originalRevision)
        _ = try await isolated(web, "window.dispatchEvent = window.savedPresentationDispatch; true")
        page.chrome.updateGeometry() // No force, resize or new document required.
        try await eventually(page: web, controller: controller) {
            try await self.state(web)?["revision"] as? Int == page.chrome.revision
                && page.chrome.publishedGeometry == controller.chromeGeometry()
        }
        XCTAssertGreaterThan(page.chrome.revision, failedRevision)
        let deliveredRevision = page.chrome.revision
        page.chrome.updateGeometry()
        XCTAssertEqual(page.chrome.revision, deliveredRevision, "Confirmed geometry is cached without a revision loop")
        page.chrome.updateGeometry(force: true); page.chrome.invalidate()
        _ = try await state(web)
        XCTAssertNil(page.chrome.publishedGeometry, "A late success cannot repopulate an invalidated document's cache")
    }

    func testMalformedDragRectanglesClearHitRegionsButTheSameDocumentCanRecover() async throws {
        _ = NSApplication.shared
        let server = try PresentationServer(); defer { server.stop() }
        let port = try await server.start()
        let service = try RegisteredService(address: "http://127.0.0.1:\(port)")
        let controller = WorkspaceWindow(destination: try WorkspaceDestination(service: service))
        controller.update([service]); controller.show(); defer { controller.close() }
        let web = controller.webView
        web.load(URLRequest(url: URL(string: service.address)!))
        try await eventually(page: web, controller: controller) { try await self.state(web) != nil }
        try await sendLayout(web)
        try await eventually(page: web, controller: controller) {
            controller.chromeIntegrated && controller.window?.appearance?.name == .darkAqua
        }
        let dragView = try XCTUnwrap(controller.window?.contentView?.subviews.compactMap { $0 as? WorkspaceDragView }.first)
        func report(_ regions: String) async throws {
            _ = try await web.evaluateJavaScript("""
            (() => {
              const state = amplifierWindow.getState(), rect = state.rect;
              amplifierWindow.postMessage({version:state.version,type:'layout',revision:state.revision,
                viewport:{width:innerWidth,height:innerHeight},dragRegions:\(regions),background:'#18202A'});
            })()
            """)
        }
        let valid = "[{x:rect.x+10,y:rect.y,width:100,height:rect.height}]"
        for invalid in ["[{x:0,y:0,width:20,height:20}]", "[{x:-1,y:0,width:100,height:20}]",
                        "[{x:300,y:0,width:0,height:20}]"] {
            try await report(valid)
            try await eventually(page: web, controller: controller) { !dragView.regions.isEmpty }
            let before = try await state(web)
            try await report(invalid)
            try await eventually(page: web, controller: controller) { dragView.regions.isEmpty }
            let rejected = try await state(web)
            XCTAssertNotNil(rejected)
            XCTAssertEqual(rejected?["revision"] as? Int, before?["revision"] as? Int)
            XCTAssertTrue(controller.chromeIntegrated)
            XCTAssertEqual(controller.window?.titleVisibility, .hidden, "Safe native clearance survives a bad rectangle")
        }
        try await report(valid)
        try await eventually(page: web, controller: controller) { !dragView.regions.isEmpty }
        XCTAssertTrue(controller.chromeIntegrated, "The next valid report restores dragging without navigation or reactivation")
    }

    func testActualWebKitHandshakeBindingFallbackAndZoom() async throws {
        let app = NSApplication.shared
        let priorPolicy = app.activationPolicy()
        app.setActivationPolicy(.regular); app.finishLaunching()
        defer { app.setActivationPolicy(priorPolicy) }
        let server = try PresentationServer(); defer { server.stop() }
        let port = try await server.start()
        let service = try RegisteredService(address: "http://127.0.0.1:\(port)", name: "Synthetic computer")
        let controller = WorkspaceWindow(destination: try WorkspaceDestination(service: service))
        controller.update([service]); controller.show()
        defer { controller.close() }
        let page = controller.webView
        page.load(URLRequest(url: URL(string: service.address)!))
        try await eventually(page: page, controller: controller) { try await self.state(page) != nil }
        XCTAssertFalse(controller.chromeIntegrated, "Sign-in and older clients keep the normal titlebar until layout")
        let initial = try await state(page)
        try assertTitleAlignsWithButtons(controller, state: XCTUnwrap(initial))
        let exposed = try await page.evaluateJavaScript("typeof window.webkit?.messageHandlers?.amplifierPresentation") as? String
        let isolated = try await page.evaluateJavaScript("typeof window.__amplifierPresentation") as? String
        XCTAssertEqual(exposed, "undefined"); XCTAssertEqual(isolated, "undefined")
        try await eventually(page: page, controller: controller) { try await page.evaluateJavaScript("document.querySelector('iframe')?.contentDocument?.readyState === 'complete'") as? Bool == true }
        let iframeAPI = try await page.evaluateJavaScript("typeof document.querySelector('iframe').contentWindow.amplifierWindow") as? String
        XCTAssertEqual(iframeAPI, "undefined")
        _ = try await page.evaluateJavaScript("document.querySelector('textarea').value = 'keep this draft'")

        try await sendLayout(page)
        try await eventually(page: page, controller: controller) { controller.chromeIntegrated }
        try await sendLayout(page)
        try await eventually(page: page, controller: controller) { controller.window?.appearance?.name == .darkAqua }
        let boundValue = try await state(page)
        let bound = try XCTUnwrap(boundValue)
        try assertTitleAlignsWithButtons(controller, state: bound)
        let revision = try XCTUnwrap(bound["revision"] as? Int)
        try await sendLayout(page)
        let unchanged = try await state(page)
        XCTAssertEqual(unchanged?["revision"] as? Int, revision, "Unchanged layout must not start a revision loop")
        let oldViewportValue = try await page.evaluateJavaScript("({width:innerWidth,height:innerHeight})")
        let oldViewport = try XCTUnwrap(oldViewportValue as? [String: Double])
        let frame = controller.window!.frame
        controller.window!.setFrame(NSRect(x: frame.minX, y: frame.minY, width: frame.width + 40, height: frame.height), display: true)
        try await eventually(page: page, controller: controller) { ((try await self.state(page))?["revision"] as? Int ?? 0) > revision }
        _ = try await page.evaluateJavaScript("""
        (() => {
          const revision = amplifierWindow.getState().revision;
          amplifierWindow.postMessage({version:1,type:'layout',revision,
            viewport:{width:\(oldViewport["width"]!),height:\(oldViewport["height"]!)},dragRegions:[],background:'#18202A'});
          window.presentationTest.setBackground('#FFFFFF');
        })()
        """)
        try await eventually(page: page, controller: controller) { controller.chromeIntegrated && controller.window?.appearance?.name == .aqua }
        let afterResize = try await state(page)
        XCTAssertNotNil(afterResize, "A stale viewport must leave the same document able to send its next valid layout")
        try assertTitleAlignsWithButtons(controller, state: XCTUnwrap(afterResize))
        for _ in 0..<10 { controller.zoomIn(nil) }
        try await eventually(page: page, controller: controller) { (try await self.state(page))?["scale"] as? Double == controller.webView.pageZoom }
        let enlargedValue = try await state(page)
        let enlarged = try XCTUnwrap(enlargedValue)
        XCTAssertEqual(enlarged["scale"] as? Double ?? 0, 2, accuracy: 0.0001)
        try assertTitleAlignsWithButtons(controller, state: enlarged)
        _ = try await page.evaluateJavaScript("amplifierWindow.postMessage({version:1,type:'layout',revision:\(revision),viewport:{width:innerWidth,height:innerHeight},dragRegions:[],background:'#FF0000'})")
        XCTAssertTrue(controller.chromeIntegrated, "Obsolete layouts are ignored after zoom")
        _ = try await page.evaluateJavaScript("amplifierWindow.postMessage({version:1,type:'execute',revision:amplifierWindow.getState().revision})")
        try await eventually(page: page, controller: controller) {
            let current = try await self.state(page)
            return !controller.chromeIntegrated && current == nil
        }
        let draft = try await page.evaluateJavaScript("document.querySelector('textarea').value") as? String
        XCTAssertEqual(draft, "keep this draft")
        XCTAssertEqual(controller.window?.titleVisibility, .visible)

        page.load(URLRequest(url: URL(string: service.address + "/next")!))
        try await eventually(page: page, controller: controller) { try await self.state(page) != nil && page.url?.path == "/next" }
        XCTAssertFalse(controller.chromeIntegrated, "A new document must perform its own handshake")
        try await sendLayout(page)
        try await eventually(page: page, controller: controller) { controller.chromeIntegrated }
        var renamed = service; renamed.name = "Renamed computer"
        controller.update([renamed])
        try await eventually(page: page, controller: controller) { (try await self.state(page))?["computerName"] as? String == "Renamed computer" }
        XCTAssertEqual(controller.window?.title, "Amplifier — Renamed computer")
        controller.update([])
        XCTAssertFalse(controller.chromeIntegrated)
        XCTAssertTrue(controller.retired)
    }

    func testPairedVersionThreeShowsOnlyBoundMountedSettingsAndResetsOnInvalidMessage() async throws {
        let app = NSApplication.shared
        let priorPolicy = app.activationPolicy()
        app.setActivationPolicy(.regular); app.finishLaunching()
        defer { app.setActivationPolicy(priorPolicy) }
        let server = try PresentationServer(); defer { server.stop() }
        let port = try await server.start()
        let service = try RegisteredService(address: "http://127.0.0.1:\(port)")
        var groups: [WorkspaceSettingsSection?] = []
        let controller = WorkspaceWindow(destination: try WorkspaceDestination(service: service), makeLocalSettings: { _ in
            WorkspaceLocalSettings(view: NSView(frame: NSRect(x: 0, y: 0, width: 540, height: 680)),
                present: { group, saved, nativeOnly in
                    XCTAssertEqual(saved?.id, service.id); XCTAssertFalse(nativeOnly); groups.append(group)
                })
        })
        controller.update([service]); controller.show(); defer { controller.close() }
        let page = controller.webView
        page.load(URLRequest(url: URL(string: service.address)!))
        try await eventually(page: page, controller: controller) { try await self.state(page) != nil }
        let adapter = try await page.evaluateJavaScript("amplifierWindow.version") as? Int
        let initial = try await state(page)
        XCTAssertEqual(adapter, 3); XCTAssertEqual(initial?["version"] as? Int, 3)
        XCTAssertEqual(initial?["localMaintenance"] as? Bool, false)
        controller.localMaintenance = { $0 == service }
        (page.navigationDelegate as? WorkspacePage)?.chrome.updateGeometry(force: true)
        try await eventually(page: page, controller: controller) {
            try await self.state(page)?["localMaintenance"] as? Bool == true
        }
        try await sendLayout(page)
        _ = try await page.evaluateJavaScript("presentationTest.setSettings({group:'updates'})")
        try await eventually(page: page, controller: controller) { controller.settingsPresentation == .group(.updates) }
        let count = groups.count
        try await sendLayout(page)
        XCTAssertEqual(groups.count, count, "Repeated layout does not replay native presentation/actions")
        _ = try await page.evaluateJavaScript("presentationTest.setSettings({group:null})")
        try await eventually(page: page, controller: controller) { controller.settingsPresentation == .index }
        XCTAssertFalse(controller.nativeSettingsVisible)
        _ = try await page.evaluateJavaScript("presentationTest.setSettings(null)")
        try await eventually(page: page, controller: controller) { controller.settingsPresentation == .hidden }
        _ = try await page.evaluateJavaScript("presentationTest.setSettings({group:'privacy'})")
        try await eventually(page: page, controller: controller) { controller.settingsPresentation == .group(.privacy) }
        _ = try await page.evaluateJavaScript("presentationTest.setSettings({group:'privacy',action:'reset'})")
        try await eventually(page: page, controller: controller) { try await self.state(page) == nil }
        XCTAssertEqual(controller.settingsPresentation, .hidden); XCTAssertFalse(controller.chromeIntegrated)
        XCTAssertEqual(groups, [.updates, .privacy])
    }

    func testSettingsWithoutClientLayoutAndOfflineSettingsRetainSameDocument() async throws {
        _ = NSApplication.shared
        let server = try PresentationServer(); defer { server.stop() }
        let port = try await server.start()
        let service = try RegisteredService(address: "http://127.0.0.1:\(port)")
        var presented: [(WorkspaceSettingsSection?, Bool)] = []
        let controller = WorkspaceWindow(destination: try WorkspaceDestination(service: service), makeLocalSettings: { _ in
            WorkspaceLocalSettings(view: NSView(frame: NSRect(x: 0, y: 0, width: 540, height: 680)),
                                   present: { section, _, nativeOnly in presented.append((section, nativeOnly)) })
        })
        controller.update([service]); controller.show(); defer { controller.close() }
        let page = controller.webView, window = controller.window
        page.load(URLRequest(url: URL(string: service.address)!))
        try await eventually(page: page, controller: controller) { try await self.state(page) != nil }
        _ = try await page.evaluateJavaScript("document.querySelector('textarea').value = 'unfinished draft'; window.name = 'kept document'; launchQueue.setConsumer(() => {})")
        XCTAssertFalse(controller.chromeIntegrated)
        controller.openSettings(.computers)
        XCTAssertTrue(controller.nativeSettingsVisible, "An injected bridge without a client layout must not hide local Settings")
        XCTAssertTrue(page.isHidden)
        XCTAssertEqual(presented.last?.0, .computers); XCTAssertEqual(presented.last?.1, true)
        try await eventually(page: page, controller: controller) { try await self.state(page) != nil }
        XCTAssertTrue(controller.window === window && controller.webView === page)
        let retainedDraft = try await page.evaluateJavaScript("document.querySelector('textarea').value") as? String
        let retainedDocument = try await page.evaluateJavaScript("window.name") as? String
        XCTAssertEqual(retainedDraft, "unfinished draft"); XCTAssertEqual(retainedDocument, "kept document")

        // A valid Chat layout is enough; Settings need not already be open.
        try await sendLayout(page)
        try await eventually(page: page, controller: controller) { controller.chromeIntegrated && !controller.nativeSettingsVisible }
        XCTAssertEqual(controller.settingsPresentation, .hidden); XCTAssertFalse(page.isHidden)
        controller.openSettings(.updates)
        XCTAssertFalse(controller.nativeSettingsVisible)
        _ = try await page.evaluateJavaScript("presentationTest.setSettings({group:'updates'})")
        try await eventually(page: page, controller: controller) { controller.settingsPresentation == .group(.updates) }
        _ = try await page.evaluateJavaScript("""
        window.retainedLayout = {version:3,type:'layout',revision:amplifierWindow.getState().revision,
          viewport:{width:innerWidth,height:innerHeight},dragRegions:[],background:null,settings:{group:'updates'}};
        """)
        controller.showNativeSettings(.updates)
        try await eventually(page: page, controller: controller) { try await self.state(page) == nil }
        _ = try await page.evaluateJavaScript("amplifierWindow.postMessage(retainedLayout)")
        controller.refresh()
        XCTAssertTrue(controller.nativeSettingsVisible)
        XCTAssertTrue(page.isHidden)
        XCTAssertFalse(controller.chromeIntegrated)

        // A retained page's notice can clear while the host remains stopped.
        // That is not an explicit request to leave native Settings.
        let retainedPage = try XCTUnwrap(page.navigationDelegate as? WorkspacePage)
        retainedPage.message("Synthetic retained page notice")
        XCTAssertTrue(controller.nativeSettingsVisible)
        retainedPage.message("")
        retainedPage.webView(page, didFinish: nil)
        // Drain an activation read and its following publication, if incorrectly
        // started, through the existing WebKit boundary without a clock delay.
        _ = try await state(page)
        let afterNotice = try await state(page)
        XCTAssertNil(afterNotice)
        XCTAssertTrue(controller.nativeSettingsVisible); XCTAssertTrue(page.isHidden)
        XCTAssertFalse(controller.chromeIntegrated)

        // The explicit online Settings command reactivates the same document.
        controller.openSettings(.updates)
        try await eventually(page: page, controller: controller) {
            controller.settingsPresentation == .group(.updates) && !controller.nativeSettingsVisible
        }
        XCTAssertFalse(page.isHidden)
        XCTAssertTrue(controller.window === window && controller.webView === page)
        let draft = try await page.evaluateJavaScript("document.querySelector('textarea').value") as? String
        let document = try await page.evaluateJavaScript("window.name") as? String
        XCTAssertEqual(draft, "unfinished draft"); XCTAssertEqual(document, "kept document")

        // Ordinary workspace and notification entry also leave offline Settings.
        controller.showNativeSettings(.updates); controller.select(service)
        XCTAssertFalse(controller.nativeSettingsVisible); XCTAssertFalse(page.isHidden)
        controller.showNativeSettings(.updates)
        controller.openChat(controller.destination.chat("synthetic-chat"))
        XCTAssertFalse(controller.nativeSettingsVisible); XCTAssertFalse(page.isHidden)
        XCTAssertTrue(controller.window === window && controller.webView === page)
    }

    func testActualWebKitOwnsCanvasBlobBeforeItsObjectURLIsRevoked() async throws {
        let app = NSApplication.shared
        let priorPolicy = app.activationPolicy()
        app.setActivationPolicy(.regular); app.finishLaunching()
        defer { app.setActivationPolicy(priorPolicy) }
        let server = try PresentationServer(); defer { server.stop() }
        let port = try await server.start()
        let service = try RegisteredService(address: "http://127.0.0.1:\(port)", name: "Synthetic computer")
        let controller = WorkspaceWindow(destination: try WorkspaceDestination(service: service))
        controller.update([service]); controller.show(); defer { controller.close() }
        let web = controller.webView
        web.load(URLRequest(url: URL(string: service.address)!))
        try await eventually(page: web, controller: controller) { try await self.state(web) != nil }
        let page = try XCTUnwrap(web.navigationDelegate as? WorkspacePage)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("workspace-download-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        defer { web.navigationDelegate = page }
        _ = try await web.evaluateJavaScript("document.querySelector('textarea').value = 'preserve this draft'")
        func save(to target: URL, brokenResponse: Bool = false, delay: UInt64 = 1_500_000_000,
                  afterDestination: (() -> Void)? = nil) async throws -> WorkspaceDownloadProbe {
            let finished = expectation(description: "WebKit settled the canvas download")
            let observer = WorkspaceDownloadProbe(page: page, target: target, finished: finished,
                                                   delay: delay, afterDestination: afterDestination)
            web.navigationDelegate = observer
            _ = try await web.evaluateJavaScript("""
            window.downloadURLRevoked = false;
            setTimeout(async () => {
              const link = document.createElement('a');
              link.download = 'résumé — canvas.md';
              if (\(brokenResponse ? "true" : "false")) {
                link.href = '/broken-download'; link.click(); return;
              }
              // Match canvas: an awaited fetch/blob before clicking an unattached
              // download link. The test bytes and origin contain no credentials.
              const response = await fetch('/canvas');
              const blob = new Blob([await response.text()], {type:'text/markdown;charset=utf-8'});
              const url = URL.createObjectURL(blob);
              link.href = url; link.click();
              setTimeout(() => { URL.revokeObjectURL(url); window.downloadURLRevoked = true; }, 1000);
            }, 0);
            """)
            await fulfillment(of: [finished], timeout: 15)
            return observer
        }
        // A valid save destination plus a truncated HTTP body exercises an
        // actual WebKit failure. A nonexistent parent is not a Save-panel choice
        // and WebKit does not promise a terminal callback for that invalid input.
        let failed = try await save(to: folder.appendingPathComponent("failed-one.md"), brokenResponse: true, delay: 0)
        XCTAssertNotNil(failed.error)
        XCTAssertEqual(page.status, "The download didn't finish. Try again from the page when you're ready.")
        let laterStatus = "This window stopped responding. Reload when you're ready; check your chat before sending again."
        let lateSuccess = try await save(to: folder.appendingPathComponent("first.md")) { page.message(laterStatus) }
        XCTAssertNil(lateSuccess.error)
        XCTAssertEqual(page.status, laterStatus, "A later unrelated outcome must survive an earlier download's success")
        let failedAgain = try await save(to: folder.appendingPathComponent("failed-two.md"), brokenResponse: true, delay: 0)
        XCTAssertNotNil(failedAgain.error)
        let target = folder.appendingPathComponent("résumé — canvas.md")
        let observer = try await save(to: target)
        XCTAssertNil(observer.error)
        XCTAssertTrue(observer.sawWebKitDownload)
        XCTAssertEqual(observer.suggestedFilename, "résumé — canvas.md")
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "# Synthetic canvas\nSaved with WebKit.\n")
        let revoked = try await web.evaluateJavaScript("window.downloadURLRevoked === true") as? Bool
        XCTAssertEqual(revoked, true, "The save destination intentionally waited longer than the page's one-second revoke")
        XCTAssertEqual(page.status, "", "Only an unchanged prior download-failure occurrence is cleared")
        XCTAssertEqual(web.url?.absoluteString, service.address + "/")
        let draft = try await web.evaluateJavaScript("document.querySelector('textarea').value") as? String
        XCTAssertEqual(draft, "preserve this draft")

        // A late terminal callback cannot erase a changed connection's message.
        controller.update([])
        let retiredStatus = page.status
        let download = try XCTUnwrap(observer.receivedDownload)
        page.downloadDidFinish(download)
        page.download(download, didFailWithError: NSError(domain: NSURLErrorDomain, code: NSURLErrorUnknown), resumeData: nil)
        XCTAssertEqual(page.status, retiredStatus)
        var cancelledDestination = false
        page.download(download, decideDestinationUsing: URLResponse(url: URL(string: service.address)!, mimeType: "text/plain", expectedContentLength: 0, textEncodingName: nil),
                      suggestedFilename: "unused.txt") { url in cancelledDestination = url == nil }
        XCTAssertTrue(cancelledDestination, "A stale download callback must not show a Save panel for a retired page")
    }

    private func assertTitleAlignsWithButtons(_ controller: WorkspaceWindow, state: [String: Any],
                                             file: StaticString = #filePath, line: UInt = #line) throws {
        let window = try XCTUnwrap(controller.window, file: file, line: line)
        let rect = try XCTUnwrap(state["rect"] as? [String: Double], file: file, line: line)
        let y = try XCTUnwrap(rect["y"], file: file, line: line)
        let height = try XCTUnwrap(rect["height"], file: file, line: line)
        let scale = try XCTUnwrap(state["scale"] as? Double, file: file, line: line)
        XCTAssertEqual(y, 0, file: file, line: line)
        let centerOnScreen = window.frame.maxY - (y + height / 2) * scale
        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            let button = try XCTUnwrap(window.standardWindowButton(kind), file: file, line: line)
            let center = NSPoint(x: button.bounds.midX, y: button.bounds.midY)
            let buttonOnScreen = window.convertPoint(toScreen: button.convert(center, to: nil))
            XCTAssertEqual(centerOnScreen, buttonOnScreen.y, accuracy: 0.5,
                           "The shared row centers on the actual system controls, including before its first handshake and at 200% zoom",
                           file: file, line: line)
        }
    }
    func testRestartUsesExistingWebLifecycleAndCancelsWithoutReload() async throws {
        let app = NSApplication.shared
        let priorPolicy = app.activationPolicy()
        app.setActivationPolicy(.regular); app.finishLaunching()
        defer { app.setActivationPolicy(priorPolicy) }
        let server = try PresentationServer(); defer { server.stop() }
        let port = try await server.start()
        let service = try RegisteredService(address: "http://127.0.0.1:\(port)")
        let otherServer = try PresentationServer(); defer { otherServer.stop() }
        let otherPort = try await otherServer.start()
        let other = try RegisteredService(address: "http://127.0.0.1:\(otherPort)")
        let manager = WorkspaceWindows()
        manager.update([service, other]); manager.open(service)
        let controller = try XCTUnwrap(NSApp.orderedWindows.compactMap { $0.windowController as? WorkspaceWindow }
            .first { $0.destination.matches(service) })
        defer { controller.window?.close() }
        let page = controller.webView
        let suite = "restart-check-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try await eventually(page: page, controller: controller) {
            try await page.evaluateJavaScript("!!window.amplifierView && !!document.querySelector('textarea')") as? Bool == true
        }
        let id = try await page.evaluateJavaScript("amplifierView.id") as? String
        _ = try await page.evaluateJavaScript("""
        document.querySelector('textarea').value = 'keep this draft';
        window.restartCalls = [];
        window.amplifierViewLifecycle = {
          prepareRestart(requestId) {
            restartCalls.push(['prepare', requestId]);
            return {version:1,viewId:amplifierView.id,requestId,ready:!window.unsaved,
              ...(window.unsaved ? {reason:'unsaved-editor'} : {})};
          },
          cancelRestart(requestId) { restartCalls.push(['cancel',requestId]); }
        };
        window.unsaved = true;
        """)
        let document = try await page.evaluateJavaScript("__amplifierViewRestart.document") as? String
        controller.select(other)
        let otherPage = controller.webView
        try await eventually(page: otherPage, controller: controller) {
            try await otherPage.evaluateJavaScript("!!window.amplifierView") as? Bool == true
        }
        _ = try await otherPage.evaluateJavaScript("""
        window.amplifierViewLifecycle = {
          prepareRestart(requestId) { return {version:1,viewId:amplifierView.id,requestId,ready:true}; },
          cancelRestart() {}
        }; true;
        """)
        let refused = await manager.prepareRestart(defaults: defaults)
        guard case let .blocked(refusal) = refused else { return XCTFail("The dirty retained page must still refuse") }
        XCTAssertEqual(refusal.reason, .page(.unsavedEditor)); XCTAssertNotNil(refusal.showWindow)
        XCTAssertEqual(refusal.windowTitle, "Amplifier — " + service.displayName)
        XCTAssertFalse(manager.restarting)
        XCTAssertNil(defaults.data(forKey: WorkspaceRestartState.defaultsKey))
        refusal.showWindow?()
        XCTAssertTrue(controller.webView === page, "Show Window selects the exact retained page, not the currently visible computer")
        let unchangedDocument = try await page.evaluateJavaScript("__amplifierViewRestart.document") as? String
        XCTAssertEqual(unchangedDocument, document)
        let unchangedDraft = try await page.evaluateJavaScript("document.querySelector('textarea').value") as? String
        XCTAssertEqual(unchangedDraft, "keep this draft")
        _ = try await page.evaluateJavaScript("window.unsaved=false")
        let prepared = await manager.prepareRestart(defaults: defaults)
        XCTAssertTrue(prepared.isReady); XCTAssertTrue(manager.readyToExit)
        let encoded = try XCTUnwrap(defaults.data(forKey: WorkspaceRestartState.defaultsKey))
        let saved = try JSONDecoder().decode(WorkspaceRestartState.self, from: encoded)
        XCTAssertEqual(saved.windows.first?.activeViewID, id)
        manager.open(service, newWindow: true)
        XCTAssertEqual(NSApp.orderedWindows.compactMap { $0.windowController as? WorkspaceWindow }
            .filter { $0.destination.matches(service) }.count, 1)
        await manager.cancelRestart()
        XCTAssertFalse(manager.restarting); XCTAssertFalse(manager.readyToExit)
        XCTAssertNil(defaults.data(forKey: WorkspaceRestartState.defaultsKey))
        XCTAssertTrue(controller.webView === page)
        let draft = try await page.evaluateJavaScript("document.querySelector('textarea').value") as? String
        XCTAssertEqual(draft, "keep this draft")
        let calls = try await page.evaluateJavaScript("restartCalls.map(row=>row[0])") as? [String]
        XCTAssertEqual(calls, ["prepare", "cancel", "prepare", "cancel"])

        controller.select(other); manager.update([other])
        refusal.showWindow?()
        XCTAssertTrue(controller.webView === otherPage, "A stale refusal cannot select a removed registration")

        // A new native owner restores only the opaque ID. Browser data remains
        // with WebKit/the web lifecycle; this is not a two-process acceptance.
        controller.window?.close()
        defaults.set(encoded, forKey: WorkspaceRestartState.defaultsKey)
        let restored = WorkspaceWindows(); restored.update([service])
        XCTAssertTrue(try restored.restoreRestart(defaults: defaults))
        XCTAssertNil(defaults.data(forKey: WorkspaceRestartState.defaultsKey))
        let next = try XCTUnwrap(NSApp.orderedWindows.compactMap { $0.windowController as? WorkspaceWindow }
            .first { $0.destination.matches(service) && $0 !== controller })
        defer { next.window?.close() }
        try await eventually(page: next.webView, controller: next) {
            try await next.webView.evaluateJavaScript("window.amplifierView?.id") as? String == id
        }
        XCTAssertFalse(next.webView === page)
    }

    private func isolated(_ page: WKWebView, _ script: String) async throws -> Any {
        try await withCheckedThrowingContinuation { continuation in
            page.evaluateJavaScript(script, in: nil, in: WorkspaceChrome.world) {
                continuation.resume(with: $0)
            }
        }
    }
    private func state(_ page: WKWebView) async throws -> [String: Any]? {
        try await page.evaluateJavaScript("window.amplifierWindow?.getState() ?? null") as? [String: Any]
    }
    private func sendLayout(_ page: WKWebView) async throws {
        _ = try await page.evaluateJavaScript("""
        (() => {
          if (!window.presentationTest) {
            let scheduled = false, renders = 0, background = '#18202A', settings = null;
            const render = () => {
              scheduled = false; renders += 1;
              const state = amplifierWindow.getState();
              if (state) amplifierWindow.postMessage({
                version:state.version,type:'layout',revision:state.revision,
                viewport:{width:innerWidth,height:innerHeight},dragRegions:[],background,
                ...(state.version >= 2 ? {settings} : {})
              });
            };
            const schedule = () => {
              if (!scheduled) { scheduled = true; queueMicrotask(render); }
            };
            // Follow the public web client's event boundary. Extending into the
            // titlebar changes WebKit's viewport after the first handshake.
            // XCTest's web view can remain document-hidden on hosted runners.
            // This protocol fixture batches via microtasks, not foreground paint;
            // real shared-client frame scheduling is qualified on the device.
            window.addEventListener('resize', schedule);
            window.addEventListener('amplifier-window-changed', schedule);
            window.presentationTest = {schedule,
              diagnostics: () => ({scheduled, renders}),
              setBackground(value) { background = value; schedule(); },
              setSettings(value) { settings = value; schedule(); }};
          }
          window.presentationTest.schedule();
        })()
        """)
    }
    private func eventually(page: WKWebView, controller: WorkspaceWindow,
                            file: StaticString = #filePath, line: UInt = #line,
                            _ condition: () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if try await condition() { return }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        let browser = try? await page.evaluateJavaScript("""
        ({visibility:document.visibilityState, width:innerWidth, height:innerHeight,
          revision:window.amplifierWindow?.getState()?.revision ?? null,
          render:window.presentationTest?.diagnostics() ?? null})
        """)
        let native = "active=\(NSApp.isActive), visible=\(controller.window?.isVisible ?? false), key=\(controller.window?.isKeyWindow ?? false), integrated=\(controller.chromeIntegrated), geometry=\(String(describing: controller.chromeGeometry()))"
        XCTFail("The bounded native presentation condition did not settle: \(native); web=\(String(describing: browser))", file: file, line: line)
        throw NSError(domain: "WorkspaceChromeTests", code: 1)
    }
}

@MainActor private final class TitlebarActionWindow: NSWindow {
    var zoomActions = 0, minimizeActions = 0
    override func performZoom(_ sender: Any?) { zoomActions += 1 }
    override func performMiniaturize(_ sender: Any?) { minimizeActions += 1 }
}

/// A loopback-only synthetic page exercises WebKit's real frame/content-world
/// boundary. No host, credentials, browser profile or installed service is used.
final class PresentationServer {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "workspace-presentation-test")
    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }
    func start() async throws -> UInt16 {
        let queue = queue
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                let request = String(data: data ?? Data(), encoding: .utf8) ?? ""
                let frame = request.hasPrefix("GET /frame ")
                let canvas = request.hasPrefix("GET /canvas ")
                let broken = request.hasPrefix("GET /broken-download ")
                let body = Data((canvas ? "# Synthetic canvas\nSaved with WebKit.\n" : (frame ? "<!doctype html><p>Frame</p>" : "<!doctype html><style>body{margin:0}</style><textarea></textarea><iframe src='/frame'></iframe>")).utf8)
                let type = broken ? "application/octet-stream" : "text/html; charset=utf-8"
                let attachment = broken ? "Content-Disposition: attachment; filename=failed.md\r\n" : ""
                let length = body.count + (broken ? 128 : 0)
                var reply = Data("HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\n\(attachment)Content-Length: \(length)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n".utf8)
                reply.append(body)
                connection.send(content: reply, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        return try await withCheckedThrowingContinuation { continuation in
            var finished = false
            listener.stateUpdateHandler = { [weak self] state in
                guard !finished else { return }
                switch state {
                case .ready:
                    finished = true; continuation.resume(returning: self!.listener.port!.rawValue)
                case .failed(let error):
                    finished = true; continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }
    func stop() { listener.cancel() }
}

/// Runs the production navigation/download policy with real WebKit bytes. Only
/// the user's eventual Save-panel choice is replaced with an owned test file.
@MainActor private final class WorkspaceDownloadProbe: NSObject, WKNavigationDelegate, WKDownloadDelegate {
    let page: WorkspacePage, target: URL, finished: XCTestExpectation
    let delay: UInt64
    let afterDestination: (() -> Void)?
    var receivedDownload: WKDownload?
    var suggestedFilename: String?
    var sawWebKitDownload = false
    var error: Error?
    init(page: WorkspacePage, target: URL, finished: XCTestExpectation, delay: UInt64,
         afterDestination: (() -> Void)?) {
        self.page = page; self.target = target; self.finished = finished
        self.delay = delay; self.afterDestination = afterDestination
    }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        sawWebKitDownload = sawWebKitDownload || action.shouldPerformDownload
        page.webView(webView, decidePolicyFor: action, decisionHandler: decisionHandler)
    }
    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        page.webView(webView, decidePolicyFor: response, decisionHandler: decisionHandler)
    }
    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        page.webView(webView, navigationAction: navigationAction, didBecome: download)
        receivedDownload = download; download.delegate = self
    }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        page.webView(webView, navigationResponse: navigationResponse, didBecome: download)
        receivedDownload = download; download.delegate = self
    }
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String,
                  completionHandler: @escaping (URL?) -> Void) {
        self.suggestedFilename = suggestedFilename
        afterDestination?()
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: delay)
            completionHandler(target)
        }
    }
    func downloadDidFinish(_ download: WKDownload) {
        page.downloadDidFinish(download); finished.fulfill()
    }
    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        self.error = error
        page.download(download, didFailWithError: error, resumeData: resumeData); finished.fulfill()
    }
}
#endif
