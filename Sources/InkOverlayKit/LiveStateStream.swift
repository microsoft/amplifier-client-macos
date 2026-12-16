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

/// Incremental WHATWG Server-Sent Events (`text/event-stream`) parser.
/// Handles arbitrary chunk boundaries, `\r\n`/`\r`/`\n` line endings, comment lines,
/// multi-line `data:` concatenation, `event:`, `id:`, and `retry:`.
public struct SSEParser: Sendable {
    public private(set) var lastEventID: String?
    public private(set) var lastRetryMilliseconds: Int?

    private var pendingUTF8 = Data()
    private var lineBuffer = ""
    private var pendingCR = false
    private var currentEvent: String?
    private var currentDataLines: [String] = []
    private var currentRetry: Int?
    private var sawEventID = false

    public init() {}

    public mutating func feed(_ data: Data) -> [SSEMessage] {
        guard !data.isEmpty else { return [] }
        pendingUTF8.append(data)
        // Peel off up to 3 trailing bytes if a multi-byte UTF-8 sequence is split across chunks.
        let maxTrim = min(3, pendingUTF8.count)
        for trim in 0...maxTrim {
            let prefixCount = pendingUTF8.count - trim
            guard prefixCount > 0 else { break }
            let slice = pendingUTF8.prefix(prefixCount)
            if let chunk = String(data: slice, encoding: .utf8) {
                pendingUTF8 = Data(pendingUTF8.suffix(trim))
                return feed(chunk)
            }
        }
        // Fallback for invalid UTF-8 bytes: decode lossily so stream cannot wedge.
        let lossy = String(decoding: pendingUTF8, as: UTF8.self)
        pendingUTF8.removeAll(keepingCapacity: true)
        return feed(lossy)
    }

    public mutating func feed(_ chunk: String) -> [SSEMessage] {
        var emitted: [SSEMessage] = []
        for scalar in chunk.unicodeScalars {
            if pendingCR {
                pendingCR = false
                if scalar == "\n" { continue }
            }
            if scalar == "\r" {
                pendingCR = true
                if let message = processLine(lineBuffer) { emitted.append(message) }
                lineBuffer.removeAll(keepingCapacity: true)
            } else if scalar == "\n" {
                if let message = processLine(lineBuffer) { emitted.append(message) }
                lineBuffer.removeAll(keepingCapacity: true)
            } else {
                lineBuffer.unicodeScalars.append(scalar)
            }
        }
        return emitted
    }

    public mutating func finish() -> [SSEMessage] {
        var emitted: [SSEMessage] = []
        if !lineBuffer.isEmpty {
            if let message = processLine(lineBuffer) { emitted.append(message) }
            lineBuffer.removeAll(keepingCapacity: false)
        }
        if let message = dispatchCurrentEvent() { emitted.append(message) }
        return emitted
    }

    private mutating func processLine(_ line: String) -> SSEMessage? {
        if line.isEmpty {
            return dispatchCurrentEvent()
        }
        if line.hasPrefix(":") {
            return nil
        }

        let field: String
        let value: String
        if let colon = line.firstIndex(of: ":") {
            field = String(line[..<colon])
            var rest = line[line.index(after: colon)...]
            if rest.first == " " { rest = rest.dropFirst() }
            value = String(rest)
        } else {
            field = line
            value = ""
        }

        switch field {
        case "event":
            currentEvent = value
        case "data":
            currentDataLines.append(value)
        case "id":
            if !value.unicodeScalars.contains("\u{0}") {
                lastEventID = value
                sawEventID = true
            }
        case "retry":
            if !value.isEmpty, value.unicodeScalars.allSatisfy({ $0 >= "0" && $0 <= "9" }), let ms = Int(value) {
                currentRetry = ms
                lastRetryMilliseconds = ms
            }
        default:
            break
        }
        return nil
    }

    private mutating func dispatchCurrentEvent() -> SSEMessage? {
        defer {
            currentEvent = nil
            currentDataLines.removeAll(keepingCapacity: true)
            currentRetry = nil
            sawEventID = false
        }
        guard !currentDataLines.isEmpty else { return nil }
        return SSEMessage(
            id: sawEventID ? lastEventID : lastEventID,
            event: currentEvent,
            data: currentDataLines.joined(separator: "\n"),
            retryMilliseconds: currentRetry
        )
    }
}

public enum LiveStreamEvent: Equatable, Sendable {
    case connected
    case disconnected(reason: String)
    case ink(InkEvent, id: String?)
    case stateUpdate(eventName: String, data: String, id: String?)

    public static func decode(from message: SSEMessage) -> LiveStreamEvent {
        let decoder = InkCodec.makeDecoder()
        if let data = message.data.data(using: .utf8) {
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

    public init(
        url: URL,
        headers: [String: String] = [:],
        initialReconnectDelay: TimeInterval = 0.5,
        maxReconnectDelay: TimeInterval = 15.0,
        backoffMultiplier: Double = 2.0
    ) {
        self.url = url
        self.headers = headers
        self.initialReconnectDelay = max(0.05, initialReconnectDelay)
        self.maxReconnectDelay = max(self.initialReconnectDelay, maxReconnectDelay)
        self.backoffMultiplier = max(1.0, backoffMultiplier)
    }

    public func reconnectDelay(attempt: Int) -> TimeInterval {
        let clampedAttempt = max(0, min(attempt, 30))
        let delay = initialReconnectDelay * pow(backoffMultiplier, Double(clampedAttempt))
        return min(maxReconnectDelay, delay)
    }
}

/// Generic Constellation-portable SSE streaming client using `URLSession.bytes`
/// with bounded exponential backoff reconnect and clean cancellation.
public final class LiveStateStreamClient: @unchecked Sendable {
    private let configuration: LiveStateStreamConfiguration
    private let session: URLSession
    private let lock = NSLock()
    private var task: Task<Void, Never>?

    public init(configuration: LiveStateStreamConfiguration, session: URLSession = .shared) {
        self.configuration = configuration
        self.session = session
    }

    deinit {
        stop()
    }

    public var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return task != nil
    }

    public func start(onEvent: @escaping @Sendable (LiveStreamEvent) -> Void) {
        stop()
        let config = configuration
        let session = self.session
        let worker = Task {
            var attempt = 0
            var lastEventID: String?
            var serverRetryDelay: TimeInterval?

            while !Task.isCancelled {
                var request = URLRequest(url: config.url)
                request.httpMethod = "GET"
                request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
                for (key, value) in config.headers {
                    request.setValue(value, forHTTPHeaderField: key)
                }
                if let lastEventID {
                    request.setValue(lastEventID, forHTTPHeaderField: "Last-Event-ID")
                }

                do {
                    let (bytes, response) = try await session.bytes(for: request)
                    guard let http = response as? HTTPURLResponse else {
                        onEvent(.disconnected(reason: "Non-HTTP response"))
                        throw URLError(.badServerResponse)
                    }
                    guard (200...299).contains(http.statusCode) else {
                        onEvent(.disconnected(reason: "HTTP \(http.statusCode)"))
                        throw URLError(.badServerResponse)
                    }

                    attempt = 0
                    onEvent(.connected)

                    var parser = SSEParser()
                    var chunk = Data()
                    chunk.reserveCapacity(4096)

                    for try await byte in bytes {
                        if Task.isCancelled { break }
                        chunk.append(byte)
                        if byte == 0x0A || byte == 0x0D || chunk.count >= 4096 {
                            let messages = parser.feed(chunk)
                            chunk.removeAll(keepingCapacity: true)
                            if let id = parser.lastEventID { lastEventID = id }
                            if let retry = parser.lastRetryMilliseconds {
                                serverRetryDelay = min(config.maxReconnectDelay, max(config.initialReconnectDelay, Double(retry) / 1000.0))
                            }
                            for message in messages {
                                onEvent(LiveStreamEvent.decode(from: message))
                            }
                        }
                    }

                    if !chunk.isEmpty {
                        for message in parser.feed(chunk) {
                            onEvent(LiveStreamEvent.decode(from: message))
                        }
                    }
                    for message in parser.finish() {
                        onEvent(LiveStreamEvent.decode(from: message))
                    }
                    if !Task.isCancelled {
                        onEvent(.disconnected(reason: "Stream ended"))
                    }
                } catch is CancellationError {
                    break
                } catch {
                    if Task.isCancelled { break }
                    onEvent(.disconnected(reason: error.localizedDescription))
                }

                if Task.isCancelled { break }
                let delay = serverRetryDelay ?? config.reconnectDelay(attempt: attempt)
                attempt += 1
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }

        lock.lock()
        task = worker
        lock.unlock()
    }

    public func stop() {
        lock.lock()
        let current = task
        task = nil
        lock.unlock()
        current?.cancel()
    }
}
