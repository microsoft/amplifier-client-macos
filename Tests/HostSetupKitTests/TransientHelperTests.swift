#if os(macOS)
import XCTest
import Foundation
import Darwin
@testable import HostSetupKit

final class TransientHelperTests: XCTestCase {
    private func directory() throws -> URL {
        let value = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("Amplifier-helper-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: value, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return value
    }
    func testNormalHelperCompletionAndRealProcessGroup() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let log = root.appendingPathComponent("log"); FileManager.default.createFile(atPath: log.path, contents: Data())
        let pid = root.appendingPathComponent("pid")
        XCTAssertEqual(try TransientHelper.run(URL(fileURLWithPath: "/bin/sh"),
            ["-c", "printf '%s' \"$TMPDIR\"; exit 7"], directory: root, log: log, pidFile: pid, timeout: 5), 7)
        XCTAssertEqual(try String(contentsOf: log), root.path)
        let child = Int32(try String(contentsOf: pid).trimmingCharacters(in: .whitespacesAndNewlines))!
        XCTAssertFalse(TransientHelper.groupExists(child))
    }
    func testTimeoutSettlesActualIgnoringChildWithoutTouchingIndependentService() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let unrelated = Process(); unrelated.executableURL = URL(fileURLWithPath: "/bin/sleep"); unrelated.arguments = ["30"]
        try unrelated.run(); defer { if unrelated.isRunning { unrelated.terminate(); unrelated.waitUntilExit() } }
        let log = root.appendingPathComponent("log"); FileManager.default.createFile(atPath: log.path, contents: Data())
        let pid = root.appendingPathComponent("pid")
        let shell = "trap '' TERM; /bin/sh -c 'trap \"\" TERM; while :; do /bin/sleep 1; done' & echo child=$!; wait"
        let started = ProcessInfo.processInfo.systemUptime
        do {
            _ = try TransientHelper.run(URL(fileURLWithPath: "/bin/sh"), ["-c", shell],
                directory: root, log: log, pidFile: pid, timeout: 0.3)
            XCTFail("Expected a bounded unknown result")
        } catch let error as TransientHelper.Unconfirmed {
            XCTAssertTrue(error.timedOut, "Original helper outcome: timedOut=\(error.timedOut), settled=\(error.settled)")
            print("Original helper outcome: timedOut=\(error.timedOut), settled=\(error.settled)")
        }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 10)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.path))
        let leader = Int32(try String(contentsOf: pid).trimmingCharacters(in: .whitespacesAndNewlines))!
        // The owner may conservatively return unsettled at its observation
        // deadline. Reaping an orphan is asynchronous. Observe only; never
        // rerun the helper or send another signal to its released group ID.
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while TransientHelper.groupExists(leader), ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertFalse(TransientHelper.groupExists(leader))
        XCTAssertTrue(unrelated.isRunning)
        let text = try String(contentsOf: log)
        XCTAssertTrue(text.contains("child="))
        let child = Int32(text.split(separator: "\n").first(where: { $0.hasPrefix("child=") })!.dropFirst(6))!
        XCTAssertEqual(kill(child, 0), -1); XCTAssertEqual(errno, ESRCH)
    }
}
#endif
