#if os(macOS)
import XCTest
import Foundation
import ClientCore
@testable import HostSetupKit

final class InstalledHostLifecycleTests: XCTestCase {
    func testCanonicalLauncherOwnsStartStopAndObservation() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("local-host-test-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("bin"), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        func snapshot(_ running: Bool) throws -> Data {
            try JSONSerialization.data(withJSONObject: [
                "schemaVersion": 1, "ok": running, "status": "current", "root": root.path,
                "home": root.appendingPathComponent("data").path, "version": "0.1.0",
                "launcher": root.appendingPathComponent("bin/amplifier-unified").path,
                "service": ["requested": true, "registered": true, "ready": running,
                            "health": ["ok": running, "service": running ? "running" : "stopped"]],
                "network": ["mode": "retained-loopback-http", "origin": "http://127.0.0.1:8941"]
            ])
        }
        try snapshot(true).write(to: root.appendingPathComponent("running.json"))
        try snapshot(false).write(to: root.appendingPathComponent("stopped.json"))
        try snapshot(false).write(to: root.appendingPathComponent("state.json"))
        // Synthetic installed-owner adapter: the native client only calls the
        // declared public verbs. This starts no host or platform service.
        let script = """
        #!/bin/sh
        cd "$(dirname "$0")/.." || exit 3
        case "$*" in
          --consumer-setup-observe) /bin/cat state.json ;;
          'service start --json') /bin/cp running.json state.json; /bin/echo start >> calls ;;
          'service stop --json') /bin/cp stopped.json state.json; /bin/echo stop >> calls ;;
          *) exit 4 ;;
        esac
        """
        let launcher = root.appendingPathComponent("bin/amplifier-unified")
        try Data(script.utf8).write(to: launcher)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
        let initial = try HostSetupRunner.observeInstalled(at: root)
        XCTAssertTrue(initial.stopped)
        // The installed binding reconstructs a directory URL. Its trailing slash
        // must not make the same canonical on-disk path a different installation.
        let directory = URL(fileURLWithPath: root.path, isDirectory: true)
        XCTAssertEqual(try HostSetupRunner.observeInstalled(at: directory).installation, initial.installation)
        XCTAssertTrue(try HostSetupRunner.service(.start, installation: initial.installation).ready)
        XCTAssertTrue(try HostSetupRunner.service(.start, installation: initial.installation).ready)
        XCTAssertTrue(try HostSetupRunner.service(.stop, installation: initial.installation).stopped)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("calls"), encoding: .utf8), "start\nstop\n")
        let changed = try ManagedLocalInstallation(root: root.path, home: "/different/home", origin: initial.installation.origin)
        XCTAssertThrowsError(try HostSetupRunner.service(.start, installation: changed))
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("calls"), encoding: .utf8), "start\nstop\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: launcher.path)
        XCTAssertThrowsError(try HostSetupRunner.observeInstalled(at: root))
    }
}
#endif
