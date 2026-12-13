import XCTest
@testable import ClientCore

final class NotificationPresentationTests: XCTestCase {
    func testSingleServiceShowsChatTitleAndPreviewWithoutRedundantSubtitle() {
        let content = NotificationPresentation(chatTitle: "Quarterly planning", summary: "Ready",
                                               preview: "The revised plan is ready.", serviceName: "Office Mac")
        XCTAssertEqual(content.title, "Quarterly planning")
        XCTAssertEqual(content.subtitle, "")
        XCTAssertEqual(content.body, "The revised plan is ready.")
        XCTAssertEqual(content.threadIdentifier, "amplifier")
    }

    func testMultipleServicesShowChatAndComputerInTheTitleButShareOneThread() {
        for name in ["Office Mac", "Laptop"] {
            let content = NotificationPresentation(chatTitle: "Quarterly planning", summary: "Ready",
                                                   serviceName: name, serviceCount: 2)
            XCTAssertEqual(content.title, "Quarterly planning · " + name)
            XCTAssertEqual(content.subtitle, "")
            XCTAssertEqual(content.body, "Ready")
            XCTAssertEqual(content.threadIdentifier, "amplifier")
        }
    }

    func testEmptyAndWhitespaceOnlyTitlesFallBackToAmplifier() {
        for title in ["", " \t\n"] {
            let single = NotificationPresentation(chatTitle: title, summary: "Ready")
            XCTAssertEqual(single.title, "Amplifier")
            XCTAssertEqual(single.subtitle, "")
            XCTAssertEqual(single.threadIdentifier, "amplifier")
            let multiple = NotificationPresentation(chatTitle: title, summary: "Ready",
                                                    serviceName: "Office Mac", serviceCount: 2)
            XCTAssertEqual(multiple.title, "Amplifier · Office Mac")
        }
    }

    func testAnExplicitEmptyPreviewIsNotReplacedByTheSummary() {
        let content = NotificationPresentation(chatTitle: "Chat", summary: "Summary", preview: "")
        XCTAssertEqual(content.body, "")
    }

    func testTestNotificationUsesTheSameFormattingAndThread() {
        let content = NotificationPresentation(chatTitle: "Amplifier",
            summary: "Desktop notifications are working. This is a test; no chat message was sent.")
        XCTAssertEqual(content.title, "Amplifier")
        XCTAssertEqual(content.subtitle, "")
        XCTAssertEqual(content.body, "Desktop notifications are working. This is a test; no chat message was sent.")
        XCTAssertEqual(content.threadIdentifier, "amplifier")
    }
}