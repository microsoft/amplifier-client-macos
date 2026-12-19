import Foundation
import XCTest
@testable import ClientCore

final class WebInspectorPolicyTests: XCTestCase {
    private func isolatedDefaults() -> (UserDefaults, String) {
        let suite = "com.example.amplifier.web-inspector-tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    func testDisabledByDefaultAndPersistsInDefaults() {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertFalse(WebInspectorPolicy.isEnabled(defaults: defaults, environment: [:]))
        XCTAssertNil(WebInspectorPolicy.environmentOverride([:]))

        WebInspectorPolicy.setEnabled(true, in: defaults)
        XCTAssertTrue(WebInspectorPolicy.isEnabled(defaults: defaults, environment: [:]))

        WebInspectorPolicy.setEnabled(false, in: defaults)
        XCTAssertFalse(WebInspectorPolicy.isEnabled(defaults: defaults, environment: [:]))
    }

    func testEnvironmentOverrideTakesPrecedenceOverDefaults() {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        for truthy in ["1", "true", "TRUE", " yes ", "On"] {
            XCTAssertEqual(WebInspectorPolicy.environmentOverride([WebInspectorPolicy.environmentKey: truthy]), true)
            XCTAssertTrue(WebInspectorPolicy.isEnabled(defaults: defaults, environment: [WebInspectorPolicy.environmentKey: truthy]))
        }

        WebInspectorPolicy.setEnabled(true, in: defaults)
        for falsy in ["0", "false", "FALSE", " no ", "off"] {
            XCTAssertEqual(WebInspectorPolicy.environmentOverride([WebInspectorPolicy.environmentKey: falsy]), false)
            XCTAssertFalse(WebInspectorPolicy.isEnabled(defaults: defaults, environment: [WebInspectorPolicy.environmentKey: falsy]))
        }

        for ignored in ["", "   ", "maybe", "2"] {
            XCTAssertNil(WebInspectorPolicy.environmentOverride([WebInspectorPolicy.environmentKey: ignored]))
            XCTAssertTrue(WebInspectorPolicy.isEnabled(defaults: defaults, environment: [WebInspectorPolicy.environmentKey: ignored]))
        }
    }

    func testVolatileArgumentDomainOverrideWinsOverApplicationWrite() {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.setVolatileDomain([WebInspectorPolicy.defaultsKey: false], forName: UserDefaults.argumentDomain)
        defer { defaults.removeVolatileDomain(forName: UserDefaults.argumentDomain) }

        WebInspectorPolicy.setEnabled(true, in: defaults)
        XCTAssertFalse(WebInspectorPolicy.isEnabled(defaults: defaults, environment: [:]),
                       "Effective policy readback must reflect higher-precedence UserDefaults domains")
    }
}
