#if os(macOS)
import XCTest
import Foundation
import Security
import ClientCore
@testable import HostSetupKit

final class NearbyOfferTests: XCTestCase {
    private let certificatePEM = """
-----BEGIN CERTIFICATE-----
MIIBuDCCAV6gAwIBAgIBATAKBggqhkjOPQQDAjAxMS8wLQYDVQQDDCZBbXBsaWZp
ZXIgU3ludGhldGljIEJyb3dzZXIgVHJ1c3QgVGVzdDAeFw0yMDAxMDEwMDAwMDBa
Fw00MDAxMDEwMDAwMDBaMDExLzAtBgNVBAMMJkFtcGxpZmllciBTeW50aGV0aWMg
QnJvd3NlciBUcnVzdCBUZXN0MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAER1u5
kobfpJQoxtfqN1OGvlkUmrwWawBxIbL9BDcB8LebkKPvPACqWaJDS5WsVxQtyWEX
T2oZHUQ/B1EHav1TuqNnMGUwEgYDVR0TAQH/BAgwBgEB/wIBADBPBgNVHR4BAf8E
RTBDoEEwMoIwYW1wbGlmaWVyLWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFh
YWFhLmxvY2FsMAuCCWxvY2FsaG9zdDAKBggqhkjOPQQDAgNIADBFAiEA/dTIluKG
msRm4Ma09CtkOOo37PrdVu0UVop+5zYHwmECIH70bzKa7DEUSGQUGWqlDNSkdksd
nwXbwqMJqs/neQHc
-----END CERTIFICATE-----
"""
    private func hint(_ character: String = "a") throws -> NearbyHostHint {
        let id = String(repeating: character, count: 32)
        return try XCTUnwrap(NearbyHostHint(hostname: "amplifier-\(id).local", port: 8941,
            properties: ["installationId": Data(id.utf8), "scheme": Data("https".utf8)]))
    }
    private func preview(_ origin: String) -> HostSetupRunner.Connection {
        .init(ok: true, origin: origin, digest: String(repeating: "a", count: 64),
              comparisonCode: "AAAA-AAAA-AAAA-AAAA-AAAA-AAAA", trust: "not_requested", message: nil)
    }
    func testOnlyFixedAnonymousRequestAndExactTLSChallengeAreAllowed() throws {
        let transfer = NearbyOfferTransfer(try hint())
        XCTAssertEqual(transfer.url.absoluteString, try hint().origin + "/setup/connection")
        let config = NearbyOfferTransfer.configuration()
        XCTAssertNil(config.httpCookieStorage); XCTAssertNil(config.urlCredentialStorage); XCTAssertNil(config.urlCache)
        XCTAssertFalse(config.httpShouldSetCookies)
        XCTAssertEqual(config.timeoutIntervalForRequest, 10); XCTAssertEqual(config.timeoutIntervalForResource, 15)
        func space(_ host: String, _ port: Int = 8941, _ scheme: String = "https", _ method: String = NSURLAuthenticationMethodServerTrust) -> URLProtectionSpace {
            URLProtectionSpace(host: host, port: port, protocol: scheme, realm: nil, authenticationMethod: method)
        }
        let url = transfer.url, host = try XCTUnwrap(url.host)
        let request = URLRequest(url: url)
        XCTAssertTrue(transfer.accepts(space(host), failures: 0, original: request, current: request))
        for wrong in [space("other.example"), space(host, 8942), space(host, 8941, "http"), space(host, 8941, "https", NSURLAuthenticationMethodHTTPBasic)] {
            XCTAssertFalse(transfer.accepts(wrong, failures: 0, original: request, current: request))
        }
        XCTAssertFalse(transfer.accepts(space(host), failures: 1, original: request, current: request))
        var post = request; post.httpMethod = "POST"
        XCTAssertFalse(transfer.accepts(space(host), failures: 0, original: post, current: request))
        XCTAssertFalse(transfer.accepts(space(host), failures: 0, original: request, current: post))
        XCTAssertFalse(transfer.accepts(space(host), failures: 0, original: request, current: URLRequest(url: URL(string: "https://other.example/setup/connection")!)))
        XCTAssertFalse(transfer.accepts(space(host), failures: 0, original: nil, current: request))
    }
    func testRedirectsStatusContentTypeAndDeclaredSizeFailClosed() throws {
        let transfer = NearbyOfferTransfer(try hint()), session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: transfer.url)
        var followed = true
        transfer.urlSession(session, task: task, willPerformHTTPRedirection: HTTPURLResponse(url: transfer.url, statusCode: 302, httpVersion: nil, headerFields: nil)!,
            newRequest: URLRequest(url: URL(string: "https://other.example")!)) { followed = $0 != nil }
        XCTAssertFalse(followed)
        func response(_ url: URL, _ status: Int = 200, _ type: String = "application/json", _ size: Int = 100) -> HTTPURLResponse {
            HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                headerFields: ["Content-Type": type, "Content-Length": String(size)])!
        }
        XCTAssertTrue(transfer.accepts(response(transfer.url)))
        XCTAssertFalse(transfer.accepts(response(transfer.url, 401)))
        XCTAssertFalse(transfer.accepts(response(transfer.url, 302)))
        XCTAssertFalse(transfer.accepts(response(transfer.url, 200, "text/html")))
        XCTAssertFalse(transfer.accepts(response(transfer.url, 200, "application/json", 32769)))
        XCTAssertFalse(transfer.accepts(response(URL(string: "https://other.example/setup/connection")!)))
    }
    func testCanonicalValidationSelectedIdentityAndExactTransportLeafAllRequired() throws {
        let selected = try hint(), foreign = try hint("b")
        let der = SecCertificateCopyData(try BrowserTrust.certificate(Data(certificatePEM.utf8))) as Data
        func data(id: String? = nil, origin: String? = nil) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["installationId": id ?? selected.installationID,
                "origin": origin ?? selected.origin, "serverCertificate": certificatePEM])
        }
        let raw = try data(); var inspected = 0
        let result = try NearbyOffer.validate(.init(data: raw, peerLeaf: der), for: selected) { actual in
            inspected += 1; XCTAssertEqual(actual, raw); return self.preview(selected.origin)
        }
        XCTAssertEqual(inspected, 1); XCTAssertEqual(result.data, raw)
        XCTAssertThrowsError(try NearbyOffer.validate(.init(data: raw, peerLeaf: der), for: selected) { _ in throw NearbyOfferError.invalid })
        XCTAssertThrowsError(try NearbyOffer.validate(.init(data: raw, peerLeaf: Data([0])), for: selected) { _ in self.preview(selected.origin) })
        XCTAssertThrowsError(try NearbyOffer.validate(.init(data: data(id: foreign.installationID), peerLeaf: der), for: selected) { _ in self.preview(selected.origin) })
        XCTAssertThrowsError(try NearbyOffer.validate(.init(data: data(origin: foreign.origin), peerLeaf: der), for: selected) { _ in self.preview(selected.origin) })
        XCTAssertThrowsError(try NearbyOffer.validate(.init(data: raw, peerLeaf: der), for: selected) { _ in self.preview(foreign.origin) })
        XCTAssertThrowsError(try NearbyOffer.validate(.init(data: Data(repeating: 0, count: 32769), peerLeaf: der), for: selected) { _ in XCTFail("Unbounded data must not reach the helper"); return self.preview(selected.origin) })
    }
    func testStreamingLimitDoesNotTrustSmallContentLength() async throws {
        OfferURLProtocol.handler = { request, client, source in
            XCTAssertEqual(request.httpMethod, "GET"); XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie")); XCTAssertEqual(request.url?.path, "/setup/connection")
            client.urlProtocol(source, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type": "application/json", "Content-Length": "1"])!, cacheStoragePolicy: .notAllowed)
            client.urlProtocol(source, didLoad: Data(repeating: 0, count: 16384))
            client.urlProtocol(source, didLoad: Data(repeating: 0, count: 16385))
        }
        defer { OfferURLProtocol.handler = nil }
        let config = NearbyOfferTransfer.configuration(); config.protocolClasses = [OfferURLProtocol.self]
        do { _ = try await NearbyOfferTransfer(hint(), configuration: config).fetch(); XCTFail("Oversized body accepted") }
        catch NearbyOfferError.invalid { }
    }
    func testCancellationEndsOriginalTransferWithoutRetry() async throws {
        let started = expectation(description: "original GET started"), stopped = expectation(description: "original GET cancelled")
        var calls = 0
        OfferURLProtocol.handler = { _, _, _ in calls += 1; started.fulfill() }
        OfferURLProtocol.stopped = { stopped.fulfill() }
        defer { OfferURLProtocol.handler = nil; OfferURLProtocol.stopped = nil }
        let config = NearbyOfferTransfer.configuration(); config.protocolClasses = [OfferURLProtocol.self]
        let transfer = NearbyOfferTransfer(try hint(), configuration: config)
        let operation = Task { try await transfer.fetch() }
        await fulfillment(of: [started], timeout: 2); operation.cancel()
        do { _ = try await operation.value; XCTFail("Cancellation ignored") } catch is CancellationError { }
        await fulfillment(of: [stopped], timeout: 2); XCTAssertEqual(calls, 1)
    }
}
private final class OfferURLProtocol: URLProtocol {
    static var handler: ((URLRequest, URLProtocolClient, URLProtocol) -> Void)?
    static var stopped: (() -> Void)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { if let client { Self.handler?(request, client, self) } }
    override func stopLoading() { Self.stopped?() }
}
#endif
