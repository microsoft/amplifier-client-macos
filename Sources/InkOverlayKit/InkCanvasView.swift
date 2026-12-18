#if os(macOS)
import AppKit
import Carbon
import CoreGraphics

/// Renders persistent `InkItem`s for a display and provides explicit interactive editing
/// (select, move, corner resize, freehand drawing, selective delete, Cmd+C copy, Esc exit)
/// strictly when `store.mode == .editInk`.
@MainActor
public final class InkCanvasView: NSView {
    public let displayID: UInt32
    public var isPrimaryDisplay: Bool
    /// CoreGraphics/Reach global top-left points (not AppKit's bottom-left screen frame).
    public var displayGlobalFrame: CGRect
    public let store: InkStore
    public var defaultFreehandColorHex: String {
        get { store.penColorHex }
        set { store.penColorHex = newValue }
    }
    public var onRequestExitEditMode: (() -> Void)?
    public var onActivateDisplay: ((UInt32) -> Void)?
    public var onRequestCopy: ((String?, UInt32) -> Bool)?

    private enum ResizeHandle: CaseIterable {
        case topLeft, topRight, bottomLeft, bottomRight
    }

    private enum Interaction {
        case none
        case moving(itemID: String, lastPoint: CGPoint)
        case resizing(itemID: String, handle: ResizeHandle)
        case drawing(points: [InkPoint], marker: Bool)
        case erasing(lastPoint: CGPoint)
    }

    private var interaction: Interaction = .none
    private var hoveredItemID: String?
    private var trackingArea: NSTrackingArea?

    public static let copyJSONPasteboardType = NSPasteboard.PasteboardType("com.microsoft.amplifier.ink.json")

    public init(frame: NSRect, displayID: UInt32, isPrimaryDisplay: Bool = true,
                displayGlobalFrame: CGRect? = nil, store: InkStore) {
        self.displayID = displayID
        self.isPrimaryDisplay = isPrimaryDisplay
        self.displayGlobalFrame = displayGlobalFrame ?? CGRect(origin: .zero, size: frame.size)
        self.store = store
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override public var isOpaque: Bool { false }
    override public var isFlipped: Bool { true }
    override public var acceptsFirstResponder: Bool { store.mode == .editInk }
    override public func acceptsFirstMouse(for event: NSEvent?) -> Bool { store.mode == .editInk }

    public var visibleItems: [InkItem] {
        store.items.filter { itemBelongsToDisplay($0) }
    }

    func cancelInteraction() {
        interaction = .none
        hoveredItemID = nil
    }

    private func itemBelongsToDisplay(_ item: InkItem) -> Bool {
        switch item.anchor {
        case .display(let id):
            return id == displayID || (id == 0 && isPrimaryDisplay)
        case .window:
            return displayGlobalFrame.intersects(item.bounds.cgRect)
        }
    }

    /// Display anchors are display-local; window anchors are global top-left.
    /// Project copies so drawing, hit testing, handles and export share one transform.
    public func localItem(_ item: InkItem) -> InkItem {
        var local = item
        if case .window = item.anchor {
            local.translate(dx: -displayGlobalFrame.minX, dy: -displayGlobalFrame.minY)
        }
        return local
    }

    public static func globalFrame(screenFrame: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: screenFrame.minX, y: primaryHeight - screenFrame.maxY,
               width: screenFrame.width, height: screenFrame.height)
    }

    func itemPoint(fromLocal point: CGPoint, item: InkItem) -> InkPoint {
        if case .window = item.anchor {
            return InkPoint(x: point.x + displayGlobalFrame.minX, y: point.y + displayGlobalFrame.minY)
        }
        return InkPoint(point)
    }

    override public func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    // MARK: - Drawing

    override public func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        if store.mode == .editInk {
            let border = NSBezierPath(rect: bounds.insetBy(dx: 1.5, dy: 1.5))
            NSColor.controlAccentColor.withAlphaComponent(0.55).setStroke()
            border.lineWidth = 3.0
            border.stroke()
        }
        drawItems(visibleItems, in: context, includeEditChrome: store.mode == .editInk)

        if store.mode == .editInk, case let .drawing(points, marker) = interaction, !points.isEmpty {
            if marker {
                drawMarkerPath(points: points, color: Self.color(fromHex: store.markerColorHex),
                               strokeWidth: 18, opacity: 0.42, in: context)
            } else {
                drawFreehandPath(points: points, color: Self.color(fromHex: store.penColorHex), strokeWidth: 3)
            }
        }
        if store.mode == .editInk, case let .erasing(point) = interaction {
            let ring = NSBezierPath(ovalIn: CGRect(x: point.x - 14, y: point.y - 14, width: 28, height: 28))
            NSColor.white.withAlphaComponent(0.12).setFill()
            ring.fill()
            NSColor.labelColor.withAlphaComponent(0.6).setStroke()
            ring.lineWidth = 1
            ring.setLineDash([3, 3], count: 2, phase: 0)
            ring.stroke()
        }
    }

    private func drawItems(_ items: [InkItem], in context: CGContext, includeEditChrome: Bool) {
        for source in items {
            let item = localItem(source)
            context.saveGState()
            if item.isStale {
                context.setAlpha(0.40)
            }
            drawItem(item, in: context)
            if item.isStale {
                drawStaleDecoration(for: item, showBadge: includeEditChrome || hoveredItemID == item.id)
            }
            context.restoreGState()

            if includeEditChrome && store.selectedItemID == item.id {
                drawSelectionChrome(for: item)
            }
        }
    }

    private func drawItem(_ item: InkItem, in context: CGContext) {
        let accent = Self.color(fromHex: item.colorHex)
        let stroke = CGFloat(max(1.0, item.strokeWidth))
        let rect = item.bounds.cgRect

        switch item.kind {
        case .callout(let text):
            drawCallout(text: text, in: rect, accent: accent, strokeWidth: stroke)
        case .box(let label):
            drawBox(label: label, in: rect, accent: accent, strokeWidth: stroke)
        case .arrow(let from, let to, let label):
            drawArrow(from: from.cgPoint, to: to.cgPoint, label: label, accent: accent, strokeWidth: stroke)
        case .freehand(let points):
            drawFreehandPath(points: points, color: accent, strokeWidth: stroke,
                             isPolyline: item.strokeIsPolyline == true)
        case .marker(let points, let opacity):
            drawMarkerPath(points: points, color: accent, strokeWidth: stroke,
                           opacity: (opacity ?? 0.42) * (item.isStale ? 0.4 : 1), in: context,
                           isPolyline: item.strokeIsPolyline == true)
        case .diagram(let title, let nodes, let edges):
            drawDiagram(title: title, nodes: nodes, edges: edges, in: rect, accent: accent, strokeWidth: stroke)
        }
    }

    private func drawCallout(text: String, in rect: CGRect, accent: NSColor, strokeWidth: CGFloat) {
        let radius: CGFloat = 10
        let card = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.5)
        shadow.shadowBlurRadius = 4
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.set()
        NSColor.white.withAlphaComponent(0.65).setStroke()
        card.lineWidth = strokeWidth + 2
        card.stroke()
        NSGraphicsContext.restoreGraphicsState()
        NSColor(calibratedWhite: 0.08, alpha: 0.88).setFill()
        card.fill()

        accent.setStroke()
        card.lineWidth = strokeWidth
        card.stroke()

        let textRect = rect.insetBy(dx: 12, dy: 10)
        guard textRect.width > 4, textRect.height > 4 else { return }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: NSColor.white,
            .paragraphStyle: paragraph
        ]
        NSAttributedString(string: text, attributes: attrs).draw(in: textRect)
    }

    private func drawBox(label: String?, in rect: CGRect, accent: NSColor, strokeWidth: CGFloat) {
        let path = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
        accent.withAlphaComponent(0.08).setFill()
        path.fill()
        accent.setStroke()
        path.lineWidth = strokeWidth
        path.stroke()

        if let label, !label.isEmpty {
            drawTagPill(label, anchorTopLeft: CGPoint(x: rect.minX, y: max(2, rect.minY - 22)), fill: accent)
        }
    }

    private func drawArrow(from: CGPoint, to: CGPoint, label: String?, accent: NSColor, strokeWidth: CGFloat) {
        let line = NSBezierPath()
        line.move(to: from)
        line.line(to: to)
        line.lineWidth = strokeWidth
        line.lineCapStyle = .round
        accent.setStroke()
        line.stroke()

        let dx = to.x - from.x
        let dy = to.y - from.y
        let length = hypot(dx, dy)
        if length > 1 {
            let headLength = max(10.0, strokeWidth * 4.0)
            let headWidth = max(7.0, strokeWidth * 2.8)
            let angle = atan2(dy, dx)
            let base = CGPoint(x: to.x - headLength * cos(angle), y: to.y - headLength * sin(angle))
            let perpX = -sin(angle) * (headWidth / 2.0)
            let perpY = cos(angle) * (headWidth / 2.0)

            let head = NSBezierPath()
            head.move(to: to)
            head.line(to: CGPoint(x: base.x + perpX, y: base.y + perpY))
            head.line(to: CGPoint(x: base.x - perpX, y: base.y - perpY))
            head.close()
            accent.setFill()
            head.fill()
        }

        if let label, !label.isEmpty {
            let mid = CGPoint(x: (from.x + to.x) / 2.0, y: (from.y + to.y) / 2.0 - 12.0)
            drawTagPill(label, anchorTopLeft: mid, fill: accent)
        }
    }

    private func drawFreehandPath(points: [InkPoint], color: NSColor, strokeWidth: CGFloat,
                                  isPolyline: Bool = false) {
        guard let first = points.first else { return }
        if points.count == 1 {
            let r = max(2.0, strokeWidth / 2.0)
            let dot = NSBezierPath(ovalIn: CGRect(x: first.x - r, y: first.y - r, width: r * 2, height: r * 2))
            color.setFill()
            dot.fill()
            return
        }

        let path = smoothedPath(points: points, isPolyline: isPolyline)
        path.lineWidth = strokeWidth
        path.lineCapStyle = .round
        color.setStroke()
        path.stroke()
    }

    private func drawMarkerPath(points: [InkPoint], color: NSColor, strokeWidth: CGFloat,
                                opacity: Double, in context: CGContext, isPolyline: Bool = false) {
        guard let first = points.first else { return }
        context.saveGState()
        context.setAlpha(CGFloat(opacity.isFinite && opacity > 0 ? min(1, opacity) : 0.42))
        let layerRect = points.reduce(CGRect(origin: first.cgPoint, size: .zero)) {
            $0.union(CGRect(origin: $1.cgPoint, size: .zero))
        }.insetBy(dx: -strokeWidth / 2 - 1, dy: -strokeWidth / 2 - 1)
        context.beginTransparencyLayer(in: layerRect, auxiliaryInfo: nil)
        color.withAlphaComponent(1).set()
        if points.count == 1 {
            let dab = NSBezierPath(roundedRect: CGRect(x: first.x - strokeWidth / 2,
                y: first.y - strokeWidth / 2, width: strokeWidth, height: strokeWidth),
                xRadius: 2, yRadius: 2)
            dab.fill()
        } else {
            let path = smoothedPath(points: points, isPolyline: isPolyline)
            path.lineWidth = strokeWidth
            path.lineCapStyle = .butt
            path.stroke()
        }
        context.endTransparencyLayer()
        context.restoreGState()
    }

    private func smoothedPath(points: [InkPoint], isPolyline: Bool) -> NSBezierPath {
        let path = NSBezierPath()
        path.lineJoinStyle = .round
        let points = isPolyline ? points : InkStore.flattenedCurvePoints(points)
        guard let first = points.first else { return path }
        path.move(to: first.cgPoint)
        for point in points.dropFirst() { path.line(to: point.cgPoint) }
        return path
    }

    private func drawDiagram(
        title: String?,
        nodes: [InkDiagramNode],
        edges: [InkDiagramEdge],
        in rect: CGRect,
        accent: NSColor,
        strokeWidth: CGFloat
    ) {
        let container = NSBezierPath(roundedRect: rect, xRadius: 12, yRadius: 12)
        NSColor(calibratedWhite: 0.08, alpha: 0.86).setFill()
        container.fill()
        accent.withAlphaComponent(0.7).setStroke()
        container.lineWidth = max(1.5, strokeWidth * 0.8)
        container.stroke()

        if let title, !title.isEmpty {
            let titleAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                .foregroundColor: NSColor.white
            ]
            NSAttributedString(string: title, attributes: titleAttrs)
                .draw(in: CGRect(x: rect.minX + 12, y: rect.minY + 8, width: max(0, rect.width - 24), height: 20))
        }

        var nodeRects: [String: CGRect] = [:]
        for node in nodes {
            nodeRects[node.id] = CGRect(
                x: rect.minX + node.frame.x,
                y: rect.minY + node.frame.y,
                width: node.frame.width,
                height: node.frame.height
            )
        }

        for edge in edges {
            guard let src = nodeRects[edge.fromNodeID], let dst = nodeRects[edge.toNodeID] else { continue }
            let start = CGPoint(x: src.midX, y: src.midY)
            let end = CGPoint(x: dst.midX, y: dst.midY)
            drawArrow(from: start, to: end, label: edge.label, accent: accent.withAlphaComponent(0.9), strokeWidth: max(1.5, strokeWidth * 0.75))
        }

        let centerParagraph = NSMutableParagraphStyle()
        centerParagraph.alignment = .center
        centerParagraph.lineBreakMode = .byTruncatingTail

        for node in nodes {
            guard let nodeRect = nodeRects[node.id] else { continue }
            let nodeColor = node.colorHex.map(Self.color(fromHex:)) ?? accent
            let box = NSBezierPath(roundedRect: nodeRect, xRadius: 8, yRadius: 8)
            NSColor(calibratedWhite: 0.14, alpha: 0.95).setFill()
            box.fill()
            nodeColor.setStroke()
            box.lineWidth = 1.5
            box.stroke()

            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                .foregroundColor: NSColor.white,
                .paragraphStyle: centerParagraph
            ]
            let attributed = NSAttributedString(string: node.label, attributes: attrs)
            let textSize = attributed.size()
            let textRect = CGRect(
                x: nodeRect.minX + 6,
                y: nodeRect.midY - textSize.height / 2.0,
                width: max(0, nodeRect.width - 12),
                height: textSize.height + 2
            )
            attributed.draw(in: textRect)
        }
    }

    private func drawStaleDecoration(for item: InkItem, showBadge: Bool) {
        let dashed = NSBezierPath(roundedRect: item.bounds.cgRect.insetBy(dx: -3, dy: -3), xRadius: 8, yRadius: 8)
        let pattern: [CGFloat] = [5, 4]
        dashed.setLineDash(pattern, count: pattern.count, phase: 0)
        dashed.lineWidth = 1.25
        NSColor.systemOrange.setStroke()
        dashed.stroke()

        if showBadge {
            drawTagPill("Anchor moved", anchorTopLeft: CGPoint(x: item.bounds.minX, y: max(2, item.bounds.minY - 22)), fill: .systemOrange)
        }
    }

    private func drawSelectionChrome(for item: InkItem) {
        let rect = item.bounds.cgRect
        let frame = NSBezierPath(rect: rect)
        NSColor.controlAccentColor.setStroke()
        frame.lineWidth = 1.5
        let dash: [CGFloat] = [4, 3]
        frame.setLineDash(dash, count: dash.count, phase: 0)
        frame.stroke()

        for handle in ResizeHandle.allCases {
            let hr = handleRect(handle, for: rect)
            let dot = NSBezierPath(roundedRect: hr, xRadius: 2, yRadius: 2)
            NSColor.white.setFill()
            dot.fill()
            NSColor.controlAccentColor.setStroke()
            dot.lineWidth = 1.5
            dot.stroke()
        }
    }

    private func drawTagPill(_ text: String, anchorTopLeft: CGPoint, fill: NSColor) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let attributed = NSAttributedString(string: text, attributes: attrs)
        let size = attributed.size()
        let pillRect = CGRect(
            x: anchorTopLeft.x,
            y: anchorTopLeft.y,
            width: ceil(size.width) + 12,
            height: ceil(size.height) + 4
        )
        let pill = NSBezierPath(roundedRect: pillRect, xRadius: 5, yRadius: 5)
        fill.withAlphaComponent(0.92).setFill()
        pill.fill()
        attributed.draw(at: CGPoint(x: pillRect.minX + 6, y: pillRect.minY + 2))
    }

    private func handleRect(_ handle: ResizeHandle, for rect: CGRect) -> CGRect {
        let s: CGFloat = 10
        let half = s / 2.0
        switch handle {
        case .topLeft: return CGRect(x: rect.minX - half, y: rect.minY - half, width: s, height: s)
        case .topRight: return CGRect(x: rect.maxX - half, y: rect.minY - half, width: s, height: s)
        case .bottomLeft: return CGRect(x: rect.minX - half, y: rect.maxY - half, width: s, height: s)
        case .bottomRight: return CGRect(x: rect.maxX - half, y: rect.maxY - half, width: s, height: s)
        }
    }

    // MARK: - Hit Testing & Interactive Editing

    private func hitTestHandle(at point: CGPoint, for item: InkItem) -> ResizeHandle? {
        guard itemBelongsToDisplay(item) else { return nil }
        let rect = localItem(item).bounds.cgRect
        for handle in ResizeHandle.allCases {
            if handleRect(handle, for: rect).insetBy(dx: -4, dy: -4).contains(point) {
                return handle
            }
        }
        return nil
    }

    public func hitTestItem(at point: CGPoint) -> InkItem? {
        let p = InkPoint(point)
        for item in visibleItems.reversed() {
            if localItem(item).bounds.insetBy(dx: -10, dy: -10).contains(p) {
                return item
            }
        }
        return nil
    }

    private func updateCursor(for point: CGPoint) {
        guard store.mode == .editInk else { return }
        switch interaction {
        case .moving:
            NSCursor.closedHand.set()
            return
        case .resizing, .drawing, .erasing:
            NSCursor.crosshair.set()
            return
        case .none:
            break
        }
        if store.editTool != .select {
            NSCursor.crosshair.set()
            return
        }
        if let selectedID = store.selectedItemID,
           let selected = store.item(id: selectedID),
           hitTestHandle(at: point, for: selected) != nil {
            NSCursor.crosshair.set()
        } else if hitTestItem(at: point) != nil {
            NSCursor.openHand.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    override public func mouseMoved(with event: NSEvent) {
        guard store.mode == .editInk else { return }
        onActivateDisplay?(displayID)
        let point = convert(event.locationInWindow, from: nil)
        let hitID = hitTestItem(at: point)?.id
        if hitID != hoveredItemID {
            hoveredItemID = hitID
            needsDisplay = true
        }
        updateCursor(for: point)
    }

    override public func mouseEntered(with event: NSEvent) {
        guard store.mode == .editInk else { return }
        onActivateDisplay?(displayID)
        updateCursor(for: convert(event.locationInWindow, from: nil))
    }

    override public func mouseExited(with event: NSEvent) {
        guard store.mode == .editInk else { return }
        hoveredItemID = nil
        NSCursor.arrow.set()
        needsDisplay = true
    }

    override public func mouseDown(with event: NSEvent) {
        guard store.mode == .editInk else { return }
        onActivateDisplay?(displayID)
        window?.makeKey()
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)

        if store.editTool == .eraser {
            store.select(id: nil)
            erase(from: point, to: point)
            interaction = .erasing(lastPoint: point)
            needsDisplay = true
            return
        }
        if store.editTool == .freehand || store.editTool == .marker {
            interaction = .drawing(points: [InkPoint(point)], marker: store.editTool == .marker)
            updateCursor(for: point)
            needsDisplay = true
            return
        }

        if let selectedID = store.selectedItemID,
           let selected = store.item(id: selectedID),
           let handle = hitTestHandle(at: point, for: selected) {
            interaction = .resizing(itemID: selectedID, handle: handle)
            updateCursor(for: point)
            return
        }

        if let hit = hitTestItem(at: point) {
            store.select(id: hit.id)
            interaction = .moving(itemID: hit.id, lastPoint: point)
        } else {
            store.select(id: nil)
            interaction = .none
        }
        updateCursor(for: point)
        needsDisplay = true
    }

    override public func mouseDragged(with event: NSEvent) {
        guard store.mode == .editInk else { return }
        let point = convert(event.locationInWindow, from: nil)

        switch interaction {
        case .none:
            break
        case .moving(let itemID, let lastPoint):
            let dx = Double(point.x - lastPoint.x)
            let dy = Double(point.y - lastPoint.y)
            store.move(id: itemID, dx: dx, dy: dy)
            interaction = .moving(itemID: itemID, lastPoint: point)
            needsDisplay = true
        case .resizing(let itemID, let handle):
            guard let item = store.item(id: itemID) else { return }
            let resized = resizedRect(from: item.bounds, handle: handle, dragPoint: itemPoint(fromLocal: point, item: item))
            store.resize(id: itemID, to: resized)
            needsDisplay = true
        case .erasing(let lastPoint):
            erase(from: lastPoint, to: point)
            interaction = .erasing(lastPoint: point)
            needsDisplay = true
        case .drawing(var points, let marker):
            let next = InkPoint(point)
            if let last = points.last {
                let dist = hypot(next.x - last.x, next.y - last.y)
                if dist >= 1.5 {
                    points.append(next)
                    interaction = .drawing(points: points, marker: marker)
                    needsDisplay = true
                }
            }
        }
    }

    override public func mouseUp(with event: NSEvent) {
        guard store.mode == .editInk else {
            interaction = .none
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        if case let .erasing(lastPoint) = interaction { erase(from: lastPoint, to: point) }
        if case let .drawing(points, marker) = interaction, !points.isEmpty {
            var finalPoints = points
            if let last = points.last, hypot(point.x - last.x, point.y - last.y) >= 1.5 {
                finalPoints.append(InkPoint(point))
            }
            let added = marker
                ? store.addMarker(points: finalPoints, displayID: displayID, colorHex: store.markerColorHex)
                : store.addFreehand(points: finalPoints, displayID: displayID, colorHex: store.penColorHex)
            store.select(id: added?.id)
        }
        interaction = .none
        updateCursor(for: convert(event.locationInWindow, from: nil))
        needsDisplay = true
    }

    private func erase(from start: CGPoint, to end: CGPoint) {
        let count = max(1, Int(ceil(hypot(end.x - start.x, end.y - start.y) / 7)))
        for step in 0...count {
            let t = Double(step) / Double(count)
            store.erase(at: InkPoint(x: start.x + (end.x - start.x) * t,
                                     y: start.y + (end.y - start.y) * t),
                        displayID: displayID, displayGlobalFrame: InkRect(displayGlobalFrame),
                        isPrimaryDisplay: isPrimaryDisplay)
        }
    }

    override public func keyDown(with event: NSEvent) {
        guard store.mode == .editInk else {
            super.keyDown(with: event)
            return
        }
        let keyCode = Int(event.keyCode)
        if keyCode == kVK_Escape {
            onRequestExitEditMode?()
            return
        }
        if keyCode == kVK_Delete || keyCode == kVK_ForwardDelete {
            if let selectedID = store.selectedItemID {
                store.remove(id: selectedID)
                needsDisplay = true
            }
            return
        }
        if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "c" {
            _ = copyCurrentInk()
            return
        }
        super.keyDown(with: event)
    }

    override public func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard store.mode == .editInk else { return false }
        if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "c" {
            return copyCurrentInk()
        }
        return super.performKeyEquivalent(with: event)
    }

    private func copyCurrentInk() -> Bool {
        onActivateDisplay?(displayID)
        return onRequestCopy?(store.selectedItemID, displayID)
            ?? copyToPasteboard(itemID: store.selectedItemID)
    }

    private func resizedRect(from rect: InkRect, handle: ResizeHandle, dragPoint: InkPoint) -> InkRect {
        let minSize = 24.0
        var minX = rect.minX, minY = rect.minY, maxX = rect.maxX, maxY = rect.maxY
        switch handle {
        case .topLeft:
            minX = min(dragPoint.x, maxX - minSize)
            minY = min(dragPoint.y, maxY - minSize)
        case .topRight:
            maxX = max(dragPoint.x, minX + minSize)
            minY = min(dragPoint.y, maxY - minSize)
        case .bottomLeft:
            minX = min(dragPoint.x, maxX - minSize)
            maxY = max(dragPoint.y, minY + minSize)
        case .bottomRight:
            maxX = max(dragPoint.x, minX + minSize)
            maxY = max(dragPoint.y, minY + minSize)
        }
        return InkRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    // MARK: - Crisp Retina Image Export & Clipboard Copy

    public func renderItemImage(id: String, scale: CGFloat = 2.0) -> NSImage? {
        guard let item = visibleItems.first(where: { $0.id == id }) else { return nil }
        return renderImage(for: [item], scale: scale)
    }

    public func renderAllImage(scale: CGFloat = 2.0) -> NSImage? {
        let items = visibleItems
        guard !items.isEmpty else { return nil }
        return renderImage(for: items, scale: scale)
    }

    @discardableResult
    public func copyToPasteboard(itemID: String? = nil, pasteboard: NSPasteboard = .general) -> Bool {
        let scope = copyScope(itemID: itemID)
        guard let payload = store.exportCopyPayload(items: scope, singleItem: itemID != nil),
              let image = renderImage(for: scope, scale: 2),
              let pngData = image.pngData() else { return false }

        pasteboard.clearContents()
        let pbItem = NSPasteboardItem()
        pbItem.setString(payload.summaryText, forType: .string)
        pbItem.setString(payload.json, forType: Self.copyJSONPasteboardType)
        pbItem.setData(pngData, forType: .png)
        return pasteboard.writeObjects([pbItem])
    }

    public func copyScope(itemID: String? = nil) -> [InkItem] {
        itemID.map { id in visibleItems.filter { $0.id == id } } ?? visibleItems
    }

    /// Cap before converting to Int or allocating; downscale very large valid scopes.
    static func rasterSize(for size: CGSize, scale: CGFloat) -> (width: Int, height: Int)? {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0,
              scale.isFinite, scale > 0 else { return nil }
        let factor = min(scale, 8192 / size.width, 8192 / size.height)
        return (max(1, Int(min(8192, ceil(size.width * factor)))),
                max(1, Int(min(8192, ceil(size.height * factor)))))
    }

    private func renderImage(for items: [InkItem], scale: CGFloat) -> NSImage? {
        guard items.allSatisfy(\.isValid), let first = items.first.map(localItem) else { return nil }
        var union = first.bounds
        for item in items.dropFirst() {
            union = union.union(localItem(item).bounds)
        }
        let pad = 28.0
        let captureRect = CGRect(
            x: union.minX - pad,
            y: union.minY - pad,
            width: max(32.0, union.width + pad * 2.0),
            height: max(32.0, union.height + pad * 2.0)
        )
        guard let raster = Self.rasterSize(for: captureRect.size, scale: scale) else { return nil }

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: raster.width,
            pixelsHigh: raster.height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }
        rep.size = captureRect.size

        guard let graphicsContext = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphicsContext
        let cg = graphicsContext.cgContext
        cg.saveGState()
        // Match flipped top-left coordinate system and translate origin to captureRect.
        cg.translateBy(x: 0, y: captureRect.height)
        cg.scaleBy(x: 1, y: -1)
        cg.translateBy(x: -captureRect.minX, y: -captureRect.minY)
        drawItems(items, in: cg, includeEditChrome: false)
        cg.restoreGState()
        NSGraphicsContext.restoreGraphicsState()

        let image = NSImage(size: captureRect.size)
        image.addRepresentation(rep)
        return image
    }

    static func color(fromHex hex: String) -> NSColor {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var value: UInt64 = 0
        guard Scanner(string: cleaned).scanHexInt64(&value) else { return .systemBlue }
        switch cleaned.count {
        case 6:
            return NSColor(
                srgbRed: CGFloat((value & 0xFF0000) >> 16) / 255.0,
                green: CGFloat((value & 0x00FF00) >> 8) / 255.0,
                blue: CGFloat(value & 0x0000FF) / 255.0,
                alpha: 1.0
            )
        case 8:
            return NSColor(
                srgbRed: CGFloat((value & 0xFF000000) >> 24) / 255.0,
                green: CGFloat((value & 0x00FF0000) >> 16) / 255.0,
                blue: CGFloat((value & 0x0000FF00) >> 8) / 255.0,
                alpha: CGFloat(value & 0x000000FF) / 255.0
            )
        default:
            return .systemBlue
        }
    }
}

private extension NSImage {
    func pngData() -> Data? {
        for rep in representations {
            if let bitmap = rep as? NSBitmapImageRep {
                return bitmap.representation(using: .png, properties: [:])
            }
        }
        guard let tiff = tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff) else { return nil }
        return bitmap.representation(using: .png, properties: [:])
    }
}
#endif
