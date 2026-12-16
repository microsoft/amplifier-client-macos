#if os(macOS)
import Foundation

public struct HostInkBridgeConfiguration: Equatable, Sendable {
    public var baseURL: URL
    public var headers: [String: String]
    public var deviceID: String
    public var windowRegistrationRefreshInterval: TimeInterval

    public init(baseURL: URL, headers: [String: String], deviceID: String = "local",
                windowRegistrationRefreshInterval: TimeInterval = 60) {
        self.baseURL = baseURL
        self.headers = headers
        self.deviceID = deviceID
        self.windowRegistrationRefreshInterval = windowRegistrationRefreshInterval
    }
}

/// Authentication belongs to one attached host, not a redirected destination.
private final class InkHostNoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

/// The dedicated, authenticated native-host stream is the ONLY remote path that
/// may change a control lease. Ordinary wire events cannot enter Edit Ink mode.
@MainActor
public final class HostInkBridge {
    public let configuration: HostInkBridgeConfiguration
    public private(set) var isConnected = false
    public var isRunning: Bool { stream.isRunning }

    private let controller: InkOverlayController
    private let session: URLSession
    private let ownsSession: Bool
    private let stream: LiveStateStreamClient
    private var eventsTask: Task<Void, Never>?
    private var continuation: AsyncStream<LiveStreamEvent>.Continuation?
    private var refreshTask: Task<Void, Never>?
    private var registrationTask: Task<Void, Never>?
    private var generation: UInt64 = 0
    private var registrationGeneration: UInt64 = 0
    private var started = false
    private var registrationRequested = false
    private var refreshRequested = false
    private var lastAttemptedIDs: [Int]?

    /// Inject a session (including URLProtocol fixtures) for both SSE and POSTs.
    /// A supplied session must retain the same trusted-host/no-redirect policy.
    public init(configuration: HostInkBridgeConfiguration, controller: InkOverlayController,
                session: URLSession? = nil) {
        self.configuration = configuration
        self.controller = controller
        self.ownsSession = session == nil
        let session = session ?? URLSession(configuration: LiveStateStreamClient.sessionConfiguration(),
                                             delegate: InkHostNoRedirects(), delegateQueue: nil)
        self.session = session
        self.stream = LiveStateStreamClient(configuration: .init(
            url: configuration.baseURL.appendingPathComponent("api/ink/events"),
            headers: configuration.headers), session: session)
    }

    deinit {
        stream.stop()
        continuation?.finish()
        eventsTask?.cancel()
        refreshTask?.cancel()
        registrationTask?.cancel()
        if ownsSession { session.invalidateAndCancel() }
    }

    public func start() {
        guard !started else { return }
        started = true
        generation &+= 1
        let expected = generation
        let (events, continuation) = AsyncStream<LiveStreamEvent>.makeStream()
        self.continuation = continuation
        // One consumer preserves lease/event ordering across the actor hop.
        eventsTask = Task { [weak self] in
            for await event in events {
                guard !Task.isCancelled, let self, self.generation == expected else { return }
                self.receive(event)
            }
        }
        stream.start { event in continuation.yield(event) }
    }

    public func stop() {
        started = false
        generation &+= 1
        stream.stop()
        continuation?.finish()
        continuation = nil
        eventsTask?.cancel()
        eventsTask = nil
        isConnected = false
        cancelRegistration()
        lastAttemptedIDs = nil
        // Only an explicit retirement of this host releases a stale lease.
        // A network interruption must remain fail-closed and click-through.
        controller.setControlLeaseActive(false)
    }

    private func receive(_ event: LiveStreamEvent) {
        switch event {
        case .connected:
            cancelRegistration()
            isConnected = true
            synchronizeWindows(force: true)
            let interval = configuration.windowRegistrationRefreshInterval
            let seconds = interval.isFinite && interval > 0 ? min(60, max(0.05, interval)) : 60
            refreshTask = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(seconds)) }
                    catch { return }
                    guard let self, self.isConnected else { return }
                    self.synchronizeWindows(force: true)
                }
            }
        case .disconnected:
            isConnected = false
            cancelRegistration()
        case .ink(let inkEvent, _):
            if case .lease(let active) = inkEvent {
                controller.setControlLeaseActive(active)
            } else {
                controller.apply(event: inkEvent)
            }
            synchronizeWindows()
        case .stateUpdate:
            break
        }
    }

    private func cancelRegistration() {
        registrationGeneration &+= 1
        refreshTask?.cancel()
        refreshTask = nil
        registrationTask?.cancel()
        registrationTask = nil
        registrationRequested = false
        refreshRequested = false
    }

    private func synchronizeWindows(force: Bool = false) {
        guard isConnected else { return }
        registrationRequested = true
        refreshRequested = refreshRequested || force
        guard registrationTask == nil else { return }
        let expected = registrationGeneration
        registrationTask = Task { [weak self] in
            // Coalesce a replay burst and use the latest IDs after panel ordering.
            await Task.yield()
            await self?.registerPendingWindows(generation: expected)
        }
    }

    private func registerPendingWindows(generation expected: UInt64) async {
        defer {
            if registrationGeneration == expected { registrationTask = nil }
        }
        while registrationRequested && isConnected && registrationGeneration == expected && !Task.isCancelled {
            registrationRequested = false
            let force = refreshRequested
            refreshRequested = false
            let ids = controller.overlayWindowIDs
            guard force || ids != lastAttemptedIDs else { continue }
            // A refused/missing registration route must not retry on every ink
            // frame. Only a changed list, reconnect or periodic refresh retries.
            lastAttemptedIDs = ids
            var request = URLRequest(url: configuration.baseURL.appendingPathComponent("api/ink/windows"))
            request.httpMethod = "POST"
            request.timeoutInterval = 20
            for (key, value) in configuration.headers { request.setValue(value, forHTTPHeaderField: key) }
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            do {
                request.httpBody = try JSONSerialization.data(withJSONObject: [
                    "windowIds": ids, "deviceId": configuration.deviceID
                ])
                let (_, response) = try await session.data(for: request)
                guard !Task.isCancelled, registrationGeneration == expected, isConnected else { return }
                guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return }
                if controller.overlayWindowIDs != ids { registrationRequested = true }
            } catch {
                // Optional capability: no alerts/logs or immediate HTTP retry loop.
                return
            }
        }
    }
}
#endif