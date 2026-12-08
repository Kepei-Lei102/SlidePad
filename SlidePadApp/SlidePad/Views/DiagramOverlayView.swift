import SwiftUI
import UIKit

/// Renders crisp 4K vector CS & Math Diagrams (Coordinate Axes, 8-bit Weights, Arrays,
/// Truth/Trace Tables, Tree/LinkedList Nodes, Smart Shapes), 280ms decaying Glowing Laser Comet,
/// and hosts the UIKit Pencil-only gesture surface (NO SwiftUI `DragGesture` stealing fingers!).
struct DiagramOverlayView: View {
    @ObservedObject var store: PresentationStore
    let isStage: Bool

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let sx = size.width / SlidePadConstants.logicalWidth
            let sy = size.height / SlidePadConstants.logicalHeight
            let scale = isStage ? store.effectiveStageViewportScale : store.effectiveLocalViewportScale
            let offX = isStage ? store.effectiveStageViewportOffsetX : store.effectiveLocalViewportOffsetX
            let offY = isStage ? store.effectiveStageViewportOffsetY : store.effectiveLocalViewportOffsetY
            let tx = size.width * 0.5 * (1.0 - scale) + offX * size.width
            let ty = size.height * 0.5 * (1.0 - scale) + offY * size.height
            let viewportTransform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: tx, ty: ty)

            ZStack {
                // 1. Vector CS & Math Diagrams Canvas (rendered natively at Retina resolution under viewportTransform)
                Canvas { ctx, _ in
                    ctx.concatenate(viewportTransform)
                    for stroke in store.currentDiagrams {
                        DiagramVectorRenderer.draw(ctx: &ctx, stroke: stroke, sx: sx, sy: sy)
                    }
                    if let preview = store.activePreviewDiagram {
                        DiagramVectorRenderer.draw(ctx: &ctx, stroke: preview, sx: sx, sy: sy)
                    }
                }
                .allowsHitTesting(false)

                // 2. Glowing Laser Pointer + 280ms Decaying Comet Trail
                if store.laserActive || !store.laserTrail.isEmpty {
                    TimelineView(.animation(minimumInterval: 1.0 / 120.0)) { timeline in
                        let now = timeline.date
                        Canvas { ctx, _ in
                            ctx.concatenate(viewportTransform)
                            let trail = store.laserTrail
                            if trail.count >= 2 {
                                for i in 1..<trail.count {
                                    let age = now.timeIntervalSince(trail[i].timestamp)
                                    let alpha = max(0, 1.0 - age / 0.28)
                                    guard alpha > 0.01 else { continue }
                                    let p0 = CGPoint(x: trail[i - 1].point.x * sx, y: trail[i - 1].point.y * sy)
                                    let p1 = CGPoint(x: trail[i].point.x * sx, y: trail[i].point.y * sy)
                                    var seg = Path()
                                    seg.move(to: p0)
                                    seg.addLine(to: p1)
                                    let progress = CGFloat(i) / CGFloat(trail.count)
                                    // Outer glow
                                    ctx.stroke(
                                        seg,
                                        with: .color(Color(hex: "#F0655B").opacity(alpha * 0.45)),
                                        style: StrokeStyle(lineWidth: (4 + 10 * progress) * sx, lineCap: .round)
                                    )
                                    // Bright inner core
                                    ctx.stroke(
                                        seg,
                                        with: .color(Color.white.opacity(alpha * 0.78)),
                                        style: StrokeStyle(lineWidth: (1.5 + 3.5 * progress) * sx, lineCap: .round)
                                    )
                                }
                            }

                            if store.laserActive, let pt = store.laserPoint {
                                let center = CGPoint(x: pt.x * sx, y: pt.y * sy)
                                let outerR = 18 * sx
                                let glowRect = CGRect(x: center.x - outerR, y: center.y - outerR, width: outerR * 2, height: outerR * 2)
                                ctx.fill(
                                    Path(ellipseIn: glowRect),
                                    with: .radialGradient(
                                        Gradient(colors: [
                                            .white,
                                            Color(hex: "#FF3B30"),
                                            Color(hex: "#F0655B").opacity(0.45),
                                            .clear,
                                        ]),
                                        center: center,
                                        startRadius: 1.5 * sx,
                                        endRadius: outerR
                                    )
                                )
                            }
                        }
                    }
                    .allowsHitTesting(false)
                }

                // 3. UIKit Hover-Gated Pencil-Only Interaction Layer (DiagramKit + Laser Touch)
                if !isStage {
                    PencilDiagramInteractionView(store: store)
                }
            }
        }
    }
}

/// Separate Answer Reveal Curtain layer placed ABOVE `PencilCanvasView` so finger dragging
/// the top 48pt golden handle NEVER gets blocked by the canvas, while the translucent body
/// stays `.allowsHitTesting(false)` so palm rests & Apple Pencil strokes in the preview zone
/// never accidentally drag the curtain open on stage!
struct AnswerCurtainView: View {
    @ObservedObject var store: PresentationStore
    let isStage: Bool

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let clampedFraction = max(0.08, min(0.88, store.curtainFraction))
            let topY = max(24, size.height * clampedFraction)

            VStack(spacing: 0) {
                Color.clear
                    .frame(height: topY)
                    .allowsHitTesting(false)

                ZStack(alignment: .top) {
                    // Teacher sees translucent midnight navy peek; Stage sees 100% opaque curtain!
                    // Curtain body NEVER intercepts touches so palm/Pencil can rest or write freely.
                    Rectangle()
                        .fill(Color(hex: "#151B3C").opacity(isStage ? 1.0 : 0.80))
                        .allowsHitTesting(false)

                    // Crisp top golden separator line
                    Rectangle()
                        .fill(Color(hex: "#F2B53C").opacity(isStage ? 0.55 : 0.95))
                        .frame(height: isStage ? 2 : 3)
                        .allowsHitTesting(false)

                    if !isStage {
                        ZStack(alignment: .top) {
                            DirectFingerDragHandleView(
                                stageHeight: size.height,
                                store: store
                            )

                            VStack(spacing: 5) {
                                Capsule()
                                    .fill(Color(hex: "#F2B53C"))
                                    .frame(width: 96, height: 6)
                                    .shadow(color: Color(hex: "#F2B53C").opacity(0.45), radius: 6)

                                HStack(spacing: 6) {
                                    Image(systemName: "eye.slash.fill")
                                        .font(.caption2)
                                    Text("拖动金条掀帘 · 投屏全遮")
                                        .font(.caption2.bold())
                                }
                                .foregroundColor(Color(hex: "#F2B53C"))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 3)
                                .background(Color(hex: "#0C1026").opacity(0.84), in: Capsule())
                                .overlay(Capsule().stroke(Color(hex: "#F2B53C").opacity(0.35), lineWidth: 1))
                            }
                            .padding(.top, 8)
                            .allowsHitTesting(false)
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 48)
                    }
                }
                .frame(maxHeight: .infinity)
            }
        }
    }
}

/// UIKit direct-finger-only drag handle for `AnswerCurtainView`.
/// Strictly ignores Apple Pencil touches (`.pencil`) and becomes hit-test transparent
/// while Pencil hover/stroking is active, eliminating palm-rest & stylus interference!
private struct DirectFingerDragHandleView: UIViewRepresentable {
    let stageHeight: CGFloat
    @ObservedObject var store: PresentationStore

    func makeCoordinator() -> Coordinator {
        Coordinator(store: store, stageHeight: stageHeight)
    }

    func makeUIView(context: Context) -> CurtainHandleUIView {
        let view = CurtainHandleUIView()
        view.backgroundColor = .clear
        view.isOpaque = false
        view.shouldPassThrough = { [weak store] in
            store?.pencilGate.isPencilActive ?? false
        }

        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePan(_:)))
        pan.minimumNumberOfTouches = 1
        pan.maximumNumberOfTouches = 1
        pan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        pan.delegate = context.coordinator
        view.addGestureRecognizer(pan)
        return view
    }

    func updateUIView(_ uiView: CurtainHandleUIView, context: Context) {
        context.coordinator.stageHeight = stageHeight
        uiView.shouldPassThrough = { [weak store] in
            store?.pencilGate.isPencilActive ?? false
        }
    }

    final class CurtainHandleUIView: UIView {
        var shouldPassThrough: (() -> Bool)?

        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            if shouldPassThrough?() == true {
                return nil
            }
            return super.hitTest(point, with: event)
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        let store: PresentationStore
        var stageHeight: CGFloat
        private var dragStartFraction: CGFloat?
        private var dragStartWindowY: CGFloat = 0

        init(store: PresentationStore, stageHeight: CGFloat) {
            self.store = store
            self.stageHeight = stageHeight
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard touch.type == .direct else { return false }
            guard !store.pencilGate.isPencilActive else { return false }
            return true
        }

        @objc func handlePan(_ gr: UIPanGestureRecognizer) {
            let refView = gr.view?.window ?? gr.view?.superview ?? gr.view
            let locY = gr.location(in: refView).y
            let denom = max(1, stageHeight)

            switch gr.state {
            case .began:
                dragStartFraction = store.curtainFraction
                dragStartWindowY = locY
            case .changed:
                let start = dragStartFraction ?? store.curtainFraction
                if dragStartFraction == nil {
                    dragStartFraction = start
                    dragStartWindowY = locY
                }
                let deltaFrac = (locY - dragStartWindowY) / denom
                store.setCurtainFraction(start + deltaFrac, forceSend: false)
            case .ended, .cancelled, .failed:
                let start = dragStartFraction ?? store.curtainFraction
                let deltaFrac = (locY - dragStartWindowY) / denom
                dragStartFraction = nil
                store.setCurtainFraction(start + deltaFrac, forceSend: true)
            default:
                break
            }
        }
    }
}

/// UIKit gesture surface for DiagramKit & Laser contact strokes, strictly restricted to
/// `UITouch.TouchType.pencil` when `store.penOnly == true`, and hover-gated via `store.pencilGate`!
private struct PencilDiagramInteractionView: UIViewRepresentable {
    @ObservedObject var store: PresentationStore

    func makeCoordinator() -> Coordinator {
        Coordinator(store: store)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isOpaque = false
        view.isUserInteractionEnabled = false // Activated synchronously by PencilStageGate on 12mm hover!

        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.minimumNumberOfTouches = 1
        pan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
        view.addGestureRecognizer(pan)
        context.coordinator.panRecognizer = pan

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
        view.addGestureRecognizer(tap)
        context.coordinator.tapRecognizer = tap

        context.coordinator.hostView = view
        store.pencilGate.overlayView = view
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        store.pencilGate.overlayView = view
        let touchTypes: [NSNumber] = store.penOnly
            ? [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
            : [NSNumber(value: UITouch.TouchType.pencil.rawValue), NSNumber(value: UITouch.TouchType.direct.rawValue)]
        context.coordinator.panRecognizer?.allowedTouchTypes = touchTypes
        context.coordinator.tapRecognizer?.allowedTouchTypes = touchTypes
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        Task { @MainActor in
            if coordinator.store.pencilGate.overlayView === uiView {
                coordinator.store.pencilGate.overlayView = nil
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        let store: PresentationStore
        weak var hostView: UIView?
        weak var panRecognizer: UIPanGestureRecognizer?
        weak var tapRecognizer: UITapGestureRecognizer?
        private var dragStartLogical: CGPoint?

        init(store: PresentationStore) {
            self.store = store
        }

        private func logicalPoint(from gr: UIGestureRecognizer) -> CGPoint? {
            guard let v = hostView, v.bounds.width > 10, v.bounds.height > 10 else { return nil }
            let loc = gr.location(in: v)
            let scale = max(1.0, store.effectiveLocalViewportScale)
            let sx = (v.bounds.width / SlidePadConstants.logicalWidth) * scale
            let sy = (v.bounds.height / SlidePadConstants.logicalHeight) * scale
            let tx = v.bounds.width * 0.5 * (1.0 - scale) + store.effectiveLocalViewportOffsetX * v.bounds.width
            let ty = v.bounds.height * 0.5 * (1.0 - scale) + store.effectiveLocalViewportOffsetY * v.bounds.height
            let inv = CGAffineTransform(a: sx, b: 0, c: 0, d: sy, tx: tx, ty: ty).inverted()
            let logical = loc.applying(inv)
            return CGPoint(
                x: max(0, min(SlidePadConstants.logicalWidth, logical.x)),
                y: max(0, min(SlidePadConstants.logicalHeight, logical.y))
            )
        }

        @objc func handlePan(_ gr: UIPanGestureRecognizer) {
            guard let lpt = logicalPoint(from: gr) else { return }
            switch gr.state {
            case .began:
                store.pencilGate.strokeBegan()
                dragStartLogical = lpt
                handleDragChanged(at: lpt)
            case .changed:
                handleDragChanged(at: lpt)
            case .ended:
                handleDragEnded(at: lpt)
                store.pencilGate.strokeEnded()
            case .cancelled, .failed:
                dragStartLogical = nil
                store.activePreviewDiagram = nil
                if store.activeTool == .laser {
                    store.updateLaser(logicalPoint: nil, active: false)
                }
                store.pencilGate.strokeEnded()
            default:
                break
            }
        }

        @objc func handleTap(_ gr: UITapGestureRecognizer) {
            guard gr.state == .ended, let lpt = logicalPoint(from: gr) else { return }
            guard case .diagram(let kind) = store.activeTool else { return }
            let stroke = makeDefaultStamp(kind: kind, center: lpt)
            store.commitDiagram(stroke)
        }

        @MainActor
        private func handleDragChanged(at pt: CGPoint) {
            switch store.activeTool {
            case .laser:
                store.updateLaser(logicalPoint: pt, active: true)
            case .diagram(let kind):
                let start = dragStartLogical ?? pt
                if dragStartLogical == nil { dragStartLogical = pt }
                let end = snapAngleIfNeeded(start: start, end: pt, kind: kind)
                let isNew = store.activePreviewDiagram == nil
                let id = store.activePreviewDiagram?.id ?? "dg_\(UUID().uuidString.prefix(8))"
                let stroke = VectorStroke(
                    id: id,
                    tool: kind.rawValue,
                    color: store.selectedColor.hex,
                    size: Double(store.penWidth),
                    points: [[Double(start.x), Double(start.y), 0.5], [Double(end.x), Double(end.y), 0.5]]
                )
                store.activePreviewDiagram = stroke
                store.sendDiagramPreviewToMac(isNew: isNew, stroke: stroke)
            default:
                break
            }
        }

        @MainActor
        private func handleDragEnded(at pt: CGPoint) {
            switch store.activeTool {
            case .laser:
                if !store.pencilGate.isHoveringStage {
                    store.updateLaser(logicalPoint: nil, active: false)
                }
            case .diagram(let kind):
                let start = dragStartLogical ?? pt
                dragStartLogical = nil
                let end = snapAngleIfNeeded(start: start, end: pt, kind: kind)
                if hypot(end.x - start.x, end.y - start.y) < 16 {
                    let stroke = makeDefaultStamp(kind: kind, center: start)
                    store.commitDiagram(stroke)
                    return
                }
                if let stroke = store.activePreviewDiagram {
                    store.commitDiagram(stroke)
                }
            default:
                break
            }
        }

        @MainActor
        private func makeDefaultStamp(kind: DiagramKind, center: CGPoint) -> VectorStroke {
            let defSize = defaultStampSize(for: kind)
            let p0 = CGPoint(
                x: max(12, min(SlidePadConstants.logicalWidth - defSize.width - 12, center.x - defSize.width / 2)),
                y: max(12, min(SlidePadConstants.logicalHeight - defSize.height - 12, center.y - defSize.height / 2))
            )
            let p1 = CGPoint(x: p0.x + defSize.width, y: p0.y + defSize.height)
            return VectorStroke(
                id: "dg_\(UUID().uuidString.prefix(8))",
                tool: kind.rawValue,
                color: store.selectedColor.hex,
                size: Double(store.penWidth),
                points: [[Double(p0.x), Double(p0.y), 0.5], [Double(p1.x), Double(p1.y), 0.5]]
            )
        }

        private func snapAngleIfNeeded(start: CGPoint, end: CGPoint, kind: DiagramKind) -> CGPoint {
            let dx = end.x - start.x
            let dy = end.y - start.y
            let len = hypot(dx, dy)
            guard len > 12 else { return end }

            if kind == .numberLine {
                // Horizontal ±8° snap for crisp straight number lines
                let maxSlope = tan(8.0 * CGFloat.pi / 180.0)
                if abs(dy) <= abs(dx) * maxSlope {
                    return CGPoint(x: end.x, y: start.y)
                }
                return end
            }

            guard kind == .arrow || kind == .dashedLine else { return end }
            let angle = atan2(dy, dx)
            let snapStep = CGFloat.pi / 4
            let nearest = round(angle / snapStep) * snapStep
            if abs(angle - nearest) < 0.11 {
                return CGPoint(x: start.x + cos(nearest) * len, y: start.y + sin(nearest) * len)
            }
            return end
        }

        private func defaultStampSize(for kind: DiagramKind) -> CGSize {
            switch kind {
            case .axes: return CGSize(width: 384, height: 320)
            case .numberLine: return CGSize(width: 512, height: 56)
            case .polar: return CGSize(width: 320, height: 320)
            case .bits8, .array: return CGSize(width: 480, height: 84)
            case .truthtable: return CGSize(width: 340, height: 220)
            case .nodeCircle: return CGSize(width: 66, height: 66)
            case .nodeLinked: return CGSize(width: 130, height: 56)
            case .triangle: return CGSize(width: 200, height: 150)
            case .circle: return CGSize(width: 160, height: 160)
            case .rect: return CGSize(width: 220, height: 120)
            case .arrow, .dashedLine: return CGSize(width: 180, height: 0)
            }
        }
    }
}

/// Shared crisp 4K vector renderer used by BOTH the live stage AND `DiagramKitPopover` 44×28pt mini-previews!
enum DiagramVectorRenderer {
    static func draw(ctx: inout GraphicsContext, stroke: VectorStroke, sx: CGFloat, sy: CGFloat) {
        guard let first = stroke.points.first, let last = stroke.points.last,
              first.count >= 2, last.count >= 2 else { return }
        let p0 = CGPoint(x: first[0] * sx, y: first[1] * sy)
        let p1 = CGPoint(x: last[0] * sx, y: last[1] * sy)
        let rect = CGRect(
            x: min(p0.x, p1.x),
            y: min(p0.y, p1.y),
            width: max(8, abs(p1.x - p0.x)),
            height: max(8, abs(p1.y - p0.y))
        )
        let color = Color(hex: stroke.color)
        let lw = max(1.4, CGFloat(stroke.size) * sx)
        let style = StrokeStyle(lineWidth: lw, lineCap: .round, lineJoin: .round)

        switch stroke.tool {
        case "dashed_line":
            var p = Path()
            p.move(to: p0); p.addLine(to: p1)
            ctx.stroke(p, with: .color(color), style: StrokeStyle(lineWidth: lw, lineCap: .round, dash: [10 * sx, 7 * sx]))

        case "arrow":
            var p = Path()
            p.move(to: p0); p.addLine(to: p1)
            ctx.stroke(p, with: .color(color), style: style)
            let dx = p1.x - p0.x, dy = p1.y - p0.y
            if hypot(dx, dy) > 4 {
                let ang = atan2(dy, dx)
                let hl = max(12 * sx, lw * 4.0)
                var head = Path()
                head.move(to: p1)
                head.addLine(to: CGPoint(x: p1.x - hl * cos(ang - .pi / 6), y: p1.y - hl * sin(ang - .pi / 6)))
                head.addLine(to: CGPoint(x: p1.x - hl * cos(ang + .pi / 6), y: p1.y - hl * sin(ang + .pi / 6)))
                head.closeSubpath()
                ctx.fill(head, with: .color(color))
            }

        case "rect":
            ctx.stroke(Path(roundedRect: rect, cornerRadius: min(10 * sx, rect.width * 0.25, rect.height * 0.25)), with: .color(color), style: style)

        case "circle":
            ctx.stroke(Path(ellipseIn: rect), with: .color(color), style: style)

        case "triangle":
            var p = Path()
            p.move(to: CGPoint(x: rect.minX, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            p.closeSubpath()
            ctx.stroke(p, with: .color(color), style: style)
            let sq = min(18 * sx, rect.width * 0.22, rect.height * 0.22)
            var rmark = Path()
            rmark.move(to: CGPoint(x: rect.minX, y: rect.maxY - sq))
            rmark.addLine(to: CGPoint(x: rect.minX + sq, y: rect.maxY - sq))
            rmark.addLine(to: CGPoint(x: rect.minX + sq, y: rect.maxY))
            ctx.stroke(rmark, with: .color(color), style: StrokeStyle(lineWidth: lw * 0.8))

        case "axes":
            let ws = min(sx, sy)
            let ox = rect.midX
            let oy = rect.midY
            let isThumb = sx <= 0.2

            if isThumb {
                // Schematic mini-preview for Bento picker thumbnail
                let gStepX = rect.width * 0.24
                let gStepY = rect.height * 0.26
                var grid = Path()
                for k in [-1, 1] {
                    let gx = ox + CGFloat(k) * gStepX
                    grid.move(to: CGPoint(x: gx, y: rect.minY + 1))
                    grid.addLine(to: CGPoint(x: gx, y: rect.maxY - 1))
                    let gy = oy + CGFloat(k) * gStepY
                    grid.move(to: CGPoint(x: rect.minX + 1, y: gy))
                    grid.addLine(to: CGPoint(x: rect.maxX - 1, y: gy))
                }
                ctx.stroke(grid, with: .color(color.opacity(0.28)), lineWidth: 0.7)

                var ax = Path()
                ax.move(to: CGPoint(x: rect.minX, y: oy)); ax.addLine(to: CGPoint(x: rect.maxX, y: oy))
                ax.move(to: CGPoint(x: ox, y: rect.maxY)); ax.addLine(to: CGPoint(x: ox, y: rect.minY))
                ctx.stroke(ax, with: .color(color), style: style)

                let ah: CGFloat = 3.8
                let aw: CGFloat = 2.0
                var xh = Path()
                xh.move(to: CGPoint(x: rect.maxX, y: oy))
                xh.addLine(to: CGPoint(x: rect.maxX - ah, y: oy - aw))
                xh.addLine(to: CGPoint(x: rect.maxX - ah, y: oy + aw))
                xh.closeSubpath()
                ctx.fill(xh, with: .color(color))

                var yh = Path()
                yh.move(to: CGPoint(x: ox, y: rect.minY))
                yh.addLine(to: CGPoint(x: ox - aw, y: rect.minY + ah))
                yh.addLine(to: CGPoint(x: ox + aw, y: rect.minY + ah))
                yh.closeSubpath()
                ctx.fill(yh, with: .color(color))
            } else {
                let unit: CGFloat = 32.0
                let stepX = unit * sx
                let stepY = unit * sy
                let inset = 8.0 * ws
                let tickInset = 12.0 * ws

                var minorGrid = Path()
                var majorGrid = Path()
                var minorTicks = Path()
                var majorTicks = Path()

                var kx = 1
                while ox + CGFloat(kx) * stepX < rect.maxX - inset || ox - CGFloat(kx) * stepX > rect.minX + inset {
                    let isMajor = (kx % 5 == 0)
                    let tickHalf = isMajor ? 5.5 * ws : 3.5 * ws
                    for sign in [-1, 1] {
                        let gx = ox + CGFloat(sign * kx) * stepX
                        if gx > rect.minX + inset && gx < rect.maxX - inset {
                            if isMajor {
                                majorGrid.move(to: CGPoint(x: gx, y: rect.minY + inset * 0.5))
                                majorGrid.addLine(to: CGPoint(x: gx, y: rect.maxY - inset * 0.5))
                            } else {
                                minorGrid.move(to: CGPoint(x: gx, y: rect.minY + inset * 0.5))
                                minorGrid.addLine(to: CGPoint(x: gx, y: rect.maxY - inset * 0.5))
                            }
                            if gx > rect.minX + tickInset && gx < rect.maxX - tickInset {
                                if isMajor {
                                    majorTicks.move(to: CGPoint(x: gx, y: oy - tickHalf))
                                    majorTicks.addLine(to: CGPoint(x: gx, y: oy + tickHalf))
                                } else {
                                    minorTicks.move(to: CGPoint(x: gx, y: oy - tickHalf))
                                    minorTicks.addLine(to: CGPoint(x: gx, y: oy + tickHalf))
                                }
                            }
                        }
                    }
                    kx += 1
                    if kx > 64 { break }
                }

                var ky = 1
                while oy + CGFloat(ky) * stepY < rect.maxY - inset || oy - CGFloat(ky) * stepY > rect.minY + inset {
                    let isMajor = (ky % 5 == 0)
                    let tickHalf = isMajor ? 5.5 * ws : 3.5 * ws
                    for sign in [-1, 1] {
                        let gy = oy + CGFloat(sign * ky) * stepY
                        if gy > rect.minY + inset && gy < rect.maxY - inset {
                            if isMajor {
                                majorGrid.move(to: CGPoint(x: rect.minX + inset * 0.5, y: gy))
                                majorGrid.addLine(to: CGPoint(x: rect.maxX - inset * 0.5, y: gy))
                            } else {
                                minorGrid.move(to: CGPoint(x: rect.minX + inset * 0.5, y: gy))
                                minorGrid.addLine(to: CGPoint(x: rect.maxX - inset * 0.5, y: gy))
                            }
                            if gy > rect.minY + tickInset && gy < rect.maxY - tickInset {
                                if isMajor {
                                    majorTicks.move(to: CGPoint(x: ox - tickHalf, y: gy))
                                    majorTicks.addLine(to: CGPoint(x: ox + tickHalf, y: gy))
                                } else {
                                    minorTicks.move(to: CGPoint(x: ox - tickHalf, y: gy))
                                    minorTicks.addLine(to: CGPoint(x: ox + tickHalf, y: gy))
                                }
                            }
                        }
                    }
                    ky += 1
                    if ky > 64 { break }
                }

                ctx.stroke(minorGrid, with: .color(color.opacity(0.18)), lineWidth: max(0.6, 1.0 * ws))
                ctx.stroke(majorGrid, with: .color(color.opacity(0.32)), lineWidth: max(0.8, 1.3 * ws))

                var ax = Path()
                ax.move(to: CGPoint(x: rect.minX, y: oy)); ax.addLine(to: CGPoint(x: rect.maxX, y: oy))
                ax.move(to: CGPoint(x: ox, y: rect.maxY)); ax.addLine(to: CGPoint(x: ox, y: rect.minY))
                ctx.stroke(ax, with: .color(color), style: style)

                ctx.stroke(minorTicks, with: .color(color.opacity(0.82)), lineWidth: max(0.9, lw * 0.68))
                ctx.stroke(majorTicks, with: .color(color), lineWidth: max(1.1, lw * 0.85))

                let ah = max(4, 11 * ws)
                let aw = max(2, 5 * ws)
                var xh = Path()
                xh.move(to: CGPoint(x: rect.maxX, y: oy))
                xh.addLine(to: CGPoint(x: rect.maxX - ah, y: oy - aw))
                xh.addLine(to: CGPoint(x: rect.maxX - ah, y: oy + aw))
                xh.closeSubpath()
                ctx.fill(xh, with: .color(color))

                var yh = Path()
                yh.move(to: CGPoint(x: ox, y: rect.minY))
                yh.addLine(to: CGPoint(x: ox - aw, y: rect.minY + ah))
                yh.addLine(to: CGPoint(x: ox + aw, y: rect.minY + ah))
                yh.closeSubpath()
                ctx.fill(yh, with: .color(color))

                ctx.draw(Text("x").font(.system(size: 16 * ws, weight: .bold, design: .serif)).foregroundColor(color),
                         at: CGPoint(x: rect.maxX - 11 * ws, y: oy + 16 * ws))
                ctx.draw(Text("y").font(.system(size: 16 * ws, weight: .bold, design: .serif)).foregroundColor(color),
                         at: CGPoint(x: ox + 13 * ws, y: rect.minY + 11 * ws))
                ctx.draw(Text("O").font(.system(size: 15 * ws, weight: .bold, design: .serif)).foregroundColor(color),
                         at: CGPoint(x: ox - 13 * ws, y: oy + 14 * ws))
                if ox + stepX < rect.maxX - 18 * ws {
                    ctx.draw(Text("1").font(.system(size: 11 * ws, weight: .semibold, design: .monospaced)).foregroundColor(color.opacity(0.75)),
                             at: CGPoint(x: ox + stepX, y: oy + 13 * ws))
                }
            }

        case "number_line":
            let ws = min(sx, sy)
            let oy = (p0.y + p1.y) * 0.5
            let isThumb = sx <= 0.2

            if isThumb {
                let xMin = rect.minX
                let xMax = rect.maxX
                let ox = rect.midX
                var line = Path()
                line.move(to: CGPoint(x: xMin, y: oy))
                line.addLine(to: CGPoint(x: xMax, y: oy))
                ctx.stroke(line, with: .color(color), style: style)

                let ah: CGFloat = 4.2
                let aw: CGFloat = 2.2
                var head = Path()
                head.move(to: CGPoint(x: xMax, y: oy))
                head.addLine(to: CGPoint(x: xMax - ah, y: oy - aw))
                head.addLine(to: CGPoint(x: xMax - ah, y: oy + aw))
                head.closeSubpath()
                ctx.fill(head, with: .color(color))

                var ticks = Path()
                let step = max(5.0, (xMax - xMin - 8) / 4.0)
                for k in -2...2 {
                    let tx = ox + CGFloat(k) * step
                    if tx > xMin + 1 && tx < xMax - 4 {
                        let th: CGFloat = (k == 0) ? 4.2 : 2.5
                        ticks.move(to: CGPoint(x: tx, y: oy - th))
                        ticks.addLine(to: CGPoint(x: tx, y: oy + th))
                    }
                }
                ctx.stroke(ticks, with: .color(color), lineWidth: 1.0)
                ctx.fill(Path(ellipseIn: CGRect(x: ox - 1.7, y: oy - 1.7, width: 3.4, height: 3.4)), with: .color(color))
            } else {
                let span = max(abs(p1.x - p0.x), 128.0 * sx)
                let ox = (p0.x + p1.x) * 0.5
                let xMin = ox - span * 0.5
                let xMax = ox + span * 0.5
                let stepX = 32.0 * sx

                var line = Path()
                line.move(to: CGPoint(x: xMin, y: oy))
                line.addLine(to: CGPoint(x: xMax, y: oy))
                ctx.stroke(line, with: .color(color), style: style)

                let ah = max(5, 12 * ws)
                let aw = max(2.5, 5.5 * ws)
                var head = Path()
                head.move(to: CGPoint(x: xMax, y: oy))
                head.addLine(to: CGPoint(x: xMax - ah, y: oy - aw))
                head.addLine(to: CGPoint(x: xMax - ah, y: oy + aw))
                head.closeSubpath()
                ctx.fill(head, with: .color(color))

                let maxRight = max(0, Int(floor((xMax - 18 * ws - ox) / stepX)))
                let maxLeft = max(0, Int(floor((ox - (xMin + 8 * ws)) / stepX)))
                let totalUnits = maxLeft + maxRight
                let labelStep = (totalUnits <= 14) ? 1 : 2

                var minorTicks = Path()
                var majorTicks = Path()
                var halfTicks = Path()

                // Tall 0 tick
                majorTicks.move(to: CGPoint(x: ox, y: oy - 8.5 * ws))
                majorTicks.addLine(to: CGPoint(x: ox, y: oy + 8.5 * ws))

                for k in -maxLeft...maxRight {
                    let tx = ox + CGFloat(k) * stepX
                    if k != 0 {
                        let isMajor = (abs(k) % 5 == 0)
                        let th = isMajor ? 8.0 * ws : 5.0 * ws
                        if isMajor {
                            majorTicks.move(to: CGPoint(x: tx, y: oy - th))
                            majorTicks.addLine(to: CGPoint(x: tx, y: oy + th))
                        } else {
                            minorTicks.move(to: CGPoint(x: tx, y: oy - th))
                            minorTicks.addLine(to: CGPoint(x: tx, y: oy + th))
                        }
                    }
                    if totalUnits <= 8 {
                        let hx = tx + stepX * 0.5
                        if hx > xMin + 6 * ws && hx < xMax - 16 * ws {
                            halfTicks.move(to: CGPoint(x: hx, y: oy - 2.4 * ws))
                            halfTicks.addLine(to: CGPoint(x: hx, y: oy + 2.4 * ws))
                        }
                    }
                    if k == 0 || abs(k) % labelStep == 0 {
                        ctx.draw(
                            Text("\(k)").font(.system(size: 12 * ws, weight: .bold, design: .monospaced)).foregroundColor(color),
                            at: CGPoint(x: tx, y: oy + 17 * ws)
                        )
                    }
                }
                if totalUnits <= 8 {
                    let firstHalfX = ox - CGFloat(maxLeft) * stepX - stepX * 0.5
                    if firstHalfX > xMin + 6 * ws {
                        halfTicks.move(to: CGPoint(x: firstHalfX, y: oy - 2.4 * ws))
                        halfTicks.addLine(to: CGPoint(x: firstHalfX, y: oy + 2.4 * ws))
                    }
                }

                ctx.stroke(halfTicks, with: .color(color.opacity(0.45)), lineWidth: max(0.7, 1.0 * ws))
                ctx.stroke(minorTicks, with: .color(color.opacity(0.88)), lineWidth: max(0.9, lw * 0.72))
                ctx.stroke(majorTicks, with: .color(color), lineWidth: max(1.1, lw * 0.88))

                let dotR = max(2.0, 2.6 * ws)
                ctx.fill(Path(ellipseIn: CGRect(x: ox - dotR, y: oy - dotR, width: dotR * 2, height: dotR * 2)), with: .color(color))
            }

        case "polar":
            let ws = min(sx, sy)
            let ox = rect.midX
            let oy = rect.midY
            let isThumb = sx <= 0.2

            if isThumb {
                let maxR = max(4.0, min(rect.width, rect.height) * 0.5 - 1.5)
                for frac in [0.5, 1.0] {
                    let r = maxR * CGFloat(frac)
                    ctx.stroke(
                        Path(ellipseIn: CGRect(x: ox - r, y: oy - r, width: r * 2, height: r * 2)),
                        with: .color(color.opacity(frac == 1.0 ? 0.65 : 0.35)),
                        lineWidth: 0.9
                    )
                }
                var rays = Path()
                for deg in [90, 180, 270] {
                    let rad = CGFloat(deg) * .pi / 180.0
                    rays.move(to: CGPoint(x: ox + cos(rad) * maxR * 0.25, y: oy - sin(rad) * maxR * 0.25))
                    rays.addLine(to: CGPoint(x: ox + cos(rad) * maxR, y: oy - sin(rad) * maxR))
                }
                ctx.stroke(rays, with: .color(color.opacity(0.35)), lineWidth: 0.7)

                var axis = Path()
                axis.move(to: CGPoint(x: ox, y: oy))
                axis.addLine(to: CGPoint(x: ox + maxR + 2.5, y: oy))
                ctx.stroke(axis, with: .color(color), lineWidth: 1.3)
                ctx.fill(Path(ellipseIn: CGRect(x: ox - 1.6, y: oy - 1.6, width: 3.2, height: 3.2)), with: .color(color))
            } else {
                let unitR = 32.0 * ws
                let maxR = max(unitR, min(rect.width, rect.height) * 0.5 - 10.0 * ws)
                let ringCount = max(1, Int(floor(maxR / unitR)))
                let outerR = CGFloat(ringCount) * unitR

                // Concentric rings
                for k in 1...ringCount {
                    let r = CGFloat(k) * unitR
                    let isMajor = (k % 5 == 0) || (k == ringCount)
                    ctx.stroke(
                        Path(ellipseIn: CGRect(x: ox - r, y: oy - r, width: r * 2, height: r * 2)),
                        with: .color(color.opacity(isMajor ? 0.40 : 0.24)),
                        lineWidth: isMajor ? max(0.9, 1.3 * ws) : max(0.7, 1.0 * ws)
                    )
                }

                // 11 secondary 30° rays starting at r = 0.35 * unitR (no ink blob at O!)
                let rayStartR = 0.35 * unitR
                var cardinalRays = Path()
                var minorRays = Path()
                for stepIdx in 1..<12 {
                    let deg = stepIdx * 30
                    let rad = CGFloat(deg) * .pi / 180.0
                    let pStart = CGPoint(x: ox + cos(rad) * rayStartR, y: oy - sin(rad) * rayStartR)
                    let pEnd = CGPoint(x: ox + cos(rad) * outerR, y: oy - sin(rad) * outerR)
                    if deg % 90 == 0 {
                        cardinalRays.move(to: pStart)
                        cardinalRays.addLine(to: pEnd)
                    } else {
                        minorRays.move(to: pStart)
                        minorRays.addLine(to: pEnd)
                    }
                }
                ctx.stroke(minorRays, with: .color(color.opacity(0.18)), lineWidth: max(0.65, 1.0 * ws))
                ctx.stroke(cardinalRays, with: .color(color.opacity(0.34)), lineWidth: max(0.8, 1.15 * ws))

                // 45° outer-rim ticks
                var ticks45 = Path()
                for deg in [45, 135, 225, 315] {
                    let rad = CGFloat(deg) * .pi / 180.0
                    let r0 = max(rayStartR, outerR - 6.0 * ws)
                    let r1 = outerR + 3.0 * ws
                    ticks45.move(to: CGPoint(x: ox + cos(rad) * r0, y: oy - sin(rad) * r0))
                    ticks45.addLine(to: CGPoint(x: ox + cos(rad) * r1, y: oy - sin(rad) * r1))
                }
                ctx.stroke(ticks45, with: .color(color.opacity(0.42)), lineWidth: max(0.8, 1.1 * ws))

                // Primary polar axis Ox (θ = 0) at 100% opacity + arrowhead + pole dot
                let axisEndX = ox + outerR + 10.0 * ws
                var oxRay = Path()
                oxRay.move(to: CGPoint(x: ox, y: oy))
                oxRay.addLine(to: CGPoint(x: axisEndX, y: oy))
                ctx.stroke(oxRay, with: .color(color), style: style)

                let ah = max(4.5, 11 * ws)
                let aw = max(2.2, 5 * ws)
                var head = Path()
                head.move(to: CGPoint(x: axisEndX, y: oy))
                head.addLine(to: CGPoint(x: axisEndX - ah, y: oy - aw))
                head.addLine(to: CGPoint(x: axisEndX - ah, y: oy + aw))
                head.closeSubpath()
                ctx.fill(head, with: .color(color))

                let poleR = max(2.0, 2.8 * ws)
                ctx.fill(Path(ellipseIn: CGRect(x: ox - poleR, y: oy - poleR, width: poleR * 2, height: poleR * 2)), with: .color(color))

                // Labels: O, x, and subtle radius markers 1, 2
                ctx.draw(Text("O").font(.system(size: 15 * ws, weight: .bold, design: .serif)).foregroundColor(color),
                         at: CGPoint(x: ox - 13 * ws, y: oy + 14 * ws))
                ctx.draw(Text("x").font(.system(size: 16 * ws, weight: .bold, design: .serif)).foregroundColor(color),
                         at: CGPoint(x: ox + outerR + 6 * ws, y: oy + 16 * ws))
                ctx.draw(Text("1").font(.system(size: 11 * ws, weight: .semibold, design: .monospaced)).foregroundColor(color.opacity(0.74)),
                         at: CGPoint(x: ox + unitR, y: oy + 13 * ws))
                if ringCount >= 2 {
                    ctx.draw(Text("2").font(.system(size: 11 * ws, weight: .semibold, design: .monospaced)).foregroundColor(color.opacity(0.74)),
                             at: CGPoint(x: ox + 2 * unitR, y: oy + 13 * ws))
                }
            }

        case "bits8", "array":
            let cols = sx > 0.2 ? 8 : 4
            let cw = rect.width / CGFloat(cols)
            let labels = stroke.tool == "bits8"
                ? ["128", "64", "32", "16", "8", "4", "2", "1"]
                : ["0", "1", "2", "3", "4", "5", "6", "7"]
            let headerH = sx > 0.2 ? 22 * sy : 6
            let boxTop = rect.minY + headerH
            let boxH = max(8, rect.height - headerH)
            let boxRect = CGRect(x: rect.minX, y: boxTop, width: rect.width, height: boxH)
            ctx.stroke(Path(boxRect), with: .color(color), style: style)
            for i in 0..<cols {
                let cx = rect.minX + CGFloat(i) * cw
                if i > 0 {
                    var sep = Path()
                    sep.move(to: CGPoint(x: cx, y: boxTop))
                    sep.addLine(to: CGPoint(x: cx, y: boxTop + boxH))
                    ctx.stroke(sep, with: .color(color), style: style)
                }
                if sx > 0.2 {
                    ctx.draw(
                        Text(labels[i]).font(.system(size: 13 * sx, weight: .bold, design: .monospaced)).foregroundColor(color),
                        at: CGPoint(x: cx + cw / 2, y: boxTop - 10 * sy)
                    )
                } else {
                    ctx.draw(
                        Text(stroke.tool == "bits8" ? "\(1 << (3 - i))" : "\(i)")
                            .font(.system(size: 6, weight: .bold, design: .monospaced))
                            .foregroundColor(color.opacity(0.85)),
                        at: CGPoint(x: cx + cw / 2, y: boxTop - 3.5)
                    )
                }
            }

        case "truthtable":
            let cols = sx > 0.2 ? 4 : 3
            let rows = sx > 0.2 ? 5 : 4
            let cw = rect.width / CGFloat(cols)
            let rh = rect.height / CGFloat(rows)
            ctx.stroke(Path(rect), with: .color(color), style: style)
            for c in 1..<cols {
                var p = Path()
                p.move(to: CGPoint(x: rect.minX + CGFloat(c) * cw, y: rect.minY))
                p.addLine(to: CGPoint(x: rect.minX + CGFloat(c) * cw, y: rect.maxY))
                ctx.stroke(p, with: .color(color), style: style)
            }
            for r in 1..<rows {
                var p = Path()
                p.move(to: CGPoint(x: rect.minX, y: rect.minY + CGFloat(r) * rh))
                p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + CGFloat(r) * rh))
                ctx.stroke(p, with: .color(color), lineWidth: r == 1 ? lw * 1.6 : lw * 0.85)
            }

        case "node_circle":
            let r = max(6, min(rect.width, rect.height) / 2)
            let circleRect = CGRect(x: rect.midX - r, y: rect.midY - r, width: r * 2, height: r * 2)
            ctx.stroke(Path(ellipseIn: circleRect), with: .color(color), style: style)

        case "node_linked":
            ctx.stroke(Path(rect), with: .color(color), style: style)
            let splitX = rect.minX + rect.width * 0.65
            var sep = Path()
            sep.move(to: CGPoint(x: splitX, y: rect.minY))
            sep.addLine(to: CGPoint(x: splitX, y: rect.maxY))
            ctx.stroke(sep, with: .color(color), style: style)
            let dotR = max(2.2, 4 * sx)
            let dot = CGRect(x: splitX + rect.width * 0.175 - dotR, y: rect.midY - dotR, width: dotR * 2, height: dotR * 2)
            ctx.fill(Path(ellipseIn: dot), with: .color(color))

        default:
            break
        }
    }

    /// Renders a crisp 44×28pt vector preview thumbnail for `DiagramKitPopover`.
    static func previewView(for kind: DiagramKind, color: Color) -> some View {
        let hex: String = {
            if let cg = color.cgColor {
                return StrokeConverter.hexString(from: UIColor(cgColor: cg))
            }
            return "#FFFFFF"
        }()
        return Canvas { ctx, size in
            let insetX: CGFloat = 5
            let insetY: CGFloat = 4
            let y0: CGFloat
            let y1: CGFloat
            if kind == .arrow || kind == .dashedLine {
                y0 = size.height - insetY
                y1 = insetY
            } else if kind == .numberLine {
                y0 = size.height * 0.5
                y1 = size.height * 0.5
            } else {
                y0 = insetY
                y1 = size.height - insetY
            }
            let stroke = VectorStroke(
                id: "preview_\(kind.rawValue)",
                tool: kind.rawValue,
                color: hex,
                size: 16,
                points: [
                    [Double(insetX / size.width * SlidePadConstants.logicalWidth),
                     Double(y0 / size.height * SlidePadConstants.logicalHeight),
                     0.5],
                    [Double((size.width - insetX) / size.width * SlidePadConstants.logicalWidth),
                     Double(y1 / size.height * SlidePadConstants.logicalHeight),
                     0.5],
                ]
            )
            draw(
                ctx: &ctx,
                stroke: stroke,
                sx: size.width / SlidePadConstants.logicalWidth,
                sy: size.height / SlidePadConstants.logicalHeight
            )
        }
        .frame(width: 44, height: 28)
    }
}
