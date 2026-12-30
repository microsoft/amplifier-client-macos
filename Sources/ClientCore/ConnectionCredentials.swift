import Foundation

public enum ConnectionAction: Equatable, Sendable {
    case pause, resume, forget
}

public protocol CredentialStore: Sendable {
    func read(_ account: String) throws -> String?
    func save(_ token: String, for account: String) throws
    func remove(for account: String) throws
}

public struct CredentialRollbackError: Error, LocalizedError, Sendable {
    public let primaryError: Error
    public let rollbackError: Error
    public let message: String

    public init(primaryError: Error, rollbackError: Error, message: String) {
        self.primaryError = primaryError
        self.rollbackError = rollbackError
        self.message = message
    }

    public var errorDescription: String? { message }
}

public final class CredentialCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var handlers: [@Sendable () -> Void] = []

    public init() {}

    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    public func cancel() {
        lock.lock()
        guard !cancelled else { lock.unlock(); return }
        cancelled = true
        let pending = handlers
        handlers.removeAll()
        lock.unlock()
        for action in pending {
            action()
        }
    }

    func addHandler(_ action: @escaping @Sendable () -> Void) {
        lock.lock()
        if cancelled {
            lock.unlock()
            action()
            return
        }
        handlers.append(action)
        lock.unlock()
    }
}

public enum CredentialWork {
    private static let queue = DispatchQueue(
        label: "com.microsoft.amplifier.credentials",
        qos: .userInitiated,
        attributes: .concurrent
    )

    fileprivate final class Gate<Value: Sendable>: @unchecked Sendable {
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

        @discardableResult
        func resolve(_ result: Result<Value, Error>) -> Bool {
            lock.lock()
            guard !completed else {
                lock.unlock()
                return false
            }
            completed = true
            let continuation = self.continuation
            self.continuation = nil
            if continuation == nil {
                buffered = result
            }
            lock.unlock()
            continuation?.resume(with: result)
            return true
        }
    }

    fileprivate static func enqueue(_ work: @escaping @Sendable () -> Void) {
        queue.async(execute: work)
    }

    /// Executes a potentially blocking credential store call off `@MainActor` and
    /// off Swift's cooperative pool, resuming immediately on task or coordinator
    /// cancellation and discarding any late completion from an abandoned call.
    public static func runOffMain<T: Sendable>(
        cancellation: CredentialCancellation? = nil,
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        if cancellation?.isCancelled == true {
            throw CancellationError()
        }
        let gate = Gate<T>()
        cancellation?.addHandler { gate.resolve(.failure(CancellationError())) }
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
            cancellation?.cancel()
            gate.resolve(.failure(CancellationError()))
        }
    }
}

/// Non-blocking FIFO per-account serial gate. Ensures at most one Keychain
/// operation (including any rollback) executes for a given account at a time,
/// while operations on distinct accounts remain independent and waiting callers
/// cancel immediately without blocking `@MainActor`.
private final class AccountGate: @unchecked Sendable {
    final class Lease: @unchecked Sendable {
        private let lock = NSLock()
        private var releaseHandler: (() -> Void)?

        init(_ releaseHandler: @escaping () -> Void) {
            self.releaseHandler = releaseHandler
        }

        func release() {
            lock.lock()
            let handler = releaseHandler
            releaseHandler = nil
            lock.unlock()
            handler?()
        }

        deinit {
            release()
        }
    }

    private final class Waiter: @unchecked Sendable {
        var continuation: CheckedContinuation<Lease, Error>?
        var settledContinuation: CheckedContinuation<Lease, Never>?
        var cancelled = false
    }

    private struct Bucket {
        var locked = false
        var waiters: [Waiter] = []
    }

    private let lock = NSLock()
    private var buckets: [String: Bucket] = [:]

    private func tryAcquireImmediate(account: String) -> Lease? {
        lock.withLock {
            var fastBucket = buckets[account] ?? Bucket()
            guard !fastBucket.locked else { return nil }
            fastBucket.locked = true
            buckets[account] = fastBucket
            return Lease { [weak self] in self?.release(account: account) }
        }
    }

    func acquire(
        account: String,
        cancellation: CredentialCancellation? = nil
    ) async throws -> Lease {
        try Task.checkCancellation()
        if cancellation?.isCancelled == true {
            throw CancellationError()
        }
        if let lease = tryAcquireImmediate(account: account) {
            return lease
        }

        let waiter = Waiter()
        let cancelWaiter: @Sendable () -> Void = { [weak self] in
            self?.cancel(account: account, waiter: waiter)
        }
        cancellation?.addHandler(cancelWaiter)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if waiter.cancelled || Task.isCancelled || cancellation?.isCancelled == true {
                    waiter.cancelled = true
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                var bucket = buckets[account] ?? Bucket()
                if !bucket.locked {
                    bucket.locked = true
                    buckets[account] = bucket
                    lock.unlock()
                    continuation.resume(returning: Lease { [weak self] in self?.release(account: account) })
                    return
                }
                waiter.continuation = continuation
                bucket.waiters.append(waiter)
                buckets[account] = bucket
                lock.unlock()
            }
        } onCancel: {
            cancellation?.cancel()
            cancelWaiter()
        }
    }

    func waitUntilSettled(account: String) async {
        let lease: Lease = await withCheckedContinuation { continuation in
            lock.lock()
            var bucket = buckets[account] ?? Bucket()
            if !bucket.locked {
                lock.unlock()
                continuation.resume(returning: Lease {})
                return
            }
            let waiter = Waiter()
            waiter.settledContinuation = continuation
            bucket.waiters.append(waiter)
            buckets[account] = bucket
            lock.unlock()
        }
        lease.release()
    }

    private func cancel(account: String, waiter: Waiter) {
        lock.lock()
        guard !waiter.cancelled else {
            lock.unlock()
            return
        }
        waiter.cancelled = true
        let continuation = waiter.continuation
        waiter.continuation = nil
        if var bucket = buckets[account] {
            bucket.waiters.removeAll { $0 === waiter }
            if !bucket.locked && bucket.waiters.isEmpty {
                buckets.removeValue(forKey: account)
            } else {
                buckets[account] = bucket
            }
        }
        lock.unlock()
        continuation?.resume(throwing: CancellationError())
    }

    private func release(account: String) {
        lock.lock()
        guard var bucket = buckets[account] else {
            lock.unlock()
            return
        }
        while !bucket.waiters.isEmpty {
            let next = bucket.waiters.removeFirst()
            if next.cancelled { continue }
            if let continuation = next.continuation {
                next.continuation = nil
                buckets[account] = bucket
                lock.unlock()
                continuation.resume(returning: Lease { [weak self] in self?.release(account: account) })
                return
            }
            if let settledContinuation = next.settledContinuation {
                next.settledContinuation = nil
                buckets[account] = bucket
                lock.unlock()
                settledContinuation.resume(returning: Lease { [weak self] in self?.release(account: account) })
                return
            }
        }
        buckets.removeValue(forKey: account)
        lock.unlock()
    }
}

/// Coordinates asynchronous credential reads, writes, and removals for Settings
/// connection actions with monotonic superseded-operation fencing, per-account
/// serialization, snapshot/rollback on cancellation or refusal, and post-await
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
        public var reportRollbackFailure: ((String, Error) -> Void)?

        public init(
            isReady: @escaping () -> (registryReady: Bool, storageReady: Bool, quitting: Bool),
            currentRegistry: @escaping () -> ServiceRegistry,
            hasConnection: @escaping (String) -> Bool,
            requireIdle: @escaping (String) throws -> Void,
            saveRegistry: @escaping (ServiceRegistry) throws -> Void,
            applyConnected: @escaping (RegisteredService) -> Void,
            applyPaused: @escaping (RegisteredService) -> Void,
            applyResumed: @escaping (RegisteredService) -> Void,
            applyForgotten: @escaping (String) -> Void,
            reportRollbackFailure: ((String, Error) -> Void)? = nil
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
            self.reportRollbackFailure = reportRollbackFailure
        }
    }

    private struct ConnectMutationResult: Sendable {
        let prior: String?
        let stored: String
    }

    private let store: any CredentialStore
    private let hooks: Hooks
    private let accountGate = AccountGate()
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

    /// Awaits completion of any in-flight Keychain work and rollback currently
    /// holding the per-account gate for `account`.
    public func waitUntilSettled(for account: String) async {
        await accountGate.waitUntilSettled(account: account)
    }

    public func readCredential(for address: String) async throws -> String? {
        try Task.checkCancellation()
        let cancellation = CredentialCancellation()
        let lease = try await accountGate.acquire(account: address, cancellation: cancellation)
        let value = try await runOffMainWithLease(
            lease: lease,
            cancellation: cancellation
        ) { [store] in
            if cancellation.isCancelled { throw CancellationError() }
            return try store.read(address)
        }
        lease.release()
        return value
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

        let (ticket, cancellation) = beginOperation()
        defer { finishOperation(ticket) }

        let lease = try await acquireAccountLease(for: address, ticket: ticket, cancellation: cancellation)
        let stored = try await runOffMainWithLease(
            lease: lease,
            cancellation: cancellation
        ) { [store] in
            if cancellation.isCancelled { throw CancellationError() }
            return try store.read(address)
        }
        defer { lease.release() }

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
        lease.release()
        hooks.applyResumed(record)
    }

    public func forget(id: String) async throws {
        let ready = hooks.isReady()
        guard ready.registryReady, !ready.quitting else { return }
        guard hooks.hasConnection(id),
              let initial = hooks.currentRegistry().services.first(where: { $0.id == id }) else { return }
        let address = initial.address
        try hooks.requireIdle(address)

        let (ticket, cancellation) = beginOperation()
        defer { finishOperation(ticket) }

        let lease = try await acquireAccountLease(for: address, ticket: ticket, cancellation: cancellation)
        let prior: String? = try await runOffMainWithLease(
            lease: lease,
            cancellation: cancellation,
            onAbandonedResult: { [weak self, store] (prior: String?) in
                guard let prior else { return }
                if let rollbackError = Self.restoreCredential(prior, for: address, in: store) {
                    let combined = Self.makeRollbackError(primary: CancellationError(), rollback: rollbackError)
                    Task { @MainActor [weak self] in
                        self?.hooks.reportRollbackFailure?(address, combined)
                    }
                }
            },
            onAbandonedError: { [weak self] error in
                guard error is CredentialRollbackError else { return }
                Task { @MainActor [weak self] in
                    self?.hooks.reportRollbackFailure?(address, error)
                }
            }
        ) { [store] in
            if cancellation.isCancelled { throw CancellationError() }
            let prior = try store.read(address)
            if cancellation.isCancelled { throw CancellationError() }
            try store.remove(for: address)
            if cancellation.isCancelled {
                if let prior, let rollbackError = Self.restoreCredential(prior, for: address, in: store) {
                    throw Self.makeRollbackError(primary: CancellationError(), rollback: rollbackError)
                }
                throw CancellationError()
            }
            return prior
        }

        do {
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
        } catch {
            if let prior {
                let rollbackError = await runRollbackOffMain(lease: lease) { [store] in
                    try store.save(prior, for: address)
                }
                if let rollbackError {
                    throw Self.makeRollbackError(primary: error, rollback: rollbackError)
                }
            } else {
                lease.release()
            }
            throw error
        }

        lease.release()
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

        let (ticket, cancellation) = beginOperation()
        defer { finishOperation(ticket) }

        let lease = try await acquireAccountLease(for: account, ticket: ticket, cancellation: cancellation)

        if token.isEmpty {
            let stored = try await runOffMainWithLease(
                lease: lease,
                cancellation: cancellation
            ) { [store] in
                if cancellation.isCancelled { throw CancellationError() }
                return try store.read(account)
            }
            defer { lease.release() }

            try ensureCurrent(ticket)
            let record = try commitConnect(
                endpoint: endpoint,
                account: account,
                saved: saved,
                name: name,
                reapproved: false,
                stored: stored
            )
            lease.release()
            hooks.applyConnected(record)
            return
        }

        let result: ConnectMutationResult = try await runOffMainWithLease(
            lease: lease,
            cancellation: cancellation,
            onAbandonedResult: { [weak self, store] (result: ConnectMutationResult) in
                if let rollbackError = Self.restoreCredential(result.prior, for: account, in: store) {
                    let combined = Self.makeRollbackError(primary: CancellationError(), rollback: rollbackError)
                    Task { @MainActor [weak self] in
                        self?.hooks.reportRollbackFailure?(account, combined)
                    }
                }
            },
            onAbandonedError: { [weak self] error in
                guard error is CredentialRollbackError else { return }
                Task { @MainActor [weak self] in
                    self?.hooks.reportRollbackFailure?(account, error)
                }
            }
        ) { [store] in
            if cancellation.isCancelled { throw CancellationError() }
            let prior = try store.read(account)
            if cancellation.isCancelled { throw CancellationError() }
            try store.save(token, for: account)
            if cancellation.isCancelled {
                if let rollbackError = Self.restoreCredential(prior, for: account, in: store) {
                    throw Self.makeRollbackError(primary: CancellationError(), rollback: rollbackError)
                }
                throw CancellationError()
            }
            let stored: String?
            do {
                stored = try store.read(account)
            } catch {
                if let rollbackError = Self.restoreCredential(prior, for: account, in: store) {
                    throw Self.makeRollbackError(primary: error, rollback: rollbackError)
                }
                throw error
            }
            if cancellation.isCancelled {
                if let rollbackError = Self.restoreCredential(prior, for: account, in: store) {
                    throw Self.makeRollbackError(primary: CancellationError(), rollback: rollbackError)
                }
                throw CancellationError()
            }
            guard let stored, !stored.isEmpty else {
                let primary = CompanionError.rejected(401)
                if let rollbackError = Self.restoreCredential(prior, for: account, in: store) {
                    throw Self.makeRollbackError(primary: primary, rollback: rollbackError)
                }
                throw primary
            }
            return ConnectMutationResult(prior: prior, stored: stored)
        }

        let record: RegisteredService
        do {
            try ensureCurrent(ticket)
            record = try commitConnect(
                endpoint: endpoint,
                account: account,
                saved: saved,
                name: name,
                reapproved: true,
                stored: result.stored
            )
        } catch {
            let prior = result.prior
            let rollbackError = await runRollbackOffMain(lease: lease) { [store] in
                if let prior {
                    try store.save(prior, for: account)
                } else {
                    try store.remove(for: account)
                }
            }
            if let rollbackError {
                throw Self.makeRollbackError(primary: error, rollback: rollbackError)
            }
            throw error
        }

        lease.release()
        hooks.applyConnected(record)
    }

    private func commitConnect(
        endpoint: Endpoint,
        account: String,
        saved: RegisteredService?,
        name: String,
        reapproved: Bool,
        stored: String?
    ) throws -> RegisteredService {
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
        let record = try next.register(address: account, name: effectiveName, reapproved: reapproved)
        try hooks.saveRegistry(next)
        return record
    }

    private func beginOperation() -> (ticket: UInt64, cancellation: CredentialCancellation) {
        let ticket = advanceGeneration()
        let cancellation = CredentialCancellation()
        inFlightGenerations.insert(ticket)
        activeCancellations[ticket] = cancellation
        return (ticket, cancellation)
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

    private func acquireAccountLease(
        for account: String,
        ticket: UInt64,
        cancellation: CredentialCancellation
    ) async throws -> AccountGate.Lease {
        try ensureCurrent(ticket)
        let lease = try await accountGate.acquire(account: account, cancellation: cancellation)
        do {
            try ensureCurrent(ticket)
            return lease
        } catch {
            lease.release()
            throw error
        }
    }

    private func runOffMainWithLease<T: Sendable>(
        lease: AccountGate.Lease,
        cancellation: CredentialCancellation,
        onAbandonedResult: (@Sendable (T) -> Void)? = nil,
        onAbandonedError: (@Sendable (Error) -> Void)? = nil,
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        if Task.isCancelled || cancellation.isCancelled {
            lease.release()
            throw CancellationError()
        }
        let gate = CredentialWork.Gate<T>()
        cancellation.addHandler { gate.resolve(.failure(CancellationError())) }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if gate.install(continuation) {
                    CredentialWork.enqueue {
                        do {
                            let value = try work()
                            if !gate.resolve(.success(value)) {
                                onAbandonedResult?(value)
                                lease.release()
                            }
                        } catch {
                            if !gate.resolve(.failure(error)) {
                                onAbandonedError?(error)
                            }
                            lease.release()
                        }
                    }
                } else {
                    lease.release()
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    private func runRollbackOffMain(
        lease: AccountGate.Lease,
        restore: @escaping @Sendable () throws -> Void
    ) async -> Error? {
        await withCheckedContinuation { continuation in
            CredentialWork.enqueue {
                let rollbackError: Error?
                do {
                    try restore()
                    rollbackError = nil
                } catch {
                    rollbackError = error
                }
                lease.release()
                continuation.resume(returning: rollbackError)
            }
        }
    }

    private nonisolated static func restoreCredential(
        _ prior: String?,
        for account: String,
        in store: any CredentialStore
    ) -> Error? {
        do {
            if let prior {
                try store.save(prior, for: account)
            } else {
                try store.remove(for: account)
            }
            return nil
        } catch {
            return error
        }
    }

    private nonisolated static func makeRollbackError(
        primary: Error,
        rollback: Error
    ) -> CredentialRollbackError {
        let message: String
        if primary is CancellationError {
            message = "Operation cancelled, but the previous Keychain credential could not be restored (\(rollback.localizedDescription)). Check Connection settings before reconnecting."
        } else {
            message = "\(primary.localizedDescription) The previous Keychain credential could not be restored (\(rollback.localizedDescription)). Check Connection settings before reconnecting."
        }
        return CredentialRollbackError(primaryError: primary, rollbackError: rollback, message: message)
    }
}
