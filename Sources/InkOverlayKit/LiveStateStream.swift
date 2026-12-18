import Foundation

public struct SSEMessage: Equatable, Sendable {
    public var id: String?
    public var event: String?
    public var data: String
    public var retryMilliseconds: Int?

    public init(id: String? = nil, event: String? = nil, data: String, retryMilliseconds: Int? = nil) {
        self.id = id
        self.event = event
        self.data = data
        self.retryMilliseconds = retryMilliseconds
    }
}

/// Bounded, byte-oriented SSE parser. Decode UTF-8 only at complete line boundaries,
/// so even one-byte network chunks preserve multi-byte scalars. Oversized frames are
/// discarded through their terminating blank line; EOF never dispatches partial data.
public struct SSEParser: Sendable {
    public static let maximumLineBytes = 256 * 1024
    public static let maximumEventBytes = 1024 * 1024
    public private(set) var lastEventID: String?
    public private(set) var lastRetryMilliseconds: Int?

    private var line = Data()
    private var lineHasBytes = false
    private var pendingCR = false
    private var droppingFrame = false
    private var eventByteCount = 0
    private var currentID: String?
    private var currentEvent: String?
    private var currentDataLines: [String] = []
    private var currentRetry: Int?

    public var bufferedByteCount: Int {
        line.count + currentDataLines.reduce(0) { $0 + $1.utf8.count }
            + (currentID?.utf8.count ?? 0) + (currentEvent?.utf8.count ?? 0)
    }

    public init(lastEventID: String? = nil) { self.lastEventID = lastEventID }

    public mutating func feed(_ data: Data) -> [SSEMessage] {
        var emitted: [SSEMessage] = []
        for byte in data {
            if pendingCR {
                pendingCR = false
                if byte == 0x0A { continue }
            }
            if byte == 0x0D || byte == 0x0A {
                pendingCR = byte == 0x0D
                if let message = completeLine() { emitted.append(message) }
            } else {
                lineHasBytes = true
                if !droppingFrame {
                    eventByteCount += 1
                    if line.count >= Self.maximumLineBytes || eventByteCount > Self.maximumEventBytes {
                        droppingFrame = true
                        line.removeAll(keepingCapacity: false)
                        resetFrame()
                    } else {
                        line.append(byte)
                    }
                }
            }
        }
        return emitted
    }

    public mutating func feed(_ chunk: String) -> [SSEMessage] { feed(Data(chunk.utf8)) }

    /// Disconnect/cancel: retain only the cursor from the last completed block.
    public mutating func finish() -> [SSEMessage] {
        line.removeAll(keepingCapacity: false)
        lineHasBytes = false
        pendingCR = false
        droppingFrame = false
        eventByteCount = 0
        resetFrame()
        return []
    }

    private mutating func resetFrame() {
        currentID = nil
        currentEvent = nil
        currentDataLines.removeAll(keepingCapacity: false)
        currentRetry = nil
    }

    private mutating func completeLine() -> SSEMessage? {
        defer {
            line.removeAll(keepingCapacity: true)
            lineHasBytes = false
        }
        if !lineHasBytes {
            defer {
                droppingFrame = false
                eventByteCount = 0
                resetFrame()
            }
            guard !droppingFrame else { return nil }
            // Cursor/retry changes are committed atomically with the completed block,
            // including id-only blocks. A dropped/incomplete block cannot skip replay.
            if let currentID { lastEventID = currentID }
            if let currentRetry { lastRetryMilliseconds = currentRetry }
            // Even a data-less approval replacement must retire stale buttons.
            guard !currentDataLines.isEmpty || currentEvent == "ink.approval" else { return nil }
            return SSEMessage(id: lastEventID, event: currentEvent,
                              data: currentDataLines.joined(separator: "\n"),
                              retryMilliseconds: currentRetry)
        }
        guard !droppingFrame else { return nil }
        // Count separators too: many empty data lines must not evade the event cap.
        eventByteCount += 1
        guard eventByteCount <= Self.maximumEventBytes else {
            droppingFrame = true
            resetFrame()
            return nil
        }
        let text = String(decoding: line, as: UTF8.self)
        if text.hasPrefix(":") { return nil }
        let field: String
        let value: String
        if let colon = text.firstIndex(of: ":") {
            field = String(text[..<colon])
            var rest = text[text.index(after: colon)...]
            if rest.first == " " { rest = rest.dropFirst() }
            value = String(rest)
        } else {
            field = text
            value = ""
        }
        switch field {
        case "event": currentEvent = value
        case "data": currentDataLines.append(value)
        case "id":
            if !value.utf8.contains(0) { currentID = value }
        case "retry":
            if !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }), let ms = Int(value) {
                currentRetry = min(60_000, max(500, ms))
            }
        default: break
        }
        return nil
    }
}

public enum LiveStreamEvent: Equatable, Sendable {
    case connected
    case disconnected(reason: String)
    case ink(InkEvent, id: String?)
    case stateUpdate(eventName: String, data: String, id: String?)

    public static func decode(from message: SSEMessage) -> LiveStreamEvent {
        let decoder = InkCodec.makeDecoder()
        if message.event == "ink.approval" {
            // The named approval event is authoritative, including malformed
            // replacements. Never retain a previous actionable prompt on failure.
            if let data = message.data.data(using: .utf8),
               var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               object["type"] == nil || object["type"] as? String == "ink.approval" {
                object["type"] = "ink.approval"
                if let injected = try? JSONSerialization.data(withJSONObject: object),
                   let event = try? decoder.decode(InkEvent.self, from: injected) {
                    return .ink(event, id: message.id)
                }
            }
            return .ink(.approval(nil), id: message.id)
        }
        if let data = message.data.data(using: .utf8) {
            // Includes ink.approval (and its explicit null clear). Unknown future
            // frames still fall through to stateUpdate without breaking the stream.
            if let inkEvent = try? decoder.decode(InkEvent.self, from: data) {
                return .ink(inkEvent, id: message.id)
            }
            if let eventName = message.event, eventName.hasPrefix("ink."),
               var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                if object["type"] == nil {
                    object["type"] = eventName
                    if let injected = try? JSONSerialization.data(withJSONObject: object),
                       let inkEvent = try? decoder.decode(InkEvent.self, from: injected) {
                        return .ink(inkEvent, id: message.id)
                    }
                }
            }
        }
        return .stateUpdate(eventName: message.event ?? "message", data: message.data, id: message.id)
    }
}

public struct LiveStateStreamConfiguration: Equatable, Sendable {
    public var url: URL
    public var headers: [String: String]
    public var initialReconnectDelay: TimeInterval
    public var maxReconnectDelay: TimeInterval
    public var backoffMultiplier: Double

    public init(url: URL, headers: [String: String] = [:], initialReconnectDelay: TimeInterval = 0.5,
                maxReconnectDelay: TimeInterval = 15, backoffMultiplier: Double = 2) {
        self.url = url
        self.headers = headers
        self.initialReconnectDelay = initialReconnectDelay
        self.maxReconnectDelay = maxReconnectDelay
        self.backoffMultiplier = backoffMultiplier
    }

    public func reconnectDelay(attempt: Int, serverRetryMilliseconds: Int? = nil) -> TimeInterval {
        let base = serverRetryMilliseconds.map { Double($0) / 1000 } ?? initialReconnectDelay
        let safeBase = base.isFinite ? min(60, max(0.5, base)) : 0.5
        let cap = maxReconnectDelay.isFinite ? min(60, max(safeBase, maxReconnectDelay)) : 60
        let multiplier = backoffMultiplier.isFinite ? min(10, max(1, backoffMultiplier)) : 2
        return min(cap, safeBase * pow(multiplier, Double(max(0, min(attempt, 30)))))
    }
}

/// Task ownership and callback delivery are serialized by one recursive lock. A
/// callback may stop/restart the client; stop waits for any already-running callback
/// and no retired generation can dispatch afterward. Network work never holds it.
public final class LiveStateStreamClient: @unchecked Sendable {
    private let configuration: LiveStateStreamConfiguration
    private let session: URLSession
    private let ownsSession: Bool
    private let lock = NSRecursiveLock()
    private var task: Task<Void, Never>?
    private var generation: UInt64 = 0

    public init(configuration: LiveStateStreamConfiguration, session: URLSession? = nil) {
        self.configuration = configuration
        ownsSession = session == nil
        self.session = session ?? URLSession(configuration: Self.sessionConfiguration())
    }

    public static func sessionConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3600
        config.timeoutIntervalForResource = 86400 * 7
        return config
    }

    public static func isTerminalHTTPStatus(_ status: Int) -> Bool { [204, 401, 403, 404, 405].contains(status) }

    deinit {
        stop()
        if ownsSession { session.invalidateAndCancel() }
    }

    public var isRunning: Bool { lock.withLock { task != nil } }

    public func start(onEvent: @escaping @Sendable (LiveStreamEvent) -> Void) {
        lock.withLock {
            task?.cancel()
            generation &+= 1
            let currentGeneration = generation
            let config = configuration
            let session = self.session
            // Create AND publish under the same lock; stop cannot miss an untracked task.
            task = Task.detached { [weak self] in
                await Self.run(configuration: config, session: session) { [weak self] event in
                    self?.deliver(event, generation: currentGeneration, callback: onEvent)
                }
                self?.finished(generation: currentGeneration)
            }
        }
    }

    public func stop() {
        lock.withLock {
            generation &+= 1
            task?.cancel()
            task = nil
        }
    }

    private func deliver(_ event: LiveStreamEvent, generation expected: UInt64,
                         callback: @Sendable (LiveStreamEvent) -> Void) {
        lock.withLock {
            guard generation == expected, task != nil, !Task.isCancelled else { return }
            callback(event)
        }
    }

    private func finished(generation expected: UInt64) {
        lock.withLock { if generation == expected { task = nil } }
    }

    private static func run(configuration config: LiveStateStreamConfiguration, session: URLSession,
                            emit: @escaping @Sendable (LiveStreamEvent) -> Void) async {
        var attempt = 0
        var lastEventID: String?
        var serverRetry: Int?
        while !Task.isCancelled {
            var request = URLRequest(url: config.url)
            request.timeoutInterval = 3600
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            for (key, value) in config.headers { request.setValue(value, forHTTPHeaderField: key) }
            if let lastEventID { request.setValue(lastEventID, forHTTPHeaderField: "Last-Event-ID") }
            do {
                let (bytes, response) = try await session.bytes(for: request)
                try Task.checkCancellation()
                guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
                if isTerminalHTTPStatus(http.statusCode) {
                    emit(.disconnected(reason: "HTTP \(http.statusCode)"))
                    return
                }
                guard (200...299).contains(http.statusCode) else { throw URLError(.badServerResponse) }
                emit(.connected)
                var parser = SSEParser(lastEventID: lastEventID)
                var chunk = Data()
                for try await byte in bytes {
                    try Task.checkCancellation()
                    chunk.append(byte)
                    if byte == 0x0A || byte == 0x0D || chunk.count >= 4096 {
                        let messages = parser.feed(chunk)
                        chunk.removeAll(keepingCapacity: true)
                        lastEventID = parser.lastEventID
                        if let retry = parser.lastRetryMilliseconds { serverRetry = retry }
                        for message in messages {
                            try Task.checkCancellation()
                            attempt = 0 // A successful connect alone must not defeat backoff.
                            emit(LiveStreamEvent.decode(from: message))
                        }
                    }
                }
                _ = parser.finish() // Discard incomplete EOF; never dispatch a partial frame.
                try Task.checkCancellation()
                emit(.disconnected(reason: "Stream ended"))
            } catch {
                if Task.isCancelled { return }
                emit(.disconnected(reason: error.localizedDescription))
            }
            if Task.isCancelled { return }
            let delay = config.reconnectDelay(attempt: attempt, serverRetryMilliseconds: serverRetry)
            attempt = min(30, attempt + 1)
            do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            catch { return }
        }
    }
}
