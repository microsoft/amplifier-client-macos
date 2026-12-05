import Foundation
import XCTest
@testable import ClientCore

final class NativeSettingsCleanupTests: XCTestCase {
    private func file(_ name: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                              attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root.appendingPathComponent(name)
    }
    private func service() throws -> RegisteredService {
        var value = try RegisteredService(address: "https://host.example")
        value.hostIdentity = "synthetic-host"
        return value
    }
    private func acceptedJournal() -> Journal {
        var journal = Journal()
        let (reply, _) = journal.enqueue(notificationID: "notice", endpoint: "https://host.example",
            hostIdentity: "synthetic-host", sessionID: "chat", text: "Accepted synthetic reply")
        journal.mark(reply.id, "accepted")
        return journal
    }

    func testAbsentStateAndEmptyModelsPermitOptionalCleanup() throws {
        try NativeSettingsCleanup.validate(journal: nil, dismissals: nil, hasHandoff: false)
        try NativeSettingsCleanup.validate(journal: JSONEncoder().encode(Journal()),
            dismissals: JSONEncoder().encode(SharedDismissals()), hasHandoff: false)
    }

    func testAcceptedReplyAndDismissalRecordsAreEligibleWithoutRewritingThem() throws {
        let journalFile = try file("journal.json"), dismissalFile = try file("dismissals.json")
        let journal = acceptedJournal()
        var dismissals = SharedDismissals()
        let intent = try dismissals.enqueue(DismissalDescriptor(id: "notice", fingerprint: "original", dismissed: false),
                                            service: service())
        dismissals.accepted(intent.requestID)
        try journal.save(to: journalFile); try dismissals.save(to: dismissalFile)
        let originalJournal = try Data(contentsOf: journalFile), originalDismissals = try Data(contentsOf: dismissalFile)
        try NativeSettingsCleanup.validate(journal: originalJournal, dismissals: originalDismissals, hasHandoff: false)
        XCTAssertEqual(try Data(contentsOf: journalFile), originalJournal)
        XCTAssertEqual(try Data(contentsOf: dismissalFile), originalDismissals)
        let retained = try Journal.load(from: journalFile)
        XCTAssertEqual(retained.replies.map(\.id), journal.replies.map(\.id))
        XCTAssertEqual(retained.replies.map(\.status), ["accepted"])
        XCTAssertEqual(try SharedDismissals.load(from: dismissalFile).entries, dismissals.entries)
    }

    func testUnresolvedReplyAmongAcceptedRecordsKeepsOriginalSavedWork() throws {
        let journalFile = try file("journal.json")
        var journal = acceptedJournal()
        let reply = journal.compose(endpoint: "https://host.example", hostIdentity: "synthetic-host",
                                    sessionID: nil, text: "Keep this unsent new chat")
        XCTAssertNotNil(reply.createCommandID)
        for status in ["saved", "unconfirmed", "unknown", "failed", "", "Accepted"] {
            journal.mark(reply.id, status)
            try journal.save(to: journalFile)
            let original = try Data(contentsOf: journalFile)
            XCTAssertThrowsError(try NativeSettingsCleanup.validate(journal: original, dismissals: nil, hasHandoff: false),
                                 "Only the canonical accepted status is terminal")
            XCTAssertEqual(try Data(contentsOf: journalFile), original)
            let retained = try Journal.load(from: journalFile)
            XCTAssertEqual(retained.replies.map(\.id), journal.replies.map(\.id))
            XCTAssertEqual(retained.replies.last?.text, reply.text)
            XCTAssertEqual(retained.replies.last?.createCommandID, reply.createCommandID)
        }
    }

    func testComposerDraftPreventsCleanupEvenWithOnlyAcceptedReplies() throws {
        var journal = acceptedJournal()
        let target = ServiceTarget(service: try service(), hostIdentity: "synthetic-host", sessionID: "chat")
        journal.composerDraft = ComposerDraft(target: target, text: "Unsent editing state")
        let original = try JSONEncoder().encode(journal)
        XCTAssertThrowsError(try NativeSettingsCleanup.validate(journal: original, dismissals: nil, hasHandoff: false))
        XCTAssertEqual(try JSONDecoder().decode(Journal.self, from: original).composerDraft, journal.composerDraft)
    }

    func testPendingDismissalIsNotMadeTerminalByBeingHiddenLocally() throws {
        let service = try service()
        let state = DismissalDescriptor(id: "notice", fingerprint: "original", dismissed: false)
        var dismissals = SharedDismissals()
        let intent = try dismissals.enqueue(state, service: service)
        XCTAssertTrue(dismissals.hidden(state, service: service))
        let pending = try JSONEncoder().encode(dismissals)
        XCTAssertThrowsError(try NativeSettingsCleanup.validate(journal: nil, dismissals: pending, hasHandoff: false))
        XCTAssertFalse(try JSONDecoder().decode(SharedDismissals.self, from: pending).entries[0].accepted)
        dismissals.accepted(intent.requestID)
        try NativeSettingsCleanup.validate(journal: nil, dismissals: JSONEncoder().encode(dismissals), hasHandoff: false)
    }

    func testHandoffBlocksCleanupEvenWhenAllNativeMessagesAreAccepted() throws {
        let original = try JSONEncoder().encode(acceptedJournal())
        XCTAssertThrowsError(try NativeSettingsCleanup.validate(journal: original, dismissals: nil, hasHandoff: true))
        try NativeSettingsCleanup.validate(journal: original, dismissals: nil, hasHandoff: false)
    }

    func testMalformedSavedStateIsRefusedAndNotTreatedAsEmpty() throws {
        let stateFile = try file("unreadable.json")
        for malformed in [Data(), Data("null".utf8), Data("[]".utf8), Data("{}".utf8), Data("{\"replies\":".utf8)] {
            try malformed.write(to: stateFile)
            XCTAssertThrowsError(try NativeSettingsCleanup.validate(journal: Data(contentsOf: stateFile),
                                                                    dismissals: nil, hasHandoff: false))
            XCTAssertThrowsError(try NativeSettingsCleanup.validate(journal: nil,
                dismissals: Data(contentsOf: stateFile), hasHandoff: false))
            XCTAssertEqual(try Data(contentsOf: stateFile), malformed)
        }
    }
}
