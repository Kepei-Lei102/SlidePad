import Foundation
import PencilKit
import UIKit

/// Converts between canonical `1280×720` Apple PencilKit `PKDrawing` strokes
/// and SlidePad's `1280×720` logical vector strokes for 4K Mac Stage sync.
enum StrokeConverter {
    /// Thread-safe bounded registry mapping each `PKStroke.path.creationDate` (quantized to microseconds)
    /// to the exact user-selected logical stroke width in `720`-tall stage logical units.
    /// `PKStroke.path.creationDate` is preserved across `PKDrawing.transformed(using:)`
    /// (normalize / denormalize / viewport zoom transforms), eliminating PencilKit's
    /// inflated internal brush stamp bounding box and portrait PDF `scaleX` blow-up.
    private final class LogicalWidthRegistry: @unchecked Sendable {
        private let lock = NSLock()
        private let maxEntries = 4000
        private let evictionBatchSize = 500
        private var widthsByKey: [Int64: Double] = [:]
        private var insertionOrder: [Int64] = []
        private var lastSyntheticTimestamp: TimeInterval = 0

        private func key(for stroke: PKStroke) -> Int64 {
            let t = stroke.path.creationDate.timeIntervalSinceReferenceDate
            guard t.isFinite else { return 0 }
            return Int64((t * 1_000_000.0).rounded())
        }

        private func evictIfNeededLocked() {
            guard widthsByKey.count > maxEntries else { return }
            let targetCount = max(0, maxEntries - evictionBatchSize)
            var idx = 0
            while widthsByKey.count > targetCount && idx < insertionOrder.count {
                widthsByKey.removeValue(forKey: insertionOrder[idx])
                idx += 1
            }
            if idx > 0 {
                insertionOrder.removeFirst(idx)
            }
            if widthsByKey.count > maxEntries {
                widthsByKey.removeAll(keepingCapacity: true)
                insertionOrder.removeAll(keepingCapacity: true)
            }
        }

        func register(_ width: CGFloat, for stroke: PKStroke) {
            let value = Double(width)
            guard value.isFinite, value > 0 else { return }
            let k = key(for: stroke)
            lock.lock()
            if widthsByKey[k] == nil {
                insertionOrder.append(k)
            }
            widthsByKey[k] = value
            evictIfNeededLocked()
            lock.unlock()
        }

        func registerNewStrokes(
            in drawing: PKDrawing,
            startingAt startIndex: Int = 0,
            penWidth: CGFloat,
            highlighterWidth: CGFloat
        ) {
            let strokes = drawing.strokes
            let safeStart = max(0, startIndex)
            guard safeStart < strokes.count else { return }
            let pen = Double(penWidth)
            let hl = Double(highlighterWidth)
            guard (pen.isFinite && pen > 0) || (hl.isFinite && hl > 0) else { return }
            lock.lock()
            for idx in safeStart..<strokes.count {
                let stroke = strokes[idx]
                let k = key(for: stroke)
                guard widthsByKey[k] == nil else { continue }
                let width = (stroke.ink.inkType == .marker) ? hl : pen
                guard width.isFinite, width > 0 else { continue }
                widthsByKey[k] = width
                insertionOrder.append(k)
            }
            evictIfNeededLocked()
            lock.unlock()
        }

        func width(for stroke: PKStroke) -> Double? {
            let k = key(for: stroke)
            lock.lock()
            let result = widthsByKey[k]
            lock.unlock()
            return result
        }

        func unregisterStrokes(in drawing: PKDrawing) {
            guard !drawing.strokes.isEmpty else { return }
            lock.lock()
            for stroke in drawing.strokes {
                widthsByKey.removeValue(forKey: key(for: stroke))
            }
            if widthsByKey.isEmpty {
                insertionOrder.removeAll(keepingCapacity: false)
            }
            lock.unlock()
        }

        func clear() {
            lock.lock()
            widthsByKey.removeAll(keepingCapacity: false)
            insertionOrder.removeAll(keepingCapacity: false)
            lock.unlock()
        }

        /// Produces a strictly monotonic base timestamp so consecutive `fromVectorStrokes` calls
        /// across multiple pages never collide on `creationDate`.
        func nextSyntheticBaseDate(forStrokeCount count: Int) -> Date {
            let now = Date().timeIntervalSinceReferenceDate
            let step = 0.0001
            lock.lock()
            let base = max(now, lastSyntheticTimestamp + 0.001)
            lastSyntheticTimestamp = base + Double(max(1, count)) * step
            lock.unlock()
            return Date(timeIntervalSinceReferenceDate: base)
        }
    }

    private static let widthRegistry = LogicalWidthRegistry()

    /// Records the exact logical stroke width (in `720`-tall stage logical units) for a single `PKStroke`.
    static func registerLogicalWidth(_ width: CGFloat, for stroke: PKStroke) {
        widthRegistry.register(width, for: stroke)
    }

    /// Registers exact logical widths for new strokes in `drawing` starting at `startingAt`
    /// whose `creationDate` is not yet recorded: `highlighterWidth` for `.marker`, `penWidth` otherwise.
    static func registerLogicalWidths(
        forNewStrokesIn drawing: PKDrawing,
        startingAt startIndex: Int = 0,
        penWidth: CGFloat,
        highlighterWidth: CGFloat
    ) {
        widthRegistry.registerNewStrokes(
            in: drawing,
            startingAt: startIndex,
            penWidth: penWidth,
            highlighterWidth: highlighterWidth
        )
    }

    /// Looks up the exact registered logical width (in `720`-tall stage logical units) for `stroke`, if any.
    static func registeredLogicalWidth(for stroke: PKStroke) -> Double? {
        widthRegistry.width(for: stroke)
    }

    /// Removes width entries for all strokes in `drawing`.
    static func unregisterLogicalWidths(for drawing: PKDrawing) {
        widthRegistry.unregisterStrokes(in: drawing)
    }

    /// Clears all entries from the logical width registry.
    static func clearLogicalWidthRegistry() {
        widthRegistry.clear()
    }

    /// Converts a canonical `1280×720` `PKDrawing` into `[VectorStroke]`,
    /// applying each `PKStroke.transform`, using exact per-stroke registered logical width
    /// (with a calibrated `min(scaleX, scaleY)` fallback for unregistered strokes),
    /// and optionally mapping from the iPad 16:9 stage into `.reveal .slides` viewport coordinates.
    static func toVectorStrokes(
        canonicalDrawing drawing: PKDrawing,
        slideRect: NormalizedSlideRect = .full
    ) -> [VectorStroke] {
        let revealWidthScale = slideRect.isValid ? (1.0 / max(0.2, slideRect.width)) : 1.0

        return drawing.strokes.enumerated().compactMap { idx, stroke in
            let xform = stroke.transform
            let scaleX = hypot(xform.a, xform.c)
            let scaleY = hypot(xform.b, xform.d)
            let uniformScale = max(0.25, min(scaleX, scaleY))
            let adaptiveStep = max(0.4, 2.0 / uniformScale)

            var pts: [[Double]] = []
            var minSizeSum: CGFloat = 0
            var sizeCount: Int = 0

            for pt in stroke.path.interpolatedPoints(by: .distance(adaptiveStep)) {
                let transformed = pt.location.applying(xform)
                let mapped = slideRect.stageToReveal(transformed)
                let lx = round1(Double(mapped.x))
                let ly = round1(Double(mapped.y))
                let p = round2(min(1.0, max(0.15, Double(pt.force > 0 ? pt.force / 2.2 : 0.5))))
                pts.append([lx, ly, p])
                minSizeSum += min(pt.size.width, pt.size.height)
                sizeCount += 1
            }

            // Always append the final control point if distinct so short/zoomed strokes never lose tails.
            if let lastPt = stroke.path.last {
                let transformed = lastPt.location.applying(xform)
                let mapped = slideRect.stageToReveal(transformed)
                let lx = round1(Double(mapped.x))
                let ly = round1(Double(mapped.y))
                let p = round2(min(1.0, max(0.15, Double(lastPt.force > 0 ? lastPt.force / 2.2 : 0.5))))
                let shouldAppend: Bool
                if let prev = pts.last {
                    shouldAppend = abs(prev[0] - lx) > 0.05 || abs(prev[1] - ly) > 0.05
                } else {
                    shouldAppend = true
                }
                if shouldAppend {
                    pts.append([lx, ly, p])
                    minSizeSum += min(lastPt.size.width, lastPt.size.height)
                    sizeCount += 1
                }
            }

            guard !pts.isEmpty else { return nil }
            if pts.count == 1, let only = pts.first {
                pts.append([round1(only[0] + 0.2), only[1], only[2]])
            }

            let isHighlighter = stroke.ink.inkType == .marker
            let hex = hexString(from: stroke.ink.color)
            let logicalWidth: Double
            if let registered = registeredLogicalWidth(for: stroke) {
                logicalWidth = registered * Double(revealWidthScale)
            } else {
                let avgMinSize = sizeCount > 0 ? (minSizeSum / CGFloat(sizeCount)) : 4.0
                let fallbackCalibration: CGFloat = isHighlighter ? 1.0 : 0.42
                logicalWidth = Double(avgMinSize * uniformScale * fallbackCalibration * revealWidthScale)
            }
            let clampedWidth = isHighlighter
                ? max(6.0, min(52.0, logicalWidth))
                : max(1.0, min(22.0, logicalWidth))

            return VectorStroke(
                id: "pk_\(idx)_\(pts.count)_\(Int(pts[0][0]))",
                tool: isHighlighter ? "highlighter" : "pen",
                color: hex,
                size: round1(clampedWidth),
                points: pts
            )
        }
    }

    /// Reconstructs a canonical `1280×720` `PKDrawing` from remote `"pen"` / `"highlighter"` `VectorStroke`s
    /// (e.g., when hydrating in-session strokes from `sync_full`).
    static func fromVectorStrokes(
        _ strokes: [VectorStroke],
        slideRect: NormalizedSlideRect = .full
    ) -> PKDrawing {
        let revealWidthScale = slideRect.isValid ? slideRect.width : 1.0
        var pkStrokes: [PKStroke] = []
        pkStrokes.reserveCapacity(strokes.count)
        let baseDate = widthRegistry.nextSyntheticBaseDate(forStrokeCount: strokes.count)

        for (idx, stroke) in strokes.enumerated() {
            guard stroke.tool == "pen" || stroke.tool == "highlighter" else { continue }
            guard !stroke.points.isEmpty else { continue }

            let isHighlighter = (stroke.tool == "highlighter")
            let baseColor = uiColor(fromHex: stroke.color)
            let ink = PKInk(
                isHighlighter ? .marker : .pen,
                color: isHighlighter ? baseColor.withAlphaComponent(0.36) : baseColor
            )
            let rawWidth = CGFloat(stroke.size) * revealWidthScale
            let width = isHighlighter
                ? max(6.0, min(52.0, rawWidth))
                : max(1.0, min(22.0, rawWidth))

            var controlPoints: [PKStrokePoint] = []
            controlPoints.reserveCapacity(max(2, stroke.points.count))
            for (i, pt) in stroke.points.enumerated() where pt.count >= 2 {
                let stagePt = slideRect.revealToStage(CGPoint(x: pt[0], y: pt[1]))
                let pressure = pt.count >= 3 ? CGFloat(max(0.15, min(1.0, pt[2]))) : 0.5
                controlPoints.append(
                    PKStrokePoint(
                        location: stagePt,
                        timeOffset: TimeInterval(i) * 0.008,
                        size: CGSize(width: width, height: width),
                        opacity: 1.0,
                        force: pressure * 1.5,
                        azimuth: 0,
                        altitude: .pi / 2
                    )
                )
            }
            guard !controlPoints.isEmpty else { continue }
            if controlPoints.count == 1, let only = controlPoints.first {
                controlPoints.append(
                    PKStrokePoint(
                        location: CGPoint(x: only.location.x + 0.5, y: only.location.y),
                        timeOffset: 0.008,
                        size: only.size,
                        opacity: only.opacity,
                        force: only.force,
                        azimuth: only.azimuth,
                        altitude: only.altitude
                    )
                )
            }

            let creationDate = baseDate.addingTimeInterval(Double(idx) * 0.0001)
            let path = PKStrokePath(controlPoints: controlPoints, creationDate: creationDate)
            let pkStroke = PKStroke(ink: ink, path: path)
            registerLogicalWidth(width, for: pkStroke)
            pkStrokes.append(pkStroke)
        }

        return PKDrawing(strokes: pkStrokes)
    }

    static func uiColor(fromHex hex: String) -> UIColor {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&int)
        if cleaned.count == 6 {
            return UIColor(
                red: CGFloat((int >> 16) & 0xFF) / 255.0,
                green: CGFloat((int >> 8) & 0xFF) / 255.0,
                blue: CGFloat(int & 0xFF) / 255.0,
                alpha: 1.0
            )
        }
        return UIColor(red: 0xF0 / 255.0, green: 0x65 / 255.0, blue: 0x5B / 255.0, alpha: 1.0)
    }

    /// Transforms a `PKDrawing` from view-coordinate size into canonical `1280×720` space.
    static func normalize(_ drawing: PKDrawing, from viewSize: CGSize) -> PKDrawing {
        guard viewSize.width > 10, viewSize.height > 10 else { return drawing }
        let sx = SlidePadConstants.logicalWidth / viewSize.width
        let sy = SlidePadConstants.logicalHeight / viewSize.height
        if abs(sx - 1) < 0.0005 && abs(sy - 1) < 0.0005 { return drawing }
        return drawing.transformed(using: CGAffineTransform(scaleX: sx, y: sy))
    }

    /// Transforms a canonical `1280×720` `PKDrawing` into view-coordinate size for crisp rendering.
    static func denormalize(_ canonicalDrawing: PKDrawing, to viewSize: CGSize) -> PKDrawing {
        guard viewSize.width > 10, viewSize.height > 10 else { return canonicalDrawing }
        let sx = viewSize.width / SlidePadConstants.logicalWidth
        let sy = viewSize.height / SlidePadConstants.logicalHeight
        if abs(sx - 1) < 0.0005 && abs(sy - 1) < 0.0005 { return canonicalDrawing }
        return canonicalDrawing.transformed(using: CGAffineTransform(scaleX: sx, y: sy))
    }

    static func hexString(from color: UIColor) -> String {
        var r: CGFloat = 1
        var g: CGFloat = 0.3
        var b: CGFloat = 0.3
        var a: CGFloat = 1
        if !color.getRed(&r, green: &g, blue: &b, alpha: &a) {
            var white: CGFloat = 1
            if color.getWhite(&white, alpha: &a) {
                r = white; g = white; b = white
            }
        }
        return String(format: "#%02X%02X%02X", Int(round(r * 255)), Int(round(g * 255)), Int(round(b * 255)))
    }

    private static func round1(_ v: Double) -> Double { (v * 10).rounded() / 10 }
    private static func round2(_ v: Double) -> Double { (v * 100).rounded() / 100 }
}
