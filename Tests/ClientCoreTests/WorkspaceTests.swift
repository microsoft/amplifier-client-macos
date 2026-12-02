import XCTest
@testable import ClientCore

final class WorkspaceTests: XCTestCase {
    func service(_ address: String = "https://example.test:8941", identity: String = "host-one") throws -> RegisteredService {
        var value = try RegisteredService(address: address, name: "Work")
        value.hostIdentity = identity
        return value
    }
    func testOriginAndPortAreExactButRoutesStayInWorkspace() throws {
        let destination = try WorkspaceDestination(service: service())
        for address in ["https://example.test:8941/?chat=one", "https://example.test:8941/login"] {
            XCTAssertTrue(destination.contains(URL(string: address)!))
        }
        for address in ["https://example.test:8942/", "http://example.test:8941/", "https://example.test.evil:8941/", "https://user@example.test:8941/", "file:///tmp/work"] {
            XCTAssertFalse(destination.contains(URL(string: address)!))
        }
        let standard = try WorkspaceDestination(service: service("https://example.test"))
        XCTAssertTrue(standard.contains(URL(string: "https://example.test:443/route")!))
    }
    func testWindowIdentityCannotFollowChangedHostOrDefault() throws {
        var first = try service()
        let original = try WorkspaceDestination(service: first)
        XCTAssertTrue(original.matches(first))
        XCTAssertEqual(original.profileKey, try WorkspaceDestination(service: first).profileKey)
        first.hostIdentity = "replacement"
        XCTAssertFalse(original.matches(first))
        XCTAssertNotEqual(original.profileKey, try WorkspaceDestination(service: first).profileKey)
        first.hostIdentity = "host-one"; first.paused = true
        XCTAssertFalse(original.matches(first))
        XCTAssertThrowsError(try WorkspaceDestination(service: first))
        XCTAssertFalse(original.matches(nil))
        XCTAssertFalse(original.matches(try service("https://another.example.test")))
    }
    func testOnlyDeliberateExternalLinksOpenBrowser() throws {
        let destination = try WorkspaceDestination(service: service())
        let external = URL(string: "https://login.example.test/")!
        XCTAssertEqual(WorkspaceNavigation.decide(external, destination: destination, userInitiated: false), .refuse)
        XCTAssertEqual(WorkspaceNavigation.decide(external, destination: destination, userInitiated: true), .browser)
        for text in ["javascript:alert(1)", "file:///private/data", "amplifier:control", "https://user:password@example.test/"] {
            XCTAssertEqual(WorkspaceNavigation.decide(URL(string: text)!, destination: destination, userInitiated: true), .refuse)
        }
    }
    func testNewDefaultPreservesExistingTempoPreferences() {
        for (file, old, hidden) in [(false, false, true), (true, false, false), (false, true, false)] {
            let name = "workspace-tests." + UUID().uuidString
            let defaults = UserDefaults(suiteName: name)!
            defer { defaults.removePersistentDomain(forName: name) }
            if old { defaults.set(Data(), forKey: ServiceRegistry.defaultsKey) }
            ClientFirstRun.apply(defaults, existingFiles: file)
            XCTAssertEqual(defaults.bool(forKey: "hideTempo"), hidden)
            defaults.set(!hidden, forKey: "hideTempo")
            ClientFirstRun.apply(defaults, existingFiles: true)
            XCTAssertEqual(defaults.bool(forKey: "hideTempo"), !hidden)
        }
    }
}
