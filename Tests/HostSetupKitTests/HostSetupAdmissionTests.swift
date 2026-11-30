#if os(macOS)
import AppKit
import XCTest
import ClientCore
@testable import HostSetupKit

final class HostSetupAdmissionTests: XCTestCase {
    private func directory() throws -> URL {
        let value = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("Amplifier-admission-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: value, withIntermediateDirectories: false)
        return value
    }

    func testDifferentServiceIsPreservedBeforeAnyPayloadWork() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let service = root.appendingPathComponent("existing.plist")
        let destination = root.appendingPathComponent("new-host")
        let original = Data("existing uv host registration".utf8)
        try original.write(to: service)
        do {
            // No payload exists: the actual install entry must report the
            // existing service before reading, creating or unpacking one.
            _ = try HostSetupRunner.install(destination: destination, serviceRegistration: service, support: nil)
            XCTFail("Existing registration admitted another host")
        } catch HostSetupError.existingInstallation { }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertEqual(try Data(contentsOf: service), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["existing.plist"])
    }

    func testAbsentServiceAndVerifiedOwnRegistrationRemainUsable() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let service = root.appendingPathComponent("existing.plist")
        XCTAssertNoThrow(try HostSetupRunner.checkServiceRegistration(at: service))
        do {
            _ = try HostSetupRunner.install(destination: root.appendingPathComponent("new-host"), serviceRegistration: service, support: nil)
            XCTFail("Missing payload should remain unavailable")
        } catch HostSetupError.unavailable { }
        let original = Data("own registration".utf8); try original.write(to: service)
        XCTAssertNoThrow(try HostSetupRunner.checkServiceRegistration(at: service, belongsToInstallation: true))
        XCTAssertEqual(try Data(contentsOf: service), original)
        XCTAssertThrowsError(try HostSetupRunner.checkServiceRegistration(at: service, belongsToInstallation: false))
    }

    func testDanglingRegistrationIsNotTreatedAsAbsent() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let service = root.appendingPathComponent("existing.plist")
        try FileManager.default.createSymbolicLink(at: service, withDestinationURL: root.appendingPathComponent("missing"))
        do {
            _ = try HostSetupRunner.install(destination: root.appendingPathComponent("new-host"), serviceRegistration: service, support: nil)
            XCTFail("Dangling registration admitted another host")
        } catch HostSetupError.existingInstallation { }
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: service.path), root.appendingPathComponent("missing").path)
    }

    @MainActor func testOpeningChoiceAndReturnDoNotInstallButExplicitButtonDoes() async throws {
        _ = NSApplication.shared
        let invoked = expectation(description: "explicit local setup invokes installer")
        let probe = InstallerProbe(invoked)
        let controller = HostSetupWindow(browserOnly: true, installer: { try probe.install() }, connect: { _ in })
        let window = try XCTUnwrap(controller.window)
        defer { window.close() }
        let stack = try XCTUnwrap(window.contentView?.subviews.compactMap { $0 as? NSStackView }.first)
        let button = try XCTUnwrap(stack.arrangedSubviews.compactMap { $0 as? NSButton }.first)
        XCTAssertEqual(probe.calls, 0)
        let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\r",
            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        XCTAssertFalse(window.performKeyEquivalent(with: enter))
        await Task.yield()
        XCTAssertEqual(probe.calls, 0)
        button.performClick(nil)
        await fulfillment(of: [invoked], timeout: 2)
        XCTAssertEqual(probe.calls, 1)
        // The detached install can finish after the invocation expectation.
        // Observe its actual settled presentation, bounded to this test.
        let deadline = Date().addingTimeInterval(2)
        while !button.isHidden && Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(button.isHidden, "Known competing installation must not offer Check setup again")
        let text = stack.arrangedSubviews.compactMap { $0 as? NSTextField }.map(\.stringValue).joined(separator: "\n")
        XCTAssertTrue(text.contains("Amplifier is already installed"))
        XCTAssertTrue(text.contains("Open your existing Amplifier app to continue"))
        let remote = try XCTUnwrap(stack.arrangedSubviews.compactMap { $0 as? NSButton }.first { $0 !== button })
        XCTAssertTrue(remote.isEnabled); XCTAssertFalse(remote.isHidden)
        XCTAssertEqual(remote.title, "Connect to another computer…")
        button.performClick(nil)
        await Task.yield()
        XCTAssertEqual(probe.calls, 1, "A hidden retry must not redispatch installation")
    }

    @MainActor func testLegacyReadyHostOffersExistingConnectionWithoutEnableRetry() async throws {
        _ = NSApplication.shared
        let destination = URL(fileURLWithPath: "/private/synthetic-installed-host")
        let data = try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "ok": true, "status": "current",
            "root": destination.path, "home": "/private/synthetic-retained-home",
            "launcher": destination.appendingPathComponent("bin/amplifier-unified").path,
            "service": ["requested": true, "registered": true, "ready": true],
            "network": ["origin": "https://localhost:8941", "caFingerprint": Array(repeating: "DD", count: 32).joined(separator: ":")]])
        let probe = LegacyTrustProbe()
        let controller = HostSetupWindow(browserOnly: true, installer: {
            HostSetupRunner.Outcome(result: try HostSetupResult(data: data, destination: destination), browserTrusted: false)
        }, browserTrust: { _, retry in try probe.check(retry) }, connect: { _ in XCTFail("Unverified browser was opened") })
        let window = try XCTUnwrap(controller.window); defer { window.close() }
        let stack = try XCTUnwrap(window.contentView?.subviews.compactMap { $0 as? NSStackView }.first)
        let button = try XCTUnwrap(stack.arrangedSubviews.compactMap { $0 as? NSButton }.first)
        button.performClick(nil)
        var deadline = Date().addingTimeInterval(2)
        while button.title != "Enable secure connection" && Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(button.title, "Enable secure connection")
        button.performClick(nil)
        deadline = Date().addingTimeInterval(2)
        while !button.isHidden && Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(button.isHidden)
        let text = stack.arrangedSubviews.compactMap { $0 as? NSTextField }.map(\.stringValue).joined(separator: "\n")
        XCTAssertTrue(text.contains("Amplifier is already running"))
        XCTAssertTrue(text.contains("Open your existing Amplifier app or browser shortcut"))
        XCTAssertFalse(text.contains("Amplifier is ready"))
        let remote = try XCTUnwrap(stack.arrangedSubviews.compactMap { $0 as? NSButton }.first { $0 !== button })
        XCTAssertTrue(remote.isEnabled); XCTAssertFalse(remote.isHidden)
        button.performClick(nil); await Task.yield()
        XCTAssertEqual(probe.calls, 1, "The existing-installation message must not repeat enable/check")
    }
}

private final class LegacyTrustProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var calls: Int { lock.lock(); defer { lock.unlock() }; return count }
    func check(_ retry: Bool) throws {
        XCTAssertFalse(retry)
        lock.lock(); count += 1; lock.unlock()
        throw HostSetupError.existingBrowserSetup
    }
}

private final class InstallerProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private let invoked: XCTestExpectation
    init(_ invoked: XCTestExpectation) { self.invoked = invoked }
    var calls: Int { lock.lock(); defer { lock.unlock() }; return count }
    func install() throws -> HostSetupRunner.Outcome {
        lock.lock(); count += 1; lock.unlock()
        invoked.fulfill()
        throw HostSetupError.existingInstallation
    }
}
#endif
