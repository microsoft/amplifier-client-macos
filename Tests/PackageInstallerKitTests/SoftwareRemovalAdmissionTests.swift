#if os(macOS)
import Foundation
import Darwin
import XCTest
import ClientCore
import HostProcess
@testable import PackageInstallerKit

/// Exercises protocol completion and the real executable lease on owned files.
/// It never calls the root removal entry point or deletes installed software.
final class SoftwareRemovalAdmissionTests: XCTestCase {
    func testAdmissionDiagnosticIsClosedBoundedAndKeepsThePublicRefusal() throws {
        typealias Failure = SoftwareRemoval.AdmissionFailure
        let publicMessage = "Shared software removal could not confirm the signed apps or current activity. Remaining files are kept."
        let statuses: [Int32?] = [nil, 0, -67050, 13, Int32.min, Int32.max]
        for stage in Failure.Stage.allCases {
            for role in Failure.Role.allCases {
                for status in statuses {
                    let error = Failure(stage: stage, role: role, status: status)
                    let line = try XCTUnwrap(SoftwareRemoval.admissionDiagnostic(error))
                    XCTAssertEqual(error.localizedDescription, publicMessage)
                    XCTAssertLessThan(line.utf8.count, 128)
                    XCTAssertNotNil(line.range(of: "^AmplifierRemovalAdmission stage=[a-zA-Z]+ role=(resource|application|installedHelper)( status=-?[0-9]+)?$", options: .regularExpression))
                    XCTAssertEqual(line.contains(" status="), status != nil)
                    XCTAssertFalse(line.contains("\n"))
                }
            }
        }
    }

    func testAncestorOrdinalsAreBoundedAndMetadataRefusalsHaveNoStatus() throws {
        typealias Failure = SoftwareRemoval.AdmissionFailure
        var ancestor = Failure.Ancestor.bundle
        for expected in ["0", "1", "2", "3", "4", "5", "6", "7", "8plus", "8plus"] {
            let error = Failure(stage: .ancestorOwner, role: .resource, ancestor: ancestor)
            XCTAssertEqual(SoftwareRemoval.admissionDiagnostic(error),
                           "AmplifierRemovalAdmission stage=ancestorOwner role=resource ancestor=" + expected)
            ancestor = ancestor.next
        }
        let failedRead = Failure(stage: .ancestorRead, role: .resource, status: ENOENT, ancestor: .third)
        XCTAssertEqual(SoftwareRemoval.admissionDiagnostic(failedRead),
                       "AmplifierRemovalAdmission stage=ancestorRead role=resource status=2 ancestor=3")
        XCTAssertNotEqual(SoftwareRemoval.admissionDiagnostic(Failure(stage: .realUser, role: .resource)),
                          SoftwareRemoval.admissionDiagnostic(Failure(stage: .effectiveUser, role: .resource)))
    }

    func testAdmissionProjectionNeverFallsBackToArbitraryErrorDetails() {
        let privateText = "/Users/example/private\nteam=PRIVATE token=secret hash=untrusted"
        let errors: [Error] = [
            NSError(domain: privateText, code: 13, userInfo: [NSLocalizedDescriptionKey: privateText]),
            PackageFailure.refused(privateText), PackageFailure.cancelled, SoftwareRemoval.refused
        ]
        for error in errors { XCTAssertNil(SoftwareRemoval.admissionDiagnostic(error)) }
    }

    func testGuardDiagnosticKeepsEveryStageAndRoleClosedWithoutErrorDetails() {
        typealias Diagnostic = SoftwareRemoval.GuardDiagnostic
        XCTAssertEqual(Set(Diagnostic.Stage.allCases.map(\.rawValue)),
                       ["childExchange", "childSettlement", "childDecision", "childExit", "accountFence",
                        "exclusiveLeases", "consumerScan", "leaseIdentity", "bundleIdentity"])
        let privateText = "/Users/example/private\nPID=731947 token=secret"
        let errors: [Error] = [NSError(domain: privateText, code: Int.max,
                                      userInfo: [NSLocalizedDescriptionKey: privateText]),
                               PackageFailure.refused(privateText)]
        for stage in Diagnostic.Stage.allCases {
            for role in Diagnostic.Role.allCases {
                let diagnostic = Diagnostic(stage: stage, role: role)
                let expected = "AmplifierRemovalAdmission stage=\(stage.rawValue) role=\(role.rawValue) status=refused"
                XCTAssertEqual(diagnostic.diagnostic, expected)
                XCTAssertLessThan(expected.utf8.count, 128)
                for error in errors {
                    XCTAssertEqual(SoftwareRemoval.admissionDiagnostic(error, guardDiagnostic: diagnostic), expected)
                    XCTAssertEqual(error.localizedDescription, privateText)
                }
            }
        }
    }

    func testOnlyCurrentConsumerScanStageIncludesScanFacts() {
        typealias Diagnostic = SoftwareRemoval.GuardDiagnostic
        var refusal = amplifier_software_scan_refusal()
        refusal.origin.site = Int32(AMPLIFIER_SCAN_CONSUMER.rawValue)
        refusal.origin.error = EBUSY
        let scan = SoftwareUse.ScanFailure(outcome: .busy, status: EBUSY, refusal: refusal)
        var diagnostic = Diagnostic(stage: .consumerScan, role: .pair)
        diagnostic.scan = scan
        XCTAssertEqual(diagnostic.diagnostic,
                       "AmplifierRemovalAdmission stage=consumerScan role=pair " + scan.diagnostic)
        for stage in Diagnostic.Stage.allCases where stage != .consumerScan {
            var later = Diagnostic(stage: stage, role: .application)
            XCTAssertNil(later.scan, "Replacing the guard must start without facts from an earlier scan")
            later.scan = scan // Even an incorrectly retained snapshot cannot describe another guard.
            XCTAssertEqual(later.diagnostic,
                           "AmplifierRemovalAdmission stage=\(stage.rawValue) role=application status=refused")
            XCTAssertFalse(later.diagnostic.contains("outcome="))
        }
    }

    func testOnlyExclusiveLeaseStageIncludesTheClosedTargetAndLeaseFailure() {
        typealias Diagnostic = SoftwareRemoval.GuardDiagnostic
        typealias Failure = SoftwareUse.LeaseFailure
        XCTAssertEqual(Set(Failure.Stage.allCases.map(\.rawValue)),
                       ["admissionContract", "path", "open", "metadata", "kernelPath",
                        "kernelPathIdentity", "lock", "namedIdentity"])
        for stage in Failure.Stage.allCases {
            for outcome in [Failure.Outcome.busy, .unavailable] {
                let failure = Failure(stage: stage, outcome: outcome)
                let detail = "lease-check=\(stage.rawValue) lease-outcome=\(outcome.rawValue)"
                XCTAssertEqual(failure.diagnostic, detail)
                for role in [Diagnostic.Role.application, .installedHelper] {
                    var diagnostic = Diagnostic(stage: .exclusiveLeases, role: role)
                    diagnostic.lease = failure
                    XCTAssertEqual(diagnostic.diagnostic,
                                   "AmplifierRemovalAdmission stage=exclusiveLeases role=\(role.rawValue) status=refused " + detail)
                    XCTAssertLessThan(diagnostic.diagnostic.utf8.count, 192)
                    XCTAssertNil(diagnostic.diagnostic.rangeOfCharacter(from: .decimalDigits))
                }
            }
        }
        let stale = Failure(stage: .lock, outcome: .busy)
        for stage in Diagnostic.Stage.allCases where stage != .exclusiveLeases {
            var diagnostic = Diagnostic(stage: stage, role: .pair)
            XCTAssertNil(diagnostic.lease)
            diagnostic.lease = stale
            XCTAssertEqual(diagnostic.diagnostic,
                           "AmplifierRemovalAdmission stage=\(stage.rawValue) role=pair status=refused")
            XCTAssertFalse(diagnostic.diagnostic.contains("lease-"))
        }
        var currentScan = Diagnostic(stage: .consumerScan, role: .pair)
        currentScan.scan = SoftwareUse.ScanFailure(outcome: .unavailable, status: EIO,
                                                   refusal: amplifier_software_scan_refusal())
        let scanOnly = currentScan.diagnostic
        currentScan.lease = stale
        XCTAssertEqual(currentScan.diagnostic, scanOnly, "An earlier lease must not contaminate the current scan")
    }

    func testExistingAdmissionFailureTakesPrecedenceAndNilGuardKeepsOldProjection() {
        let original = SoftwareRemoval.AdmissionFailure(stage: .validity, role: .installedHelper, status: -67050)
        let guardDiagnostic = SoftwareRemoval.GuardDiagnostic(stage: .bundleIdentity, role: .installedHelper)
        XCTAssertEqual(SoftwareRemoval.admissionDiagnostic(original, guardDiagnostic: guardDiagnostic),
                       SoftwareRemoval.admissionDiagnostic(original))
        XCTAssertEqual(SoftwareRemoval.admissionDiagnostic(original, guardDiagnostic: nil),
                       SoftwareRemoval.admissionDiagnostic(original))
        for error in [PackageFailure.refused("private details must not become diagnostics"), .cancelled] {
            XCTAssertNil(SoftwareRemoval.admissionDiagnostic(error, guardDiagnostic: nil))
        }
    }

    func testPackageResourceAncestorsKeepTheActualTemporaryDirectorySpelling() throws {
        var alias = stat()
        XCTAssertEqual(lstat("/tmp", &alias), 0)
        XCTAssertEqual(alias.st_mode & S_IFMT, S_IFLNK)
        let name = "software-removal-resource-" + UUID().uuidString
        let root = URL(fileURLWithPath: "/tmp/" + name, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                              attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let bundle = root.appendingPathComponent("Scripts/com.example.component/Resource.app", isDirectory: true)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true,
                                              attributes: [.posixPermissions: 0o700])

        let canonicalRoot = "/private/tmp/" + name
        let paths = try SoftwareRemoval.packageResourceAncestors(bundle.path)
        XCTAssertEqual(paths, [canonicalRoot + "/Scripts/com.example.component/Resource.app",
                               canonicalRoot + "/Scripts/com.example.component", canonicalRoot + "/Scripts",
                               canonicalRoot, "/private/tmp", "/private"])
        XCTAssertEqual(paths.dropFirst(4).first, "/private/tmp", "The PackageKit-depth ancestor must not become the /tmp symlink")
        XCTAssertEqual(try SoftwareRemoval.packageResourceAncestors("/tmp"), ["/private/tmp", "/private"])
        XCTAssertEqual(try SoftwareRemoval.packageResourceAncestors("/private/tmp"), ["/private/tmp", "/private"])
        for path in paths {
            var info = stat()
            XCTAssertEqual(lstat(path, &info), 0)
            XCTAssertEqual(info.st_mode & S_IFMT, S_IFDIR)
        }
    }

    func testPackageResourceAncestorsRefuseAnUnresolvedPath() {
        let missing = "/tmp/software-removal-missing-" + UUID().uuidString + "/Resource.app"
        XCTAssertThrowsError(try SoftwareRemoval.packageResourceAncestors(missing)) { error in
            guard let failure = error as? SoftwareRemoval.AdmissionFailure else {
                return XCTFail("Expected the existing bounded ancestor-read refusal")
            }
            XCTAssertEqual(failure.stage, .ancestorRead)
            XCTAssertEqual(failure.role, .resource)
            XCTAssertEqual(failure.status, ENOENT)
            XCTAssertEqual(failure.ancestor, .bundle)
        }
    }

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
    private func bundleIdentity(_ directory: URL, identifier: String, selectedPath: String,
                                codeHash: String = "synthetic-code-hash") throws -> SoftwareRemoval.BundleIdentity {
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return SoftwareRemoval.BundleIdentity(path: selectedPath, identifier: identifier,
            team: "SYNTHETIC1", codeHash: codeHash, version: "1.2.3", build: "123",
            device: UInt64(info.st_dev), inode: UInt64(info.st_ino))
    }

    func testInterruptedRemovalRequiresBothPhysicalReplacementsAndNewExplicitConsent() throws {
        let subject = try subject()
        let application = subject.root.appendingPathComponent("Synthetic.app", isDirectory: true)
        let installer = subject.root.appendingPathComponent("SyntheticInstaller.app", isDirectory: true)
        func create(_ directory: URL) throws {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                  attributes: [.posixPermissions: 0o700])
        }
        func identities() throws -> [SoftwareRemoval.BundleIdentity] {
            [try bundleIdentity(application, identifier: "com.microsoft.amplifier.macos", selectedPath: SoftwareRemoval.application.path),
             try bundleIdentity(installer, identifier: "com.microsoft.amplifier.online-installer", selectedPath: SoftwareRemoval.helper.path)]
        }
        try create(application); try create(installer)
        let originalBundles = try identities()
        let oldOffer = try SoftwareRemovalOffer(token: String(repeating: "e", count: 32), uid: 501)
        let original = SoftwareRemoval.Receipt(schemaVersion: 1, kind: "shared-software-removal", id: oldOffer.token,
            uid: oldOffer.uid, bundles: originalBundles, phase: "unknown", clearNativeSettings: true,
            settingsCleared: true, removed: [])
        let originalFile = subject.root.appendingPathComponent("original-unknown.json")
        let originalBytes = try JSONEncoder().encode(original)
        try originalBytes.write(to: originalFile)
        let previous = try JSONDecoder().decode(SoftwareRemoval.Receipt.self, from: Data(contentsOf: originalFile))

        // The caller separately authenticates the signed pair. This check uses
        // real temporary directory identities mapped to the fixed logical bundle names;
        // it grants neither signature nor deletion authority.
        XCTAssertFalse(SoftwareRemoval.mayBeginAgain(previous: previous, current: try identities()))
        let differentCode = [try bundleIdentity(application, identifier: "com.microsoft.amplifier.macos", selectedPath: SoftwareRemoval.application.path, codeHash: "different-app-code"),
                             try bundleIdentity(installer, identifier: "com.microsoft.amplifier.online-installer", selectedPath: SoftwareRemoval.helper.path, codeHash: "different-installer-code")]
        XCTAssertFalse(SoftwareRemoval.mayBeginAgain(previous: previous, current: differentCode),
                       "A CDHash change alone does not replace either physical root")

        // Keep the original inodes alive, avoiding reuse during this same-volume replacement.
        try FileManager.default.moveItem(at: application, to: application.appendingPathExtension("previous"))
        XCTAssertFalse(SoftwareRemoval.mayBeginAgain(previous: previous,
            current: [try bundleIdentity(installer, identifier: "com.microsoft.amplifier.online-installer", selectedPath: SoftwareRemoval.helper.path)]), "A missing root cannot be a new installed pair")
        try create(application)
        let onlyApplicationReplaced = try identities()
        XCTAssertEqual(onlyApplicationReplaced[0].device, originalBundles[0].device)
        XCTAssertNotEqual(onlyApplicationReplaced[0].inode, originalBundles[0].inode)
        XCTAssertEqual(onlyApplicationReplaced[1], originalBundles[1])
        XCTAssertFalse(SoftwareRemoval.mayBeginAgain(previous: previous, current: onlyApplicationReplaced))

        try FileManager.default.moveItem(at: installer, to: installer.appendingPathExtension("previous"))
        XCTAssertFalse(SoftwareRemoval.mayBeginAgain(previous: previous,
            current: [try bundleIdentity(application, identifier: "com.microsoft.amplifier.macos", selectedPath: SoftwareRemoval.application.path)]))
        try create(installer)
        let replacement = try identities()
        XCTAssertEqual(replacement[1].device, originalBundles[1].device)
        XCTAssertNotEqual(replacement[1].inode, originalBundles[1].inode)
        XCTAssertTrue(SoftwareRemoval.mayBeginAgain(previous: previous, current: replacement),
                      "Both roots were physically replaced, even though version and signed-code witnesses are unchanged")

        var interrupted = original
        interrupted.phase = "removing"; interrupted.removed = [originalBundles[0].path]
        let interruptedFile = subject.root.appendingPathComponent("original-interrupted.json")
        let interruptedBytes = try JSONEncoder().encode(interrupted)
        try interruptedBytes.write(to: interruptedFile)
        let savedInterruption = try JSONDecoder().decode(SoftwareRemoval.Receipt.self, from: Data(contentsOf: interruptedFile))
        XCTAssertFalse(SoftwareRemoval.mayBeginAgain(previous: savedInterruption, current: onlyApplicationReplaced))
        XCTAssertTrue(SoftwareRemoval.mayBeginAgain(previous: savedInterruption, current: replacement))

        let next = try SoftwareRemovalOffer(token: String(repeating: "f", count: 32), uid: oldOffer.uid)
        XCTAssertNotEqual(next.token, oldOffer.token)
        let notConfirmed = SoftwareRemovalDecision(offer: next, confirmed: false)
        XCTAssertThrowsError(try notConfirmed.permission(), "A new pair is not a new user decision")
        let confirmed = SoftwareRemovalDecision(offer: next, confirmed: true)
        let oldDecision = SoftwareRemovalDecision(offer: oldOffer, confirmed: true, clearNativeSettings: true)
        XCTAssertThrowsError(try confirmed.validatePermission(oldDecision.permission()))
        try confirmed.validatePermission(confirmed.permission())
        XCTAssertFalse(confirmed.clearNativeSettings, "Earlier cleanup consent does not transfer to the new offer")
        XCTAssertEqual(try Data(contentsOf: originalFile), originalBytes)
        XCTAssertEqual(try Data(contentsOf: interruptedFile), interruptedBytes)
        XCTAssertEqual(previous.phase, "unknown")
        XCTAssertTrue(previous.settingsCleared, "The saved original outcome is retained, not repaired or reset")
        try assertRetained(subject)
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
