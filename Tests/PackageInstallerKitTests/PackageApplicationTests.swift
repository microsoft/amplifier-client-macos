#if os(macOS)
import AppKit
import XCTest
@testable import PackageInstallerKit

final class PackageApplicationTests: XCTestCase {
    @MainActor func testLaunchCompletesBeforeModalEntryAndIsNotRepeatedForAnotherAlert() {
        print("APPKIT_LAUNCH_STATE beforeShared=\(NSRunningApplication.current.isFinishedLaunching)")
        let application = NSApplication.shared
        print("APPKIT_LAUNCH_STATE beforeFinish=\(NSRunningApplication.current.isFinishedLaunching)")
        let launched = expectation(forNotification: NSApplication.didFinishLaunchingNotification,
                                   object: application)
        launched.assertForOverFulfill = true

        XCTAssertTrue(PackageApplication.shared === application)
        print("APPKIT_LAUNCH_STATE afterFinish=\(NSRunningApplication.current.isFinishedLaunching)")
        XCTAssertEqual(application.activationPolicy(), .regular)
        XCTAssertTrue(PackageApplication.shared === application)

        wait(for: [launched], timeout: 1)
    }
}
#endif
