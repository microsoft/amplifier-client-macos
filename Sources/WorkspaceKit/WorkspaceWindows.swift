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
    private var front: WorkspaceWindow? {
        windows.first { $0.window?.isKeyWindow == true } ?? windows.last { $0.window?.isVisible == true }
    }
    public func openBrowser() { front?.openBrowser(nil) }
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
        controller.onNew = { [weak self, weak controller] in
            guard let self, let controller, let service = self.services.first(where: { controller.destination.matches($0) }) else { return }
            self.open(service, newWindow: true)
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
    private let computer = NSPopUpButton()
    private let notice = NSTextField(wrappingLabelWithString: "")
    private let browser = NSButton(title: "Open in Browser", target: nil, action: nil)
    private var registrations: [RegisteredService] = []
    private var hasRegistrations = false
    private var webConstraints: [NSLayoutConstraint] = []
    var onClose: (() -> Void)?
    var onNew: (() -> Void)?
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
        computer.target = self; computer.action = #selector(selectComputer); computer.setAccessibilityLabel("Computer")
        browser.target = self; browser.action = #selector(openBrowser(_:))
        let new = NSButton(title: "New Window", target: self, action: #selector(newWindow))
        let back = NSButton(image: NSImage(systemSymbolName: "chevron.left", accessibilityDescription: "Back")!, target: self, action: #selector(goBack))
        let forward = NSButton(image: NSImage(systemSymbolName: "chevron.right", accessibilityDescription: "Forward")!, target: self, action: #selector(goForward))
        let reload = NSButton(image: NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "Reload")!, target: self, action: #selector(reloadPage(_:)))
        let spacer = NSView(); spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let controls = NSStackView(views: [back, forward, reload, computer, spacer, new, browser])
        controls.orientation = .horizontal; controls.spacing = 8
        controls.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        notice.textColor = .secondaryLabelColor; notice.isHidden = true; notice.setAccessibilityIdentifier("workspaceNotice")
        let content = NSView(); window.contentView = content
        for view in [controls, notice] { view.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(view) }
        NSLayoutConstraint.activate([
            controls.topAnchor.constraint(equalTo: content.topAnchor), controls.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            controls.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            notice.topAnchor.constraint(equalTo: controls.bottomAnchor), notice.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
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
        registrations = services; hasRegistrations = true
        for page in pages.values { page.validate(services.first { $0.id == page.destination.serviceID }) }
        computer.removeAllItems()
        let names = Dictionary(grouping: services, by: \.displayName)
        for service in services {
            let title = names[service.displayName]!.count > 1
                ? service.displayName + " — " + service.address : service.displayName
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.representedObject = service.id; item.isEnabled = !service.paused
            // NSPopUpButton.addItem(withTitle:) removes an earlier equal title.
            // A label is not a registration identity, including the action below.
            computer.menu?.addItem(item)
        }
        computer.menu?.addItem(.separator())
        computer.menu?.addItem(NSMenuItem(title: "Manage Computers…", action: nil, keyEquivalent: ""))
        refresh()
    }
    func select(_ service: RegisteredService) {
        guard registrations.contains(service), let target = try? WorkspaceDestination(service: service) else { return }
        if target.profileKey == destination.profileKey { refresh(); return }
        let previous = active
        if let saved = pages[target.profileKey], !saved.retired { active = saved }
        else {
            active = WorkspacePage(destination: target); active.owner = self
            pages[target.profileKey] = active; active.webView.load(URLRequest(url: target.url))
        }
        NSLayoutConstraint.deactivate(webConstraints); previous.webView.removeFromSuperview()
        attachPage(); refresh(); window?.makeFirstResponder(webView)
    }
    private func attachPage() {
        guard let content = window?.contentView else { return }
        webView.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(webView)
        webConstraints = [webView.topAnchor.constraint(equalTo: notice.bottomAnchor, constant: 4),
            webView.leadingAnchor.constraint(equalTo: content.leadingAnchor), webView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: content.bottomAnchor)]
        NSLayoutConstraint.activate(webConstraints)
    }
    func accepts(_ page: WorkspacePage) -> Bool { page === active && !page.retired }
    func refresh() {
        window?.title = "Amplifier — " + destination.title
        computer.select(computer.itemArray.first { $0.representedObject as? String == destination.serviceID })
        browser.isEnabled = !active.retired; webView.isHidden = active.retired
        notice.stringValue = active.status; notice.isHidden = active.status.isEmpty
    }
    @objc private func selectComputer() {
        if let id = computer.selectedItem?.representedObject as? String,
           let service = registrations.first(where: { $0.id == id }) { select(service) }
        else { refresh(); onManage?() }
    }
    @objc private func newWindow() { onNew?() }
    @objc func openBrowser(_ sender: Any?) {
        guard !active.retired else { return }
        NSWorkspace.shared.open(webView.url.flatMap { destination.contains($0) ? $0 : nil } ?? destination.url)
    }
    @objc func goBack() { if !active.retired { webView.goBack() } }
    @objc func goForward() { if !active.retired { webView.goForward() } }
    @objc func reloadPage(_ sender: Any?) { if !active.retired { webView.reload() } }
    @objc func zoomIn(_ sender: Any?) { webView.pageZoom = min(3, webView.pageZoom + 0.1) }
    @objc func zoomOut(_ sender: Any?) { webView.pageZoom = max(0.5, webView.pageZoom - 0.1) }
    @objc func actualSize(_ sender: Any?) { webView.pageZoom = 1 }
    func windowWillClose(_ notification: Notification) { onClose?() }
}

@MainActor final class WorkspacePage: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    let destination: WorkspaceDestination
    let webView: WKWebView
    weak var owner: WorkspaceWindow?
    private(set) var retired = false
    private(set) var status = ""
    private var downloads: [WKDownload] = []
    var activeWindow: NSWindow? { owner?.accepts(self) == true ? owner?.window : nil }
    init(destination: WorkspaceDestination, configuration supplied: WKWebViewConfiguration? = nil) {
        self.destination = destination
        let configuration = supplied ?? WKWebViewConfiguration()
        if supplied == nil { configuration.websiteDataStore = WKWebsiteDataStore(forIdentifier: WorkspaceWindow.profileIdentifier(destination)) }
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init(); webView.navigationDelegate = self; webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.setAccessibilityLabel("Amplifier workspace on " + destination.title)
    }
    func validate(_ service: RegisteredService?) {
        guard !retired, !destination.matches(service) else { return }
        retired = true; webView.stopLoading()
        message("This connection changed. Open Computers in Settings to reconnect. Your other pages are unchanged.")
    }
    func message(_ text: String) { status = text; if owner?.accepts(self) == true || retired { owner?.refresh() } }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard !retired, let url = action.request.url else { decisionHandler(.cancel); return }
        // Subframes cannot retarget the workspace's top-level connection.
        if action.targetFrame?.isMainFrame == false { decisionHandler(.allow); return }
        switch WorkspaceNavigation.decide(url, destination: destination, userInitiated: action.navigationType == .linkActivated) {
        case .workspace: decisionHandler(action.shouldPerformDownload ? .download : .allow)
        case .browser:
            if activeWindow != nil { NSWorkspace.shared.open(url) }
            decisionHandler(.cancel)
        case .refuse:
            message("This page needs a browser. Choose Open in Browser to continue."); decisionHandler(.cancel)
        }
    }
    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        decisionHandler(retired ? .cancel : (response.canShowMIMEType ? .allow : .download))
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { if !retired { message("") } }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard (error as NSError).code != NSURLErrorCancelled else { return }
        message("Couldn't open this computer. Check its connection, or open it in your browser.")
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        message("This window stopped responding. Reload when you're ready; check your chat before sending again.")
    }
    // TLS and host sign-in use WebKit's normal system behavior. There is no
    // challenge override, injected token, cookie copy or JavaScript bridge.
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
    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { downloads.append(download); download.delegate = self }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { downloads.append(download); download.delegate = self }
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        guard let window = activeWindow else { completionHandler(nil); return }
        let panel = NSSavePanel(); panel.nameFieldStringValue = URL(fileURLWithPath: suggestedFilename).lastPathComponent
        panel.beginSheetModal(for: window) { [weak self] in
            completionHandler($0 == .OK && self?.activeWindow != nil ? panel.url : nil)
        }
    }
    func downloadDidFinish(_ download: WKDownload) { downloads.removeAll { $0 === download } }
    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        downloads.removeAll { $0 === download }; message("The download didn't finish. Try again from the page when you're ready.")
    }
}
#endif
