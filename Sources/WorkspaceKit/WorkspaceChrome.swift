#if os(macOS)
import AppKit
import WebKit
import CoreFoundation

/// Only presentation crosses this boundary. The native registry and ordinary
/// AppKit window/menu owners still decide computer identity and every action.
struct WorkspaceChromeRect: Equatable {
    let x: Double, y: Double, width: Double, height: Double
    var json: [String: Double] { ["x": x, "y": y, "width": width, "height": height] }
    func contains(_ other: Self) -> Bool {
        other.x >= x && other.y >= y && other.x + other.width <= x + width + 0.01
            && other.y + other.height <= y + height + 0.01
    }
    static func read(_ value: Any?) -> Self? {
        guard let value = value as? [String: Any], Set(value.keys) == ["x", "y", "width", "height"],
              let x = number(value["x"]), let y = number(value["y"]),
              let width = number(value["width"]), let height = number(value["height"]),
              x >= 0, y >= 0, width > 0, height > 0 else { return nil }
        return Self(x: x, y: y, width: width, height: height)
    }
    static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite else { return nil }
        return number.doubleValue
    }
}

struct WorkspaceChromeGeometry: Equatable {
    let viewport: WorkspaceChromeRect
    let title: WorkspaceChromeRect?
    let scale: Double
}

enum WorkspaceChromeMessage {
    case layout([WorkspaceChromeRect], String?)
    case staleLayout
    case computers(WorkspaceChromeRect)

    static func read(_ value: [String: Any], geometry: WorkspaceChromeGeometry) -> Self? {
        guard WorkspaceChromeRect.number(value["version"]) == 1 else { return nil }
        if value["type"] as? String == "layout" {
            guard Set(value.keys) == ["version", "type", "revision", "viewport", "dragRegions", "background"],
                  let viewport = value["viewport"] as? [String: Any], Set(viewport.keys) == ["width", "height"],
                  let width = WorkspaceChromeRect.number(viewport["width"]), width > 0,
                  let height = WorkspaceChromeRect.number(viewport["height"]), height > 0,
                  let regions = value["dragRegions"] as? [Any], regions.count <= 64 else { return nil }
            let measured = WorkspaceChromeRect(x: 0, y: 0, width: width, height: height)
            let stale = abs(width - geometry.viewport.width) > 2 || abs(height - geometry.viewport.height) > 2
            var rectangles: [WorkspaceChromeRect] = []
            for region in regions {
                guard let rectangle = WorkspaceChromeRect.read(region), measured.contains(rectangle),
                      stale || geometry.title?.contains(rectangle) == true else { return nil }
                rectangles.append(rectangle)
            }
            var background: String?
            if !(value["background"] is NSNull) {
                guard let text = value["background"] as? String, text.count == 7,
                      text.first == "#", text.dropFirst().allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
                background = text
            }
            return stale ? .staleLayout : .layout(rectangles, background)
        }
        if value["type"] as? String == "computers" {
            guard Set(value.keys) == ["version", "type", "revision", "anchor"],
                  let anchor = WorkspaceChromeRect.read(value["anchor"]),
                  geometry.viewport.contains(anchor) else { return nil }
            return .computers(anchor)
        }
        return nil
    }
}

/// This view receives only the noninteractive title regions measured by the
/// current document. Every other point goes to WebKit or the system buttons.
@MainActor final class WorkspaceDragView: NSView {
    var regions: [NSRect] = []
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return regions.contains(where: { $0.contains(local) }) ? self : nil
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { performDoubleClick() }
        else { window?.performDrag(with: event) }
    }
    func performDoubleClick(defaults: UserDefaults = .standard) {
        // Honor the system titlebar preference using ordinary AppKit actions.
        switch defaults.string(forKey: "AppleActionOnDoubleClick") {
        case "None": break
        case "Minimize": window?.performMiniaturize(nil)
        case nil where defaults.bool(forKey: "AppleMiniaturizeOnDoubleClick"):
            window?.performMiniaturize(nil)
        default: window?.performZoom(nil)
        }
    }
}

@MainActor final class WorkspaceChrome: NSObject, WKScriptMessageHandler {
    static let world = WKContentWorld.world(name: "AmplifierWorkspacePresentation")
    static let handler = "amplifierPresentation"
    weak var page: WorkspacePage?
    private var document: String?
    private var committed = false
    private var navigation = 0
    private(set) var revision = 0
    private var geometry: WorkspaceChromeGeometry?
    private var origin: String

    init(origin: URL) {
        var parts = URLComponents(url: origin, resolvingAgainstBaseURL: false)!
        if parts.port == (parts.scheme == "https" ? 443 : 80) { parts.port = nil }
        parts.path = ""; parts.query = nil; parts.fragment = nil
        self.origin = parts.string!
    }
    func install(in configuration: WKWebViewConfiguration) {
        // Popup configurations must not retain the opener's handler or document.
        let controller = WKUserContentController()
        configuration.userContentController = controller
        controller.add(self, contentWorld: Self.world, name: Self.handler)
        let encodedOrigin = String(data: try! JSONSerialization.data(withJSONObject: origin, options: .fragmentsAllowed), encoding: .utf8)!
        controller.addUserScript(WKUserScript(source: """
        (() => {
          if (window.top !== window || location.origin !== \(encodedOrigin)) return;
          let state = null;
          Object.defineProperty(window, 'amplifierWindow', {value: Object.freeze({
            version: 1, getState: () => state,
            postMessage: message => {
              const value = JSON.stringify(message);
              if (typeof value === 'string' && value.length <= 32768)
                window.dispatchEvent(new CustomEvent('_amplifier-window-request', {detail: value}));
            }
          })});
          window.addEventListener('_amplifier-window-state', event => {
            if (typeof event.detail !== 'string' || event.detail.length > 32768) return;
            try { state = JSON.parse(event.detail); } catch { return; }
            if (state) { if (state.rect) Object.freeze(state.rect); Object.freeze(state); }
            window.dispatchEvent(new Event('amplifier-window-changed'));
          });
        })();
        """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        controller.addUserScript(WKUserScript(source: """
        (() => {
          if (window.top !== window || location.origin !== \(encodedOrigin)) return;
          const documentID = Array.from(crypto.getRandomValues(new Uint32Array(4))).join('-');
          Object.defineProperty(window, '__amplifierPresentation', {value: Object.freeze({
            documentID, origin: location.origin,
            publish: (expected, state) => {
              if (expected !== documentID) return;
              window.dispatchEvent(new CustomEvent('_amplifier-window-state', {detail: JSON.stringify(state)}));
            }
          })});
          window.addEventListener('_amplifier-window-request', event => {
            if (typeof event.detail !== 'string' || event.detail.length > 32768) return;
            let payload; try { payload = JSON.parse(event.detail); } catch { return; }
            window.webkit.messageHandlers.amplifierPresentation.postMessage({documentID, payload});
          });
        })();
        """, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: Self.world))
    }
    func invalidate() {
        if let document { publish(nil, document: document) }
        navigation += 1; committed = false; document = nil; geometry = nil
        if let page, page.owner?.accepts(page) == true { page.owner?.fallbackChrome() }
    }
    func didCommit() { invalidate(); committed = true; activate() }
    func deactivate() {
        navigation += 1
        if let document { publish(nil, document: document) }
        document = nil; geometry = nil
    }
    func activate() {
        guard committed, let page, page.status.isEmpty, page.owner?.accepts(page) == true,
              let url = page.webView.url, page.destination.contains(url) else { return }
        let expectedNavigation = navigation
        page.webView.evaluateJavaScript("window.__amplifierPresentation && ({documentID: window.__amplifierPresentation.documentID, origin: window.__amplifierPresentation.origin})",
                                      in: nil, in: Self.world) { [weak self] result in
            guard let self, self.navigation == expectedNavigation, let page = self.page,
                  page.status.isEmpty, page.owner?.accepts(page) == true,
                  case .success(let raw) = result, let value = raw as? [String: Any],
                  value["origin"] as? String == self.origin, let id = value["documentID"] as? String,
                  !id.isEmpty, id.count <= 100 else { return }
            self.document = id; self.geometry = nil; self.updateGeometry()
        }
    }
    func updateGeometry(force: Bool = false) {
        guard let document, let page, page.status.isEmpty, page.owner?.accepts(page) == true,
              let next = page.owner?.chromeGeometry(), force || next != geometry else { return }
        geometry = next; revision += 1
        // Rectangles from the preceding size/zoom can never intercept new input.
        page.owner?.clearDragRegions()
        let title: Any = next.title.map { $0.json as Any } ?? NSNull()
        let name = String((page.owner?.displayTitle ?? page.destination.title).components(separatedBy: .controlCharacters)
            .joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))
        publish(["version": 1, "revision": revision, "origin": origin,
                 "visible": next.title != nil, "rect": title, "scale": next.scale,
                 "computerName": name.isEmpty ? "This computer" : name], document: document)
    }
    private func publish(_ state: [String: Any]?, document: String) {
        page?.webView.callAsyncJavaScript("window.__amplifierPresentation?.publish(documentID, state)",
            arguments: ["documentID": document, "state": state as Any? ?? NSNull()],
            in: nil, in: Self.world, completionHandler: nil)
    }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == Self.handler, message.frameInfo.isMainFrame,
              let page, message.webView === page.webView, page.owner?.accepts(page) == true,
              let url = message.frameInfo.request.url, page.destination.contains(url),
              message.frameInfo.securityOrigin.protocol == page.destination.url.scheme,
              message.frameInfo.securityOrigin.host.lowercased() == page.destination.url.host?.lowercased(),
              let envelope = message.body as? [String: Any], Set(envelope.keys) == ["documentID", "payload"],
              let id = envelope["documentID"] as? String, id == document,
              let geometry, let owner = page.owner else { return }
        let port = message.frameInfo.securityOrigin.port
        guard (port == 0 ? (page.destination.url.scheme == "https" ? 443 : 80) : port)
            == (page.destination.url.port ?? (page.destination.url.scheme == "https" ? 443 : 80)) else { return }
        guard let payload = envelope["payload"] as? [String: Any],
              let receivedRevision = WorkspaceChromeRect.number(payload["revision"]) else { invalidate(); return }
        // A layout already in flight during a resize is obsolete, not a new intent.
        guard receivedRevision == Double(revision) else { return }
        guard let command = WorkspaceChromeMessage.read(payload, geometry: geometry) else { invalidate(); return }
        switch command {
        case .layout(let rectangles, let background): owner.integrateChrome(regions: rectangles, background: background)
        case .staleLayout:
            // WebKit can report the previous viewport once after AppKit has
            // changed its titlebar/size. The following resize layout is valid
            // for this same document; discard geometry, not that binding.
            owner.clearDragRegions()
        case .computers(let anchor): owner.showComputers(anchor: anchor)
        }
    }
}
#endif
