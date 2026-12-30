import Foundation

public enum ConnectionAction: Equatable, Sendable {
    case pause, resume, forget
}

public protocol CredentialStore: Sendable {
    func read(_ account: String) throws -> String?
    func save(_ token: String, for account: String) throws
    func remove(for account: String) throws
}

public final class CredentialCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var handler: (() -> Void)?

    public init() {}

    public func cancel() {
        lock.lock()
        guard !cancelled else { lock.unlock(); return }
        cancelled = true
        let action = handler
        handler = nil
        lock.unlock()
        action?()
    }

    func setHandler(_ action: @escaping () -> Void) {
        lock.lock()
        if cancelled {
            lock.unlock()
            action()
            return
        }
        handler = action
        lock.unlock()
    }
}

public enum CredentialWork {
    private static let queue = DispatchQueue(
        label: "com.microsoft.amplifier.credentials",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private final class Gate<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Value, Error>?
        private var completed = false
        private var buffered: Result<Value, Error>?

        func install(_ continuation: CheckedContinuation<Value, Error>) -> Bool {
            lock.lock()
            if let buffered {
                completed = true
                lock.unlock()
                continuation.resume(with: buffered)
                return false
            }
            self.continuation = continuation
            lock.unlock()
            return true
        }

        func resolve(_ result: Result<Value, Error>) {
            lock.lock()
            guard !completed else {
                lock.unlock()
                return
            }
            completed = true
            let continuation = self.continuation
            self.continuation = nil
            if continuation == nil {
                buffered = result
            }
            lock.unlock()
            continuation?.resume(with: result)
        }
    }

    /// Executes a potentially blocking credential store call off `@MainActor` and
    /// off Swift's cooperative pool, resuming immediately on task or coordinator
    /// cancellation and discarding any late completion from an abandoned call.
    public static func runOffMain<T: Sendable>(
        cancellation: CredentialCancellation? = nil,
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let gate = Gate<T>()
        cancellation?.setHandler { gate.resolve(.failure(CancellationError())) }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if gate.install(continuation) {
                    queue.async {
                        do { gate.resolve(.success(try work())) }
                        catch { gate.resolve(.failure(error)) }
                    }
                }
            }
        } onCancel: {
            gate.resolve(.failure(CancellationError()))
        }
    }
}

/// Coordinates asynchronous credential reads, writes, and removals for Settings
/// connection actions with monotonic superseded-operation fencing and post-await
/// rechecks of in-flight-delivery and registry invariants.
@MainActor public final class ConnectionCredentialCoordinator {
    public struct Hooks {
        public var isReady: () -> (registryReady: Bool, storageReady: Bool, quitting: Bool)
        public var currentRegistry: () -> ServiceRegistry
        public var hasConnection: (String) -> Bool
        public var requireIdle: (String) throws -> Void
        public var saveRegistry: (ServiceRegistry) throws -> Void
        public var applyConnected: (RegisteredService) -> Void
        public var applyPaused: (RegisteredService) -> Void
        public var applyResumed: (RegisteredService) -> Void
        public var applyForgotten: (String) -> Void

        public init(
            isReady: @escaping () -> (registryReady: Bool, storageReady: Bool, quitting: Bool),
            currentRegistry: @escaping () -> ServiceRegistry,
            hasConnection: @escaping (String) -> Bool,
            requireIdle: @escaping (String) throws -> Void,
            saveRegistry: @escaping (ServiceRegistry) throws -> Void,
            applyConnected: @escaping (RegisteredService) -> Void,
            applyPaused: @escaping (RegisteredService) -> Void,
            applyResumed: @escaping (RegisteredService) -> Void,
            applyForgotten: @escaping (String) -> Void
        ) {
            self.isReady = isReady
            self.currentRegistry = currentRegistry
            self.hasConnection = hasConnection
            self.requireIdle = requireIdle
            self.saveRegistry = saveRegistry
            self.applyConnected = applyConnected
            self.applyPaused = applyPaused
            self.applyResumed = applyResumed
            self.applyForgotten = applyForgotten
        }
    }

    private let store: any CredentialStore
    private let hooks: Hooks
    private var generation: UInt64 = 0
    private var inFlightGenerations = Set<UInt64>()
    private var activeCancellations: [UInt64: CredentialCancellation] = [:]

    public init(store: any CredentialStore, hooks: Hooks) {
        self.store = store
        self.hooks = hooks
    }

    public var hasPendingOperation: Bool {
        inFlightGenerations.contains(generation)
    }

    public func readCredential(for address: String) async throws -> String? {
        try await CredentialWork.runOffMain { [store] in
            try store.read(address)
        }
    }

    public func cancelPending() {
        _ = advanceGeneration()
    }

    public func perform(_ action: ConnectionAction, id: String) async throws {
        switch action {
        case .pause: try pause(id: id)
        case .resume: try await resume(id: id)
        case .forget: try await forget(id: id)
        }
    }

    public func pause(id: String) throws {
        let ready = hooks.isReady()
        guard ready.registryReady, !ready.quitting else { return }
        guard hooks.hasConnection(id),
              let current = hooks.currentRegistry().services.first(where: { $0.id == id }) else { return }
        try hooks.requireIdle(current.address)
        _ = advanceGeneration()
        var next = hooks.currentRegistry()
        var record = current
        record.paused = true
        next.replace(record)
        try hooks.saveRegistry(next)
        hooks.applyPaused(record)
    }

    public func resume(id: String) async throws {
        let ready = hooks.isReady()
        guard ready.registryReady, !ready.quitting else { return }
        guard hooks.hasConnection(id),
              let initial = hooks.currentRegistry().services.first(where: { $0.id == id }) else { return }
        let address = initial.address
        let initialPaused = initial.paused
        try hooks.requireIdle(address)

        let ticket = advanceGeneration()
        inFlightGenerations.insert(ticket)
        defer { finishOperation(ticket) }

        let stored = try await performOffMain(ticket: ticket) { [store] in
            try store.read(address)
        }

        try ensureCurrent(ticket)
        let readyNow = hooks.isReady()
        guard readyNow.registryReady, !readyNow.quitting else { throw CompanionError.uncertain }
        guard hooks.hasConnection(id),
              let current = hooks.currentRegistry().services.first(where: { $0.id == id }),
              current.address == address, current.paused == initialPaused else {
            throw CompanionError.changedService
        }
        try hooks.requireIdle(address)
        guard let stored, !stored.isEmpty else { throw CompanionError.rejected(401) }

        var next = hooks.currentRegistry()
        var record = current
        record.paused = false
        next.replace(record)
        try hooks.saveRegistry(next)
        hooks.applyResumed(record)
    }

    public func forget(id: String) async throws {
        let ready = hooks.isReady()
        guard ready.registryReady, !ready.quitting else { return }
        guard hooks.hasConnection(id),
              let initial = hooks.currentRegistry().services.first(where: { $0.id == id }) else { return }
        let address = initial.address
        try hooks.requireIdle(address)

        let ticket = advanceGeneration()
        inFlightGenerations.insert(ticket)
        defer { finishOperation(ticket) }

        try await performOffMain(ticket: ticket) { [store] in
            try store.remove(for: address)
        }

        try ensureCurrent(ticket)
        let readyNow = hooks.isReady()
        guard readyNow.registryReady, !readyNow.quitting else { throw CompanionError.uncertain }
        guard hooks.hasConnection(id),
              let current = hooks.currentRegistry().services.first(where: { $0.id == id }),
              current.address == address else {
            throw CompanionError.changedService
        }
        try hooks.requireIdle(address)

        var next = hooks.currentRegistry()
        next.remove(id)
        try hooks.saveRegistry(next)
        hooks.applyForgotten(id)
    }

    public func connect(address: String, token: String, name: String) async throws {
        let ready = hooks.isReady()
        guard ready.registryReady, ready.storageReady, !ready.quitting else { throw CompanionError.uncertain }
        let endpoint = try Endpoint(address)
        let initialRegistry = hooks.currentRegistry()
        let saved = initialRegistry.service(address: endpoint.url.absoluteString)
        let account = saved?.address ?? endpoint.url.absoluteString
        try hooks.requireIdle(account)
        var dryRun = initialRegistry
        _ = try dryRun.register(address: account, name: name, reapproved: !token.isEmpty)

        let ticket = advanceGeneration()
        inFlightGenerations.insert(ticket)
        defer { finishOperation(ticket) }

        if !token.isEmpty {
            try await performOffMain(ticket: ticket) { [store] in
                try store.save(token, for: account)
            }
        }
        let stored = try await performOffMain(ticket: ticket) { [store] in
            try store.read(account)
        }

        try ensureCurrent(ticket)
        let readyNow = hooks.isReady()
        guard readyNow.registryReady, readyNow.storageReady, !readyNow.quitting else {
            throw CompanionError.uncertain
        }
        let currentRegistry = hooks.currentRegistry()
        let currentSaved = currentRegistry.service(address: endpoint.url.absoluteString)
        guard currentSaved?.id == saved?.id,
              (currentSaved?.address ?? endpoint.url.absoluteString) == account else {
            throw CompanionError.changedService
        }
        try hooks.requireIdle(account)
        guard let stored, !stored.isEmpty else { throw CompanionError.rejected(401) }

        let effectiveName: String
        if let saved, let currentSaved, name == saved.name, currentSaved.name != saved.name {
            effectiveName = currentSaved.name
        } else {
            effectiveName = name
        }
        var next = currentRegistry
        let record = try next.register(address: account, name: effectiveName, reapproved: !token.isEmpty)
        try hooks.saveRegistry(next)
        hooks.applyConnected(record)
    }

    private func advanceGeneration() -> UInt64 {
        generation &+= 1
        let superseded = activeCancellations
        activeCancellations.removeAll()
        for (_, cancellation) in superseded {
            cancellation.cancel()
        }
        return generation
    }

    private func finishOperation(_ ticket: UInt64) {
        inFlightGenerations.remove(ticket)
        activeCancellations.removeValue(forKey: ticket)
    }

    private func ensureCurrent(_ ticket: UInt64) throws {
        guard !Task.isCancelled, ticket == generation, !hooks.isReady().quitting else {
            throw CancellationError()
        }
    }

    private func performOffMain<T: Sendable>(
        ticket: UInt64,
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try ensureCurrent(ticket)
        let cancellation = CredentialCancellation()
        activeCancellations[ticket] = cancellation
        do {
            let value = try await CredentialWork.runOffMain(cancellation: cancellation, work)
            try ensureCurrent(ticket)
            return value
        } catch {
            try ensureCurrent(ticket)
            throw error
        }
    }
}
