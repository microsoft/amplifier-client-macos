#if os(macOS)
import Foundation

public struct VoicePTTConfiguration: Equatable, Sendable {
    public var baseURL: URL
    public var headers: [String: String]

    public init(baseURL: URL, headers: [String: String]) {
        self.baseURL = baseURL
        self.headers = headers
    }
}

/// Also supplied per task so an injected test/consumer session cannot redirect credentials.
private final class VoicePTTNoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

/// Optional voice-control transport, not a microphone or voice-call owner.
/// The consumer binds an active PTT call and uses onTalkingChanged to gate its audio.
@MainActor
public final class VoicePTTBridge {
    public let configuration: VoicePTTConfiguration
    public private(set) var activeCallID: String?
    public private(set) var isTalking = false
    public var onTalkingChanged: (@MainActor (Bool) -> Void)?

    private let session: URLSession
    private let ownsSession: Bool

    public init(configuration: VoicePTTConfiguration, session: URLSession? = nil) {
        self.configuration = configuration
        self.ownsSession = session == nil
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.timeoutIntervalForRequest = 5
        sessionConfiguration.timeoutIntervalForResource = 5
        self.session = session ?? URLSession(configuration: sessionConfiguration,
                                              delegate: VoicePTTNoRedirects(), delegateQueue: nil)
    }

    deinit {
        if ownsSession { session.invalidateAndCancel() }
    }

    public func setActiveCall(id: String?) {
        let id = id?.isEmpty == false ? id : nil
        guard id != activeCallID else { return }
        activeCallID = id
        // Switching calls while a key is held must never commit into the new call.
        setTalking(false)
    }

    public func beginTalking() {
        guard activeCallID != nil else { return }
        setTalking(true)
    }

    public func commitTurn() { finishTurn(action: "commit") }
    public func cancelTurn() { finishTurn(action: "cancel") }

    private func setTalking(_ talking: Bool) {
        guard isTalking != talking else { return }
        isTalking = talking
        onTalkingChanged?(talking)
    }

    private func finishTurn(action: String) {
        guard isTalking else { return }
        let callID = activeCallID
        setTalking(false)
        guard let callID else { return }
        var request = URLRequest(url: configuration.baseURL.appendingPathComponent("api/voice/ptt"))
        request.httpMethod = "POST"
        request.timeoutInterval = 5
        for (key, value) in configuration.headers { request.setValue(value, forHTTPHeaderField: key) }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONEncoder().encode(["id": callID, "action": action])
        // This route is optional. Never alert or replay an uncertain commit/cancel.
        Task { [session] in
            _ = try? await session.data(for: request, delegate: VoicePTTNoRedirects())
        }
    }
}
#endif