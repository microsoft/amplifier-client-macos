#if os(macOS)
import AppKit
import XCTest
import UniformTypeIdentifiers
import ClientCore
@testable import HostSetupKit

final class HostConnectionWindowTests: XCTestCase {
    @MainActor private func views(_ controller: HostConnectionWindow) throws -> [NSView] {
        let window = try XCTUnwrap(controller.window)
        return try XCTUnwrap(window.contentView?.subviews.compactMap { $0 as? NSStackView }.first).arrangedSubviews
    }
    @MainActor private func button(_ title: String, in controller: HostConnectionWindow) throws -> NSButton {
        try XCTUnwrap(try views(controller).compactMap { $0 as? NSButton }.first { $0.title == title })
    }
    @MainActor private func visibleText(_ controller: HostConnectionWindow) throws -> String {
        try views(controller).compactMap { $0 as? NSTextField }.filter { !$0.isHidden }.map(\.stringValue).joined(separator: "\n")
    }
    private func nearby(_ suffix: String, name: String) throws -> NearbyHostHint {
        let identity = String(repeating: suffix, count: 32)
        return try XCTUnwrap(NearbyHostHint(hostname: "amplifier-\(identity).local.", port: 8443,
            properties: ["installationId": Data(identity.utf8), "scheme": Data("https".utf8), "label": Data(name.utf8)]))
    }

    @MainActor func testEmptyDiscoveryExplainsFileSourceAndFiltersUnrelatedFiles() throws {
        _ = NSApplication.shared
        var panels = 0
        let controller = HostConnectionWindow(chooseFile: { panel in
            panels += 1
            XCTAssertFalse(panel.canChooseDirectories)
            XCTAssertFalse(panel.allowsMultipleSelection)
            XCTAssertFalse(panel.allowsOtherFileTypes)
            XCTAssertTrue(panel.allowedContentTypes.contains(.json))
            XCTAssertTrue(panel.allowedContentTypes.contains { $0.preferredFilenameExtension == "amplifier-connection" })
            XCTAssertTrue(panel.message.contains("Amplifier.amplifier-connection"))
            return nil
        }, connect: { _ in XCTFail("Choosing a file must not connect or trust") })
        defer { controller.close() }
        let picker = try XCTUnwrap(try views(controller).compactMap { $0 as? NSPopUpButton }.first)
        XCTAssertTrue(picker.isHidden)
        XCTAssertTrue(try button("Use selected computer", in: controller).isHidden)
        XCTAssertTrue(try visibleText(controller).contains("Download the connection file"))
        XCTAssertTrue(try visibleText(controller).contains("compare a code"))
        XCTAssertEqual(panels, 0)
        let action = try button("Choose connection file…", in: controller)
        XCTAssertEqual(action.keyEquivalent, "")
        action.performClick(nil)
        XCTAssertEqual(panels, 1)
        let folder = FileManager.default.temporaryDirectory
        XCTAssertTrue(controller.panel(NSOpenPanel(), shouldEnable: folder))
        for name in ["Amplifier.amplifier-connection", "Amplifier Test.connection.json"] {
            let url = folder.appendingPathComponent(name)
            XCTAssertTrue(controller.panel(NSOpenPanel(), shouldEnable: url))
            XCTAssertNoThrow(try controller.panel(NSOpenPanel(), validate: url))
        }
        for name in ["unrelated.json", "photo.png", "Amplifier.amplifier-connection.txt"] {
            let url = folder.appendingPathComponent(name)
            XCTAssertFalse(controller.panel(NSOpenPanel(), shouldEnable: url))
            XCTAssertThrowsError(try controller.panel(NSOpenPanel(), validate: url))
        }
    }

    @MainActor func testNearbyChoiceFetchesThenRequiresIndependentComparisonWithoutFilePicker() async throws {
        _ = NSApplication.shared
        var panels = 0, confirmations = 0
        let hint = try nearby("a", name: "Office computer")
        let data = Data("public-offer".utf8)
        let preview = HostSetupRunner.Connection(ok: true, origin: hint.origin,
            digest: String(repeating: "a", count: 64), comparisonCode: "AAAA-BBBB-CCCC-DDDD-EEEE-FFFF", trust: "not_requested", message: nil)
        let confirmed = expectation(description: "explicit comparison reaches existing trust owner")
        let controller = HostConnectionWindow(chooseFile: { _ in panels += 1; return nil }, fetchNearby: { selected in
            XCTAssertEqual(selected, hint); return NearbyOffer(data: data, preview: preview)
        }, connection: { bytes, digest, retry in
            confirmations += 1; XCTAssertEqual(bytes, data); XCTAssertEqual(digest, preview.digest); XCTAssertFalse(retry)
            confirmed.fulfill(); return preview
        }, connect: { _ in XCTFail("Comparison alone must not open the browser") })
        defer { controller.close() }
        controller.updateChoices([hint], message: nil)
        try button("Use selected computer", in: controller).performClick(nil)
        let selection = try XCTUnwrap(controller.selectionTask); await selection.value
        XCTAssertEqual(panels, 0); XCTAssertEqual(confirmations, 0)
        XCTAssertTrue(try visibleText(controller).contains("AAAA-BBBB-CCCC-DDDD-EEEE-FFFF"))
        XCTAssertFalse(try visibleText(controller).contains("Download the connection file"))
        let action = try button("The codes match — connect", in: controller)
        XCTAssertEqual(action.keyEquivalent, "")
        // Later discovery does not replace the clicked identity or the offer.
        controller.updateChoices([try nearby("b", name: "Other computer")], message: nil)
        XCTAssertTrue(try visibleText(controller).contains("AAAA-BBBB-CCCC-DDDD-EEEE-FFFF"))
        XCTAssertTrue(try visibleText(controller).contains("Office computer"))
        XCTAssertFalse(try visibleText(controller).contains("Other computer"))
        XCTAssertTrue(try button("Use selected computer", in: controller).isHidden)
        XCTAssertTrue(try XCTUnwrap(try views(controller).compactMap { $0 as? NSPopUpButton }.first).isHidden)
        action.performClick(nil)
        await fulfillment(of: [confirmed], timeout: 2)
        XCTAssertEqual(confirmations, 1); XCTAssertEqual(panels, 0)
    }

    @MainActor func testNewFetchClearsOldComparisonActionBeforeFailure() async throws {
        _ = NSApplication.shared
        let hint = try nearby("a", name: "Office")
        let preview = HostSetupRunner.Connection(ok: true, origin: hint.origin, digest: "digest",
            comparisonCode: "OLD-CODE", trust: "not_requested", message: nil)
        var fetches = 0
        let controller = HostConnectionWindow(chooseFile: { _ in nil }, fetchNearby: { _ in
            fetches += 1
            if fetches == 1 { return .init(data: Data(), preview: preview) }
            throw NearbyOfferError.unavailable
        }, connect: { _ in XCTFail() })
        defer { controller.close() }
        controller.updateChoices([hint], message: nil)
        let choose = try button("Use selected computer", in: controller)
        choose.performClick(nil)
        let first = try XCTUnwrap(controller.selectionTask); await first.value
        _ = try button("The codes match — connect", in: controller)
        // Even a programmatic/repeated selector event must reset old consent UI.
        NSApp.sendAction(try XCTUnwrap(choose.action), to: choose.target, from: choose)
        let second = try XCTUnwrap(controller.selectionTask)
        XCTAssertFalse(try visibleText(controller).contains("OLD-CODE"))
        XCTAssertFalse(try button("Use a connection file…", in: controller).isEnabled)
        await second.value
        XCTAssertTrue(try button("Use a connection file…", in: controller).isEnabled)
        XCTAssertTrue(try visibleText(controller).contains("Could not get this computer"))
    }

    @MainActor func testNearbyFailureKeepsSelectionAndOptionalFileFallback() async throws {
        _ = NSApplication.shared
        var panels = 0
        let controller = HostConnectionWindow(chooseFile: { _ in panels += 1; return nil },
            fetchNearby: { _ in throw NearbyOfferError.unavailable }, connect: { _ in XCTFail("Failed fetch must not connect") })
        defer { controller.close() }
        controller.updateChoices([try nearby("a", name: "Office")], message: nil)
        try button("Use selected computer", in: controller).performClick(nil)
        let selection = try XCTUnwrap(controller.selectionTask); await selection.value
        XCTAssertTrue(try visibleText(controller).contains("Could not get this computer"))
        XCTAssertEqual(panels, 0)
        try button("Use a connection file…", in: controller).performClick(nil)
        try button("Choose connection file…", in: controller).performClick(nil)
        XCTAssertEqual(panels, 1)
    }

    @MainActor func testNearbyDifferentOfferNeverPresentsComparisonAndClosingCancelsLateResult() async throws {
        _ = NSApplication.shared
        let hint = try nearby("a", name: "Office"), other = try nearby("b", name: "Other")
        let bad = HostSetupRunner.Connection(ok: true, origin: other.origin, digest: "bad", comparisonCode: "UNEXPECTED", trust: "not_requested", message: nil)
        let mismatch = HostConnectionWindow(chooseFile: { _ in nil }, fetchNearby: { _ in .init(data: Data(), preview: bad) }, connect: { _ in XCTFail() })
        defer { mismatch.close() }
        mismatch.updateChoices([hint], message: nil)
        try button("Use selected computer", in: mismatch).performClick(nil)
        let rejected = try XCTUnwrap(mismatch.selectionTask); await rejected.value
        XCTAssertFalse(try visibleText(mismatch).contains("UNEXPECTED"))
        XCTAssertTrue(try visibleText(mismatch).contains("did not match"))
        let started = expectation(description: "fetch starts")
        var release: CheckedContinuation<NearbyOffer, Never>?
        let closing = HostConnectionWindow(chooseFile: { _ in nil }, fetchNearby: { _ in
            await withCheckedContinuation { release = $0; started.fulfill() }
        }, connect: { _ in XCTFail() })
        closing.updateChoices([hint], message: nil)
        try button("Use selected computer", in: closing).performClick(nil)
        let pending = try XCTUnwrap(closing.selectionTask)
        await fulfillment(of: [started], timeout: 2)
        XCTAssertTrue(try button("Cancel", in: closing).isEnabled)
        try button("Cancel", in: closing).performClick(nil)
        XCTAssertTrue(pending.isCancelled)
        release?.resume(returning: .init(data: Data(), preview: bad)); await pending.value
        XCTAssertFalse(try visibleText(closing).contains("UNEXPECTED"))
    }

    @MainActor func testFileFallbackExplainsTransferBeforePickerWhenComputersAreListed() throws {
        _ = NSApplication.shared
        var panels = 0
        let controller = HostConnectionWindow(chooseFile: { _ in panels += 1; return nil }, connect: { _ in XCTFail("No connection confirmed") })
        defer { controller.close() }
        controller.updateChoices([try nearby("b", name: "Studio")], message: nil)
        try button("Use a connection file…", in: controller).performClick(nil)
        XCTAssertEqual(panels, 0)
        XCTAssertTrue(try visibleText(controller).contains("Send the file to this Mac"))
        try button("Choose connection file…", in: controller).performClick(nil)
        XCTAssertEqual(panels, 1)
    }

    @MainActor func testSavedConnectionOpensOnlyAfterItsOwnerVerifiesItWithoutFileFlow() async throws {
        _ = NSApplication.shared
        var saved = try RegisteredService(address: "https://saved.example:8443", name: "Saved computer")
        saved.hostIdentity = "original-host"
        let started = expectation(description: "saved owner verification started")
        let opened = expectation(description: "verified saved destination opened")
        var release: CheckedContinuation<Void, Never>?
        var opens = 0
        let controller = HostConnectionWindow(savedServices: [saved], verifySaved: { selected in
            XCTAssertEqual(selected, saved)
            await withCheckedContinuation { release = $0; started.fulfill() }
        }, openSaved: { selected in
            XCTAssertEqual(selected, saved); opens += 1; opened.fulfill()
        }, chooseFile: { _ in XCTFail("Saved connection should not require file transfer"); return nil },
           connect: { _ in XCTFail("Saved connection must retain its own route") })
        defer { controller.close() }
        try button("Use selected computer", in: controller).performClick(nil)
        await fulfillment(of: [started], timeout: 2)
        XCTAssertEqual(opens, 0)
        release?.resume()
        await fulfillment(of: [opened], timeout: 2)
        XCTAssertEqual(opens, 1)
    }

    @MainActor func testPausedSavedConnectionIsNotResumedAndMissingOwnerCreatesNoDeadControl() throws {
        _ = NSApplication.shared
        let saved = try RegisteredService(address: "https://saved.example", name: "Saved computer", paused: true)
        let paused = HostConnectionWindow(savedServices: [saved], verifySaved: { _ in XCTFail("Paused connection must remain paused") },
            openSaved: { _ in XCTFail("Paused connection must not open") }, chooseFile: { _ in XCTFail("No file requested"); return nil }, connect: { _ in })
        defer { paused.close() }
        try button("Use selected computer", in: paused).performClick(nil)
        XCTAssertTrue(try visibleText(paused).contains("Resume it in Connection settings"))
        let unowned = HostConnectionWindow(savedServices: [saved], chooseFile: { _ in nil }, connect: { _ in })
        defer { unowned.close() }
        XCTAssertTrue(try button("Use selected computer", in: unowned).isHidden)
        XCTAssertFalse(try button("Choose connection file…", in: unowned).isHidden)
    }
}
#endif
