import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

public struct InkPoint: Codable, Equatable, Hashable, Sendable {
    public var x: Double
    public var y: Double

    public var isValid: Bool {
        x.isFinite && y.isFinite && abs(x) <= 32_768 && abs(y) <= 32_768
    }

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    public func offsetBy(dx: Double, dy: Double) -> InkPoint {
        InkPoint(x: x + dx, y: y + dy)
    }

    #if canImport(CoreGraphics)
    public init(_ point: CGPoint) {
        self.x = Double(point.x)
        self.y = Double(point.y)
    }

    public var cgPoint: CGPoint { CGPoint(x: x, y: y) }
    #endif
}

public struct InkRect: Codable, Equatable, Hashable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var minX: Double { x }
    public var minY: Double { y }
    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
    public var midX: Double { x + width / 2.0 }
    public var midY: Double { y + height / 2.0 }

    public var isValid: Bool {
        InkPoint(x: x, y: y).isValid && width.isFinite && height.isFinite
            && width >= 0 && height >= 0 && width <= 32_768 && height <= 32_768
    }

    public func contains(_ point: InkPoint) -> Bool {
        point.x >= minX && point.x <= maxX && point.y >= minY && point.y <= maxY
    }

    public func offsetBy(dx: Double, dy: Double) -> InkRect {
        InkRect(x: x + dx, y: y + dy, width: width, height: height)
    }

    public func insetBy(dx: Double, dy: Double) -> InkRect {
        InkRect(x: x + dx, y: y + dy, width: max(0, width - 2 * dx), height: max(0, height - 2 * dy))
    }

    public func union(_ other: InkRect) -> InkRect {
        let nx = min(minX, other.minX)
        let ny = min(minY, other.minY)
        let mx = max(maxX, other.maxX)
        let my = max(maxY, other.maxY)
        return InkRect(x: nx, y: ny, width: mx - nx, height: my - ny)
    }

    #if canImport(CoreGraphics)
    public init(_ rect: CGRect) {
        self.x = Double(rect.origin.x)
        self.y = Double(rect.origin.y)
        self.width = Double(rect.size.width)
        self.height = Double(rect.size.height)
    }

    public var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
    #endif
}

public struct InkDiagramNode: Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var label: String
    /// Frame relative to the diagram item's origin (`bounds.x`, `bounds.y`).
    public var frame: InkRect
    public var colorHex: String?

    public init(id: String, label: String, frame: InkRect, colorHex: String? = nil) {
        self.id = id
        self.label = label
        self.frame = frame
        self.colorHex = colorHex
    }
}

public struct InkDiagramEdge: Codable, Equatable, Hashable, Sendable {
    public var fromNodeID: String
    public var toNodeID: String
    public var label: String?

    public init(fromNodeID: String, toNodeID: String, label: String? = nil) {
        self.fromNodeID = fromNodeID
        self.toNodeID = toNodeID
        self.label = label
    }
}

public enum InkKind: Codable, Equatable, Hashable, Sendable {
    case callout(text: String)
    case box(label: String?)
    case arrow(from: InkPoint, to: InkPoint, label: String?)
    case freehand(points: [InkPoint])
    case marker(points: [InkPoint], opacity: Double? = nil)
    case diagram(title: String?, nodes: [InkDiagramNode], edges: [InkDiagramEdge])

    private enum CodingKeys: String, CodingKey {
        case type, text, label, from, to, points, opacity, title, nodes, edges
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "callout":
            self = .callout(text: try container.decode(String.self, forKey: .text))
        case "box":
            self = .box(label: try container.decodeIfPresent(String.self, forKey: .label))
        case "arrow":
            self = .arrow(
                from: try container.decode(InkPoint.self, forKey: .from),
                to: try container.decode(InkPoint.self, forKey: .to),
                label: try container.decodeIfPresent(String.self, forKey: .label)
            )
        case "freehand":
            self = .freehand(points: try container.decode([InkPoint].self, forKey: .points))
        case "marker":
            self = .marker(points: try container.decode([InkPoint].self, forKey: .points),
                           opacity: try container.decodeIfPresent(Double.self, forKey: .opacity))
        case "diagram":
            self = .diagram(
                title: try container.decodeIfPresent(String.self, forKey: .title),
                nodes: try container.decode([InkDiagramNode].self, forKey: .nodes),
                edges: try container.decode([InkDiagramEdge].self, forKey: .edges)
            )
        default:
            throw DecodingError.dataCorruptedError(forKey: .type, in: container, debugDescription: "Unknown InkKind type: \(type)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .callout(let text):
            try container.encode("callout", forKey: .type)
            try container.encode(text, forKey: .text)
        case .box(let label):
            try container.encode("box", forKey: .type)
            try container.encodeIfPresent(label, forKey: .label)
        case .arrow(let from, let to, let label):
            try container.encode("arrow", forKey: .type)
            try container.encode(from, forKey: .from)
            try container.encode(to, forKey: .to)
            try container.encodeIfPresent(label, forKey: .label)
        case .freehand(let points):
            try container.encode("freehand", forKey: .type)
            try container.encode(points, forKey: .points)
        case .marker(let points, let opacity):
            try container.encode("marker", forKey: .type)
            try container.encode(points, forKey: .points)
            try container.encodeIfPresent(opacity, forKey: .opacity)
        case .diagram(let title, let nodes, let edges):
            try container.encode("diagram", forKey: .type)
            try container.encodeIfPresent(title, forKey: .title)
            try container.encode(nodes, forKey: .nodes)
            try container.encode(edges, forKey: .edges)
        }
    }
}

public enum InkAnchor: Codable, Equatable, Hashable, Sendable {
    case display(displayID: UInt32)
    case window(windowID: Int, pid: Int32, originBounds: InkRect, spaceVisible: Bool)

    private enum CodingKeys: String, CodingKey {
        case type, displayID, windowID, pid, originBounds, spaceVisible
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "display":
            self = .display(displayID: try container.decode(UInt32.self, forKey: .displayID))
        case "window":
            self = .window(
                windowID: try container.decode(Int.self, forKey: .windowID),
                pid: try container.decode(Int32.self, forKey: .pid),
                originBounds: try container.decode(InkRect.self, forKey: .originBounds),
                spaceVisible: try container.decodeIfPresent(Bool.self, forKey: .spaceVisible) ?? true
            )
        default:
            throw DecodingError.dataCorruptedError(forKey: .type, in: container, debugDescription: "Unknown InkAnchor type: \(type)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .display(let displayID):
            try container.encode("display", forKey: .type)
            try container.encode(displayID, forKey: .displayID)
        case .window(let windowID, let pid, let originBounds, let spaceVisible):
            try container.encode("window", forKey: .type)
            try container.encode(windowID, forKey: .windowID)
            try container.encode(pid, forKey: .pid)
            try container.encode(originBounds, forKey: .originBounds)
            try container.encode(spaceVisible, forKey: .spaceVisible)
        }
    }
}

public enum InkAnchorStatus: String, Codable, Equatable, Hashable, Sendable {
    case active
    case stale
}

public struct ObservedWindowGeometry: Codable, Equatable, Hashable, Sendable {
    public var windowID: Int
    public var pid: Int32
    public var bounds: InkRect
    public var spaceVisible: Bool
    public var contentScrollChanged: Bool

    public init(
        windowID: Int,
        pid: Int32,
        bounds: InkRect,
        spaceVisible: Bool = true,
        contentScrollChanged: Bool = false
    ) {
        self.windowID = windowID
        self.pid = pid
        self.bounds = bounds
        self.spaceVisible = spaceVisible
        self.contentScrollChanged = contentScrollChanged
    }
}

public struct InkItem: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var kind: InkKind
    public var bounds: InkRect
    public var colorHex: String
    public var strokeWidth: Double
    public var anchor: InkAnchor
    public var anchorStatus: InkAnchorStatus
    public var createdAt: Date
    public var updatedAt: Date
    public var ephemeral: Bool
    /// Split fragments already contain rendered geometry; do not smooth them again.
    /// Absent on existing/native-host items, preserving their midpoint curves.
    public var strokeIsPolyline: Bool?

    public var isStale: Bool { anchorStatus == .stale }

    /// Validate every drawable coordinate, not only the outer bounding box.
    public var isValid: Bool {
        guard bounds.isValid, strokeWidth.isFinite, strokeWidth > 0, strokeWidth <= 256 else { return false }
        if case .window(_, _, let origin, _) = anchor, !origin.isValid { return false }
        switch kind {
        case .arrow(let from, let to, _): return from.isValid && to.isValid
        case .freehand(let points): return points.allSatisfy(\.isValid)
        case .marker(let points, let opacity):
            return points.allSatisfy(\.isValid) && (opacity.map { $0.isFinite && $0 > 0 && $0 <= 1 } ?? true)
        case .diagram(_, let nodes, _): return nodes.allSatisfy { $0.frame.isValid }
        case .box, .callout: return true
        }
    }

    public init(
        id: String,
        kind: InkKind,
        bounds: InkRect,
        colorHex: String = "#38BDF8",
        strokeWidth: Double = 2.5,
        anchor: InkAnchor = .display(displayID: 0),
        anchorStatus: InkAnchorStatus = .active,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        ephemeral: Bool = false,
        strokeIsPolyline: Bool? = nil
    ) {
        self.id = id
        self.kind = kind
        self.bounds = bounds
        self.colorHex = colorHex
        self.strokeWidth = strokeWidth
        self.anchor = anchor
        self.anchorStatus = anchorStatus
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.ephemeral = ephemeral
        self.strokeIsPolyline = strokeIsPolyline
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, bounds, colorHex, strokeWidth, anchor, anchorStatus, createdAt, updatedAt, ephemeral, strokeIsPolyline
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decode(InkKind.self, forKey: .kind)
        bounds = try c.decode(InkRect.self, forKey: .bounds)
        colorHex = try c.decodeIfPresent(String.self, forKey: .colorHex) ?? "#38BDF8"
        strokeWidth = try c.decodeIfPresent(Double.self, forKey: .strokeWidth) ?? 2.5
        anchor = try c.decodeIfPresent(InkAnchor.self, forKey: .anchor) ?? .display(displayID: 0)
        anchorStatus = try c.decodeIfPresent(InkAnchorStatus.self, forKey: .anchorStatus) ?? .active
        let now = Date()
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? now
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? createdAt
        ephemeral = try c.decodeIfPresent(Bool.self, forKey: .ephemeral) ?? false
        strokeIsPolyline = try c.decodeIfPresent(Bool.self, forKey: .strokeIsPolyline)
    }

    mutating func translate(dx: Double, dy: Double) {
        bounds = bounds.offsetBy(dx: dx, dy: dy)
        switch kind {
        case .arrow(let from, let to, let label):
            kind = .arrow(from: from.offsetBy(dx: dx, dy: dy), to: to.offsetBy(dx: dx, dy: dy), label: label)
        case .freehand(let points):
            kind = .freehand(points: points.map { $0.offsetBy(dx: dx, dy: dy) })
        case .marker(let points, let opacity):
            kind = .marker(points: points.map { $0.offsetBy(dx: dx, dy: dy) }, opacity: opacity)
        case .callout, .box, .diagram:
            break
        }
    }

    mutating func rescale(to target: InkRect) {
        let clamped = InkRect(
            x: target.x,
            y: target.y,
            width: max(24.0, target.width),
            height: max(24.0, target.height)
        )
        let old = bounds
        let sx = old.width > 0.001 ? clamped.width / old.width : 1.0
        let sy = old.height > 0.001 ? clamped.height / old.height : 1.0

        func mapPoint(_ p: InkPoint) -> InkPoint {
            InkPoint(
                x: clamped.x + (p.x - old.x) * sx,
                y: clamped.y + (p.y - old.y) * sy
            )
        }

        switch kind {
        case .arrow(let from, let to, let label):
            kind = .arrow(from: mapPoint(from), to: mapPoint(to), label: label)
        case .freehand(let points):
            kind = .freehand(points: points.map(mapPoint))
        case .marker(let points, let opacity):
            kind = .marker(points: points.map(mapPoint), opacity: opacity)
        case .diagram(let title, let nodes, let edges):
            let scaledNodes = nodes.map { node in
                InkDiagramNode(
                    id: node.id,
                    label: node.label,
                    frame: InkRect(
                        x: node.frame.x * sx,
                        y: node.frame.y * sy,
                        width: max(24.0, node.frame.width * sx),
                        height: max(20.0, node.frame.height * sy)
                    ),
                    colorHex: node.colorHex
                )
            }
            kind = .diagram(title: title, nodes: scaledNodes, edges: edges)
        case .callout, .box:
            break
        }
        bounds = clamped
    }
}

public struct TransientStatus: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var text: String
    /// One of "info", "working", "attention", "error".
    public var level: String
    public var expiresAt: Date?

    public init(id: String, text: String, level: String = "info", expiresAt: Date? = nil) {
        self.id = id
        self.text = text
        self.level = level
        self.expiresAt = expiresAt
    }

    public func isExpired(at now: Date) -> Bool {
        guard let expiresAt else { return false }
        return now >= expiresAt
    }
}

public enum InkControlMode: String, Codable, Equatable, Hashable, Sendable {
    case clickThrough
    case editInk
}

public enum InkEditTool: String, Codable, Equatable, Hashable, Sendable {
    case select
    case freehand
    case marker
    case eraser
}

public struct InkCopyPayload: Codable, Equatable, Sendable {
    public var itemID: String?
    public var summaryText: String
    public var json: String

    public init(itemID: String?, summaryText: String, json: String) {
        self.itemID = itemID
        self.summaryText = summaryText
        self.json = json
    }
}

/// A host-owned decision request. Presentation does not itself grant permission.
public struct InkApprovalPrompt: Codable, Equatable, Sendable {
    public var sessionId: String
    public var id: String
    public var title: String
    public var prompt: String
    public var tool: String?
    public var options: [String]
    public var requestHash: String?
    public var approvalScope: String?

    public init(sessionId: String, id: String, title: String, prompt: String,
                tool: String? = nil, options: [String], requestHash: String? = nil,
                approvalScope: String? = nil) {
        self.sessionId = sessionId
        self.id = id
        self.title = title
        self.prompt = prompt
        self.tool = tool
        self.options = options
        self.requestHash = requestHash
        self.approvalScope = approvalScope
    }

    public var isValid: Bool {
        [sessionId, id, title].allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            && !options.isEmpty
    }
}

public enum InkEvent: Codable, Equatable, Sendable {
    case upsert(InkItem)
    case remove(id: String)
    case clear
    case status(TransientStatus?)
    case mode(InkControlMode)
    case lease(active: Bool, generation: Int? = nil)
    case approval(InkApprovalPrompt?)

    public var eventType: String {
        switch self {
        case .upsert: return "ink.upsert"
        case .remove: return "ink.remove"
        case .clear: return "ink.clear"
        case .status: return "ink.status"
        case .mode: return "ink.mode"
        case .lease: return "ink.lease"
        case .approval: return "ink.approval"
        }
    }

    private enum CodingKeys: String, CodingKey {
        case type, item, id, status, mode, active, generation, approval
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "ink.upsert":
            self = .upsert(try c.decode(InkItem.self, forKey: .item))
        case "ink.remove":
            self = .remove(id: try c.decode(String.self, forKey: .id))
        case "ink.clear":
            self = .clear
        case "ink.status":
            self = .status(try c.decodeIfPresent(TransientStatus.self, forKey: .status))
        case "ink.mode":
            self = .mode(try c.decode(InkControlMode.self, forKey: .mode))
        case "ink.lease":
            self = .lease(active: try c.decode(Bool.self, forKey: .active),
                          generation: try c.decodeIfPresent(Int.self, forKey: .generation))
        case "ink.approval":
            // A malformed replacement must retire the old actionable request,
            // not leave its buttons live because this frame was skipped.
            self = .approval(try? c.decode(InkApprovalPrompt.self, forKey: .approval))
        default:
            throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "Unknown InkEvent type: \(type)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(eventType, forKey: .type)
        switch self {
        case .upsert(let item):
            try c.encode(item, forKey: .item)
        case .remove(let id):
            try c.encode(id, forKey: .id)
        case .clear:
            break
        case .status(let status):
            if let status {
                try c.encode(status, forKey: .status)
            } else {
                try c.encodeNil(forKey: .status)
            }
        case .mode(let mode):
            try c.encode(mode, forKey: .mode)
        case .lease(let active, let generation):
            try c.encode(active, forKey: .active)
            try c.encodeIfPresent(generation, forKey: .generation)
        case .approval(let approval):
            if let approval { try c.encode(approval, forKey: .approval) }
            else { try c.encodeNil(forKey: .approval) }
        }
    }
}

public enum InkCodec {
    public static func makeEncoder(prettyPrinted: Bool = false) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if prettyPrinted {
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        } else {
            encoder.outputFormatting = [.sortedKeys]
        }
        return encoder
    }

    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let text = try container.decode(String.self)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: text) { return date }
            formatter.formatOptions = [.withInternetDateTime]
            if let date = formatter.date(from: text) { return date }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid ISO-8601 date")
        }
        return decoder
    }
}

/// Pure, testable state owner for persistent ink annotations, transient status pills,
/// window-anchor reconciliation, interactive editing, and control-lease enforcement.
@MainActor
public final class InkStore {
    public private(set) var items: [InkItem] = []
    public private(set) var transientStatus: TransientStatus?
    public private(set) var mode: InkControlMode = .clickThrough
    public private(set) var editTool: InkEditTool = .select
    public private(set) var selectedItemID: String?
    public private(set) var controlLeaseActive: Bool = false
    public var onChange: (() -> Void)?
    public static let colorPalette = ["#38BDF8", "#FACC15", "#EF4444", "#22C55E", "#FFFFFF"]
    public var penColorHex = "#F59E0B" {
        didSet { if oldValue != penColorHex { onChange?() } }
    }
    public var markerColorHex = "#FACC15" {
        didSet { if oldValue != markerColorHex { onChange?() } }
    }
    public var activeColorHex: String { editTool == .marker ? markerColorHex : penColorHex }

    public func setActiveColorHex(_ color: String) {
        if editTool == .marker { markerColorHex = color } else { penColorHex = color }
    }

    public init() {}

    public func item(id: String) -> InkItem? {
        items.first { $0.id == id }
    }

    /// Inserts or replaces an ink item. Persistent answer ink (`ephemeral == false`)
    /// never auto-expires across turns and remains until updated, erased, or cleared.
    @discardableResult
    public func upsert(_ item: InkItem) -> Bool {
        guard item.isValid else { return false }
        if let idx = items.firstIndex(where: { $0.id == item.id }) {
            items[idx] = item
        } else {
            items.append(item)
        }
        onChange?()
        return true
    }

    @discardableResult
    public func remove(id: String) -> Bool {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return false }
        items.remove(at: idx)
        if selectedItemID == id { selectedItemID = nil }
        if mode == .editInk && items.isEmpty && editTool == .select { editTool = .freehand }
        onChange?()
        return true
    }

    public func clearAll() {
        guard !items.isEmpty || selectedItemID != nil else { return }
        items.removeAll()
        selectedItemID = nil
        if mode == .editInk && editTool == .select { editTool = .freehand }
        onChange?()
    }

    /// Removes only explicitly ephemeral items, leaving persistent answer ink untouched.
    public func clearEphemeral() {
        let before = items.count
        items.removeAll { $0.ephemeral }
        if let selectedItemID, !items.contains(where: { $0.id == selectedItemID }) {
            self.selectedItemID = nil
        }
        if mode == .editInk && items.isEmpty && editTool == .select { editTool = .freehand }
        if items.count != before { onChange?() }
    }

    public func setStatus(_ status: TransientStatus?) {
        guard transientStatus != status else { return }
        transientStatus = status
        onChange?()
    }

    /// Expires only `transientStatus`; never removes or modifies persistent ink items.
    @discardableResult
    public func pruneExpiredStatus(now: Date = Date()) -> Bool {
        guard let transientStatus, transientStatus.isExpired(at: now) else { return false }
        self.transientStatus = nil
        onChange?()
        return true
    }

    /// Switches overlay interaction mode. Refuses entering `.editInk` while a control lease is active.
    @discardableResult
    public func setMode(_ newMode: InkControlMode) -> Bool {
        if controlLeaseActive && newMode == .editInk {
            if mode != .clickThrough {
                mode = .clickThrough
                selectedItemID = nil
                editTool = .select
                onChange?()
            }
            return false
        }
        guard mode != newMode else { return true }
        mode = newMode
        if newMode == .clickThrough {
            selectedItemID = nil
            editTool = .select
        } else {
            editTool = items.isEmpty ? .freehand : .select
        }
        onChange?()
        return true
    }

    public func setEditTool(_ tool: InkEditTool) {
        let resolved: InkEditTool = (tool == .select && mode == .editInk && items.isEmpty) ? .freehand : tool
        guard editTool != resolved else { return }
        editTool = resolved
        onChange?()
    }

    /// Host-owned API. Wire events cannot acquire or release the host's control lease.
    /// Whenever active, forces `.clickThrough` and blocks `.editInk` until released.
    public func setControlLeaseActive(_ active: Bool) {
        var changed = (controlLeaseActive != active)
        controlLeaseActive = active
        if active && (mode != .clickThrough || selectedItemID != nil || editTool != .select) {
            mode = .clickThrough
            selectedItemID = nil
            editTool = .select
            changed = true
        }
        if changed { onChange?() }
    }

    public func select(id: String?) {
        let resolved = id.flatMap { candidate in items.contains(where: { $0.id == candidate }) ? candidate : nil }
        guard selectedItemID != resolved else { return }
        selectedItemID = resolved
        onChange?()
    }

    @discardableResult
    public func move(id: String, dx: Double, dy: Double, now: Date = Date()) -> Bool {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return false }
        guard dx.isFinite, dy.isFinite else { return false }
        guard dx != 0 || dy != 0 else { return true }
        var moved = items[idx]
        moved.translate(dx: dx, dy: dy)
        guard moved.isValid else { return false }
        moved.updatedAt = now
        items[idx] = moved
        onChange?()
        return true
    }

    @discardableResult
    public func resize(id: String, to newBounds: InkRect, now: Date = Date()) -> Bool {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return false }
        guard newBounds.isValid else { return false }
        var resized = items[idx]
        resized.rescale(to: newBounds)
        guard resized.isValid else { return false }
        resized.updatedAt = now
        items[idx] = resized
        onChange?()
        return true
    }

    @discardableResult
    public func addFreehand(
        id: String = UUID().uuidString,
        points: [InkPoint],
        displayID: UInt32,
        colorHex: String = "#F59E0B",
        strokeWidth: Double = 3.0,
        now: Date = Date()
    ) -> InkItem? {
        guard let first = points.first else { return nil }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for p in points.dropFirst() {
            minX = min(minX, p.x); maxX = max(maxX, p.x)
            minY = min(minY, p.y); maxY = max(maxY, p.y)
        }
        let pad = max(8.0, strokeWidth * 2.0)
        let bounds = InkRect(
            x: minX - pad,
            y: minY - pad,
            width: max(24.0, (maxX - minX) + pad * 2.0),
            height: max(24.0, (maxY - minY) + pad * 2.0)
        )
        let item = InkItem(
            id: id,
            kind: .freehand(points: points),
            bounds: bounds,
            colorHex: colorHex,
            strokeWidth: strokeWidth,
            anchor: .display(displayID: displayID),
            anchorStatus: .active,
            createdAt: now,
            updatedAt: now,
            ephemeral: false
        )
        return upsert(item) ? item : nil
    }

    @discardableResult
    public func addMarker(
        id: String = UUID().uuidString, points: [InkPoint], displayID: UInt32,
        colorHex: String = "#FACC15", strokeWidth: Double = 18.0,
        opacity: Double? = 0.42, now: Date = Date()
    ) -> InkItem? {
        guard let bounds = Self.strokeBounds(points, pad: max(8, strokeWidth * 0.75)) else { return nil }
        let item = InkItem(id: id, kind: .marker(points: points, opacity: opacity), bounds: bounds,
                           colorHex: colorHex, strokeWidth: strokeWidth, anchor: .display(displayID: displayID),
                           createdAt: now, updatedAt: now)
        return upsert(item) ? item : nil
    }

    private static func strokeBounds(_ points: [InkPoint], pad: Double) -> InkRect? {
        guard let first = points.first, points.allSatisfy(\.isValid) else { return nil }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for p in points.dropFirst() {
            minX = min(minX, p.x); maxX = max(maxX, p.x)
            minY = min(minY, p.y); maxY = max(maxY, p.y)
        }
        return InkRect(x: minX - pad, y: minY - pad,
                       width: maxX - minX + 2 * pad, height: maxY - minY + 2 * pad)
    }

    /// Samples the midpoint cubic strokes used by both the canvas and the eraser.
    /// Keeps curved segments within six points for ordinary strokes while capping
    /// per-segment samples at 128 (even, so t = 0.5 is always sampled) to bound
    /// worst-case memory and CPU on extreme wire coordinates.
    public static func flattenedCurvePoints(_ points: [InkPoint]) -> [InkPoint] {
        guard points.count >= 3, points.allSatisfy(\.isValid) else { return points }
        var result = [points[0]]
        for i in 1..<(points.count - 1) {
            let start = result[result.count - 1], control = points[i]
            let end = InkPoint(x: (control.x + points[i + 1].x) / 2,
                               y: (control.y + points[i + 1].y) / 2)
            let reach = max(hypot(control.x - start.x, control.y - start.y),
                            hypot(end.x - control.x, end.y - control.y))
            // Always include t = 0.5, even for a sparse sharp bend; cap at 128 steps per segment.
            let steps = min(128, max(2, Int(ceil(3 * reach / 6 / 2)) * 2))
            for step in 1...steps {
                let t = Double(step) / Double(steps), u = 1 - t
                result.append(InkPoint(x: u * u * u * start.x + 3 * u * t * control.x + t * t * t * end.x,
                                       y: u * u * u * start.y + 3 * u * t * control.y + t * t * t * end.y))
            }
        }
        if let last = points.last, result.last != last { result.append(last) }
        return result
    }

    /// Clips the rendered stroke against a circle, retaining outside intervals in order.
    /// Intersections are calculated even when both segment vertices are outside.
    public static func splitStrokePoints(
        _ points: [InkPoint], erasingAt center: InkPoint, radius: Double, isPolyline: Bool = false
    ) -> [[InkPoint]] {
        guard !points.isEmpty else { return [] }
        guard center.isValid, radius.isFinite, radius > 0, points.allSatisfy(\.isValid) else { return [points] }
        let original = points
        let points = isPolyline ? points : flattenedCurvePoints(points)
        // Analytic intersections can round a few ulps inside the ring. Treat
        // boundary points as outside so repeated erasing is an exact no-op.
        func outside(_ p: InkPoint) -> Bool { hypot(p.x - center.x, p.y - center.y) >= radius - 1e-9 }
        if points.count == 1 { return outside(points[0]) ? [points] : [] }
        var pieces: [[InkPoint]] = [], current: [InkPoint] = []
        var removed = points.contains { !outside($0) }
        func flush() {
            if !current.isEmpty { pieces.append(current); current = [] }
        }
        for (a, b) in zip(points, points.dropFirst()) {
            let dx = b.x - a.x, dy = b.y - a.y
            let aa = dx * dx + dy * dy
            if aa < 1e-18 {
                if !outside(a) { flush() }
                continue
            }
            let ox = a.x - center.x, oy = a.y - center.y
            let bb = 2 * (ox * dx + oy * dy)
            let cc = ox * ox + oy * oy - radius * radius
            let discriminant = bb * bb - 4 * aa * cc
            var cuts = [0.0, 1.0]
            if discriminant > 0 {
                let root = sqrt(discriminant)
                for t in [(-bb - root) / (2 * aa), (-bb + root) / (2 * aa)] where t > 0 && t < 1 {
                    cuts.append(t)
                }
            }
            cuts.sort()
            func point(_ t: Double) -> InkPoint {
                if t == 0 { return a }
                if t == 1 { return b }
                return InkPoint(x: a.x + t * dx, y: a.y + t * dy)
            }
            for (lo, hi) in zip(cuts, cuts.dropFirst()) {
                if outside(point((lo + hi) / 2)) {
                    let start = point(lo), end = point(hi)
                    if current.last != start { current.append(start) }
                    if current.last != end { current.append(end) }
                } else { removed = true; flush() }
            }
        }
        flush()
        return removed ? pieces : [original]
    }

    /// `point` is display-local when a frame is supplied; window ink is stored globally.
    /// The canvas supplies `isPrimaryDisplay` to resolve legacy display-0 anchors.
    @discardableResult
    public func erase(
        at point: InkPoint, radius: Double = 14, displayID: UInt32? = nil,
        displayGlobalFrame: InkRect? = nil, isPrimaryDisplay: Bool = false, now: Date = Date()
    ) -> Bool {
        guard point.isValid, radius.isFinite, radius > 0 else { return false }
        var changed = false
        for idx in items.indices.reversed() {
            let item = items[idx]
            var center = point
            switch item.anchor {
            case .display(let id):
                if let displayID, id != displayID && !(id == 0 && isPrimaryDisplay) { continue }
            case .window:
                if let frame = displayGlobalFrame {
                    center = point.offsetBy(dx: frame.x, dy: frame.y)
                    guard frame.maxX >= item.bounds.minX, frame.minX <= item.bounds.maxX,
                          frame.maxY >= item.bounds.minY, frame.minY <= item.bounds.maxY else { continue }
                }
            }
            switch item.kind {
            case .freehand(let points), .marker(let points, _):
                // Keep the crisp ring-sized gap for thin pens; account for the
                // extra half-width when the ring grazes a broad marker.
                let pieces = Self.splitStrokePoints(points, erasingAt: center,
                    radius: radius + max(0, (item.strokeWidth - 4) * 0.5),
                    isPolyline: item.strokeIsPolyline == true)
                guard pieces != [points] else { continue }
                var replacements: [InkItem] = []
                for fragment in pieces {
                    if points.count > 1 {
                        let length = zip(fragment, fragment.dropFirst()).reduce(0.0) {
                            $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y)
                        }
                        guard length >= 1 else { continue }
                    }
                    var piece = item
                    if !replacements.isEmpty { piece.id = UUID().uuidString }
                    if case .marker(_, let opacity) = item.kind {
                        piece.kind = .marker(points: fragment, opacity: opacity)
                    } else { piece.kind = .freehand(points: fragment) }
                    let factor: Double
                    if case .marker = item.kind { factor = 0.75 } else { factor = 2 }
                    let pad = max(8, item.strokeWidth * factor)
                    guard let bounds = Self.strokeBounds(fragment, pad: pad) else { continue }
                    piece.bounds = bounds
                    piece.updatedAt = now
                    piece.strokeIsPolyline = true
                    if piece.isValid { replacements.append(piece) }
                }
                items.replaceSubrange(idx...idx, with: replacements)
                changed = true
            case .arrow(let from, let to, _):
                let pieces = Self.splitStrokePoints([from, to], erasingAt: center,
                                                     radius: max(radius, item.strokeWidth * 0.55))
                if pieces != [[from, to]] { items.remove(at: idx); changed = true }
            case .callout, .box, .diagram:
                let x = max(item.bounds.minX, min(center.x, item.bounds.maxX))
                let y = max(item.bounds.minY, min(center.y, item.bounds.maxY))
                if hypot(center.x - x, center.y - y) <= radius {
                    items.remove(at: idx); changed = true
                }
            }
        }
        if changed {
            if let id = selectedItemID, !items.contains(where: { $0.id == id }) { selectedItemID = nil }
            onChange?()
        }
        return changed
    }

    /// Reconciles window-anchored items against newly observed window geometry.
    /// - Same-size, visible, un-scrolled translation: updates rendered bounds cleanly.
    /// - Closed, off-Space, resized, or scrolled: marks `anchorStatus = .stale` without deleting.
    public func reconcileWindows(_ observedWindows: [ObservedWindowGeometry], now: Date = Date()) {
        var byID: [Int: ObservedWindowGeometry] = [:]
        for window in observedWindows where window.bounds.isValid {
            byID[window.windowID] = window
        }

        var changed = false
        for idx in items.indices {
            guard case let .window(windowID, pid, originBounds, wasVisible) = items[idx].anchor else {
                continue
            }
            guard let observed = byID[windowID], pid == 0 || observed.pid == pid else {
                if items[idx].anchorStatus != .stale || wasVisible {
                    items[idx].anchor = .window(windowID: windowID, pid: pid, originBounds: originBounds, spaceVisible: false)
                    items[idx].anchorStatus = .stale
                    items[idx].updatedAt = now
                    changed = true
                }
                continue
            }

            let sizeUnchanged = abs(observed.bounds.width - originBounds.width) <= 0.5
                && abs(observed.bounds.height - originBounds.height) <= 0.5

            if !observed.spaceVisible {
                if items[idx].anchorStatus != .stale || wasVisible {
                    items[idx].anchor = .window(windowID: windowID, pid: pid, originBounds: originBounds, spaceVisible: false)
                    items[idx].anchorStatus = .stale
                    items[idx].updatedAt = now
                    changed = true
                }
                continue
            }

            if !sizeUnchanged || observed.contentScrollChanged {
                if items[idx].anchorStatus != .stale {
                    items[idx].anchorStatus = .stale
                    items[idx].updatedAt = now
                    changed = true
                }
                continue
            }

            // If previously staled by scroll/resize while visible, stay stale until explicitly refreshed.
            if items[idx].anchorStatus == .stale && wasVisible {
                continue
            }

            let dx = observed.bounds.x - originBounds.x
            let dy = observed.bounds.y - originBounds.y
            if abs(dx) > 0.01 || abs(dy) > 0.01 {
                var translated = items[idx]
                translated.translate(dx: dx, dy: dy)
                guard translated.isValid else { continue }
                items[idx] = translated
                changed = true
            }
            let updatedAnchor = InkAnchor.window(windowID: windowID, pid: pid, originBounds: observed.bounds, spaceVisible: true)
            if items[idx].anchor != updatedAnchor || items[idx].anchorStatus != .active {
                items[idx].anchor = updatedAnchor
                items[idx].anchorStatus = .active
                items[idx].updatedAt = now
                changed = true
            }
        }

        if changed { onChange?() }
    }

    public func exportCopyPayload(id: String? = nil) -> InkCopyPayload? {
        let scope = id.map { id in items.filter { $0.id == id } } ?? items
        return exportCopyPayload(items: scope, singleItem: id != nil)
    }

    /// Every clipboard representation must use this same explicit scope.
    public func exportCopyPayload(items scope: [InkItem], singleItem: Bool = false) -> InkCopyPayload? {
        let encoder = InkCodec.makeEncoder(prettyPrinted: true)
        if singleItem {
            guard let item = scope.first,
                  let data = try? encoder.encode(item),
                  let json = String(data: data, encoding: .utf8) else { return nil }
            return InkCopyPayload(itemID: item.id, summaryText: Self.summarize(item), json: json)
        }
        guard !scope.isEmpty,
              let data = try? encoder.encode(scope),
              let json = String(data: data, encoding: .utf8) else { return nil }
        let summary = scope.map(Self.summarize).joined(separator: "\n")
        return InkCopyPayload(itemID: nil, summaryText: summary, json: json)
    }

    @discardableResult
    public func apply(_ event: InkEvent, now: Date = Date()) -> Bool {
        switch event {
        case .upsert(let item):
            return upsert(item)
        case .remove(let id):
            return remove(id: id)
        case .clear:
            clearAll()
            return true
        case .status(let status):
            setStatus(status)
            return true
        case .mode(let mode):
            return setMode(mode)
        case .lease(let active, _):
            setControlLeaseActive(active)
            return true
        case .approval:
            // Decision presentation belongs to the controller, never persistent ink.
            return false
        }
    }

    /// Untrusted SSE may downgrade interaction, never capture input or change host leases.
    @discardableResult
    public func applyWireEvent(_ event: InkEvent) -> Bool {
        switch event {
        case .mode(.editInk), .lease: return false
        default: return apply(event)
        }
    }

    private static func summarize(_ item: InkItem) -> String {
        let staleTag = item.isStale ? " [anchor moved]" : ""
        switch item.kind {
        case .callout(let text):
            return "Callout (\(item.id))\(staleTag): \(text)"
        case .box(let label):
            if let label, !label.isEmpty { return "Box (\(item.id))\(staleTag): \(label)" }
            return "Box (\(item.id))\(staleTag)"
        case .arrow(let from, let to, let label):
            let coords = String(format: "(%.0f,%.0f)->(%.0f,%.0f)", from.x, from.y, to.x, to.y)
            if let label, !label.isEmpty { return "Arrow (\(item.id))\(staleTag): \(label) \(coords)" }
            return "Arrow (\(item.id))\(staleTag): \(coords)"
        case .freehand(let points):
            return "Freehand (\(item.id))\(staleTag): \(points.count) points"
        case .marker(let points, _):
            return "Marker (\(item.id))\(staleTag): \(points.count) points"
        case .diagram(let title, let nodes, let edges):
            let header = title.map { "Diagram (\(item.id))\(staleTag): \($0)" } ?? "Diagram (\(item.id))\(staleTag)"
            let nodeLabels = nodes.map(\.label).joined(separator: ", ")
            return "\(header) [\(nodes.count) nodes: \(nodeLabels); \(edges.count) edges]"
        }
    }
}
