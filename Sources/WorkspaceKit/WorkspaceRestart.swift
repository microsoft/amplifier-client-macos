#if os(macOS)
import AppKit
import WebKit
import ClientCore

/// Transient presentation of this preparation only. It grants no consent and
/// retains no page content, service action or new retry state.
@MainActor public struct WorkspaceRestartRefusal {
    public enum Reason: Equatable {
        case page(ViewRestartReceipt.Reason)
        case nativeAction, connection, draft, downloads, changed, unavailable
    }
    public let reason: Reason
    public let windowTitle: String?
    public let showWindow: (() -> Void)?
    public init(_ reason: Reason, windowTitle: String? = nil, showWindow: (() -> Void)? = nil) {
        self.reason = reason; self.windowTitle = windowTitle; self.showWindow = showWindow
    }
    public var message: String {
        switch reason {
        case .page(.unsavedEditor): "Save the unfinished changes in this window before continuing the update."
        case .page(.localEffect): "Finish the current send, upload or call in this window before continuing the update."
        case .page(.storageUnavailable), .draft: "Your work could not be saved. Keep Amplifier open and check the affected window."
        case .connection: "Finish or cancel the connection dialog before continuing the update."
        case .nativeAction: "Finish the current Amplifier action before continuing the update."
        case .downloads: "Let the current download finish before continuing the update."
        case .page(.cancelled), .changed: "A window or connection changed during preparation. Check the window, then continue the update."
        case .page(.notReady), .page(.preparationFailed):
            "Amplifier could not finish preparing this window to reopen. Check the window, then continue the update."
        case .unavailable: "Amplifier could not finish preparing its windows to reopen. Check your open windows, then continue the update."
        }
    }
}

@MainActor public enum WorkspaceRestartPreparation {
    case ready
    case blocked(WorkspaceRestartRefusal)
    public var isReady: Bool { if case .ready = self { return true }; return false }
}

/// Fixed native-to-web restart interface. It grants the page no native action.
@MainActor final class WorkspaceViewRestart {
    let id: String
    private(set) var request: String?
    private var document: String?
    private var ready = false
    private var generation = 0
    init(id: String = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()) { self.id = id }

    func install(in configuration: WKWebViewConfiguration, destination: WorkspaceDestination) {
        var parts = URLComponents(url: destination.url, resolvingAgainstBaseURL: false)!
        if parts.port == (parts.scheme == "https" ? 443 : 80) { parts.port = nil }
        parts.path = ""; parts.query = nil; parts.fragment = nil
        let origin = String(data: try! JSONSerialization.data(withJSONObject: parts.string!, options: .fragmentsAllowed), encoding: .utf8)!
        configuration.userContentController.addUserScript(WKUserScript(source: """
        (() => {
          const origin = \(origin), id = '\(id)';
          if (window !== window.top || location.origin !== origin || !['/', '/login'].includes(location.pathname)) return;
          Object.defineProperty(window, 'amplifierView', {value:Object.freeze({version:1,id,origin})});
          let document = crypto.randomUUID().replaceAll('-', ''), active = null;
          function cancel() {
            const request = active; active = null;
            if (request !== null) { try { window.amplifierViewLifecycle?.cancelRestart(request); } catch {} }
          }
          addEventListener('pagehide', () => { cancel(); document = crypto.randomUUID().replaceAll('-', ''); });
          Object.defineProperty(window, '__amplifierViewRestart', {value:Object.freeze({
            get document() { return document; },
            async prepare(expected, requestId) {
              if (expected !== document || active !== null || !/^[0-9a-f]{32}$/.test(requestId)) return null;
              active = requestId;
              let value;
              try { value = await window.amplifierViewLifecycle?.prepareRestart(requestId); } catch {}
              if (active !== requestId || expected !== document) return null;
              if (value?.version !== 1 || value.viewId !== id || value.requestId !== requestId) return null;
              return value;
            },
            cancel(expected, requestId) {
              if (expected !== document || active !== requestId) return false;
              cancel(); return true;
            }
          })});
        })();
        """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    }
    func prepare(_ requestID: String, page: WorkspacePage) async -> ViewRestartReceipt.Readiness? {
        guard request == nil, !page.retired, let url = page.webView.url, page.destination.contains(url) else { return nil }
        let expectedGeneration = generation
        request = requestID; ready = false
        do {
            let value = await evaluate(page.webView, script: "return window.__amplifierViewRestart?.document", timeout: 5)
            guard request == requestID, generation == expectedGeneration,
                  let token = value as? String, ViewRestartReceipt.identifier(token) else { return nil }
            document = token
            let result = await evaluate(page.webView,
                script: "return await window.__amplifierViewRestart?.prepare(document, request)",
                arguments: ["document": token, "request": requestID], timeout: 60)
            guard request == requestID, document == token, generation == expectedGeneration, !page.retired,
                  let currentURL = page.webView.url, page.destination.contains(currentURL),
                  let result, let readiness = ViewRestartReceipt.read(result, viewID: id, requestID: requestID) else { return nil }
            ready = readiness == .ready
            return readiness
        }
    }
    func isReady(_ requestID: String) -> Bool { request == requestID && ready && document != nil }
    // Keep the old document token for cancellation if provisional navigation
    // fails and WebKit retains that document. Invalidation itself never consents.
    func invalidate() { ready = false; generation += 1 }
    func cancel(page: WorkspacePage) async {
        let old = request, token = document
        request = nil; document = nil; ready = false
        if let old, let token {
            _ = await evaluate(page.webView, script: "return window.__amplifierViewRestart?.cancel(document, request)",
                arguments: ["document": token, "request": old], timeout: 5)
        }
    }
    private func evaluate(_ webView: WKWebView, script: String, arguments: [String: Any] = [:], timeout: UInt64) async -> Any? {
        await withCheckedContinuation { continuation in
            var finished = false
            let deadline = Task { @MainActor in
                try? await Task.sleep(nanoseconds: timeout * 1_000_000_000)
                guard !finished else { return }
                finished = true; continuation.resume(returning: nil)
            }
            webView.callAsyncJavaScript(script, arguments: arguments, in: nil, in: .page) { result in
                guard !finished else { return }
                finished = true; deadline.cancel()
                continuation.resume(returning: try? result.get())
            }
        }
    }
}
#endif
