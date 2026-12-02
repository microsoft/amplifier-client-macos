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
    private func state(_ page: WKWebView) async throws -> [String: Any]? {
        try await page.evaluateJavaScript("window.amplifierWindow?.getState() ?? null") as? [String: Any]
    }
    private func sendLayout(_ page: WKWebView) async throws {
        _ = try await page.evaluateJavaScript("""
        (() => {
          if (!window.presentationTest) {
            let scheduled = false, renders = 0, background = '#18202A';
            const render = () => {
              scheduled = false; renders += 1;
              const state = amplifierWindow.getState();
              if (state) amplifierWindow.postMessage({
                version:1,type:'layout',revision:state.revision,
                viewport:{width:innerWidth,height:innerHeight},dragRegions:[],background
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
              setBackground(value) { background = value; schedule(); }};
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
private final class PresentationServer {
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
                let body = Data((frame ? "<!doctype html><p>Frame</p>" : "<!doctype html><style>body{margin:0}</style><textarea></textarea><iframe src='/frame'></iframe>").utf8)
                var reply = Data("HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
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
#endif
