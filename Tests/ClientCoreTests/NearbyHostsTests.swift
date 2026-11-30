import XCTest
@testable import ClientCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class NearbyHostsTests: XCTestCase {
    private let identity = String(repeating: "a", count: 32)
    private func hint(id: String? = nil, port: Int = 8941, label: String = "Office") -> NearbyHostHint {
        let value = id ?? identity
        return NearbyHostHint(hostname: "amplifier-" + value + ".local.", port: port,
            properties: ["installationId": Data(value.utf8), "scheme": Data("https".utf8), "label": Data(label.utf8)])!
    }
    func testHintsCannotSubstituteAnOriginOrCredentialDestination() throws {
        let properties = ["installationId": Data(identity.utf8), "scheme": Data("https".utf8)]
        for host in ["evil.example", "amplifier-" + identity + ".local.evil.example", "127.0.0.1", "user@amplifier-" + identity + ".local"] {
            XCTAssertNil(NearbyHostHint(hostname: host, port: 8941, properties: properties))
        }
        XCTAssertNil(NearbyHostHint(hostname: "amplifier-" + identity + ".local", port: 0, properties: properties))
        var invalid = properties; invalid["scheme"] = Data("http".utf8)
        XCTAssertNil(NearbyHostHint(hostname: "amplifier-" + identity + ".local", port: 8941, properties: invalid))
        XCTAssertFalse(hint().matchesConnection(origin: "https://evil.example"))
        XCTAssertFalse(hint().matchesConnection(origin: hint().origin + "?token=secret"))
        XCTAssertFalse(hint().matchesConnection(origin: hint(port: 8942).origin))
        XCTAssertTrue(hint().matchesConnection(origin: hint().origin + "/"))
    }
    func testDuplicateHintsCoalesceButConflictingOriginsDoNotBecomeRoutes() {
        XCTAssertEqual(NearbyHosts.choices(saved: [], hints: [hint(), hint()]).count, 1)
        XCTAssertTrue(NearbyHosts.choices(saved: [], hints: [hint(), hint(port: 8942)]).isEmpty)
        XCTAssertEqual(NearbyHosts.choices(saved: [], hints: [hint(), hint(id: String(repeating: "b", count: 32))]).count, 2)
    }
    func testSavedOriginPauseAndIdentityRemainIndependentOfDiscovery() throws {
        var saved = try RegisteredService(address: hint().origin, name: "My computer", paused: true)
        saved.hostIdentity = "authenticated-data-identity" // This is not the Bonjour installation ID.
        let rows = NearbyHosts.choices(saved: [saved], hints: [hint(label: "Spoofed display name"), hint()])
        XCTAssertEqual(rows.count, 1); XCTAssertEqual(rows[0].saved, saved)
        XCTAssertEqual(rows[0].title, "My computer · Disconnected")
        XCTAssertEqual(NearbyHosts.choices(saved: [saved], hints: []).first?.saved, saved)
        let changedPort = NearbyHosts.choices(saved: [saved], hints: [hint(port: 8942)])
        XCTAssertEqual(changedPort.count, 2)
        XCTAssertEqual(changedPort[0].saved?.address, saved.address)
        XCTAssertNil(changedPort[1].saved)
    }
    func testSavedHostVerificationUsesExistingOriginAndRejectsChangedIdentity() async throws {
        let origin = hint().origin
        var observed = "expected-host"
        var requests = 0
        NearbyURLProtocol.handler = { request in
            requests += 1
            XCTAssertEqual(request.url?.absoluteString, origin + "/api/clients/attach")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer saved-credential")
            let response: [String: Any] = ["protocolVersion": 1, "hostIdentity": observed, "hostInstanceId": "instance",
                "capabilities": ["observations": ["version": 1, "identity": true,
                    "dismissals": ["version": 1, "action": "presentation.dismiss"],
                    "sessions": "/api/sessions?view=observation", "attention": "/api/attention", "activity": "/api/activity"]]]
            return (200, try JSONSerialization.data(withJSONObject: response))
        }
        defer { NearbyURLProtocol.handler = nil }
        let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [NearbyURLProtocol.self]
        let client = HostClient(endpoint: try Endpoint(origin), token: "saved-credential", clientID: "existing-client", configuration: configuration)
        try await client.verifyHostIdentity("expected-host")
        observed = "replacement-host"
        do { try await client.verifyHostIdentity("expected-host"); XCTFail("Accepted changed identity") }
        catch CompanionError.changedHost { }
        XCTAssertEqual(requests, 2)
    }
}

private final class NearbyURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (status, data) = try Self.handler!(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}
