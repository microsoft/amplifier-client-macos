#if os(macOS)
import AppKit
import WebKit
import CryptoKit
import ClientCore

/// Presentation over the existing app-owned registry, never another catalog.
@MainActor public final class WorkspaceWindows {
    private var windows: [WorkspaceWindow] = []
    private var services: [RegisteredService] = []
    public var manageConnections: (() -> Void)?
    public init() {}
    public var hasVisibleWindow: Bool { windows.contains { $0.window?.isVisible == true } }
    public func update(_ services: [RegisteredService]) {
        self.services = services; windows.forEach { $0.update(services) }
    }
    public func open(_ service: RegisteredService, chat: String? = nil, newWindow: Bool = false) {
        guard let destination = try? WorkspaceDestination(service: service) else { manageConnections?(); return }
        let url = chat.map { destination.chat($0) } ?? destination.url
        if !newWindow, let existing = windows.last(where: { $0.contains(destination, url: chat == nil ? nil : url) }) {
            existing.select(service); existing.show(); return
        }
        let controller = make(destination)
        controller.webView.load(URLRequest(url: url)); controller.show()
    }
    /// Keep existing pages/drafts in place. Reuse only the exact Reset page;
    /// otherwise open a separate window in this registration's normal profile.
    public func openReset(_ service: RegisteredService) {
        guard let url = try? WorkspaceDestination.resetURL(for: service),
              let destination = try? WorkspaceDestination(service: service) else { manageConnections?(); return }
        if let existing = windows.last(where: { $0.contains(destination, url: url) }) {
            existing.select(service); existing.show(); return
        }
        let controller = make(destination)
        controller.webView.load(URLRequest(url: url)); controller.show()
    }
    private var front: WorkspaceWindow? {
        windows.first { $0.window?.isKeyWindow == true } ?? windows.last { $0.window?.isVisible == true }
    }
    public func openBrowser() { front?.openBrowser(nil) }
    public func showComputers() {
        guard let front else { manageConnections?(); return }
        front.showComputers(anchor: WorkspaceChromeRect(x: 12, y: 0, width: 1, height: 1))
    }
    public func newWindow() {
        guard let front, let service = services.first(where: { front.destination.matches($0) }) else {
            manageConnections?(); return
        }
        open(service, newWindow: true)
    }
    private func make(_ destination: WorkspaceDestination, configuration: WKWebViewConfiguration? = nil) -> WorkspaceWindow {
        let controller = WorkspaceWindow(destination: destination, configuration: configuration)
        controller.onClose = { [weak self, weak controller] in
            guard let controller else { return }; self?.windows.removeAll { $0 === controller }
        }
        controller.onManage = { [weak self] in self?.manageConnections?() }
        controller.onPopup = { [weak self] target, configuration, url in
            guard let self, self.services.contains(where: { target.matches($0) }), target.contains(url) else { return nil }
            let next = self.make(target, configuration: configuration); next.show(); return next.webView
        }
        windows.append(controller); controller.update(services); return controller
    }
}

/// Each window retains its own pages while switching computers. A page's
/// destination and delegates never change, including callbacks after a switch.
@MainActor final class WorkspaceWindow: NSWindowController, NSWindowDelegate {
    private var pages: [String: WorkspacePage] = [:]
    private var active: WorkspacePage
    var destination: WorkspaceDestination { active.destination }
    var webView: WKWebView { active.webView }
    var retired: Bool { active.retired }
    var displayTitle: String { registrations.first(where: { destination.matches($0) })?.displayName ?? destination.title }
    let computerMenu = NSMenu(title: "Computers")
    private let dragView = WorkspaceDragView()
    private(set) var chromeIntegrated = false
    private let notice = NSTextField(wrappingLabelWithString: "")
    private var registrations: [RegisteredService] = []
    private var hasRegistrations = false
    private var webConstraints: [NSLayoutConstraint] = []
    private var webTop: NSLayoutConstraint?
    var onClose: (() -> Void)?
    var onManage: (() -> Void)?
    var onPopup: ((WorkspaceDestination, WKWebViewConfiguration, URL) -> WKWebView?)?

    static func profileIdentifier(_ destination: WorkspaceDestination) -> UUID {
        var bytes = Array(SHA256.hash(data: Data(destination.profileKey.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x50; bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
    init(destination: WorkspaceDestination, configuration: WKWebViewConfiguration? = nil) {
        active = WorkspacePage(destination: destination, configuration: configuration)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1160, height: 800),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init(window: window); active.owner = self; pages[destination.profileKey] = active
        window.title = "Amplifier — " + destination.title; window.minSize = NSSize(width: 620, height: 440)
        window.isReleasedWhenClosed = false; window.delegate = self; window.center(); window.tabbingMode = .disallowed
        computerMenu.autoenablesItems = false
        notice.textColor = .labelColor; notice.isHidden = true; notice.setAccessibilityIdentifier("workspaceNotice")
        let content = NSView(); window.contentView = content
        notice.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(notice)
        NSLayoutConstraint.activate([
            notice.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            notice.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            notice.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12)
        ])
        attachPage()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func show() { showWindow(nil); window?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }
    func contains(_ target: WorkspaceDestination, url: URL?) -> Bool {
        guard let page = pages[target.profileKey], !page.retired else { return false }
        return url == nil || page.webView.url == url
    }
    func update(_ services: [RegisteredService]) {
        guard !hasRegistrations || registrations != services else { return }
        let previousTitle = displayTitle
        registrations = services; hasRegistrations = true
        for page in pages.values { page.validate(services.first { $0.id == page.destination.serviceID }) }
        computerMenu.removeAllItems()
        let names = Dictionary(grouping: services, by: \.displayName)
        for service in services {
            let title = names[service.displayName]!.count > 1
                ? service.displayName + " — " + service.address : service.displayName
            let item = NSMenuItem(title: title, action: #selector(selectComputer(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = service.id; item.isEnabled = !service.paused
            // Labels never stand in for registration identity.
            computerMenu.addItem(item)
        }
        computerMenu.addItem(.separator())
        let manage = NSMenuItem(title: "Manage Computers…", action: #selector(manageComputers(_:)), keyEquivalent: "")
        manage.target = self; computerMenu.addItem(manage)
        refresh()
        if previousTitle != displayTitle { active.chrome.updateGeometry(force: true) }
    }
    func select(_ service: RegisteredService) {
        guard registrations.contains(service), let target = try? WorkspaceDestination(service: service) else { return }
        if target.profileKey == destination.profileKey { refresh(); return }
        let previous = active
        previous.chrome.deactivate(); fallbackChrome()
        if let saved = pages[target.profileKey], !saved.retired { active = saved }
        else {
            active = WorkspacePage(destination: target); active.owner = self
            pages[target.profileKey] = active; active.webView.load(URLRequest(url: target.url))
        }
        NSLayoutConstraint.deactivate(webConstraints); webTop?.isActive = false; previous.webView.removeFromSuperview()
        attachPage(); refresh(); active.chrome.activate(); window?.makeFirstResponder(webView)
    }
    private func attachPage() {
        guard let content = window?.contentView else { return }
        webView.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(webView, positioned: .below, relativeTo: notice)
        webConstraints = [webView.leadingAnchor.constraint(equalTo: content.leadingAnchor), webView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: content.bottomAnchor)]
        NSLayoutConstraint.activate(webConstraints)
        layoutNotice()
        dragView.removeFromSuperview(); dragView.frame = content.bounds
        dragView.autoresizingMask = [.width, .height]; content.addSubview(dragView)
        content.layoutSubtreeIfNeeded()
    }
    func accepts(_ page: WorkspacePage) -> Bool { page === active && !page.retired }
    func refresh() {
        window?.title = "Amplifier — " + displayTitle
        for item in computerMenu.items { item.state = item.representedObject as? String == destination.serviceID ? .on : .off }
        webView.isHidden = active.retired
        let hadNotice = !notice.isHidden
        notice.stringValue = active.status; notice.isHidden = active.status.isEmpty
        if active.retired || !active.status.isEmpty { active.chrome.deactivate(); fallbackChrome() }
        layoutNotice()
        if hadNotice && notice.isHidden { active.chrome.activate() }
    }
    private func layoutNotice() {
        guard let content = window?.contentView else { return }
        webTop?.isActive = false
        webTop = active.status.isEmpty
            ? webView.topAnchor.constraint(equalTo: content.topAnchor)
            : webView.topAnchor.constraint(equalTo: notice.bottomAnchor, constant: 12)
        webTop?.isActive = true
        content.layoutSubtreeIfNeeded()
    }
    @objc private func selectComputer(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let service = registrations.first(where: { $0.id == id }) else { return }
        select(service)
    }
    @objc func manageComputers(_ sender: Any?) { onManage?() }
    func showComputers(anchor: WorkspaceChromeRect) {
        guard let window, window.isKeyWindow, !active.retired else { return }
        computerMenu.popUp(positioning: nil, at: computerMenuPoint(anchor: anchor), in: webView)
    }
    func computerMenuPoint(anchor: WorkspaceChromeRect) -> NSPoint {
        let scale = webView.pageZoom
        let bottom = (anchor.y + anchor.height) * scale
        let bounds = webView.bounds
        // CSS anchors start at the viewport's top. NSMenu expects this view's
        // coordinates; WebKit is flipped, so subtracting again mirrors the menu.
        return NSPoint(x: bounds.minX + anchor.x * scale,
                       y: webView.isFlipped ? bounds.minY + bottom : bounds.maxY - bottom)
    }
    func chromeGeometry() -> WorkspaceChromeGeometry? {
        guard let window, webView.bounds.width > 0, webView.bounds.height > 0 else { return nil }
        let scale = webView.pageZoom
        let viewport = WorkspaceChromeRect(x: 0, y: 0, width: floor(webView.bounds.width / scale), height: floor(webView.bounds.height / scale))
        var title: WorkspaceChromeRect?
        if !window.styleMask.contains(.fullScreen) {
            let buttons = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton]
                .compactMap { window.standardWindowButton($0) }
            let end = buttons.map { webView.convert($0.bounds, from: $0).maxX }.max() ?? 68
            let left = max(80, end + 12) / scale
            let frames = buttons.map { window.convertToScreen($0.convert($0.bounds, to: nil)) }
            if let top = frames.map(\.maxY).max(), let bottom = frames.map(\.minY).min() {
                // The window top stays stable before and after extending WebKit
                // under the titlebar. Its initial viewport starts below the buttons.
                let height = 2 * (window.frame.maxY - (top + bottom) / 2) / scale
                if left < viewport.width, height.isFinite, height > 0 {
                    title = WorkspaceChromeRect(x: left, y: 0, width: viewport.width - left,
                                                height: min(height, viewport.height))
                }
            }
        }
        return WorkspaceChromeGeometry(viewport: viewport, title: title, scale: scale)
    }
    func clearDragRegions() { dragView.regions = [] }
    func fallbackChrome() {
        clearDragRegions()
        guard let window else { return }
        let wasIntegrated = chromeIntegrated; chromeIntegrated = false
        window.styleMask.remove(.fullSizeContentView)
        window.titleVisibility = .visible; window.titlebarAppearsTransparent = false
        window.appearance = nil; window.backgroundColor = .windowBackgroundColor
        window.contentView?.layoutSubtreeIfNeeded()
        if wasIntegrated { active.chrome.updateGeometry(force: true) }
    }
    func integrateChrome(regions: [WorkspaceChromeRect], background: String?) {
        // A layout reply already in flight must not put the native notice back
        // beneath transparent window controls. Keep its own readable content row.
        guard let window, !active.retired, active.status.isEmpty else { return }
        if !chromeIntegrated {
            chromeIntegrated = true; window.styleMask.insert(.fullSizeContentView)
            window.titleVisibility = .hidden; window.titlebarAppearsTransparent = true
            window.contentView?.layoutSubtreeIfNeeded()
            // Extending beneath the titlebar changes the viewport. Ask the
            // document for new rectangles before intercepting any input there.
            active.chrome.updateGeometry(force: true)
            return
        }
        if let background, let rgb = UInt32(background.dropFirst(), radix: 16) {
            let r = Double((rgb >> 16) & 255) / 255, g = Double((rgb >> 8) & 255) / 255, b = Double(rgb & 255) / 255
            window.backgroundColor = NSColor(srgbRed: r, green: g, blue: b, alpha: 1)
            window.appearance = NSAppearance(named: (0.2126 * r + 0.7152 * g + 0.0722 * b) < 0.45 ? .darkAqua : .aqua)
        } else { window.appearance = nil; window.backgroundColor = .windowBackgroundColor }
        let scale = webView.pageZoom
        dragView.regions = regions.map { NSRect(x: $0.x * scale, y: $0.y * scale, width: $0.width * scale, height: $0.height * scale) }
    }
    @objc func openBrowser(_ sender: Any?) {
        guard !active.retired else { return }
        NSWorkspace.shared.open(webView.url.flatMap { destination.contains($0) ? $0 : nil } ?? destination.url)
    }
    @objc func goBack() { if !active.retired { webView.goBack() } }
    @objc func goForward() { if !active.retired { webView.goForward() } }
    @objc func reloadPage(_ sender: Any?) { if !active.retired { webView.reload() } }
    @objc func zoomIn(_ sender: Any?) { webView.pageZoom = min(3, webView.pageZoom + 0.1); active.chrome.updateGeometry() }
    @objc func zoomOut(_ sender: Any?) { webView.pageZoom = max(0.5, webView.pageZoom - 0.1); active.chrome.updateGeometry() }
    @objc func actualSize(_ sender: Any?) { webView.pageZoom = 1; active.chrome.updateGeometry() }
    func windowDidResize(_ notification: Notification) { active.chrome.updateGeometry() }
    func windowDidEnterFullScreen(_ notification: Notification) { active.chrome.updateGeometry() }
    func windowDidExitFullScreen(_ notification: Notification) { active.chrome.updateGeometry() }
    func windowWillClose(_ notification: Notification) { active.chrome.deactivate(); onClose?() }
}

@MainActor final class WorkspacePage: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    let destination: WorkspaceDestination
    let webView: WKWebView
    let chrome: WorkspaceChrome
    weak var owner: WorkspaceWindow?
    private(set) var retired = false
    private(set) var status = ""
    private var downloads: [WKDownload] = []
    // A retry may replace its preceding download error, never a later page or
    // download outcome. These witnesses live only with the current WebKit page.
    private var downloadFailure: UUID?
    private var replacedDownloadFailures: [ObjectIdentifier: UUID] = [:]
    var activeWindow: NSWindow? { owner?.accepts(self) == true ? owner?.window : nil }
    init(destination: WorkspaceDestination, configuration supplied: WKWebViewConfiguration? = nil) {
        self.destination = destination
        chrome = WorkspaceChrome(origin: destination.url)
        let configuration = supplied ?? WKWebViewConfiguration()
        if supplied == nil { configuration.websiteDataStore = WKWebsiteDataStore(forIdentifier: WorkspaceWindow.profileIdentifier(destination)) }
        chrome.install(in: configuration)
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init(); chrome.page = self; webView.navigationDelegate = self; webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.setAccessibilityLabel("Amplifier workspace on " + destination.title)
    }
    func validate(_ service: RegisteredService?) {
        guard !retired, !destination.matches(service) else { return }
        chrome.invalidate(); retired = true; webView.stopLoading()
        message("This connection changed. Open Computers in Settings to reconnect. Your other pages are unchanged.")
    }
    func message(_ text: String) {
        status = text; downloadFailure = nil
        if owner?.accepts(self) == true || retired { owner?.refresh() }
    }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard !retired, let url = action.request.url else { decisionHandler(.cancel); return }
        // Subframes cannot retarget the workspace's top-level connection.
        if action.targetFrame?.isMainFrame == false && !action.shouldPerformDownload { decisionHandler(.allow); return }
        if action.shouldPerformDownload {
            let origin = action.sourceFrame.securityOrigin
            guard activeWindow != nil, let committed = webView.url, destination.contains(committed),
                  origin.protocol == destination.url.scheme,
                  origin.host.lowercased() == destination.url.host?.lowercased(),
                  (origin.port == 0 ? (origin.protocol == "https" ? 443 : 80) : origin.port)
                    == (destination.url.port ?? (destination.url.scheme == "https" ? 443 : 80))
            else { decisionHandler(.cancel); return }
        }
        switch WorkspaceNavigation.decide(url, destination: destination, userInitiated: action.navigationType == .linkActivated,
                                          download: action.shouldPerformDownload, source: action.sourceFrame.request.url) {
        case .workspace: decisionHandler(.allow)
        case .download: decisionHandler(.download)
        case .browser:
            if activeWindow != nil { NSWorkspace.shared.open(url) }
            decisionHandler(.cancel)
        case .refuse:
            message("This page needs a browser. Choose Open in Browser to continue."); decisionHandler(.cancel)
        }
    }
    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        guard !retired else { decisionHandler(.cancel); return }
        if response.canShowMIMEType { decisionHandler(.allow); return }
        guard activeWindow != nil, let url = response.response.url, destination.contains(url) else {
            decisionHandler(.cancel); return
        }
        decisionHandler(.download)
    }
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { chrome.invalidate() }
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { if !retired { chrome.didCommit() } }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { if !retired { message("") } }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard (error as NSError).code != NSURLErrorCancelled else { return }
        chrome.invalidate()
        message("Couldn't open this computer. Check its connection, or open it in your browser.")
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard (error as NSError).code != NSURLErrorCancelled else { return }
        chrome.invalidate(); message("Couldn't open this computer. Check its connection, or open it in your browser.")
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        chrome.invalidate()
        message("This window stopped responding. Reload when you're ready; check your chat before sending again.")
    }
    // TLS and host sign-in use WebKit's normal system behavior. There is no
    // challenge override, injected token or cookie copy. The isolated presentation
    // seam can only supply title geometry and open the saved-computer menu.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard !retired, let url = action.request.url else { return nil }
        if activeWindow != nil, destination.contains(url) { return owner?.onPopup?(destination, configuration, url) }
        if activeWindow != nil, WorkspaceNavigation.decide(url, destination: destination, userInitiated: action.navigationType == .linkActivated) == .browser {
            NSWorkspace.shared.open(url)
        } else { message("Open this workspace in your browser to continue.") }
        return nil
    }
    func webViewDidClose(_ webView: WKWebView) { if activeWindow != nil { owner?.close() } }
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        guard let window = activeWindow else { completionHandler(nil); return }
        let panel = NSOpenPanel(); panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories; panel.canChooseFiles = true
        panel.beginSheetModal(for: window) { [weak self] in
            completionHandler($0 == .OK && self?.activeWindow != nil ? panel.urls : nil)
        }
    }
    private func dialog(_ text: String, buttons: [String], completion: @escaping (NSApplication.ModalResponse) -> Void) {
        guard let window = activeWindow else { completion(.cancel); return }
        let alert = NSAlert(); alert.messageText = destination.title; alert.informativeText = text
        for title in buttons { alert.addButton(withTitle: title) }
        alert.beginSheetModal(for: window) { [weak self] in completion(self?.activeWindow == nil ? .cancel : $0) }
    }
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        dialog(message, buttons: ["OK"]) { _ in completionHandler() }
    }
    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        dialog(message, buttons: ["OK", "Cancel"]) { completionHandler($0 == .alertFirstButtonReturn) }
    }
    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        guard let window = activeWindow else { completionHandler(nil); return }
        let alert = NSAlert(); alert.messageText = destination.title; alert.informativeText = prompt
        alert.addButton(withTitle: "OK"); alert.addButton(withTitle: "Cancel")
        let field = NSTextField(string: defaultText ?? ""); field.frame = NSRect(x: 0, y: 0, width: 300, height: 24)
        alert.accessoryView = field
        alert.beginSheetModal(for: window) { [weak self] in
            completionHandler($0 == .alertFirstButtonReturn && self?.activeWindow != nil ? field.stringValue : nil)
        }
    }
    private func receive(_ download: WKDownload) {
        guard activeWindow != nil else { download.cancel { _ in }; return }
        if let downloadFailure { replacedDownloadFailures[ObjectIdentifier(download)] = downloadFailure }
        downloads.append(download); download.delegate = self
    }
    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { receive(download) }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { receive(download) }
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        guard downloads.contains(where: { $0 === download }), let window = activeWindow else { completionHandler(nil); return }
        let panel = NSSavePanel(); panel.nameFieldStringValue = URL(fileURLWithPath: suggestedFilename).lastPathComponent
        panel.beginSheetModal(for: window) { [weak self] in
            completionHandler($0 == .OK && self?.activeWindow != nil ? panel.url : nil)
        }
    }
    func download(_ download: WKDownload, willPerformHTTPRedirection response: HTTPURLResponse,
                  newRequest request: URLRequest, decisionHandler: @escaping (WKDownload.RedirectPolicy) -> Void) {
        decisionHandler(!retired && request.url.map(destination.contains) == true ? .allow : .cancel)
    }
    func downloadDidFinish(_ download: WKDownload) {
        guard downloads.contains(where: { $0 === download }) else { return }
        downloads.removeAll { $0 === download }
        if let prior = replacedDownloadFailures.removeValue(forKey: ObjectIdentifier(download)),
           !retired, prior == downloadFailure { message("") }
    }
    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        guard downloads.contains(where: { $0 === download }) else { return }
        downloads.removeAll { $0 === download }
        replacedDownloadFailures.removeValue(forKey: ObjectIdentifier(download))
        guard !retired, (error as NSError).code != NSURLErrorCancelled else { return }
        message("The download didn't finish. Try again from the page when you're ready.")
        downloadFailure = UUID()
    }
}
#endif
