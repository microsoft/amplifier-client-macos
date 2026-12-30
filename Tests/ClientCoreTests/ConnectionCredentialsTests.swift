import XCTest
import Foundation
@testable import ClientCore

private final class BlockingGate: @unchecked Sendable {
    private let lock = NSLock()
    private var entered = false
    private var waiter: CheckedContinuation<Void, Never>?
    private let releaseSemaphore = DispatchSemaphore(value: 0)
    private var released = false

    func markEnteredAndBlock() {
        lock.lock()
        entered = true
        let continuation = waiter
        waiter = nil
        lock.unlock()
        continuation?.resume()
        releaseSemaphore.wait()
    }

    func waitUntilEntered() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if entered {
                lock.unlock()
                continuation.resume()
            } else {
                waiter = continuation
                lock.unlock()
            }
        }
    }

    func release() {
        lock.lock()
        guard !released else { lock.unlock(); return }
        released = true
        lock.unlock()
        releaseSemaphore.signal()
    }
}

private enum SyntheticKeychainError: Error, Equatable, LocalizedError {
    case denied(String)
    var errorDescription: String? {
        switch self {
        case .denied(let detail): return detail
        }
    }
}

private final class BlockingCredentialStore: CredentialStore, @unchecked Sendable {
    enum Kind: Hashable { case read, save, remove }

    private struct Plan {
        let gate: BlockingGate?
        let error: Error?
        let readOverride: String??
    }

    private let lock = NSLock()
    private var values: [String: String]
    private var plans: [Kind: [Plan]] = [:]
    private(set) var calls: [(kind: Kind, account: String, onMainThread: Bool)] = []

    init(initial: [String: String] = [:]) {
        self.values = initial
    }

    func enqueue(_ kind: Kind, gate: BlockingGate? = nil, error: Error? = nil, readOverride: String?? = nil) {
        lock.lock()
        plans[kind, default: []].append(Plan(gate: gate, error: error, readOverride: readOverride))
        lock.unlock()
    }

    func storedValue(for account: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return values[account]
    }

    func recordedCalls() -> [(kind: Kind, account: String, onMainThread: Bool)] {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    private func nextPlan(for kind: Kind, account: String) -> Plan? {
        lock.lock()
        defer { lock.unlock() }
        calls.append((kind, account, Thread.isMainThread))
        guard var queue = plans[kind], !queue.isEmpty else { return nil }
        let first = queue.removeFirst()
        plans[kind] = queue
        return first
    }

    func read(_ account: String) throws -> String? {
        let plan = nextPlan(for: .read, account: account)
        plan?.gate?.markEnteredAndBlock()
        if let error = plan?.error { throw error }
        if let override = plan?.readOverride { return override }
        lock.lock()
        defer { lock.unlock() }
        return values[account]
    }

    func save(_ token: String, for account: String) throws {
        let plan = nextPlan(for: .save, account: account)
        plan?.gate?.markEnteredAndBlock()
        if let error = plan?.error { throw error }
        lock.lock()
        values[account] = token
        lock.unlock()
    }

    func remove(for account: String) throws {
        let plan = nextPlan(for: .remove, account: account)
        plan?.gate?.markEnteredAndBlock()
        if let error = plan?.error { throw error }
        lock.lock()
        values.removeValue(forKey: account)
        lock.unlock()
    }
}

@MainActor private final class CoordinatorHarness {
    let store: BlockingCredentialStore
    var registryReady = true
    var storageReady = true
    var quitting = false
    var restarting = false
    var failNextSaveRegistry: Error?
    var inFlightEndpoints = Set<String>()
    var registry = ServiceRegistry()
    var connections = Set<String>()
    var savedRegistries: [ServiceRegistry] = []
    var connectedIDs: [String] = []
    var pausedIDs: [String] = []
    var resumedIDs: [String] = []
    var forgottenIDs: [String] = []
    var reportedRollbackFailures: [(account: String, error: Error)] = []
    var onRollbackFailure: ((String, Error) -> Void)?
    var journal = Journal()
    lazy var coordinator = ConnectionCredentialCoordinator(
        store: store,
        hooks: .init(
            isReady: { [unowned self] in (self.registryReady, self.storageReady, self.quitting) },
            currentRegistry: { [unowned self] in self.registry },
            hasConnection: { [unowned self] id in self.connections.contains(id) },
            requireIdle: { [unowned self] address in
                guard !self.restarting else { throw CompanionError.uncertain }
                guard !self.inFlightEndpoints.contains(address) else {
                    throw NSError(domain: "Tempo", code: 3, userInfo: [
                        NSLocalizedDescriptionKey: "Wait for this service's current message delivery to finish."
                    ])
                }
            },
            saveRegistry: { [unowned self] next in
                if let failure = self.failNextSaveRegistry {
                    self.failNextSaveRegistry = nil
                    throw failure
                }
                guard self.registryReady else { throw CompanionError.uncertain }
                self.registry = next
                self.savedRegistries.append(next)
            },
            applyConnected: { [unowned self] record in
                self.connections.insert(record.id)
                self.connectedIDs.append(record.id)
            },
            applyPaused: { [unowned self] record in
                self.pausedIDs.append(record.id)
            },
            applyResumed: { [unowned self] record in
                self.resumedIDs.append(record.id)
            },
            applyForgotten: { [unowned self] id in
                self.connections.remove(id)
                self.forgottenIDs.append(id)
            },
            reportRollbackFailure: { [unowned self] account, error in
                self.reportedRollbackFailures.append((account, error))
                self.onRollbackFailure?(account, error)
            }
        )
    )

    init(initialCredentials: [String: String] = [:]) {
        self.store = BlockingCredentialStore(initial: initialCredentials)
    }

    @discardableResult func seedService(address: String, name: String, paused: Bool = false, workspaceOnly: Bool = false) throws -> RegisteredService {
        var record: RegisteredService
        if workspaceOnly {
            record = try registry.registerWorkspace(address: address, name: name)
        } else {
            record = try registry.register(address: address, name: name, reapproved: false)
        }
        record.paused = paused
        registry.replace(record)
        connections.insert(record.id)
        return record
    }
}

@MainActor final class ConnectionCredentialsTests: XCTestCase {
    private func verifyMainActorResponsive() async {
        var mainTicks = 0
        await Task { @MainActor in mainTicks += 1 }.value
        await Task { @MainActor in mainTicks += 1 }.value
        XCTAssertEqual(mainTicks, 2, "MainActor must remain responsive while Keychain is blocked")
    }

    func testManualConnectRunsSaveAndReadOffMainActorWhileMainActorStaysResponsive() async throws {
        let harness = CoordinatorHarness()
        let existing = try harness.seedService(address: "https://office.example", name: "Office", workspaceOnly: true)
        let saveGate = BlockingGate()
        let readGate = BlockingGate()
        defer { saveGate.release(); readGate.release() }
        harness.store.enqueue(.read) // snapshot prior credential
        harness.store.enqueue(.save, gate: saveGate)
        harness.store.enqueue(.read, gate: readGate) // readback verification

        let connectTask = Task { @MainActor in
            try await harness.coordinator.connect(address: existing.address, token: "synthetic-manual-token", name: "Office")
        }

        await saveGate.waitUntilEntered()
        XCTAssertTrue(harness.coordinator.hasPendingOperation)
        XCTAssertTrue(harness.savedRegistries.isEmpty, "Registry must not update while Keychain save is pending")
        XCTAssertTrue(harness.connectedIDs.isEmpty)
        await verifyMainActorResponsive()
        saveGate.release()

        await readGate.waitUntilEntered()
        XCTAssertTrue(harness.coordinator.hasPendingOperation)
        XCTAssertTrue(harness.savedRegistries.isEmpty, "Registry must not update while Keychain readback is pending")
        XCTAssertTrue(harness.connectedIDs.isEmpty)
        await verifyMainActorResponsive()
        readGate.release()

        try await connectTask.value
        XCTAssertFalse(harness.coordinator.hasPendingOperation)
        XCTAssertEqual(harness.connectedIDs, [existing.id])
        XCTAssertEqual(harness.savedRegistries.count, 1)
        XCTAssertEqual(harness.registry.service(address: existing.address)?.workspaceOnly, false)
        XCTAssertEqual(harness.store.storedValue(for: existing.address), "synthetic-manual-token")
        let calls = harness.store.recordedCalls()
        XCTAssertEqual(calls.map(\.kind), [.read, .save, .read])
        XCTAssertTrue(calls.allSatisfy { !$0.onMainThread }, "All Keychain calls must execute off the main thread")
    }

    func testBrowserPairingCompletionRunsOffMainActorAndRestoresPriorCredentialOnDenial() async throws {
        let harness = CoordinatorHarness(initialCredentials: ["https://office.example": "prior-token"])
        let office = try harness.seedService(address: "https://office.example", name: "Office", paused: false)
        _ = harness.journal.enqueue(notificationID: "n1", endpoint: office.address, hostIdentity: "host-a", sessionID: "chat-1", text: "Keep this reply")

        let readGate = BlockingGate()
        defer { readGate.release() }
        harness.store.enqueue(.read) // snapshot prior-token
        harness.store.enqueue(.save) // write new token
        harness.store.enqueue(.read, gate: readGate, error: SyntheticKeychainError.denied("Keychain access denied"))

        let pairingTask = Task { @MainActor in
            // Simulates browser pairing returning a fresh credential then connecting.
            let issuedCredential = "synthetic-paired-credential"
            try await harness.coordinator.connect(address: office.address, token: issuedCredential, name: office.name)
        }

        await readGate.waitUntilEntered()
        await verifyMainActorResponsive()
        readGate.release()

        do {
            try await pairingTask.value
            XCTFail("Denied Keychain verification must fail")
        } catch let error as SyntheticKeychainError {
            XCTAssertEqual(error, .denied("Keychain access denied"))
        }
        await harness.coordinator.waitUntilSettled(for: office.address)
        XCTAssertFalse(harness.coordinator.hasPendingOperation)
        XCTAssertTrue(harness.savedRegistries.isEmpty, "Failed verification must not overwrite saved registry")
        XCTAssertTrue(harness.connectedIDs.isEmpty)
        XCTAssertEqual(harness.store.storedValue(for: office.address), "prior-token",
                       "Denied Keychain readback must roll back to the prior persistent credential")
        XCTAssertEqual(harness.journal.replies.count, 1, "Saved replies must survive Keychain denial")
        XCTAssertTrue(harness.store.recordedCalls().allSatisfy { !$0.onMainThread })

        // Subsequent approved attempt succeeds cleanly.
        let retryGate = BlockingGate()
        defer { retryGate.release() }
        harness.store.enqueue(.read) // snapshot
        harness.store.enqueue(.save)
        harness.store.enqueue(.read, gate: retryGate)
        let retryTask = Task { @MainActor in
            try await harness.coordinator.connect(address: office.address, token: "synthetic-paired-2", name: office.name)
        }
        await retryGate.waitUntilEntered()
        await verifyMainActorResponsive()
        retryGate.release()
        try await retryTask.value
        XCTAssertEqual(harness.connectedIDs, [office.id])
        XCTAssertEqual(harness.store.storedValue(for: office.address), "synthetic-paired-2")
    }

    func testResumeRunsReadOffMainActorAndHandlesDenialAndMissingCredential() async throws {
        let harness = CoordinatorHarness(initialCredentials: ["https://office.example": "saved-token"])
        let office = try harness.seedService(address: "https://office.example", name: "Office", paused: true)

        // 1. Keychain denial preserves paused state.
        let denyGate = BlockingGate()
        defer { denyGate.release() }
        harness.store.enqueue(.read, gate: denyGate, error: SyntheticKeychainError.denied("User cancelled Keychain"))
        let deniedTask = Task { @MainActor in try await harness.coordinator.resume(id: office.id) }
        await denyGate.waitUntilEntered()
        XCTAssertTrue(harness.coordinator.hasPendingOperation)
        await verifyMainActorResponsive()
        denyGate.release()
        do {
            try await deniedTask.value
            XCTFail("Denied Resume must throw")
        } catch let error as SyntheticKeychainError {
            XCTAssertEqual(error, .denied("User cancelled Keychain"))
        }
        XCTAssertEqual(harness.registry.service(address: office.address)?.paused, true)
        XCTAssertEqual(harness.store.storedValue(for: office.address), "saved-token")
        XCTAssertTrue(harness.resumedIDs.isEmpty)

        // 2. Missing credential rejects with 401 and keeps paused state.
        harness.store.enqueue(.read, readOverride: .some(nil))
        do {
            try await harness.coordinator.resume(id: office.id)
            XCTFail("Missing credential must reject with 401")
        } catch CompanionError.rejected(401) {
            // expected
        }
        XCTAssertEqual(harness.registry.service(address: office.address)?.paused, true)

        // 3. Delayed approval succeeds off-main and unpauses.
        let allowGate = BlockingGate()
        defer { allowGate.release() }
        harness.store.enqueue(.read, gate: allowGate)
        let allowTask = Task { @MainActor in try await harness.coordinator.resume(id: office.id) }
        await allowGate.waitUntilEntered()
        XCTAssertEqual(harness.registry.service(address: office.address)?.paused, true)
        await verifyMainActorResponsive()
        allowGate.release()
        try await allowTask.value
        XCTAssertEqual(harness.registry.service(address: office.address)?.paused, false)
        XCTAssertEqual(harness.resumedIDs, [office.id])
        XCTAssertTrue(harness.store.recordedCalls().allSatisfy { !$0.onMainThread })
    }

    func testConfirmedForgetRunsRemoveOffMainActorAndPreservesStateOnDenial() async throws {
        let harness = CoordinatorHarness(initialCredentials: ["https://office.example": "saved-token"])
        let office = try harness.seedService(address: "https://office.example", name: "Office")
        _ = harness.journal.enqueue(notificationID: "n1", endpoint: office.address, hostIdentity: "host-a", sessionID: "chat-1", text: "Keep this reply")

        // 1. Keychain removal denial preserves registration, connection, and persistent credential.
        let denyGate = BlockingGate()
        defer { denyGate.release() }
        harness.store.enqueue(.remove, gate: denyGate, error: SyntheticKeychainError.denied("Keychain locked"))
        let deniedTask = Task { @MainActor in try await harness.coordinator.forget(id: office.id) }
        await denyGate.waitUntilEntered()
        await verifyMainActorResponsive()
        XCTAssertNotNil(harness.registry.service(address: office.address))
        denyGate.release()
        do {
            try await deniedTask.value
            XCTFail("Denied Forget must fail")
        } catch let error as SyntheticKeychainError {
            XCTAssertEqual(error, .denied("Keychain locked"))
        }
        await harness.coordinator.waitUntilSettled(for: office.address)
        XCTAssertNotNil(harness.registry.service(address: office.address))
        XCTAssertTrue(harness.connections.contains(office.id))
        XCTAssertTrue(harness.forgottenIDs.isEmpty)
        XCTAssertEqual(harness.store.storedValue(for: office.address), "saved-token")

        // 2. Confirmed removal succeeds off-main and preserves saved replies.
        let removeGate = BlockingGate()
        defer { removeGate.release() }
        harness.store.enqueue(.remove, gate: removeGate)
        let forgetTask = Task { @MainActor in try await harness.coordinator.forget(id: office.id) }
        await removeGate.waitUntilEntered()
        XCTAssertTrue(harness.coordinator.hasPendingOperation)
        XCTAssertNotNil(harness.registry.service(address: office.address))
        await verifyMainActorResponsive()
        removeGate.release()
        try await forgetTask.value
        XCTAssertFalse(harness.coordinator.hasPendingOperation)
        XCTAssertNil(harness.registry.service(address: office.address))
        XCTAssertNil(harness.store.storedValue(for: office.address))
        XCTAssertEqual(harness.forgottenIDs, [office.id])
        XCTAssertEqual(harness.journal.replies.count, 1, "Forget must keep saved replies")
        XCTAssertTrue(harness.store.recordedCalls().allSatisfy { !$0.onMainThread })
    }

    func testCancellationWhileBlockedInKeychainReturnsImmediatelyAndRestoresPersistentCredential() async throws {
        // 1a. Connect cancellation during blocked save when previously empty -> rolled back to nil.
        do {
            let harness = CoordinatorHarness()
            let office = try harness.seedService(address: "https://office.example", name: "Office", workspaceOnly: true)
            let saveGate = BlockingGate()
            defer { saveGate.release() }
            harness.store.enqueue(.save, gate: saveGate)
            let task = Task { @MainActor in
                try await harness.coordinator.connect(address: office.address, token: "tok-cancelled", name: "Office")
            }
            await saveGate.waitUntilEntered()
            task.cancel()
            do {
                try await task.value
                XCTFail("Cancelled Connect must throw CancellationError immediately")
            } catch is CancellationError {
                // expected immediately while saveGate is STILL blocked!
            }
            XCTAssertFalse(harness.coordinator.hasPendingOperation)
            saveGate.release()
            await harness.coordinator.waitUntilSettled(for: office.address)
            XCTAssertTrue(harness.savedRegistries.isEmpty)
            XCTAssertTrue(harness.connectedIDs.isEmpty)
            XCTAssertNil(harness.store.storedValue(for: office.address),
                         "Cancelled Connect on previously empty account must roll back to nil")
            XCTAssertEqual(harness.store.recordedCalls().map(\.kind), [.read, .save, .remove],
                           "Cancelled save must roll back without proceeding to readback")
        }

        // 1b. Connect cancellation during blocked save when prior credential existed -> rolled back to priorToken.
        do {
            let harness = CoordinatorHarness(initialCredentials: ["https://office.example": "prior-token"])
            let office = try harness.seedService(address: "https://office.example", name: "Office")
            let saveGate = BlockingGate()
            defer { saveGate.release() }
            harness.store.enqueue(.save, gate: saveGate)
            let task = Task { @MainActor in
                try await harness.coordinator.connect(address: office.address, token: "tok-cancelled-overwrite", name: "Office")
            }
            await saveGate.waitUntilEntered()
            task.cancel()
            do {
                try await task.value
                XCTFail("Cancelled Connect must throw CancellationError immediately")
            } catch is CancellationError {}
            XCTAssertFalse(harness.coordinator.hasPendingOperation)
            saveGate.release()
            await harness.coordinator.waitUntilSettled(for: office.address)
            XCTAssertTrue(harness.savedRegistries.isEmpty)
            XCTAssertTrue(harness.connectedIDs.isEmpty)
            XCTAssertEqual(harness.store.storedValue(for: office.address), "prior-token",
                           "Cancelled Connect must restore the prior persistent credential")
            XCTAssertEqual(harness.store.recordedCalls().map(\.kind), [.read, .save, .save])
        }

        // 1c. Connect cancellation during blocked snapshot read -> never mutates Keychain at all.
        do {
            let harness = CoordinatorHarness(initialCredentials: ["https://office.example": "prior-token"])
            let office = try harness.seedService(address: "https://office.example", name: "Office")
            let snapshotGate = BlockingGate()
            defer { snapshotGate.release() }
            harness.store.enqueue(.read, gate: snapshotGate)
            let task = Task { @MainActor in
                try await harness.coordinator.connect(address: office.address, token: "tok-never-written", name: "Office")
            }
            await snapshotGate.waitUntilEntered()
            task.cancel()
            do {
                try await task.value
                XCTFail("Cancelled Connect during snapshot read must throw CancellationError immediately")
            } catch is CancellationError {}
            snapshotGate.release()
            await harness.coordinator.waitUntilSettled(for: office.address)
            XCTAssertEqual(harness.store.storedValue(for: office.address), "prior-token")
            XCTAssertEqual(harness.store.recordedCalls().map(\.kind), [.read],
                           "Cancelled snapshot read must never proceed to Keychain write")
        }

        // 2. Resume cancellation during blocked read.
        do {
            let harness = CoordinatorHarness(initialCredentials: ["https://office.example": "tok"])
            let office = try harness.seedService(address: "https://office.example", name: "Office", paused: true)
            let readGate = BlockingGate()
            defer { readGate.release() }
            harness.store.enqueue(.read, gate: readGate)
            let task = Task { @MainActor in try await harness.coordinator.resume(id: office.id) }
            await readGate.waitUntilEntered()
            task.cancel()
            do {
                try await task.value
                XCTFail("Cancelled Resume must throw CancellationError immediately")
            } catch is CancellationError {}
            readGate.release()
            await harness.coordinator.waitUntilSettled(for: office.address)
            XCTAssertEqual(harness.registry.service(address: office.address)?.paused, true)
            XCTAssertEqual(harness.store.storedValue(for: office.address), "tok")
            XCTAssertTrue(harness.resumedIDs.isEmpty)
        }

        // 3. Forget cancellation during blocked remove -> restores prior persistent credential!
        do {
            let harness = CoordinatorHarness(initialCredentials: ["https://office.example": "prior-forget-token"])
            let office = try harness.seedService(address: "https://office.example", name: "Office")
            let removeGate = BlockingGate()
            defer { removeGate.release() }
            harness.store.enqueue(.remove, gate: removeGate)
            let task = Task { @MainActor in try await harness.coordinator.forget(id: office.id) }
            await removeGate.waitUntilEntered()
            task.cancel()
            do {
                try await task.value
                XCTFail("Cancelled Forget must throw CancellationError immediately")
            } catch is CancellationError {}
            removeGate.release()
            await harness.coordinator.waitUntilSettled(for: office.address)
            XCTAssertNotNil(harness.registry.service(address: office.address))
            XCTAssertTrue(harness.forgottenIDs.isEmpty)
            XCTAssertEqual(harness.store.storedValue(for: office.address), "prior-forget-token",
                           "Cancelled Forget must restore the removed persistent credential")
            XCTAssertEqual(harness.store.recordedCalls().map(\.kind), [.read, .remove, .save])
        }
    }

    func testSupersededConnectLateCompletionNeverReconnectsOldHostOrClobbersNewChoice() async throws {
        let harness = CoordinatorHarness(initialCredentials: ["https://host-a.example": "prior-host-a"])
        let hostA = try harness.seedService(address: "https://host-a.example", name: "Host A", workspaceOnly: true)
        let hostB = try harness.seedService(address: "https://host-b.example", name: "Host B", workspaceOnly: true)
        let gateA = BlockingGate()
        defer { gateA.release() }
        harness.store.enqueue(.save, gate: gateA)

        let taskA = Task { @MainActor in
            try await harness.coordinator.connect(address: hostA.address, token: "token-a", name: "Host A")
        }
        await gateA.waitUntilEntered()
        XCTAssertTrue(harness.coordinator.hasPendingOperation)

        // Start superseding Connect B on a DIFFERENT account while Connect A is still blocked in Keychain save.
        try await harness.coordinator.connect(address: hostB.address, token: "token-b", name: "Host B")
        XCTAssertEqual(harness.connectedIDs, [hostB.id])
        XCTAssertEqual(harness.registry.service(address: hostB.address)?.workspaceOnly, false)
        XCTAssertEqual(harness.registry.service(address: hostA.address)?.workspaceOnly, true)
        XCTAssertEqual(harness.store.storedValue(for: hostB.address), "token-b")

        // Now release Host A's blocked Keychain call late and wait for its rollback to settle.
        gateA.release()
        do {
            try await taskA.value
            XCTFail("Superseded operation must not succeed")
        } catch is CancellationError {}
        await harness.coordinator.waitUntilSettled(for: hostA.address)

        XCTAssertEqual(harness.connectedIDs, [hostB.id], "Late completion from Host A must not reconnect Host A")
        XCTAssertEqual(harness.registry.service(address: hostA.address)?.workspaceOnly, true)
        XCTAssertEqual(harness.registry.service(address: hostB.address)?.workspaceOnly, false)
        XCTAssertEqual(harness.store.storedValue(for: hostA.address), "prior-host-a",
                       "Superseded Host A must roll back its persistent credential")
        XCTAssertEqual(harness.store.storedValue(for: hostB.address), "token-b")
    }

    func testSameAccountSupersessionSerializesMutationsSoLateOperationNeverClobbersNewCredential() async throws {
        // 1. Connect A blocked in Keychain -> Connect B supersedes A on the SAME account -> A releases late -> B's token wins.
        do {
            let harness = CoordinatorHarness(initialCredentials: ["https://office.example": "initial-token"])
            let office = try harness.seedService(address: "https://office.example", name: "Office", workspaceOnly: true)
            let gateA = BlockingGate()
            defer { gateA.release() }
            harness.store.enqueue(.save, gate: gateA)

            let taskA = Task { @MainActor in
                try await harness.coordinator.connect(address: office.address, token: "token-a-stale", name: "Office")
            }
            await gateA.waitUntilEntered()

            let taskB = Task { @MainActor in
                try await harness.coordinator.connect(address: office.address, token: "token-b-winner", name: "Office")
            }

            // Task A cancels immediately while gateA is still blocked, and MainActor stays responsive while Task B awaits the per-account gate.
            do {
                try await taskA.value
                XCTFail("Superseded Connect A must throw CancellationError immediately")
            } catch is CancellationError {}
            XCTAssertTrue(harness.coordinator.hasPendingOperation, "Superseding Connect B must remain pending while waiting for per-account gate")
            await verifyMainActorResponsive()

            // Release A late: A finishes save, rolls back to initial-token, releases per-account gate -> B writes token-b-winner and commits!
            gateA.release()
            try await taskB.value
            await harness.coordinator.waitUntilSettled(for: office.address)

            XCTAssertFalse(harness.coordinator.hasPendingOperation)
            XCTAssertEqual(harness.connectedIDs, [office.id])
            XCTAssertEqual(harness.registry.service(address: office.address)?.workspaceOnly, false)
            XCTAssertEqual(harness.store.storedValue(for: office.address), "token-b-winner",
                           "Same-account supersession must serialize mutations so late A can never clobber B")
        }

        // 2. Forget A blocked in Keychain -> Connect B supersedes Forget A on the SAME account -> A releases late -> B's token wins.
        do {
            let harness = CoordinatorHarness(initialCredentials: ["https://office.example": "initial-token"])
            let office = try harness.seedService(address: "https://office.example", name: "Office")
            let forgetGate = BlockingGate()
            defer { forgetGate.release() }
            harness.store.enqueue(.remove, gate: forgetGate)

            let forgetTask = Task { @MainActor in
                try await harness.coordinator.forget(id: office.id)
            }
            await forgetGate.waitUntilEntered()

            let connectTask = Task { @MainActor in
                try await harness.coordinator.connect(address: office.address, token: "token-after-forget", name: "Office")
            }

            do {
                try await forgetTask.value
                XCTFail("Superseded Forget must throw CancellationError immediately")
            } catch is CancellationError {}
            await verifyMainActorResponsive()

            forgetGate.release()
            try await connectTask.value
            await harness.coordinator.waitUntilSettled(for: office.address)

            XCTAssertNotNil(harness.registry.service(address: office.address))
            XCTAssertTrue(harness.forgottenIDs.isEmpty)
            XCTAssertEqual(harness.connectedIDs, [office.id])
            XCTAssertEqual(harness.store.storedValue(for: office.address), "token-after-forget",
                           "Late superseded Forget must never delete the newer Connect credential")
        }
    }

    func testSupersededPausePreventsBlockedResumeFromUnpausing() async throws {
        let harness = CoordinatorHarness(initialCredentials: ["https://host-a.example": "token-a"])
        let hostA = try harness.seedService(address: "https://host-a.example", name: "Host A", paused: true)
        let readGate = BlockingGate()
        defer { readGate.release() }
        harness.store.enqueue(.read, gate: readGate)

        let resumeTask = Task { @MainActor in
            try await harness.coordinator.resume(id: hostA.id)
        }
        await readGate.waitUntilEntered()

        // Explicit pause supersedes the pending resume.
        try harness.coordinator.pause(id: hostA.id)
        XCTAssertEqual(harness.pausedIDs, [hostA.id])

        readGate.release()
        do {
            try await resumeTask.value
            XCTFail("Superseded Resume must fail with CancellationError")
        } catch is CancellationError {}
        await harness.coordinator.waitUntilSettled(for: hostA.address)

        XCTAssertEqual(harness.registry.service(address: hostA.address)?.paused, true)
        XCTAssertEqual(harness.store.storedValue(for: hostA.address), "token-a")
        XCTAssertTrue(harness.resumedIDs.isEmpty)
    }

    func testChangedInFlightDeliveryConstraintsAreRecheckedAfterKeychainWaitAndRollBackPersistentCredential() async throws {
        // 1a. Connect rejected when delivery begins while Keychain readback waits (previously empty -> rolled back to nil).
        do {
            let harness = CoordinatorHarness()
            let office = try harness.seedService(address: "https://office.example", name: "Office", workspaceOnly: true)
            let readGate = BlockingGate()
            defer { readGate.release() }
            harness.store.enqueue(.read) // snapshot nil
            harness.store.enqueue(.save)
            harness.store.enqueue(.read, gate: readGate) // readback
            let task = Task { @MainActor in
                try await harness.coordinator.connect(address: office.address, token: "tok", name: "Office")
            }
            await readGate.waitUntilEntered()
            harness.inFlightEndpoints.insert(office.address)
            readGate.release()
            do {
                try await task.value
                XCTFail("Connect must recheck in-flight delivery constraints after Keychain returns")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("message delivery"))
            }
            await harness.coordinator.waitUntilSettled(for: office.address)
            XCTAssertTrue(harness.savedRegistries.isEmpty)
            XCTAssertTrue(harness.connectedIDs.isEmpty)
            XCTAssertNil(harness.store.storedValue(for: office.address),
                         "Refused Connect on previously empty account must roll back Keychain to nil")
        }

        // 1b. Connect rejected when delivery begins while Keychain readback waits (prior credential -> restored).
        do {
            let harness = CoordinatorHarness(initialCredentials: ["https://office.example": "prior-delivery-token"])
            let office = try harness.seedService(address: "https://office.example", name: "Office")
            let readGate = BlockingGate()
            defer { readGate.release() }
            harness.store.enqueue(.read) // snapshot prior-delivery-token
            harness.store.enqueue(.save)
            harness.store.enqueue(.read, gate: readGate) // readback
            let task = Task { @MainActor in
                try await harness.coordinator.connect(address: office.address, token: "tok-new", name: "Office")
            }
            await readGate.waitUntilEntered()
            harness.inFlightEndpoints.insert(office.address)
            readGate.release()
            do {
                try await task.value
                XCTFail("Connect must recheck in-flight delivery constraints after Keychain returns")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("message delivery"))
            }
            await harness.coordinator.waitUntilSettled(for: office.address)
            XCTAssertTrue(harness.savedRegistries.isEmpty)
            XCTAssertTrue(harness.connectedIDs.isEmpty)
            XCTAssertEqual(harness.store.storedValue(for: office.address), "prior-delivery-token",
                           "Refused Connect must restore the prior persistent credential")
        }

        // 2. Resume rejected when delivery begins while Keychain read waits.
        do {
            let harness = CoordinatorHarness(initialCredentials: ["https://office.example": "tok"])
            let office = try harness.seedService(address: "https://office.example", name: "Office", paused: true)
            let readGate = BlockingGate()
            defer { readGate.release() }
            harness.store.enqueue(.read, gate: readGate)
            let task = Task { @MainActor in try await harness.coordinator.resume(id: office.id) }
            await readGate.waitUntilEntered()
            harness.inFlightEndpoints.insert(office.address)
            readGate.release()
            do {
                try await task.value
                XCTFail("Resume must recheck in-flight delivery constraints after Keychain returns")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("message delivery"))
            }
            XCTAssertEqual(harness.registry.service(address: office.address)?.paused, true)
            XCTAssertEqual(harness.store.storedValue(for: office.address), "tok")
            XCTAssertTrue(harness.resumedIDs.isEmpty)
        }

        // 3. Forget rejected when delivery begins while Keychain remove waits -> restores persistent credential!
        do {
            let harness = CoordinatorHarness(initialCredentials: ["https://office.example": "tok-keep-for-delivery"])
            let office = try harness.seedService(address: "https://office.example", name: "Office")
            let removeGate = BlockingGate()
            defer { removeGate.release() }
            harness.store.enqueue(.remove, gate: removeGate)
            let task = Task { @MainActor in try await harness.coordinator.forget(id: office.id) }
            await removeGate.waitUntilEntered()
            harness.inFlightEndpoints.insert(office.address)
            removeGate.release()
            do {
                try await task.value
                XCTFail("Forget must recheck in-flight delivery constraints after Keychain returns")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("message delivery"))
            }
            await harness.coordinator.waitUntilSettled(for: office.address)
            XCTAssertNotNil(harness.registry.service(address: office.address), "In-flight delivery must not lose its service")
            XCTAssertTrue(harness.forgottenIDs.isEmpty)
            XCTAssertEqual(harness.store.storedValue(for: office.address), "tok-keep-for-delivery",
                           "Refused Forget must restore the persistent credential for in-flight delivery")
        }

        // 4. Registry save failure on Connect and Forget restores prior persistent credential.
        do {
            let harness = CoordinatorHarness(initialCredentials: ["https://office.example": "prior-before-disk-fail"])
            let office = try harness.seedService(address: "https://office.example", name: "Office")
            harness.failNextSaveRegistry = NSError(domain: "Disk", code: 28, userInfo: [NSLocalizedDescriptionKey: "Disk full"])
            do {
                try await harness.coordinator.connect(address: office.address, token: "new-token", name: "Office")
                XCTFail("Connect must fail when saveRegistry throws")
            } catch {
                XCTAssertEqual(error.localizedDescription, "Disk full")
            }
            await harness.coordinator.waitUntilSettled(for: office.address)
            XCTAssertEqual(harness.store.storedValue(for: office.address), "prior-before-disk-fail")

            harness.failNextSaveRegistry = NSError(domain: "Disk", code: 28, userInfo: [NSLocalizedDescriptionKey: "Disk full"])
            do {
                try await harness.coordinator.forget(id: office.id)
                XCTFail("Forget must fail when saveRegistry throws")
            } catch {
                XCTAssertEqual(error.localizedDescription, "Disk full")
            }
            await harness.coordinator.waitUntilSettled(for: office.address)
            XCTAssertNotNil(harness.registry.service(address: office.address))
            XCTAssertEqual(harness.store.storedValue(for: office.address), "prior-before-disk-fail")
        }

        // 5. Restart starting while Keychain waits rejects applying changes.
        do {
            let harness = CoordinatorHarness(initialCredentials: ["https://office.example": "tok"])
            let office = try harness.seedService(address: "https://office.example", name: "Office", paused: true)
            let readGate = BlockingGate()
            defer { readGate.release() }
            harness.store.enqueue(.read, gate: readGate)
            let task = Task { @MainActor in try await harness.coordinator.resume(id: office.id) }
            await readGate.waitUntilEntered()
            harness.restarting = true
            readGate.release()
            do {
                try await task.value
                XCTFail("Restarting app must refuse applying stale Resume result")
            } catch CompanionError.uncertain {}
            XCTAssertEqual(harness.registry.service(address: office.address)?.paused, true)
        }
    }

    func testRollbackFailureSurfacesHonestErrorInsteadOfUnchangedNotice() async throws {
        // 1. Awaited rollback failure on post-await Forget refusal surfaces CredentialRollbackError.
        do {
            let harness = CoordinatorHarness(initialCredentials: ["https://office.example": "prior-token"])
            let office = try harness.seedService(address: "https://office.example", name: "Office")
            let removeGate = BlockingGate()
            defer { removeGate.release() }
            harness.store.enqueue(.remove, gate: removeGate)
            harness.store.enqueue(.save, error: SyntheticKeychainError.denied("Keychain locked during restore"))

            let task = Task { @MainActor in try await harness.coordinator.forget(id: office.id) }
            await removeGate.waitUntilEntered()
            harness.inFlightEndpoints.insert(office.address)
            removeGate.release()

            do {
                try await task.value
                XCTFail("Failed rollback must throw CredentialRollbackError")
            } catch let error as CredentialRollbackError {
                XCTAssertTrue(error.localizedDescription.contains("message delivery"))
                XCTAssertTrue(error.localizedDescription.contains("could not be restored"))
                XCTAssertTrue(error.localizedDescription.contains("Keychain locked during restore"))
            }
            await harness.coordinator.waitUntilSettled(for: office.address)
        }

        // 2. Late background rollback failure after Connect cancellation reports via reportRollbackFailure hook.
        do {
            let harness = CoordinatorHarness(initialCredentials: ["https://office.example": "prior-token"])
            let office = try harness.seedService(address: "https://office.example", name: "Office")
            let saveGate = BlockingGate()
            defer { saveGate.release() }
            harness.store.enqueue(.save, gate: saveGate)
            harness.store.enqueue(.save, error: SyntheticKeychainError.denied("Keychain locked during cancel restore"))

            let task = Task { @MainActor in
                try await harness.coordinator.connect(address: office.address, token: "new-token", name: "Office")
            }
            await saveGate.waitUntilEntered()
            task.cancel()
            do {
                try await task.value
                XCTFail("Cancelled Connect must throw CancellationError immediately")
            } catch is CancellationError {}

            let rollbackReported = expectation(description: "Late background rollback failure reported")
            harness.onRollbackFailure = { _, _ in rollbackReported.fulfill() }

            saveGate.release()
            await harness.coordinator.waitUntilSettled(for: office.address)
            await fulfillment(of: [rollbackReported], timeout: 3)
            XCTAssertEqual(harness.reportedRollbackFailures.count, 1)
            XCTAssertEqual(harness.reportedRollbackFailures.first?.account, office.address)
            XCTAssertTrue(harness.reportedRollbackFailures.first?.error.localizedDescription.contains("could not be restored") == true)
        }
    }

    func testUnrelatedRegistryUpdateDuringKeychainWaitIsPreserved() async throws {
        let harness = CoordinatorHarness()
        let hostA = try harness.seedService(address: "https://host-a.example", name: "Host A", workspaceOnly: true)
        let hostB = try harness.seedService(address: "https://host-b.example", name: "Host B", workspaceOnly: false)
        let readGate = BlockingGate()
        defer { readGate.release() }
        harness.store.enqueue(.read) // snapshot
        harness.store.enqueue(.save)
        harness.store.enqueue(.read, gate: readGate) // readback

        let task = Task { @MainActor in
            try await harness.coordinator.connect(address: hostA.address, token: "tok-a", name: hostA.name)
        }
        await readGate.waitUntilEntered()

        // While Host A waits in Keychain, Host B observes its durable host identity.
        XCTAssertNotNil(harness.registry.identify(hostB.id, hostIdentity: "durable-host-b"))
        readGate.release()

        try await task.value
        XCTAssertEqual(harness.registry.service(address: hostA.address)?.workspaceOnly, false)
        XCTAssertEqual(harness.registry.service(address: hostB.address)?.hostIdentity, "durable-host-b",
                       "Applying Host A after Keychain wait must rebuild from current registry, not a stale snapshot")
        XCTAssertEqual(harness.store.storedValue(for: hostA.address), "tok-a")
    }
}
