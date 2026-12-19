#if os(macOS)
import AppKit
import WebKit
import XCTest
import ClientCore
@testable import WorkspaceKit

@MainActor final class WorkspaceWindowsTests: XCTestCase {
    func testVoicePTTJavaScriptIsFixedForEveryTypedAction() {
        XCTAssertEqual(WorkspaceWindows.voicePTTJavaScript(for: .begin), "window.__amplifierVoicePTT?.begin?.()")
        XCTAssertEqual(WorkspaceWindows.voicePTTJavaScript(for: .commit), "window.__amplifierVoicePTT?.commit?.()")
        XCTAssertEqual(WorkspaceWindows.voicePTTJavaScript(for: .cancel), "window.__amplifierVoicePTT?.cancel?.()")
        XCTAssertEqual(WorkspaceWindows.voicePTTStateJavaScript, "window.__amplifierVoicePTT?.state?.()")
    }

    func testVoicePTTWithoutWorkspaceIsSilentAndNeverOpensAWindow() {
        _ = NSApplication.shared
        let manager = WorkspaceWindows()
        manager.manageConnections = { XCTFail("PTT must not prompt for a connection") }
        let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
        XCTAssertFalse(manager.dispatchVoicePTT(.begin))
        XCTAssertFalse(manager.dispatchVoicePTT(.commit))
        XCTAssertFalse(manager.dispatchVoicePTT(.cancel))
        XCTAssertEqual(Set(NSApp.windows.map(ObjectIdentifier.init)), prior)
        XCTAssertFalse(manager.hasVisibleWindow)
    }

    func testVoicePTTSelectsOnlyFrontmostActiveCallAndKeepsOwnerAcrossFocusAndSettingsChanges() async throws {
        _ = NSApplication.shared
        for terminal in [WorkspaceVoicePTTAction.commit, .cancel] {
            let service = try await voicePTTService()
            let otherService = try await voicePTTService()
            let manager = WorkspaceWindows(); manager.update([service, otherService])
            manager.makeLocalSettings = { _ in WorkspaceLocalSettings(view: NSView(), present: { _, _, _ in }) }
            let first = try await openVoicePTTWindow(manager, service: service)
            let second = try await openVoicePTTWindow(manager, service: otherService)
            defer { first.close(); second.close() }
            first.window?.makeKeyAndOrderFront(nil)
            XCTAssertTrue(NSApp.orderedWindows.first === first.window)
            let beforeKeyWindow = NSApp.keyWindow
            try await beginVoicePTT(manager, owner: first)
            XCTAssertTrue(NSApp.keyWindow === beforeKeyWindow)
            let backgroundEvents = try await voicePTTEvents(in: second.webView)
            XCTAssertEqual(backgroundEvents, [], "A second connected PTT call must never receive begin")

            // Neither a new frontmost window nor native Settings can take ownership.
            second.window?.makeKeyAndOrderFront(nil)
            XCTAssertTrue(NSApp.orderedWindows.first === second.window)
            let third = try await openVoicePTTWindow(manager, service: service)
            defer { third.close() }
            third.window?.makeKeyAndOrderFront(nil)
            first.showNativeSettings(.privacy)
            XCTAssertTrue(first.nativeSettingsVisible && first.webView.isHidden)
            XCTAssertTrue(manager.dispatchVoicePTT(terminal))
            XCTAssertFalse(manager.dispatchVoicePTT(terminal), "Each hold has exactly one terminal delivery")
            let firstEvents = try await voicePTTEvents(in: first.webView)
            let secondEvents = try await voicePTTEvents(in: second.webView)
            let thirdEvents = try await voicePTTEvents(in: third.webView)
            XCTAssertEqual(firstEvents, ["begin", terminal.rawValue])
            XCTAssertEqual(secondEvents, [], "Focus changes must not redirect the owner's release")
            XCTAssertEqual(thirdEvents, [], "A window opened after begin must never receive its release")
        }
    }

    func testVoicePTTSkipsFrontmostWithoutConnectedPTTCallAndSelectsBackgroundOwner() async throws {
        _ = NSApplication.shared
        for terminal in [WorkspaceVoicePTTAction.commit, .cancel] {
            for state in [
                "{status: 'idle', micMode: 'push_to_talk'}",
                "{status: 'connected', micMode: 'open_mic'}"
            ] {
                let service = try await voicePTTService()
                let manager = WorkspaceWindows(); manager.update([service])
                let background = try await openVoicePTTWindow(manager, service: service)
                let frontmost = try await openVoicePTTWindow(manager, service: service)
                defer { background.close(); frontmost.close() }
                _ = try await frontmost.webView.evaluateJavaScript("window.__amplifierVoicePTT.state = () => (\(state)); true;")
                frontmost.window?.makeKeyAndOrderFront(nil)
                XCTAssertTrue(NSApp.orderedWindows.first === frontmost.window)
                try await beginVoicePTT(manager, owner: background)
                XCTAssertTrue(NSApp.orderedWindows.first === frontmost.window, "Probing must not raise the selected owner")
                XCTAssertTrue(manager.dispatchVoicePTT(terminal))
                let backgroundEvents = try await voicePTTEvents(in: background.webView)
                let frontmostEvents = try await voicePTTEvents(in: frontmost.webView)
                XCTAssertEqual(backgroundEvents, ["begin", terminal.rawValue])
                XCTAssertEqual(frontmostEvents, [])
            }
        }
    }

    func testVoicePTTBeginsOnRetainedLocalDocumentBehindNativeSettings() async throws {
        _ = NSApplication.shared
        let service = try await voicePTTService()
        let manager = WorkspaceWindows(); manager.update([service])
        manager.makeLocalSettings = { _ in WorkspaceLocalSettings(view: NSView(), present: { _, _, _ in }) }
        let controller = try await openVoicePTTWindow(manager, service: service)
        defer { controller.close() }
        controller.showNativeSettings(.privacy)
        XCTAssertTrue(controller.nativeSettingsVisible && controller.webView.isHidden)
        try await beginVoicePTT(manager, owner: controller)
        XCTAssertTrue(manager.dispatchVoicePTT(.commit))
        let events = try await voicePTTEvents(in: controller.webView)
        XCTAssertEqual(events, ["begin", "commit"])
    }

    func testVoicePTTRegisteredRemoteHTTPSIsExcludedEvenWhenFrontmostAndSameOrigin() async throws {
        _ = NSApplication.shared
        let local = try await voicePTTService()
        let remote = try RegisteredService(address: "https://remote.example.com")
        let manager = WorkspaceWindows(); manager.update([local, remote])
        let localWindow = try await openVoicePTTWindow(manager, service: local)
        let remoteWindow = try await openVoicePTTWindow(manager, service: remote)
        defer { localWindow.close(); remoteWindow.close() }
        remoteWindow.window?.makeKeyAndOrderFront(nil)
        XCTAssertTrue(remoteWindow.webView.url.map(remoteWindow.destination.contains) == true)
        XCTAssertFalse(WorkspaceWindows.isLocalVoicePTTEligible(remoteWindow, services: [local, remote]))
        XCTAssertTrue(WorkspaceWindows.isLocalVoicePTTEligible(localWindow, services: [local, remote]))
        try await beginVoicePTT(manager, owner: localWindow)
        XCTAssertTrue(manager.dispatchVoicePTT(.cancel))
        let localEvents = try await voicePTTEvents(in: localWindow.webView)
        let remoteEvents = try await voicePTTEvents(in: remoteWindow.webView)
        XCTAssertEqual(localEvents, ["begin", "cancel"])
        XCTAssertEqual(remoteEvents, [])
        manager.update([remote])
        XCTAssertFalse(manager.dispatchVoicePTT(.begin), "Remote-only registrations must not accept the local mic hotkey")
    }

    func testVoicePTTEligibilityUsesExactLoopbackHostOrManagedLocalBinding() async throws {
        _ = NSApplication.shared
        let server = try PresentationServer(); defer { server.stop() }
        let port = try await server.start()
        for address in ["http://127.0.0.1:\(port)", "http://localhost:\(port)", "http://[::1]:\(port)",
                        "https://localhost:\(port)", "https://127.0.0.1:\(port)", "https://[::1]:\(port)",
                        "https://remote.example.com", "https://localhost.example.com", "https://127.0.0.1.example.com"] {
            let service = try RegisteredService(address: address)
            let configuration = WKWebViewConfiguration(); configuration.websiteDataStore = .nonPersistent()
            let controller = WorkspaceWindow(destination: try WorkspaceDestination(service: service), configuration: configuration)
            defer { controller.close() }
            controller.update([service])
            try await loadVoicePTTDocument(controller.webView, baseURL: controller.destination.url)
            XCTAssertEqual(WorkspaceWindows.isLocalVoicePTTEligible(controller, services: [service]),
                           !address.contains("example.com"), address)
            XCTAssertFalse(WorkspaceWindows.isLocalVoicePTTEligible(controller, services: []))
        }
        let local = try ManagedLocalInstallation(root: "/example/installed", home: "/example/data",
                                                origin: "https://managed.example.test:\(port)")
        var registry = ServiceRegistry()
        let service = try registry.adoptInstalled(local)
        let configuration = WKWebViewConfiguration(); configuration.websiteDataStore = .nonPersistent()
        let controller = WorkspaceWindow(destination: try WorkspaceDestination(service: service), configuration: configuration)
        defer { controller.close() }
        controller.update([service])
        try await loadVoicePTTDocument(controller.webView, baseURL: controller.destination.url)
        XCTAssertTrue(WorkspaceWindows.isLocalVoicePTTEligible(controller, services: [service]))
    }

    func testVoicePTTUnexpectedSecondBeginCancelsPreviousHoldFirst() async throws {
        _ = NSApplication.shared
        let service = try await voicePTTService()
        let manager = WorkspaceWindows(); manager.update([service])
        let controller = try await openVoicePTTWindow(manager, service: service)
        defer { controller.close() }
        try await beginVoicePTT(manager, owner: controller)
        try await beginVoicePTT(manager, owner: controller)
        XCTAssertTrue(manager.dispatchVoicePTT(.commit))
        let events = try await voicePTTEvents(in: controller.webView)
        XCTAssertEqual(events, ["begin", "cancel", "begin", "commit"])
    }

    func testVoicePTTReleaseBeforeProbeStartsNeverBegins() async throws {
        _ = NSApplication.shared
        for terminal in [WorkspaceVoicePTTAction.commit, .cancel] {
            let service = try await voicePTTService()
            let manager = WorkspaceWindows(); manager.update([service])
            let controller = try await openVoicePTTWindow(manager, service: service)
            defer { controller.close() }
            XCTAssertTrue(manager.dispatchVoicePTT(.begin))
            XCTAssertFalse(manager.dispatchVoicePTT(terminal), "A pending probe has no owner to release")
            let events = try await voicePTTEvents(in: controller.webView)
            XCTAssertEqual(events, [])
            try await beginVoicePTT(manager, owner: controller)
            XCTAssertTrue(manager.dispatchVoicePTT(.cancel))
            let nextEvents = try await voicePTTEvents(in: controller.webView)
            XCTAssertEqual(nextEvents, ["begin", "cancel"], "The fenced probe cannot join a later hold")
        }
    }

    func testVoicePTTReleaseDuringProbeNeverBeginsOrFallsThroughToBackgroundCall() async throws {
        _ = NSApplication.shared
        for terminal in [WorkspaceVoicePTTAction.commit, .cancel] {
            let service = try await voicePTTService()
            let manager = WorkspaceWindows(); manager.update([service])
            let background = try await openVoicePTTWindow(manager, service: service)
            let frontmost = try await openVoicePTTWindow(manager, service: service)
            defer { background.close(); frontmost.close() }
            let released = expectation(description: "Release while WebKit is still evaluating the state probe")
            let recorder = VoicePTTProbeRecorder {
                XCTAssertFalse(manager.dispatchVoicePTT(terminal))
                released.fulfill()
            }
            let content = frontmost.webView.configuration.userContentController
            content.add(recorder, name: "pttProbe")
            defer { content.removeScriptMessageHandler(forName: "pttProbe") }
            try await installDelayedVoicePTTProbe(in: frontmost.webView)
            frontmost.window?.makeKeyAndOrderFront(nil)
            XCTAssertTrue(manager.dispatchVoicePTT(.begin))
            await fulfillment(of: [released], timeout: 15)
            let frontmostEvents = try await voicePTTEvents(in: frontmost.webView)
            let backgroundEvents = try await voicePTTEvents(in: background.webView)
            XCTAssertEqual(frontmostEvents, [], "A late connected result must never reopen the mic after release")
            XCTAssertEqual(backgroundEvents, [], "A canceled probe must not select another call")
            XCTAssertFalse(manager.dispatchVoicePTT(.commit))
        }
    }

    func testVoicePTTRetirementDuringProbeInvalidatesLateResult() async throws {
        _ = NSApplication.shared
        let service = try await voicePTTService()
        let manager = WorkspaceWindows(); manager.update([service])
        let controller = try await openVoicePTTWindow(manager, service: service)
        defer { controller.close() }
        let retired = expectation(description: "Probe target retired before state result")
        let recorder = VoicePTTProbeRecorder {
            manager.update([])
            retired.fulfill()
        }
        let content = controller.webView.configuration.userContentController
        content.add(recorder, name: "pttProbe")
        defer { content.removeScriptMessageHandler(forName: "pttProbe") }
        try await installDelayedVoicePTTProbe(in: controller.webView)
        XCTAssertTrue(manager.dispatchVoicePTT(.begin))
        await fulfillment(of: [retired], timeout: 15)
        let events = try await voicePTTEvents(in: controller.webView)
        XCTAssertEqual(events, [])
        XCTAssertTrue(controller.retired)
        XCTAssertFalse(manager.dispatchVoicePTT(.commit))
    }

    func testVoicePTTCloseCancelsOnlyOwnerBeforeClosingAndNeverRedirectsToOtherCall() async throws {
        _ = NSApplication.shared
        let service = try await voicePTTService()
        let manager = WorkspaceWindows(); manager.update([service])
        let first = try await openVoicePTTWindow(manager, service: service)
        let second = try await openVoicePTTWindow(manager, service: service)
        defer { first.close(); second.close() }
        first.window?.makeKeyAndOrderFront(nil)
        try await beginVoicePTT(manager, owner: first)
        let invalidate = first.onVoicePTTInvalidation
        var cancelledBeforeClose = false
        first.onVoicePTTInvalidation = {
            cancelledBeforeClose = !first.closed
            invalidate?()
        }
        first.close()
        XCTAssertTrue(cancelledBeforeClose)
        XCTAssertTrue(first.closed)
        XCTAssertFalse(manager.dispatchVoicePTT(.commit))
        let firstEvents = try await voicePTTEvents(in: first.webView)
        let secondEvents = try await voicePTTEvents(in: second.webView)
        XCTAssertEqual(firstEvents, ["begin", "cancel"])
        XCTAssertEqual(secondEvents, [])
        first.onVoicePTTInvalidation = invalidate
    }

    func testVoicePTTRetirementCancelsBeforeRetiringAndClearsOwnership() async throws {
        _ = NSApplication.shared
        let service = try await voicePTTService()
        let manager = WorkspaceWindows(); manager.update([service])
        let controller = try await openVoicePTTWindow(manager, service: service)
        defer { controller.close() }
        try await beginVoicePTT(manager, owner: controller)
        let invalidate = controller.onVoicePTTInvalidation
        var cancelledBeforeRetirement = false
        controller.onVoicePTTInvalidation = {
            cancelledBeforeRetirement = !controller.retired
            invalidate?()
        }
        manager.update([])
        XCTAssertTrue(cancelledBeforeRetirement)
        XCTAssertTrue(controller.retired)
        XCTAssertFalse(manager.dispatchVoicePTT(.commit))
        let events = try await voicePTTEvents(in: controller.webView)
        XCTAssertEqual(events, ["begin", "cancel"])
        controller.onVoicePTTInvalidation = invalidate
    }

    func testVoicePTTSwitchCancelsOriginalDocumentNeverRedirectsToReplacement() async throws {
        _ = NSApplication.shared
        let local = try await voicePTTService()
        let other = try RegisteredService(address: "https://remote.example.com")
        let manager = WorkspaceWindows(); manager.update([local, other])
        let controller = try await openVoicePTTWindow(manager, service: local)
        defer { controller.close() }
        let original = controller.webView
        try await beginVoicePTT(manager, owner: controller)
        controller.select(other)
        try await loadVoicePTTDocument(controller.webView, baseURL: controller.destination.url)
        XCTAssertFalse(manager.dispatchVoicePTT(.commit))
        let originalEvents = try await voicePTTEvents(in: original)
        let replacementEvents = try await voicePTTEvents(in: controller.webView)
        XCTAssertEqual(originalEvents, ["begin", "cancel"])
        XCTAssertEqual(replacementEvents, [])
    }

    func testVoicePTTReloadCancelsBeforeReloadAndClearsOwnership() async throws {
        _ = NSApplication.shared
        let service = try await voicePTTService()
        let manager = WorkspaceWindows(); manager.update([service])
        let controller = try await openVoicePTTWindow(manager, service: service)
        defer { controller.close() }
        try await beginVoicePTT(manager, owner: controller)
        let cancel = expectation(description: "Held document received cancel before reload")
        let recorder = VoicePTTCancelRecorder(cancel)
        let content = controller.webView.configuration.userContentController
        content.add(recorder, name: "pttCancel")
        defer { content.removeScriptMessageHandler(forName: "pttCancel") }
        _ = try await controller.webView.evaluateJavaScript("""
            window.__amplifierVoicePTT.cancel = () => { window.webkit.messageHandlers.pttCancel.postMessage('cancel'); };
            true;
            """)
        controller.reloadPage(nil)
        XCTAssertFalse(manager.dispatchVoicePTT(.commit))
        await fulfillment(of: [cancel], timeout: 15)
        controller.webView.stopLoading()
    }

    func testVoicePTTSoftwareRemovalCancelsBeforeTearingDownHeldPage() async throws {
        _ = NSApplication.shared
        let service = try await voicePTTService()
        let manager = WorkspaceWindows(); manager.update([service])
        let controller = try await openVoicePTTWindow(manager, service: service)
        defer { controller.close() }
        let view = controller.webView
        try await beginVoicePTT(manager, owner: controller)
        let invalidate = controller.onVoicePTTInvalidation
        var cancelledBeforeTeardown = false
        controller.onVoicePTTInvalidation = {
            cancelledBeforeTeardown = cancelledBeforeTeardown
                || (!controller.retired && !controller.closed && view.navigationDelegate != nil)
            invalidate?()
        }
        try manager.closeForSoftwareRemoval()
        XCTAssertTrue(cancelledBeforeTeardown)
        XCTAssertNil(view.navigationDelegate)
        XCTAssertFalse(manager.dispatchVoicePTT(.commit))
        let events = try await voicePTTEvents(in: view)
        XCTAssertEqual(events, ["begin", "cancel"])
        controller.onVoicePTTInvalidation = invalidate
    }

    func testVoicePTTTerminalDeliveryIsNotBlockedBySoftwareRemovalAdmission() async throws {
        _ = NSApplication.shared
        let service = try await voicePTTService()
        for terminal in [WorkspaceVoicePTTAction.commit, .cancel] {
            let manager = WorkspaceWindows(); manager.update([service])
            let controller = try await openVoicePTTWindow(manager, service: service)
            defer { controller.close() }
            try await beginVoicePTT(manager, owner: controller)
            XCTAssertFalse(try manager.openSoftwareRemover {
                XCTAssertFalse(manager.dispatchVoicePTT(.begin))
                XCTAssertTrue(manager.dispatchVoicePTT(terminal))
                return false
            })
            let events = try await voicePTTEvents(in: controller.webView)
            XCTAssertEqual(events, ["begin", terminal.rawValue])
        }
    }

    func testVoicePTTRefusesNonWorkspaceDocumentsResetAndRetiredViews() async throws {
        _ = NSApplication.shared
        let service = try await voicePTTService()
        let manager = WorkspaceWindows(); manager.update([service])
        let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
        manager.open(service)
        let controller = try XCTUnwrap(NSApp.windows.filter { !prior.contains(ObjectIdentifier($0)) }
            .compactMap { $0.windowController as? WorkspaceWindow }.first)
        defer { controller.close() }
        try await loadDocument(controller.webView) // about:blank is not a host workspace.
        XCTAssertFalse(manager.dispatchVoicePTT(.begin))
        try await loadVoicePTTDocument(controller.webView, baseURL: controller.destination.url)
        controller.purpose = .reset
        XCTAssertFalse(manager.dispatchVoicePTT(.begin))
        controller.purpose = .work
        try await beginVoicePTT(manager, owner: controller)
        manager.update([])
        XCTAssertFalse(manager.dispatchVoicePTT(.commit))
    }

    private func voicePTTService() async throws -> RegisteredService {
        let server = try PresentationServer()
        addTeardownBlock { server.stop() }
        let port = try await server.start()
        return try RegisteredService(address: "http://127.0.0.1:\(port)")
    }

    private func installDelayedVoicePTTProbe(in view: WKWebView) async throws {
        _ = try await view.evaluateJavaScript("""
            window.__amplifierVoicePTT.state = () => {
                window.webkit.messageHandlers.pttProbe.postMessage('probe');
                // Keep the result in flight while the native message callback releases
                // or invalidates the hold. This delay is isolated to the synthetic page.
                const until = performance.now() + 300;
                while (performance.now() < until) {}
                return {status: 'connected', micMode: 'push_to_talk'};
            };
            true;
            """)
    }

    private func beginVoicePTT(_ manager: WorkspaceWindows, owner: WorkspaceWindow) async throws {
        let prior = try await voicePTTEvents(in: owner.webView) ?? []
        XCTAssertTrue(manager.dispatchVoicePTT(.begin))
        try await launchEventually(owner.webView) {
            let events = try await self.voicePTTEvents(in: owner.webView) ?? []
            return events.count > prior.count && events.last == "begin"
        }
    }

    private func openVoicePTTWindow(_ manager: WorkspaceWindows, service: RegisteredService) async throws -> WorkspaceWindow {
        let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
        manager.open(service, newWindow: true)
        let controller = try XCTUnwrap(NSApp.windows.filter { !prior.contains(ObjectIdentifier($0)) }
            .compactMap { $0.windowController as? WorkspaceWindow }.first)
        do { try await loadVoicePTTDocument(controller.webView, baseURL: controller.destination.url) }
        catch { controller.close(); throw error }
        return controller
    }

    private func loadVoicePTTDocument(_ view: WKWebView, baseURL: URL) async throws {
        view.stopLoading()
        let prior = view.navigationDelegate
        let loaded = expectation(description: "Synthetic PTT document loaded")
        let delegate = DocumentLoad(loaded)
        view.navigationDelegate = delegate
        defer { view.navigationDelegate = prior }
        delegate.onlyNavigation = view.loadHTMLString("""
            <!doctype html><script>
            window.pttEvents = [];
            window.__amplifierVoicePTT = {
                state: () => ({status: 'connected', micMode: 'push_to_talk'}),
                begin: () => { window.pttEvents.push('begin'); },
                commit: () => { window.pttEvents.push('commit'); },
                cancel: () => { window.pttEvents.push('cancel'); }
            };
            </script>
            """, baseURL: baseURL)
        await fulfillment(of: [loaded], timeout: 15)
        if let error = delegate.error { throw error }
    }

    private func voicePTTEvents(in view: WKWebView) async throws -> [String]? {
        // Use WebKit's completion API just as the native dispatch does.
        try await withCheckedThrowingContinuation { reply in
            view.evaluateJavaScript("window.pttEvents") { value, error in
                if let error { reply.resume(throwing: error) }
                else { reply.resume(returning: value as? [String]) }
            }
        }
    }

    func testVoiceShortcutInitiatesIdleCallDrivesHUDAndEndsCall() async throws {
        _ = NSApplication.shared
        let service = try await voicePTTService()
        let manager = WorkspaceWindows()
        manager.update([service])
        let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
        manager.open(service, newWindow: true)
        let controller = try XCTUnwrap(NSApp.windows.filter { !prior.contains(ObjectIdentifier($0)) }
            .compactMap { $0.windowController as? WorkspaceWindow }.first)
        defer { manager.stopVoiceHUD(); controller.close() }

        let loaded = expectation(description: "Idle voice document loaded")
        let delegate = DocumentLoad(loaded)
        let priorDelegate = controller.webView.navigationDelegate
        controller.webView.navigationDelegate = delegate
        delegate.onlyNavigation = controller.webView.loadHTMLString("""
            <!doctype html>
            <button data-part="composer-primary-action" data-action="call.start" id="startBtn">Start</button>
            <button data-action="call.end" id="endBtn">End</button>
            <script>
            window.pttEvents = [];
            window.voiceStatus = 'idle';
            document.getElementById('startBtn').addEventListener('click', () => {
                window.pttEvents.push('start');
                window.voiceStatus = 'connected';
            });
            document.getElementById('endBtn').addEventListener('click', () => {
                window.pttEvents.push('end');
                window.voiceStatus = 'idle';
            });
            window.__amplifierVoicePTT = {
                state: () => ({status: window.voiceStatus, micMode: 'push_to_talk', pttTalking: window.pttTalking || false}),
                start: (opts) => {
                    window.pttEvents.push('start');
                    window.voiceStatus = 'connected';
                    return 'started';
                },
                begin: () => { window.pttTalking = true; window.pttEvents.push('begin'); },
                commit: () => { window.pttTalking = false; window.pttEvents.push('commit'); },
                cancel: () => { window.pttTalking = false; window.pttEvents.push('cancel'); }
            };
            </script>
            """, baseURL: controller.destination.url)
        await fulfillment(of: [loaded], timeout: 15)
        controller.webView.navigationDelegate = priorDelegate
        if let error = delegate.error { throw error }

        var states: [WorkspaceVoiceHUDState] = []
        manager.onVoiceHUDStateChanged = { states.append($0) }

        XCTAssertTrue(manager.triggerVoiceShortcutPress())
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if states.contains(.ready(micMode: "push_to_talk", replyMode: "spoken", muted: false, talking: true)) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(states.contains(.starting))
        XCTAssertTrue(states.contains(.ready(micMode: "push_to_talk", replyMode: "spoken", muted: false, talking: true)))

        manager.triggerVoiceShortcutRelease()
        XCTAssertEqual(states.last, .ready(micMode: "push_to_talk", replyMode: "spoken", muted: false, talking: false))

        manager.endActiveVoiceCall()
        let endDeadline = Date().addingTimeInterval(3)
        while Date() < endDeadline {
            if states.last == .hidden { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(states.last, .hidden)

        let events = try await voicePTTEvents(in: controller.webView)
        XCTAssertEqual(events, ["start", "begin", "commit", "end"])
    }

    func testVoiceShortcutSurfacesDraftNoticeInsteadOfSilentNoOp() async throws {
        _ = NSApplication.shared
        let service = try await voicePTTService()
        let manager = WorkspaceWindows()
        manager.update([service])
        let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
        manager.open(service, newWindow: true)
        let controller = try XCTUnwrap(NSApp.windows.filter { !prior.contains(ObjectIdentifier($0)) }
            .compactMap { $0.windowController as? WorkspaceWindow }.first)
        defer { manager.stopVoiceHUD(); controller.close() }

        let loaded = expectation(description: "Draft document loaded")
        let delegate = DocumentLoad(loaded)
        let priorDelegate = controller.webView.navigationDelegate
        controller.webView.navigationDelegate = delegate
        delegate.onlyNavigation = controller.webView.loadHTMLString("""
            <!doctype html>
            <button data-part="composer-primary-action" data-action="conversation.send">Send</button>
            <script>
            window.__amplifierVoicePTT = {
                state: () => ({status: 'idle', micMode: 'push_to_talk'}),
                start: () => 'draft_present'
            };
            </script>
            """, baseURL: controller.destination.url)
        await fulfillment(of: [loaded], timeout: 15)
        controller.webView.navigationDelegate = priorDelegate
        if let error = delegate.error { throw error }

        var states: [WorkspaceVoiceHUDState] = []
        manager.onVoiceHUDStateChanged = { states.append($0) }
        XCTAssertTrue(manager.triggerVoiceShortcutPress())
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if case .notice = states.last { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(states.last, .notice("Send or clear your draft first to start voice"))

        // Clearing notice resets state so a repeat press shows the notice again.
        manager.clearVoiceNoticeIfCurrent()
        XCTAssertEqual(states.last, .hidden)
        XCTAssertTrue(manager.triggerVoiceShortcutPress())
        let deadline2 = Date().addingTimeInterval(3)
        while Date() < deadline2 {
            if case .notice = states.last { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(states.last, .notice("Send or clear your draft first to start voice"))
    }

    func testVoiceShortcutRepeatedHoldsAndQuickReleaseDuringProbeNeverDropOrStickMic() async throws {
        _ = NSApplication.shared
        let service = try await voicePTTService()
        let manager = WorkspaceWindows()
        manager.update([service])
        let controller = try await openVoicePTTWindow(manager, service: service)
        defer { manager.stopVoiceHUD(); controller.close() }

        var states: [WorkspaceVoiceHUDState] = []
        manager.onVoiceHUDStateChanged = { states.append($0) }

        // 1. Quick tap: release immediately while the async state probe is still in flight -> must NEVER send begin.
        XCTAssertTrue(manager.triggerVoiceShortcutPress())
        manager.triggerVoiceShortcutRelease()
        try await Task.sleep(for: .milliseconds(350))
        let quickEvents = try await voicePTTEvents(in: controller.webView)
        XCTAssertEqual(quickEvents, [String](), "Quick release during probe must never start an orphaned begin")
        XCTAssertEqual(states.last, .ready(micMode: "push_to_talk", replyMode: "spoken", muted: false, talking: false))

        // 2. Repeated holds (hold 1, release, hold 2, release): superseded poller must NEVER hide HUD or drop hold 2.
        for hold in 1...2 {
            XCTAssertTrue(manager.triggerVoiceShortcutPress(), "Hold \(hold) must start")
            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline {
                if states.last == .ready(micMode: "push_to_talk", replyMode: "spoken", muted: false, talking: true) { break }
                try await Task.sleep(for: .milliseconds(30))
            }
            XCTAssertEqual(states.last, .ready(micMode: "push_to_talk", replyMode: "spoken", muted: false, talking: true), "Hold \(hold) listening")
            manager.triggerVoiceShortcutRelease()
            XCTAssertEqual(states.last, .ready(micMode: "push_to_talk", replyMode: "spoken", muted: false, talking: false), "Hold \(hold) released")
            try await Task.sleep(for: .milliseconds(300))
        }
        let events = try await voicePTTEvents(in: controller.webView)
        XCTAssertEqual(events, ["begin", "commit", "begin", "commit"])
    }

    func testVoiceShortcutSwitchToRemoteDuringProbeNeverDispatchesToRemotePage() async throws {
        _ = NSApplication.shared
        let local = try await voicePTTService()
        let (remote, _) = try destination(identity: "remote-host")
        let manager = WorkspaceWindows()
        manager.update([local, remote])
        let controller = try await openVoicePTTWindow(manager, service: local)
        defer { manager.stopVoiceHUD(); controller.close() }

        // Delay state() inside the JS probe so select(remote) genuinely lands mid-await.
        _ = try await controller.webView.evaluateJavaScript("""
            (() => {
              const orig = window.__amplifierVoicePTT.state;
              window.__amplifierVoicePTT.state = () => {
                const start = Date.now();
                while (Date.now() - start < 150) {}
                return orig();
              };
            })()
            """)

        XCTAssertTrue(manager.triggerVoiceShortcutPress())
        try await Task.sleep(for: .milliseconds(30))
        controller.select(remote)
        try await loadVoicePTTDocument(controller.webView, baseURL: remote.endpoint.url)
        try await Task.sleep(for: .milliseconds(350))
        manager.triggerVoiceShortcutRelease()

        let remoteEvents = try await voicePTTEvents(in: controller.webView)
        XCTAssertEqual(remoteEvents, [String](), "Remote page must never receive begin/commit after mid-probe switch")
    }

    func testVoiceShortcutUnsupportedHostAndSupersededEndCallAreSafe() async throws {
        _ = NSApplication.shared
        let service = try await voicePTTService()
        let manager = WorkspaceWindows()
        manager.update([service])
        let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
        manager.open(service, newWindow: true)
        let controller = try XCTUnwrap(NSApp.windows.filter { !prior.contains(ObjectIdentifier($0)) }
            .compactMap { $0.windowController as? WorkspaceWindow }.first)
        defer { manager.stopVoiceHUD(); controller.close() }

        // 1. Host without window.__amplifierVoicePTT must not click Start or spin for 20s.
        let loaded = expectation(description: "Legacy page loaded")
        let delegate = DocumentLoad(loaded)
        let priorDelegate = controller.webView.navigationDelegate
        controller.webView.navigationDelegate = delegate
        delegate.onlyNavigation = controller.webView.loadHTMLString("""
            <!doctype html>
            <button data-part="composer-primary-action" data-action="call.start" id="startBtn">Start</button>
            <script>
            window.pttEvents = [];
            document.getElementById('startBtn').addEventListener('click', () => { window.pttEvents.push('clicked-legacy'); });
            </script>
            """, baseURL: controller.destination.url)
        await fulfillment(of: [loaded], timeout: 15)
        controller.webView.navigationDelegate = priorDelegate
        if let error = delegate.error { throw error }

        var states: [WorkspaceVoiceHUDState] = []
        manager.onVoiceHUDStateChanged = { states.append($0) }
        XCTAssertTrue(manager.triggerVoiceShortcutPress())
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if case .notice = states.last { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(states.last, .notice("Update Amplifier to use the voice shortcut"))
        let legacyEvents = try await voicePTTEvents(in: controller.webView)
        XCTAssertEqual(legacyEvents, [String]())

        // 1b. Legacy host with state() and call.start button but NO start() must ALSO fail closed
        // instead of falling back to clicking call.start (which would silently start a Spoken call).
        let legacyStateLoaded = expectation(description: "Legacy state-only page loaded")
        let legacyStateDelegate = DocumentLoad(legacyStateLoaded)
        controller.webView.navigationDelegate = legacyStateDelegate
        legacyStateDelegate.onlyNavigation = controller.webView.loadHTMLString("""
            <!doctype html>
            <button data-part="composer-primary-action" data-action="call.start" id="startBtn">Start</button>
            <script>
            window.pttEvents = [];
            document.getElementById('startBtn').addEventListener('click', () => { window.pttEvents.push('clicked-call-start'); });
            window.__amplifierVoicePTT = {
                state: () => ({status: 'idle', micMode: 'open_mic'})
            };
            </script>
            """, baseURL: controller.destination.url)
        await fulfillment(of: [legacyStateLoaded], timeout: 15)
        controller.webView.navigationDelegate = priorDelegate
        if let error = legacyStateDelegate.error { throw error }

        manager.clearVoiceNoticeIfCurrent()
        XCTAssertTrue(manager.triggerVoiceShortcutPress())
        manager.triggerVoiceShortcutRelease()
        let legacyStateDeadline = Date().addingTimeInterval(3)
        while Date() < legacyStateDeadline {
            if case .notice = states.last { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(states.last, .notice("Update Amplifier to use the voice shortcut"))
        let legacyStateEvents = try await voicePTTEvents(in: controller.webView)
        XCTAssertEqual(legacyStateEvents, [String](), "Legacy host without start() must fail closed and never click call.start")

        // 2. Superseded endActiveVoiceCall() must never evaluate end JS or kill a replacement shortcut press.
        try await loadVoicePTTDocument(controller.webView, baseURL: controller.destination.url)
        XCTAssertTrue(manager.triggerVoiceShortcutPress())
        let connDeadline = Date().addingTimeInterval(3)
        while Date() < connDeadline {
            if states.last == .ready(micMode: "push_to_talk", replyMode: "spoken", muted: false, talking: true) { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        manager.triggerVoiceShortcutRelease()
        manager.endActiveVoiceCall()
        XCTAssertTrue(manager.triggerVoiceShortcutPress())
        let secondDeadline = Date().addingTimeInterval(3)
        while Date() < secondDeadline {
            if states.last == .ready(micMode: "push_to_talk", replyMode: "spoken", muted: false, talking: true) { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(states.last, .ready(micMode: "push_to_talk", replyMode: "spoken", muted: false, talking: true))
        manager.triggerVoiceShortcutRelease()
    }

    func testVoiceShortcutStartsSilentOpenMicTogglesEndOnRepeatAndCancelsStarting() async throws {
        _ = NSApplication.shared
        let service = try await voicePTTService()
        let manager = WorkspaceWindows()
        manager.update([service])
        let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
        manager.open(service, newWindow: true)
        let controller = try XCTUnwrap(NSApp.windows.filter { !prior.contains(ObjectIdentifier($0)) }
            .compactMap { $0.windowController as? WorkspaceWindow }.first)
        defer { manager.stopVoiceHUD(); controller.close() }

        let loaded = expectation(description: "Silent voice document loaded")
        let delegate = DocumentLoad(loaded)
        let priorDelegate = controller.webView.navigationDelegate
        controller.webView.navigationDelegate = delegate
        delegate.onlyNavigation = controller.webView.loadHTMLString("""
            <!doctype html>
            <script>
            window.pttEvents = [];
            window.voiceStatus = 'idle';
            window.voiceStarting = false;
            window.voiceReplyMode = 'spoken';
            window.voiceMuted = false;
            window.startResult = 'started';
            window.stayConnecting = false;
            window.stayPreConnect = false;
            window.micHot = false;
            window.pendingStartTimer = null;
            window.__amplifierVoicePTT = {
                state: () => ({
                    status: window.voiceStatus,
                    starting: window.voiceStarting,
                    micMode: 'open_mic',
                    replyMode: window.voiceReplyMode,
                    muted: window.voiceMuted,
                    pttTalking: false
                }),
                start: (opts) => {
                    window.pttEvents.push('start:' + (opts && opts.replyMode ? opts.replyMode : 'none'));
                    if (window.startResult !== 'started') return window.startResult;
                    window.voiceReplyMode = (opts && opts.replyMode) || 'spoken';
                    if (window.stayPreConnect) {
                        window.voiceStatus = 'idle';
                        window.voiceStarting = true;
                        window.pendingStartTimer = setTimeout(() => {
                            if (window.voiceStarting) {
                                window.voiceStarting = false;
                                window.voiceStatus = 'connected';
                                window.micHot = true;
                            }
                        }, 300);
                        return 'started';
                    }
                    window.voiceStarting = false;
                    window.voiceStatus = window.stayConnecting ? 'connecting' : 'connected';
                    window.micHot = (window.voiceStatus === 'connected');
                    return 'started';
                },
                end: () => {
                    window.pttEvents.push('end');
                    if (window.pendingStartTimer) {
                        clearTimeout(window.pendingStartTimer);
                        window.pendingStartTimer = null;
                    }
                    window.voiceStarting = false;
                    window.voiceStatus = 'idle';
                    window.micHot = false;
                },
                toggleMute: () => {
                    window.voiceMuted = !window.voiceMuted;
                    window.pttEvents.push('mute:' + window.voiceMuted);
                },
                setReplyMode: (mode) => {
                    window.voiceReplyMode = mode;
                    window.pttEvents.push('replyMode:' + mode);
                    return true;
                }
            };
            </script>
            """, baseURL: controller.destination.url)
        await fulfillment(of: [loaded], timeout: 15)
        controller.webView.navigationDelegate = priorDelegate
        if let error = delegate.error { throw error }

        var states: [WorkspaceVoiceHUDState] = []
        manager.onVoiceHUDStateChanged = { states.append($0) }

        // 1. Shortcut start invokes start({replyMode: "silent"}) and enters ready in silent open_mic.
        XCTAssertTrue(manager.triggerVoiceShortcutPress())
        manager.triggerVoiceShortcutRelease()
        let readyDeadline = Date().addingTimeInterval(5)
        while Date() < readyDeadline {
            if states.last == .ready(micMode: "open_mic", replyMode: "silent", muted: false, talking: true) { break }
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertEqual(states.last, .ready(micMode: "open_mic", replyMode: "silent", muted: false, talking: true))

        // Pill Mic button still mutes/unmutes without ending the call.
        manager.toggleVoicePillMic()
        XCTAssertEqual(states.last, .ready(micMode: "open_mic", replyMode: "silent", muted: true, talking: false))
        manager.toggleVoicePillMic()
        XCTAssertEqual(states.last, .ready(micMode: "open_mic", replyMode: "silent", muted: false, talking: true))

        // 2. Repeat shortcut press while open_mic pill is ready ends the call.
        XCTAssertTrue(manager.triggerVoiceShortcutPress())
        manager.triggerVoiceShortcutRelease()
        let endDeadline = Date().addingTimeInterval(3)
        while Date() < endDeadline {
            if states.last == .hidden { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(states.last, .hidden)

        // 3. Repeat shortcut press during pre-connect .starting (status == 'idle' && starting == true)
        // calls window.__amplifierVoicePTT.end() and cancels cleanly with zero hot mic left behind.
        _ = try await controller.webView.evaluateJavaScript("window.stayPreConnect = true; window.stayConnecting = false; true;")
        XCTAssertTrue(manager.triggerVoiceShortcutPress())
        manager.triggerVoiceShortcutRelease()
        let preConnectDeadline = Date().addingTimeInterval(3)
        while Date() < preConnectDeadline {
            if states.last == .starting { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(states.last, .starting)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(manager.triggerVoiceShortcutPress())
        manager.triggerVoiceShortcutRelease()
        let preConnectCancelDeadline = Date().addingTimeInterval(3)
        while Date() < preConnectCancelDeadline {
            if states.last == .hidden { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(states.last, .hidden)
        // Wait past the aborted 300ms connect timer to prove zero hot mic was left behind.
        try await Task.sleep(for: .milliseconds(360))
        let micHotAfterPreConnectCancel = try await controller.webView.evaluateJavaScript("window.micHot") as? Bool
        let voiceStatusAfterPreConnectCancel = try await controller.webView.evaluateJavaScript("window.voiceStatus") as? String
        XCTAssertEqual(micHotAfterPreConnectCancel, false, "Cancelled pre-connect startup must leave zero hot mic behind")
        XCTAssertEqual(voiceStatusAfterPreConnectCancel, "idle")

        // 3b. Externally-initiated pre-connect startup (status == 'idle', starting == true while HUD is hidden)
        // is also recognized as 'starting' and cancelled cleanly via window.__amplifierVoicePTT.end().
        _ = try await controller.webView.evaluateJavaScript("window.stayPreConnect = false; window.voiceStatus = 'idle'; window.voiceStarting = true; true;")
        XCTAssertTrue(manager.triggerVoiceShortcutPress())
        manager.triggerVoiceShortcutRelease()
        let externalStartCancelDeadline = Date().addingTimeInterval(3)
        while Date() < externalStartCancelDeadline {
            let starting = try await controller.webView.evaluateJavaScript("window.voiceStarting") as? Bool ?? true
            if !starting { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let externalStartingAfter = try await controller.webView.evaluateJavaScript("window.voiceStarting") as? Bool
        XCTAssertEqual(externalStartingAfter, false)
        XCTAssertEqual(states.last, .hidden)

        // 3c. Repeat shortcut press during 'connecting' .starting cancels startup cleanly instead of sticking.
        _ = try await controller.webView.evaluateJavaScript("window.stayConnecting = true; true;")
        XCTAssertTrue(manager.triggerVoiceShortcutPress())
        manager.triggerVoiceShortcutRelease()
        let startDeadline = Date().addingTimeInterval(3)
        while Date() < startDeadline {
            if states.last == .starting { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(states.last, .starting)
        // Wait briefly for start() to put the page into 'connecting' state.
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertTrue(manager.triggerVoiceShortcutPress())
        manager.triggerVoiceShortcutRelease()
        let cancelDeadline = Date().addingTimeInterval(3)
        while Date() < cancelDeadline {
            if states.last == .hidden { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(states.last, .hidden)

        // 4. Externally-started open-mic call shows pill on first press, then ends on second press.
        _ = try await controller.webView.evaluateJavaScript("window.voiceStatus = 'connected'; window.voiceReplyMode = 'spoken'; true;")
        XCTAssertTrue(manager.triggerVoiceShortcutPress())
        manager.triggerVoiceShortcutRelease()
        let attachDeadline = Date().addingTimeInterval(3)
        while Date() < attachDeadline {
            if states.last == .ready(micMode: "open_mic", replyMode: "spoken", muted: false, talking: true) { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(states.last, .ready(micMode: "open_mic", replyMode: "spoken", muted: false, talking: true))
        XCTAssertTrue(manager.triggerVoiceShortcutPress())
        manager.triggerVoiceShortcutRelease()
        let secondEndDeadline = Date().addingTimeInterval(3)
        while Date() < secondEndDeadline {
            if states.last == .hidden { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(states.last, .hidden)

        // 5. Structured return values from .start({replyMode: "silent"}) surface their notices.
        _ = try await controller.webView.evaluateJavaScript("window.stayConnecting = false; window.startResult = 'not_configured'; true;")
        XCTAssertTrue(manager.triggerVoiceShortcutPress())
        manager.triggerVoiceShortcutRelease()
        let noticeDeadline = Date().addingTimeInterval(3)
        while Date() < noticeDeadline {
            if case .notice = states.last { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(states.last, .notice("Set up Voice in Amplifier Settings first"))

        let events = try await voicePTTEvents(in: controller.webView)
        XCTAssertEqual(events, [
            "start:silent", "mute:true", "mute:false", "end",
            "start:silent", "end",
            "end",
            "start:silent", "end",
            "end",
            "start:silent"
        ])
    }

    func testToggleVoicePillReplyModeFlipsOnExactEligibleLocalWindowOnly() async throws {
        _ = NSApplication.shared
        let local = try await voicePTTService()
        let (remote, _) = try destination(identity: "remote-reply-mode-host")
        let manager = WorkspaceWindows()
        manager.update([local, remote])
        let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
        manager.open(local, newWindow: true)
        let controller = try XCTUnwrap(NSApp.windows.filter { !prior.contains(ObjectIdentifier($0)) }
            .compactMap { $0.windowController as? WorkspaceWindow }.first)
        defer { manager.stopVoiceHUD(); controller.close() }

        func loadReplyModeDoc(
            in view: WKWebView,
            baseURL: URL,
            supportSetReplyMode: Bool = true,
            acceptSpoken: Bool = true
        ) async throws {
            view.stopLoading()
            let loaded = expectation(description: "Reply mode doc loaded")
            let delegate = DocumentLoad(loaded)
            let priorDelegate = view.navigationDelegate
            view.navigationDelegate = delegate
            defer { view.navigationDelegate = priorDelegate }
            let setFn = supportSetReplyMode
                ? """
                  setReplyMode: (mode) => {
                      window.pttEvents.push('replyMode:' + mode);
                      if (mode === 'spoken' && !window.acceptSpoken) return false;
                      window.voiceReplyMode = mode;
                      return true;
                  },
                  """
                : ""
            delegate.onlyNavigation = view.loadHTMLString("""
                <!doctype html><script>
                window.pttEvents = [];
                window.acceptSpoken = \(acceptSpoken ? "true" : "false");
                window.voiceReplyMode = '\(supportSetReplyMode ? "silent" : "spoken")';
                window.__amplifierVoicePTT = {
                    state: () => ({status: 'connected', micMode: 'open_mic', replyMode: window.voiceReplyMode, muted: false, pttTalking: false}),
                    \(setFn)
                    end: () => { window.pttEvents.push('end'); }
                };
                </script>
                """, baseURL: baseURL)
            await fulfillment(of: [loaded], timeout: 15)
            if let error = delegate.error { throw error }
        }

        try await loadReplyModeDoc(in: controller.webView, baseURL: controller.destination.url)

        var states: [WorkspaceVoiceHUDState] = []
        manager.onVoiceHUDStateChanged = { states.append($0) }

        // Attach pill to active silent open_mic call.
        XCTAssertTrue(manager.triggerVoiceShortcutPress())
        manager.triggerVoiceShortcutRelease()
        let readyDeadline = Date().addingTimeInterval(3)
        while Date() < readyDeadline {
            if states.last == .ready(micMode: "open_mic", replyMode: "silent", muted: false, talking: true) { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(states.last, .ready(micMode: "open_mic", replyMode: "silent", muted: false, talking: true))

        // 1. Flip silent -> spoken waits for bridge acknowledgement (never jumps to spoken before JS returns true).
        manager.toggleVoicePillReplyMode()
        XCTAssertEqual(states.last, .ready(micMode: "open_mic", replyMode: "silent", muted: false, talking: true),
                       "Switching to spoken must wait for bridge acknowledgement")
        let spokenDeadline = Date().addingTimeInterval(3)
        while Date() < spokenDeadline {
            if states.last == .ready(micMode: "open_mic", replyMode: "spoken", muted: false, talking: true) { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(states.last, .ready(micMode: "open_mic", replyMode: "spoken", muted: false, talking: true))

        // 2. Flip spoken -> silent updates local HUD immediately (matches immediate Web sink mute).
        manager.toggleVoicePillReplyMode()
        XCTAssertEqual(states.last, .ready(micMode: "open_mic", replyMode: "silent", muted: false, talking: true))
        try await Task.sleep(for: .milliseconds(650))
        XCTAssertEqual(states.last, .ready(micMode: "open_mic", replyMode: "silent", muted: false, talking: true))
        let localEvents = try await voicePTTEvents(in: controller.webView)
        XCTAssertEqual(localEvents, ["replyMode:spoken", "replyMode:silent"])

        // 3. When bridge returns false for setReplyMode('spoken'), HUD stays 'silent' and never flashes 'spoken'.
        try await loadReplyModeDoc(in: controller.webView, baseURL: controller.destination.url, supportSetReplyMode: true, acceptSpoken: false)
        manager.stopVoiceHUD()
        states.removeAll()
        XCTAssertTrue(manager.triggerVoiceShortcutPress())
        manager.triggerVoiceShortcutRelease()
        let rejectAttachDeadline = Date().addingTimeInterval(3)
        while Date() < rejectAttachDeadline {
            if states.last == .ready(micMode: "open_mic", replyMode: "silent", muted: false, talking: true) { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(states.last, .ready(micMode: "open_mic", replyMode: "silent", muted: false, talking: true))
        states.removeAll()
        manager.toggleVoicePillReplyMode()
        try await Task.sleep(for: .milliseconds(650))
        XCTAssertFalse(states.contains(.ready(micMode: "open_mic", replyMode: "spoken", muted: false, talking: true)),
                       "HUD must never show spoken when bridge setReplyMode('spoken') returns false")
        let rejectedEvents = try await voicePTTEvents(in: controller.webView)
        XCTAssertEqual(rejectedEvents, ["replyMode:spoken"])

        // 4. Older host without setReplyMode reverts optimistic silent toggle cleanly.
        try await loadReplyModeDoc(in: controller.webView, baseURL: controller.destination.url, supportSetReplyMode: false)
        manager.stopVoiceHUD()
        XCTAssertTrue(manager.triggerVoiceShortcutPress())
        manager.triggerVoiceShortcutRelease()
        let legacyDeadline = Date().addingTimeInterval(3)
        while Date() < legacyDeadline {
            if states.last == .ready(micMode: "open_mic", replyMode: "spoken", muted: false, talking: true) { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        manager.toggleVoicePillReplyMode()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(states.last, .ready(micMode: "open_mic", replyMode: "spoken", muted: false, talking: true))

        // 5. Switching to a remote host invalidates eligibility so toggleVoicePillReplyMode never touches remote page.
        try await loadReplyModeDoc(in: controller.webView, baseURL: controller.destination.url)
        manager.stopVoiceHUD()
        XCTAssertTrue(manager.triggerVoiceShortcutPress())
        manager.triggerVoiceShortcutRelease()
        let reattachDeadline = Date().addingTimeInterval(3)
        while Date() < reattachDeadline {
            if states.last == .ready(micMode: "open_mic", replyMode: "silent", muted: false, talking: true) { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        controller.select(remote)
        try await loadReplyModeDoc(in: controller.webView, baseURL: remote.endpoint.url)
        manager.toggleVoicePillReplyMode()
        try await Task.sleep(for: .milliseconds(150))
        let remoteEvents = try await voicePTTEvents(in: controller.webView)
        XCTAssertEqual(remoteEvents, [String](), "Remote page must never receive setReplyMode")
    }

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
        XCTAssertEqual(scripts.filter { $0.source.contains("'amplifierView'") }.count, 1)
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
    func testSettingsUsesCurrentWindowDocumentAndActualMountedGroup() async throws {
        _ = NSApplication.shared
        let server = try PresentationServer(); defer { server.stop() }
        let port = try await server.start()
        let service = try RegisteredService(address: "http://127.0.0.1:\(port)", name: "Work")
        let other = try RegisteredService(address: "https://other.example.test", name: "Other")
        let manager = WorkspaceWindows()
        var rendered: [(WorkspaceSettingsSection?, String?, Bool)] = []
        manager.makeLocalSettings = { _ in
            WorkspaceLocalSettings(view: NSView(frame: NSRect(x: 0, y: 0, width: 540, height: 680)),
                present: { rendered.append(($0, $1?.id, $2)) })
        }
        manager.update([service, other])
        let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
        func owned() -> [WorkspaceWindow] {
            NSApp.windows.filter { !prior.contains(ObjectIdentifier($0)) }
                .compactMap { $0.windowController as? WorkspaceWindow }
        }
        defer { owned().forEach { $0.close() } }
        manager.open(service)
        let work = try XCTUnwrap(owned().first), window = try XCTUnwrap(work.window)
        let page = work.webView
        try await launchDocumentLoaded(page); try await installLaunchConsumer(page)
        try await launchEventually(page) { try await page.evaluateJavaScript("amplifierWindow.getState() !== null") as? Bool == true }
        let originalDocument = try await page.evaluateJavaScript("__amplifierWorkspaceLaunch.documentID") as? String
        _ = try await page.evaluateJavaScript("document.querySelector('textarea').value = 'unfinished editor'; window.name = 'kept navigation'")
        work.integrateChrome(regions: [], background: nil)
        manager.openSettings(service, section: .updates)
        try await launchEventually(page) { try await page.evaluateJavaScript("received.length") as? Int == 1 }
        XCTAssertEqual(owned().count, 1); XCTAssertTrue(work.webView === page); XCTAssertTrue(work.window === window)
        work.presentSettings(.group(.updates))
        manager.openSettings(service, section: .privacy)
        try await launchEventually(page) { try await page.evaluateJavaScript("received.length") as? Int == 2 }
        // Native intent cannot advance the accessory while the shared editor
        // rejects navigation and still reports Updates as the actual group.
        XCTAssertEqual(work.settingsPresentation, .group(.updates))
        work.presentSettings(.group(.updates))
        XCTAssertEqual(rendered.count, 1)
        let draft = try await page.evaluateJavaScript("document.querySelector('textarea').value") as? String
        let document = try await page.evaluateJavaScript("__amplifierWorkspaceLaunch.documentID") as? String
        XCTAssertEqual(draft, "unfinished editor"); XCTAssertEqual(document, originalDocument)
        work.presentSettings(.group(.privacy)); XCTAssertEqual(rendered.last?.0, .privacy)
        XCTAssertEqual(rendered.last?.1, service.id); XCTAssertEqual(rendered.last?.2, false)
        work.presentSettings(.index); XCTAssertEqual(work.settingsPresentation, .index)
        XCTAssertFalse(work.nativeSettingsVisible, "Compact web index gains no second native chooser")
        work.presentSettings(.hidden); XCTAssertEqual(work.settingsPresentation, .hidden)
        work.presentSettings(.group(.updates))
        work.select(other)
        XCTAssertEqual(work.settingsPresentation, .hidden)
        XCTAssertFalse(work.nativeSettingsVisible); XCTAssertEqual(work.destination.serviceID, other.id)
        work.select(service)
        XCTAssertTrue(work.webView === page)
        let retained = try await page.evaluateJavaScript("document.querySelector('textarea').value") as? String
        XCTAssertEqual(retained, "unfinished editor")
        var paused = service; paused.paused = true
        manager.update([paused, other]); manager.openSettings(paused, section: .updates)
        XCTAssertEqual(owned().count, 1); XCTAssertTrue(work.nativeSettingsVisible)
        XCTAssertEqual(rendered.last?.2, true)
    }
    func testNoHostSettingsUsesNativeWindowThenAdoptsSameWindowForExplicitComputer() throws {
        _ = NSApplication.shared
        let manager = WorkspaceWindows()
        var constructions = 0, renders: [WorkspaceSettingsSection?] = []
        manager.makeLocalSettings = { window in
            constructions += 1
            let view = NSView(frame: NSRect(x: 0, y: 0, width: 540, height: 680))
            return WorkspaceLocalSettings(view: view,
                present: { group, _, nativeOnly in
                    XCTAssertTrue(nativeOnly); XCTAssertTrue(window.isVisible); XCTAssertFalse(view.isHidden)
                    renders.append(group)
                })
        }
        manager.openSettings(section: .updates)
        let window = try XCTUnwrap(manager.settingsWindow)
        XCTAssertFalse(window.windowController is WorkspaceWindow)
        XCTAssertFalse(window.contentView?.subviews.contains { $0 is WKWebView } ?? true)
        XCTAssertEqual(constructions, 1); XCTAssertEqual(renders.last!, .updates)
        manager.openSettings(section: .privacy)
        XCTAssertTrue(manager.settingsWindow === window); XCTAssertEqual(constructions, 1)
        let service = try RegisteredService(address: "https://other.example.test", name: "Other")
        manager.update([service]); manager.openSettings(service, section: .updates, hostAvailable: false)
        XCTAssertTrue(manager.settingsWindow === window)
        XCTAssertFalse(window.windowController is WorkspaceWindow, "Known stopped host does not create a WebView")
        manager.open(service)
        let workspace = try XCTUnwrap(window.windowController as? WorkspaceWindow)
        defer { workspace.close() }
        XCTAssertTrue(workspace.window === window); XCTAssertEqual(workspace.destination.serviceID, service.id)
    }
    func testSharedSettingsUsesWholeWindowAndRetainsHostDocumentOffline() throws {
        _ = NSApplication.shared
        let (service, target) = try destination()
        var renders = 0
        let sharedView = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 680))
        let controller = WorkspaceWindow(destination: target, makeLocalSettings: { _ in
            WorkspaceLocalSettings(view: sharedView, present: { _, _, nativeOnly in
                if nativeOnly {
                    XCTAssertFalse(sharedView.isHidden, "The local page is visible before its current state is published")
                    XCTAssertTrue(sharedView.window?.isVisible == true)
                }
                renders += 1
            })
        })
        controller.update([service]); controller.show(); defer { controller.close() }
        let window = try XCTUnwrap(controller.window), content = try XCTUnwrap(window.contentView)
        let host = controller.webView
        for size in [NSSize(width: 1200, height: 800), NSSize(width: 620, height: 440)] {
            window.setContentSize(size); controller.presentSettings(.group(.appearance))
            content.layoutSubtreeIfNeeded()
            XCTAssertFalse(host.isHidden); XCTAssertTrue(sharedView.isHidden)
            XCTAssertEqual(host.bounds.width, content.bounds.width, accuracy: 0.01,
                "Online Settings never loses space to a native side panel")
        }
        XCTAssertEqual(renders, 1, "Resizing does not repeat native observations")
        for size in [NSSize(width: 1200, height: 800), NSSize(width: 620, height: 440)] {
            window.setContentSize(size); controller.integrateChrome(regions: [], background: nil)
            controller.showNativeSettings(.updates); content.layoutSubtreeIfNeeded()
            XCTAssertTrue(host.isHidden); XCTAssertFalse(sharedView.isHidden)
            XCTAssertFalse(controller.chromeIntegrated)
            XCTAssertEqual(sharedView.frame, content.bounds)
            controller.refresh()
            XCTAssertTrue(host.isHidden, "A status update cannot uncover a retained host document")
            controller.presentSettings(.group(.appearance)); content.layoutSubtreeIfNeeded()
            XCTAssertFalse(host.isHidden); XCTAssertTrue(sharedView.isHidden)
            XCTAssertTrue(controller.webView === host)
        }
        controller.clearSettingsPresentation(); XCTAssertEqual(controller.settingsPresentation, .hidden)
        controller.showNativeSettings(.updates); controller.close(); XCTAssertFalse(controller.nativeSettingsVisible)
    }
    func testSettingsBridgeBindsCurrentMainFrameAndMountedGroup() async throws {
        _ = NSApplication.shared
        let server = try PresentationServer(); defer { server.stop() }
        let port = try await server.start()
        let service = try RegisteredService(address: "http://127.0.0.1:\(port)", name: "Synthetic")
        var actions: [String] = []
        let controller = WorkspaceWindow(destination: try WorkspaceDestination(service: service), makeLocalSettings: { _ in
            WorkspaceLocalSettings(view: NSView(), present: { _, _, _ in },
                read: { current in ["version": 1, "revision": 3, "name": current?.displayName ?? ""] },
                perform: { action, _ in actions.append(action); return ["version": 1, "revision": 3] })
        })
        controller.update([service]); controller.show(); defer { controller.close() }
        let page = controller.webView; page.load(URLRequest(url: URL(string: service.address)!))
        try await launchDocumentLoaded(page)
        let initial = try await launchJavaScript(page, "return (await amplifierSettings.read()).name === 'Synthetic'", arguments: [:])
        XCTAssertEqual(initial, true)
        let hidden = try await launchJavaScript(page, "try { await amplifierSettings.perform('service-stop',{revision:3}); return false } catch { return true }", arguments: [:])
        XCTAssertEqual(hidden, true); XCTAssertTrue(actions.isEmpty)
        controller.presentSettings(.group(.general))
        _ = try await launchJavaScript(page, "await amplifierSettings.perform('preference',{revision:3,key:'tempoEnabled',value:true}); return true", arguments: [:])
        XCTAssertEqual(actions, ["preference"])
        let arbitrary = try await launchJavaScript(page, "try { await amplifierSettings.perform('service-stop',{revision:3,path:'/tmp/other'}); return false } catch { return true }", arguments: [:])
        XCTAssertEqual(arbitrary, true); XCTAssertEqual(actions, ["preference"])
        let initialDocument = try await page.evaluateJavaScript("window.__amplifierSettingsDocument") as? String
        let oldDocument = try XCTUnwrap(initialDocument)
        page.reload()
        try await launchEventually(page) {
            let current = try await page.evaluateJavaScript("window.__amplifierSettingsDocument") as? String
            return current != nil && current != oldDocument
        }
        controller.presentSettings(.group(.general))
        let oldRefused = try await launchJavaScript(page, "try { await window.webkit.messageHandlers.amplifierSettings.postMessage({operation:'perform',action:'service-stop',args:{revision:3},documentID:oldDocument}); return false } catch { return true }",
            arguments: ["oldDocument": oldDocument])
        XCTAssertEqual(oldRefused, true); XCTAssertEqual(actions, ["preference"])
        _ = try await page.evaluateJavaScript("""
        const frame = document.createElement('iframe');
        frame.srcdoc = `<script>window.webkit.messageHandlers.amplifierSettings.postMessage({operation:'perform',action:'service-stop',args:{revision:3}}).then(()=>parent.frameRefused=false,()=>parent.frameRefused=true)</script>`;
        document.body.appendChild(frame);
        true;
        """)
        try await launchEventually(page) { try await page.evaluateJavaScript("window.frameRefused === true") as? Bool == true }
        XCTAssertEqual(actions, ["preference"])
        controller.showNativeSettings(.general)
        let offline = try await launchJavaScript(page, "try { await amplifierSettings.read(); return false } catch { return true }", arguments: [:])
        XCTAssertEqual(offline, true, "A hidden retained page has no native action authority")
        controller.update([])
        let retired = try await launchJavaScript(page, "try { await amplifierSettings.read(); return false } catch { return true }", arguments: [:])
        XCTAssertEqual(retired, true); XCTAssertEqual(actions, ["preference"])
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
    func testChatLinksReuseTheFrontmostMatchingWorkDocumentAndRestoreItsWindow() async throws {
        let app = NSApplication.shared, priorPolicy = NSApp.activationPolicy()
        app.setActivationPolicy(.regular); app.finishLaunching()
        defer { app.setActivationPolicy(priorPolicy) }
        let server = try PresentationServer(); defer { server.stop() }
        let port = try await server.start()
        let service = try RegisteredService(address: "http://127.0.0.1:\(port)", name: "Synthetic")
        let manager = WorkspaceWindows(); manager.update([service])
        let prior = Set(app.windows.map(ObjectIdentifier.init))
        func owned() -> [WorkspaceWindow] {
            app.windows.filter { !prior.contains(ObjectIdentifier($0)) }
                .compactMap { $0.windowController as? WorkspaceWindow }
        }
        defer { owned().forEach { $0.close() } }
        manager.open(service)
        let first = try XCTUnwrap(owned().first), page = first.webView
        try await launchDocumentLoaded(page)
        let document = try await page.evaluateJavaScript("window.__amplifierWorkspaceLaunch.documentID") as? String
        _ = try await page.evaluateJavaScript("document.querySelector('textarea').value = 'unsent draft'; window.name = 'same document'")
        try await installLaunchConsumer(page)
        manager.open(service, chat: "first chat")
        try await launches(page, count: 1)
        manager.open(service, chat: "second chat")
        try await launches(page, count: 2)
        XCTAssertEqual(owned().count, 1)
        XCTAssertTrue(first.webView === page)
        let currentDocument = try await page.evaluateJavaScript("window.__amplifierWorkspaceLaunch.documentID") as? String
        let draft = try await page.evaluateJavaScript("document.querySelector('textarea').value") as? String
        let name = try await page.evaluateJavaScript("window.name") as? String
        let ids = try await page.evaluateJavaScript("received.map(value => new URL(value).searchParams.get('chat'))") as? [String]
        XCTAssertEqual(currentDocument, document); XCTAssertEqual(draft, "unsent draft")
        XCTAssertEqual(name, "same document"); XCTAssertEqual(ids, ["first chat", "second chat"])

        manager.open(service, newWindow: true)
        let second = try XCTUnwrap(owned().first { $0 !== first })
        try await launchDocumentLoaded(second.webView); try await installLaunchConsumer(second.webView)
        first.show()
        manager.open(service, chat: "frontmost")
        try await launches(page, count: 3)
        let otherCount = try await second.webView.evaluateJavaScript("received.length") as? Int
        XCTAssertEqual(otherCount, 0, "Creation order must not override the frontmost matching window")
        XCTAssertEqual(owned().count, 2, "Explicit New Window remains independent")
        second.close()
        first.window?.miniaturize(nil)
        manager.open(service, chat: "restore")
        try await launches(page, count: 4)
        XCTAssertFalse(first.window?.isMiniaturized ?? true)
        XCTAssertTrue(first.webView === page)
    }
    func testChatLinksDoNotRetargetCachedOtherComputerOrResetDocuments() async throws {
        _ = NSApplication.shared
        let server = try PresentationServer(); defer { server.stop() }
        let port = try await server.start()
        let local = try ManagedLocalInstallation(root: "/example/installed", home: "/example/data",
                                                origin: "http://127.0.0.1:\(port)")
        var registry = ServiceRegistry(); let service = try registry.adoptInstalled(local)
        let other = try RegisteredService(address: "https://other.example.test", name: "Other")
        let manager = WorkspaceWindows(); manager.update([service, other])
        let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
        func owned() -> [WorkspaceWindow] {
            NSApp.windows.filter { !prior.contains(ObjectIdentifier($0)) }
                .compactMap { $0.windowController as? WorkspaceWindow }
        }
        defer { owned().forEach { $0.close() } }
        manager.openReset(service)
        let reset = try XCTUnwrap(owned().first)
        try await launchDocumentLoaded(reset.webView)
        _ = try await reset.webView.evaluateJavaScript("history.replaceState(null, '', '/'); window.name = 'reset stayed'")
        manager.open(service, chat: "cold")
        let work = try XCTUnwrap(owned().first { $0.purpose == .work })
        try await launchDocumentLoaded(work.webView)
        let cold = try await work.webView.evaluateJavaScript("new URL(location.href).searchParams.get('chat')") as? String
        XCTAssertEqual(cold, "cold", "A new page keeps the ordinary startup URL")
        let coldURL = try XCTUnwrap(work.webView.url).absoluteString
        try await installLaunchConsumer(work.webView)
        let coldCount = try await work.webView.evaluateJavaScript("received.length") as? Int
        XCTAssertEqual(coldCount, 0, "The cold receipt must not become a second navigation")
        let coldReceipt = try await work.webView.evaluateJavaScript("initialLaunch") as? String
        XCTAssertEqual(coldReceipt, coldURL, "The cold receipt uses WebKit's normalized startup URL")
        work.select(other)
        manager.open(service, chat: "new work")
        XCTAssertEqual(owned().count, 3, "An inactive cached page is not a window displaying this computer")
        XCTAssertEqual(work.destination.serviceID, other.id)
        XCTAssertEqual(reset.purpose, .reset)
        let resetName = try await reset.webView.evaluateJavaScript("window.name") as? String
        XCTAssertEqual(resetName, "reset stayed")
    }
    func testChatLaunchBeforeConsumerKeepsOnlyLatestAndCancelsOnSwitchCloseAndRetirement() async throws {
        _ = NSApplication.shared
        let server = try PresentationServer(); defer { server.stop() }
        let port = try await server.start()
        var service = try RegisteredService(address: "http://127.0.0.1:\(port)")
        service.hostIdentity = "original-host"
        let other = try RegisteredService(address: "https://other.example.test")
        let target = try WorkspaceDestination(service: service)
        for boundary in ["latest", "switch", "close", "identity", "navigation"] {
            let controller = WorkspaceWindow(destination: target)
            controller.update([service, other]); controller.show()
            defer { controller.close() }
            let page = controller.webView
            page.load(URLRequest(url: target.url)); try await launchDocumentLoaded(page)
            let before = try await page.evaluateJavaScript("window.__amplifierWorkspaceLaunch.documentID") as? String
            controller.openChat(target.chat("old")); controller.openChat(target.chat("latest"))
            switch boundary {
            case "switch": controller.select(other)
            case "close": controller.close()
            case "identity":
                var changed = service; changed.hostIdentity = "replacement-host"
                controller.update([changed, other])
            case "navigation":
                page.load(URLRequest(url: target.url.appendingPathComponent("next")))
                try await launchEventually(page) {
                    let now = try await page.evaluateJavaScript("window.__amplifierWorkspaceLaunch?.documentID") as? String
                    return now != nil && now != before
                }
            default: break
            }
            try await installLaunchConsumer(page)
            if boundary == "latest" {
                try await launches(page, count: 1)
                let ids = try await page.evaluateJavaScript("received.map(value => new URL(value).searchParams.get('chat'))") as? [String]
                XCTAssertEqual(ids, ["latest"])
            } else {
                let ids = try await page.evaluateJavaScript("received") as? [String]
                XCTAssertEqual(ids, [], "\(boundary) must discard undelivered native navigation")
            }
        }
    }
    func testChatLinkWaitsThroughSignInUntilTheWorkspaceConsumerAcceptsIt() async throws {
        _ = NSApplication.shared
        let server = try PresentationServer(); defer { server.stop() }
        let port = try await server.start()
        let service = try RegisteredService(address: "http://127.0.0.1:\(port)")
        let target = try WorkspaceDestination(service: service)
        let controller = WorkspaceWindow(destination: target); controller.update([service]); controller.show()
        defer { controller.close() }
        let page = controller.webView
        page.load(URLRequest(url: target.url.appendingPathComponent("login")))
        try await launchDocumentLoaded(page)
        let loginDocument = try await page.evaluateJavaScript("__amplifierWorkspaceLaunch.documentID") as? String
        try await installLaunchConsumer(page)
        controller.openChat(target.chat("older")); controller.openChat(target.chat("after sign in"))
        let loginCalls = try await page.evaluateJavaScript("received") as? [String]
        XCTAssertEqual(loginCalls, [], "The login document is not the workspace consumer")
        page.load(URLRequest(url: target.url))
        try await launchEventually(page) {
            let value = try await page.evaluateJavaScript("__amplifierWorkspaceLaunch.documentID") as? String
            return value != nil && value != loginDocument && page.url?.path != "/login"
        }
        try await installLaunchConsumer(page)
        try await launches(page, count: 1)
        let ids = try await page.evaluateJavaScript("received.map(value => new URL(value).searchParams.get('chat'))") as? [String]
        XCTAssertEqual(ids, ["after sign in"])
        let status = (page.navigationDelegate as? WorkspacePage)?.status
        XCTAssertEqual(status, "")
    }
    func testLaunchAdapterDelegatesExistingEngineQueueAndRejectsForeignOrStaleTargets() async throws {
        _ = NSApplication.shared
        let server = try PresentationServer(); defer { server.stop() }
        let port = try await server.start(), origin = try Endpoint("http://127.0.0.1:\(port)").url
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.addUserScript(WKUserScript(source: """
        window.engineQueue = {registrations: 0, marker: 'engine-owned',
          setConsumer(callback) { if (this !== engineQueue) throw Error('Wrong queue receiver');
            this.registrations++; this.consumer = callback; return 'engine-result'; }};
        Object.defineProperty(window, 'launchQueue', {value: engineQueue});
        """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        config.userContentController.addUserScript(WorkspaceLaunch.script(origin: origin))
        let page = WKWebView(frame: .zero, configuration: config)
        let loaded = expectation(description: "Engine queue document loaded"), delegate = DocumentLoad(loaded)
        let initialURL = origin.absoluteString + "/?chat=initial"
        page.navigationDelegate = delegate; page.load(URLRequest(url: try XCTUnwrap(URL(string: initialURL))))
        await fulfillment(of: [loaded], timeout: 10)
        if let error = delegate.error { throw error }
        let result = try await page.evaluateJavaScript("window.received = []; launchQueue.setConsumer(params => received.push(params.targetURL))") as? String
        XCTAssertEqual(result, "engine-result")
        let preserved = try await page.evaluateJavaScript("launchQueue === engineQueue && engineQueue.registrations === 1 && engineQueue.marker === 'engine-owned'") as? Bool
        XCTAssertEqual(preserved, true)
        let accepted = try await launchJavaScript(page, "return await __amplifierWorkspaceLaunch.offer(__amplifierWorkspaceLaunch.documentID, 1, targetURL)",
            arguments: ["targetURL": origin.absoluteString + "/?chat=native-delivery"])
        XCTAssertEqual(accepted, true)
        // The engine's delayed first startup receipt cannot retarget a newer
        // native link. Later engine deliveries, including this URL, are real.
        _ = try await launchJavaScript(page, "engineQueue.consumer({targetURL: initialURL}); engineQueue.consumer({targetURL: 'engine-delivery'}); engineQueue.consumer({targetURL: initialURL})",
            arguments: ["initialURL": initialURL])
        for url in ["https://foreign.example/?chat=bad", origin.absoluteString + "/other?chat=bad",
                    origin.absoluteString + "/?chat=bad&action=send", origin.absoluteString + "/?chat=%00",
                    origin.absoluteString + "/?settings=reset", origin.absoluteString + "/?settings=unknown",
                    origin.absoluteString + "/?chat=bad&settings=updates", origin.absoluteString + "/?settings=updates&settings=privacy"] {
            let refused = try await launchJavaScript(page, "return await __amplifierWorkspaceLaunch.offer(__amplifierWorkspaceLaunch.documentID, 2, targetURL)",
                arguments: ["targetURL": url])
            XCTAssertEqual(refused, false)
        }
        let stale = try await launchJavaScript(page, "return await __amplifierWorkspaceLaunch.offer('old-document', 2, targetURL)",
            arguments: ["targetURL": origin.absoluteString + "/?chat=bad"])
        XCTAssertEqual(stale, false)
        var expected = [initialURL, origin.absoluteString + "/?chat=native-delivery", "engine-delivery", initialURL]
        let settings: [WorkspaceSettingsSection?] = [nil] + WorkspaceSettingsSection.allCases.map(Optional.some)
        for (index, section) in settings.enumerated() {
            let target = origin.absoluteString + "/?settings=" + (section?.rawValue ?? "")
            let accepted = try await launchJavaScript(page,
                "return await __amplifierWorkspaceLaunch.offer(__amplifierWorkspaceLaunch.documentID, revision, targetURL)",
                arguments: ["revision": index + 2, "targetURL": target])
            XCTAssertEqual(accepted, true); expected.append(target)
        }
        let received = try await page.evaluateJavaScript("received") as? [String]
        XCTAssertEqual(received, expected)
        let frame = try await page.evaluateJavaScript("document.querySelector('iframe').contentWindow.launchQueue === undefined") as? Bool
        XCTAssertEqual(frame, true, "Subframes receive no native URL adapter")
    }
    private func launchJavaScript(_ page: WKWebView, _ script: String,
                                  arguments: [String: Any]) async throws -> Bool? {
        try await withCheckedThrowingContinuation { continuation in
            page.callAsyncJavaScript(script, arguments: arguments, in: nil, in: .page) { result in
                continuation.resume(with: result.map { $0 as? Bool })
            }
        }
    }
    private func launchDocumentLoaded(_ page: WKWebView) async throws {
        try await launchEventually(page) {
            try await page.evaluateJavaScript("document.readyState === 'complete' && !!window.__amplifierWorkspaceLaunch && !!document.querySelector('textarea')") as? Bool == true
        }
    }
    private func installLaunchConsumer(_ page: WKWebView) async throws {
        _ = try await page.evaluateJavaScript("window.received = []; let startup = true; launchQueue.setConsumer(value => { if (startup) { startup = false; window.initialLaunch = value.targetURL; return; } received.push(value.targetURL); history.replaceState(history.state, '', '/'); })")
    }
    private func launches(_ page: WKWebView, count: Int) async throws {
        try await launchEventually(page) { try await page.evaluateJavaScript("received.length") as? Int == count }
    }
    private func launchEventually(_ page: WKWebView, _ condition: () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if (try? await condition()) == true { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("The native URL delivery condition did not settle")
        throw NSError(domain: "WorkspaceLaunchTests", code: 1)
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

    func testDefaultProfileInventoryDoesNotCreateNamedProfiles() async {
        _ = NSApplication.shared
        let inventory = WorkspaceWindows()
        let before = Set(await inventory.fetchProfileIdentifiers())
        let after = Set(await inventory.fetchProfileIdentifiers())
        XCTAssertEqual(after, before, "Repeated inventory must preserve the exact named profile set")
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

    func testWebInspectorToggleIsOffByDefaultAndUpdatesOpenAndNewPages() throws {
        _ = NSApplication.shared
        let first = try RegisteredService(address: "https://first.example.test", name: "First")
        let second = try RegisteredService(address: "https://second.example.test", name: "Second")
        let manager = WorkspaceWindows()
        manager.update([first, second])
        let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
        func owned() -> [WorkspaceWindow] {
            NSApp.windows.filter { !prior.contains(ObjectIdentifier($0)) }
                .compactMap { $0.windowController as? WorkspaceWindow }
        }
        defer { owned().forEach { $0.close() } }

        XCTAssertFalse(manager.webInspectorEnabled)
        manager.open(first)
        let firstWindow = try XCTUnwrap(owned().first)
        XCTAssertFalse(firstWindow.webView.isInspectable, "WKWebView must not be inspectable by default")

        // Enabling live updates existing windows, retained pages created on computer switch, and new windows.
        let initialWebView = firstWindow.webView
        manager.setWebInspectorEnabled(true)
        XCTAssertTrue(manager.webInspectorEnabled)
        XCTAssertTrue(initialWebView.isInspectable)

        firstWindow.select(second)
        let switchedWebView = firstWindow.webView
        XCTAssertFalse(switchedWebView === initialWebView, "Switching computers must present a distinct page")
        XCTAssertEqual(firstWindow.retainedPages.count, 2)
        XCTAssertTrue(switchedWebView.isInspectable)

        manager.open(first, newWindow: true)
        let secondWindow = try XCTUnwrap(owned().first { $0 !== firstWindow })
        XCTAssertTrue(secondWindow.webView.isInspectable)

        // Disabling live turns off inspection across all open windows and their retained pages.
        manager.setWebInspectorEnabled(false)
        XCTAssertFalse(manager.webInspectorEnabled)
        XCTAssertFalse(initialWebView.isInspectable)
        XCTAssertFalse(switchedWebView.isInspectable)
        for window in owned() {
            for page in window.retainedPages {
                XCTAssertFalse(page.webView.isInspectable)
            }
        }
    }
}

@MainActor private final class DocumentLoad: NSObject, WKNavigationDelegate {
    let finished: XCTestExpectation
    var error: Error?
    var onlyNavigation: WKNavigation?
    init(_ finished: XCTestExpectation) { self.finished = finished }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard onlyNavigation == nil || onlyNavigation === navigation else { return }
        finished.fulfill()
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard onlyNavigation == nil || onlyNavigation === navigation else { return }
        if (error as NSError).code == NSURLErrorCancelled { return }
        self.error = error; finished.fulfill()
    }
}

@MainActor private final class VoicePTTCancelRecorder: NSObject, WKScriptMessageHandler {
    let cancelled: XCTestExpectation
    init(_ cancelled: XCTestExpectation) { self.cancelled = cancelled }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.body as? String == "cancel" { cancelled.fulfill() }
    }
}

@MainActor private final class VoicePTTProbeRecorder: NSObject, WKScriptMessageHandler {
    let onProbe: () -> Void
    init(_ onProbe: @escaping () -> Void) { self.onProbe = onProbe }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.body as? String == "probe" { onProbe() }
    }
}
#endif
