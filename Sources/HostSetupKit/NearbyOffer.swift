#if os(macOS)
import Foundation
import Security
import ClientCore

/// A downloaded offer is public, untrusted material. This transport is used only
/// for the selected nearby computer, never for app requests or saved credentials.
struct NearbyOffer {
    let data: Data
    let preview: HostSetupRunner.Connection

    static func fetch(_ hint: NearbyHostHint) async throws -> NearbyOffer {
        let received = try await NearbyOfferTransfer(hint).fetch()
        try Task.checkCancellation()
        let result = try await Task.detached {
            try validate(received, for: hint, inspect: { try HostSetupRunner.connection($0) })
        }.value
        try Task.checkCancellation()
        return result
    }

    static func validate(_ received: NearbyOfferTransfer.Received, for hint: NearbyHostHint,
                         inspect: (Data) throws -> HostSetupRunner.Connection) throws -> NearbyOffer {
        guard received.data.count <= NearbyOfferTransfer.limit else { throw NearbyOfferError.invalid }
        // The included host owns schema, chain, validity and critical name
        // constraints. A self-consistent preview still grants no trust.
        let preview = try inspect(received.data)
        guard preview.ok, preview.origin == hint.origin,
              let value = try JSONSerialization.jsonObject(with: received.data) as? [String: Any],
              value["installationId"] as? String == hint.installationID,
              value["origin"] as? String == hint.origin,
              let pem = value["serverCertificate"] as? String,
              let bytes = pem.data(using: .ascii),
              try SecCertificateCopyData(BrowserTrust.certificate(bytes)) as Data == received.peerLeaf else {
            throw NearbyOfferError.invalid
        }
        return NearbyOffer(data: received.data, preview: preview)
    }
}

enum NearbyOfferError: LocalizedError {
    case unavailable, invalid
    var errorDescription: String? {
        switch self {
        case .unavailable: return "Could not get this computer’s connection details. Check that Amplifier is running, or use a connection file."
        case .invalid: return "The connection details did not match the computer you chose. Choose the computer again, or use its connection file."
        }
    }
}

/// One fixed GET with a bounded streaming body. Only this public bootstrap may
/// receive a certificate not yet trusted by macOS. Its exact leaf is retained
/// and matched to the canonically validated offer before showing a comparison.
/// No system trust, ordinary URLSession policy, or saved connection is changed.
final class NearbyOfferTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let limit = 32_768
    struct Received { let data: Data; let peerLeaf: Data }
    let url: URL
    private let settings: URLSessionConfiguration
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Received, Error>?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var finished = false
    private var body = Data()
    private var peerLeaf: Data?

    init(_ hint: NearbyHostHint, configuration: URLSessionConfiguration = NearbyOfferTransfer.configuration()) {
        // NearbyHostHint has already restricted scheme, ID, stable name and port.
        url = URL(string: hint.origin + "/setup/connection")!
        settings = configuration
        super.init()
    }
    static func configuration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil; config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil; config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 10; config.timeoutIntervalForResource = 15
        return config
    }
    func fetch() async throws -> Received {
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { answer in
                lock.lock()
                guard !finished else { lock.unlock(); answer.resume(throwing: CancellationError()); return }
                continuation = answer
                let selected = URLSession(configuration: settings, delegate: self, delegateQueue: nil)
                session = selected
                var request = URLRequest(url: url)
                request.httpMethod = "GET"; request.httpShouldHandleCookies = false
                request.setValue("application/json", forHTTPHeaderField: "Accept")
                let pending = selected.dataTask(with: request); task = pending
                lock.unlock(); pending.resume()
            }
        }, onCancel: { self.finish(.failure(CancellationError())) })
    }
    private func finish(_ result: Result<Received, Error>) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let answer = continuation; continuation = nil
        let selected = session; session = nil; task = nil
        lock.unlock()
        selected?.invalidateAndCancel(); answer?.resume(with: result)
    }
    func accepts(_ space: URLProtectionSpace, failures: Int, original: URLRequest?, current: URLRequest?) -> Bool {
        failures == 0 && original?.url == url && current?.url == url &&
        original?.httpMethod == "GET" && current?.httpMethod == "GET" &&
        space.authenticationMethod == NSURLAuthenticationMethodServerTrust &&
        space.protocol == "https" && space.host == url.host && space.port == url.port
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard accepts(challenge.protectionSpace, failures: challenge.previousFailureCount,
                      original: task.originalRequest, current: task.currentRequest),
              let trust = challenge.protectionSpace.serverTrust,
              let certificate = SecTrustGetCertificateAtIndex(trust, 0) else {
            completionHandler(.cancelAuthenticationChallenge, nil); finish(.failure(NearbyOfferError.invalid)); return
        }
        let leaf = SecCertificateCopyData(certificate) as Data
        lock.lock()
        let allowed = !finished && leaf.count <= Self.limit && (peerLeaf == nil || peerLeaf == leaf)
        if allowed { peerLeaf = leaf }
        lock.unlock()
        guard allowed else { completionHandler(.cancelAuthenticationChallenge, nil); finish(.failure(NearbyOfferError.invalid)); return }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil); finish(.failure(NearbyOfferError.invalid))
    }
    func accepts(_ response: URLResponse) -> Bool {
        guard let http = response as? HTTPURLResponse else { return false }
        return http.url == url && http.statusCode == 200 && http.mimeType == "application/json" &&
            http.expectedContentLength >= -1 && http.expectedContentLength <= Int64(Self.limit)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard accepts(response) else { completionHandler(.cancel); finish(.failure(NearbyOfferError.unavailable)); return }
        completionHandler(.allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        let allowed = !finished && data.count <= Self.limit - body.count
        if allowed { body.append(data) }
        lock.unlock()
        if !allowed { finish(.failure(NearbyOfferError.invalid)) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock(); let data = body; let leaf = peerLeaf; lock.unlock()
        guard error == nil, let leaf, !data.isEmpty else { finish(.failure(NearbyOfferError.unavailable)); return }
        finish(.success(Received(data: data, peerLeaf: leaf)))
    }
}
#endif
