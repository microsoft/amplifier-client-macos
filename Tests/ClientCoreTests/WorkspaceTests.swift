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
    func testSettingsLinksKeepTheExactConnectionAndOnlySelectAnExistingPage() throws {
        for origin in ["https://remote.example.test:19443", "https://localhost:8941", "http://127.0.0.1:18463"] {
            let saved = try service(origin)
            let destination = try WorkspaceDestination(service: saved)
            for section in [nil] + WorkspaceSettingsSection.allCases.map(Optional.some) {
                let url = destination.settings(section)
                let parts = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
                XCTAssertTrue(destination.contains(url))
                XCTAssertEqual(parts.path, "/")
                XCTAssertEqual(parts.queryItems, [URLQueryItem(name: "settings", value: section?.rawValue ?? "")])
                XCTAssertNil(parts.user); XCTAssertNil(parts.password); XCTAssertNil(parts.fragment)
                XCTAssertTrue(destination.matches(saved))
            }
        }
        XCTAssertEqual(WorkspaceSettingsSection.allCases.map(\.rawValue),
                       ["chat-input", "ai-connections", "computers", "appearance", "companion", "updates", "privacy"])
        var paused = try service(); paused.paused = true
        XCTAssertThrowsError(try WorkspaceDestination(service: paused))
    }
    func testPresentationGroupsDoNotRenameExistingSettingsPages() {
        XCTAssertEqual(["general", "ai", "computers", "appearance", "companion", "updates", "privacy"]
            .compactMap(WorkspaceSettingsSection.init(presentationGroup:)), WorkspaceSettingsSection.allCases)
        for invalid in ["chat-input", "ai-connections", "reset", "General", "", "service.stop"] {
            XCTAssertNil(WorkspaceSettingsSection(presentationGroup: invalid))
        }
    }
    func testWindowIdentityCannotFollowChangedHostOrDefault() throws {
        var first = try service()
        let original = try WorkspaceDestination(service: first)
        XCTAssertTrue(original.matches(first))
        XCTAssertEqual(original.profileKey, try WorkspaceDestination(service: first).profileKey)
        first.hostIdentity = "replacement"
        XCTAssertFalse(original.matches(first))
        first.workspaceProfileID = UUID().uuidString
        XCTAssertNotEqual(original.profileKey, try WorkspaceDestination(service: first).profileKey)
        first.hostIdentity = "host-one"; first.paused = true
        XCTAssertFalse(original.matches(first))
        XCTAssertThrowsError(try WorkspaceDestination(service: first))
        XCTAssertFalse(original.matches(nil))
        XCTAssertFalse(original.matches(try service("https://another.example.test")))
    }
    func testBrowserOnlyConnectionNeedsNoCompanionApproval() throws {
        var registry = ServiceRegistry()
        let saved = try registry.registerWorkspace(address: "https://example.test", name: "Work")
        XCTAssertEqual(saved.workspaceOnly, true)
        XCTAssertNil(saved.hostIdentity)
        let before = try WorkspaceDestination(service: saved)
        let paired = try registry.register(address: saved.address, name: saved.name, reapproved: true)
        XCTAssertEqual(paired.workspaceOnly, false)
        XCTAssertEqual(before.profileKey, try WorkspaceDestination(service: paired).profileKey)
        var known = paired; known.hostIdentity = "first-host"; registry.replace(known)
        _ = try registry.register(address: known.address, name: known.name, reapproved: true)
        let same = registry.identify(known.id, hostIdentity: "first-host")!
        XCTAssertEqual(before.profileKey, try WorkspaceDestination(service: same).profileKey)
        _ = try registry.register(address: known.address, name: known.name, reapproved: true)
        let reapproved = registry.identify(known.id, hostIdentity: "another-host")!
        XCTAssertNotEqual(before.profileKey, try WorkspaceDestination(service: reapproved).profileKey)
        XCTAssertFalse(before.matches(reapproved))
    }
    func testRemoteRegistrationDoesNotAcquireLocalServiceOwnership() throws {
        var registry = ServiceRegistry()
        let local = try ManagedLocalInstallation(root: "/example/installed", home: "/example/state", origin: "https://localhost:8941")
        XCTAssertThrowsError(try registry.registerWorkspace(address: "https://remote.example", name: "", local: local))
        let remote = try registry.registerWorkspace(address: "https://remote.example", name: "")
        XCTAssertNil(remote.managedLocal)
        let saved = try registry.registerWorkspace(address: local.origin, name: "This Mac", local: local)
        XCTAssertEqual(saved.managedLocal, local)
        let reloaded = try ServiceRegistry.load(data: JSONEncoder().encode(registry), legacyAddress: nil, legacyPaused: false)
        XCTAssertEqual(reloaded.services, registry.services)
    }
    func testResetIsExactManagedLocalNavigationAndNeverAHostAction() throws {
        var registry = ServiceRegistry()
        let remote = try registry.registerWorkspace(address: "https://remote.example.test", name: "Remote")
        XCTAssertThrowsError(try WorkspaceDestination.resetURL(for: remote))
        for origin in ["https://localhost:8941", "https://machine.example.test:19443", "http://127.0.0.1:18463"] {
            var trial = registry
            let local = try ManagedLocalInstallation(root: "/example/installed", home: "/example/state", origin: origin)
            var saved = try trial.adoptInstalled(local)
            let before = trial
            let url = try WorkspaceDestination.resetURL(for: saved)
            let parts = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
            XCTAssertTrue(try WorkspaceDestination(service: saved).contains(url))
            XCTAssertEqual(parts.queryItems, [URLQueryItem(name: "settings", value: "reset")])
            XCTAssertEqual(parts.path, "/")
            XCTAssertNil(parts.fragment); XCTAssertNil(parts.user); XCTAssertNil(parts.password)
            XCTAssertEqual(trial, before)
            saved.paused = true
            XCTAssertThrowsError(try WorkspaceDestination.resetURL(for: saved))
            saved.paused = false; saved.managedLocal = remote.managedLocal
            XCTAssertThrowsError(try WorkspaceDestination.resetURL(for: saved))
        }
    }
    func testUseThisMacKeepsTheSavedInstallationAndUnrelatedAddressSeparate() throws {
        var registry = ServiceRegistry()
        let alias = try registry.registerWorkspace(address: "https://127.0.0.1:8941", name: "This Mac")
        let remote = try registry.registerWorkspace(address: "https://remote.example.test", name: "Remote")
        registry.preferredID = remote.id
        XCTAssertNil(try registry.managedWorkspace())
        let local = try ManagedLocalInstallation(root: "/example/retained/Amplifier Host",
            home: "/example/retained-state", origin: "https://localhost:8941")
        var saved = try registry.adoptInstalled(local)
        saved.paused = true; registry.replace(saved)
        let before = registry

        XCTAssertEqual(try registry.managedWorkspace(), saved)
        XCTAssertEqual(try registry.managedWorkspace()?.managedLocal, local)
        XCTAssertTrue(try XCTUnwrap(registry.managedWorkspace()).paused)
        XCTAssertEqual(registry.preferredID, remote.id)
        XCTAssertNil(registry.service(address: alias.address)?.managedLocal)
        XCTAssertEqual(registry, before)
    }
    func testUseThisMacDoesNotGuessBetweenManagedInstallations() throws {
        var registry = ServiceRegistry()
        for (index, address) in ["https://localhost:8941", "https://localhost:8942"].enumerated() {
            let local = try ManagedLocalInstallation(root: "/example/installation-\(index)",
                home: "/example/state-\(index)", origin: address)
            _ = try registry.adoptInstalled(local)
        }
        let before = registry
        XCTAssertThrowsError(try registry.managedWorkspace())
        XCTAssertEqual(registry, before)
    }
    @MainActor func testBrowserOnlyEntryDoesNotReadCredentialsOrAttachCompanion() async throws {
        var registry = ServiceRegistry()
        let saved = try registry.registerWorkspace(address: "https://example.test", name: "Work")
        let connection = ServiceConnection(saved)
        var credentialsRead = false
        connection.start(clientID: "synthetic", token: { _ in credentialsRead = true; return "unexpected" })
        await Task.yield()
        XCTAssertFalse(credentialsRead)
        XCTAssertNil(connection.client)
        XCTAssertFalse(connection.connecting)
        connection.stop()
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
    func testCanvasObjectURLsAreDownloadsOnlyFromTheExactWorkspaceOrigin() throws {
        let destination = try WorkspaceDestination(service: service())
        let source = destination.chat("synthetic")
        let blob = URL(string: "blob:https://example.test:8941/71a266e3-c9c2-44cf-aa1c-32a9490fb2a7")!
        // The canvas click follows an awaited authenticated fetch. WebKit's
        // download declaration, not a synchronous link-activation flag, owns it.
        XCTAssertEqual(WorkspaceNavigation.decide(blob, destination: destination, userInitiated: false,
                                                  download: true, source: source), .download)
        XCTAssertEqual(WorkspaceNavigation.decide(blob, destination: destination, userInitiated: true), .refuse)
        XCTAssertEqual(WorkspaceNavigation.decide(blob, destination: destination, userInitiated: true,
                                                  download: true), .refuse)
        for otherSource in ["https://other.example.test:8941/", "https://example.test:8942/", "about:blank"] {
            XCTAssertEqual(WorkspaceNavigation.decide(blob, destination: destination, userInitiated: true,
                download: true, source: URL(string: otherSource)!), .refuse)
        }
        for text in ["blob:null/opaque", "blob:https://other.example.test:8941/id",
                     "blob:https://example.test:8942/id", "blob:http://example.test:8941/id",
                     "blob:https://example.test.evil:8941/id", "blob:https://user@example.test:8941/id",
                     "blob:file:///tmp/id", "blob:blob:https://example.test:8941/id",
                     "data:text/plain,content", "https://other.example.test:8941/file"] {
            XCTAssertEqual(WorkspaceNavigation.decide(URL(string: text)!, destination: destination,
                userInitiated: true, download: true, source: source), .refuse, text)
        }
    }
    func testOrdinaryAttachmentsAndDefaultPortsKeepDownloadSemantics() throws {
        let destination = try WorkspaceDestination(service: service("https://example.test"))
        for text in ["https://example.test:443/api/file", "blob:https://example.test:443/owned-object"] {
            XCTAssertEqual(WorkspaceNavigation.decide(URL(string: text)!, destination: destination,
                userInitiated: false, download: true, source: destination.url), .download)
        }
        XCTAssertEqual(WorkspaceNavigation.decide(URL(string: "https://example.test/next")!,
            destination: destination, userInitiated: false), .workspace)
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
