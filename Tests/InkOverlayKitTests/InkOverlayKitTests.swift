import Foundation
import XCTest
@testable import InkOverlayKit
#if os(macOS)
import AppKit
import Carbon
import Network
#endif

@MainActor
final class InkOverlayKitTests: XCTestCase {
    private func approvalPrompt(id: String = "approval-1", hash: String? = "synthetic-hash",
                                scope: String? = nil) -> InkApprovalPrompt {
        InkApprovalPrompt(sessionId: "session-1", id: id, title: "Run this tool?",
                          prompt: "Approve the requested action in the synthetic workspace.",
                          tool: "example.tool", options: ["allow", "deny"], requestHash: hash, approvalScope: scope)
    }

    func testApprovalPromptValidationAndCodableRoundTrip() throws {
        let prompt = approvalPrompt()
        XCTAssertTrue(prompt.isValid)
        XCTAssertEqual(try InkCodec.makeDecoder().decode(InkApprovalPrompt.self,
            from: InkCodec.makeEncoder().encode(prompt)), prompt)
        for field in ["session", "id", "title", "options"] {
            var invalid = prompt
            switch field {
            case "session": invalid.sessionId = " \n\t"
            case "id": invalid.id = " "
            case "title": invalid.title = "\n"
            default: invalid.options = []
            }
            XCTAssertFalse(invalid.isValid, field)
        }
        var minimal = prompt
        minimal.tool = nil
        minimal.requestHash = nil
        XCTAssertTrue(minimal.isValid)
        XCTAssertEqual(try InkCodec.makeDecoder().decode(InkApprovalPrompt.self,
            from: InkCodec.makeEncoder().encode(minimal)), minimal)
    }

    func testApprovalEventRoundTripsPromptAndExplicitNull() throws {
        for event in [InkEvent.approval(approvalPrompt()), .approval(nil)] {
            let encoded = try InkCodec.makeEncoder().encode(event)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            XCTAssertEqual(object["type"] as? String, "ink.approval")
            XCTAssertNotNil(object["approval"])
            XCTAssertEqual(try InkCodec.makeDecoder().decode(InkEvent.self, from: encoded), event)
            XCTAssertFalse(InkStore().applyWireEvent(event), "Approval is not ink or control authority")
        }
    }

    func testApprovalScopeRoundTripsAndOlderUnscopedPayloadStillDecodes() throws {
        let prompt = approvalPrompt(scope: "session")
        let encoded = try InkCodec.makeEncoder().encode(prompt)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(object["approvalScope"] as? String, "session")
        XCTAssertEqual(try InkCodec.makeDecoder().decode(InkApprovalPrompt.self, from: encoded), prompt)
        let legacy = try InkCodec.makeEncoder().encode(approvalPrompt())
        XCTAssertNil(try InkCodec.makeDecoder().decode(InkApprovalPrompt.self, from: legacy).approvalScope)
    }

    func testApprovalSSEFramesDecodeNamedAndTypedEventsAndSkipFutureFrames() throws {
        let prompt = approvalPrompt()
        let json = String(decoding: try InkCodec.makeEncoder().encode(InkEvent.approval(prompt)), as: UTF8.self)
        let payload = String(decoding: try InkCodec.makeEncoder().encode(prompt), as: UTF8.self)
        var parser = SSEParser()
        let messages = parser.feed("id: one\ndata: \(json)\n\n"
            + "event: ink.future\ndata: {\"type\":\"ink.future\"}\n\n"
            + "event: ink.approval\ndata: {\"approval\":\(payload)}\n\n"
            + "data: {\"type\":\"ink.approval\",\"approval\":null}\n\n")
        XCTAssertEqual(messages.count, 4)
        XCTAssertEqual(LiveStreamEvent.decode(from: messages[0]), .ink(.approval(prompt), id: "one"))
        guard case .stateUpdate = LiveStreamEvent.decode(from: messages[1]) else {
            return XCTFail("Future frames must not break the stream")
        }
        XCTAssertEqual(LiveStreamEvent.decode(from: messages[2]), .ink(.approval(prompt), id: "one"))
        XCTAssertEqual(LiveStreamEvent.decode(from: messages[3]), .ink(.approval(nil), id: "one"))
    }

    func testMalformedApprovalReplacementDecodesAsSafeClearRatherThanKeepingOldButtons() throws {
        for body in [#"{"type":"ink.approval","approval":{"id":"incomplete"}}"#,
                     #"{"type":"ink.approval","approval":"invalid"}"#,
                     #"{"type":"ink.approval"}"#] {
            XCTAssertEqual(try InkCodec.makeDecoder().decode(InkEvent.self, from: Data(body.utf8)), .approval(nil))
            XCTAssertEqual(LiveStreamEvent.decode(from: .init(data: body)), .ink(.approval(nil), id: nil))
        }
    }

    // MARK: - Marker, color tools and geometric erasing

    func testMarkerWireRoundTripOptionalOpacityAndValidation() throws {
        let points = [InkPoint(x: 20, y: 30), InkPoint(x: 100, y: 40)]
        for opacity: Double? in [nil, 0.42, 1] {
            let kind = InkKind.marker(points: points, opacity: opacity)
            let encoded = try InkCodec.makeEncoder().encode(kind)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            XCTAssertEqual(body["type"] as? String, "marker")
            XCTAssertEqual(body["opacity"] as? Double, opacity)
            XCTAssertEqual(body.keys.contains("opacity"), opacity != nil)
            XCTAssertEqual(try InkCodec.makeDecoder().decode(InkKind.self, from: encoded), kind)
        }
        let legacy = Data(#"{"type":"marker","points":[{"x":20,"y":30},{"x":100,"y":40}]}"#.utf8)
        XCTAssertEqual(try InkCodec.makeDecoder().decode(InkKind.self, from: legacy), .marker(points: points))
        let store = InkStore()
        for opacity in [0, -0.1, 1.1, Double.nan, .infinity] {
            XCTAssertNil(store.addMarker(points: points, displayID: 2, opacity: opacity))
        }
        for point in [InkPoint(x: .nan, y: 1), InkPoint(x: 1, y: .infinity), InkPoint(x: 32_769, y: 0)] {
            XCTAssertNil(store.addMarker(points: [point], displayID: 2))
        }
        XCTAssertTrue(store.items.isEmpty)
        XCTAssertNil(store.addMarker(points: [], displayID: 2))
    }

    func testMarkerBoundsTranslationRescaleAndSummary() throws {
        let store = InkStore()
        let item = try XCTUnwrap(store.addMarker(id: "highlight",
            points: [InkPoint(x: 20, y: 30), InkPoint(x: 100, y: 40)], displayID: 2))
        XCTAssertEqual(item.colorHex, "#FACC15")
        XCTAssertEqual(item.strokeWidth, 18)
        XCTAssertEqual(item.bounds, InkRect(x: 6.5, y: 16.5, width: 107, height: 37))
        XCTAssertEqual(item.anchor, .display(displayID: 2))
        XCTAssertTrue(store.move(id: item.id, dx: 5, dy: -10))
        let moved = try XCTUnwrap(store.item(id: item.id))
        XCTAssertEqual(moved.kind, .marker(points: [InkPoint(x: 25, y: 20), InkPoint(x: 105, y: 30)], opacity: 0.42))
        XCTAssertTrue(store.resize(id: item.id, to: InkRect(x: 0, y: 0, width: 214, height: 74)))
        let resized = try XCTUnwrap(store.item(id: item.id))
        XCTAssertEqual(resized.kind, .marker(points: [InkPoint(x: 27, y: 27), InkPoint(x: 187, y: 47)], opacity: 0.42))
        XCTAssertEqual(store.exportCopyPayload(id: item.id)?.summaryText, "Marker (highlight): 2 points")
        var stale = resized
        stale.anchorStatus = .stale
        store.upsert(stale)
        XCTAssertEqual(store.exportCopyPayload(id: item.id)?.summaryText, "Marker (highlight) [anchor moved]: 2 points")
    }

    func testToolColorsAreIndependentAndRetainPenCompatibility() {
        let store = InkStore()
        XCTAssertEqual(store.penColorHex, "#F59E0B")
        XCTAssertEqual(store.markerColorHex, "#FACC15")
        XCTAssertEqual(InkStore.colorPalette, ["#38BDF8", "#FACC15", "#EF4444", "#22C55E", "#FFFFFF"])
        store.setMode(.editInk)
        store.setActiveColorHex("#EF4444")
        XCTAssertEqual(store.penColorHex, "#EF4444")
        store.setEditTool(.marker)
        XCTAssertEqual(store.editTool, .marker)
        XCTAssertEqual(store.activeColorHex, "#FACC15")
        store.setActiveColorHex("#22C55E")
        XCTAssertEqual(store.markerColorHex, "#22C55E")
        store.setEditTool(.eraser)
        XCTAssertEqual(store.editTool, .eraser)
        XCTAssertEqual(store.activeColorHex, "#EF4444")
        store.setEditTool(.freehand)
        XCTAssertEqual(store.activeColorHex, "#EF4444")
    }

    func testEmptyingCanvasPreservesDrawingToolsAndFallsBackOnlyFromSelect() {
        for operation in ["remove", "clearAll", "clearEphemeral"] {
            for tool in [InkEditTool.marker, .eraser, .freehand, .select] {
                let store = InkStore()
                store.upsert(InkItem(id: "only", kind: .box(label: nil),
                    bounds: .init(x: 20, y: 20, width: 40, height: 40), ephemeral: true))
                store.setMode(.editInk)
                store.setEditTool(tool)
                store.select(id: "only")
                switch operation {
                case "remove": XCTAssertTrue(store.remove(id: "only"))
                case "clearAll": store.clearAll()
                default: store.clearEphemeral()
                }
                XCTAssertTrue(store.items.isEmpty, "\(operation), \(tool)")
                XCTAssertNil(store.selectedItemID)
                XCTAssertEqual(store.editTool, tool == .select ? .freehand : tool, "\(operation), \(tool)")
            }
        }
    }

    func testSparseSharpBendErasesTheRenderedCurveForBothStrokeKinds() throws {
        let points = [InkPoint(x: 0, y: 0), InkPoint(x: 400, y: 0), InkPoint(x: 400, y: 800)]
        let center = InkPoint(x: 350, y: 50) // Cubic midpoint, far from the control polygon.
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertTrue(InkStore.flattenedCurvePoints(points).contains(center))
        for marker in [false, true] {
            let store = InkStore()
            let original = try XCTUnwrap(marker
                ? store.addMarker(id: "bend", points: points, displayID: 2, now: timestamp)
                : store.addFreehand(id: "bend", points: points, displayID: 2, now: timestamp))
            XCTAssertNil(original.strokeIsPolyline)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(
                with: InkCodec.makeEncoder().encode(original)) as? [String: Any])
            XCTAssertNil(body["strokeIsPolyline"], "Existing wire items must stay unchanged")
            XCTAssertFalse(store.erase(at: .init(x: 1000, y: 1000), displayID: 2))
            XCTAssertEqual(store.items, [original], "A miss must not rewrite stroke geometry")
            XCTAssertTrue(store.erase(at: center, radius: 14, displayID: 2, now: timestamp))
            XCTAssertEqual(store.items.count, 2)
            XCTAssertEqual(store.items.first?.id, "bend")
            for piece in store.items {
                XCTAssertTrue(piece.isValid)
                XCTAssertEqual(piece.strokeIsPolyline, true)
                XCTAssertEqual(try InkCodec.makeDecoder().decode(InkItem.self,
                    from: InkCodec.makeEncoder().encode(piece)), piece)
                let fragment: [InkPoint]
                switch piece.kind {
                case .marker(let points, _), .freehand(let points): fragment = points
                default: return XCTFail("Expected a stroke")
                }
                XCTAssertGreaterThan(fragment.count, 1)
                for p in fragment {
                    XCTAssertGreaterThanOrEqual(hypot(p.x - center.x, p.y - center.y), 14 - 1e-8)
                }
            }
            let pieces = store.items
            XCTAssertFalse(store.erase(at: center, radius: 14, displayID: 2),
                           "Repeating the same erase must not resmooth or grow the fragments")
            XCTAssertEqual(store.items, pieces)
        }
    }

    func testFlattenedCurvePointsCapsSamplesForExtremeWireCoordinates() {
        let extreme = (0..<1_024).map { idx in
            idx.isMultiple(of: 2) ? InkPoint(x: -32_768, y: -32_768) : InkPoint(x: 32_768, y: 32_768)
        }
        let flattened = InkStore.flattenedCurvePoints(extreme)
        XCTAssertLessThanOrEqual(flattened.count, 1 + 128 * (extreme.count - 2) + 1)
        XCTAssertEqual(flattened.first, extreme.first)
        XCTAssertEqual(flattened.last, extreme.last)
    }

    func testEraseDropsSubPointFragmentsButRetainsStandaloneDabsAndOriginalIdentity() throws {
        for marker in [false, true] {
            let store = InkStore()
            // The first surviving fragment would be only 0.25 points long.
            let points = [InkPoint(x: 0, y: 0), InkPoint(x: 100, y: 0)]
            if marker {
                store.addMarker(id: "line", points: points, displayID: 2, strokeWidth: 3)
            } else {
                store.addFreehand(id: "line", points: points, displayID: 2)
            }
            XCTAssertTrue(store.erase(at: .init(x: 14.25, y: 0), radius: 14, displayID: 2))
            XCTAssertEqual(store.items.map(\.id), ["line"])
            switch try XCTUnwrap(store.items.first).kind {
            case .marker(let points, _), .freehand(let points):
                XCTAssertEqual(try XCTUnwrap(points.first).x, 28.25, accuracy: 1e-8)
            default: XCTFail("Expected the substantial surviving stroke")
            }
            store.addFreehand(id: "dab", points: [.init(x: 200, y: 200)], displayID: 2)
            XCTAssertTrue(store.erase(at: .init(x: 80, y: 0), displayID: 2))
            XCTAssertNotNil(store.item(id: "dab"))
            XCTAssertTrue(store.items.allSatisfy(\.isValid))
        }
    }

    func testEraserGrazesWideMarkersWhileThinPensRetainRingSizedGap() throws {
        for marker in [false, true] {
            let store = InkStore()
            let points = [InkPoint(x: 0, y: 0), InkPoint(x: 100, y: 0)]
            if marker {
                store.addMarker(id: "stroke", points: points, displayID: 2)
                XCTAssertTrue(store.erase(at: .init(x: 50, y: 20), radius: 14, displayID: 2))
                XCTAssertEqual(store.items.count, 2)
            } else {
                store.addFreehand(id: "stroke", points: points, displayID: 2)
                XCTAssertTrue(store.erase(at: .init(x: 50, y: 0), radius: 14, displayID: 2))
                guard case .freehand(let points) = try XCTUnwrap(store.items.first).kind else { return XCTFail() }
                XCTAssertEqual(try XCTUnwrap(points.last).x, 36, accuracy: 1e-8)
            }
        }
    }

    func testEraseNeverInsertsPaddedFragmentsOutsideCoordinateDomain() {
        let store = InkStore()
        XCTAssertTrue(store.upsert(InkItem(id: "edge",
            kind: .freehand(points: [.init(x: -32_768, y: 0), .init(x: 0, y: 0)]),
            bounds: .init(x: -32_768, y: -8, width: 32_768, height: 16))))
        XCTAssertTrue(store.erase(at: .init(x: -16_000, y: 0)))
        XCTAssertEqual(store.items.count, 1, "Drop the fragment whose padding would make its bounds invalid")
        XCTAssertEqual(store.items.first?.id, "edge")
        XCTAssertTrue(store.items.allSatisfy(\.isValid))
    }

    func testExactSegmentCircleSplitsHorizontalDiagonalAndCurvedPolylines() throws {
        let horizontal = [InkPoint(x: 0, y: 0), InkPoint(x: 100, y: 0)]
        let split = InkStore.splitStrokePoints(horizontal, erasingAt: InkPoint(x: 50, y: 0), radius: 10)
        XCTAssertEqual(split, [[InkPoint(x: 0, y: 0), InkPoint(x: 40, y: 0)],
                               [InkPoint(x: 60, y: 0), InkPoint(x: 100, y: 0)]])
        let diagonal = InkStore.splitStrokePoints([InkPoint(x: 0, y: 0), InkPoint(x: 100, y: 100)],
                                                  erasingAt: InkPoint(x: 50, y: 50), radius: 10)
        XCTAssertEqual(diagonal.count, 2)
        XCTAssertEqual(try XCTUnwrap(diagonal.first?.last).x, 50 - 10 / sqrt(2), accuracy: 1e-8)
        XCTAssertEqual(try XCTUnwrap(diagonal.last?.first).y, 50 + 10 / sqrt(2), accuracy: 1e-8)
        let curve = [InkPoint(x: 0, y: 0), InkPoint(x: 25, y: 20), InkPoint(x: 50, y: 25),
                     InkPoint(x: 75, y: 20), InkPoint(x: 100, y: 0)]
        let curved = InkStore.splitStrokePoints(curve, erasingAt: InkPoint(x: 50, y: 25), radius: 12)
        XCTAssertEqual(curved.count, 2)
        XCTAssertEqual(curved.first?.first, curve.first)
        XCTAssertEqual(curved.last?.last, curve.last)
        for point in curved.flatMap({ $0 }) { XCTAssertGreaterThanOrEqual(hypot(point.x - 50, point.y - 25), 12 - 1e-8) }
    }

    func testStrokeSplittingNoOpTangencyDabsRepeatedPointsAndFullErase() {
        let p = InkPoint(x: 30, y: 30), q = InkPoint(x: 70, y: 30)
        XCTAssertEqual(InkStore.splitStrokePoints([], erasingAt: p, radius: 10), [])
        XCTAssertEqual(InkStore.splitStrokePoints([p], erasingAt: p, radius: 10), [])
        XCTAssertEqual(InkStore.splitStrokePoints([p, p], erasingAt: p, radius: 10), [])
        XCTAssertEqual(InkStore.splitStrokePoints([p, p, q], erasingAt: .init(x: 0, y: 0), radius: 10), [[p, p, q]])
        XCTAssertEqual(InkStore.splitStrokePoints([p, q], erasingAt: .init(x: 50, y: 40), radius: 10), [[p, q]])
        XCTAssertEqual(InkStore.splitStrokePoints([p, q], erasingAt: .init(x: 50, y: 30), radius: 100), [])
        XCTAssertEqual(InkStore.splitStrokePoints([p, q], erasingAt: p, radius: .nan), [[p, q]])
    }

    func testEraseSplitsBothStrokeKindsPreservingIdentityMetadataAndOrder() throws {
        let paths = [
            [InkPoint(x: 10, y: 40), InkPoint(x: 110, y: 40)],
            [InkPoint(x: 10, y: 10), InkPoint(x: 110, y: 110)],
            [InkPoint(x: 10, y: 10), InkPoint(x: 35, y: 45), InkPoint(x: 60, y: 60),
             InkPoint(x: 85, y: 45), InkPoint(x: 110, y: 10)]
        ]
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        for marker in [false, true] {
            for points in paths {
                let store = InkStore()
                let original = try XCTUnwrap(marker
                    ? store.addMarker(id: "stroke", points: points, displayID: 2, opacity: 0.7, now: timestamp)
                    : store.addFreehand(id: "stroke", points: points, displayID: 2, now: timestamp))
                store.select(id: original.id)
                let center = points.count == 2
                    ? InkPoint(x: 60, y: (points[0].y + points[1].y) / 2) : points[2]
                XCTAssertFalse(store.erase(at: center, displayID: 1))
                XCTAssertTrue(store.erase(at: center, displayID: 2, now: timestamp.addingTimeInterval(10)))
                XCTAssertEqual(store.items.count, 2)
                XCTAssertEqual(store.items.first?.id, original.id)
                XCTAssertNotEqual(store.items.last?.id, original.id)
                XCTAssertEqual(store.selectedItemID, original.id)
                for item in store.items {
                    XCTAssertEqual(item.colorHex, original.colorHex)
                    XCTAssertEqual(item.anchor, original.anchor)
                    XCTAssertEqual(item.createdAt, timestamp)
                    XCTAssertEqual(item.updatedAt, timestamp.addingTimeInterval(10))
                    XCTAssertTrue(item.isValid)
                    if marker, case .marker(_, let opacity) = item.kind { XCTAssertEqual(opacity, 0.7) }
                }
                XCTAssertTrue(store.erase(at: center, radius: 200, displayID: 2))
                XCTAssertTrue(store.items.isEmpty)
                XCTAssertNil(store.selectedItemID)
            }
        }
    }

    func testEraseShortensOnePieceKeepsIDAndUsesWideStrokeRadius() throws {
        let store = InkStore()
        store.addMarker(id: "wide", points: [.init(x: 20, y: 30), .init(x: 120, y: 30)],
                        displayID: 2, strokeWidth: 60)
        XCTAssertTrue(store.erase(at: .init(x: 20, y: 30), radius: 2, displayID: 2))
        XCTAssertEqual(store.items.map(\.id), ["wide"])
        guard case .marker(let points, _) = try XCTUnwrap(store.items.first).kind else { return XCTFail() }
        XCTAssertEqual(points.first?.x, 50) // 20 + radius 2 + extra half-width (60 - 4) / 2.
    }

    func testSelectivePlatterAndArrowEraseLeavesNeighborsUntouched() {
        let store = InkStore()
        let neighbor = InkItem(id: "neighbor", kind: .box(label: nil),
                               bounds: .init(x: 300, y: 300, width: 40, height: 40))
        store.upsert(neighbor)
        store.upsert(InkItem(id: "card", kind: .callout(text: "Erase me"),
                             bounds: .init(x: 20, y: 20, width: 100, height: 50)))
        XCTAssertTrue(store.erase(at: .init(x: 15, y: 30), radius: 6))
        XCTAssertEqual(store.items, [neighbor])
        store.upsert(InkItem(id: "arrow", kind: .arrow(from: .init(x: 0, y: 0),
            to: .init(x: 100, y: 100), label: nil), bounds: .init(x: 0, y: 0, width: 100, height: 100)))
        XCTAssertFalse(store.erase(at: .init(x: 10, y: 90), radius: 5))
        XCTAssertTrue(store.erase(at: .init(x: 50, y: 50), radius: 5))
        XCTAssertEqual(store.items, [neighbor])
    }

    func testWindowAnchoredStrokeEraseProjectsLocalPointIntoGlobalCoordinates() throws {
        for marker in [false, true] {
            let store = InkStore()
            let points = [InkPoint(x: -1100, y: -700), InkPoint(x: -900, y: -700)]
            let anchor = InkAnchor.window(windowID: 1, pid: 1,
                originBounds: .init(x: -1200, y: -800, width: 800, height: 600), spaceVisible: true)
            store.upsert(InkItem(id: "window", kind: marker ? .marker(points: points) : .freehand(points: points),
                bounds: .init(x: -1110, y: -710, width: 220, height: 20), anchor: anchor))
            XCTAssertTrue(store.erase(at: .init(x: 200, y: 100), displayID: 2,
                displayGlobalFrame: .init(x: -1200, y: -800, width: 1200, height: 800)))
            XCTAssertEqual(store.items.count, 2)
            XCTAssertTrue(store.items.allSatisfy { $0.anchor == anchor && $0.bounds.x < 0 })
        }
    }

    // MARK: - Persistence & Transient Status Invariants

    func testPersistentInkSurvivesTransientStatusExpiryAndEphemeralClear() {
        let store = InkStore()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        let persistent = InkItem(
            id: "answer-1",
            kind: .callout(text: "Keep this explanation on screen"),
            bounds: InkRect(x: 100, y: 120, width: 320, height: 90),
            createdAt: t0,
            updatedAt: t0
        )
        let ephemeral = InkItem(
            id: "hint-1",
            kind: .box(label: "Temporary"),
            bounds: InkRect(x: 40, y: 40, width: 120, height: 60),
            createdAt: t0,
            updatedAt: t0,
            ephemeral: true
        )
        store.upsert(persistent)
        store.upsert(ephemeral)

        store.setStatus(TransientStatus(
            id: "status-1",
            text: "Working on analysis…",
            level: "working",
            expiresAt: t0.addingTimeInterval(5)
        ))

        // Before expiry: status and both items remain.
        XCTAssertFalse(store.pruneExpiredStatus(now: t0.addingTimeInterval(4)))
        XCTAssertNotNil(store.transientStatus)
        XCTAssertEqual(store.items.count, 2)

        // At/after expiry: transient status expires cleanly, persistent ink untouched.
        XCTAssertTrue(store.pruneExpiredStatus(now: t0.addingTimeInterval(5)))
        XCTAssertNil(store.transientStatus)
        XCTAssertEqual(store.item(id: "answer-1"), persistent)
        XCTAssertFalse(persistent.ephemeral)

        // Explicit ephemeral clear removes only ephemeral items, never persistent answer ink.
        store.clearEphemeral()
        XCTAssertEqual(store.items.map(\.id), ["answer-1"])
    }

    // MARK: - Window Anchor Tracking & Drift Invariant

    func testWindowAnchorTracksTranslationAndMarksStaleWithoutDeleting() {
        let store = InkStore()
        let originWin = InkRect(x: 200, y: 100, width: 800, height: 600)
        let anchoredArrow = InkItem(
            id: "win-arrow",
            kind: .arrow(from: InkPoint(x: 240, y: 150), to: InkPoint(x: 340, y: 210), label: "Click here"),
            bounds: InkRect(x: 240, y: 150, width: 100, height: 60),
            anchor: .window(windowID: 42, pid: 1001, originBounds: originWin, spaceVisible: true)
        )
        let anchoredBox = InkItem(
            id: "win-box",
            kind: .box(label: "Form"),
            bounds: InkRect(x: 260, y: 180, width: 200, height: 120),
            anchor: .window(windowID: 99, pid: 1002, originBounds: originWin, spaceVisible: true)
        )
        store.upsert(anchoredArrow)
        store.upsert(anchoredBox)

        // 1. Window 42 moves by (+150, +40) with same size and stays visible -> offset updates cleanly, stays active.
        let movedWin42 = InkRect(x: 350, y: 140, width: 800, height: 600)
        store.reconcileWindows([
            ObservedWindowGeometry(windowID: 42, pid: 1001, bounds: movedWin42, spaceVisible: true),
            ObservedWindowGeometry(windowID: 99, pid: 1002, bounds: originWin, spaceVisible: true)
        ])
        let movedItem = try! XCTUnwrap(store.item(id: "win-arrow"))
        XCTAssertEqual(movedItem.anchorStatus, .active)
        XCTAssertEqual(movedItem.bounds, InkRect(x: 390, y: 190, width: 100, height: 60))
        XCTAssertEqual(movedItem.kind, .arrow(from: InkPoint(x: 390, y: 190), to: InkPoint(x: 490, y: 250), label: "Click here"))

        // 2. Window 42 goes off-Space -> marked stale, NOT deleted.
        store.reconcileWindows([
            ObservedWindowGeometry(windowID: 42, pid: 1001, bounds: movedWin42, spaceVisible: false),
            ObservedWindowGeometry(windowID: 99, pid: 1002, bounds: originWin, spaceVisible: true)
        ])
        XCTAssertEqual(store.item(id: "win-arrow")?.anchorStatus, .stale)
        XCTAssertEqual(store.items.count, 2)

        // 3. Window 42 returns to Space at same size -> restored to active.
        store.reconcileWindows([
            ObservedWindowGeometry(windowID: 42, pid: 1001, bounds: movedWin42, spaceVisible: true),
            ObservedWindowGeometry(windowID: 99, pid: 1002, bounds: originWin, spaceVisible: true)
        ])
        XCTAssertEqual(store.item(id: "win-arrow")?.anchorStatus, .active)

        // 4. Window 42 resizes -> marked stale, NOT deleted.
        let resizedWin42 = InkRect(x: 350, y: 140, width: 960, height: 640)
        store.reconcileWindows([
            ObservedWindowGeometry(windowID: 42, pid: 1001, bounds: resizedWin42, spaceVisible: true),
            ObservedWindowGeometry(windowID: 99, pid: 1002, bounds: originWin, spaceVisible: true)
        ])
        XCTAssertEqual(store.item(id: "win-arrow")?.anchorStatus, .stale)
        XCTAssertNotNil(store.item(id: "win-arrow"))

        // 5. Window 99 scrolls -> marked stale, NOT deleted; stays stale on next tick.
        store.reconcileWindows([
            ObservedWindowGeometry(windowID: 99, pid: 1002, bounds: originWin, spaceVisible: true, contentScrollChanged: true)
        ])
        XCTAssertEqual(store.item(id: "win-box")?.anchorStatus, .stale)
        store.reconcileWindows([
            ObservedWindowGeometry(windowID: 99, pid: 1002, bounds: originWin, spaceVisible: true, contentScrollChanged: false)
        ])
        XCTAssertEqual(store.item(id: "win-box")?.anchorStatus, .stale)

        // 6. Window closes (omitted from observed windows) -> remains visible as stale until cleared.
        store.reconcileWindows([])
        XCTAssertEqual(store.item(id: "win-arrow")?.anchorStatus, .stale)
        XCTAssertEqual(store.item(id: "win-box")?.anchorStatus, .stale)
        XCTAssertEqual(store.items.count, 2)
    }

    // MARK: - Interactive Mutations & Export

    func testSelectMoveResizeFreehandSelectiveEraseClearAndCopyExport() throws {
        let store = InkStore()
        let diagram = InkItem(
            id: "diag-1",
            kind: .diagram(
                title: "Pipeline",
                nodes: [
                    InkDiagramNode(id: "a", label: "Capture", frame: InkRect(x: 10, y: 40, width: 100, height: 40)),
                    InkDiagramNode(id: "b", label: "Render", frame: InkRect(x: 150, y: 40, width: 100, height: 40))
                ],
                edges: [InkDiagramEdge(fromNodeID: "a", toNodeID: "b", label: "events")]
            ),
            bounds: InkRect(x: 50, y: 50, width: 280, height: 120)
        )
        store.upsert(diagram)

        store.select(id: "diag-1")
        XCTAssertEqual(store.selectedItemID, "diag-1")

        XCTAssertTrue(store.move(id: "diag-1", dx: 25, dy: -10))
        XCTAssertEqual(store.item(id: "diag-1")?.bounds, InkRect(x: 75, y: 40, width: 280, height: 120))

        XCTAssertTrue(store.resize(id: "diag-1", to: InkRect(x: 75, y: 40, width: 560, height: 240)))
        let resized = try XCTUnwrap(store.item(id: "diag-1"))
        XCTAssertEqual(resized.bounds, InkRect(x: 75, y: 40, width: 560, height: 240))
        if case let .diagram(_, nodes, _) = resized.kind {
            XCTAssertEqual(nodes[0].frame.x, 20, accuracy: 0.01)
            XCTAssertEqual(nodes[0].frame.width, 200, accuracy: 0.01)
        } else {
            XCTFail("Expected diagram kind")
        }

        // Add freehand stroke
        let freehand = try XCTUnwrap(store.addFreehand(
            id: "stroke-1",
            points: [InkPoint(x: 10, y: 10), InkPoint(x: 40, y: 30), InkPoint(x: 80, y: 20)],
            displayID: 7,
            colorHex: "#F59E0B"
        ))
        XCTAssertEqual(freehand.anchor, .display(displayID: 7))
        XCTAssertFalse(freehand.ephemeral)
        XCTAssertEqual(store.items.count, 2)

        // Export copy payload for single item & all items
        let singlePayload = try XCTUnwrap(store.exportCopyPayload(id: "diag-1"))
        XCTAssertEqual(singlePayload.itemID, "diag-1")
        XCTAssertTrue(singlePayload.summaryText.contains("Pipeline"))
        XCTAssertTrue(singlePayload.summaryText.contains("Capture"))
        XCTAssertTrue(singlePayload.json.contains("\"diag-1\""))

        let allPayload = try XCTUnwrap(store.exportCopyPayload(id: nil))
        XCTAssertNil(allPayload.itemID)
        XCTAssertTrue(allPayload.summaryText.contains("Pipeline"))
        XCTAssertTrue(allPayload.summaryText.contains("Freehand (stroke-1): 3 points"))

        // Selective erase removes only the chosen item
        XCTAssertTrue(store.remove(id: "diag-1"))
        XCTAssertNil(store.selectedItemID)
        XCTAssertEqual(store.items.map(\.id), ["stroke-1"])

        // Clear all removes remaining items
        store.clearAll()
        XCTAssertTrue(store.items.isEmpty)
        XCTAssertNil(store.exportCopyPayload(id: nil))
    }

    // MARK: - Control Lease Invariant

    func testControlLeaseForcesClickThroughAndBlocksEditModeUntilReleased() {
        let store = InkStore()
        XCTAssertEqual(store.mode, .clickThrough)
        XCTAssertTrue(store.setMode(.editInk))
        XCTAssertEqual(store.mode, .editInk)
        store.setEditTool(.freehand)

        // Activating control lease immediately forces clickThrough and resets tool.
        store.setControlLeaseActive(true)
        XCTAssertTrue(store.controlLeaseActive)
        XCTAssertEqual(store.mode, .clickThrough)
        XCTAssertEqual(store.editTool, .select)

        // Attempting to enter editInk while lease is active is refused.
        XCTAssertFalse(store.setMode(.editInk))
        XCTAssertEqual(store.mode, .clickThrough)

        // Releasing lease allows editInk again.
        store.setControlLeaseActive(false)
        XCTAssertTrue(store.setMode(.editInk))
        XCTAssertEqual(store.mode, .editInk)
    }

    // MARK: - InkEvent JSON Round-Trip

    func testInkEventJSONRoundTripForAllVariants() throws {
        let t = Date(timeIntervalSince1970: 1_750_000_000)
        let events: [InkEvent] = [
            .upsert(InkItem(
                id: "c1",
                kind: .callout(text: "Hello"),
                bounds: InkRect(x: 10, y: 20, width: 200, height: 80),
                colorHex: "#38BDF8",
                strokeWidth: 2.0,
                anchor: .display(displayID: 1),
                anchorStatus: .active,
                createdAt: t,
                updatedAt: t,
                ephemeral: false
            )),
            .upsert(InkItem(
                id: "b1",
                kind: .box(label: "Region"),
                bounds: InkRect(x: 5, y: 6, width: 100, height: 50),
                anchor: .window(windowID: 55, pid: 777, originBounds: InkRect(x: 0, y: 0, width: 500, height: 400), spaceVisible: true),
                anchorStatus: .stale,
                createdAt: t,
                updatedAt: t
            )),
            .upsert(InkItem(
                id: "a1",
                kind: .arrow(from: InkPoint(x: 1, y: 2), to: InkPoint(x: 30, y: 40), label: "Next"),
                bounds: InkRect(x: 1, y: 2, width: 29, height: 38),
                createdAt: t,
                updatedAt: t
            )),
            .upsert(InkItem(
                id: "f1",
                kind: .freehand(points: [InkPoint(x: 0, y: 0), InkPoint(x: 10, y: 12)]),
                bounds: InkRect(x: 0, y: 0, width: 24, height: 24),
                createdAt: t,
                updatedAt: t
            )),
            .upsert(InkItem(
                id: "d1",
                kind: .diagram(
                    title: "Flow",
                    nodes: [InkDiagramNode(id: "n1", label: "Start", frame: InkRect(x: 8, y: 28, width: 80, height: 32), colorHex: "#10B981")],
                    edges: [InkDiagramEdge(fromNodeID: "n1", toNodeID: "n1", label: "loop")]
                ),
                bounds: InkRect(x: 0, y: 0, width: 200, height: 120),
                createdAt: t,
                updatedAt: t
            )),
            .remove(id: "c1"),
            .clear,
            .status(TransientStatus(id: "s1", text: "Syncing", level: "working", expiresAt: t.addingTimeInterval(10))),
            .status(nil),
            .mode(.editInk),
            .lease(active: true)
        ]

        let encoder = InkCodec.makeEncoder()
        let decoder = InkCodec.makeDecoder()

        for event in events {
            let encoded = try encoder.encode(event)
            let decoded = try decoder.decode(InkEvent.self, from: encoded)
            XCTAssertEqual(decoded, event)
        }
    }

    func testLeaseGenerationDecodesAndEncodesWithAndWithoutOptionalGeneration() throws {
        for (json, expected) in [
            (#"{"type":"ink.lease","active":true,"generation":7}"#, InkEvent.lease(active: true, generation: 7)),
            (#"{"type":"ink.lease","active":true}"#, InkEvent.lease(active: true))
        ] {
            XCTAssertEqual(try InkCodec.makeDecoder().decode(InkEvent.self, from: Data(json.utf8)), expected)
            let encoded = try InkCodec.makeEncoder().encode(expected)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            if case .lease(_, let generation) = expected {
                XCTAssertEqual(body["generation"] as? Int, generation)
                XCTAssertEqual(body.keys.contains("generation"), generation != nil)
            }
            XCTAssertEqual(try InkCodec.makeDecoder().decode(InkEvent.self, from: encoded), expected)
        }
    }

    // MARK: - LiveStateStream SSE Parser & Backoff

    func testFractionalAndWholeSecondWireDates() throws {
        for stamp in ["2026-12-15T18:00:00.123Z", "2026-12-15T18:00:00Z"] {
            let json = """
            {"type":"ink.upsert","item":{"id":"dated","kind":{"type":"box"},
            "bounds":{"x":1,"y":2,"width":50,"height":30},"createdAt":"\(stamp)","updatedAt":"\(stamp)"}}
            """
            let event = try InkCodec.makeDecoder().decode(InkEvent.self, from: Data(json.utf8))
            guard case .upsert(let item) = event else { return XCTFail("Expected ink.upsert") }
            let formatter = ISO8601DateFormatter()
            let wholeSecond = try XCTUnwrap(formatter.date(from: "2026-12-15T18:00:00Z"))
            XCTAssertEqual(item.createdAt.timeIntervalSince(wholeSecond), stamp.contains(".123") ? 0.123 : 0,
                           accuracy: 0.00001)
        }
    }

    func testWireCannotEnterEditModeOrChangeHostLease() throws {
        let store = InkStore()
        XCTAssertFalse(store.applyWireEvent(.mode(.editInk)))
        XCTAssertEqual(store.mode, .clickThrough)
        XCTAssertFalse(store.applyWireEvent(.lease(active: true)))
        XCTAssertFalse(store.controlLeaseActive)
        XCTAssertTrue(store.setMode(.editInk)) // Only the explicit local API enters edit mode.
        XCTAssertTrue(store.applyWireEvent(.mode(.clickThrough)))
        XCTAssertEqual(store.mode, .clickThrough)
        store.setControlLeaseActive(true)
        XCTAssertFalse(store.applyWireEvent(.lease(active: false)))
        XCTAssertTrue(store.controlLeaseActive)
        XCTAssertFalse(store.setMode(.editInk))
        store.setControlLeaseActive(false)
        XCTAssertTrue(store.setMode(.editInk))
        #if os(macOS)
        let controller = InkOverlayController(store: store, presentsPanels: false)
        defer { controller.shutdown() }
        controller.setControlLeaseActive(true)
        try controller.apply(eventData: Data(#"{"type":"ink.lease","active":false}"#.utf8))
        try controller.apply(eventData: Data(#"{"type":"ink.mode","mode":"editInk"}"#.utf8))
        XCTAssertTrue(store.controlLeaseActive)
        XCTAssertEqual(store.mode, .clickThrough)
        #endif
    }

    func testSSEOneByteUTF8CursorCommitAndIncompleteEOF() {
        var parser = SSEParser()
        let raw = "id: committed\ndata: 😀 中文 “café”\n\nid: incomplete\ndata: partial"
        var messages: [SSEMessage] = []
        for byte in raw.utf8 { messages += parser.feed(Data([byte])) }
        XCTAssertEqual(messages, [SSEMessage(id: "committed", data: "😀 中文 “café”")])
        XCTAssertEqual(parser.lastEventID, "committed")
        XCTAssertTrue(parser.finish().isEmpty)
        XCTAssertEqual(parser.bufferedByteCount, 0)
        XCTAssertEqual(parser.lastEventID, "committed")
        XCTAssertTrue(parser.feed("id: next\ndata: ready\n").isEmpty)
        XCTAssertEqual(parser.lastEventID, "committed")
        XCTAssertEqual(parser.feed("\n").first?.id, "next")
        XCTAssertEqual(parser.lastEventID, "next")
        XCTAssertTrue(parser.feed("id: cursor-only\n").isEmpty)
        XCTAssertEqual(parser.lastEventID, "next")
        XCTAssertTrue(parser.feed("\n").isEmpty)
        XCTAssertEqual(parser.lastEventID, "cursor-only")
    }

    func testSSEOversizedFramesAreDroppedBoundedAndRecover() {
        var parser = SSEParser()
        _ = parser.feed("id: good\ndata: ok\n\n")
        _ = parser.feed("id: must-not-commit\n")
        for _ in 0..<300 { XCTAssertTrue(parser.feed(Data(repeating: 120, count: 1024)).isEmpty) }
        XCTAssertLessThanOrEqual(parser.bufferedByteCount, SSEParser.maximumEventBytes)
        XCTAssertTrue(parser.feed("\n\n").isEmpty)
        XCTAssertEqual(parser.lastEventID, "good")
        _ = parser.feed("id: huge-frame\n")
        for _ in 0..<6 {
            _ = parser.feed("data: " + String(repeating: "x", count: 200_000) + "\n")
            XCTAssertLessThanOrEqual(parser.bufferedByteCount, SSEParser.maximumEventBytes)
        }
        XCTAssertTrue(parser.feed("\n").isEmpty)
        XCTAssertEqual(parser.lastEventID, "good")
        XCTAssertEqual(parser.feed("id: recovered\nretry: 1\ndata: safe\n\n").first,
                       SSEMessage(id: "recovered", data: "safe", retryMilliseconds: 500))
        XCTAssertEqual(parser.feed("retry: 99999999\ndata: retry\n\n").first?.retryMilliseconds, 60_000)
        let config = LiveStateStreamConfiguration(url: URL(string: "https://example.invalid/events")!)
        XCTAssertEqual(config.reconnectDelay(attempt: 0, serverRetryMilliseconds: 1000), 1)
        XCTAssertEqual(config.reconnectDelay(attempt: 1, serverRetryMilliseconds: 1000), 2)
        XCTAssertEqual(config.reconnectDelay(attempt: 30, serverRetryMilliseconds: 1000), 15)
        XCTAssertEqual(LiveStateStreamClient.sessionConfiguration().timeoutIntervalForRequest, 3600)
        XCTAssertEqual(LiveStateStreamClient.sessionConfiguration().timeoutIntervalForResource, 604_800)
    }

    func testLiveStreamTerminalHTTPStatusesDoNotReconnect() async throws {
        for status in [204, 401, 403, 404, 405] {
            XCTAssertTrue(LiveStateStreamClient.isTerminalHTTPStatus(status))
            let url = URL(string: "https://example.invalid/\(status)/\(UUID().uuidString)")!
            let sessionConfig = LiveStateStreamClient.sessionConfiguration()
            sessionConfig.protocolClasses = [SyntheticStreamProtocol.self]
            let session = URLSession(configuration: sessionConfig)
            defer { session.invalidateAndCancel() }
            let client = LiveStateStreamClient(configuration: .init(url: url), session: session)
            let stopped = expectation(description: "HTTP \(status)")
            client.start { event in
                if event == .disconnected(reason: "HTTP \(status)") { stopped.fulfill() }
            }
            await fulfillment(of: [stopped], timeout: 5)
            for _ in 0..<100 where client.isRunning { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertFalse(client.isRunning)
            try await Task.sleep(for: .milliseconds(550))
            XCTAssertEqual(SyntheticStreamProtocol.state.requests(for: url).count, 1)
        }
    }

    func testLiveStreamDisconnectReplaysOnlyCompletedCursor() async throws {
        let url = URL(string: "https://example.invalid/cursor/\(UUID().uuidString)")!
        let config = LiveStateStreamClient.sessionConfiguration()
        config.protocolClasses = [SyntheticStreamProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = LiveStateStreamClient(configuration: .init(url: url), session: session)
        let received = expectation(description: "Completed event")
        let stopped = expectation(description: "Next request stops")
        let counter = StreamCounter()
        client.start { event in
            switch event {
            case .stateUpdate(_, let data, _):
                counter.increment()
                XCTAssertEqual(data, "complete")
                received.fulfill()
            case .disconnected(reason: "HTTP 204"): stopped.fulfill()
            default: break
            }
        }
        await fulfillment(of: [received, stopped], timeout: 5)
        client.stop()
        let requests = SyntheticStreamProtocol.state.requests(for: url)
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "Last-Event-ID"), "one")
        XCTAssertEqual(counter.value, 1) // Incomplete id:two/data never dispatched.
    }

    func testLiveStreamConcurrentStartStopAndCallbackCancellation() async throws {
        let config = LiveStateStreamClient.sessionConfiguration()
        config.protocolClasses = [SyntheticStreamProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = LiveStateStreamClient(configuration: .init(url: URL(string: "https://example.invalid/204/stress")!),
                                           session: session)
        let counter = StreamCounter()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<100 {
                group.addTask {
                    client.start { _ in counter.increment() }
                    client.stop()
                }
            }
        }
        client.stop()
        let stoppedCount = counter.value
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(client.isRunning)
        XCTAssertEqual(counter.value, stoppedCount, "No callbacks after stop returns")

        // A callback may synchronously stop the client without deadlocking.
        let stoppedInCallback = expectation(description: "Reentrant stop")
        client.start { _ in
            client.stop()
            stoppedInCallback.fulfill()
        }
        await fulfillment(of: [stoppedInCallback], timeout: 5)
        XCTAssertFalse(client.isRunning)
    }

    func testLiveStreamEmptySuccessDoesNotResetBackoff() async throws {
        let url = URL(string: "https://example.invalid/empty/\(UUID().uuidString)")!
        let config = LiveStateStreamClient.sessionConfiguration()
        config.protocolClasses = [SyntheticStreamProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = LiveStateStreamClient(configuration: .init(url: url), session: session)
        let stopped = expectation(description: "Three empty successes")
        let disconnects = StreamCounter()
        client.start { event in
            if event == .disconnected(reason: "Stream ended") {
                disconnects.increment()
                if disconnects.value == 3 {
                    client.stop()
                    stopped.fulfill()
                }
            }
        }
        await fulfillment(of: [stopped], timeout: 5)
        defer { client.stop() }
        let times = SyntheticStreamProtocol.state.times(for: url)
        XCTAssertEqual(times.count, 3)
        if times.count == 3 {
            XCTAssertGreaterThanOrEqual(times[1] - times[0], 0.45)
            XCTAssertGreaterThanOrEqual(times[2] - times[1], 0.9)
        }
    }

    func testSSEParserHandlesMultilineCommentsEventTypesIDsAndPartialChunks() throws {
        var parser = SSEParser()

        // Feed arbitrary partial chunks, comments, CRLF, multi-line data, and split multi-byte UTF-8.
        let raw = """
        : heartbeat comment\r
        id: evt-1\r
        event: host.state\r
        retry: 2500\r
        data: line one\r
        data: line two — café\r
        \r
        id: evt-2\n\
        event: ink.clear\n\
        data: {}\n\
        \n
        """
        let fullData = Data(raw.utf8)
        var messages: [SSEMessage] = []
        var offset = 0
        // Feed 5-byte chunks to force splits mid-line and mid-UTF-8 character ("—" is 3 bytes, "é" is 2 bytes).
        while offset < fullData.count {
            let end = min(fullData.count, offset + 5)
            messages.append(contentsOf: parser.feed(fullData.subdata(in: offset..<end)))
            offset = end
        }
        messages.append(contentsOf: parser.finish())

        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages[0], SSEMessage(
            id: "evt-1",
            event: "host.state",
            data: "line one\nline two — café",
            retryMilliseconds: 2500
        ))
        XCTAssertEqual(messages[1], SSEMessage(
            id: "evt-2",
            event: "ink.clear",
            data: "{}",
            retryMilliseconds: nil
        ))
        XCTAssertEqual(parser.lastEventID, "evt-2")
        XCTAssertEqual(parser.lastRetryMilliseconds, 2500)

        // Verify LiveStreamEvent decoding for both generic state updates and ink.* events.
        let stateEvent = LiveStreamEvent.decode(from: messages[0])
        XCTAssertEqual(stateEvent, .stateUpdate(eventName: "host.state", data: "line one\nline two — café", id: "evt-1"))

        let inkEvent = LiveStreamEvent.decode(from: messages[1])
        XCTAssertEqual(inkEvent, .ink(.clear, id: "evt-2"))

        // Verify bounded exponential backoff calculation.
        let config = LiveStateStreamConfiguration(
            url: URL(string: "https://example.invalid/events")!,
            initialReconnectDelay: 0.5,
            maxReconnectDelay: 5.0,
            backoffMultiplier: 2.0
        )
        XCTAssertEqual(config.reconnectDelay(attempt: 0), 0.5, accuracy: 0.001)
        XCTAssertEqual(config.reconnectDelay(attempt: 1), 1.0, accuracy: 0.001)
        XCTAssertEqual(config.reconnectDelay(attempt: 2), 2.0, accuracy: 0.001)
        XCTAssertEqual(config.reconnectDelay(attempt: 3), 4.0, accuracy: 0.001)
        XCTAssertEqual(config.reconnectDelay(attempt: 4), 5.0, accuracy: 0.001)
        XCTAssertEqual(config.reconnectDelay(attempt: 20), 5.0, accuracy: 0.001)
    }

    // MARK: - AppKit Overlay Controller Smoke Test

    #if os(macOS)
    // MARK: - Native approval (offscreen; never activates or changes the user's host)

    private func makeApprovalController() -> InkOverlayController {
        let controller = InkOverlayController(presentsPanels: false)
        controller.approvalArmingDelay = 0
        controller.isApplicationActive = { false }
        return controller
    }

    private func approvalButton(_ title: String, controller: InkOverlayController) throws -> NSButton {
        try XCTUnwrap(approvalSubviews(controller).compactMap { $0 as? NSButton }.first { $0.title == title })
    }

    private func approvalSubviews(_ controller: InkOverlayController) -> [NSView] {
        var found: [NSView] = []
        var remaining = controller.approvalPanel?.contentView.map { [$0] } ?? []
        while let view = remaining.popLast() {
            found.append(view)
            remaining.append(contentsOf: view.subviews)
        }
        return found
    }

    private func approvalStatusText(_ controller: InkOverlayController) -> String? {
        approvalSubviews(controller).compactMap { $0 as? NSTextField }.first {
            $0.accessibilityIdentifier() == "approval-status"
        }?.stringValue
    }

    func testMalformedNamedApprovalSSEClearsPriorActionableRequest() throws {
        let controller = makeApprovalController()
        defer { controller.shutdown() }
        for body in ["", "not json", "[]", #""bad""#, "null", #"{"type":"ink.clear"}"#] {
            controller.apply(event: .approval(approvalPrompt()))
            XCTAssertTrue(try approvalButton("Allow", controller: controller).isEnabled)
            var parser = SSEParser()
            let message = try XCTUnwrap(parser.feed("id: malformed\nevent: ink.approval\ndata: \(body)\n\n").first)
            let decoded = LiveStreamEvent.decode(from: message)
            XCTAssertEqual(decoded, .ink(.approval(nil), id: "malformed"))
            if case .ink(let event, _) = decoded { controller.apply(event: event) }
            XCTAssertNil(controller.pendingApproval, body)
            XCTAssertFalse(try approvalButton("Allow", controller: controller).isEnabled)
            XCTAssertFalse(try approvalButton("Deny", controller: controller).isEnabled)
        }
        var parser = SSEParser()
        let noData = try XCTUnwrap(parser.feed("event: ink.approval\n\n").first)
        XCTAssertEqual(LiveStreamEvent.decode(from: noData), .ink(.approval(nil), id: nil))
    }

    func testApprovalPanelRegisteredBeforeFirstPrompt() throws {
        let controller = InkOverlayController(presentsPanels: false)
        defer { controller.shutdown() }
        let panel = try XCTUnwrap(controller.approvalPanel)
        XCTAssertNil(controller.pendingApproval)
        XCTAssertFalse(panel.isVisible)
        XCTAssertGreaterThan(panel.windowNumber, 0)
        XCTAssertTrue(controller.overlayWindowIDs.contains(panel.windowNumber))
        XCTAssertEqual(panel.sharingType, .none)
        XCTAssertTrue(panel.ignoresMouseEvents)
    }

    func testApprovalArmingBlocksFirstAppearanceAndPromptSwapIncludingDirectActions() async throws {
        let controller = InkOverlayController(presentsPanels: false)
        defer { controller.shutdown() }
        XCTAssertEqual(controller.approvalArmingDelay, 0.6)
        controller.approvalArmingDelay = 0.05
        controller.isApplicationActive = { false }
        var decisions: [String] = []
        controller.onRespondApproval = { prompt, decision in decisions.append("\(prompt.id):\(decision)") }
        for (id, decision) in [("first", "Allow"), ("second", "Deny")] {
            controller.apply(event: .approval(approvalPrompt(id: id)))
            let allow = try approvalButton("Allow", controller: controller)
            let deny = try approvalButton("Deny", controller: controller)
            XCTAssertFalse(allow.isEnabled)
            XCTAssertFalse(deny.isEnabled)
            for button in [allow, deny] {
                _ = button.sendAction(button.action, to: button.target)
            }
            XCTAssertEqual(decisions.count, id == "first" ? 0 : 1, "Handler must also reject unarmed actions")
            try await waitForInk { allow.isEnabled && deny.isEnabled }
            try approvalButton(decision, controller: controller).performClick(nil)
        }
        XCTAssertEqual(decisions, ["first:allow", "second:deny"])
    }

    func testApprovalArmingIgnoresOldPromptTimersAndRearmsAfterHideAndClear() async throws {
        let controller = InkOverlayController(presentsPanels: false)
        defer { controller.shutdown() }
        controller.isApplicationActive = { false }
        controller.approvalArmingDelay = 0.02
        controller.apply(event: .approval(approvalPrompt(id: "first")))
        await Task.yield() // Start the old timer before swapping to a slower one.
        controller.approvalArmingDelay = 0.15
        let second = approvalPrompt(id: "second")
        controller.apply(event: .approval(second))
        let allow = try approvalButton("Allow", controller: controller)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertFalse(allow.isEnabled, "An earlier prompt's timer cannot arm its replacement")
        try await waitForInk { allow.isEnabled }
        controller.approvalArmingDelay = 0.05
        for hide in ["foreground", "lease", "clear"] {
            switch hide {
            case "foreground": controller.isApplicationActive = { true }
            case "lease": controller.setControlLeaseActive(true)
            default: controller.apply(event: .approval(nil))
            }
            XCTAssertFalse(allow.isEnabled)
            try await Task.sleep(for: .milliseconds(70))
            XCTAssertFalse(allow.isEnabled, "A hidden/cleared panel must stay disarmed")
            switch hide {
            case "foreground": controller.isApplicationActive = { false }
            case "lease": controller.setControlLeaseActive(false)
            default: controller.apply(event: .approval(second))
            }
            XCTAssertFalse(allow.isEnabled, "Reappearance must arm again even with the same ID")
            try await waitForInk { allow.isEnabled }
        }
        controller.apply(event: .approval(approvalPrompt(id: "shutdown")))
        controller.shutdown()
        try await Task.sleep(for: .milliseconds(70))
        XCTAssertNil(controller.approvalPanel)
        XCTAssertFalse(allow.isEnabled)
    }

    func testApprovalShutdownReleasesCallbackOwnersAndRestoresSafeDefaults() throws {
        let controller = makeApprovalController()
        defer { controller.shutdown() }
        var owner: NSObject? = NSObject()
        weak var retainedOwner = owner
        controller.onOpenAmplifier = { [owner] in _ = owner }
        controller.isApplicationActive = { [owner] in owner == nil }
        owner = nil
        XCTAssertNotNil(retainedOwner)
        controller.shutdown()
        XCTAssertNil(retainedOwner, "Shutdown must release both captured callback owners")
        XCTAssertNotNil(controller.onOpenAmplifier, "Restore the default Open action, not a stale owner")
        XCTAssertEqual(controller.isApplicationActive(), NSApp?.isActive ?? false)
    }

    func testApprovalPanelVisibilityPrivacyAndLeaseGate() async throws {
        let controller = InkOverlayController(presentsPanels: false)
        defer { controller.shutdown() }
        var foreground = true
        controller.isApplicationActive = { foreground }
        let prompt = approvalPrompt()
        controller.apply(event: .approval(prompt))
        let panel = try XCTUnwrap(controller.approvalPanel)
        XCTAssertEqual(controller.pendingApproval, prompt)
        XCTAssertFalse(controller.shouldShowApprovalPanel)
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertFalse(panel.isVisible)
        XCTAssertEqual(panel.sharingType, .none)
        XCTAssertTrue(controller.overlayWindowIDs.contains(panel.windowNumber))
        XCTAssertTrue(panel.styleMask.contains([.borderless, .nonactivatingPanel]))
        XCTAssertEqual(panel.level, .floating)
        XCTAssertFalse(panel.hidesOnDeactivate)
        XCTAssertTrue(panel.collectionBehavior.contains([.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]))
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)
        foreground = false
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        try await waitForInk { controller.shouldShowApprovalPanel && !panel.ignoresMouseEvents }
        XCTAssertFalse(panel.isVisible, "Headless tests must not order even eligible panels")
        controller.setControlLeaseActive(true)
        XCTAssertFalse(controller.shouldShowApprovalPanel)
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertFalse(panel.isVisible)
        controller.setControlLeaseActive(false)
        XCTAssertTrue(controller.shouldShowApprovalPanel)
        foreground = true
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        XCTAssertTrue(panel.ignoresMouseEvents, "Foreground notification must hide synchronously")
        try await waitForInk { panel.ignoresMouseEvents }
        XCTAssertFalse(controller.shouldShowApprovalPanel)
        controller.apply(event: .approval(nil))
        XCTAssertNil(controller.pendingApproval)
        XCTAssertFalse(controller.shouldShowApprovalPanel)
    }

    func testApprovalButtonsSingleSubmitReplayAndExactRequestState() throws {
        let controller = makeApprovalController()
        defer { controller.shutdown() }
        controller.isApplicationActive = { false }
        var decisions: [String] = []
        controller.onRespondApproval = { prompt, decision in
            XCTAssertEqual(prompt, self.approvalPrompt())
            decisions.append(decision)
        }
        controller.apply(event: .approval(approvalPrompt()))
        let allow = try approvalButton("Allow", controller: controller)
        let deny = try approvalButton("Deny", controller: controller)
        allow.performClick(nil)
        deny.performClick(nil)
        allow.performClick(nil)
        XCTAssertEqual(decisions, ["allow"])
        XCTAssertFalse(allow.isEnabled)
        XCTAssertFalse(deny.isEnabled)
        XCTAssertEqual(approvalStatusText(controller), "Sending decision…")
        controller.apply(event: .approval(approvalPrompt()))
        XCTAssertFalse(allow.isEnabled, "SSE replay must not permit a second submission")
        controller.setApprovalSubmissionState(requestID: "another-id", submitting: false)
        XCTAssertFalse(allow.isEnabled)
        controller.setApprovalSubmissionState(requestID: "approval-1", submitting: false, errorMessage: "Try again")
        XCTAssertTrue(allow.isEnabled)
        XCTAssertEqual(approvalStatusText(controller), "Try again")
        deny.performClick(nil)
        XCTAssertEqual(decisions, ["allow", "deny"])
    }

    func testApprovalInvalidUnsupportedOptionsAndLeaseCannotSubmit() throws {
        let controller = makeApprovalController()
        defer { controller.shutdown() }
        controller.isApplicationActive = { false }
        var decisions: [String] = []
        controller.onRespondApproval = { _, decision in decisions.append(decision) }
        var prompt = approvalPrompt()
        prompt.options = ["deny", "future-option"]
        controller.apply(event: .approval(prompt))
        XCTAssertFalse(try approvalButton("Allow", controller: controller).isEnabled)
        controller.setControlLeaseActive(true)
        try approvalButton("Deny", controller: controller).performClick(nil)
        XCTAssertTrue(decisions.isEmpty)
        prompt.title = " \n"
        controller.apply(event: .approval(prompt))
        XCTAssertNil(controller.pendingApproval)
        XCTAssertFalse(controller.shouldShowApprovalPanel)
    }

    func testApprovalOpenAndShutdownRemoveStateAndObserversThenRebuild() async throws {
        let controller = InkOverlayController(presentsPanels: false)
        defer { controller.shutdown() }
        controller.isApplicationActive = { false }
        var opened = 0
        controller.onOpenAmplifier = { opened += 1 }
        controller.apply(event: .approval(approvalPrompt()))
        try approvalButton("Open Amplifier", controller: controller).performClick(nil)
        XCTAssertEqual(opened, 1)
        let oldPanel = try XCTUnwrap(controller.approvalPanel)
        controller.shutdown()
        XCTAssertNil(controller.pendingApproval)
        XCTAssertNil(controller.approvalPanel)
        XCTAssertNil(controller.onRespondApproval)
        XCTAssertFalse(controller.overlayWindowIDs.contains(oldPanel.windowNumber))
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        await Task.yield()
        XCTAssertNil(controller.approvalPanel, "Retired observers must not rebuild a stale panel")
        controller.syncScreens()
        controller.isApplicationActive = { false }
        controller.apply(event: .approval(approvalPrompt(id: "rebuilt")))
        XCTAssertFalse(controller.approvalPanel === oldPanel)
        XCTAssertTrue(controller.shouldShowApprovalPanel)
        XCTAssertEqual(approvalSubviews(controller).compactMap { $0 as? NSButton }.count, 3)
    }

    func testHostInkBridgeApprovalPostsExactDecisionScopeAndClearsOnSuccess() async throws {
        for (status, decision, hash, scope) in [(200, "Allow", "synthetic-hash" as String?, "session" as String?),
                                                (204, "Deny", nil, nil)] {
            let fixture = makeHostInkFixture()
            let controller = makeApprovalController()
            controller.isApplicationActive = { false }
            let bridge = HostInkBridge(configuration: .init(baseURL: fixture.url, headers: fixture.headers),
                                       controller: controller, session: fixture.session)
            defer { bridge.stop(); controller.shutdown(); fixture.close() }
            bridge.start()
            try await waitForInk { bridge.isConnected && bridge.lastConfirmedWindowIDs != nil }
            fixture.setApprovalResponse(status: status)
            let prompt = approvalPrompt(hash: hash, scope: scope)
            try fixture.send(.approval(prompt))
            try await waitForInk { controller.pendingApproval == prompt }
            try await waitForInk { bridge.lastConfirmedWindowIDs == controller.overlayWindowIDs }
            XCTAssertTrue(controller.overlayWindowIDs.contains(try XCTUnwrap(controller.approvalPanel).windowNumber))
            try approvalButton(decision, controller: controller).performClick(nil)
            try await waitForInk { controller.pendingApproval == nil && fixture.approvalResponses.count == 1 }
            let request = try XCTUnwrap(fixture.approvalResponses.first)
            XCTAssertEqual(request.url?.path, "/api/ink/approval-respond")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            for (key, value) in fixture.headers { XCTAssertEqual(request.value(forHTTPHeaderField: key), value) }
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: String])
            var expected = ["sessionId": prompt.sessionId, "id": prompt.id, "decision": decision.lowercased()]
            if let hash { expected["expectedRequestHash"] = hash }
            if let scope { expected["expectedApprovalScope"] = scope }
            XCTAssertEqual(body, expected)
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(fixture.approvalResponses.count, 1, "Decisions must never auto-retry")
        }
    }

    func testHostInkBridgeApprovalFailureReenablesExplicitRetryWithoutAutomaticReplay() async throws {
        for (status, error) in [(400, nil), (401, nil), (403, nil), (404, nil), (500, nil),
                                 (200, URLError.Code.networkConnectionLost)] {
            let fixture = makeHostInkFixture()
            let controller = makeApprovalController()
            controller.isApplicationActive = { false }
            let bridge = HostInkBridge(configuration: .init(baseURL: fixture.url, headers: fixture.headers),
                                       controller: controller, session: fixture.session)
            defer { bridge.stop(); controller.shutdown(); fixture.close() }
            bridge.start()
            try await waitForInk { bridge.isConnected }
            fixture.setApprovalResponse(status: status, error: error)
            try fixture.send(.approval(approvalPrompt()))
            try await waitForInk { controller.pendingApproval != nil }
            let allow = try approvalButton("Allow", controller: controller)
            allow.performClick(nil)
            XCTAssertFalse(allow.isEnabled)
            try await waitForInk { allow.isEnabled && fixture.approvalResponses.count == 1 }
            XCTAssertEqual(approvalStatusText(controller), error != nil
                ? "Could not reach Amplifier — retry or open Amplifier"
                : "Amplifier rejected the response (HTTP \(status)) — open Amplifier")
            XCTAssertNotNil(controller.pendingApproval)
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertEqual(fixture.approvalResponses.count, 1)
            fixture.setApprovalResponse(status: 200)
            allow.performClick(nil) // Only a fresh human click may retry.
            try await waitForInk { controller.pendingApproval == nil && fixture.approvalResponses.count == 2 }
        }
    }

    func testHostInkBridgeApprovalConflictDisablesDecisionsUntilSSEClearButKeepsOpenAvailable() async throws {
        let fixture = makeHostInkFixture()
        let controller = makeApprovalController()
        let bridge = HostInkBridge(configuration: .init(baseURL: fixture.url, headers: fixture.headers),
                                   controller: controller, session: fixture.session)
        defer { bridge.stop(); controller.shutdown(); fixture.close() }
        var opened = 0
        controller.onOpenAmplifier = { opened += 1 }
        bridge.start()
        try await waitForInk { bridge.isConnected }
        fixture.setApprovalResponse(status: 409)
        let prompt = approvalPrompt()
        try fixture.send(.approval(prompt))
        try await waitForInk { controller.pendingApproval != nil }
        try approvalButton("Allow", controller: controller).performClick(nil)
        let message = "Request changed or already handled — check Amplifier"
        try await waitForInk { self.approvalStatusText(controller) == message }
        XCTAssertEqual(controller.pendingApproval, prompt, "A conflict must never look like confirmed delivery")
        try fixture.send(.approval(prompt)) // Replaying the old frame must not unlock its buttons.
        try fixture.send(.status(.init(id: "replayed", text: "Replayed")))
        try await waitForInk { controller.store.transientStatus?.id == "replayed" }
        for title in ["Allow", "Deny"] {
            let button = try approvalButton(title, controller: controller)
            XCTAssertFalse(button.isEnabled)
            _ = button.sendAction(button.action, to: button.target)
        }
        let open = try approvalButton("Open Amplifier", controller: controller)
        XCTAssertTrue(open.isEnabled)
        open.performClick(nil)
        XCTAssertEqual(opened, 1)
        XCTAssertEqual(fixture.approvalResponses.count, 1)
        try fixture.send(.approval(nil))
        try await waitForInk { controller.pendingApproval == nil }
    }

    func testHostInkBridgeApprovalRedirectNeverForwardsHostHeadersWithOwnedOrInjectedSession() async throws {
        let redirected = StreamCounter()
        let target = try makePTTHTTPListener(response: Data(
            "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8), received: redirected)
        defer { target.cancel() }
        let targetReady = expectation(description: "Approval redirect destination ready")
        target.stateUpdateHandler = { if case .ready = $0 { targetReady.fulfill() } }
        target.start(queue: DispatchQueue(label: "InkOverlayKitTests.approval-target"))
        await fulfillment(of: [targetReady], timeout: 5)
        let posts = StreamCounter()
        let connections = InkHTTPConnections()
        defer { connections.close() }
        let origin = try makeApprovalRedirectListener(
            event: InkCodec.makeEncoder().encode(InkEvent.approval(approvalPrompt())),
            targetPort: XCTUnwrap(target.port).rawValue, posts: posts, connections: connections)
        defer { origin.cancel() }
        let originReady = expectation(description: "Approval origin ready")
        origin.stateUpdateHandler = { if case .ready = $0 { originReady.fulfill() } }
        origin.start(queue: DispatchQueue(label: "InkOverlayKitTests.approval-origin"))
        await fulfillment(of: [originReady], timeout: 5)
        let baseURL = URL(string: "http://127.0.0.1:\(try XCTUnwrap(origin.port).rawValue)")!
        let injected = URLSession(configuration: .ephemeral) // Deliberately no redirect delegate.
        defer { injected.invalidateAndCancel() }
        for (index, session) in [nil, injected].enumerated() {
            let controller = makeApprovalController()
            controller.isApplicationActive = { false }
            let bridge = HostInkBridge(configuration: .init(baseURL: baseURL,
                headers: ["Authorization": "Bearer synthetic-test-token", "X-Amplifier-Client": "native-test-client"]),
                controller: controller, session: session)
            defer { bridge.stop(); controller.shutdown() }
            bridge.start()
            try await waitForInk { controller.pendingApproval != nil }
            let button = try approvalButton("Allow", controller: controller)
            button.performClick(nil)
            try await waitForInk { posts.value == index + 1 && button.isEnabled }
            XCTAssertNotNil(controller.pendingApproval, "A redirect is not confirmed delivery")
            XCTAssertEqual(approvalStatusText(controller), "Amplifier rejected the response (HTTP 307) — open Amplifier")
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertEqual(redirected.value, 0, "No decision or credentials may reach the redirect destination")
            XCTAssertEqual(posts.value, index + 1, "No automatic replay")
        }
    }

    func testHostInkBridgeApprovalStaleResponseCannotClearChangedRequest() async throws {
        let fixture = makeHostInkFixture()
        let controller = makeApprovalController()
        controller.isApplicationActive = { false }
        let bridge = HostInkBridge(configuration: .init(baseURL: fixture.url, headers: fixture.headers),
                                   controller: controller, session: fixture.session)
        defer { bridge.stop(); controller.shutdown(); fixture.close() }
        bridge.start()
        try await waitForInk { bridge.isConnected }
        fixture.setApprovalResponse(status: 200, hold: true)
        try fixture.send(.approval(approvalPrompt()))
        try await waitForInk { controller.pendingApproval != nil }
        try approvalButton("Allow", controller: controller).performClick(nil)
        try await waitForInk { fixture.approvalResponses.count == 1 }
        let changed = approvalPrompt(hash: "new-request-hash")
        try fixture.send(.approval(changed))
        try await waitForInk { controller.pendingApproval == changed }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(fixture.cancelledPaths.contains("/api/ink/approval-respond"),
                       "An SSE replacement retires presentation, not a sent decision")
        try fixture.completeApprovalResponse(status: 200)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(controller.pendingApproval, changed)
        XCTAssertTrue(try approvalButton("Allow", controller: controller).isEnabled)
        XCTAssertEqual(fixture.approvalResponses.count, 1)
    }

    func testHostInkBridgeSSEClearDoesNotCancelInFlightDecisionOrBlockNextPrompt() async throws {
        let fixture = makeHostInkFixture()
        let controller = makeApprovalController()
        let bridge = HostInkBridge(configuration: .init(baseURL: fixture.url, headers: fixture.headers),
                                   controller: controller, session: fixture.session)
        defer { bridge.stop(); controller.shutdown(); fixture.close() }
        bridge.start()
        try await waitForInk { bridge.isConnected }
        fixture.setApprovalResponse(status: 200, hold: true)
        try fixture.send(.approval(approvalPrompt()))
        try await waitForInk { controller.pendingApproval != nil }
        try approvalButton("Allow", controller: controller).performClick(nil)
        try await waitForInk { fixture.approvalResponses.count == 1 }
        let originalResponse = try XCTUnwrap(HostInkProtocol.state.approvalResponse(fixture.url))
        try fixture.send(.approval(nil))
        try await waitForInk { controller.pendingApproval == nil }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(fixture.cancelledPaths.contains("/api/ink/approval-respond"))
        let next = approvalPrompt(id: "next")
        try fixture.send(.approval(next))
        try await waitForInk { controller.pendingApproval == next }
        try approvalButton("Deny", controller: controller).performClick(nil)
        try await waitForInk { fixture.approvalResponses.count == 2 }
        originalResponse.completeRegistration(status: 200)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(controller.pendingApproval, next)
        XCTAssertFalse(try approvalButton("Allow", controller: controller).isEnabled,
                       "An old completion cannot unlock or clear a newer in-flight response")
        try fixture.completeApprovalResponse(status: 200)
        try await waitForInk { controller.pendingApproval == nil && fixture.approvalResponses.count == 2 }
    }

    func testHostInkBridgeStopAndDisconnectStillCancelSupersededDecisionTasks() async throws {
        for disconnect in [false, true] {
            let fixture = makeHostInkFixture()
            let controller = makeApprovalController()
            let bridge = HostInkBridge(configuration: .init(baseURL: fixture.url, headers: fixture.headers),
                                       controller: controller, session: fixture.session)
            defer { bridge.stop(); controller.shutdown(); fixture.close() }
            bridge.start()
            try await waitForInk { bridge.isConnected }
            fixture.setApprovalResponse(status: 200, hold: true)
            try fixture.send(.approval(approvalPrompt()))
            try await waitForInk { controller.pendingApproval != nil }
            try approvalButton("Allow", controller: controller).performClick(nil)
            try await waitForInk { fixture.approvalResponses.count == 1 }
            try fixture.send(.approval(nil))
            try await waitForInk { controller.pendingApproval == nil }
            XCTAssertFalse(fixture.cancelledPaths.contains("/api/ink/approval-respond"))
            if disconnect { fixture.finishStream() }
            else { bridge.stop() }
            try await waitForInk { fixture.cancelledPaths.contains("/api/ink/approval-respond") }
            XCTAssertNil(controller.pendingApproval)
        }
    }

    func testHostInkBridgeStopAndDisconnectClearPendingApprovalWithoutReleaseOfLease() async throws {
        let fixture = makeHostInkFixture()
        let controller = InkOverlayController(presentsPanels: false)
        controller.isApplicationActive = { false }
        let bridge = HostInkBridge(configuration: .init(baseURL: fixture.url, headers: fixture.headers),
                                   controller: controller, session: fixture.session)
        defer { bridge.stop(); controller.shutdown(); fixture.close() }
        bridge.start()
        try await waitForInk { bridge.isConnected }
        try fixture.send(.approval(approvalPrompt()))
        try fixture.send(.lease(active: true))
        try await waitForInk { controller.pendingApproval != nil && controller.store.controlLeaseActive }
        fixture.finishStream()
        try await waitForInk { !bridge.isConnected && controller.pendingApproval == nil }
        XCTAssertTrue(controller.store.controlLeaseActive, "Disconnect cannot release a safety lease")
        try await waitForInk { bridge.isConnected }
        try fixture.send(.approval(approvalPrompt(id: "after-reconnect")))
        try await waitForInk { controller.pendingApproval != nil }
        bridge.stop()
        XCTAssertNil(controller.pendingApproval)
        XCTAssertNil(controller.onRespondApproval)
        XCTAssertFalse(controller.shouldShowApprovalPanel)
        XCTAssertTrue(fixture.approvalResponses.isEmpty)
    }

    func testHostInkBridgeStopRetiresInFlightApprovalAndReplayedRequestNeedsFreshClick() async throws {
        let fixture = makeHostInkFixture()
        let controller = makeApprovalController()
        controller.isApplicationActive = { false }
        let bridge = HostInkBridge(configuration: .init(baseURL: fixture.url, headers: fixture.headers),
                                   controller: controller, session: fixture.session)
        defer { bridge.stop(); controller.shutdown(); fixture.close() }
        bridge.start()
        try await waitForInk { bridge.isConnected }
        fixture.setApprovalResponse(status: 200, hold: true)
        let prompt = approvalPrompt()
        try fixture.send(.approval(prompt))
        try await waitForInk { controller.pendingApproval == prompt }
        try approvalButton("Allow", controller: controller).performClick(nil)
        try await waitForInk { fixture.approvalResponses.count == 1 }
        bridge.stop()
        XCTAssertNil(controller.pendingApproval)
        try await waitForInk { fixture.cancelledPaths.contains("/api/ink/approval-respond") }
        try fixture.completeApprovalResponse(status: 200)
        bridge.start()
        try await waitForInk { bridge.isConnected }
        try fixture.send(.approval(prompt))
        try await waitForInk { controller.pendingApproval == prompt }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(controller.pendingApproval, prompt, "A retired response cannot clear a replayed prompt")
        XCTAssertTrue(try approvalButton("Allow", controller: controller).isEnabled)
        XCTAssertEqual(fixture.approvalResponses.count, 1, "Restart/replay must not repeat a decision")
    }

    // MARK: - Authenticated Host Ink Bridge (in-memory HTTP + actual SSE client)

    func testHostInkBridgeAppliesInkAndOnlyTrustedLeasesCanForceClickThrough() async throws {
        let fixture = makeHostInkFixture()
        let controller = InkOverlayController(presentsPanels: false)
        let bridge = HostInkBridge(configuration: .init(baseURL: fixture.url, headers: fixture.headers),
                                   controller: controller, session: fixture.session)
        defer { bridge.stop(); controller.shutdown(); fixture.close() }
        bridge.start()
        try await waitForInk { bridge.isConnected }
        let item = InkItem(id: "host-answer", kind: .callout(text: "From authenticated host"),
                           bounds: InkRect(x: 20, y: 30, width: 200, height: 60),
                           createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                           updatedAt: Date(timeIntervalSince1970: 1_700_000_001))
        try fixture.send(.upsert(item))
        try await waitForInk { controller.store.item(id: item.id) != nil }
        XCTAssertEqual(controller.store.item(id: item.id), item)

        XCTAssertTrue(controller.setMode(.editInk))
        try fixture.send(.lease(active: true))
        try await waitForInk { controller.store.controlLeaseActive }
        XCTAssertEqual(controller.store.mode, .clickThrough)
        XCTAssertTrue(controller.overlayPanels.values.allSatisfy(\.ignoresMouseEvents))
        XCTAssertFalse(controller.setMode(.editInk))

        fixture.finishStream()
        try await waitForInk { !bridge.isConnected }
        XCTAssertTrue(controller.store.controlLeaseActive, "Transient EOF must not release host control")
        XCTAssertTrue(controller.overlayPanels.values.allSatisfy(\.ignoresMouseEvents))
        try await waitForInk { fixture.gets.count == 2 && bridge.isConnected }
        try await waitForInk { fixture.posts.count == 2 }
        XCTAssertTrue(controller.store.controlLeaseActive, "Reconnect alone is not a lease release")
        try fixture.send(.lease(active: false))
        try await waitForInk { !controller.store.controlLeaseActive }
        XCTAssertEqual(controller.store.mode, .clickThrough)
        XCTAssertTrue(controller.overlayPanels.values.allSatisfy(\.ignoresMouseEvents))

        try fixture.send(.mode(.editInk))
        try fixture.send(.status(TransientStatus(id: "after-mode", text: "Safe", expiresAt: Date().addingTimeInterval(10))))
        try await waitForInk { controller.store.transientStatus?.id == "after-mode" }
        XCTAssertEqual(controller.store.mode, .clickThrough, "Host still cannot remotely enter edit mode")
        try fixture.send(.remove(id: item.id))
        try await waitForInk { controller.store.items.isEmpty }
        try fixture.send(.upsert(item))
        try fixture.send(.clear)
        try fixture.send(.status(nil))
        try await waitForInk { controller.store.transientStatus == nil }
        XCTAssertTrue(controller.store.items.isEmpty)
    }

    func testHostInkBridgeAppliesClickThroughBeforeAuthenticatedLeaseAcknowledgment() async throws {
        let fixture = makeHostInkFixture()
        let controller = InkOverlayController(presentsPanels: false)
        let bridge = HostInkBridge(configuration: .init(baseURL: fixture.url, headers: fixture.headers),
                                   controller: controller, session: fixture.session)
        defer { bridge.stop(); controller.shutdown(); fixture.close() }
        bridge.start()
        try await waitForInk { bridge.lastConfirmedWindowIDs != nil }
        XCTAssertTrue(controller.setMode(.editInk))
        XCTAssertFalse(controller.overlayPanels.isEmpty)
        XCTAssertTrue(controller.overlayPanels.values.allSatisfy { !$0.ignoresMouseEvents })

        let applied = StreamCounter()
        controller.onMenuStateChanged = {
            guard controller.store.controlLeaseActive else { return }
            XCTAssertEqual(controller.store.mode, .clickThrough)
            XCTAssertTrue(controller.overlayPanels.values.allSatisfy(\.ignoresMouseEvents))
            XCTAssertFalse(controller.toolbarPanel?.isVisible ?? true)
            XCTAssertTrue(fixture.leaseAcks.isEmpty, "Presentation must finish before the ACK request")
            applied.increment()
        }
        let acknowledged = expectation(description: "ACK observes already-applied click-through")
        fixture.onLeaseAck {
            XCTAssertEqual(applied.value, 1, "Every panel must be click-through before sending the ACK")
            acknowledged.fulfill()
        }
        try fixture.send(.lease(active: true, generation: 7))
        await fulfillment(of: [acknowledged], timeout: 3)
        let request = try XCTUnwrap(fixture.leaseAcks.first)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.path, "/api/ink/lease-ack")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        for (key, value) in fixture.headers {
            XCTAssertEqual(request.value(forHTTPHeaderField: key), value)
        }
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Int])
        XCTAssertEqual(body, ["generation": 7])
        controller.onMenuStateChanged = nil

        // Older hosts omit generation: apply the lease but send no ACK.
        try fixture.send(.lease(active: false))
        try await waitForInk { !controller.store.controlLeaseActive }
        XCTAssertEqual(fixture.leaseAcks.count, 1)
    }

    func testHostInkBridgeLeaseAcknowledgmentFailuresLeaveStreamAndClickThroughIntact() async throws {
        for (status, error) in [(404, nil), (405, nil), (200, URLError.Code.networkConnectionLost)] {
            let fixture = makeHostInkFixture()
            let controller = InkOverlayController(presentsPanels: false)
            let bridge = HostInkBridge(configuration: .init(baseURL: fixture.url, headers: fixture.headers),
                                       controller: controller, session: fixture.session)
            defer { bridge.stop(); controller.shutdown(); fixture.close() }
            bridge.start()
            try await waitForInk { bridge.lastConfirmedWindowIDs != nil }
            fixture.setRegistration(status: status, error: error)
            try fixture.send(.lease(active: true, generation: 7))
            try await waitForInk { fixture.leaseAcks.count == 1 }
            try fixture.send(.status(TransientStatus(id: "after-ack", text: "Connected")))
            try await waitForInk { controller.store.transientStatus?.id == "after-ack" }
            XCTAssertTrue(bridge.isConnected)
            XCTAssertTrue(controller.store.controlLeaseActive)
            XCTAssertTrue(controller.overlayPanels.values.allSatisfy(\.ignoresMouseEvents))
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(fixture.leaseAcks.count, 1, "Optional ACK must not retry")
        }
    }

    func testHostInkBridgeReconciliationPreservesLocalInkAcrossReconnectAndSessionResync() async throws {
        let fixture = makeHostInkFixture()
        let controller = InkOverlayController(presentsPanels: false)
        let bridge = HostInkBridge(configuration: .init(baseURL: fixture.url, headers: fixture.headers),
                                   controller: controller, session: fixture.session)
        defer { bridge.stop(); controller.shutdown(); fixture.close() }
        let localStroke = try XCTUnwrap(controller.store.addFreehand(id: "user-stroke",
            points: [InkPoint(x: 10, y: 10), InkPoint(x: 50, y: 30)], displayID: 0))
        let localBox = InkItem(id: "user-box", kind: .box(label: "Local"),
                              bounds: InkRect(x: 20, y: 20, width: 40, height: 40))
        controller.store.upsert(localBox)
        bridge.start()
        try await waitForInk { bridge.isConnected }
        let hostItem = InkItem(id: "stale-host", kind: .callout(text: "Old session"),
                               bounds: InkRect(x: 20, y: 30, width: 200, height: 60))
        try fixture.send(.upsert(hostItem))
        try await waitForInk { controller.store.item(id: hostItem.id) != nil }
        fixture.finishStream()
        try await waitForInk { !bridge.isConnected }
        try await waitForInk { fixture.gets.count == 2 && bridge.isConnected }
        var replacement = hostItem
        replacement.id = "current-host"
        try fixture.send(.clear)
        try fixture.send(.upsert(replacement))
        try await waitForInk { controller.store.item(id: replacement.id) != nil }
        XCTAssertNil(controller.store.item(id: hostItem.id))
        XCTAssertEqual(controller.store.item(id: localStroke.id), localStroke)
        XCTAssertEqual(controller.store.item(id: localBox.id), localBox)

        // Removal retires ownership; a later local item with that ID is not host ink.
        try fixture.send(.remove(id: replacement.id))
        try await waitForInk { controller.store.item(id: replacement.id) == nil }
        var reusedLocal = localBox
        reusedLocal.id = replacement.id
        controller.store.upsert(reusedLocal)
        for _ in 0..<2 { try fixture.send(.clear) } // Session switch / overflow replay.
        try fixture.send(.status(TransientStatus(id: "resynced", text: "Done")))
        try await waitForInk { controller.store.transientStatus?.id == "resynced" }
        XCTAssertEqual(Set(controller.store.items.map(\.id)), [localStroke.id, localBox.id, reusedLocal.id])
        controller.clearAll() // The explicit local UI action still clears everything.
        XCTAssertTrue(controller.store.items.isEmpty)
    }

    func testHostInkBridgeRegistersExactHeadersAndWindowIDsWithoutDuplicatePosts() async throws {
        let fixture = makeHostInkFixture()
        let controller = InkOverlayController(presentsPanels: false)
        let bridge = HostInkBridge(configuration: .init(baseURL: fixture.url, headers: fixture.headers),
                                   controller: controller, session: fixture.session)
        defer { bridge.stop(); controller.shutdown(); fixture.close() }
        bridge.start()
        bridge.start() // Idempotent: one attached host, one stream.
        try await waitForInk { fixture.posts.count == 1 }
        XCTAssertEqual(fixture.gets.count, 1)
        for request in fixture.gets + fixture.posts {
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), fixture.headers["Authorization"])
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Amplifier-Client"), fixture.headers["X-Amplifier-Client"])
        }
        XCTAssertEqual(fixture.gets.first?.value(forHTTPHeaderField: "Accept"), "text/event-stream")
        let first = try XCTUnwrap(fixture.posts.first)
        XCTAssertEqual(first.httpMethod, "POST")
        XCTAssertEqual(first.url?.path, "/api/ink/windows")
        XCTAssertEqual(first.value(forHTTPHeaderField: "Content-Type"), "application/json")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(first.httpBody)) as? [String: Any])
        XCTAssertEqual(body["deviceId"] as? String, "local")
        XCTAssertEqual(body["windowIds"] as? [Int], controller.overlayWindowIDs)
        XCTAssertEqual(Set(body.keys), ["deviceId", "windowIds"])
        let initialIDs = controller.overlayWindowIDs

        // Recreate offscreen panels to deterministically change the native IDs.
        controller.shutdown()
        controller.syncScreens()
        XCTAssertNotEqual(controller.overlayWindowIDs, initialIDs)
        let item = InkItem(id: "new-panel", kind: .box(label: nil),
                           bounds: InkRect(x: 20, y: 20, width: 40, height: 40))
        try fixture.send(.upsert(item))
        try await waitForInk { fixture.posts.count == 2 }
        let updated = try XCTUnwrap(JSONSerialization.jsonObject(
            with: XCTUnwrap(fixture.posts.last?.httpBody)) as? [String: Any])
        XCTAssertEqual(updated["windowIds"] as? [Int], controller.overlayWindowIDs)
        for _ in 0..<30 { try fixture.send(.upsert(item)) }
        try fixture.send(.status(TransientStatus(id: "burst-done", text: "Done", expiresAt: Date().addingTimeInterval(10))))
        try await waitForInk { controller.store.transientStatus?.id == "burst-done" }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(fixture.posts.count, 2, "Unchanged ID lists must not spam registration")
    }

    func testHostInkBridgePeriodicallyRefreshesRegistrationOnlyWhileConnected() async throws {
        let fixture = makeHostInkFixture()
        let controller = InkOverlayController(presentsPanels: false)
        let configuration = HostInkBridgeConfiguration(baseURL: fixture.url, headers: fixture.headers,
            deviceID: "test-device", windowRegistrationRefreshInterval: 0.05)
        XCTAssertEqual(HostInkBridgeConfiguration(baseURL: fixture.url, headers: [:]).windowRegistrationRefreshInterval, 60)
        XCTAssertEqual(HostInkBridgeConfiguration(baseURL: fixture.url, headers: [:]).deviceID, "local")
        let bridge = HostInkBridge(configuration: configuration, controller: controller, session: fixture.session)
        defer { bridge.stop(); controller.shutdown(); fixture.close() }
        bridge.start()
        try await waitForInk { fixture.posts.count >= 2 }
        let body = try XCTUnwrap(JSONSerialization.jsonObject(
            with: XCTUnwrap(fixture.posts.last?.httpBody)) as? [String: Any])
        XCTAssertEqual(body["deviceId"] as? String, "test-device")
        fixture.finishStream()
        try await waitForInk { !bridge.isConnected }
        let disconnectedCount = fixture.posts.count
        try await Task.sleep(for: .milliseconds(150)) // Before the 500 ms SSE reconnect.
        XCTAssertEqual(fixture.posts.count, disconnectedCount)
        bridge.stop()
        let stoppedCount = fixture.posts.count
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(fixture.posts.count, stoppedCount)
    }

    func testHostInkBridgeOlderOrUnauthorizedHostsStopSilentlyWithoutRegistrationOrRetries() async throws {
        for status in [401, 403, 404, 405] {
            let fixture = makeHostInkFixture(streamStatus: status)
            let controller = InkOverlayController(presentsPanels: false)
            let bridge = HostInkBridge(configuration: .init(baseURL: fixture.url, headers: fixture.headers,
                windowRegistrationRefreshInterval: 0.05), controller: controller, session: fixture.session)
            defer { bridge.stop(); controller.shutdown(); fixture.close() }
            bridge.start()
            try await waitForInk { fixture.gets.count == 1 && !bridge.isRunning }
            try await Task.sleep(for: .milliseconds(550))
            XCTAssertFalse(bridge.isConnected)
            XCTAssertEqual(fixture.gets.count, 1, "HTTP \(status) must be terminal")
            XCTAssertTrue(fixture.posts.isEmpty)
            XCTAssertTrue(controller.store.items.isEmpty)
        }
    }

    func testHostInkBridgeFailedRegistrationImmediatelySendsLatestPendingIDs() async throws {
        let fixture = makeHostInkFixture(holdsRegistration: true)
        let controller = InkOverlayController(presentsPanels: false)
        let bridge = HostInkBridge(configuration: .init(baseURL: fixture.url, headers: fixture.headers),
                                   controller: controller, session: fixture.session)
        defer { bridge.stop(); controller.shutdown(); fixture.close() }
        bridge.start()
        try await waitForInk { fixture.posts.count == 1 }
        XCTAssertNil(bridge.lastConfirmedWindowIDs, "An in-flight request is not confirmation")
        let oldIDs = controller.overlayWindowIDs
        // Queue multiple changed lists while the original POST is held.
        for index in 0..<2 {
            controller.shutdown()
            controller.syncScreens()
            try fixture.send(.status(TransientStatus(id: "panels-\(index)", text: "Changed")))
            try await waitForInk { controller.store.transientStatus?.id == "panels-\(index)" }
        }
        let latestIDs = controller.overlayWindowIDs
        XCTAssertNotEqual(oldIDs, latestIDs)
        XCTAssertEqual(fixture.posts.count, 1)
        fixture.setRegistration(status: 200)
        try fixture.completeRegistration(status: 503)
        try await waitForInk { fixture.posts.count == 2 && bridge.lastConfirmedWindowIDs == latestIDs }
        let body = try XCTUnwrap(JSONSerialization.jsonObject(
            with: XCTUnwrap(fixture.posts.last?.httpBody)) as? [String: Any])
        XCTAssertEqual(body["windowIds"] as? [Int], latestIDs)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(fixture.posts.count, 2, "Only the latest changed IDs should follow the failed POST")
    }

    func testHostInkBridgeTransientRegistrationRetriesUnconfirmedIDsWhenTransportRecovers() async throws {
        for networkError in [false, true] {
            let fixture = makeHostInkFixture(registrationStatus: 503)
            if networkError { fixture.setRegistration(status: 200, error: .networkConnectionLost) }
            let controller = InkOverlayController(presentsPanels: false)
            let bridge = HostInkBridge(configuration: .init(baseURL: fixture.url, headers: fixture.headers),
                                       controller: controller, session: fixture.session)
            defer { bridge.stop(); controller.shutdown(); fixture.close() }
            bridge.start()
            try await waitForInk { fixture.posts.count == 1 }
            for index in 0..<20 {
                try fixture.send(.status(TransientStatus(id: "burst-\(index)", text: "Frame")))
            }
            try await waitForInk { controller.store.transientStatus?.id == "burst-19" }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertNil(bridge.lastConfirmedWindowIDs, "A failed POST must not confirm its IDs")
            XCTAssertEqual(fixture.posts.count, 1, "Ink frames must not bypass retry backoff")
            fixture.setRegistration(status: 200)
            try await waitForInk { bridge.lastConfirmedWindowIDs == controller.overlayWindowIDs }
            XCTAssertEqual(fixture.posts.count, 2, "Same IDs must retry after transport recovery")
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(fixture.posts.count, 2)
        }
    }

    func testHostInkBridgeRegistrationRetryBudgetIsBoundedAndStopCancelsBackoff() async throws {
        let fixture = makeHostInkFixture(registrationStatus: 503)
        let controller = InkOverlayController(presentsPanels: false)
        let bridge = HostInkBridge(configuration: .init(baseURL: fixture.url, headers: fixture.headers),
                                   controller: controller, session: fixture.session)
        defer { bridge.stop(); controller.shutdown(); fixture.close() }
        bridge.start()
        for count in 1...4 { try await waitForInk { fixture.posts.count == count } }
        XCTAssertNil(bridge.lastConfirmedWindowIDs)
        for index in 0..<10 {
            try fixture.send(.status(TransientStatus(id: "exhausted-\(index)", text: "Frame")))
        }
        try await waitForInk { controller.store.transientStatus?.id == "exhausted-9" }
        try await Task.sleep(for: .milliseconds(2200))
        XCTAssertEqual(fixture.posts.count, 4, "Only three retries before the periodic refresh")

        // A new list gets a fresh bounded budget, but retirement cancels its retry.
        controller.shutdown()
        controller.syncScreens()
        try fixture.send(.status(TransientStatus(id: "new-list", text: "Changed")))
        try await waitForInk { fixture.posts.count == 5 }
        bridge.stop()
        try await Task.sleep(for: .milliseconds(2200))
        XCTAssertEqual(fixture.posts.count, 5)
        XCTAssertNil(bridge.lastConfirmedWindowIDs)
    }

    func testHostInkBridgeRegistrationRefusalStopsQuietlyWithoutRefreshOrChangedIDRetries() async throws {
        for status in [204, 401, 403, 404, 405] {
            let fixture = makeHostInkFixture(registrationStatus: status)
            let controller = InkOverlayController(presentsPanels: false)
            let bridge = HostInkBridge(configuration: .init(baseURL: fixture.url, headers: fixture.headers,
                windowRegistrationRefreshInterval: 0.05), controller: controller, session: fixture.session)
            defer { bridge.stop(); controller.shutdown(); fixture.close() }
            bridge.start()
            try await waitForInk { fixture.posts.count == 1 }
            try await Task.sleep(for: .milliseconds(100))
            controller.shutdown()
            controller.syncScreens()
            for index in 0..<20 {
                try fixture.send(.status(TransientStatus(id: "refused-\(index)", text: "Frame")))
            }
            try await waitForInk { controller.store.transientStatus?.id == "refused-19" }
            try await Task.sleep(for: .milliseconds(2100))
            XCTAssertEqual(fixture.posts.count, 1, "HTTP \(status) must not retry, even on refresh or changed IDs")
            XCTAssertNil(bridge.lastConfirmedWindowIDs)
            XCTAssertTrue(bridge.isConnected, "Optional POST refusal must not stop the SSE")
        }
    }

    func testHostInkBridgeStopCancelsInFlightRegistrationAndRetiresQueuedEvents() async throws {
        let fixture = makeHostInkFixture(holdsRegistration: true)
        let controller = InkOverlayController(presentsPanels: false)
        let bridge = HostInkBridge(configuration: .init(baseURL: fixture.url, headers: fixture.headers,
            windowRegistrationRefreshInterval: 0.05), controller: controller, session: fixture.session)
        defer { bridge.stop(); controller.shutdown(); fixture.close() }
        bridge.start()
        try await waitForInk { fixture.posts.count == 1 }
        try fixture.send(.lease(active: true))
        try await waitForInk { controller.store.controlLeaseActive }
        // A queued event delivered around retirement must never affect a new host.
        try fixture.send(.upsert(InkItem(id: "retired", kind: .box(label: nil),
            bounds: InkRect(x: 20, y: 20, width: 40, height: 40))))
        bridge.stop()
        bridge.stop()
        XCTAssertFalse(bridge.isRunning)
        XCTAssertFalse(bridge.isConnected)
        XCTAssertFalse(controller.store.controlLeaseActive)
        XCTAssertEqual(controller.store.mode, .clickThrough)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(controller.store.items.isEmpty)
        XCTAssertEqual(fixture.posts.count, 1)
        try await waitForInk { fixture.cancelledPaths.contains("/api/ink/windows") }
    }

    private func waitForInk(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for synthetic host ink state")
        throw URLError(.timedOut)
    }

    private func makeHostInkFixture(streamStatus: Int = 200, registrationStatus: Int = 200,
                                    holdsRegistration: Bool = false) -> HostInkFixture {
        let url = URL(string: "https://\(UUID().uuidString.lowercased()).example.invalid")!
        HostInkProtocol.state.configure(url, streamStatus: streamStatus, registrationStatus: registrationStatus,
                                        holdsRegistration: holdsRegistration)
        let configuration = LiveStateStreamClient.sessionConfiguration()
        configuration.protocolClasses = [HostInkProtocol.self]
        return HostInkFixture(url: url, session: URLSession(configuration: configuration))
    }

    func testMarkerRetinaPNGUsesUniformGroupOpacityIncludingSelfOverlapAndDabs() throws {
        let store = InkStore()
        let canvas = InkCanvasView(frame: CGRect(x: 0, y: 0, width: 400, height: 300), displayID: 2, store: store)
        let paths = [
            [InkPoint(x: 50, y: 50), InkPoint(x: 200, y: 50), InkPoint(x: 50, y: 50)],
            [InkPoint(x: 80, y: 80)]
        ]
        for points in paths {
            let item = try XCTUnwrap(store.addMarker(id: "render", points: points, displayID: 2, opacity: nil))
            let image = try XCTUnwrap(canvas.renderItemImage(id: item.id))
            let bitmap = try XCTUnwrap(image.representations.first as? NSBitmapImageRep)
            XCTAssertEqual(bitmap.pixelsWide, Int(image.size.width * 2))
            XCTAssertEqual(bitmap.pixelsHigh, Int(image.size.height * 2))
            var maxAlpha: CGFloat = 0
            var painted = 0
            for y in 0..<bitmap.pixelsHigh {
                for x in 0..<bitmap.pixelsWide {
                    let alpha = bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0
                    maxAlpha = max(maxAlpha, alpha)
                    if alpha > 0.05 { painted += 1 }
                }
            }
            XCTAssertGreaterThan(painted, 100)
            XCTAssertEqual(maxAlpha, 0.42, accuracy: 0.015)
        }
    }

    func testLowMarkerOpacityIsRenderedWithoutAFivePercentFloor() throws {
        let store = InkStore()
        let canvas = InkCanvasView(frame: CGRect(x: 0, y: 0, width: 300, height: 200), displayID: 2, store: store)
        for points in [[InkPoint(x: 40, y: 40), InkPoint(x: 120, y: 40)], [InkPoint(x: 80, y: 80)]] {
            var alphas: [CGFloat] = []
            for opacity: Double? in [0.01, nil] {
                let item = try XCTUnwrap(store.addMarker(id: "opacity", points: points, displayID: 2, opacity: opacity))
                let image = try XCTUnwrap(canvas.renderItemImage(id: item.id))
                let bitmap = try XCTUnwrap(image.representations.first as? NSBitmapImageRep)
                var maxAlpha: CGFloat = 0
                for y in 0..<bitmap.pixelsHigh {
                    for x in 0..<bitmap.pixelsWide {
                        maxAlpha = max(maxAlpha, bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0)
                    }
                }
                alphas.append(maxAlpha)
            }
            XCTAssertGreaterThan(alphas[0], 0)
            XCTAssertEqual(alphas[0], 0.01, accuracy: 1.0 / 255)
            XCTAssertLessThan(alphas[0], 0.02, "Explicitly reject the old 0.05 floor")
            XCTAssertEqual(alphas[1], 0.42, accuracy: 0.015)
            XCTAssertLessThan(alphas[0], alphas[1])
        }
    }

    func testSparseCurveRenderingUsesExactlyTheSharedEraserGeometry() throws {
        let points = [InkPoint(x: 0, y: 0), InkPoint(x: 400, y: 0), InkPoint(x: 400, y: 800)]
        let flattened = InkStore.flattenedCurvePoints(points)
        for marker in [false, true] {
            let store = InkStore()
            let canvas = InkCanvasView(frame: CGRect(x: 0, y: 0, width: 500, height: 900),
                                       displayID: 2, store: store)
            var item = try XCTUnwrap(marker
                ? store.addMarker(id: "curve", points: points, displayID: 2)
                : store.addFreehand(id: "curve", points: points, displayID: 2))
            func pixels() throws -> Data {
                let image = try XCTUnwrap(canvas.renderItemImage(id: item.id, scale: 1))
                let bitmap = try XCTUnwrap(image.representations.first as? NSBitmapImageRep)
                return Data(bytes: try XCTUnwrap(bitmap.bitmapData), count: bitmap.bytesPerRow * bitmap.pixelsHigh)
            }
            let curvedPixels = try pixels()
            item.kind = marker ? .marker(points: flattened, opacity: 0.42) : .freehand(points: flattened)
            item.strokeIsPolyline = true
            XCTAssertTrue(store.upsert(item))
            XCTAssertEqual(try pixels(), curvedPixels,
                           "The canvas must paint exactly the polyline clipped by the eraser")
        }
    }

    func testToolbarRebuildAfterShutdownClearsOldButtonsAndSwatches() throws {
        let controller = InkOverlayController(presentsPanels: false)
        defer { controller.shutdown() }
        XCTAssertTrue(controller.setMode(.editInk))
        func buttons(_ view: NSView) -> [NSButton] {
            (view as? NSButton).map { [$0] } ?? view.subviews.flatMap(buttons)
        }
        for _ in 0..<3 {
            let oldPanel = try XCTUnwrap(controller.toolbarPanel)
            controller.shutdown()
            XCTAssertNil(controller.toolbarPanel)
            // The normal store callback rebuilds the toolbar while edit mode is still active.
            controller.store.markerColorHex = UUID().uuidString
            XCTAssertFalse(controller.toolbarPanel === oldPanel)
            let rebuilt = buttons(try XCTUnwrap(controller.toolbarPanel?.contentView))
            XCTAssertEqual(rebuilt.count, 12)
            let marker = try XCTUnwrap(rebuilt.first { $0.accessibilityLabel() == "Marker" })
            marker.performClick(nil)
            let green = try XCTUnwrap(rebuilt.first { $0.accessibilityLabel() == "Green" })
            green.performClick(nil)
            XCTAssertEqual(controller.store.markerColorHex, "#22C55E")
            XCTAssertEqual(green.state, .on)
        }
    }

    func testToolbarToolsColorSwatchesLayoutAndLegacyPenColorAlias() throws {
        let controller = InkOverlayController(presentsPanels: false)
        defer { controller.shutdown() }
        controller.setMode(.editInk)
        let toolbar = try XCTUnwrap(controller.toolbarPanel)
        let root = try XCTUnwrap(toolbar.contentView)
        func buttons(_ view: NSView) -> [NSButton] {
            (view as? NSButton).map { [$0] } ?? view.subviews.flatMap(buttons)
        }
        let all = buttons(root)
        func button(_ label: String) throws -> NSButton {
            try XCTUnwrap(all.first { $0.accessibilityLabel() == label })
        }
        let canvas = try XCTUnwrap(controller.canvasViews.values.first)
        canvas.defaultFreehandColorHex = "#FFFFFF"
        XCTAssertEqual(controller.store.penColorHex, "#FFFFFF")
        controller.store.penColorHex = "#EF4444"
        XCTAssertEqual(canvas.defaultFreehandColorHex, "#EF4444")
        try button("Marker").performClick(nil)
        XCTAssertEqual(controller.store.editTool, .marker)
        try button("Green").performClick(nil)
        XCTAssertEqual(controller.store.markerColorHex, "#22C55E")
        XCTAssertEqual(try button("Green").state, .on)
        try button("Pen").performClick(nil)
        XCTAssertEqual(controller.store.editTool, .freehand)
        XCTAssertEqual(controller.store.penColorHex, "#EF4444")
        XCTAssertEqual(try button("Red").state, .on)
        try button("Eraser").performClick(nil)
        XCTAssertEqual(controller.store.editTool, .eraser)
        XCTAssertEqual(try button("Eraser").state, .on)
        root.layoutSubtreeIfNeeded()
        XCTAssertEqual(all.count, 12)
        for button in all {
            let frame = root.convert(button.bounds, from: button)
            XCTAssertGreaterThanOrEqual(frame.minX, 0)
            XCTAssertLessThanOrEqual(frame.maxX, root.bounds.maxX + 0.5)
            XCTAssertGreaterThanOrEqual(frame.minY, 0)
            XCTAssertLessThanOrEqual(frame.maxY, root.bounds.maxY + 0.5)
        }
        XCTAssertEqual(toolbar.sharingType, .none)
        XCTAssertTrue(toolbar.isMovableByWindowBackground)
        XCTAssertTrue(controller.overlayWindowIDs.contains(toolbar.windowNumber))
    }

    func testControllerDualDisplayCopyFallbackActiveTargetAndSecondaryCommandC() throws {
        let controller = InkOverlayController(presentsPanels: false)
        defer { controller.shutdown() }
        controller.syncScreens(displays: [
            (1, NSRect(x: 0, y: 0, width: 1000, height: 800), true),
            (2, NSRect(x: -1000, y: 0, width: 1000, height: 800), false)
        ])
        let store = controller.store
        let secondary = try XCTUnwrap(controller.canvasViews[2])
        store.addMarker(id: "secondary", points: [.init(x: 20, y: 30), .init(x: 100, y: 30)], displayID: 2)
        let pb = NSPasteboard(name: NSPasteboard.Name("DualDisplayInk-\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        XCTAssertNil(store.selectedItemID)
        XCTAssertTrue(controller.copyInk(pasteboard: pb))
        XCTAssertTrue(pb.string(forType: .string)?.contains("secondary") == true)
        let previous = pb.string(forType: .string)
        XCTAssertFalse(controller.copyInk(displayID: 1, pasteboard: pb))
        XCTAssertEqual(pb.string(forType: .string), previous)
        controller.setMode(.editInk)
        let move = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved,
            location: secondary.convert(CGPoint(x: 60, y: 30), to: nil), modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 0, pressure: 0))
        secondary.mouseMoved(with: move)
        XCTAssertEqual(controller.activeDisplayID, 2)
        XCTAssertLessThan(try XCTUnwrap(controller.toolbarPanel).frame.midX, 0)
        secondary.onRequestCopy = { id, display in controller.copyInk(itemID: id, displayID: display, pasteboard: pb) }
        let commandC = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command],
            timestamp: 0, windowNumber: 0, context: nil, characters: "c", charactersIgnoringModifiers: "c",
            isARepeat: false, keyCode: UInt16(kVK_ANSI_C)))
        XCTAssertTrue(secondary.performKeyEquivalent(with: commandC))
        secondary.keyDown(with: commandC)
        let json = try XCTUnwrap(pb.string(forType: InkCanvasView.copyJSONPasteboardType))
        XCTAssertEqual(try InkCodec.makeDecoder().decode([InkItem].self, from: Data(json.utf8)).map(\.id), ["secondary"])
        XCTAssertNotNil(pb.data(forType: .png))
        // A selection on another display wins over an explicit display argument.
        store.upsert(InkItem(id: "primary", kind: .box(label: "Selected primary"),
            bounds: .init(x: 20, y: 20, width: 100, height: 50), anchor: .display(displayID: 1)))
        store.select(id: "primary")
        XCTAssertTrue(controller.copyInk(displayID: 2, pasteboard: pb))
        XCTAssertTrue(pb.string(forType: .string)?.contains("Selected primary") == true)
        secondary.onRequestCopy = nil
    }

    func testCanvasMarkerDrawingAndFastEraserSweepNeverSkipThinStrokes() throws {
        let store = InkStore()
        let canvas = InkCanvasView(frame: CGRect(x: 0, y: 0, width: 500, height: 400), displayID: 2, store: store)
        store.setMode(.editInk)
        func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: canvas.convert(CGPoint(x: x, y: y), to: nil),
                modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        store.setEditTool(.marker)
        store.markerColorHex = "#EF4444"
        canvas.mouseDown(with: try mouse(.leftMouseDown, 20, 80))
        canvas.mouseDragged(with: try mouse(.leftMouseDragged, 220, 80))
        canvas.mouseUp(with: try mouse(.leftMouseUp, 240, 80))
        let item = try XCTUnwrap(store.items.first)
        XCTAssertEqual(item.kind, .marker(points: [.init(x: 20, y: 80), .init(x: 220, y: 80), .init(x: 240, y: 80)], opacity: 0.42))
        XCTAssertEqual(item.colorHex, "#EF4444")
        XCTAssertEqual(item.strokeWidth, 18)
        store.addFreehand(id: "thin", points: [.init(x: 100, y: 160), .init(x: 100, y: 300)], displayID: 2)
        store.setEditTool(.eraser)
        canvas.mouseDown(with: try mouse(.leftMouseDown, 0, 200))
        canvas.mouseDragged(with: try mouse(.leftMouseDragged, 300, 200))
        canvas.mouseUp(with: try mouse(.leftMouseUp, 300, 200))
        XCTAssertEqual(store.items.count, 3) // Marker untouched, thin stroke split into two.
        XCTAssertEqual(store.item(id: item.id), item)
        XCTAssertEqual(store.editTool, .eraser)
        // Erasing the final item must not unexpectedly switch from Eraser to Pen.
        store.clearAll()
        store.addMarker(id: "dab", points: [.init(x: 50, y: 50)], displayID: 2)
        store.setEditTool(.eraser)
        canvas.mouseDown(with: try mouse(.leftMouseDown, 50, 50))
        canvas.mouseUp(with: try mouse(.leftMouseUp, 50, 50))
        XCTAssertTrue(store.items.isEmpty)
        XCTAssertEqual(store.editTool, .eraser)
    }

    func testControlLeaseCancelsUncommittedMarkerGestureAcrossReentry() throws {
        let controller = InkOverlayController(presentsPanels: false)
        defer { controller.shutdown() }
        controller.setMode(.editInk)
        let canvas = try XCTUnwrap(controller.canvasViews.values.first)
        XCTAssertTrue(try XCTUnwrap(controller.overlayPanels[canvas.displayID]).acceptsMouseMovedEvents)
        controller.store.setEditTool(.marker)
        func mouse(_ type: NSEvent.EventType, _ x: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: canvas.convert(CGPoint(x: x, y: 80), to: nil),
                modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        canvas.mouseDown(with: try mouse(.leftMouseDown, 20))
        canvas.mouseDragged(with: try mouse(.leftMouseDragged, 200))
        controller.setControlLeaseActive(true)
        controller.setControlLeaseActive(false)
        controller.setMode(.editInk)
        canvas.mouseUp(with: try mouse(.leftMouseUp, 200))
        XCTAssertTrue(controller.store.items.isEmpty)
    }

    @MainActor
    func testOverlayControllerDefaultsClickThroughNoneSharingWindowIDsEditModeAndControlLease() throws {
        _ = NSApplication.shared
        let controller = InkOverlayController(presentsPanels: false)
        defer { controller.shutdown() }

        XCTAssertFalse(controller.overlayPanels.isEmpty)
        for panel in controller.overlayPanels.values {
            XCTAssertTrue(panel.ignoresMouseEvents, "Overlay panel must default to 100% click-through")
            XCTAssertEqual(panel.sharingType, .none, "Overlay panel must default to sharingType = .none")
            XCTAssertEqual(panel.level, .floating)
            XCTAssertFalse(panel.isOpaque)
        }
        XCTAssertEqual(controller.toolbarPanel?.sharingType, NSWindow.SharingType.none)
        XCTAssertEqual(controller.statusPillPanel?.sharingType, NSWindow.SharingType.none)
        XCTAssertTrue(controller.statusPillPanel?.ignoresMouseEvents ?? false)
        XCTAssertFalse(controller.overlayWindowIDs.isEmpty, "Controller must export active overlay CGWindowIDs")

        // Add persistent ink and verify Retina image rendering + private pasteboard copy (PNG + text + JSON).
        let item = InkItem(
            id: "smoke-callout",
            kind: .callout(text: "Verified answer"),
            bounds: InkRect(x: 40, y: 40, width: 220, height: 80)
        )
        controller.apply(event: .upsert(item))
        let canvas = try XCTUnwrap(controller.canvasViews.values.first)
        let rendered = try XCTUnwrap(canvas.renderItemImage(id: "smoke-callout"))
        XCTAssertGreaterThan(rendered.size.width, 200)

        let privatePB = NSPasteboard(name: NSPasteboard.Name("InkOverlayKitTests-\(UUID().uuidString)"))
        defer { privatePB.releaseGlobally() }
        XCTAssertTrue(controller.copyInk(itemID: "smoke-callout", pasteboard: privatePB))
        XCTAssertTrue(privatePB.string(forType: .string)?.contains("Verified answer") == true)
        XCTAssertNotNil(privatePB.string(forType: InkCanvasView.copyJSONPasteboardType))
        XCTAssertNotNil(privatePB.data(forType: .png))

        // Switch to editInk -> panels accept mouse events and toolbar becomes visible.
        XCTAssertTrue(controller.setMode(.editInk))
        XCTAssertEqual(controller.store.mode, .editInk)
        XCTAssertTrue(controller.overlayPanels.values.allSatisfy { !$0.isVisible && !$0.isKeyWindow })
        XCTAssertFalse(controller.toolbarPanel?.isVisible ?? true)
        for panel in controller.overlayPanels.values {
            XCTAssertFalse(panel.ignoresMouseEvents)
            XCTAssertEqual(panel.sharingType, .none)
        }

        // Control lease immediately forces clickThrough and refuses editInk.
        controller.setControlLeaseActive(true)
        XCTAssertEqual(controller.store.mode, .clickThrough)
        for panel in controller.overlayPanels.values {
            XCTAssertTrue(panel.ignoresMouseEvents)
        }
        XCTAssertFalse(controller.setMode(.editInk))
        for panel in controller.overlayPanels.values {
            XCTAssertTrue(panel.ignoresMouseEvents)
        }

        // Release lease -> editInk works again.
        controller.setControlLeaseActive(false)
        XCTAssertTrue(controller.setMode(.editInk))
    }

    func testMenuNotificationsAreCoalescedAndToolbarPositionSurvivesEdits() throws {
        let controller = InkOverlayController(presentsPanels: false)
        defer { controller.shutdown() }
        var changes = 0
        controller.onMenuStateChanged = { changes += 1 }
        controller.apply(event: .upsert(InkItem(id: "move", kind: .box(label: nil),
                                              bounds: InkRect(x: 20, y: 20, width: 50, height: 50))))
        XCTAssertEqual(changes, 1)
        XCTAssertTrue(controller.setMode(.editInk))
        XCTAssertEqual(changes, 2)
        let toolbar = try XCTUnwrap(controller.toolbarPanel)
        let dragged = toolbar.frame.origin.applying(CGAffineTransform(translationX: 25, y: -20))
        toolbar.setFrameOrigin(dragged)
        for _ in 0..<30 { XCTAssertTrue(controller.store.move(id: "move", dx: 1, dy: 1)) }
        XCTAssertEqual(changes, 2)
        XCTAssertEqual(toolbar.frame.origin, dragged)
        XCTAssertFalse(toolbar.isVisible)
    }

    func testDisplayProjectionVisibilityHitTestingAndCrossDisplayMovement() throws {
        let store = InkStore()
        let primaryFrame = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let leftFrame = InkCanvasView.globalFrame(
            screenFrame: CGRect(x: -1200, y: 0, width: 1200, height: 800), primaryHeight: 900)
        let aboveFrame = InkCanvasView.globalFrame(
            screenFrame: CGRect(x: 0, y: 900, width: 1440, height: 900), primaryHeight: 900)
        XCTAssertEqual(leftFrame, CGRect(x: -1200, y: 100, width: 1200, height: 800))
        XCTAssertEqual(aboveFrame, CGRect(x: 0, y: -900, width: 1440, height: 900))
        func canvas(_ id: UInt32, _ frame: CGRect) -> InkCanvasView {
            InkCanvasView(frame: CGRect(origin: .zero, size: frame.size), displayID: id,
                          isPrimaryDisplay: id == 1, displayGlobalFrame: frame, store: store)
        }
        let primary = canvas(1, primaryFrame), left = canvas(2, leftFrame), above = canvas(3, aboveFrame)
        let window = InkAnchor.window(windowID: 42, pid: 1,
                                      originBounds: InkRect(x: -500, y: 100, width: 600, height: 400), spaceVisible: true)
        let item = InkItem(id: "left", kind: .box(label: nil),
                           bounds: InkRect(x: -400, y: 150, width: 100, height: 60), anchor: window)
        store.upsert(item)
        XCTAssertTrue(primary.visibleItems.isEmpty)
        XCTAssertEqual(left.localItem(item).bounds, InkRect(x: 800, y: 50, width: 100, height: 60))
        XCTAssertEqual(left.hitTestItem(at: CGPoint(x: 810, y: 60))?.id, "left")
        XCTAssertNil(left.hitTestItem(at: CGPoint(x: 410, y: 60)))
        XCTAssertEqual(left.itemPoint(fromLocal: CGPoint(x: 810, y: 60), item: item), InkPoint(x: -390, y: 160))
        store.reconcileWindows([ObservedWindowGeometry(windowID: 42, pid: 1,
            bounds: InkRect(x: 0, y: -800, width: 600, height: 400))])
        XCTAssertTrue(left.visibleItems.isEmpty)
        XCTAssertEqual(above.visibleItems.map(\.id), ["left"])
        XCTAssertEqual(above.hitTestItem(at: CGPoint(x: 110, y: 160))?.id, "left")

        let crossing = InkItem(id: "cross", kind: .box(label: nil),
                               bounds: InkRect(x: -50, y: 200, width: 100, height: 50), anchor: window)
        store.upsert(crossing)
        XCTAssertTrue(primary.visibleItems.contains { $0.id == "cross" })
        XCTAssertTrue(left.visibleItems.contains { $0.id == "cross" })
        XCTAssertEqual(primary.hitTestItem(at: CGPoint(x: 10, y: 220))?.id, "cross")
        XCTAssertEqual(left.hitTestItem(at: CGPoint(x: 1190, y: 120))?.id, "cross")

        store.upsert(InkItem(id: "default", kind: .box(label: nil),
                             bounds: InkRect(x: 20, y: 30, width: 40, height: 40)))
        store.upsert(InkItem(id: "local-left", kind: .box(label: nil),
                             bounds: InkRect(x: 30, y: 40, width: 40, height: 40), anchor: .display(displayID: 2)))
        XCTAssertTrue(primary.visibleItems.contains { $0.id == "default" })
        XCTAssertFalse(left.visibleItems.contains { $0.id == "default" })
        XCTAssertEqual(left.hitTestItem(at: CGPoint(x: 35, y: 45))?.id, "local-left")
        XCTAssertFalse(above.visibleItems.contains { $0.id == "local-left" })
    }

    func testCopyAllUsesExactlyTheDisplayScopeAcrossPNGJSONAndText() throws {
        let store = InkStore()
        let canvas = InkCanvasView(frame: CGRect(x: 0, y: 0, width: 800, height: 600),
                                   displayID: 1, store: store)
        store.upsert(InkItem(id: "here", kind: .callout(text: "Visible"),
                             bounds: InkRect(x: 10, y: 20, width: 100, height: 50)))
        store.upsert(InkItem(id: "elsewhere", kind: .callout(text: "Hidden"),
                             bounds: InkRect(x: 500, y: 500, width: 500, height: 200), anchor: .display(displayID: 2)))
        let pb = NSPasteboard(name: NSPasteboard.Name("InkScopeTests-\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        XCTAssertEqual(canvas.copyScope().map(\.id), ["here"])
        XCTAssertTrue(canvas.copyToPasteboard(pasteboard: pb))
        let json = try XCTUnwrap(pb.string(forType: InkCanvasView.copyJSONPasteboardType))
        let decoded = try InkCodec.makeDecoder().decode([InkItem].self, from: Data(json.utf8))
        XCTAssertEqual(decoded.map(\.id), ["here"])
        let text = try XCTUnwrap(pb.string(forType: .string))
        XCTAssertTrue(text.contains("Visible"))
        XCTAssertFalse(text.contains("Hidden"))
        let png = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(pb.data(forType: .png))))
        XCTAssertEqual(png.pixelsWide, 312) // (100 + 2*28 padding) * 2
        XCTAssertEqual(png.pixelsHigh, 212)
        XCTAssertFalse(canvas.copyToPasteboard(itemID: "elsewhere", pasteboard: pb))
        XCTAssertEqual(pb.string(forType: .string), text) // Failed copy preserves clipboard.
    }

    func testWindowDragAndResizeUseTheSameLocalProjectionAsHitTesting() throws {
        let store = InkStore()
        let canvas = InkCanvasView(frame: CGRect(x: 0, y: 0, width: 1200, height: 800),
                                   displayID: 2, isPrimaryDisplay: false,
                                   displayGlobalFrame: CGRect(x: -1200, y: -800, width: 1200, height: 800),
                                   store: store)
        store.upsert(InkItem(id: "drag", kind: .box(label: nil),
            bounds: InkRect(x: -1100, y: -700, width: 100, height: 60),
            anchor: .window(windowID: 1, pid: 1,
                            originBounds: InkRect(x: -1200, y: -800, width: 800, height: 600), spaceVisible: true)))
        store.setMode(.editInk)
        func mouse(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: canvas.convert(point, to: nil),
                modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1))
        }
        canvas.mouseDown(with: try mouse(.leftMouseDown, CGPoint(x: 130, y: 125)))
        canvas.mouseDragged(with: try mouse(.leftMouseDragged, CGPoint(x: 150, y: 135)))
        canvas.mouseUp(with: try mouse(.leftMouseUp, CGPoint(x: 150, y: 135)))
        XCTAssertEqual(store.item(id: "drag")?.bounds, InkRect(x: -1080, y: -690, width: 100, height: 60))
        // Bottom-right resize handle is local (220,170), while stored bounds remain global.
        canvas.mouseDown(with: try mouse(.leftMouseDown, CGPoint(x: 220, y: 170)))
        canvas.mouseDragged(with: try mouse(.leftMouseDragged, CGPoint(x: 250, y: 195)))
        canvas.mouseUp(with: try mouse(.leftMouseUp, CGPoint(x: 250, y: 195)))
        XCTAssertEqual(store.item(id: "drag")?.bounds, InkRect(x: -1080, y: -690, width: 130, height: 85))
        XCTAssertEqual(canvas.hitTestItem(at: CGPoint(x: 245, y: 190))?.id, "drag")
        XCTAssertNil(canvas.window) // No visible or key window was needed to test the input path.
    }

    func testInvalidBoundsAndDrawingCoordinatesRejectedAndRasterCapped() throws {
        let store = InkStore()
        var item = InkItem(id: "bad", kind: .box(label: nil), bounds: InkRect(x: 0, y: 0, width: 10, height: 10))
        for rect in [
            InkRect(x: .nan, y: 0, width: 10, height: 10),
            InkRect(x: 0, y: .infinity, width: 10, height: 10),
            InkRect(x: 0, y: 0, width: 32_769, height: 10),
            InkRect(x: 0, y: 0, width: -1, height: 10),
            InkRect(x: 0, y: 0, width: 10, height: -.infinity)
        ] {
            item.bounds = rect
            XCTAssertFalse(store.upsert(item))
        }
        XCTAssertTrue(store.items.isEmpty)
        item.bounds = InkRect(x: 0, y: 0, width: 100, height: 100)
        item.kind = .arrow(from: InkPoint(x: .nan, y: 0), to: InkPoint(x: 1, y: 1), label: nil)
        XCTAssertFalse(store.upsert(item))
        item.kind = .box(label: nil)
        XCTAssertTrue(store.upsert(item))
        XCTAssertFalse(store.move(id: "bad", dx: .infinity, dy: 0))
        XCTAssertFalse(store.resize(id: "bad", to: InkRect(x: 0, y: 0, width: 1e30, height: 50)))
        XCTAssertEqual(store.item(id: "bad")?.bounds, item.bounds)
        let raster = try XCTUnwrap(InkCanvasView.rasterSize(for: CGSize(width: 65_536, height: 32_768), scale: 2))
        XCTAssertEqual(raster.width, 8192)
        XCTAssertEqual(raster.height, 4096)
        XCTAssertNil(InkCanvasView.rasterSize(for: CGSize(width: CGFloat.infinity, height: 50), scale: 2))
        XCTAssertNil(InkCanvasView.rasterSize(for: CGSize(width: 50, height: 50), scale: .nan))
    }

    // MARK: - Optional Push-to-Talk

    func testVoicePTTCommitPostsExactCallAndHeadersOnce() async throws {
        let fixture = makeHostInkFixture()
        defer { fixture.close() }
        let bridge = VoicePTTBridge(configuration: .init(baseURL: fixture.url, headers: fixture.headers),
                                    session: fixture.session)
        var talking: [Bool] = []
        bridge.onTalkingChanged = { talking.append($0) }
        bridge.setActiveCall(id: "call-1")
        bridge.beginTalking()
        bridge.beginTalking() // Auto-repeat is not another transition.
        XCTAssertTrue(bridge.isTalking)
        XCTAssertEqual(talking, [true])
        bridge.commitTurn()
        bridge.commitTurn() // Duplicate key-up cannot submit twice.
        XCTAssertFalse(bridge.isTalking)
        XCTAssertEqual(talking, [true, false])
        try await waitForInk { fixture.posts.count == 2 }
        XCTAssertEqual(try pttBodies(fixture).map { $0["action"] }, ["begin", "commit"])
        XCTAssertEqual(try pttBodies(fixture).first, ["id": "call-1", "action": "begin"])
        let request = try XCTUnwrap(fixture.posts.last)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url, fixture.url.appendingPathComponent("api/voice/ptt"))
        XCTAssertEqual(request.timeoutInterval, 5)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        for (key, value) in fixture.headers { XCTAssertEqual(request.value(forHTTPHeaderField: key), value) }
        let body = try JSONDecoder().decode([String: String].self, from: XCTUnwrap(request.httpBody))
        XCTAssertEqual(body, ["id": "call-1", "action": "commit"])
        XCTAssertEqual(bridge.activeCallID, "call-1")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(fixture.posts.count, 2)
    }

    func testVoicePTTCancelPostsCancelAndReleaseDoesNotCommit() async throws {
        let fixture = makeHostInkFixture()
        defer { fixture.close() }
        let bridge = VoicePTTBridge(configuration: .init(baseURL: fixture.url, headers: fixture.headers),
                                    session: fixture.session)
        bridge.setActiveCall(id: "call-1")
        bridge.beginTalking()
        bridge.cancelTurn() // Consumer's Escape handler.
        bridge.commitTurn() // A later physical key-up must not commit a canceled turn.
        XCTAssertFalse(bridge.isTalking)
        try await waitForInk { fixture.posts.count == 2 }
        XCTAssertEqual(try pttBodies(fixture).map { $0["action"] }, ["begin", "cancel"])
        let request = try XCTUnwrap(fixture.posts.last)
        XCTAssertEqual(request.url?.path, "/api/voice/ptt")
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: XCTUnwrap(request.httpBody)),
                       ["id": "call-1", "action": "cancel"])
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(fixture.posts.count, 2)
    }

    func testVoicePTTIdleAndMissingCallNeverSendRequests() async throws {
        let fixture = makeHostInkFixture()
        defer { fixture.close() }
        let bridge = VoicePTTBridge(configuration: .init(baseURL: fixture.url, headers: fixture.headers),
                                    session: fixture.session)
        bridge.commitTurn()
        bridge.cancelTurn()
        bridge.beginTalking()
        XCTAssertFalse(bridge.isTalking)
        bridge.commitTurn()
        bridge.setActiveCall(id: "call-1")
        bridge.commitTurn()
        bridge.cancelTurn()
        bridge.setActiveCall(id: "")
        XCTAssertNil(bridge.activeCallID)
        bridge.beginTalking()
        bridge.cancelTurn()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(fixture.posts.isEmpty)
    }

    func testVoicePTTClearingOrSwitchingCallDropsHeldTurnWithoutStaleCommit() async throws {
        let fixture = makeHostInkFixture()
        defer { fixture.close() }
        let bridge = VoicePTTBridge(configuration: .init(baseURL: fixture.url, headers: fixture.headers),
                                    session: fixture.session)
        var talking: [Bool] = []
        bridge.onTalkingChanged = { talking.append($0) }
        bridge.setActiveCall(id: "call-1")
        bridge.beginTalking()
        bridge.setActiveCall(id: "call-1") // An unchanged observation preserves a held turn.
        XCTAssertTrue(bridge.isTalking)
        bridge.setActiveCall(id: nil)
        XCTAssertFalse(bridge.isTalking)
        XCTAssertNil(bridge.activeCallID)
        bridge.commitTurn()
        bridge.setActiveCall(id: "call-1")
        bridge.beginTalking()
        bridge.setActiveCall(id: "call-2")
        XCTAssertFalse(bridge.isTalking)
        XCTAssertEqual(bridge.activeCallID, "call-2")
        bridge.commitTurn()
        XCTAssertEqual(talking, [true, false, true, false])
        try await waitForInk { fixture.posts.count == 4 }
        XCTAssertEqual(try pttBodies(fixture), [
            ["id": "call-1", "action": "begin"], ["id": "call-1", "action": "cancel"],
            ["id": "call-1", "action": "begin"], ["id": "call-1", "action": "cancel"]
        ])
    }

    func testVoicePTTOlderHostsConflictsAndNetworkErrorsDoNotRetryOrResumeTalking() async throws {
        for (status, error) in [(200, nil), (404, nil), (405, nil), (409, nil), (503, nil),
                                (200, URLError.Code.notConnectedToInternet)] {
            let fixture = makeHostInkFixture(registrationStatus: status)
            defer { fixture.close() }
            fixture.setRegistration(status: status, error: error)
            let bridge = VoicePTTBridge(configuration: .init(baseURL: fixture.url, headers: fixture.headers),
                                        session: fixture.session)
            var talking: [Bool] = []
            var results: [VoicePTTDeliveryResult] = []
            bridge.onTalkingChanged = { talking.append($0) }
            bridge.onDeliveryResult = { results.append($0) }
            bridge.setActiveCall(id: "call-1")
            bridge.beginTalking()
            bridge.commitTurn()
            try await waitForInk { results.count == 2 }
            if let error {
                XCTAssertEqual(results, Array(repeating: .unconfirmed(reason: "Transport error (\(error.rawValue))"), count: 2))
            } else {
                switch status {
                case 200: XCTAssertEqual(results, [.accepted(action: "begin"), .accepted(action: "commit")])
                case 404, 405: XCTAssertEqual(results, Array(repeating: .unsupported(statusCode: status), count: 2))
                case 409: XCTAssertEqual(results, Array(repeating: .staleCall(statusCode: status), count: 2))
                default: XCTAssertEqual(results, Array(repeating: .unconfirmed(reason: "HTTP \(status)"), count: 2))
                }
            }
            try await Task.sleep(for: .milliseconds(550))
            XCTAssertEqual(fixture.posts.count, 2, "No retry for HTTP \(status) / \(String(describing: error))")
            XCTAssertEqual(results.count, 2)
            XCTAssertFalse(bridge.isTalking)
            XCTAssertEqual(talking, [true, false])
        }
    }

    func testVoicePTTBusyConflictsDecodeCodeAndErrorWithoutBecomingStaleCalls() async throws {
        for key in ["code", "error"] {
            for code in ["response_in_progress", "task_unavailable", "stale_call"] {
                let body = try JSONEncoder().encode([key: code])
                let received = StreamCounter()
                var response = Data(("HTTP/1.1 409 Conflict\r\nContent-Type: application/json\r\n" +
                    "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n").utf8)
                response.append(body)
                let listener = try makePTTHTTPListener(response: response, received: received)
                defer { listener.cancel() }
                let ready = expectation(description: "PTT conflict origin ready")
                listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
                listener.start(queue: DispatchQueue(label: "InkOverlayKitTests.ptt-conflict"))
                await fulfillment(of: [ready], timeout: 5)
                let port = try XCTUnwrap(listener.port).rawValue
                let bridge = VoicePTTBridge(configuration: .init(
                    baseURL: URL(string: "http://127.0.0.1:\(port)")!, headers: [:]))
                var results: [VoicePTTDeliveryResult] = []
                bridge.onDeliveryResult = { results.append($0) }
                bridge.setActiveCall(id: "call-1")
                bridge.beginTalking()
                bridge.commitTurn()
                try await waitForInk { results.count == 2 }
                let expected: VoicePTTDeliveryResult = code == "stale_call"
                    ? .staleCall(statusCode: 409) : .busy(code: code)
                XCTAssertEqual(results, [expected, expected], "\(key): \(code)")
                XCTAssertEqual(received.value, 2)
                XCTAssertFalse(bridge.isTalking)
            }
        }
    }

    func testVoicePTTRequestsStayFIFOWhileBeginIsDelayedAndBridgeIsReleased() async throws {
        let fixture = makeHostInkFixture(holdsRegistration: true)
        defer { fixture.close() }
        var bridge: VoicePTTBridge? = VoicePTTBridge(
            configuration: .init(baseURL: fixture.url, headers: fixture.headers), session: fixture.session)
        let isReleased = { [weak bridge] in bridge == nil }
        var results: [VoicePTTDeliveryResult] = []
        bridge?.onDeliveryResult = { results.append($0) }
        bridge?.setActiveCall(id: "call-1")
        bridge?.beginTalking()
        try await waitForInk { fixture.posts.count == 1 }
        bridge?.commitTurn()
        bridge?.beginTalking()
        bridge?.cancelTurn()
        bridge = nil
        XCTAssertFalse(isReleased(), "Queued terminal requests must survive owner teardown")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(try pttBodies(fixture), [["id": "call-1", "action": "begin"]])
        fixture.setRegistration(status: 200) // Future requests complete immediately.
        try fixture.completeRegistration(status: 200) // Release the held begin.
        try await waitForInk { results.count == 4 && isReleased() }
        XCTAssertEqual(try pttBodies(fixture), ["begin", "commit", "begin", "cancel"].map {
            ["id": "call-1", "action": $0]
        })
        XCTAssertEqual(results, ["begin", "commit", "begin", "cancel"].map { .accepted(action: $0) })
    }

    func testVoicePTTMaxHoldIsFiniteClampedAndAutoCancelsWithoutCommit() async throws {
        let fixture = makeHostInkFixture()
        defer { fixture.close() }
        var configuration = VoicePTTConfiguration(baseURL: fixture.url, headers: fixture.headers)
        XCTAssertEqual(configuration.maxHoldDuration, 60)
        for value in [Double.nan, .infinity, -.infinity] {
            configuration.maxHoldDuration = value
            XCTAssertEqual(configuration.maxHoldDuration, 60)
        }
        configuration.maxHoldDuration = 0.08
        XCTAssertEqual(configuration.maxHoldDuration, 1)
        XCTAssertEqual(VoicePTTConfiguration(baseURL: fixture.url, headers: [:],
                                           maxHoldDuration: -1).maxHoldDuration, 1)
        let bridge = VoicePTTBridge(configuration: configuration, session: fixture.session)
        var talking: [Bool] = []
        var results: [VoicePTTDeliveryResult] = []
        bridge.onTalkingChanged = { talking.append($0) }
        bridge.onDeliveryResult = { results.append($0) }
        bridge.setActiveCall(id: "call-1")
        bridge.beginTalking()
        XCTAssertTrue(bridge.isTalking)
        try await waitForInk { results.count == 2 }
        XCTAssertFalse(bridge.isTalking)
        XCTAssertEqual(talking, [true, false])
        XCTAssertEqual(try pttBodies(fixture).map { $0["action"] }, ["begin", "cancel"])
        XCTAssertEqual(results, [.accepted(action: "begin"), .accepted(action: "cancel")])
        bridge.commitTurn() // Lost key-up arriving after timeout cannot commit.
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(fixture.posts.count, 2)
    }

    func testVoicePTTCompletedTurnCancelsItsTimerBeforeNextHeldTurn() async throws {
        let fixture = makeHostInkFixture()
        defer { fixture.close() }
        let bridge = VoicePTTBridge(configuration: .init(baseURL: fixture.url, headers: fixture.headers,
                                                        maxHoldDuration: 1), session: fixture.session)
        bridge.setActiveCall(id: "call-1")
        bridge.beginTalking()
        try await Task.sleep(for: .milliseconds(600))
        bridge.commitTurn()
        bridge.beginTalking()
        try await Task.sleep(for: .milliseconds(600)) // First timer's original deadline passed.
        XCTAssertTrue(bridge.isTalking, "Canceled timer must not cancel the next turn")
        bridge.cancelTurn()
        try await waitForInk { fixture.posts.count == 4 }
        XCTAssertEqual(try pttBodies(fixture).map { $0["action"] }, ["begin", "commit", "begin", "cancel"])
    }

    private func pttBodies(_ fixture: HostInkFixture) throws -> [[String: String]] {
        try fixture.posts.map { try JSONDecoder().decode([String: String].self, from: XCTUnwrap($0.httpBody)) }
    }

    func testVoicePTTRefusesCredentialRedirectsWithOwnedAndInjectedSessions() async throws {
        // Two owned loopback origins: no external network, user host or OS permission.
        let redirectedRequests = StreamCounter()
        let target = try makePTTHTTPListener(response: Data(
            "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8),
            received: redirectedRequests)
        defer { target.cancel() }
        let targetReady = expectation(description: "Redirect destination ready")
        target.stateUpdateHandler = { if case .ready = $0 { targetReady.fulfill() } }
        target.start(queue: DispatchQueue(label: "InkOverlayKitTests.ptt-target"))
        await fulfillment(of: [targetReady], timeout: 5)
        let targetPort = try XCTUnwrap(target.port).rawValue
        let initialRequests = StreamCounter()
        let origin = try makePTTHTTPListener(response: Data(
            ("HTTP/1.1 307 Temporary Redirect\r\nLocation: http://127.0.0.1:\(targetPort)/must-not-arrive\r\n" +
             "Content-Length: 0\r\nConnection: close\r\n\r\n").utf8), received: initialRequests)
        defer { origin.cancel() }
        let originReady = expectation(description: "PTT origin ready")
        origin.stateUpdateHandler = { if case .ready = $0 { originReady.fulfill() } }
        origin.start(queue: DispatchQueue(label: "InkOverlayKitTests.ptt-origin"))
        await fulfillment(of: [originReady], timeout: 5)
        let originPort = try XCTUnwrap(origin.port).rawValue
        let configuration = VoicePTTConfiguration(baseURL: URL(string: "http://127.0.0.1:\(originPort)")!,
            headers: ["Authorization": "Bearer synthetic-test-token", "X-Amplifier-Client": "native-test-client"])
        let injectedSession = URLSession(configuration: .ephemeral) // No session-level redirect policy.
        defer { injectedSession.invalidateAndCancel() }
        for (index, session) in [nil, injectedSession].enumerated() {
            let bridge = VoicePTTBridge(configuration: configuration, session: session)
            bridge.setActiveCall(id: "call-1")
            bridge.beginTalking()
            bridge.commitTurn()
            try await waitForInk { initialRequests.value == (index + 1) * 2 }
            try await Task.sleep(for: .milliseconds(250))
            XCTAssertEqual(redirectedRequests.value, 0, "Credentials must stay at the original host")
            XCTAssertEqual(initialRequests.value, (index + 1) * 2, "No replay of redirected begin/commit")
            XCTAssertFalse(bridge.isTalking)
        }
    }

    func testPushToTalkComboIsDistinctAndDefaultOffEvenWithHandlersAndPTTFlag() {
        XCTAssertEqual(InkHotkeyAction.pushToTalk.combo, .pushToTalk)
        XCTAssertNotEqual(InkHotkeyAction.pushToTalk.combo, InkHotkeyAction.quickInvoke.combo)
        XCTAssertNotEqual(InkHotkeyAction.pushToTalk.combo, InkHotkeyAction.toggleEditInk.combo)
        XCTAssertEqual(Set(InkHotkeyAction.allCases.map(\.combo)).count, 3)
        XCTAssertEqual(HotkeyCombo.quickInvoke.keyCode, UInt32(kVK_ANSI_A))
        XCTAssertEqual(HotkeyCombo.quickInvoke.modifiers, UInt32(controlKey | optionKey | shiftKey))
        XCTAssertEqual(HotkeyCombo.toggleEditInk.keyCode, UInt32(kVK_ANSI_I))
        XCTAssertEqual(HotkeyCombo.toggleEditInk.modifiers, UInt32(controlKey | optionKey | shiftKey))
        XCTAssertEqual(HotkeyCombo.pushToTalk.keyCode, UInt32(kVK_ANSI_T))
        XCTAssertEqual(HotkeyCombo.pushToTalk.modifiers, UInt32(controlKey | optionKey | shiftKey))
        // Default shortcuts must avoid common desktop assistant defaults (⌥Space, ⌥⇧Space, ⌃⌥I).
        let commonAssistantDefaults: Set<HotkeyCombo> = [
            HotkeyCombo(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey)),
            HotkeyCombo(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey | shiftKey)),
            HotkeyCombo(keyCode: UInt32(kVK_ANSI_I), modifiers: UInt32(controlKey | optionKey))
        ]
        for action in InkHotkeyAction.allCases {
            XCTAssertFalse(commonAssistantDefaults.contains(action.combo),
                           "\(action.rawValue) default must not collide with common assistant defaults")
        }
        let suite = "PTTShortcutTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let manager = InkGlobalHotkeyManager()
        manager.onTrigger = { _ in XCTFail("Disabled key-down") }
        manager.onRelease = { _ in XCTFail("Disabled key-up") }
        manager.onCancel = { _ in XCTFail("Disabled cancellation") }
        XCTAssertFalse(GlobalHotkeyManager.inkShortcutsEnabled(in: defaults))
        XCTAssertTrue(manager.registeredIDs.isEmpty)
        XCTAssertTrue(manager.configureInkShortcuts(
            enabled: GlobalHotkeyManager.inkShortcutsEnabled(in: defaults),
            quickInvoke: {}, toggleEditInk: {}, registerPushToTalk: true).isEmpty)
        XCTAssertTrue(manager.registeredIDs.isEmpty)
    }

    func testInkAndPushToTalkLaunchPreferencesAreIndependentAndDefaultOff() {
        let suite = "IndependentShortcutTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let ink = InkGlobalHotkeyManager(), ptt = InkGlobalHotkeyManager()
        defer { ink.unregisterAll(); ptt.unregisterAll() }
        ptt.onTrigger = { _ in XCTFail("Disabled key-down") }
        ptt.onRelease = { _ in XCTFail("Disabled key-up") }
        ptt.onCancel = { _ in XCTFail("Disabled cancellation") }
        XCTAssertFalse(GlobalHotkeyManager.inkShortcutsEnabled(in: defaults))
        XCTAssertFalse(GlobalHotkeyManager.pushToTalkShortcutEnabled(in: defaults))
        XCTAssertTrue(ink.configure(enabled: GlobalHotkeyManager.inkShortcutsEnabled(in: defaults)).isEmpty)
        XCTAssertTrue(ptt.configure(enabled: GlobalHotkeyManager.pushToTalkShortcutEnabled(in: defaults),
                                    registerInkShortcuts: false, registerPushToTalk: true).isEmpty)
        XCTAssertTrue(ink.registeredIDs.isEmpty)
        XCTAssertTrue(ptt.registeredIDs.isEmpty)
        defaults.set(true, forKey: GlobalHotkeyManager.pushToTalkPreferenceKey)
        XCTAssertTrue(GlobalHotkeyManager.pushToTalkShortcutEnabled(in: defaults))
        XCTAssertFalse(GlobalHotkeyManager.inkShortcutsEnabled(in: defaults))
        defaults.set(false, forKey: GlobalHotkeyManager.pushToTalkPreferenceKey)
        defaults.set(true, forKey: GlobalHotkeyManager.inkPreferenceKey)
        XCTAssertTrue(GlobalHotkeyManager.inkShortcutsEnabled(in: defaults))
        XCTAssertFalse(GlobalHotkeyManager.pushToTalkShortcutEnabled(in: defaults))
    }

    func testPTTOnlyConfigurationNeverClaimsInkAndCancelsHeldShortcutOnCleanup() throws {
        for cleanup in ["disable", "reconfigure", "unregister"] {
            let manager = InkGlobalHotkeyManager()
            defer { manager.unregisterAll() }
            var transitions: [String] = []
            manager.onTrigger = { transitions.append("begin:\($0.rawValue)") }
            manager.onRelease = { transitions.append("commit:\($0.rawValue)") }
            manager.onCancel = { transitions.append("cancel:\($0.rawValue)") }
            XCTAssertTrue(manager.configure(enabled: true, registerInkShortcuts: false,
                                            registerPushToTalk: true).isEmpty)
            XCTAssertEqual(manager.registeredIDs, [InkHotkeyAction.pushToTalk.rawValue])
            XCTAssertNil(manager.numericID(for: InkHotkeyAction.quickInvoke.rawValue))
            XCTAssertNil(manager.numericID(for: InkHotkeyAction.toggleEditInk.rawValue))
            let id = try XCTUnwrap(manager.numericID(for: InkHotkeyAction.pushToTalk.rawValue))
            XCTAssertEqual(try sendCarbonHotkey(id: id, kind: kEventHotKeyPressed), noErr)
            switch cleanup {
            case "disable":
                manager.configure(enabled: false, registerInkShortcuts: false, registerPushToTalk: true)
            case "reconfigure":
                manager.configure(enabled: true, registerInkShortcuts: false, registerPushToTalk: true)
            default:
                manager.unregisterAll()
            }
            XCTAssertEqual(transitions, ["begin:push-to-talk", "cancel:push-to-talk"], cleanup)
            XCTAssertEqual(try sendCarbonHotkey(id: id, kind: kEventHotKeyReleased),
                           OSStatus(eventNotHandledErr))
            manager.unregisterAll()
            XCTAssertEqual(transitions, ["begin:push-to-talk", "cancel:push-to-talk"])
        }
    }

    func testPTTConflictIsIndependentOfInkRegistrations() {
        let ink = InkGlobalHotkeyManager(), ptt = InkGlobalHotkeyManager(), conflictingPTT = InkGlobalHotkeyManager()
        defer { ink.unregisterAll(); ptt.unregisterAll(); conflictingPTT.unregisterAll() }
        for manager in [ptt, conflictingPTT] {
            manager.onTrigger = { _ in }
            manager.onRelease = { _ in }
            manager.onCancel = { _ in }
        }
        XCTAssertTrue(ink.configure(enabled: true).isEmpty)
        XCTAssertEqual(ink.registeredIDs, [InkHotkeyAction.quickInvoke.rawValue, InkHotkeyAction.toggleEditInk.rawValue])
        XCTAssertTrue(ptt.configure(enabled: true, registerInkShortcuts: false, registerPushToTalk: true).isEmpty)
        let failures = conflictingPTT.configure(enabled: true, registerInkShortcuts: false, registerPushToTalk: true)
        XCTAssertEqual(Set(failures.keys), [InkHotkeyAction.pushToTalk.rawValue])
        XCTAssertTrue(conflictingPTT.registeredIDs.isEmpty)
        XCTAssertEqual(ptt.registeredIDs, [InkHotkeyAction.pushToTalk.rawValue])
        ptt.configure(enabled: false, registerInkShortcuts: false, registerPushToTalk: true)
        XCTAssertEqual(ink.registeredIDs, [InkHotkeyAction.quickInvoke.rawValue, InkHotkeyAction.toggleEditInk.rawValue])
        XCTAssertTrue(ptt.registeredIDs.isEmpty)
    }

    func testPushToTalkRegistrationRequiresCancellationCallback() {
        let manager = InkGlobalHotkeyManager()
        defer { manager.unregisterAll() }
        manager.onTrigger = { _ in }
        manager.onRelease = { _ in }
        XCTAssertTrue(manager.configureInkShortcuts(
            enabled: true, quickInvoke: {}, toggleEditInk: {}, registerPushToTalk: true).isEmpty)
        XCTAssertEqual(manager.registeredIDs, [
            InkHotkeyAction.quickInvoke.rawValue, InkHotkeyAction.toggleEditInk.rawValue
        ])

        manager.onCancel = { _ in }
        XCTAssertTrue(manager.configureInkShortcuts(
            enabled: true, quickInvoke: {}, toggleEditInk: {}, registerPushToTalk: true).isEmpty)
        XCTAssertEqual(manager.registeredIDs, Set(InkHotkeyAction.allCases.map(\.rawValue)))
    }

    func testCarbonKeyDownAndKeyUpDispatchSeparatelyAndUnregisterCleansUp() throws {
        var manager: GlobalHotkeyManager? = GlobalHotkeyManager()
        weak var weakManager = manager
        var transitions: [String] = []
        let combo = HotkeyCombo(keyCode: 105, modifiers: UInt32(controlKey | optionKey | cmdKey))
        guard case .success = manager!.register(
            id: "synthetic-ptt", combo: combo,
            onRelease: { transitions.append("up") }, handler: { transitions.append("down") }
        ) else { throw XCTSkip("Carbon global hotkeys unavailable in this session") }
        defer { manager?.unregisterAll() }
        let numericID = try XCTUnwrap(manager?.numericID(for: "synthetic-ptt"))
        func send(_ kind: Int) throws -> OSStatus {
            var event: EventRef?
            XCTAssertEqual(CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kind), 0,
                                       EventAttributes(0), &event), noErr)
            let eventRef = try XCTUnwrap(event)
            defer { ReleaseEvent(eventRef) }
            var id = EventHotKeyID(signature: 0x414D5049 /* AMPI */, id: numericID)
            XCTAssertEqual(SetEventParameter(eventRef, EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID), MemoryLayout<EventHotKeyID>.size, &id), noErr)
            return SendEventToEventTarget(eventRef, GetApplicationEventTarget())
        }
        XCTAssertEqual(try send(kEventHotKeyPressed), noErr)
        XCTAssertEqual(transitions, ["down"])
        XCTAssertEqual(try send(kEventHotKeyReleased), noErr)
        XCTAssertEqual(transitions, ["down", "up"])
        manager?.unregisterAll()
        _ = try send(kEventHotKeyPressed)
        _ = try send(kEventHotKeyReleased)
        XCTAssertEqual(transitions, ["down", "up"])
        manager = nil
        XCTAssertNil(weakManager)
        let replacement = GlobalHotkeyManager()
        defer { replacement.unregisterAll() }
        guard case .success = replacement.register(id: "reused", combo: combo, handler: {}) else {
            return XCTFail("Cleanup must release the registered combo")
        }
    }

    func testCarbonManagersUseDistinctIDsAndDoNotStealUnownedEvents() throws {
        let first = InkGlobalHotkeyManager()
        let second = InkGlobalHotkeyManager() // Newest Carbon handler sees events first.
        defer { first.unregisterAll(); second.unregisterAll() }
        var transitions: [String] = []
        for (manager, key, label) in [(first, 105, "first"), (second, 107, "second")] {
            guard case .success = manager.register(
                id: label, combo: .init(keyCode: UInt32(key), modifiers: UInt32(controlKey | optionKey | cmdKey)),
                onRelease: { transitions.append("\(label)-up") },
                handler: { transitions.append("\(label)-down") }
            ) else { throw XCTSkip("Carbon global hotkeys unavailable in this session") }
        }
        let firstID = try XCTUnwrap(first.numericID(for: "first"))
        let secondID = try XCTUnwrap(second.numericID(for: "second"))
        XCTAssertNotEqual(firstID, secondID)
        XCTAssertEqual(second.dispatch(numericID: firstID, released: false), OSStatus(eventNotHandledErr))
        XCTAssertEqual(first.dispatch(numericID: secondID, released: false), OSStatus(eventNotHandledErr))
        XCTAssertTrue(transitions.isEmpty)
        for (id, label) in [(firstID, "first"), (secondID, "second")] {
            XCTAssertEqual(try sendCarbonHotkey(id: id, kind: kEventHotKeyPressed), noErr)
            XCTAssertEqual(transitions.last, "\(label)-down")
            XCTAssertEqual(try sendCarbonHotkey(id: id, kind: kEventHotKeyReleased), noErr)
            XCTAssertEqual(transitions.last, "\(label)-up")
        }
        XCTAssertEqual(transitions, ["first-down", "first-up", "second-down", "second-up"])
        XCTAssertEqual(try sendCarbonHotkey(id: UInt32.max, kind: kEventHotKeyPressed),
                       OSStatus(eventNotHandledErr))
    }

    func testHeldHotkeyUnregisterAndDisableCancelExactlyOnceWithoutRelease() throws {
        for cleanup in ["all", "disable", "single"] {
            let manager = InkGlobalHotkeyManager()
            defer { manager.unregisterAll() }
            var pressed: [InkHotkeyAction] = []
            var released: [InkHotkeyAction] = []
            var canceled: [InkHotkeyAction] = []
            manager.onTrigger = { pressed.append($0) }
            manager.onRelease = { released.append($0) }
            manager.onCancel = { canceled.append($0) }
            guard case .success = manager.register(
                id: InkHotkeyAction.pushToTalk.rawValue,
                combo: .init(keyCode: 105, modifiers: UInt32(controlKey | optionKey | cmdKey)), handler: {}
            ) else { throw XCTSkip("Carbon global hotkeys unavailable in this session") }
            let id = try XCTUnwrap(manager.numericID(for: InkHotkeyAction.pushToTalk.rawValue))
            XCTAssertEqual(try sendCarbonHotkey(id: id, kind: kEventHotKeyPressed), noErr)
            XCTAssertEqual(pressed, [.pushToTalk])
            switch cleanup {
            case "disable":
                _ = manager.configureInkShortcuts(enabled: false, quickInvoke: {}, toggleEditInk: {})
            case "single": manager.unregister(id: InkHotkeyAction.pushToTalk.rawValue)
            default: manager.unregisterAll()
            }
            XCTAssertEqual(canceled, [.pushToTalk], cleanup)
            XCTAssertTrue(released.isEmpty)
            XCTAssertTrue(manager.registeredIDs.isEmpty)
            XCTAssertEqual(try sendCarbonHotkey(id: id, kind: kEventHotKeyReleased),
                           OSStatus(eventNotHandledErr))
            manager.unregisterAll()
            XCTAssertEqual(canceled, [.pushToTalk], "Pressed state must already be empty")
            XCTAssertTrue(released.isEmpty)
        }
    }

    func testUnregisterAllCancelsEveryHeldActionButNotAlreadyReleasedActions() throws {
        let manager = InkGlobalHotkeyManager()
        defer { manager.unregisterAll() }
        var canceled: [InkHotkeyAction] = []
        var released: [InkHotkeyAction] = []
        manager.onCancel = { canceled.append($0) }
        manager.onRelease = { released.append($0) }
        for (index, action) in InkHotkeyAction.allCases.enumerated() {
            guard case .success = manager.register(
                id: action.rawValue, combo: .init(keyCode: UInt32([105, 107, 113][index]),
                                                modifiers: UInt32(controlKey | optionKey | cmdKey)), handler: {}
            ) else { throw XCTSkip("Carbon global hotkeys unavailable in this session") }
            let id = try XCTUnwrap(manager.numericID(for: action.rawValue))
            XCTAssertEqual(try sendCarbonHotkey(id: id, kind: kEventHotKeyPressed), noErr)
            if action == .quickInvoke {
                XCTAssertEqual(try sendCarbonHotkey(id: id, kind: kEventHotKeyReleased), noErr)
            }
        }
        manager.unregisterAll()
        XCTAssertEqual(Set(canceled), [.toggleEditInk, .pushToTalk])
        XCTAssertEqual(canceled.count, 2)
        XCTAssertEqual(released, [.quickInvoke])
        manager.unregisterAll()
        XCTAssertEqual(canceled.count, 2)
    }

    private func sendCarbonHotkey(id numericID: UInt32, kind: Int) throws -> OSStatus {
        var event: EventRef?
        XCTAssertEqual(CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kind), 0,
                                   EventAttributes(0), &event), noErr)
        let eventRef = try XCTUnwrap(event)
        defer { ReleaseEvent(eventRef) }
        var id = EventHotKeyID(signature: 0x414D5049 /* AMPI */, id: numericID)
        XCTAssertEqual(SetEventParameter(eventRef, EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID), MemoryLayout<EventHotKeyID>.size, &id), noErr)
        return SendEventToEventTarget(eventRef, GetApplicationEventTarget())
    }

    func testCarbonDeinitUnregistersWithoutExplicitCleanup() throws {
        var manager: GlobalHotkeyManager? = GlobalHotkeyManager()
        weak var weakManager = manager
        let combo = HotkeyCombo(keyCode: 105, modifiers: UInt32(controlKey | optionKey | shiftKey | cmdKey))
        guard case .success = manager!.register(id: "lifetime", combo: combo, handler: {}) else {
            throw XCTSkip("Carbon global hotkeys unavailable in this session")
        }
        manager = nil
        XCTAssertNil(weakManager)
        let replacement = GlobalHotkeyManager()
        defer { replacement.unregisterAll() }
        guard case .success = replacement.register(id: "reused", combo: combo, handler: {}) else {
            return XCTFail("Deinit must release the registered combo")
        }
    }

    func testGlobalInkShortcutsDefaultOffAndDisableUnregisters() {
        let suite = "InkShortcutTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let manager = GlobalHotkeyManager()
        XCTAssertFalse(GlobalHotkeyManager.inkShortcutsEnabled(in: defaults))
        XCTAssertTrue(manager.registeredIDs.isEmpty)
        let failures = manager.configureInkShortcuts(enabled: GlobalHotkeyManager.inkShortcutsEnabled(in: defaults),
                                                     quickInvoke: {}, toggleEditInk: {})
        XCTAssertTrue(failures.isEmpty)
        XCTAssertTrue(manager.registeredIDs.isEmpty)
        defaults.set(true, forKey: GlobalHotkeyManager.inkPreferenceKey)
        XCTAssertTrue(GlobalHotkeyManager.inkShortcutsEnabled(in: defaults))
        // Never claim the real global shortcuts in tests.
        _ = manager.register(id: "synthetic", combo: HotkeyCombo(keyCode: 105, modifiers: 0x1A00)) {}
        XCTAssertTrue(manager.configureInkShortcuts(enabled: false, quickInvoke: {}, toggleEditInk: {}).isEmpty)
        XCTAssertTrue(manager.registeredIDs.isEmpty)
    }

    @MainActor
    func testGlobalHotkeyManagerHandlesDuplicateIDAndCleanupGracefully() {
        let manager = GlobalHotkeyManager()
        defer { manager.unregisterAll() }

        // Use an obscure key combo so it doesn't collide with macOS defaults.
        let combo = HotkeyCombo(keyCode: 105 /* F13 */, modifiers: UInt32(0x1000 | 0x0800 | 0x0200))
        let first = manager.register(id: "test-hotkey", combo: combo) {}
        if case .success = first {
            XCTAssertTrue(manager.registeredIDs.contains("test-hotkey"))
            let duplicate = manager.register(id: "test-hotkey", combo: combo) {}
            if case .failure(let error) = duplicate {
                XCTAssertEqual(error, .duplicateIdentifier("test-hotkey"))
            } else {
                XCTFail("Expected duplicateIdentifier failure")
            }
            manager.unregister(id: "test-hotkey")
            XCTAssertFalse(manager.registeredIDs.contains("test-hotkey"))
        } else {
            // Even in restricted headless sessions where Carbon hotkey registration returns an error,
            // it must fail gracefully without crashing and leave registeredIDs empty.
            XCTAssertTrue(manager.registeredIDs.isEmpty)
        }
    }

    @MainActor
    func testCustomShortcutCombosPersistValidateDetectDuplicatesAndReset() {
        let suite = "CustomShortcutTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertEqual(GlobalHotkeyManager.combo(for: .quickInvoke, in: defaults), .quickInvoke)
        XCTAssertEqual(GlobalHotkeyManager.combo(for: .toggleEditInk, in: defaults), .toggleEditInk)
        XCTAssertEqual(GlobalHotkeyManager.combo(for: .pushToTalk, in: defaults), .pushToTalk)
        XCTAssertEqual(HotkeyCombo.quickInvoke.displayString, "⌃⌥⇧A")
        XCTAssertEqual(HotkeyCombo.toggleEditInk.displayString, "⌃⌥⇧I")
        XCTAssertEqual(HotkeyCombo.pushToTalk.displayString, "⌃⌥⇧T")

        // Bare key, Shift-only, single-Option letter, or reserved system/menu chords must be rejected.
        XCTAssertNil(HotkeyCombo.from(keyCode: UInt16(kVK_ANSI_A), modifierFlags: []))
        XCTAssertNil(HotkeyCombo.from(keyCode: UInt16(kVK_ANSI_A), modifierFlags: [.shift]))
        XCTAssertNil(HotkeyCombo.from(keyCode: UInt16(kVK_Command), modifierFlags: [.command]))
        XCTAssertNil(HotkeyCombo.from(keyCode: UInt16(kVK_ANSI_A), modifierFlags: [.option]))
        XCTAssertNil(HotkeyCombo.from(keyCode: UInt16(kVK_ANSI_Q), modifierFlags: [.command]))
        XCTAssertNil(HotkeyCombo.from(keyCode: UInt16(kVK_ANSI_W), modifierFlags: [.command]))
        XCTAssertNil(HotkeyCombo.from(keyCode: UInt16(kVK_ANSI_C), modifierFlags: [.command]))
        XCTAssertNil(HotkeyCombo.from(keyCode: UInt16(kVK_ANSI_V), modifierFlags: [.command]))
        XCTAssertNil(HotkeyCombo.from(keyCode: UInt16(kVK_Space), modifierFlags: [.command]))
        XCTAssertNil(HotkeyCombo.from(keyCode: UInt16(kVK_ANSI_D), modifierFlags: [.option, .command]))

        // Non-ASCII keys (arrows, delete, escape, function keys) must not emit bogus menu keyEquivalents.
        XCTAssertNil(HotkeyCombo(keyCode: UInt32(kVK_LeftArrow), modifiers: UInt32(controlKey | optionKey)).menuKeyEquivalent)
        XCTAssertNil(HotkeyCombo(keyCode: UInt32(kVK_Delete), modifiers: UInt32(controlKey | optionKey)).menuKeyEquivalent)
        XCTAssertNil(HotkeyCombo(keyCode: UInt32(kVK_Escape), modifiers: UInt32(controlKey | optionKey)).menuKeyEquivalent)
        XCTAssertNil(HotkeyCombo(keyCode: UInt32(kVK_F13), modifiers: UInt32(controlKey | optionKey)).menuKeyEquivalent)
        XCTAssertEqual(HotkeyCombo.toggleEditInk.menuKeyEquivalent?.key, "i")
        XCTAssertEqual(HotkeyCombo.toggleEditInk.menuKeyEquivalent?.modifiers, [.control, .option, .shift])

        let customPTT = HotkeyCombo(keyCode: UInt32(kVK_ANSI_V), modifiers: UInt32(controlKey | optionKey))
        XCTAssertEqual(customPTT.displayString, "⌃⌥V")
        XCTAssertEqual(GlobalHotkeyManager.setCombo(customPTT, for: .pushToTalk, in: defaults), .saved(customPTT))
        XCTAssertEqual(GlobalHotkeyManager.combo(for: .pushToTalk, in: defaults), customPTT)

        // Assigning the same combo to another action must be rejected as a conflict.
        XCTAssertEqual(
            GlobalHotkeyManager.setCombo(customPTT, for: .quickInvoke, in: defaults),
            .conflictsWith(.pushToTalk)
        )
        XCTAssertEqual(GlobalHotkeyManager.combo(for: .quickInvoke, in: defaults), .quickInvoke)

        // Reset restores all defaults cleanly.
        GlobalHotkeyManager.resetCombos(in: defaults)
        XCTAssertEqual(GlobalHotkeyManager.combo(for: .pushToTalk, in: defaults), .pushToTalk)
    }

    @MainActor
    func testConfigureRegistersCustomCombosFromDefaults() throws {
        let suite = "CustomCarbonShortcutTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let customPTT = HotkeyCombo(keyCode: UInt32(kVK_F14), modifiers: UInt32(controlKey | optionKey | shiftKey))
        XCTAssertEqual(GlobalHotkeyManager.setCombo(customPTT, for: .pushToTalk, in: defaults), .saved(customPTT))

        let manager = GlobalHotkeyManager()
        defer { manager.unregisterAll() }
        var triggered: [InkHotkeyAction] = []
        manager.onTrigger = { triggered.append($0) }
        manager.onRelease = { _ in }
        manager.onCancel = { _ in }

        let failures = manager.configure(
            enabled: true,
            registerInkShortcuts: false,
            registerPushToTalk: true,
            combos: GlobalHotkeyManager.resolvedCombos(in: defaults)
        )
        if !failures.isEmpty {
            throw XCTSkip("Carbon global hotkeys unavailable in this session")
        }
        let id = try XCTUnwrap(manager.numericID(for: InkHotkeyAction.pushToTalk.rawValue))
        XCTAssertEqual(try sendCarbonHotkey(id: id, kind: kEventHotKeyPressed), noErr)
        XCTAssertEqual(triggered, [.pushToTalk])
    }

    @MainActor
    func testEditInkUsesNonZeroBackdropForHitTestingAndRestoresClearOnExit() throws {
        let controller = InkOverlayController(presentsPanels: false)
        defer { controller.shutdown() }

        for panel in controller.overlayPanels.values {
            XCTAssertEqual(panel.backgroundColor.alphaComponent, 0.0, accuracy: 0.0001)
            XCTAssertTrue(panel.ignoresMouseEvents)
        }

        XCTAssertTrue(controller.setMode(.editInk))
        for panel in controller.overlayPanels.values {
            XCTAssertGreaterThan(panel.backgroundColor.alphaComponent, 0.0,
                                 "Edit mode needs non-zero alpha so macOS WindowServer delivers clicks")
            XCTAssertFalse(panel.ignoresMouseEvents)
        }
        for canvas in controller.canvasViews.values {
            XCTAssertTrue(canvas.acceptsFirstMouse(for: nil))
        }

        // Control lease immediately restores click-through and clear backdrop.
        controller.setControlLeaseActive(true)
        for panel in controller.overlayPanels.values {
            XCTAssertEqual(panel.backgroundColor.alphaComponent, 0.0, accuracy: 0.0001)
            XCTAssertTrue(panel.ignoresMouseEvents)
        }
    }

    @MainActor
    func testSelectToolSelectsMovesAndDeletesDrawnFreehandStrokeViaNSEvent() throws {
        let controller = InkOverlayController(presentsPanels: false)
        defer { controller.shutdown() }
        XCTAssertTrue(controller.setMode(.editInk))
        let panel = try XCTUnwrap(controller.overlayPanels.values.first)
        let canvas = try XCTUnwrap(controller.canvasViews.values.first)
        let store = controller.store

        func makeMouse(_ type: NSEvent.EventType, atFlipped pt: CGPoint) throws -> NSEvent {
            // Canvas is flipped (top-left origin); NSWindow coordinates are bottom-left.
            let winPt = canvas.convert(pt, to: nil)
            return try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: winPt, modifierFlags: [], timestamp: 0,
                windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
            ))
        }

        // 1. Draw a freehand stroke via real mouseDown -> mouseDragged -> mouseUp.
        store.setEditTool(.freehand)
        canvas.mouseDown(with: try makeMouse(.leftMouseDown, atFlipped: CGPoint(x: 100, y: 100)))
        canvas.mouseDragged(with: try makeMouse(.leftMouseDragged, atFlipped: CGPoint(x: 180, y: 140)))
        canvas.mouseDragged(with: try makeMouse(.leftMouseDragged, atFlipped: CGPoint(x: 220, y: 180)))
        canvas.mouseUp(with: try makeMouse(.leftMouseUp, atFlipped: CGPoint(x: 220, y: 180)))

        XCTAssertEqual(store.items.count, 1)
        let stroke = try XCTUnwrap(store.items.first)
        let origBounds = stroke.bounds

        // 2. Switch to Select tool, deselect, then click & drag the stroke via real NSEvents.
        store.setEditTool(.select)
        store.select(id: nil)
        XCTAssertNil(store.selectedItemID)

        canvas.mouseDown(with: try makeMouse(.leftMouseDown, atFlipped: CGPoint(x: 160, y: 140)))
        XCTAssertEqual(store.selectedItemID, stroke.id, "Select mouseDown must select the drawn stroke")
        canvas.mouseDragged(with: try makeMouse(.leftMouseDragged, atFlipped: CGPoint(x: 210, y: 115)))
        canvas.mouseUp(with: try makeMouse(.leftMouseUp, atFlipped: CGPoint(x: 210, y: 115)))

        let moved = try XCTUnwrap(store.item(id: stroke.id))
        XCTAssertEqual(moved.bounds.x, origBounds.x + 50, accuracy: 0.5)
        XCTAssertEqual(moved.bounds.y, origBounds.y - 25, accuracy: 0.5)

        // 3. Delete the selected stroke via real Backspace NSEvent.
        let deleteEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: panel.windowNumber, context: nil,
            characters: "\u{7f}", charactersIgnoringModifiers: "\u{7f}",
            isARepeat: false, keyCode: UInt16(kVK_Delete)
        ))
        canvas.keyDown(with: deleteEvent)
        XCTAssertNil(store.item(id: stroke.id))
        XCTAssertNil(store.selectedItemID)
    }

    @MainActor
    func testGlobalShortcutsWindowCancelsOnResignKeyIgnoresOtherWindowsAndCleansUpOnDeinit() throws {
        let suite = "RecorderWindowTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        var suspendedStates: [Bool] = []
        var changedCount = 0
        weak var weakController: GlobalShortcutsWindow?
        try autoreleasepool {
            var controller: GlobalShortcutsWindow? = GlobalShortcutsWindow(
                defaults: defaults,
                onChanged: { changedCount += 1 },
                onRecordingChanged: { suspendedStates.append($0) },
                currentFailures: { [:] }
            )
            weakController = controller
            let panel = try XCTUnwrap(controller?.window)
            XCTAssertFalse(panel.hidesOnDeactivate)

            // Start recording -> suspends global hotkeys.
            controller?.startRecording(for: .quickInvoke)
            XCTAssertEqual(controller?.recordingAction, .quickInvoke)
            XCTAssertEqual(suspendedStates, [true])

            // Event addressed to a different window must NOT be swallowed or saved, and must cancel recording.
            let otherWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                                       styleMask: [.titled], backing: .buffered, defer: false)
            let otherEvent = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0,
                windowNumber: otherWindow.windowNumber, context: nil,
                characters: "v", charactersIgnoringModifiers: "v", isARepeat: false, keyCode: UInt16(kVK_ANSI_V)
            ))
            XCTAssertNotNil(controller?.handleRecordedKeyEvent(otherEvent))
            XCTAssertNil(controller?.recordingAction)
            XCTAssertEqual(suspendedStates, [true, false])
            XCTAssertEqual(GlobalHotkeyManager.combo(for: .quickInvoke, in: defaults), .quickInvoke)

            // Reserved system chord (⌘Q) addressed to the panel must be rejected without saving.
            controller?.startRecording(for: .quickInvoke)
            let reservedEvent = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0,
                windowNumber: panel.windowNumber, context: nil,
                characters: "q", charactersIgnoringModifiers: "q", isARepeat: false, keyCode: UInt16(kVK_ANSI_Q)
            ))
            XCTAssertNil(controller?.handleRecordedKeyEvent(reservedEvent))
            XCTAssertEqual(controller?.recordingAction, .quickInvoke)
            XCTAssertEqual(GlobalHotkeyManager.combo(for: .quickInvoke, in: defaults), .quickInvoke)

            // Losing key status immediately cancels recording and restores global hotkeys.
            controller?.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: panel))
            XCTAssertNil(controller?.recordingAction)
            XCTAssertEqual(suspendedStates, [true, false, true, false])
            XCTAssertEqual(changedCount, 0)

            // Valid custom shortcut (⌃⌥V) addressed to the panel is saved, ends recording, and notifies.
            controller?.startRecording(for: .quickInvoke)
            let validEvent = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [.control, .option], timestamp: 0,
                windowNumber: panel.windowNumber, context: nil,
                characters: "v", charactersIgnoringModifiers: "v", isARepeat: false, keyCode: UInt16(kVK_ANSI_V)
            ))
            XCTAssertNil(controller?.handleRecordedKeyEvent(validEvent))
            XCTAssertNil(controller?.recordingAction)
            XCTAssertEqual(changedCount, 1)
            XCTAssertEqual(GlobalHotkeyManager.combo(for: .quickInvoke, in: defaults),
                           HotkeyCombo(keyCode: UInt32(kVK_ANSI_V), modifiers: UInt32(controlKey | optionKey)))

            // Deinitializing while recording cleans up monitor and restores global hotkeys.
            controller?.startRecording(for: .pushToTalk)
            controller = nil
        }
        XCTAssertNil(weakController, "GlobalShortcutsWindow must not leak on deinit")
        XCTAssertEqual(suspendedStates, [true, false, true, false, true, false, true, false])
    }

    @MainActor
    func testEditInkEmptyCanvasDefaultsToDrawAndDisablesSelectUntilItemExists() throws {
        let controller = InkOverlayController(presentsPanels: false)
        defer { controller.shutdown() }

        // Entering Edit Ink with an empty canvas defaults to Draw and disables Select.
        XCTAssertTrue(controller.setMode(.editInk))
        XCTAssertEqual(controller.store.editTool, .freehand)
        controller.store.setEditTool(.select)
        XCTAssertEqual(controller.store.editTool, .freehand, "Select must stay unavailable while canvas is empty")

        func findButton(label: String) -> NSButton? {
            guard let root = controller.toolbarPanel?.contentView else { return nil }
            var stack: [NSView] = [root]
            while let view = stack.popLast() {
                if let btn = view as? NSButton, btn.accessibilityLabel() == label { return btn }
                stack.append(contentsOf: view.subviews)
            }
            return nil
        }

        let selectBtn = try XCTUnwrap(findButton(label: "Select"))
        let drawBtn = try XCTUnwrap(findButton(label: "Pen"))
        XCTAssertFalse(selectBtn.isEnabled)
        XCTAssertTrue(drawBtn.isEnabled)
        XCTAssertTrue(selectBtn.title.isEmpty, "Icon toolbar buttons should not show word labels")
        XCTAssertNotNil(selectBtn.image)

        // Adding an item enables Select; clearing reverts back to Draw and disables Select.
        let added = try XCTUnwrap(controller.store.addFreehand(
            points: [InkPoint(x: 40, y: 40), InkPoint(x: 120, y: 90)],
            displayID: 1,
            colorHex: "#F59E0B"
        ))
        XCTAssertTrue(selectBtn.isEnabled)
        controller.store.setEditTool(.select)
        XCTAssertEqual(controller.store.editTool, .select)

        XCTAssertTrue(controller.store.remove(id: added.id))
        XCTAssertEqual(controller.store.editTool, .freehand)
        XCTAssertFalse(selectBtn.isEnabled)
    }

    @MainActor
    func testVoiceOverlayPillTransitionsAndNeverLeaksScreenCapture() throws {
        let pill = VoiceOverlayPillController(presentsPanel: false)
        defer { pill.shutdown() }

        func findView<T: NSView>(id: String, as type: T.Type) -> T? {
            guard let root = pill.panel?.contentView else { return nil }
            var stack: [NSView] = [root]
            while let view = stack.popLast() {
                if let match = view as? T, view.accessibilityIdentifier() == id { return match }
                stack.append(contentsOf: view.subviews)
            }
            return nil
        }

        XCTAssertEqual(pill.state, .hidden)
        let precreatedID = try XCTUnwrap(pill.overlayWindowID)
        XCTAssertGreaterThan(precreatedID, 0)

        let overlay = InkOverlayController(presentsPanels: false)
        defer { overlay.shutdown() }
        overlay.additionalOverlayWindowIDs = { [weak pill] in pill?.overlayWindowID.map { [$0] } ?? [] }
        XCTAssertTrue(overlay.overlayWindowIDs.contains(precreatedID),
                      "Voice pill window ID must be included in InkOverlayController.overlayWindowIDs for capture exclusion")

        var replyModeClicks = 0
        pill.onReplyModeAction = { replyModeClicks += 1 }

        pill.update(.starting)
        let panel = try XCTUnwrap(pill.panel)
        XCTAssertEqual(panel.sharingType, .none)
        XCTAssertFalse(panel.canBecomeKey)

        let speakerBtn = try XCTUnwrap(findView(id: "voice-pill-speaker", as: NSButton.self))
        let pillLabel = try XCTUnwrap(findView(id: "voice-pill-label", as: NSTextField.self))
        XCTAssertTrue(speakerBtn.isHidden, "Speaker button must stay hidden while starting")

        // Open-mic + silent (unmuted and muted)
        pill.update(.ready(shortcutHint: "⌃⌥⇧T", micMode: "open_mic", replyMode: "silent", muted: false, talking: true))
        XCTAssertEqual(pill.state, .ready(shortcutHint: "⌃⌥⇧T", micMode: "open_mic", replyMode: "silent", muted: false, talking: true))
        XCTAssertFalse(speakerBtn.isHidden)
        XCTAssertEqual(pillLabel.stringValue, "Listening · Silent")
        XCTAssertEqual(speakerBtn.toolTip, "Silent mode — click to enable spoken replies")
        XCTAssertEqual(speakerBtn.accessibilityLabel(), "Enable Spoken Replies")
        XCTAssertEqual(speakerBtn.accessibilityValue() as? String, "Silent")
        XCTAssertEqual(speakerBtn.image?.accessibilityDescription, "Silent Mode")

        speakerBtn.performClick(nil)
        XCTAssertEqual(replyModeClicks, 1)

        pill.update(.ready(shortcutHint: "⌃⌥⇧T", micMode: "open_mic", replyMode: "silent", muted: true, talking: false))
        XCTAssertEqual(pillLabel.stringValue, "Muted · Silent")

        // Open-mic + spoken (unmuted and muted)
        pill.update(.ready(shortcutHint: "⌃⌥⇧T", micMode: "open_mic", replyMode: "spoken", muted: false, talking: true))
        XCTAssertEqual(pillLabel.stringValue, "Listening")
        XCTAssertEqual(speakerBtn.toolTip, "Spoken replies — click to switch to silent mode")
        XCTAssertEqual(speakerBtn.accessibilityLabel(), "Switch to Silent Mode")
        XCTAssertEqual(speakerBtn.accessibilityValue() as? String, "Spoken")
        XCTAssertEqual(speakerBtn.image?.accessibilityDescription, "Spoken Replies")

        speakerBtn.performClick(nil)
        XCTAssertEqual(replyModeClicks, 2)

        pill.update(.ready(shortcutHint: "⌃⌥⇧T", micMode: "open_mic", replyMode: "spoken", muted: true, talking: false))
        XCTAssertEqual(pillLabel.stringValue, "Muted")

        // Push-to-talk still renders hold/listening label and keeps speaker toggle visible
        pill.update(.ready(shortcutHint: "⌃⌥⇧T", micMode: "push_to_talk", replyMode: "silent", muted: false, talking: true))
        XCTAssertEqual(pill.state, .ready(shortcutHint: "⌃⌥⇧T", micMode: "push_to_talk", replyMode: "silent", muted: false, talking: true))
        XCTAssertEqual(pillLabel.stringValue, "Listening…")
        XCTAssertFalse(speakerBtn.isHidden)

        pill.update(.notice("Send or clear your draft first to start voice"))
        XCTAssertTrue(speakerBtn.isHidden, "Speaker button must hide on notice")
        pill.update(.hidden)
        XCTAssertEqual(pill.state, .hidden)
    }

    @MainActor
    func testCarbonHotkeyIgnoresAutorepeatPressWhileHeld() throws {
        let manager = InkGlobalHotkeyManager()
        defer { manager.unregisterAll() }
        var events: [String] = []
        manager.onTrigger = { events.append("down:\($0.rawValue)") }
        manager.onRelease = { events.append("up:\($0.rawValue)") }
        manager.onCancel = { events.append("cancel:\($0.rawValue)") }

        let combo = HotkeyCombo(keyCode: UInt32(kVK_F15), modifiers: UInt32(controlKey | optionKey | shiftKey))
        guard case .success = manager.register(id: InkHotkeyAction.pushToTalk.rawValue, combo: combo, handler: {}) else {
            throw XCTSkip("Carbon global hotkeys unavailable in this session")
        }
        let id = try XCTUnwrap(manager.numericID(for: InkHotkeyAction.pushToTalk.rawValue))

        XCTAssertEqual(try sendCarbonHotkey(id: id, kind: kEventHotKeyPressed), noErr)
        XCTAssertEqual(try sendCarbonHotkey(id: id, kind: kEventHotKeyPressed), noErr)
        XCTAssertEqual(try sendCarbonHotkey(id: id, kind: kEventHotKeyPressed), noErr)
        XCTAssertEqual(events, ["down:push-to-talk"], "Autorepeat presses while held must not re-fire onTrigger")

        XCTAssertEqual(try sendCarbonHotkey(id: id, kind: kEventHotKeyReleased), noErr)
        XCTAssertEqual(try sendCarbonHotkey(id: id, kind: kEventHotKeyPressed), noErr)
        XCTAssertEqual(events, ["down:push-to-talk", "up:push-to-talk", "down:push-to-talk"])
    }

    @MainActor
    func testVoiceShortcutPublicNamingUsesCleanAmplifierTerminology() throws {
        XCTAssertEqual(InkHotkeyAction.pushToTalk.displayTitle, "Voice")
        let suite = "ShortcutNamingTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let controller = GlobalShortcutsWindow(
            defaults: defaults,
            onChanged: {},
            onRecordingChanged: { _ in },
            currentFailures: { [:] }
        )
        let root = try XCTUnwrap(controller.window?.contentView)
        var texts: [String] = []
        var stack: [NSView] = [root]
        while let view = stack.popLast() {
            if let button = view as? NSButton { texts.append(button.title) }
            if let field = view as? NSTextField { texts.append(field.stringValue) }
            stack.append(contentsOf: view.subviews)
        }
        XCTAssertTrue(texts.contains("Enable Global Voice Shortcut"))
        XCTAssertTrue(texts.contains("Voice:"))
        XCTAssertFalse(texts.contains { $0.localizedCaseInsensitiveContains("Copilot") },
                       "Public shortcut UI must not display 'Copilot' terminology: \(texts)")
    }
    #endif
}

private final class StreamCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

#if os(macOS)
private final class InkHTTPConnections: @unchecked Sendable {
    private let lock = NSLock()
    private var connections: [NWConnection] = []
    func add(_ connection: NWConnection) { lock.withLock { connections.append(connection) } }
    func close() {
        let owned = lock.withLock { let owned = connections; connections = []; return owned }
        for connection in owned { connection.cancel() }
    }
}

/// A real loopback host for redirect-policy verification; its SSE stays open
/// until the test explicitly closes every owned connection.
private func makeApprovalRedirectListener(event: Data, targetPort: UInt16, posts: StreamCounter,
                                         connections: InkHTTPConnections) throws -> NWListener {
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
    let listener = try NWListener(using: parameters)
    listener.newConnectionHandler = { connection in
        connections.add(connection)
        connection.start(queue: DispatchQueue(label: "InkOverlayKitTests.approval-http"))
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
            let request = String(decoding: data ?? Data(), as: UTF8.self)
            if request.hasPrefix("GET /api/ink/events ") {
                let response = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: keep-alive\r\n\r\n"
                    + "data: \(String(decoding: event, as: UTF8.self))\n\n"
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in })
            } else {
                let response: String
                if request.hasPrefix("POST /api/ink/approval-respond ") {
                    posts.increment()
                    response = "HTTP/1.1 307 Temporary Redirect\r\n"
                        + "Location: http://127.0.0.1:\(targetPort)/must-not-arrive\r\n"
                        + "Content-Length: 0\r\nConnection: close\r\n\r\n"
                } else {
                    response = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                }
                connection.send(content: Data(response.utf8),
                                completion: .contentProcessed { _ in connection.cancel() })
            }
        }
    }
    return listener
}

private func makePTTHTTPListener(response: Data, received: StreamCounter) throws -> NWListener {
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
    let listener = try NWListener(using: parameters)
    listener.newConnectionHandler = { connection in
        connection.start(queue: DispatchQueue(label: "InkOverlayKitTests.ptt-http"))
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { _, _, _, _ in
            received.increment()
            connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
        }
    }
    return listener
}

private struct HostInkFixture {
    let url: URL
    let session: URLSession
    let headers = ["Authorization": "Bearer synthetic-test-token", "X-Amplifier-Client": "native-test-client"]
    var gets: [URLRequest] { HostInkProtocol.state.requests(url).filter { $0.httpMethod == "GET" } }
    var posts: [URLRequest] { HostInkProtocol.state.requests(url).filter { $0.httpMethod == "POST" } }
    var leaseAcks: [URLRequest] { posts.filter { $0.url?.path == "/api/ink/lease-ack" } }
    var approvalResponses: [URLRequest] { posts.filter { $0.url?.path == "/api/ink/approval-respond" } }
    func setApprovalResponse(status: Int, error: URLError.Code? = nil, hold: Bool = false) {
        HostInkProtocol.state.setApprovalResponse(url, status: status, error: error, hold: hold)
    }
    func completeApprovalResponse(status: Int) throws {
        try XCTUnwrap(HostInkProtocol.state.approvalResponse(url)).completeRegistration(status: status)
    }
    func onLeaseAck(_ observer: @escaping @Sendable () -> Void) {
        HostInkProtocol.state.setLeaseAckObserver(url, observer: observer)
    }
    var cancelledPaths: [String] { HostInkProtocol.state.cancelledPaths(url) }
    func send(_ event: InkEvent) throws {
        let data = try InkCodec.makeEncoder().encode(event)
        let stream = try XCTUnwrap(HostInkProtocol.state.stream(url))
        stream.send(Data("data: \(String(decoding: data, as: UTF8.self))\n\n".utf8))
    }
    func finishStream() { HostInkProtocol.state.stream(url)?.finish() }
    func setRegistration(status: Int, error: URLError.Code? = nil) {
        HostInkProtocol.state.setRegistration(url, status: status, error: error)
    }
    func completeRegistration(status: Int) throws {
        try XCTUnwrap(HostInkProtocol.state.registration(url)).completeRegistration(status: status)
    }
    func close() { session.invalidateAndCancel(); HostInkProtocol.state.remove(url) }
}

/// Holds an actual URLSession byte stream open so the complete bridge, not just a
/// direct event handler, is exercised. All protocol callbacks use one serial queue.
private final class HostInkProtocol: URLProtocol, @unchecked Sendable {
    final class State: @unchecked Sendable {
        struct Fixture {
            var streamStatus: Int
            var registrationStatus: Int
            var holdsRegistration: Bool
            var registrationError: URLError.Code?
            var requests: [URLRequest] = []
            var stream: HostInkProtocol?
            var registration: HostInkProtocol?
            var cancelledPaths: [String] = []
            var leaseAckObserver: (@Sendable () -> Void)?
            var approvalStatus = 200
            var approvalError: URLError.Code?
            var holdsApproval = false
            var approvalResponse: HostInkProtocol?
        }
        private let lock = NSLock()
        private var fixtures: [String: Fixture] = [:]
        func configure(_ url: URL, streamStatus: Int, registrationStatus: Int, holdsRegistration: Bool) {
            lock.withLock { fixtures[url.host!] = Fixture(streamStatus: streamStatus,
                registrationStatus: registrationStatus, holdsRegistration: holdsRegistration) }
        }
        func setLeaseAckObserver(_ url: URL, observer: @escaping @Sendable () -> Void) {
            lock.withLock { fixtures[url.host!]?.leaseAckObserver = observer }
        }
        func leaseAckObserver(_ url: URL) -> (@Sendable () -> Void)? {
            lock.withLock { fixtures[url.host!]?.leaseAckObserver }
        }
        func setRegistration(_ url: URL, status: Int, error: URLError.Code?) {
            lock.withLock {
                fixtures[url.host!]?.registrationStatus = status
                fixtures[url.host!]?.registrationError = error
                fixtures[url.host!]?.holdsRegistration = false
            }
        }
        func setApprovalResponse(_ url: URL, status: Int, error: URLError.Code?, hold: Bool) {
            lock.withLock {
                fixtures[url.host!]?.approvalStatus = status
                fixtures[url.host!]?.approvalError = error
                fixtures[url.host!]?.holdsApproval = hold
            }
        }
        func approvalResponse(_ url: URL) -> HostInkProtocol? {
            lock.withLock { fixtures[url.host!]?.approvalResponse }
        }
        func record(_ request: URLRequest, stream: HostInkProtocol) -> (status: Int, hold: Bool, error: URLError.Code?) {
            var recorded = request
            if recorded.httpBody == nil, let input = recorded.httpBodyStream {
                input.open()
                defer { input.close() }
                var data = Data()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while input.hasBytesAvailable {
                    let count = input.read(&buffer, maxLength: buffer.count)
                    if count <= 0 { break }
                    data.append(contentsOf: buffer.prefix(count))
                }
                recorded.httpBody = data
            }
            return lock.withLock {
                let key = request.url!.host!
                guard var fixture = fixtures[key] else { return (404, false, nil) }
                fixture.requests.append(recorded)
                if request.url?.path == "/api/ink/approval-respond" {
                    fixture.approvalResponse = stream
                    fixtures[key] = fixture
                    return (fixture.approvalStatus, fixture.holdsApproval, fixture.approvalError)
                }
                let isStream = request.httpMethod != "POST"
                if isStream { fixture.stream = stream }
                else { fixture.registration = stream }
                fixtures[key] = fixture
                return (isStream ? fixture.streamStatus : fixture.registrationStatus,
                        isStream ? fixture.streamStatus == 200 : fixture.holdsRegistration,
                        isStream ? nil : fixture.registrationError)
            }
        }
        func requests(_ url: URL) -> [URLRequest] { lock.withLock { fixtures[url.host!]?.requests ?? [] } }
        func stream(_ url: URL) -> HostInkProtocol? { lock.withLock { fixtures[url.host!]?.stream } }
        func registration(_ url: URL) -> HostInkProtocol? { lock.withLock { fixtures[url.host!]?.registration } }
        func cancelledPaths(_ url: URL) -> [String] { lock.withLock { fixtures[url.host!]?.cancelledPaths ?? [] } }
        func cancelled(_ request: URLRequest) {
            lock.withLock { fixtures[request.url!.host!]?.cancelledPaths.append(request.url!.path) }
        }
        func remove(_ url: URL) { _ = lock.withLock { fixtures.removeValue(forKey: url.host!) } }
    }
    static let state = State()
    private let queue = DispatchQueue(label: "InkOverlayKitTests.host-ink")
    private var stopped = false
    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host?.hasSuffix(".example.invalid") == true
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        queue.async {
            guard !self.stopped else { return }
            let result = Self.state.record(self.request, stream: self)
            if self.request.url?.path == "/api/ink/lease-ack" {
                Self.state.leaseAckObserver(self.request.url!)?()
            }
            if self.request.httpMethod == "POST", result.hold { return }
            if let error = result.error {
                self.client?.urlProtocol(self, didFailWithError: URLError(error))
                return
            }
            let response = HTTPURLResponse(url: self.request.url!, statusCode: result.status, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": self.request.httpMethod == "POST" ? "application/json" : "text/event-stream"])!
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !result.hold { self.client?.urlProtocolDidFinishLoading(self) }
        }
    }
    func send(_ data: Data) {
        queue.async {
            guard !self.stopped else { return }
            self.client?.urlProtocol(self, didLoad: data)
        }
    }
    func completeRegistration(status: Int) {
        queue.async {
            guard !self.stopped else { return }
            let response = HTTPURLResponse(url: self.request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "application/json"])!
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocolDidFinishLoading(self)
        }
    }
    func finish() {
        queue.async {
            guard !self.stopped else { return }
            self.client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {
        queue.async {
            self.stopped = true
            Self.state.cancelled(self.request)
        }
    }
}
#endif

/// In-memory HTTP fixtures: no local server, TCC prompt, user host or network use.
private final class SyntheticStreamProtocol: URLProtocol, @unchecked Sendable {
    final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [URL: [URLRequest]] = [:]
        private var observedTimes: [URL: [TimeInterval]] = [:]
        func record(_ request: URLRequest) -> Int {
            lock.withLock {
                seen[request.url!, default: []].append(request)
                observedTimes[request.url!, default: []].append(ProcessInfo.processInfo.systemUptime)
                return seen[request.url!]!.count
            }
        }
        func requests(for url: URL) -> [URLRequest] { lock.withLock { seen[url] ?? [] } }
        func times(for url: URL) -> [TimeInterval] { lock.withLock { observedTimes[url] ?? [] } }
    }
    static let state = State()
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "example.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let attempt = Self.state.record(request)
        let route = request.url!.pathComponents[1]
        let status = route == "empty" ? 200 : (route == "cursor" ? (attempt == 1 ? 200 : 204) : Int(route)!)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "text/event-stream"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if status == 200 && route == "cursor" {
            client?.urlProtocol(self, didLoad: Data("id: one\ndata: complete\n\nid: two\ndata: incomplete".utf8))
        }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
