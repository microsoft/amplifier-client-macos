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

    @MainActor func testNearbyChoiceExplainsNextStepBeforeOpeningPicker() throws {
        _ = NSApplication.shared
        var panels = 0
        let controller = HostConnectionWindow(chooseFile: { _ in panels += 1; return nil }, connect: { _ in XCTFail("Unverified discovery must not connect") })
        defer { controller.close() }
        let hint = try nearby("a", name: "Office computer")
        controller.updateChoices([hint], message: nil)
        let picker = try XCTUnwrap(try views(controller).compactMap { $0 as? NSPopUpButton }.first)
        XCTAssertFalse(picker.isHidden)
        XCTAssertFalse(try visibleText(controller).contains("Download the connection file"))
        try button("Use selected computer", in: controller).performClick(nil)
        XCTAssertEqual(panels, 0)
        XCTAssertTrue(try visibleText(controller).contains("Office computer"))
        XCTAssertTrue(try visibleText(controller).contains("Download the connection file"))
        // Repeated discovery must not steal the selected connection journey.
        controller.updateChoices([hint], message: nil)
        try button("Choose connection file…", in: controller).performClick(nil)
        XCTAssertEqual(panels, 1)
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
