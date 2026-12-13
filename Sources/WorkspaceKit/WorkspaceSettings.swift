#if os(macOS)
import AppKit
import WebKit
import CoreFoundation

/// The shared Settings page has a small, closed local interface. It cannot name
/// a URL, file, command, credential or installation to execute against.
public struct WorkspaceSettingsRequest {
    public let action: String
    public let arguments: [String: Any]
    public static func read(_ action: String, arguments: [String: Any]) -> Self? {
        let plain: Set<String> = ["connection-add", "connection-local", "manage-devices", "login-settings",
            "service-start", "service-stop", "service-restart", "update-check", "update-check-silent", "update-install",
            "repair", "reset", "remove-host", "remove-app"]
        let connection: Set<String> = ["connection-edit", "connection-default", "connection-open",
            "connection-disconnect", "connection-forget", "connection-tempo"]
        guard let revision = arguments["revision"] as? NSNumber,
              CFGetTypeID(revision) != CFBooleanGetTypeID(), revision.doubleValue.isFinite,
              revision.doubleValue >= 0, revision.doubleValue <= 9007199254740991, revision.doubleValue.rounded() == revision.doubleValue else { return nil }
        let keys = Set(arguments.keys)
        if plain.contains(action) { guard keys == ["revision"] else { return nil } }
        else if connection.contains(action) {
            guard keys == ["revision", "id"], let id = arguments["id"] as? String,
                  !id.isEmpty, id.utf8.count <= 256, !id.unicodeScalars.contains(where: { $0.value < 32 }) else { return nil }
        } else if action == "update-automatic" {
            guard keys == ["revision", "value"], let value = arguments["value"] as? NSNumber,
                  CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
        } else if action == "preference" {
            guard keys == ["revision", "key", "value"], let key = arguments["key"] as? String else { return nil }
            let booleans: Set<String> = ["openAtLogin", "tempoEnabled", "notificationsEnabled", "includeAllChats",
                "tempoOngoingWork", "tempoGroupByComputer", "tempoComputerHeadings"]
            let choices = ["tempoNoticeVisibility": ["visible", "hidden", "hover"],
                "tempoShape": ["relay", "accord", "d20", "crest", "meter", "clippy"],
                "tempoPalette": ["blue", "cyan", "amber", "crimson", "green", "purple", "cyan-amber", "purple-blue"],
                "tempoFinish": ["clear", "dark"]]
            if booleans.contains(key) {
                guard let value = arguments["value"] as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
            } else {
                guard let value = arguments["value"] as? String, choices[key]?.contains(value) == true else { return nil }
            }
        } else { return nil }
        return Self(action: action, arguments: arguments)
    }
}

/// Native settings are separate from the presentation-only window interface.
/// Each instance belongs to one exact current top-level document. Native owners
/// still validate the current registration and confirm consequential actions.
@MainActor public final class WorkspaceSettingsBridge: NSObject, WKScriptMessageHandlerWithReply {
    public static let handler = "amplifierSettings"
    public weak var webView: WKWebView?
    public var isCurrent: () -> Bool = { false }
    public var documentRevision: () -> Int = { 0 }
    public var read: () throws -> [String: Any]
    public var perform: (String, [String: Any]) throws -> [String: Any]
    private let documentURL: URL

    public init(documentURL: URL, read: @escaping () throws -> [String: Any],
                perform: @escaping (String, [String: Any]) throws -> [String: Any]) {
        self.documentURL = documentURL; self.read = read; self.perform = perform
    }
    public func install(in configuration: WKWebViewConfiguration) {
        let encoded = String(data: try! JSONSerialization.data(withJSONObject: documentURL.absoluteString,
            options: .fragmentsAllowed), encoding: .utf8)!
        configuration.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: Self.handler)
        configuration.userContentController.addUserScript(WKUserScript(source: """
        (() => {
          const target = new URL(\(encoded));
          if (window.top !== window || location.origin !== target.origin || location.pathname !== target.pathname) return;
          const documentID = Array.from(crypto.getRandomValues(new Uint32Array(4))).join('-');
          Object.defineProperty(window, '__amplifierSettingsDocument', {value: documentID});
          const call = value => window.webkit.messageHandlers.amplifierSettings.postMessage({...value,documentID});
          Object.defineProperty(window, 'amplifierSettings', {value: Object.freeze({version: 1,
            read: () => call({operation:'read'}),
            perform: (action,args) => call({operation:'perform',action,args})
          })});
        })();
        """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    }
    private func matches(_ url: URL?) -> Bool {
        guard let url else { return false }
        if documentURL.isFileURL { return url.isFileURL && url.standardizedFileURL.path == documentURL.standardizedFileURL.path }
        return url.scheme == documentURL.scheme && url.host?.lowercased() == documentURL.host?.lowercased()
            && (url.port ?? (url.scheme == "https" ? 443 : 80)) == (documentURL.port ?? (documentURL.scheme == "https" ? 443 : 80))
            && (url.path.isEmpty ? "/" : url.path) == (documentURL.path.isEmpty ? "/" : documentURL.path) && url.user == nil && url.password == nil
    }
    public func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                                      replyHandler: @escaping (Any?, String?) -> Void) {
        guard message.name == Self.handler, message.frameInfo.isMainFrame, isCurrent(),
              message.webView === webView, matches(message.frameInfo.request.url), matches(webView?.url),
              let body = message.body as? [String: Any] else {
            replyHandler(nil, "Settings is no longer open for this computer."); return
        }
        if !documentURL.isFileURL {
            let origin = message.frameInfo.securityOrigin
            guard origin.protocol == documentURL.scheme, origin.host.lowercased() == documentURL.host?.lowercased(),
                  (origin.port == 0 ? (origin.protocol == "https" ? 443 : 80) : origin.port)
                    == (documentURL.port ?? (documentURL.scheme == "https" ? 443 : 80)) else {
                replyHandler(nil, "Settings belongs to another computer."); return
            }
        }
        guard let id = body["documentID"] as? String, !id.isEmpty, id.utf8.count <= 128 else {
            replyHandler(nil, "Settings belongs to an earlier page."); return
        }
        let revision = documentRevision()
        webView?.callAsyncJavaScript("return window.__amplifierSettingsDocument", arguments: [:], in: nil, in: .page) { [weak self] result in
            guard let self, self.isCurrent(), self.documentRevision() == revision, self.matches(self.webView?.url),
                  case .success(let current) = result, current as? String == id else {
                replyHandler(nil, "Settings belongs to an earlier page."); return
            }
            self.reply(to: body, replyHandler: replyHandler)
        }
    }
    private func reply(to body: [String: Any], replyHandler: @escaping (Any?, String?) -> Void) {
        do {
            if Set(body.keys) == ["operation", "documentID"], body["operation"] as? String == "read" {
                replyHandler(try read(), nil)
            } else if Set(body.keys) == ["operation", "action", "args", "documentID"], body["operation"] as? String == "perform",
                      let action = body["action"] as? String, let arguments = body["args"] as? [String: Any],
                      let request = WorkspaceSettingsRequest.read(action, arguments: arguments) {
                replyHandler(try perform(request.action, request.arguments), nil)
            } else { replyHandler(nil, "This Settings action is not supported.") }
        } catch { replyHandler(nil, error.localizedDescription) }
    }
    public func publish(_ state: [String: Any]) {
        guard isCurrent(), matches(webView?.url), let data = try? JSONSerialization.data(withJSONObject: state),
              let json = String(data: data, encoding: .utf8) else { return }
        webView?.callAsyncJavaScript("window.dispatchEvent(new CustomEvent('amplifier-settings-changed',{detail:JSON.parse(state)}))",
            arguments: ["state": json], in: nil, in: .page, completionHandler: nil)
    }
}
#endif
