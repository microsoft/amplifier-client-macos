#if os(macOS)
import AppKit
import WebKit
import XCTest
import ClientCore
@testable import WorkspaceKit

@MainActor final class WorkspaceWindowsTests: XCTestCase {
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
        XCTAssertNil(first.webView.configuration.userContentController.userScripts.first)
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
}
#endif
