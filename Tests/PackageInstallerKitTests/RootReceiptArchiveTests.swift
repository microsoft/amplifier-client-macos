#if os(macOS)
import Foundation
import XCTest
@testable import PackageInstallerKit

/// Pure byte-binding cases in the native test target. They perform no root
/// store writes and do not qualify installed removal or archival durability.
final class RootReceiptArchiveTests: XCTestCase {
    private struct Receipt: Codable, Equatable {
        let operation: String
        let phase: String
    }
    private let expected = Receipt(operation: "synthetic-operation", phase: "completed")
    private let original = Data("\n { \"phase\" : \"completed\", \"operation\" : \"synthetic-operation\" }\n\t".utf8)

    func testAbsentArchiveKeepsOriginalWhitespaceAndKeyOrderVerbatim() throws {
        let bytes = try RootReceiptStore.archiveBytes(original, expected: expected, existing: nil)
        XCTAssertEqual(bytes, original)
        XCTAssertEqual(try JSONDecoder().decode(Receipt.self, from: bytes), expected)
    }

    func testByteIdenticalExistingArchiveIsAcceptedWithoutReencoding() throws {
        XCTAssertEqual(try RootReceiptStore.archiveBytes(original, expected: expected, existing: original), original)
    }

    func testSemanticallyEqualButDifferentExistingArchiveIsRefused() throws {
        let other = Data("{\"operation\":\"synthetic-operation\",\"phase\":\"completed\"}".utf8)
        XCTAssertEqual(try JSONDecoder().decode(Receipt.self, from: other), expected)
        XCTAssertNotEqual(other, original)
        XCTAssertThrowsError(try RootReceiptStore.archiveBytes(original, expected: expected, existing: other))
    }

    func testStaleExpectedReceiptIsRefusedEvenWhenArchiveMatchesOriginalBytes() throws {
        let stale = Receipt(operation: "synthetic-operation", phase: "started")
        XCTAssertThrowsError(try RootReceiptStore.archiveBytes(original, expected: stale, existing: nil))
        XCTAssertThrowsError(try RootReceiptStore.archiveBytes(original, expected: stale, existing: original))
    }

    func testMalformedOriginalOrDifferentExistingBytesAreNeverAccepted() throws {
        for bytes in [Data(), Data("not JSON".utf8), Data("{}".utf8), Data("42".utf8)] {
            XCTAssertThrowsError(try RootReceiptStore.archiveBytes(bytes, expected: expected, existing: nil))
            XCTAssertThrowsError(try RootReceiptStore.archiveBytes(bytes, expected: expected, existing: bytes))
            XCTAssertThrowsError(try RootReceiptStore.archiveBytes(original, expected: expected, existing: bytes))
        }
    }

    func testExactBoundIsAcceptedAndOversizedOriginalOrArchiveIsRefused() throws {
        var bounded = original
        bounded.append(Data(repeating: 0x20, count: 65_536 - original.count))
        XCTAssertEqual(bounded.count, 65_536)
        XCTAssertEqual(try RootReceiptStore.archiveBytes(bounded, expected: expected, existing: nil), bounded)
        XCTAssertEqual(try RootReceiptStore.archiveBytes(bounded, expected: expected, existing: bounded), bounded)
        var oversized = bounded
        oversized.append(0x20)
        XCTAssertThrowsError(try RootReceiptStore.archiveBytes(oversized, expected: expected, existing: nil))
        XCTAssertThrowsError(try RootReceiptStore.archiveBytes(oversized, expected: expected, existing: oversized))
        XCTAssertThrowsError(try RootReceiptStore.archiveBytes(original, expected: expected, existing: oversized))
    }
}
#endif
