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
    private var retryTask: Task<Void, Never>?
    private var approvalTasks: [UUID: Task<Void, Never>] = [:]
    private var approvalTaskID: UUID?
    private var generation: UInt64 = 0
    private var registrationGeneration: UInt64 = 0
    private var started = false
    private var hostOwnedItemIDs: Set<String> = []
    private(set) var lastConfirmedWindowIDs: [Int]?
    private var inFlightRegistration: [Int]?
    private var pendingWindowIDs: [Int]?
    private var registrationStopped = false
    private var retryCount = 0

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
        retryTask?.cancel()
        for task in approvalTasks.values { task.cancel() }
        if ownsSession { session.invalidateAndCancel() }
    }

    public func start() {
        guard !started else { return }
        started = true
        generation &+= 1
        let expected = generation
        controller.onRespondApproval = { [weak self] approval, decision in
            self?.respondToApproval(approval, decision: decision)
        }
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
        cancelApprovalTasks()
        controller.onRespondApproval = nil
        controller.apply(event: .approval(nil))
        cancelRegistration()
        lastConfirmedWindowIDs = nil
        // Only an explicit retirement of this host releases a stale lease.
        // A network interruption must remain fail-closed and click-through.
        controller.setControlLeaseActive(false)
    }

    private func receive(_ event: LiveStreamEvent) {
        switch event {
        case .connected:
            cancelRegistration()
            registrationStopped = false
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
            cancelApprovalTasks()
            controller.apply(event: .approval(nil))
        case .ink(let inkEvent, _):
            switch inkEvent {
            case .upsert(let item):
                hostOwnedItemIDs.insert(item.id)
                controller.apply(event: .upsert(item))
            case .remove(let id):
                hostOwnedItemIDs.remove(id)
                controller.apply(event: .remove(id: id))
            case .clear:
                // Reconciliation replaces host ink, never the user's local strokes.
                for id in hostOwnedItemIDs { controller.store.remove(id: id) }
                hostOwnedItemIDs.removeAll()
            case .lease(let active, let generation):
                // MainActor presentation is synchronous: all panels are already
                // click-through before the host can receive this acknowledgment.
                controller.setControlLeaseActive(active)
                if let generation { acknowledgeLease(generation: generation) }
            case .approval(let prompt):
                let revision = controller.approvalRevision
                controller.apply(event: .approval(prompt))
                if controller.approvalRevision != revision {
                    // A sent decision may already be committing on the host.
                    // Retire only its presentation fence, not the URLSession task.
                    approvalTaskID = nil
                }
            default:
                controller.apply(event: inkEvent)
            }
            synchronizeWindows()
        case .stateUpdate:
            break
        }
    }

    private func respondToApproval(_ approval: InkApprovalPrompt, decision: String) {
        guard started, isConnected, controller.pendingApproval == approval,
              ["allow", "deny"].contains(decision), approval.options.contains(decision) else { return }
        guard approvalTaskID == nil else { return }
        let taskID = UUID()
        approvalTaskID = taskID
        let expected = generation
        let revision = controller.approvalRevision
        var request = URLRequest(url: configuration.baseURL.appendingPathComponent("api/ink/approval-respond"))
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        for (key, value) in configuration.headers { request.setValue(value, forHTTPHeaderField: key) }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body = ["sessionId": approval.sessionId, "id": approval.id, "decision": decision]
        if let hash = approval.requestHash { body["expectedRequestHash"] = hash }
        if let scope = approval.approvalScope { body["expectedApprovalScope"] = scope }
        request.httpBody = try? JSONEncoder().encode(body)
        let session = self.session
        approvalTasks[taskID] = Task { [weak self] in
            let status: Int?
            let transportFailed: Bool
            do {
                // Also enforce the trusted-host policy for injected sessions.
                let (_, response) = try await session.data(for: request, delegate: InkHostNoRedirects())
                status = (response as? HTTPURLResponse)?.statusCode
                transportFailed = false
            } catch {
                status = nil
                transportFailed = true
            }
            guard let self else { return }
            self.approvalTasks.removeValue(forKey: taskID)
            guard !Task.isCancelled, self.started, self.generation == expected,
                  self.approvalTaskID == taskID,
                  self.controller.approvalRevision == revision,
                  self.controller.pendingApproval == approval else { return }
            self.approvalTaskID = nil
            if status.map({ (200...299).contains($0) }) == true {
                self.controller.apply(event: .approval(nil))
            } else if status == 409 {
                self.controller.setApprovalSubmissionState(requestID: approval.id, submitting: false,
                    errorMessage: "Request changed or already handled — check Amplifier", responseBlocked: true)
            } else {
                let message: String
                if transportFailed {
                    message = "Could not reach Amplifier — retry or open Amplifier"
                } else if let status {
                    message = "Amplifier rejected the response (HTTP \(status)) — open Amplifier"
                } else {
                    message = "Unexpected response from Amplifier — open Amplifier"
                }
                self.controller.setApprovalSubmissionState(requestID: approval.id, submitting: false,
                    errorMessage: message)
            }
            self.synchronizeWindows()
        }
    }

    private func cancelApprovalTasks() {
        for task in approvalTasks.values { task.cancel() }
        approvalTasks.removeAll()
        approvalTaskID = nil
    }

    private func acknowledgeLease(generation: Int) {
        var request = URLRequest(url: configuration.baseURL.appendingPathComponent("api/ink/lease-ack"))
        request.httpMethod = "POST"
        request.timeoutInterval = 5
        for (key, value) in configuration.headers { request.setValue(value, forHTTPHeaderField: key) }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONEncoder().encode(["generation": generation])
        // Optional on older hosts. No retry or user-facing error on any failure.
        session.dataTask(with: request) { _, _, _ in }.resume()
    }

    private func cancelRegistration() {
        registrationGeneration &+= 1
        refreshTask?.cancel()
        refreshTask = nil
        registrationTask?.cancel()
        registrationTask = nil
        retryTask?.cancel()
        retryTask = nil
        inFlightRegistration = nil
        pendingWindowIDs = nil
        retryCount = 0
    }

    private func synchronizeWindows(force: Bool = false) {
        guard isConnected, !registrationStopped else { return }
        let ids = controller.overlayWindowIDs
        if registrationTask != nil {
            pendingWindowIDs = ids == inFlightRegistration ? nil : ids
            return
        }
        guard force || ids != lastConfirmedWindowIDs || pendingWindowIDs != nil else { return }
        // A failed list stays pending during retry backoff (or until the refresh
        // after exhaustion). Ink frames must not reset the bounded retry budget.
        guard force || ids != pendingWindowIDs else { return }
        pendingWindowIDs = ids
        retryTask?.cancel()
        retryTask = nil
        retryCount = 0
        startRegistration()
    }

    private func startRegistration() {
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
        while let ids = pendingWindowIDs, isConnected, registrationGeneration == expected, !Task.isCancelled {
            pendingWindowIDs = nil
            inFlightRegistration = ids
            var request = URLRequest(url: configuration.baseURL.appendingPathComponent("api/ink/windows"))
            request.httpMethod = "POST"
            request.timeoutInterval = 20
            for (key, value) in configuration.headers { request.setValue(value, forHTTPHeaderField: key) }
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let status: Int?
            do {
                request.httpBody = try JSONSerialization.data(withJSONObject: [
                    "windowIds": ids, "deviceId": configuration.deviceID
                ])
                let (_, response) = try await session.data(for: request)
                status = (response as? HTTPURLResponse)?.statusCode
            } catch {
                status = nil
            }
            guard !Task.isCancelled, registrationGeneration == expected, isConnected else { return }
            inFlightRegistration = nil
            if let status, LiveStateStreamClient.isTerminalHTTPStatus(status) {
                // Optional/unauthorized route: stay quiet, including refreshes,
                // until a new stream connection explicitly probes it again.
                registrationStopped = true
                pendingWindowIDs = nil
                return
            }
            let confirmed = status.map { (200...299).contains($0) } ?? false
            if confirmed {
                lastConfirmedWindowIDs = ids
                retryCount = 0
            }
            // Sample again even on failure. A newer panel list must not be lost
            // behind an unsuccessful in-flight request or delayed retry.
            let latestIDs = controller.overlayWindowIDs
            pendingWindowIDs = latestIDs == ids ? nil : latestIDs
            if pendingWindowIDs != nil {
                retryCount = 0
                continue
            }
            if !confirmed {
                pendingWindowIDs = ids
                if status == nil || status.map({ (500...599).contains($0) }) == true {
                    scheduleRetry(generation: expected)
                }
                return
            }
        }
    }

    private func scheduleRetry(generation expected: UInt64) {
        guard retryCount < 3 else { return }
        retryCount += 1
        retryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) }
            catch { return }
            guard let self, self.isConnected, self.registrationGeneration == expected else { return }
            self.retryTask = nil
            self.startRegistration()
        }
    }
}
#endif