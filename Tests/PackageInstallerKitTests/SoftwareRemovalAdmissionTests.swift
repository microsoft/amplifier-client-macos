#if os(macOS)
import Foundation
import Darwin
import XCTest
import ClientCore
@testable import PackageInstallerKit

/// Exercises protocol completion and the real executable lease on owned files.
/// It never calls the root removal entry point or deletes installed software.
final class SoftwareRemovalAdmissionTests: XCTestCase {
    private struct Subject {
        let root, executable, journal: URL
        let executableBytes, journalBytes: Data
    }
    private func subject() throws -> Subject {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("software-removal-admission-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                              attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("program"), journalFile = root.appendingPathComponent("journal.json")
        let executableBytes = Data("synthetic executable identity".utf8)
        try executableBytes.write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: executable.path)
        var journal = Journal()
        _ = journal.compose(endpoint: "https://host.example", hostIdentity: "synthetic-host",
                            sessionID: "chat", text: "Retained native message")
        try journal.save(to: journalFile)
        return Subject(root: root, executable: executable, journal: journalFile,
                       executableBytes: executableBytes, journalBytes: try Data(contentsOf: journalFile))
    }
    private func assertRetained(_ subject: Subject, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try Data(contentsOf: subject.executable), subject.executableBytes, file: file, line: line)
        XCTAssertEqual(try Data(contentsOf: subject.journal), subject.journalBytes, file: file, line: line)
    }
    private func retainResult(_ subject: Subject, offer: SoftwareRemovalOffer, phase: String,
                              clear: Bool, cleared: Bool) throws -> (URL, Data) {
        let receipt = SoftwareRemoval.Receipt(schemaVersion: 1, kind: "shared-software-removal", id: offer.token,
            uid: offer.uid, bundles: [], phase: phase, clearNativeSettings: clear, settingsCleared: cleared, removed: [])
        let data = try JSONEncoder().encode(receipt)
        let file = subject.root.appendingPathComponent(offer.token + ".json")
        try data.write(to: file)
        return (file, data)
    }

    func testBusyLeaseAfterExactPreserveSettingsCompletionAllowsOnlyANewExplicitIntent() throws {
        let subject = try subject()
        let offer = try SoftwareRemovalOffer(token: String(repeating: "a", count: 32), uid: 501)
        let decision = SoftwareRemovalDecision(offer: offer, confirmed: true)
        try decision.validatePermission(decision.permission())
        let result = try SoftwareRemovalUserResult(data: JSONEncoder().encode(
            SoftwareRemovalUserResult(offer: offer, settingsCleared: false)), offer: offer, decision: decision)
        XCTAssertTrue(result.ready); XCTAssertFalse(result.settingsCleared)

        var running: ExecutableLease? = try ExecutableLease(executable: subject.executable, exclusive: false, owner: getuid())
        try withExtendedLifetime(running) {
            XCTAssertThrowsError(try ExecutableLease(executable: subject.executable, exclusive: true, owner: getuid()))
            try assertRetained(subject)
        }
        let phase = SoftwareRemoval.interruptionPhase(confirmedWithoutCleanup: !decision.clearNativeSettings,
                                                       removalAdmitted: false)
        XCTAssertEqual(phase, "unchanged")
        let (originalFile, originalBytes) = try retainResult(subject, offer: offer, phase: phase, clear: false, cleared: false)
        XCTAssertTrue(SoftwareRemoval.mayBeginAgain(phase: phase))
        try withExtendedLifetime(running) {
            XCTAssertThrowsError(try ExecutableLease(executable: subject.executable, exclusive: true, owner: getuid()),
                                 "A settled unchanged result does not bypass the still-running consumer")
        }
        running = nil

        let next = try SoftwareRemovalOffer(token: String(repeating: "b", count: 32), uid: offer.uid)
        let unconfirmed = SoftwareRemovalDecision(offer: next, confirmed: false)
        XCTAssertThrowsError(try unconfirmed.permission(), "Releasing the lease supplies no new user consent")
        let confirmed = SoftwareRemovalDecision(offer: next, confirmed: true)
        XCTAssertThrowsError(try confirmed.validatePermission(decision.permission()), "Old permission cannot authorize the new intent")
        try confirmed.validatePermission(confirmed.permission())
        let exclusive = try ExecutableLease(executable: subject.executable, exclusive: true, owner: getuid())
        try withExtendedLifetime(exclusive) {
            try exclusive.verifyUnchanged()
            try assertRetained(subject)
            XCTAssertEqual(try Data(contentsOf: originalFile), originalBytes)
        }
    }

    func testUnconfirmedCleanupStaysUnknownAfterTheBusyConsumerExits() throws {
        let subject = try subject()
        let offer = try SoftwareRemovalOffer(token: String(repeating: "c", count: 32), uid: 501)
        let decision = SoftwareRemovalDecision(offer: offer, confirmed: true, clearNativeSettings: true)
        try decision.validatePermission(decision.permission())
        let incomplete = Data("{\"schemaVersion\":1,\"ready\":true}".utf8)
        XCTAssertThrowsError(try SoftwareRemovalUserResult(data: incomplete, offer: offer, decision: decision))
        var running: ExecutableLease? = try ExecutableLease(executable: subject.executable, exclusive: false, owner: getuid())
        try withExtendedLifetime(running) {
            XCTAssertThrowsError(try ExecutableLease(executable: subject.executable, exclusive: true, owner: getuid()))
            try assertRetained(subject)
        }
        let phase = SoftwareRemoval.interruptionPhase(confirmedWithoutCleanup: false, removalAdmitted: false)
        XCTAssertEqual(phase, "unknown")
        let (originalFile, originalBytes) = try retainResult(subject, offer: offer, phase: phase, clear: true, cleared: false)
        running = nil
        let exclusive = try ExecutableLease(executable: subject.executable, exclusive: true, owner: getuid())
        try withExtendedLifetime(exclusive) {
            try exclusive.verifyUnchanged()
            let reopened = try JSONDecoder().decode(SoftwareRemoval.Receipt.self, from: Data(contentsOf: originalFile))
            XCTAssertFalse(SoftwareRemoval.mayBeginAgain(phase: reopened.phase), "An available executable says nothing about uncertain cleanup")
            XCTAssertEqual(try Data(contentsOf: originalFile), originalBytes)
            try assertRetained(subject)
        }
    }

    func testInterruptionAfterExclusiveAdmissionNeverBecomesAnUnchangedRetry() throws {
        let subject = try subject()
        let offer = try SoftwareRemovalOffer(token: String(repeating: "d", count: 32), uid: 501)
        var exclusive: ExecutableLease? = try ExecutableLease(executable: subject.executable, exclusive: true, owner: getuid())
        try withExtendedLifetime(exclusive) {
            try exclusive?.verifyUnchanged()
            XCTAssertThrowsError(try ExecutableLease(executable: subject.executable, exclusive: false, owner: getuid()))
        }
        // Model the durable removing boundary without invoking any deletion.
        // Even intact files cannot prove what an interrupted participant did.
        let phase = SoftwareRemoval.interruptionPhase(confirmedWithoutCleanup: true, removalAdmitted: true)
        XCTAssertEqual(phase, "unknown")
        let (originalFile, originalBytes) = try retainResult(subject, offer: offer, phase: phase, clear: false, cleared: false)
        exclusive = nil
        let reopenedLease = try ExecutableLease(executable: subject.executable, exclusive: true, owner: getuid())
        try withExtendedLifetime(reopenedLease) {
            try reopenedLease.verifyUnchanged()
            let reopened = try JSONDecoder().decode(SoftwareRemoval.Receipt.self, from: Data(contentsOf: originalFile))
            XCTAssertFalse(SoftwareRemoval.mayBeginAgain(phase: reopened.phase))
            XCTAssertEqual(try Data(contentsOf: originalFile), originalBytes)
            try assertRetained(subject)
        }
    }
}
#endif
