#if os(macOS)
import Foundation

public struct VoicePTTConfiguration: Equatable, Sendable {
    public var baseURL: URL
    public var headers: [String: String]
    public var maxHoldDuration: TimeInterval {
        didSet { maxHoldDuration = Self.boundedHoldDuration(maxHoldDuration) }
    }

    public init(baseURL: URL, headers: [String: String], maxHoldDuration: TimeInterval = 60.0) {
        self.baseURL = baseURL
        self.headers = headers
        self.maxHoldDuration = Self.boundedHoldDuration(maxHoldDuration)
    }

    private static func boundedHoldDuration(_ duration: TimeInterval) -> TimeInterval {
        duration.isFinite ? max(1.0, duration) : 60.0
    }
}

public enum VoicePTTDeliveryResult: Equatable, Sendable {
    case accepted(action: String)
    case unsupported(statusCode: Int)
    case staleCall(statusCode: Int)
    case busy(code: String)
    case unconfirmed(reason: String)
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
    public var onDeliveryResult: (@MainActor (VoicePTTDeliveryResult) -> Void)?

    private let session: URLSession
    private let ownsSession: Bool
    private var inFlightTask: Task<Void, Never>?
    private var holdTimer: Task<Void, Never>?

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
        holdTimer?.cancel()
        if ownsSession { session.finishTasksAndInvalidate() }
    }

    public func setActiveCall(id: String?) {
        let id = id?.isEmpty == false ? id : nil
        guard id != activeCallID else { return }
        // Cancel against the old ID before rebinding; never leave the old mic open
        // or commit a held turn into the new call.
        cancelTurn()
        activeCallID = id
    }

    public func beginTalking() {
        guard let callID = activeCallID, !isTalking else { return }
        enqueue(action: "begin", callID: callID)
        let duration = configuration.maxHoldDuration
        holdTimer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(duration)) }
            catch { return }
            guard !Task.isCancelled else { return }
            self?.cancelTurn()
        }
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
        holdTimer?.cancel()
        holdTimer = nil
        if let callID { enqueue(action: action, callID: callID) }
        setTalking(false)
    }

    private func enqueue(action: String, callID: String) {
        var request = URLRequest(url: configuration.baseURL.appendingPathComponent("api/voice/ptt"))
        request.httpMethod = "POST"
        request.timeoutInterval = 5
        for (key, value) in configuration.headers { request.setValue(value, forHTTPHeaderField: key) }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONEncoder().encode(["id": callID, "action": action])
        let previousTask = inFlightTask
        // One FIFO across call switches too. Retain this transport until queued
        // terminal requests finish; teardown must not drop a pending cancel/commit.
        // This route is optional: report once, never alert or replay uncertainty.
        inFlightTask = Task {
            await previousTask?.value
            let result: VoicePTTDeliveryResult
            do {
                let (data, response) = try await session.data(for: request, delegate: VoicePTTNoRedirects())
                if let response = response as? HTTPURLResponse {
                    switch response.statusCode {
                    case 200..<300: result = .accepted(action: action)
                    case 404, 405: result = .unsupported(statusCode: response.statusCode)
                    case 409:
                        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                        let code = body?["code"] as? String ?? body?["error"] as? String
                        if let code, ["response_in_progress", "task_unavailable"].contains(code) {
                            result = .busy(code: code)
                        } else {
                            result = .staleCall(statusCode: response.statusCode)
                        }
                    default: result = .unconfirmed(reason: "HTTP \(response.statusCode)")
                    }
                } else {
                    result = .unconfirmed(reason: "Non-HTTP response")
                }
            } catch {
                result = .unconfirmed(reason: "Transport error (\((error as NSError).code))")
            }
            onDeliveryResult?(result)
        }
    }
}
#endif
