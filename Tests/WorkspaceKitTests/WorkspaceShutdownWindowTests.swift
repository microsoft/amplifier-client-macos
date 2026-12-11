#if os(macOS)
import AppKit
import CoreFoundation
import XCTest
@testable import WorkspaceKit

@MainActor final class WorkspaceShutdownWindowTests: XCTestCase {
    private enum SyntheticFailure: Error { case stopUnconfirmed, observationTimedOut, draftNotSaved }
    private final class StopCalls: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func record() { lock.lock(); defer { lock.unlock() }; value += 1 }
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    }
    private final class DraftView: NSView {
        var text = "Keep this unsent draft"
        override var acceptsFirstResponder: Bool { true }
        override func keyDown(with event: NSEvent) { text += event.characters ?? "" }
    }

    private func backgroundWindow(title: String) -> (NSWindow, DraftView) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 200),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = title; window.isReleasedWhenClosed = false
        let draft = DraftView(frame: window.contentView!.bounds)
        window.contentView = draft; window.makeKeyAndOrderFront(nil); window.makeFirstResponder(draft)
        return (window, draft)
    }

    /// Exercise the real modal run loop while a synthetic service has not yet
    /// returned. This never calls a host, changes a service or reads user state.
    private func delayedStop(failing: Bool = false,
        observe: @escaping @MainActor @Sendable () -> Void
    ) -> @Sendable () throws -> Void {
        {
            XCTAssertFalse(Thread.isMainThread)
            let observed = DispatchSemaphore(value: 0)
            RunLoop.main.perform(inModes: [.modalPanel]) {
                MainActor.assumeIsolated {
                    observe()
                    // Allow queued native keyboard events to pass through
                    // AppKit before the synthetic installed owner completes.
                    let timer = Timer(timeInterval: 0.05, repeats: false) { _ in observed.signal() }
                    RunLoop.main.add(timer, forMode: .modalPanel)
                }
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
            guard observed.wait(timeout: .now() + 3) == .success else { throw SyntheticFailure.observationTimedOut }
            if failing { throw SyntheticFailure.stopUnconfirmed }
        }
    }

    private func answerQuitFailure(_ response: NSApplication.ModalResponse,
        preserveDraft: () throws -> Void,
        observe: @escaping @MainActor (NSWindow) -> Void = { _ in }
    ) throws -> Bool {
        _ = NSApplication.shared
        let timer = Timer(timeInterval: 0.01, repeats: false) { _ in
            MainActor.assumeIsolated {
                guard let window = NSApp.modalWindow else {
                    XCTFail("Expected the actual quit-failure alert"); NSApp.abortModal(); return
                }
                observe(window)
                NSApp.stopModal(withCode: response)
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        return try WorkspaceShutdownWindow.confirmQuitAfterFailure(SyntheticFailure.stopUnconfirmed,
            preserveDraft: preserveDraft)
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    func testUnconfirmedServiceOffersExplicitAppOnlyExitAndKeepsOpenByDefault() throws {
        var saves = 0
        for response in [NSApplication.ModalResponse.alertFirstButtonReturn, .abort, .cancel] {
            let quit = try answerQuitFailure(response, preserveDraft: { saves += 1 }) { window in
                let views = self.descendants(of: window.contentView!)
                let buttons = views.compactMap { $0 as? NSButton }
                XCTAssertEqual(Set(buttons.map(\.title)), ["Keep Amplifier Open", "Quit Anyway"])
                let keep = buttons.first { $0.title == "Keep Amplifier Open" }
                XCTAssertTrue(window.defaultButtonCell === keep?.cell)
                let text = views.compactMap { ($0 as? NSTextField)?.stringValue }.joined(separator: "\n")
                XCTAssertTrue(text.contains("Work on this Mac may still be running."))
                XCTAssertTrue(text.contains("without trying to stop it again"))
            }
            XCTAssertFalse(quit)
        }
        XCTAssertEqual(saves, 0)
    }

    func testQuitAnywayRequiresOneSuccessfulFinalDraftSave() throws {
        var saves = 0
        XCTAssertTrue(try answerQuitFailure(.alertSecondButtonReturn, preserveDraft: { saves += 1 }))
        XCTAssertEqual(saves, 1)
        XCTAssertThrowsError(try answerQuitFailure(.alertSecondButtonReturn, preserveDraft: {
            saves += 1; throw SyntheticFailure.draftNotSaved
        })) { error in
            guard case SyntheticFailure.draftNotSaved = error else {
                XCTFail("Expected draft-save refusal, received \(error)"); return
            }
        }
        XCTAssertEqual(saves, 2)
    }

    func testDelayedStopsShowOneModalAndDisableAllVisibleWindowsWithoutReplacingDrafts() throws {
        _ = NSApplication.shared
        let (workspace, draft) = backgroundWindow(title: "Workspace")
        let (settings, settingsContent) = backgroundWindow(title: "Settings")
        defer { workspace.close(); settings.close() }
        workspace.setAccessibilityEnabled(true); settings.setAccessibilityEnabled(true)
        XCTAssertTrue(workspace.isAccessibilityEnabled())
        XCTAssertTrue(settings.isAccessibilityEnabled())
        settingsContent.alphaValue = 0.8
        let progress = WorkspaceShutdownWindow(); defer { progress.finish() }
        progress.show()
        let window = try XCTUnwrap(progress.window)
        XCTAssertTrue(window.isVisible, "Feedback precedes the installed stop")
        XCTAssertFalse(window.styleMask.contains(.closable))
        XCTAssertFalse(window.styleMask.contains(.miniaturizable))
        XCTAssertTrue(window.isAccessibilityModal())
        let content = try XCTUnwrap(window.contentView?.subviews.first as? NSStackView)
        let labels = try XCTUnwrap(content.views.compactMap { $0 as? NSStackView }.first)
        XCTAssertEqual((labels.views.first as? NSTextField)?.stringValue, "Shutting down…")
        XCTAssertTrue(try XCTUnwrap(content.views.compactMap { $0 as? NSProgressIndicator }.first).isIndeterminate)

        // More than one managed installation retains the same progress window.
        for _ in 0..<2 {
            try progress.waitForStop(delayedStop {
                XCTAssertTrue(NSApp.modalWindow === window)
                XCTAssertFalse(workspace.isAccessibilityEnabled())
                XCTAssertFalse(settings.isAccessibilityEnabled())
                XCTAssertEqual(draft.alphaValue, 0.45, accuracy: 0.001)
                XCTAssertEqual(settingsContent.alphaValue, 0.36, accuracy: 0.001)
                XCTAssertTrue(workspace.contentView === draft)
                XCTAssertTrue(workspace.firstResponder === draft)
                let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                    timestamp: 0, windowNumber: workspace.windowNumber, context: nil,
                    characters: "x", charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7)!
                NSApp.postEvent(key, atStart: false)
            })
            XCTAssertTrue(progress.window === window)
            XCTAssertEqual(draft.text, "Keep this unsent draft", "App-modal keyboard input must not edit the background workspace")
        }
        progress.finish()
        XCTAssertNil(NSApp.modalWindow)
        XCTAssertFalse(window.isVisible)
        XCTAssertTrue(workspace.isAccessibilityEnabled())
        XCTAssertTrue(settings.isAccessibilityEnabled())
        XCTAssertEqual(draft.alphaValue, 1)
        XCTAssertEqual(settingsContent.alphaValue, 0.8)
        XCTAssertTrue(workspace.contentView === draft)
        XCTAssertTrue(workspace.firstResponder === draft)
    }

    func testUnconfirmedStopRestoresPresentationAndInterruptedModalNeverRepeatsOperation() throws {
        _ = NSApplication.shared
        let (workspace, draft) = backgroundWindow(title: "Workspace")
        defer { workspace.close() }
        workspace.setAccessibilityEnabled(false) // Preserve an already disabled window too.
        draft.alphaValue = 0.7
        let progress = WorkspaceShutdownWindow(); defer { progress.finish() }
        progress.show()
        let calls = StopCalls()
        let stop = delayedStop(failing: true) {
            XCTAssertTrue(NSApp.modalWindow === progress.window)
            XCTAssertTrue(progress.window?.isVisible == true)
            // Interrupt presentation before the original worker returns. The
            // modal loop must resume waiting without invoking that worker again.
            NSApp.stopModal()
        }
        XCTAssertThrowsError(try progress.waitForStop { calls.record(); try stop() }) { error in
            guard case SyntheticFailure.stopUnconfirmed = error else {
                XCTFail("Expected the original stop failure, received \(error)"); return
            }
            // This is the same ordering used by the app's failure handler.
            progress.finish()
            XCTAssertNil(NSApp.modalWindow)
            XCTAssertFalse(progress.window?.isVisible == true)
            XCTAssertFalse(workspace.isAccessibilityEnabled())
            XCTAssertEqual(draft.alphaValue, 0.7)
            XCTAssertTrue(workspace.contentView === draft)
            XCTAssertEqual(draft.text, "Keep this unsent draft")
        }
        XCTAssertEqual(calls.count, 1, "An interrupted modal must await the one original stop")
        var saved = ""
        XCTAssertTrue(try answerQuitFailure(.alertSecondButtonReturn, preserveDraft: { saved = draft.text }) { _ in
            XCTAssertFalse(progress.window?.isVisible == true)
            XCTAssertFalse(workspace.isAccessibilityEnabled())
            XCTAssertEqual(draft.alphaValue, 0.7)
            XCTAssertTrue(workspace.contentView === draft)
        })
        XCTAssertEqual(saved, "Keep this unsent draft")
        XCTAssertEqual(calls.count, 1, "Quit Anyway closes only the app; it never repeats the service stop")
    }
}
#endif
