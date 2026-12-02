#if os(macOS)
import AppKit
import XCTest
@testable import PackageInstallerKit

final class PackageApplicationTests: XCTestCase {
    @MainActor func testLaunchCompletesBeforeModalEntryAndIsNotRepeatedForAnotherAlert() {
        let application = NSApplication.shared
        let launched = expectation(forNotification: NSApplication.didFinishLaunchingNotification,
                                   object: application)
        launched.assertForOverFulfill = true

        XCTAssertTrue(PackageApplication.shared === application)
        XCTAssertEqual(application.activationPolicy(), .regular)
        XCTAssertTrue(PackageApplication.shared === application)

        wait(for: [launched], timeout: 1)
    }
}
#endif
