#if os(macOS)
import XCTest
import Foundation
import ClientCore
@testable import HostSetupKit

final class InstalledHostLifecycleTests: XCTestCase {
    func testCanonicalLauncherOwnsStartStopAndObservation() throws {
        try exerciseLifecycle("amplifier")
    }
    func testRetainedLegacyLauncherOwnsTheSameLifecycle() throws {
        try exerciseLifecycle("amplifier-unified")
    }
    private func exerciseLifecycle(_ name: String) throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("local-host-test-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("bin"), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        func snapshot(_ running: Bool) throws -> Data {
            try JSONSerialization.data(withJSONObject: [
                "schemaVersion": 1, "ok": running, "status": "current", "root": root.path,
                "home": root.appendingPathComponent("data").path, "version": "0.1.0",
                "launcher": root.appendingPathComponent("bin/" + name).path,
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
          'service status --json') /bin/cat state.json ;;
          'channel --json')
            /bin/echo "$*" >> channel-calls
            if test -f refuse-channel; then exit 17; fi
            /bin/cat channel.json
            if test -f change-installation; then /bin/cp changed.json state.json; fi ;;
          'update --check --json') /bin/echo check >> maintenance-calls; /bin/cat check.json ;;
          'update --json --request-id '*) /bin/echo "$4" >> maintenance-calls; /bin/cat command.json ;;
          *) exit 4 ;;
        esac
        """
        let launcher = root.appendingPathComponent("bin/" + name)
        try Data(script.utf8).write(to: launcher)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
        let record = root.appendingPathComponent("consumer-installation.json")
        try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "kind": "packaged-posix-host",
            "phase": "complete", "root": root.path, "launcher": launcher.path]).write(to: record)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: record.path)
        let other = root.appendingPathComponent("bin/" + (name == "amplifier" ? "amplifier-unified" : "amplifier"))
        try Data("#!/bin/sh\nexit 88\n".utf8).write(to: other)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: other.path)
        XCTAssertTrue(HostSetupRunner.installationExists(at: root))
        let initial = try HostSetupRunner.observeInstalled(at: root)
        XCTAssertTrue(initial.stopped)
        XCTAssertEqual(initial.launcher, launcher)
        let preference = try JSONSerialization.data(withJSONObject: ["ok": true, "status": "observed", "channel": "preview", "message": "preview"])
        try preference.write(to: root.appendingPathComponent("channel.json"))
        let stoppedState = try Data(contentsOf: root.appendingPathComponent("state.json"))
        XCTAssertEqual(try HostSetupRunner.channel(installation: initial.installation), preference)
        XCTAssertEqual(try SavedUpdateChannel(data: preference, installation: initial.installation, target: "darwin-aarch64").channel, "preview")
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("state.json")), stoppedState)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("calls").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("maintenance-calls").path))
        // The installed binding reconstructs a directory URL. Its trailing slash
        // must not make the same canonical on-disk path a different installation.
        let directory = URL(fileURLWithPath: root.path, isDirectory: true)
        XCTAssertEqual(try HostSetupRunner.observeInstalled(at: directory).installation, initial.installation)
        XCTAssertTrue(try HostSetupRunner.service(.start, installation: initial.installation).ready)
        XCTAssertTrue(try HostSetupRunner.service(.start, installation: initial.installation).ready)
        XCTAssertEqual(try HostSetupRunner.channel(installation: initial.installation), preference)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("channel-calls"), encoding: .utf8),
                       "channel --json\nchannel --json\n")
        let observed = try InstalledMaintenance(data: HostSetupRunner.maintenance(installation: initial.installation))
        // Admission reads the installed owner now, not the earlier stopped
        // observation used by menu/Settings presentation.
        XCTAssertTrue(observed.ready)
        let update = InstalledMaintenanceRequest(installation: initial.installation)
        let command: [String: Any] = ["ok": true, "id": update.id, "action": "updates.install",
            "status": "accepted", "accepted": true, "completed": false]
        try JSONSerialization.data(withJSONObject: command).write(to: root.appendingPathComponent("command.json"))
        var check = command; check["action"] = "updates.check"
        try JSONSerialization.data(withJSONObject: check).write(to: root.appendingPathComponent("check.json"))
        let checked = try HostSetupRunner.maintenance(installation: initial.installation, check: true)
        XCTAssertEqual(try InstalledMaintenanceRequest.result(checked, action: "updates.check"), "accepted")
        let receipt = try HostSetupRunner.maintenance(installation: initial.installation, request: update)
        XCTAssertEqual(try update.readResult(receipt), "accepted")
        // Observing the original request does not submit another effect.
        _ = try HostSetupRunner.maintenance(installation: initial.installation)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("maintenance-calls"), encoding: .utf8), "check\n" + update.id + "\n")
        XCTAssertTrue(try HostSetupRunner.service(.stop, installation: initial.installation).stopped)
        let stopped = try InstalledMaintenance(data: HostSetupRunner.maintenance(installation: initial.installation))
        XCTAssertFalse(stopped.ready, "A previous ready observation must not admit work after the owner stops")
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("maintenance-calls"), encoding: .utf8), "check\n" + update.id + "\n")
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("calls"), encoding: .utf8), "start\nstop\n")
        try Data().write(to: root.appendingPathComponent("refuse-channel"))
        XCTAssertThrowsError(try HostSetupRunner.channel(installation: initial.installation))
        try FileManager.default.removeItem(at: root.appendingPathComponent("refuse-channel"))
        var changedState = try XCTUnwrap(JSONSerialization.jsonObject(with: stoppedState) as? [String: Any])
        changedState["home"] = root.appendingPathComponent("replacement-data").path
        try JSONSerialization.data(withJSONObject: changedState).write(to: root.appendingPathComponent("changed.json"))
        try Data().write(to: root.appendingPathComponent("change-installation"))
        XCTAssertThrowsError(try HostSetupRunner.channel(installation: initial.installation))
        try FileManager.default.removeItem(at: root.appendingPathComponent("change-installation"))
        try stoppedState.write(to: root.appendingPathComponent("state.json"))
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("calls"), encoding: .utf8), "start\nstop\n")
        let changed = try ManagedLocalInstallation(root: root.path, home: "/different/home", origin: initial.installation.origin)
        XCTAssertThrowsError(try HostSetupRunner.service(.start, installation: changed))
        XCTAssertThrowsError(try HostSetupRunner.maintenance(installation: changed))
        XCTAssertThrowsError(try HostSetupRunner.maintenance(installation: changed, check: true))
        XCTAssertThrowsError(try HostSetupRunner.maintenance(installation: changed, request: update))
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("maintenance-calls"), encoding: .utf8), "check\n" + update.id + "\n")
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("calls"), encoding: .utf8), "start\nstop\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: launcher.path)
        XCTAssertThrowsError(try HostSetupRunner.observeInstalled(at: root))
    }

    func testMissingOrUnownedRecordNeverSelectsAnotherCommand() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("local-host-record-test-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("bin"),
            withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        for name in ["amplifier", "amplifier-unified"] {
            let file = root.appendingPathComponent("bin/" + name)
            try Data("#!/bin/sh\nexit 99\n".utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        }
        let record = root.appendingPathComponent("consumer-installation.json")
        XCTAssertFalse(HostSetupRunner.installationExists(at: root))
        XCTAssertThrowsError(try HostSetupRunner.installedLauncher(root))
        let value: [String: Any] = ["schemaVersion": 1, "kind": "packaged-posix-host", "phase": "complete",
                                  "root": root.path, "launcher": root.appendingPathComponent("bin/amplifier").path]
        func write(_ changes: [String: Any] = [:]) throws {
            try JSONSerialization.data(withJSONObject: value.merging(changes) { _, new in new }).write(to: record)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: record.path)
        }
        let invalid: [[String: Any]] = [["root": "/another/installation"], ["phase": "prepared"],
                                       ["schemaVersion": true], ["kind": "other"],
                                       ["launcher": root.path + "/bin/../bin/amplifier"],
                                       ["launcher": "/another/bin/amplifier"], ["launcher": NSNull()]]
        for change in invalid {
            try write(change)
            XCTAssertTrue(HostSetupRunner.installationExists(at: root))
            XCTAssertThrowsError(try HostSetupRunner.installedLauncher(root))
        }
        try write()
        XCTAssertEqual(try HostSetupRunner.installedLauncher(root).path, value["launcher"] as? String)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: record.path)
        XCTAssertThrowsError(try HostSetupRunner.installedLauncher(root))
        try FileManager.default.removeItem(at: record)
        try FileManager.default.createSymbolicLink(at: record, withDestinationURL: root.appendingPathComponent("missing"))
        XCTAssertTrue(HostSetupRunner.installationExists(at: root))
        XCTAssertThrowsError(try HostSetupRunner.installedLauncher(root))
    }
}
#endif
