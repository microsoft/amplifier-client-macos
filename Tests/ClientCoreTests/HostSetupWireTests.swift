import Foundation
import XCTest
@testable import ClientCore

final class HostSetupWireTests: XCTestCase {
    func testBackendEmittedDiscoveryAndOperationReplies() throws {
        // A qualification run can use the exact unmodified output. The public
        // copy below replaces only the temporary directory prefix.
        let data: Data
        if let path = ProcessInfo.processInfo.environment["AMPLIFIER_SETUP_WIRE_EXAMPLES"] {
            data = try Data(contentsOf: URL(fileURLWithPath: path))
        } else { data = Data(Self.examples.utf8) }
        let replies = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: [String: Any]])
        XCTAssertEqual(Set(replies.keys), ["discover-fresh", "discover-script", "discover-consumer", "prepare", "waiting",
            "installed", "observe-installed", "start-ready", "prepare-fresh", "unknown", "reopened-unknown"])
        for (name, value) in replies {
            let root = try XCTUnwrap(value["root"] as? String)
            let operation = value["operation"] as? [String: String]
            let destination = URL(fileURLWithPath: name == "discover-consumer" ? "/private/unused-default" : root)
            let encoded = try JSONSerialization.data(withJSONObject: value)
            let discovery = try HostSetupDiscovery(data: encoded, destination: destination)
            XCTAssertEqual(discovery.status, value["status"] as? String, name)
            XCTAssertEqual(discovery.canActivate, value["canActivate"] as? Bool ?? false, name)
            XCTAssertEqual(discovery.canStart, value["canStart"] as? Bool ?? false, name)
            if let operation {
                XCTAssertNil(discovery.selection, name)
                let result = try HostSetupResult(data: encoded, destination: destination)
                XCTAssertEqual(result.operation, discovery.operation, name)
                XCTAssertEqual(result.ready, result.status == "ready", name)
                let handle = try XCTUnwrap(result.operation)
                let request = try XCTUnwrap(JSONSerialization.jsonObject(with: handle.request(.observe)) as? [String: Any])
                XCTAssertEqual(request["operation"] as? [String: String], operation, name)
            } else {
                XCTAssertNil(discovery.installed, "Discovery without authenticated readiness must not enable Open")
                let selection = try XCTUnwrap(discovery.selection)
                XCTAssertEqual(try JSONSerialization.jsonObject(with: selection) as? NSDictionary,
                               value["selection"] as? NSDictionary, name)
            }
        }
    }

    // Emitted by Unified's test_consumer_setup_operations and
    // test_consumer_setup_discovery. These are wire samples, not a replacement
    // setup implementation or evidence of a real service transition.
    private static let examples = #"""
{
  "discover-consumer": {
    "home": "/private/consumer-setup-example/test_native_discovery_wire_exa0/existing/home",
    "kind": "consumer",
    "launcher": "/private/consumer-setup-example/test_native_discovery_wire_exa0/Packaged Host/bin/amplifier-unified",
    "message": "Amplifier is already installed. Keep using this installation.",
    "ok": true,
    "operation": null,
    "root": "/private/consumer-setup-example/test_native_discovery_wire_exa0/Packaged Host",
    "schemaVersion": 1,
    "selection": {
      "identity": "406c8d03bef9e33d069b152eeffc477fe900a98013a786e93df2342f5b1560e5",
      "schemaVersion": 1
    },
    "service": {
      "path": "/private/consumer-setup-example/test_native_discovery_wire_exa0/account/.config/systemd/user/amplifier-unified.service",
      "state": "running"
    },
    "status": "installed"
  },
  "discover-fresh": {
    "kind": "fresh",
    "message": "Ready to install Amplifier.",
    "ok": true,
    "operation": null,
    "root": "/private/consumer-setup-example/test_native_discovery_wire_exa0/account/Amplifier",
    "schemaVersion": 1,
    "selection": {
      "identity": "0518c584b83cd4db48622f8ed991a8209d30110dc20867934c65993ba12cb76b",
      "schemaVersion": 1
    },
    "service": {
      "state": "not configured"
    },
    "status": "available"
  },
  "discover-script": {
    "kind": "script",
    "ok": true,
    "operation": null,
    "root": "/private/consumer-setup-example/test_script_waiting_install_an0/packaged",
    "schemaVersion": 1,
    "selection": {
      "identity": "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
      "schemaVersion": 1
    },
    "service": {
      "state": "stopped"
    },
    "status": "available"
  },
  "installed": {
    "canActivate": false,
    "canStart": true,
    "home": "/private/consumer-setup-example/test_script_waiting_install_an0/old-app",
    "kind": "script",
    "launcher": "/private/consumer-setup-example/test_script_waiting_install_an0/packaged/bin/amplifier-unified",
    "message": "Amplifier is installed. Start it when you are ready.",
    "network": {
      "caCertificate": "/private/consumer-setup-example/test_script_waiting_install_an0/old-app/config/tls/ca.crt",
      "caFingerprint": "7D:9E:16:F6:37:82:B0:E0:81:FA:02:F9:EE:72:F9:ED:77:4E:0E:9B:84:03:73:8C:EA:69:6E:83:54:52:BF:72",
      "origin": "https://localhost:8941"
    },
    "ok": true,
    "operation": {
      "id": "bb52b451743a44049928e04b47f1628c",
      "root": "/private/consumer-setup-example/test_script_waiting_install_an0/packaged"
    },
    "revision": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    "root": "/private/consumer-setup-example/test_script_waiting_install_an0/packaged",
    "schemaVersion": 1,
    "service": {
      "health": {
        "ok": false,
        "service": "stopped"
      },
      "ready": false,
      "registered": true,
      "requested": false
    },
    "status": "installed",
    "version": "99.0.0"
  },
  "observe-installed": {
    "canActivate": false,
    "canStart": true,
    "home": "/private/consumer-setup-example/test_script_waiting_install_an0/old-app",
    "kind": "script",
    "launcher": "/private/consumer-setup-example/test_script_waiting_install_an0/packaged/bin/amplifier-unified",
    "message": "Amplifier is installed. Start it when you are ready.",
    "network": {
      "caCertificate": "/private/consumer-setup-example/test_script_waiting_install_an0/old-app/config/tls/ca.crt",
      "caFingerprint": "7D:9E:16:F6:37:82:B0:E0:81:FA:02:F9:EE:72:F9:ED:77:4E:0E:9B:84:03:73:8C:EA:69:6E:83:54:52:BF:72",
      "origin": "https://localhost:8941"
    },
    "ok": true,
    "operation": {
      "id": "bb52b451743a44049928e04b47f1628c",
      "root": "/private/consumer-setup-example/test_script_waiting_install_an0/packaged"
    },
    "revision": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    "root": "/private/consumer-setup-example/test_script_waiting_install_an0/packaged",
    "schemaVersion": 1,
    "service": {
      "health": {
        "ok": false,
        "service": "stopped"
      },
      "ready": false,
      "registered": true,
      "requested": false
    },
    "status": "installed",
    "version": "99.0.0"
  },
  "prepare": {
    "canActivate": true,
    "canStart": false,
    "home": "/private/consumer-setup-example/test_script_waiting_install_an0/old-app",
    "kind": "script",
    "launcher": "/private/consumer-setup-example/test_script_waiting_install_an0/packaged/bin/amplifier-unified",
    "message": "Amplifier is ready to finish setup.",
    "network": {
      "caCertificate": "/private/consumer-setup-example/test_script_waiting_install_an0/old-app/config/tls/ca.crt",
      "caFingerprint": "7D:9E:16:F6:37:82:B0:E0:81:FA:02:F9:EE:72:F9:ED:77:4E:0E:9B:84:03:73:8C:EA:69:6E:83:54:52:BF:72",
      "origin": "https://localhost:8941"
    },
    "ok": true,
    "operation": {
      "id": "bb52b451743a44049928e04b47f1628c",
      "root": "/private/consumer-setup-example/test_script_waiting_install_an0/packaged"
    },
    "revision": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    "root": "/private/consumer-setup-example/test_script_waiting_install_an0/packaged",
    "schemaVersion": 1,
    "status": "prepared",
    "version": "99.0.0"
  },
  "prepare-fresh": {
    "canActivate": true,
    "canStart": false,
    "home": "/private/consumer-setup-example/test_unknown_start_is_not_repl0/Installed Amplifier/app",
    "kind": "fresh",
    "launcher": "/private/consumer-setup-example/test_unknown_start_is_not_repl0/Installed Amplifier/bin/amplifier-unified",
    "message": "Amplifier is ready to finish setup.",
    "network": {
      "caCertificate": "/private/consumer-setup-example/test_unknown_start_is_not_repl0/Installed Amplifier/app/config/tls/ca.crt",
      "caFingerprint": "F0:51:58:11:43:21:C2:C5:04:C2:FF:42:93:62:15:4F:B0:B8:E1:DA:DA:67:A5:C3:A0:5E:EB:CE:02:2B:28:2E",
      "discoveryEnabled": false,
      "installationId": "87dc0a04fe614261b1eb279a092476eb",
      "lanOrigin": "https://amplifier-87dc0a04fe614261b1eb279a092476eb.local:8941",
      "origin": "https://localhost:8941",
      "port": 8941,
      "schemaVersion": 1,
      "stableName": "amplifier-87dc0a04fe614261b1eb279a092476eb.local",
      "trustInstalled": false
    },
    "ok": true,
    "operation": {
      "id": "65a09a7d4d7740e592f534387ca95eb6",
      "root": "/private/consumer-setup-example/test_unknown_start_is_not_repl0/Installed Amplifier"
    },
    "revision": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    "root": "/private/consumer-setup-example/test_unknown_start_is_not_repl0/Installed Amplifier",
    "schemaVersion": 1,
    "status": "prepared",
    "version": "99.0.0"
  },
  "reopened-unknown": {
    "canActivate": false,
    "canStart": false,
    "home": "/private/consumer-setup-example/test_unknown_start_is_not_repl0/Installed Amplifier/app",
    "kind": "fresh",
    "launcher": "/private/consumer-setup-example/test_unknown_start_is_not_repl0/Installed Amplifier/bin/amplifier-unified",
    "message": "Setup could not confirm the result: manager result was lost Check progress before recovery.",
    "network": {
      "caCertificate": "/private/consumer-setup-example/test_unknown_start_is_not_repl0/Installed Amplifier/app/config/tls/ca.crt",
      "caFingerprint": "F0:51:58:11:43:21:C2:C5:04:C2:FF:42:93:62:15:4F:B0:B8:E1:DA:DA:67:A5:C3:A0:5E:EB:CE:02:2B:28:2E",
      "discoveryEnabled": false,
      "installationId": "87dc0a04fe614261b1eb279a092476eb",
      "lanOrigin": "https://amplifier-87dc0a04fe614261b1eb279a092476eb.local:8941",
      "origin": "https://localhost:8941",
      "port": 8941,
      "schemaVersion": 1,
      "stableName": "amplifier-87dc0a04fe614261b1eb279a092476eb.local",
      "trustInstalled": false
    },
    "ok": true,
    "operation": {
      "id": "65a09a7d4d7740e592f534387ca95eb6",
      "root": "/private/consumer-setup-example/test_unknown_start_is_not_repl0/Installed Amplifier"
    },
    "revision": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    "root": "/private/consumer-setup-example/test_unknown_start_is_not_repl0/Installed Amplifier",
    "schemaVersion": 1,
    "service": {
      "ready": false,
      "registered": null,
      "requested": true
    },
    "status": "unknown",
    "version": "99.0.0"
  },
  "start-ready": {
    "canActivate": false,
    "canStart": false,
    "home": "/private/consumer-setup-example/test_script_waiting_install_an0/old-app",
    "kind": "script",
    "launcher": "/private/consumer-setup-example/test_script_waiting_install_an0/packaged/bin/amplifier-unified",
    "message": "Amplifier is ready.",
    "network": {
      "caCertificate": "/private/consumer-setup-example/test_script_waiting_install_an0/old-app/config/tls/ca.crt",
      "caFingerprint": "7D:9E:16:F6:37:82:B0:E0:81:FA:02:F9:EE:72:F9:ED:77:4E:0E:9B:84:03:73:8C:EA:69:6E:83:54:52:BF:72",
      "origin": "https://localhost:8941"
    },
    "ok": true,
    "operation": {
      "id": "bb52b451743a44049928e04b47f1628c",
      "root": "/private/consumer-setup-example/test_script_waiting_install_an0/packaged"
    },
    "revision": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    "root": "/private/consumer-setup-example/test_script_waiting_install_an0/packaged",
    "schemaVersion": 1,
    "service": {
      "ready": true,
      "registered": true,
      "requested": true
    },
    "status": "ready",
    "version": "99.0.0"
  },
  "unknown": {
    "canActivate": false,
    "canStart": false,
    "home": "/private/consumer-setup-example/test_unknown_start_is_not_repl0/Installed Amplifier/app",
    "kind": "fresh",
    "launcher": "/private/consumer-setup-example/test_unknown_start_is_not_repl0/Installed Amplifier/bin/amplifier-unified",
    "message": "Setup could not confirm the result: manager result was lost Check progress before recovery.",
    "network": {
      "caCertificate": "/private/consumer-setup-example/test_unknown_start_is_not_repl0/Installed Amplifier/app/config/tls/ca.crt",
      "caFingerprint": "F0:51:58:11:43:21:C2:C5:04:C2:FF:42:93:62:15:4F:B0:B8:E1:DA:DA:67:A5:C3:A0:5E:EB:CE:02:2B:28:2E",
      "discoveryEnabled": false,
      "installationId": "87dc0a04fe614261b1eb279a092476eb",
      "lanOrigin": "https://amplifier-87dc0a04fe614261b1eb279a092476eb.local:8941",
      "origin": "https://localhost:8941",
      "port": 8941,
      "schemaVersion": 1,
      "stableName": "amplifier-87dc0a04fe614261b1eb279a092476eb.local",
      "trustInstalled": false
    },
    "ok": true,
    "operation": {
      "id": "65a09a7d4d7740e592f534387ca95eb6",
      "root": "/private/consumer-setup-example/test_unknown_start_is_not_repl0/Installed Amplifier"
    },
    "revision": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    "root": "/private/consumer-setup-example/test_unknown_start_is_not_repl0/Installed Amplifier",
    "schemaVersion": 1,
    "status": "unknown",
    "version": "99.0.0"
  },
  "waiting": {
    "canActivate": true,
    "canStart": false,
    "home": "/private/consumer-setup-example/test_script_waiting_install_an0/old-app",
    "kind": "script",
    "launcher": "/private/consumer-setup-example/test_script_waiting_install_an0/packaged/bin/amplifier-unified",
    "message": "Stop Amplifier using its existing service controls, then choose Continue. Your chats and settings will be kept.",
    "network": {
      "caCertificate": "/private/consumer-setup-example/test_script_waiting_install_an0/old-app/config/tls/ca.crt",
      "caFingerprint": "7D:9E:16:F6:37:82:B0:E0:81:FA:02:F9:EE:72:F9:ED:77:4E:0E:9B:84:03:73:8C:EA:69:6E:83:54:52:BF:72",
      "origin": "https://localhost:8941"
    },
    "ok": true,
    "operation": {
      "id": "bb52b451743a44049928e04b47f1628c",
      "root": "/private/consumer-setup-example/test_script_waiting_install_an0/packaged"
    },
    "revision": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    "root": "/private/consumer-setup-example/test_script_waiting_install_an0/packaged",
    "schemaVersion": 1,
    "service": {
      "ready": false,
      "state": "running"
    },
    "status": "waiting",
    "version": "99.0.0"
  }
}
"""#
}
