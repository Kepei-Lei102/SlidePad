import AppKit
import CoreGraphics
import Foundation
import PDFKit

private let LOGICAL_W: CGFloat = 1280.0
private let LOGICAL_H: CGFloat = 720.0

struct AnyDecodableSkip: Decodable {
    init(from decoder: Decoder) throws {
        if var unkeyed = try? decoder.unkeyedContainer() {
            while !unkeyed.isAtEnd {
                _ = try? unkeyed.decode(AnyDecodableSkip.self)
            }
        } else if let keyed = try? decoder.container(keyedBy: DynamicCodingKey.self) {
            for key in keyed.allKeys {
                _ = try? keyed.decode(AnyDecodableSkip.self, forKey: key)
            }
        } else if let single = try? decoder.singleValueContainer() {
            if single.decodeNil() { return }
            if (try? single.decode(Bool.self)) != nil { return }
            if (try? single.decode(Double.self)) != nil { return }
            if (try? single.decode(String.self)) != nil { return }
        }
    }
}

struct DynamicCodingKey: CodingKey {
    var stringValue: String
    var intValue: Int?
    init?(stringValue: String) { self.stringValue = stringValue; self.intValue = nil }
    init?(intValue: Int) { self.stringValue = String(intValue); self.intValue = intValue }
}

struct LossyArray<Element: Decodable>: Decodable {
    let elements: [Element]

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var result: [Element] = []
        while !container.isAtEnd {
            if let item = try? container.decode(Element.self) {
                result.append(item)
            } else {
                _ = try? container.decode(AnyDecodableSkip.self)
            }
        }
        self.elements = result
    }
}

struct ExportManifest: Decodable {
    let title: String?
    let sourcePdfPath: String?
    let pages: [ExportPage]
}

struct ExportPage: Decodable {
    let kind: String
    let pdfPageIndex: Int?
    let label: String?
    let boardStyle: String?
    let strokes: [ExportStroke]?
    let diagrams: [ExportDiagram]?
    let cards: [ExportCard]?

    enum CodingKeys: String, CodingKey {
        case kind, pdfPageIndex, label, boardStyle, strokes, diagrams, cards
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.kind = (try? c.decode(String.self, forKey: .kind)) ?? "slide"
        self.pdfPageIndex = try? c.decode(Int.self, forKey: .pdfPageIndex)
        self.label = try? c.decode(String.self, forKey: .label)
        self.boardStyle = try? c.decode(String.self, forKey: .boardStyle)
        self.strokes = (try? c.decode(LossyArray<ExportStroke>.self, forKey: .strokes))?.elements
        self.diagrams = (try? c.decode(LossyArray<ExportDiagram>.self, forKey: .diagrams))?.elements
        self.cards = (try? c.decode(LossyArray<ExportCard>.self, forKey: .cards))?.elements
    }
}

struct ExportStroke: Decodable {
    let id: String?
    let tool: String?
    let color: String?
    let size: Double?
    let points: [[Double]]?
}

struct ExportDiagram: Decodable {
    let id: String?
    let tool: String?
    let kind: String?
    let type: String?
    let color: String?
    let size: Double?
    let lineWidth: Double?
    let points: [[Double]]?
    let x: Double?
    let y: Double?
    let w: Double?
    let h: Double?
    let x1: Double?
    let y1: Double?
    let x2: Double?
    let y2: Double?
    let label: String?
    let items: [String]?
    let rows: Int?
    let cols: Int?
}

struct ExportCard: Decodable {
    let id: String?
    let kind: String?
    let title: String?
    let content: String?
    let x: Double?
    let y: Double?
    let w: Double?
    let theme: String?
    let published: Bool?
}

private func fail(_ message: String, code: Int32 = 1) -> Never {
    if let data = (message + "\n").data(using: .utf8) {
        FileHandle.standardError.write(data)
    }
    exit(code)
}

private func srgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> NSColor {
    return NSColor(srgbRed: r, green: g, blue: b, alpha: a)
}

private func parseHexColor(_ raw: String?, fallback: NSColor = NSColor(srgbRed: 21/255.0, green: 27/255.0, blue: 60/255.0, alpha: 1.0)) -> NSColor {
    guard var s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else {
        return fallback
    }
    if s.hasPrefix("#") {
        s.removeFirst()
    }
    var hex: UInt64 = 0
    guard Scanner(string: s).scanHexInt64(&hex) else {
        return fallback
    }
    switch s.count {
    case 3:
        let r = CGFloat((hex >> 8) & 0xF) / 15.0
        let g = CGFloat((hex >> 4) & 0xF) / 15.0
        let b = CGFloat(hex & 0xF) / 15.0
        return NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
    case 6:
        let r = CGFloat((hex >> 16) & 0xFF) / 255.0
        let g = CGFloat((hex >> 8) & 0xFF) / 255.0
        let b = CGFloat(hex & 0xFF) / 255.0
        return NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
    case 8:
        let r = CGFloat((hex >> 24) & 0xFF) / 255.0
        let g = CGFloat((hex >> 16) & 0xFF) / 255.0
        let b = CGFloat((hex >> 8) & 0xFF) / 255.0
        let a = CGFloat(hex & 0xFF) / 255.0
        return NSColor(srgbRed: r, green: g, blue: b, alpha: a)
    default:
        return fallback
    }
}

private func effectivePageSize(for page: PDFPage) -> (width: CGFloat, height: CGFloat) {
    let box = page.bounds(for: .cropBox)
    let rot = ((page.rotation % 360) + 360) % 360
    let swapped = (rot == 90 || rot == 270)
    let rawW = swapped ? box.height : box.width
    let rawH = swapped ? box.width : box.height
    return (max(1.0, rawW), max(1.0, rawH))
}

private func drawText(
    _ text: String,
    in rect: CGRect,
    font: NSFont,
    color: NSColor,
    alignment: NSTextAlignment = .left,
    lineSpacing: CGFloat = 2.5
) {
    let para = NSMutableParagraphStyle()
    para.alignment = alignment
    para.lineBreakMode = .byWordWrapping
    para.lineSpacing = lineSpacing
    let attrs: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: color,
        .paragraphStyle: para,
    ]
    let attrStr = NSAttributedString(string: text, attributes: attrs)
    attrStr.draw(with: rect, options: [.usesLineFragmentOrigin, .usesFontLeading])
}

private func drawSingleLineText(
    _ text: String,
    at point: CGPoint,
    font: NSFont,
    color: NSColor,
    centeredX: Bool = false,
    baseline: Bool = false
) {
    let attrs: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: color,
    ]
    let attrStr = NSAttributedString(string: text, attributes: attrs)
    let size = attrStr.size()
    let x = centeredX ? point.x - size.width / 2.0 : point.x
    let y = baseline ? point.y - font.ascender : point.y
    attrStr.draw(at: CGPoint(x: x, y: y))
}

private func addRoundedRectPath(ctx: CGContext, rect: CGRect, radius: CGFloat) {
    let r = min(radius, rect.width / 2.0, rect.height / 2.0)
    let path = CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
    ctx.addPath(path)
}

private func drawBoardBackground(ctx: CGContext, style: String, pageW: CGFloat, pageH: CGFloat) {
    let clean = style.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    switch clean {
    case "dark":
        ctx.setFillColor(srgb(21.0/255.0, 27.0/255.0, 60.0/255.0, 1.0).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: pageW, height: pageH))
        // Subtle offset dot matrix matching SlidePad dark board (#151B3C)
        ctx.setFillColor(srgb(1.0, 1.0, 1.0, 0.15).cgColor)
        let step: CGFloat = 36.0
        let r: CGFloat = 1.25
        var y: CGFloat = step / 2.0
        while y < pageH {
            var x: CGFloat = step / 2.0
            while x < pageW {
                ctx.fillEllipse(in: CGRect(x: x - r, y: y - r, width: r * 2.0, height: r * 2.0))
                x += step
            }
            y += step
        }

    case "grid":
        ctx.setFillColor(srgb(251.0/255.0, 252.0/255.0, 254.0/255.0, 1.0).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: pageW, height: pageH))
        let minor: CGFloat = 32.0
        let major: CGFloat = 160.0

        // Minor grid lines
        ctx.saveGState()
        ctx.setStrokeColor(srgb(21.0/255.0, 27.0/255.0, 60.0/255.0, 0.085).cgColor)
        ctx.setLineWidth(0.75)
        var x: CGFloat = minor
        while x < pageW {
            if abs(x.truncatingRemainder(dividingBy: major)) > 0.5 {
                ctx.move(to: CGPoint(x: x, y: 0))
                ctx.addLine(to: CGPoint(x: x, y: pageH))
            }
            x += minor
        }
        var y: CGFloat = minor
        while y < pageH {
            if abs(y.truncatingRemainder(dividingBy: major)) > 0.5 {
                ctx.move(to: CGPoint(x: 0, y: y))
                ctx.addLine(to: CGPoint(x: pageW, y: y))
            }
            y += minor
        }
        ctx.strokePath()

        // Major grid lines
        ctx.setStrokeColor(srgb(21.0/255.0, 27.0/255.0, 60.0/255.0, 0.18).cgColor)
        ctx.setLineWidth(1.0)
        x = major
        while x < pageW {
            ctx.move(to: CGPoint(x: x, y: 0))
            ctx.addLine(to: CGPoint(x: x, y: pageH))
            x += major
        }
        y = major
        while y < pageH {
            ctx.move(to: CGPoint(x: 0, y: y))
            ctx.addLine(to: CGPoint(x: pageW, y: y))
            y += major
        }
        ctx.strokePath()
        ctx.restoreGState()

    case "dots":
        ctx.setFillColor(srgb(251.0/255.0, 252.0/255.0, 254.0/255.0, 1.0).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: pageW, height: pageH))
        ctx.setFillColor(srgb(21.0/255.0, 27.0/255.0, 60.0/255.0, 0.22).cgColor)
        let step: CGFloat = 36.0
        let r: CGFloat = 1.25
        var y: CGFloat = step / 2.0
        while y < pageH {
            var x: CGFloat = step / 2.0
            while x < pageW {
                ctx.fillEllipse(in: CGRect(x: x - r, y: y - r, width: r * 2.0, height: r * 2.0))
                x += step
            }
            y += step
        }

    default: // "light" / "white" (#FBFCFE)
        ctx.setFillColor(srgb(251.0/255.0, 252.0/255.0, 254.0/255.0, 1.0).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: pageW, height: pageH))
    }
}

private func drawPagePillLabel(
    ctx: CGContext,
    title: String?,
    label: String?,
    isDark: Bool,
    pageW: CGFloat
) {
    let parts = [title?.trimmingCharacters(in: .whitespacesAndNewlines),
                 label?.trimmingCharacters(in: .whitespacesAndNewlines)]
        .compactMap { ($0?.isEmpty == false) ? $0 : nil }
    guard !parts.isEmpty else { return }
    let fullText = parts.joined(separator: " · ")

    let font = NSFont.systemFont(ofSize: 12.0, weight: .semibold)
    let textColor = isDark
        ? srgb(226/255.0, 232/255.0, 240/255.0, 0.92)
        : srgb(30/255.0, 41/255.0, 59/255.0, 0.84)
    let attrs: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: textColor,
    ]
    let attrStr = NSAttributedString(string: fullText, attributes: attrs)
    let textSize = attrStr.size()
    let padX: CGFloat = 12.0
    let padY: CGFloat = 5.0
    let pillW = min(pageW - 40.0, textSize.width + padX * 2.0)
    let pillH = textSize.height + padY * 2.0
    let pillRect = CGRect(x: pageW - pillW - 18.0, y: 14.0, width: pillW, height: pillH)

    ctx.saveGState()
    addRoundedRectPath(ctx: ctx, rect: pillRect, radius: pillH / 2.0)
    if isDark {
        ctx.setFillColor(red: 30/255.0, green: 41/255.0, blue: 59/255.0, alpha: 0.82)
        ctx.setStrokeColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.16)
    } else {
        ctx.setFillColor(red: 241/255.0, green: 245/255.0, blue: 249/255.0, alpha: 0.90)
        ctx.setStrokeColor(red: 15/255.0, green: 23/255.0, blue: 42/255.0, alpha: 0.10)
    }
    ctx.setLineWidth(1.0)
    ctx.drawPath(using: .fillStroke)
    ctx.restoreGState()

    let textRect = CGRect(
        x: pillRect.minX + padX,
        y: pillRect.minY + padY,
        width: pillRect.width - padX * 2.0,
        height: pillRect.height - padY * 2.0
    )
    attrStr.draw(in: textRect)
}

private let diagramToolNames: Set<String> = [
    "rect", "circle", "ellipse", "triangle", "line", "dashed_line",
    "arrow", "doublearrow", "axes", "number_line", "polar",
    "bits8", "array", "truthtable", "table",
    "tree", "stack", "queue", "node", "node_circle", "node_linked",
]

private func drawArrowhead(ctx: CGContext, tip: CGPoint, from: CGPoint, headLen: CGFloat, color: CGColor) {
    let dx = tip.x - from.x
    let dy = tip.y - from.y
    let len = hypot(dx, dy)
    guard len > 2.0 else { return }
    let angle = atan2(dy, dx)
    let p1 = CGPoint(
        x: tip.x - headLen * cos(angle - .pi / 6.0),
        y: tip.y - headLen * sin(angle - .pi / 6.0)
    )
    let p2 = CGPoint(
        x: tip.x - headLen * cos(angle + .pi / 6.0),
        y: tip.y - headLen * sin(angle + .pi / 6.0)
    )
    ctx.saveGState()
    ctx.setFillColor(color)
    ctx.beginPath()
    ctx.move(to: tip)
    ctx.addLine(to: p1)
    ctx.addLine(to: p2)
    ctx.closePath()
    ctx.fillPath()
    ctx.restoreGState()
}

private func drawDiagramShape(
    ctx: CGContext,
    toolRaw: String,
    p0: CGPoint,
    p1: CGPoint,
    color: NSColor,
    lw: CGFloat,
    sx: CGFloat,
    sy: CGFloat,
    ws: CGFloat,
    label: String? = nil,
    items: [String]? = nil,
    rowsOpt: Int? = nil,
    colsOpt: Int? = nil
) {
    guard p0.x.isFinite, p0.y.isFinite, p1.x.isFinite, p1.y.isFinite, lw.isFinite else { return }
    let tool = toolRaw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let cgColor = color.cgColor
    let x = min(p0.x, p1.x)
    let y = min(p0.y, p1.y)
    let w = max(12.0 * ws, abs(p1.x - p0.x))
    let h = max(12.0 * ws, abs(p1.y - p0.y))
    let clampedItems = items.map { Array($0.prefix(64)) }

    ctx.saveGState()
    ctx.setStrokeColor(cgColor)
    ctx.setFillColor(cgColor)
    ctx.setLineWidth(lw)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)

    switch tool {
    case "line":
        ctx.beginPath()
        ctx.move(to: p0)
        ctx.addLine(to: p1)
        ctx.strokePath()

    case "dashed_line":
        ctx.setLineDash(phase: 0, lengths: [10.0 * ws, 7.0 * ws])
        ctx.beginPath()
        ctx.move(to: p0)
        ctx.addLine(to: p1)
        ctx.strokePath()

    case "arrow":
        ctx.beginPath()
        ctx.move(to: p0)
        ctx.addLine(to: p1)
        ctx.strokePath()
        drawArrowhead(ctx: ctx, tip: p1, from: p0, headLen: max(12.0 * ws, lw * 4.2), color: cgColor)

    case "doublearrow":
        ctx.beginPath()
        ctx.move(to: p0)
        ctx.addLine(to: p1)
        ctx.strokePath()
        let hl = max(12.0 * ws, lw * 4.2)
        drawArrowhead(ctx: ctx, tip: p1, from: p0, headLen: hl, color: cgColor)
        drawArrowhead(ctx: ctx, tip: p0, from: p1, headLen: hl, color: cgColor)

    case "rect":
        let rad = min(8.0 * ws, w / 4.0, h / 4.0)
        addRoundedRectPath(ctx: ctx, rect: CGRect(x: x, y: y, width: w, height: h), radius: rad)
        ctx.strokePath()
        if let label, !label.isEmpty {
            let font = NSFont.systemFont(ofSize: max(11.0, 14.0 * ws), weight: .semibold)
            drawSingleLineText(label, at: CGPoint(x: x + w / 2.0, y: y + h / 2.0 - 8.0 * ws), font: font, color: color, centeredX: true)
        }

    case "circle", "ellipse":
        let rect = CGRect(x: x, y: y, width: w, height: h)
        ctx.strokeEllipse(in: rect)
        if let label, !label.isEmpty {
            let font = NSFont.systemFont(ofSize: max(11.0, 14.0 * ws), weight: .semibold)
            drawSingleLineText(label, at: CGPoint(x: rect.midX, y: rect.midY - 8.0 * ws), font: font, color: color, centeredX: true)
        }

    case "triangle":
        ctx.beginPath()
        ctx.move(to: CGPoint(x: x, y: y))
        ctx.addLine(to: CGPoint(x: x, y: y + h))
        ctx.addLine(to: CGPoint(x: x + w, y: y + h))
        ctx.closePath()
        ctx.strokePath()
        let sq = min(18.0 * ws, w * 0.2, h * 0.2)
        ctx.setLineWidth(lw * 0.8)
        ctx.beginPath()
        ctx.move(to: CGPoint(x: x, y: y + h - sq))
        ctx.addLine(to: CGPoint(x: x + sq, y: y + h - sq))
        ctx.addLine(to: CGPoint(x: x + sq, y: y + h))
        ctx.strokePath()

    case "axes":
        // Unified Math Diagram Suite: 4-quadrant centered coordinate axes locked to 32px grid
        let ox = x + w / 2.0
        let oy = y + h / 2.0
        let stepX = 32.0 * sx
        let stepY = 32.0 * sy
        let pad = 8.0 * ws
        let maxKx = stepX > 0.5 ? max(0, Int(floor((w / 2.0 - pad) / stepX))) : 0
        let maxKy = stepY > 0.5 ? max(0, Int(floor((h / 2.0 - pad) / stepY))) : 0

        if maxKx > 0 {
            for k in -maxKx...maxKx where k != 0 {
                let gx = ox + CGFloat(k) * stepX
                let isMajor = abs(k) % 5 == 0
                ctx.saveGState()
                ctx.setAlpha(isMajor ? 0.32 : 0.18)
                ctx.setLineWidth((isMajor ? 1.3 : 1.0) * ws)
                ctx.beginPath()
                ctx.move(to: CGPoint(x: gx, y: y + 6.0 * ws))
                ctx.addLine(to: CGPoint(x: gx, y: y + h - 6.0 * ws))
                ctx.strokePath()
                ctx.restoreGState()
            }
        }
        if maxKy > 0 {
            for k in -maxKy...maxKy where k != 0 {
                let gy = oy + CGFloat(k) * stepY
                let isMajor = abs(k) % 5 == 0
                ctx.saveGState()
                ctx.setAlpha(isMajor ? 0.32 : 0.18)
                ctx.setLineWidth((isMajor ? 1.3 : 1.0) * ws)
                ctx.beginPath()
                ctx.move(to: CGPoint(x: x + 6.0 * ws, y: gy))
                ctx.addLine(to: CGPoint(x: x + w - 6.0 * ws, y: gy))
                ctx.strokePath()
                ctx.restoreGState()
            }
        }

        // Main axes lines
        ctx.beginPath()
        ctx.move(to: CGPoint(x: x, y: oy))
        ctx.addLine(to: CGPoint(x: x + w, y: oy))
        ctx.move(to: CGPoint(x: ox, y: y + h))
        ctx.addLine(to: CGPoint(x: ox, y: y))
        ctx.strokePath()

        // Perpendicular axis ticks
        ctx.saveGState()
        ctx.setLineWidth(max(1.2 * ws, lw * 0.8))
        if maxKx > 0 {
            for k in -maxKx...maxKx where k != 0 {
                let gx = ox + CGFloat(k) * stepX
                let tick = (abs(k) % 5 == 0 ? 5.5 : 3.5) * ws
                ctx.beginPath()
                ctx.move(to: CGPoint(x: gx, y: oy - tick))
                ctx.addLine(to: CGPoint(x: gx, y: oy + tick))
                ctx.strokePath()
            }
        }
        if maxKy > 0 {
            for k in -maxKy...maxKy where k != 0 {
                let gy = oy + CGFloat(k) * stepY
                let tick = (abs(k) % 5 == 0 ? 5.5 : 3.5) * ws
                ctx.beginPath()
                ctx.move(to: CGPoint(x: ox - tick, y: gy))
                ctx.addLine(to: CGPoint(x: ox + tick, y: gy))
                ctx.strokePath()
            }
        }
        ctx.restoreGState()

        // Arrowheads at +x and +y
        ctx.beginPath()
        ctx.move(to: CGPoint(x: x + w, y: oy))
        ctx.addLine(to: CGPoint(x: x + w - 11.0 * ws, y: oy - 5.0 * ws))
        ctx.addLine(to: CGPoint(x: x + w - 11.0 * ws, y: oy + 5.0 * ws))
        ctx.closePath()
        ctx.fillPath()

        ctx.beginPath()
        ctx.move(to: CGPoint(x: ox, y: y))
        ctx.addLine(to: CGPoint(x: ox - 5.0 * ws, y: y + 11.0 * ws))
        ctx.addLine(to: CGPoint(x: ox + 5.0 * ws, y: y + 11.0 * ws))
        ctx.closePath()
        ctx.fillPath()

        let axisFont = NSFont(name: "Georgia-Bold", size: max(10.0, 15.0 * ws)) ?? NSFont.boldSystemFont(ofSize: max(10.0, 15.0 * ws))
        drawSingleLineText("x", at: CGPoint(x: x + w - 11.0 * ws, y: oy + 16.0 * ws), font: axisFont, color: color, baseline: true)
        drawSingleLineText("y", at: CGPoint(x: ox + 13.0 * ws, y: y + 11.0 * ws), font: axisFont, color: color, baseline: true)
        drawSingleLineText("O", at: CGPoint(x: ox - 13.0 * ws, y: oy + 14.0 * ws), font: axisFont, color: color, baseline: true)

        if maxKx >= 1 && ox + stepX < x + w - 18.0 * ws {
            let unitFont = NSFont.monospacedSystemFont(ofSize: max(8.5, 11.0 * ws), weight: .bold)
            let unitColor = color.withAlphaComponent(0.72)
            drawSingleLineText("1", at: CGPoint(x: ox + stepX, y: oy + 13.0 * ws), font: unitFont, color: unitColor, centeredX: true, baseline: true)
        }

    case "number_line":
        // Unified Math Diagram Suite: Centered directed number line locked to 32px unit ticks
        let oy = (p0.y + p1.y) / 2.0
        let midX = (p0.x + p1.x) / 2.0
        let spanW = max(128.0 * sx, abs(p1.x - p0.x))
        let xMin = midX - spanW / 2.0
        let xMax = midX + spanW / 2.0
        let ox = (xMin + xMax) / 2.0
        let stepX = 32.0 * sx
        let maxK = stepX > 0.5 ? max(1, Int(floor((xMax - 18.0 * ws - ox) / stepX))) : 1
        let totalUnits = 2 * maxK

        // Directed baseline
        ctx.beginPath()
        ctx.move(to: CGPoint(x: xMin, y: oy))
        ctx.addLine(to: CGPoint(x: xMax, y: oy))
        ctx.strokePath()

        // Right arrowhead (12*ws x 5.5*ws)
        ctx.beginPath()
        ctx.move(to: CGPoint(x: xMax, y: oy))
        ctx.addLine(to: CGPoint(x: xMax - 12.0 * ws, y: oy - 5.5 * ws))
        ctx.addLine(to: CGPoint(x: xMax - 12.0 * ws, y: oy + 5.5 * ws))
        ctx.closePath()
        ctx.fillPath()

        // Subtle half-unit ticks when total visible units <= 8
        if totalUnits <= 8 {
            ctx.saveGState()
            ctx.setAlpha(0.45)
            ctx.setLineWidth(max(1.0 * ws, lw * 0.72))
            for k in -maxK..<maxK {
                let hx = ox + (CGFloat(k) + 0.5) * stepX
                if hx > xMin + 6.0 * ws && hx < xMax - 16.0 * ws {
                    ctx.beginPath()
                    ctx.move(to: CGPoint(x: hx, y: oy - 2.4 * ws))
                    ctx.addLine(to: CGPoint(x: hx, y: oy + 2.4 * ws))
                    ctx.strokePath()
                }
            }
            ctx.restoreGState()
        }

        // Integer ticks + tall 0 tick + solid origin dot
        ctx.saveGState()
        ctx.setLineWidth(max(1.3 * ws, lw * 0.85))
        for k in -maxK...maxK {
            let tx = ox + CGFloat(k) * stepX
            let halfH: CGFloat = (k == 0) ? 8.5 * ws : ((abs(k) % 5 == 0 ? 8.0 : 5.0) * ws)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: tx, y: oy - halfH))
            ctx.addLine(to: CGPoint(x: tx, y: oy + halfH))
            ctx.strokePath()
        }
        ctx.restoreGState()

        let dotR = 2.6 * ws
        ctx.fillEllipse(in: CGRect(x: ox - dotR, y: oy - dotR, width: dotR * 2.0, height: dotR * 2.0))

        // Monospaced bold integer labels below baseline
        let labelStep = totalUnits <= 14 ? 1 : 2
        let numFont = NSFont.monospacedSystemFont(ofSize: max(9.0, 12.0 * ws), weight: .bold)
        for k in -maxK...maxK {
            if k != 0 && abs(k) % labelStep != 0 { continue }
            let tx = ox + CGFloat(k) * stepX
            drawSingleLineText(String(k), at: CGPoint(x: tx, y: oy + 17.0 * ws), font: numFont, color: color, centeredX: true, baseline: true)
        }

    case "polar":
        // Unified Math Diagram Suite: Strictly circular polar grid locked to 32px unit radius
        let ox = x + w / 2.0
        let oy = y + h / 2.0
        let unitR = 32.0 * min(sx, sy)
        let maxR = max(12.0 * ws, min(w, h) / 2.0 - 10.0 * ws)
        let numCircles = unitR > 0.5 ? Int(floor(maxR / unitR)) : 0

        if numCircles >= 1 {
            for k in 1...numCircles {
                let r = CGFloat(k) * unitR
                let isMajor = (k % 5 == 0) || (k == numCircles)
                ctx.saveGState()
                ctx.setAlpha(isMajor ? 0.40 : 0.24)
                ctx.setLineWidth((isMajor ? 1.25 : 1.0) * ws)
                ctx.strokeEllipse(in: CGRect(x: ox - r, y: oy - r, width: r * 2.0, height: r * 2.0))
                ctx.restoreGState()
            }
        } else {
            ctx.saveGState()
            ctx.setAlpha(0.36)
            ctx.setLineWidth(1.1 * ws)
            ctx.strokeEllipse(in: CGRect(x: ox - maxR, y: oy - maxR, width: maxR * 2.0, height: maxR * 2.0))
            ctx.restoreGState()
        }

        // 11 secondary 30-deg rays starting at r = 0.35 * unitR (clean pole center)
        let rayStartR = min(0.35 * unitR, maxR * 0.45)
        for deg in stride(from: 30, to: 360, by: 30) {
            let rad = -CGFloat(deg) * .pi / 180.0
            let cosA = cos(rad)
            let sinA = sin(rad)
            let isCardinal = (deg % 90 == 0)
            ctx.saveGState()
            ctx.setAlpha(isCardinal ? 0.34 : 0.18)
            ctx.setLineWidth((isCardinal ? 1.15 : 0.95) * ws)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: ox + rayStartR * cosA, y: oy + rayStartR * sinA))
            ctx.addLine(to: CGPoint(x: ox + maxR * cosA, y: oy + maxR * sinA))
            ctx.strokePath()
            ctx.restoreGState()
        }

        // 45-deg outer-rim ticks
        ctx.saveGState()
        ctx.setAlpha(0.38)
        ctx.setLineWidth(1.1 * ws)
        let rIn = max(0.0, maxR - 6.0 * ws)
        let rOut = maxR + 3.0 * ws
        for deg in [45, 135, 225, 315] {
            let rad = -CGFloat(deg) * .pi / 180.0
            let cosA = cos(rad)
            let sinA = sin(rad)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: ox + rIn * cosA, y: oy + rIn * sinA))
            ctx.addLine(to: CGPoint(x: ox + rOut * cosA, y: oy + rOut * sinA))
            ctx.strokePath()
        }
        ctx.restoreGState()

        // Primary polar axis Ox (theta = 0) at 100% opacity + filled arrowhead + pole dot
        let axisEndX = ox + maxR + 10.0 * ws
        ctx.beginPath()
        ctx.move(to: CGPoint(x: ox, y: oy))
        ctx.addLine(to: CGPoint(x: axisEndX, y: oy))
        ctx.strokePath()

        ctx.beginPath()
        ctx.move(to: CGPoint(x: axisEndX, y: oy))
        ctx.addLine(to: CGPoint(x: axisEndX - 11.0 * ws, y: oy - 4.8 * ws))
        ctx.addLine(to: CGPoint(x: axisEndX - 11.0 * ws, y: oy + 4.8 * ws))
        ctx.closePath()
        ctx.fillPath()

        let poleR = 2.8 * ws
        ctx.fillEllipse(in: CGRect(x: ox - poleR, y: oy - poleR, width: poleR * 2.0, height: poleR * 2.0))

        // Labels: O, x, subtle radius markers "1", "2"
        let polarFont = NSFont(name: "Georgia-Bold", size: max(10.0, 15.0 * ws)) ?? NSFont.boldSystemFont(ofSize: max(10.0, 15.0 * ws))
        drawSingleLineText("O", at: CGPoint(x: ox - 13.0 * ws, y: oy + 14.0 * ws), font: polarFont, color: color, baseline: true)
        drawSingleLineText("x", at: CGPoint(x: ox + maxR + 6.0 * ws, y: oy + 16.0 * ws), font: polarFont, color: color, baseline: true)
        let radFont = NSFont.monospacedSystemFont(ofSize: max(8.5, 11.0 * ws), weight: .bold)
        let radColor = color.withAlphaComponent(0.72)
        for k in [1, 2] {
            if k <= numCircles && ox + CGFloat(k) * unitR < axisEndX - 14.0 * ws {
                drawSingleLineText(String(k), at: CGPoint(x: ox + CGFloat(k) * unitR, y: oy + 13.0 * ws), font: radFont, color: radColor, centeredX: true, baseline: true)
            }
        }

    case "bits8", "array":
        let labels: [String]
        if tool == "bits8" {
            labels = ["128", "64", "32", "16", "8", "4", "2", "1"]
        } else if let clampedItems, !clampedItems.isEmpty {
            labels = (0..<clampedItems.count).map { String($0) }
        } else {
            labels = ["0", "1", "2", "3", "4", "5", "6", "7"]
        }
        let cols = max(1, min(64, labels.count))
        let cw = w / CGFloat(cols)
        let headerH = 22.0 * ws
        let boxTop = y + headerH
        let boxH = max(24.0 * ws, h - headerH)

        ctx.saveGState()
        ctx.setAlpha(0.10)
        ctx.fill(CGRect(x: x, y: y, width: w, height: headerH))
        ctx.restoreGState()

        ctx.stroke(CGRect(x: x, y: boxTop, width: w, height: boxH))
        let monoFont = NSFont.monospacedSystemFont(ofSize: max(9.5, 13.0 * ws), weight: .bold)
        let valFont = NSFont.systemFont(ofSize: max(10.0, 13.0 * ws), weight: .semibold)
        for i in 0..<cols {
            let cx = x + CGFloat(i) * cw
            if i > 0 {
                ctx.beginPath()
                ctx.move(to: CGPoint(x: cx, y: boxTop))
                ctx.addLine(to: CGPoint(x: cx, y: boxTop + boxH))
                ctx.strokePath()
            }
            drawSingleLineText(labels[i], at: CGPoint(x: cx + cw / 2.0, y: y + 3.0 * ws), font: monoFont, color: color, centeredX: true)
            if let clampedItems, i < clampedItems.count {
                drawSingleLineText(clampedItems[i], at: CGPoint(x: cx + cw / 2.0, y: boxTop + boxH / 2.0 - 7.0 * ws), font: valFont, color: color, centeredX: true)
            }
        }

    case "truthtable", "table":
        let cols = max(2, min(64, colsOpt ?? 4))
        let rows = max(2, min(64, rowsOpt ?? 5))
        let cw = w / CGFloat(cols)
        let rh = h / CGFloat(rows)
        ctx.saveGState()
        ctx.setAlpha(0.12)
        ctx.fill(CGRect(x: x, y: y, width: w, height: rh))
        ctx.restoreGState()
        ctx.stroke(CGRect(x: x, y: y, width: w, height: h))
        for c in 1..<cols {
            ctx.beginPath()
            ctx.move(to: CGPoint(x: x + CGFloat(c) * cw, y: y))
            ctx.addLine(to: CGPoint(x: x + CGFloat(c) * cw, y: y + h))
            ctx.strokePath()
        }
        for r in 1..<rows {
            ctx.saveGState()
            ctx.setLineWidth(r == 1 ? lw * 1.7 : lw * 0.85)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: x, y: y + CGFloat(r) * rh))
            ctx.addLine(to: CGPoint(x: x + w, y: y + CGFloat(r) * rh))
            ctx.strokePath()
            ctx.restoreGState()
        }

    case "node", "node_circle":
        let cx = (p0.x + p1.x) / 2.0
        let cy = (p0.y + p1.y) / 2.0
        let rad = max(16.0 * ws, min(w, h) / 2.0)
        let circleRect = CGRect(x: cx - rad, y: cy - rad, width: rad * 2.0, height: rad * 2.0)
        ctx.saveGState()
        ctx.setAlpha(0.10)
        ctx.fillEllipse(in: circleRect)
        ctx.restoreGState()
        ctx.strokeEllipse(in: circleRect)
        if let label, !label.isEmpty {
            let font = NSFont.systemFont(ofSize: max(11.0, 14.0 * ws), weight: .bold)
            drawSingleLineText(label, at: CGPoint(x: cx, y: cy - 8.0 * ws), font: font, color: color, centeredX: true)
        }

    case "node_linked":
        let splitX = x + w * 0.65
        ctx.saveGState()
        ctx.setAlpha(0.08)
        ctx.fill(CGRect(x: x, y: y, width: w * 0.65, height: h))
        ctx.setAlpha(0.15)
        ctx.fill(CGRect(x: splitX, y: y, width: w * 0.35, height: h))
        ctx.restoreGState()
        ctx.stroke(CGRect(x: x, y: y, width: w, height: h))
        ctx.beginPath()
        ctx.move(to: CGPoint(x: splitX, y: y))
        ctx.addLine(to: CGPoint(x: splitX, y: y + h))
        ctx.strokePath()
        let dotR = 4.0 * ws
        let dotC = CGPoint(x: splitX + (w * 0.35) / 2.0, y: y + h / 2.0)
        ctx.fillEllipse(in: CGRect(x: dotC.x - dotR, y: dotC.y - dotR, width: dotR * 2.0, height: dotR * 2.0))
        if let label, !label.isEmpty {
            let font = NSFont.systemFont(ofSize: max(10.0, 13.0 * ws), weight: .semibold)
            drawSingleLineText(label, at: CGPoint(x: x + (w * 0.65) / 2.0, y: y + h / 2.0 - 7.0 * ws), font: font, color: color, centeredX: true)
        }

    case "tree":
        let rad = max(14.0 * ws, min(w * 0.16, h * 0.20))
        let rootC = CGPoint(x: x + w / 2.0, y: y + rad + 4.0 * ws)
        let leftC = CGPoint(x: x + w * 0.25, y: y + h - rad - 4.0 * ws)
        let rightC = CGPoint(x: x + w * 0.75, y: y + h - rad - 4.0 * ws)
        for child in [leftC, rightC] {
            let dx = child.x - rootC.x
            let dy = child.y - rootC.y
            let d = max(1.0, hypot(dx, dy))
            let start = CGPoint(x: rootC.x + dx / d * rad, y: rootC.y + dy / d * rad)
            let end = CGPoint(x: child.x - dx / d * rad, y: child.y - dy / d * rad)
            ctx.beginPath()
            ctx.move(to: start)
            ctx.addLine(to: end)
            ctx.strokePath()
        }
        let centers = [rootC, leftC, rightC]
        let nodeLabels = clampedItems ?? ["R", "L", "R"]
        let font = NSFont.systemFont(ofSize: max(10.0, 13.0 * ws), weight: .bold)
        for (idx, c) in centers.enumerated() {
            let rRect = CGRect(x: c.x - rad, y: c.y - rad, width: rad * 2.0, height: rad * 2.0)
            ctx.saveGState()
            ctx.setAlpha(0.10)
            ctx.fillEllipse(in: rRect)
            ctx.restoreGState()
            ctx.strokeEllipse(in: rRect)
            if idx < nodeLabels.count {
                drawSingleLineText(nodeLabels[idx], at: CGPoint(x: c.x, y: c.y - 7.5 * ws), font: font, color: color, centeredX: true)
            }
        }

    case "stack":
        let slots = max(3, min(64, clampedItems?.count ?? 4))
        let slotH = h / CGFloat(slots)
        // Open-top U shape
        ctx.beginPath()
        ctx.move(to: CGPoint(x: x, y: y))
        ctx.addLine(to: CGPoint(x: x, y: y + h))
        ctx.addLine(to: CGPoint(x: x + w, y: y + h))
        ctx.addLine(to: CGPoint(x: x + w, y: y))
        ctx.strokePath()
        for i in 1..<slots {
            let sy = y + CGFloat(i) * slotH
            ctx.beginPath()
            ctx.move(to: CGPoint(x: x, y: sy))
            ctx.addLine(to: CGPoint(x: x + w, y: sy))
            ctx.strokePath()
        }
        let font = NSFont.monospacedSystemFont(ofSize: max(9.5, 11.5 * ws), weight: .bold)
        drawSingleLineText("TOP", at: CGPoint(x: x + w / 2.0, y: y - 16.0 * ws), font: font, color: color, centeredX: true)

    case "queue":
        let slots = max(3, min(64, clampedItems?.count ?? 5))
        let slotW = w / CGFloat(slots)
        // Open-ends horizontal tube
        ctx.beginPath()
        ctx.move(to: CGPoint(x: x, y: y))
        ctx.addLine(to: CGPoint(x: x + w, y: y))
        ctx.move(to: CGPoint(x: x, y: y + h))
        ctx.addLine(to: CGPoint(x: x + w, y: y + h))
        ctx.strokePath()
        for i in 1..<slots {
            let sx = x + CGFloat(i) * slotW
            ctx.beginPath()
            ctx.move(to: CGPoint(x: sx, y: y))
            ctx.addLine(to: CGPoint(x: sx, y: y + h))
            ctx.strokePath()
        }
        let font = NSFont.monospacedSystemFont(ofSize: max(9.5, 11.5 * ws), weight: .bold)
        drawSingleLineText("FRONT", at: CGPoint(x: x + 2.0 * ws, y: y - 16.0 * ws), font: font, color: color)
        drawSingleLineText("REAR", at: CGPoint(x: x + w - 34.0 * ws, y: y - 16.0 * ws), font: font, color: color)

    default:
        let rad = min(8.0 * ws, w / 4.0, h / 4.0)
        addRoundedRectPath(ctx: ctx, rect: CGRect(x: x, y: y, width: w, height: h), radius: rad)
        ctx.strokePath()
    }

    ctx.restoreGState()
}

private func drawStroke(ctx: CGContext, stroke: ExportStroke, pageW: CGFloat, pageH: CGFloat) {
    guard let rawPts = stroke.points, !rawPts.isEmpty else { return }
    let pts = rawPts.filter { $0.count >= 2 && $0[0].isFinite && $0[1].isFinite }
    guard !pts.isEmpty else { return }
    let sx = pageW / LOGICAL_W
    let sy = pageH / LOGICAL_H
    let ws = pageH / LOGICAL_H
    let tool = (stroke.tool ?? "pen").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let color = parseHexColor(stroke.color)

    if diagramToolNames.contains(tool), pts.count >= 2 {
        let p0 = CGPoint(x: CGFloat(pts[0][0]) * sx, y: CGFloat(pts[0][1]) * sy)
        let last = pts[pts.count - 1]
        let p1 = CGPoint(x: CGFloat(last[0]) * sx, y: CGFloat(last[1]) * sy)
        let rawSize = (stroke.size ?? 3.0).isFinite ? (stroke.size ?? 3.0) : 3.0
        let lw = max(0.5, CGFloat(rawSize)) * ws
        drawDiagramShape(ctx: ctx, toolRaw: tool, p0: p0, p1: p1, color: color, lw: lw, sx: sx, sy: sy, ws: ws)
        return
    }

    ctx.saveGState()
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)

    if tool == "highlighter" {
        let rawSize = (stroke.size ?? 24.0).isFinite ? (stroke.size ?? 24.0) : 24.0
        let lw = max(1.0, CGFloat(rawSize)) * ws
        ctx.setAlpha(0.36)
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(lw)
        ctx.beginPath()
        let first = pts[0]
        guard first.count >= 2 else { ctx.restoreGState(); return }
        ctx.move(to: CGPoint(x: CGFloat(first[0]) * sx, y: CGFloat(first[1]) * sy))
        if pts.count == 1 {
            ctx.addLine(to: CGPoint(x: CGFloat(first[0]) * sx + 0.1 * ws, y: CGFloat(first[1]) * sy))
        } else {
            for i in 1..<(pts.count - 1) {
                guard pts[i].count >= 2, pts[i + 1].count >= 2 else { continue }
                let cx = CGFloat(pts[i][0]) * sx
                let cy = CGFloat(pts[i][1]) * sy
                let mx = (cx + CGFloat(pts[i + 1][0]) * sx) / 2.0
                let my = (cy + CGFloat(pts[i + 1][1]) * sy) / 2.0
                ctx.addQuadCurve(to: CGPoint(x: mx, y: my), control: CGPoint(x: cx, y: cy))
            }
            let last = pts[pts.count - 1]
            if last.count >= 2 {
                ctx.addLine(to: CGPoint(x: CGFloat(last[0]) * sx, y: CGFloat(last[1]) * sy))
            }
        }
        ctx.strokePath()
        ctx.restoreGState()
        return
    }

    // Pen: smooth variable-pressure vector ink
    let baseSize = CGFloat(stroke.size ?? 3.4) * ws
    ctx.setStrokeColor(color.cgColor)
    ctx.setFillColor(color.cgColor)

    guard pts[0].count >= 2 else { ctx.restoreGState(); return }
    if pts.count == 1 {
        let p = pts[0].count >= 3 ? CGFloat(pts[0][2]) : 0.5
        let r = (baseSize * (0.78 + p * 0.38)) / 2.0
        let cx = CGFloat(pts[0][0]) * sx
        let cy = CGFloat(pts[0][1]) * sy
        ctx.fillEllipse(in: CGRect(x: cx - r, y: cy - r, width: r * 2.0, height: r * 2.0))
        ctx.restoreGState()
        return
    }

    let pFirst = pts[0].count >= 3 ? pts[0][2] : 0.5
    var hasPressure = false
    for i in 1..<pts.count {
        let pi = pts[i].count >= 3 ? pts[i][2] : 0.5
        if abs(pi - pFirst) > 0.03 {
            hasPressure = true
            break
        }
    }

    if !hasPressure {
        ctx.setLineWidth(baseSize)
        ctx.beginPath()
        ctx.move(to: CGPoint(x: CGFloat(pts[0][0]) * sx, y: CGFloat(pts[0][1]) * sy))
        for i in 1..<(pts.count - 1) {
            guard pts[i].count >= 2, pts[i + 1].count >= 2 else { continue }
            let cx = CGFloat(pts[i][0]) * sx
            let cy = CGFloat(pts[i][1]) * sy
            let mx = (cx + CGFloat(pts[i + 1][0]) * sx) / 2.0
            let my = (cy + CGFloat(pts[i + 1][1]) * sy) / 2.0
            ctx.addQuadCurve(to: CGPoint(x: mx, y: my), control: CGPoint(x: cx, y: cy))
        }
        let last = pts[pts.count - 1]
        if last.count >= 2 {
            ctx.addLine(to: CGPoint(x: CGFloat(last[0]) * sx, y: CGFloat(last[1]) * sy))
        }
        ctx.strokePath()
    } else {
        var prevMidX = CGFloat(pts[0][0]) * sx
        var prevMidY = CGFloat(pts[0][1]) * sy
        for i in 1..<pts.count {
            guard pts[i - 1].count >= 2, pts[i].count >= 2 else { continue }
            let prevX = CGFloat(pts[i - 1][0]) * sx
            let prevY = CGFloat(pts[i - 1][1]) * sy
            let currX = CGFloat(pts[i][0]) * sx
            let currY = CGFloat(pts[i][1]) * sy
            let midX = (i == pts.count - 1) ? currX : (prevX + currX) / 2.0
            let midY = (i == pts.count - 1) ? currY : (prevY + currY) / 2.0
            let pressure = pts[i].count >= 3 ? CGFloat(pts[i][2]) : 0.5
            ctx.setLineWidth(max(1.0 * ws, baseSize * (0.78 + pressure * 0.38)))
            ctx.beginPath()
            ctx.move(to: CGPoint(x: prevMidX, y: prevMidY))
            ctx.addQuadCurve(to: CGPoint(x: midX, y: midY), control: CGPoint(x: prevX, y: prevY))
            ctx.strokePath()
            prevMidX = midX
            prevMidY = midY
        }
    }
    ctx.restoreGState()
}

private func drawDiagram(ctx: CGContext, diag: ExportDiagram, pageW: CGFloat, pageH: CGFloat) {
    let sx = pageW / LOGICAL_W
    let sy = pageH / LOGICAL_H
    let ws = pageH / LOGICAL_H
    let tool = diag.tool ?? diag.kind ?? diag.type ?? "rect"
    let color = parseHexColor(diag.color)
    let lw = CGFloat(diag.size ?? diag.lineWidth ?? 2.8) * ws

    var p0: CGPoint?
    var p1: CGPoint?

    if let pts = diag.points, pts.count >= 2, pts[0].count >= 2, pts[pts.count - 1].count >= 2 {
        p0 = CGPoint(x: CGFloat(pts[0][0]) * sx, y: CGFloat(pts[0][1]) * sy)
        let last = pts[pts.count - 1]
        p1 = CGPoint(x: CGFloat(last[0]) * sx, y: CGFloat(last[1]) * sy)
    } else if let x1 = diag.x1, let y1 = diag.y1, let x2 = diag.x2, let y2 = diag.y2 {
        let isNorm = max(abs(x1), abs(y1), abs(x2), abs(y2)) <= 1.01
        p0 = isNorm
            ? CGPoint(x: CGFloat(x1) * pageW, y: CGFloat(y1) * pageH)
            : CGPoint(x: CGFloat(x1) * sx, y: CGFloat(y1) * sy)
        p1 = isNorm
            ? CGPoint(x: CGFloat(x2) * pageW, y: CGFloat(y2) * pageH)
            : CGPoint(x: CGFloat(x2) * sx, y: CGFloat(y2) * sy)
    } else if let x = diag.x, let y = diag.y, let w = diag.w, let h = diag.h {
        let isNorm = max(abs(x), abs(y), abs(w), abs(h)) <= 1.01
        if isNorm {
            p0 = CGPoint(x: CGFloat(x) * pageW, y: CGFloat(y) * pageH)
            p1 = CGPoint(x: CGFloat(x + w) * pageW, y: CGFloat(y + h) * pageH)
        } else {
            p0 = CGPoint(x: CGFloat(x) * sx, y: CGFloat(y) * sy)
            p1 = CGPoint(x: CGFloat(x + w) * sx, y: CGFloat(y + h) * sy)
        }
    }

    guard let start = p0, let end = p1,
          start.x.isFinite, start.y.isFinite, end.x.isFinite, end.y.isFinite else { return }
    drawDiagramShape(
        ctx: ctx,
        toolRaw: tool,
        p0: start,
        p1: end,
        color: color,
        lw: lw.isFinite ? max(0.5, lw) : 2.8 * ws,
        sx: sx,
        sy: sy,
        ws: ws,
        label: diag.label,
        items: diag.items,
        rowsOpt: diag.rows,
        colsOpt: diag.cols
    )
}

private func summarizeSvgText(_ svg: String) -> String {
    // Extract readable <text> labels if present so exported PDF cards stay crisp and readable
    guard let regex = try? NSRegularExpression(pattern: "<text\\b[^>]*>(.*?)</text>", options: [.caseInsensitive, .dotMatchesLineSeparators]) else {
        return "[SVG 矢量图示]"
    }
    let ns = svg as NSString
    let matches = regex.matches(in: svg, range: NSRange(location: 0, length: ns.length))
    var parts: [String] = []
    for m in matches where m.numberOfRanges >= 2 {
        let raw = ns.substring(with: m.range(at: 1))
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !raw.isEmpty {
            parts.append(raw)
        }
    }
    if parts.isEmpty {
        return "[SVG 矢量图示]"
    }
    return "[SVG 图示] " + parts.prefix(8).joined(separator: " · ")
}

private func drawCard(ctx: CGContext, card: ExportCard, pageW: CGFloat, pageH: CGFloat) {
    let scale = max(0.55, min(1.35, pageW / LOGICAL_W))
    let rawW = (card.w ?? 0.38).isFinite ? (card.w ?? 0.38) : 0.38
    let normW = max(0.18, min(0.90, rawW))
    let rawX = (card.x ?? 0.56).isFinite ? (card.x ?? 0.56) : 0.56
    let normX = max(0.015, min(max(0.015, 0.985 - normW), rawX))
    let rawY = (card.y ?? 0.08).isFinite ? (card.y ?? 0.08) : 0.08
    let normY = max(0.015, min(0.85, rawY))
    let cardX = max(8.0, min(pageW - 140.0 * scale, CGFloat(normX) * pageW))
    let cardY = max(8.0, min(pageH - 70.0 * scale, CGFloat(normY) * pageH))
    let cardW = max(140.0 * scale, min(pageW - cardX - 8.0, CGFloat(normW) * pageW))

    let kind = (card.kind ?? "text").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let theme = (card.theme ?? "light").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let title = (card.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

    let rawContent = (card.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let displayBody: String
    if kind == "svg" {
        displayBody = summarizeSvgText(rawContent)
    } else if kind == "latex" {
        displayBody = rawContent
    } else {
        displayBody = rawContent
    }

    let bgColor: CGColor
    let borderColor: CGColor
    let headerBg: CGColor
    let accentColor: CGColor
    let titleColor: NSColor
    let bodyColor: NSColor

    switch theme {
    case "dark":
        bgColor = srgb(16/255.0, 22/255.0, 48/255.0, 0.94).cgColor
        borderColor = srgb(148/255.0, 163/255.0, 184/255.0, 0.32).cgColor
        headerBg = srgb(1.0, 1.0, 1.0, 0.06).cgColor
        accentColor = srgb(56/255.0, 189/255.0, 248/255.0, 1.0).cgColor
        titleColor = srgb(186/255.0, 230/255.0, 253/255.0, 1.0)
        bodyColor = srgb(238/255.0, 242/255.0, 255/255.0, 1.0)
    case "accent":
        bgColor = srgb(236/255.0, 254/255.0, 255/255.0, 0.96).cgColor
        borderColor = srgb(23/255.0, 179/255.0, 163/255.0, 0.48).cgColor
        headerBg = srgb(23/255.0, 179/255.0, 163/255.0, 0.12).cgColor
        accentColor = srgb(23/255.0, 179/255.0, 163/255.0, 1.0).cgColor
        titleColor = srgb(15/255.0, 61/255.0, 62/255.0, 1.0)
        bodyColor = srgb(15/255.0, 61/255.0, 62/255.0, 1.0)
    default:
        bgColor = srgb(1.0, 1.0, 1.0, 0.95).cgColor
        borderColor = srgb(148/255.0, 163/255.0, 184/255.0, 0.45).cgColor
        headerBg = srgb(241/255.0, 245/255.0, 249/255.0, 0.90).cgColor
        accentColor = srgb(23/255.0, 179/255.0, 163/255.0, 1.0).cgColor
        titleColor = srgb(15/255.0, 23/255.0, 42/255.0, 0.92)
        bodyColor = srgb(21/255.0, 27/255.0, 60/255.0, 1.0)
    }

    let padX: CGFloat = 14.0 * scale
    let padY: CGFloat = 10.0 * scale
    let headerText = title.isEmpty ? (kind == "latex" ? "✦ 公式卡片" : "✦ AI 卡片") : "✦ \(title)"
    let titleFont = NSFont.systemFont(ofSize: max(10.0, 12.5 * scale), weight: .bold)
    let bodyFont: NSFont = (kind == "latex")
        ? NSFont.monospacedSystemFont(ofSize: max(10.5, 13.5 * scale), weight: .medium)
        : NSFont.systemFont(ofSize: max(10.5, 13.5 * scale), weight: .regular)

    let innerW = max(60.0, cardW - padX * 2.0 - 4.0 * scale)
    let para = NSMutableParagraphStyle()
    para.lineBreakMode = .byWordWrapping
    para.lineSpacing = 3.0 * scale
    let bodyAttrs: [NSAttributedString.Key: Any] = [
        .font: bodyFont,
        .foregroundColor: bodyColor,
        .paragraphStyle: para,
    ]
    let bodyAttrStr = NSAttributedString(string: displayBody, attributes: bodyAttrs)
    let maxBodyH = max(40.0, pageH - cardY - 60.0 * scale)
    let measured = bodyAttrStr.boundingRect(
        with: CGSize(width: innerW, height: maxBodyH),
        options: [.usesLineFragmentOrigin, .usesFontLeading]
    )
    let headerH: CGFloat = 26.0 * scale
    let bodyH = min(maxBodyH, max(20.0 * scale, ceil(measured.height) + 4.0 * scale))
    let cardH = min(pageH - cardY - 8.0, headerH + bodyH + padY * 2.0)
    let cardRect = CGRect(x: cardX, y: cardY, width: cardW, height: cardH)
    let radius: CGFloat = 10.0 * scale

    // Subtle crisp vector drop shadow
    ctx.saveGState()
    addRoundedRectPath(ctx: ctx, rect: cardRect.offsetBy(dx: 0, dy: 3.0 * scale), radius: radius)
    ctx.setFillColor(CGColor(red: 15/255.0, green: 23/255.0, blue: 42/255.0, alpha: 0.12))
    ctx.fillPath()
    ctx.restoreGState()

    // Card background & border clipped for header + left accent bar
    ctx.saveGState()
    addRoundedRectPath(ctx: ctx, rect: cardRect, radius: radius)
    ctx.clip()

    ctx.setFillColor(bgColor)
    ctx.fill(cardRect)

    ctx.setFillColor(headerBg)
    ctx.fill(CGRect(x: cardRect.minX, y: cardRect.minY, width: cardRect.width, height: headerH))

    ctx.setFillColor(accentColor)
    ctx.fill(CGRect(x: cardRect.minX, y: cardRect.minY, width: 3.5 * scale, height: cardRect.height))
    ctx.restoreGState()

    ctx.saveGState()
    addRoundedRectPath(ctx: ctx, rect: cardRect, radius: radius)
    ctx.setStrokeColor(borderColor)
    ctx.setLineWidth(1.0)
    ctx.strokePath()
    ctx.restoreGState()

    // Header text
    let titleRect = CGRect(
        x: cardRect.minX + padX + 3.0 * scale,
        y: cardRect.minY + (headerH - 16.0 * scale) / 2.0,
        width: innerW,
        height: 18.0 * scale
    )
    drawText(headerText, in: titleRect, font: titleFont, color: titleColor, lineSpacing: 1.0)

    // Body text
    let bodyRect = CGRect(
        x: cardRect.minX + padX + 3.0 * scale,
        y: cardRect.minY + headerH + padY * 0.75,
        width: innerW,
        height: max(14.0, cardRect.height - headerH - padY * 1.5)
    )
    bodyAttrStr.draw(with: bodyRect, options: [.usesLineFragmentOrigin, .usesFontLeading])
}

private func exportPDF(manifestPath: String, outputPath: String) {
    let manifestURL = URL(fileURLWithPath: manifestPath)
    guard let data = try? Data(contentsOf: manifestURL) else {
        fail("Failed to read manifest JSON: \(manifestPath)")
    }
    let manifest: ExportManifest
    do {
        manifest = try JSONDecoder().decode(ExportManifest.self, from: data)
    } catch {
        fail("Failed to decode manifest JSON: \(error)")
    }

    guard !manifest.pages.isEmpty else {
        fail("Manifest contains 0 pages")
    }

    var sourceDoc: PDFDocument? = nil
    if let srcPath = manifest.sourcePdfPath, !srcPath.isEmpty {
        guard let doc = PDFDocument(url: URL(fileURLWithPath: srcPath)) else {
            fail("Failed to open source PDF: \(srcPath)")
        }
        if doc.isLocked {
            _ = doc.unlock(withPassword: "")
        }
        if doc.isLocked {
            fail("Source PDF is locked/encrypted: \(srcPath)")
        }
        sourceDoc = doc
    }

    let outURL = URL(fileURLWithPath: outputPath)
    var defaultMediaBox = CGRect(x: 0, y: 0, width: LOGICAL_W, height: LOGICAL_H)
    let docInfo: [CFString: Any] = [
        kCGPDFContextCreator: "SlidePad" as CFString,
        kCGPDFContextTitle: (manifest.title ?? "SlidePad Notes") as CFString,
    ]
    guard let pdfCtx = CGContext(outURL as CFURL, mediaBox: &defaultMediaBox, docInfo as CFDictionary) else {
        fail("Failed to create PDF CGContext at \(outputPath)")
    }

    for page in manifest.pages {
        autoreleasepool {
            let kind = page.kind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let pageW: CGFloat
            let pageH: CGFloat
            var sourcePdfPage: PDFPage? = nil

            if kind == "pdf",
               let doc = sourceDoc,
               let idx = page.pdfPageIndex,
               idx >= 0,
               idx < doc.pageCount,
               let p = doc.page(at: idx) {
                sourcePdfPage = p
                let eff = effectivePageSize(for: p)
                pageW = eff.width
                pageH = eff.height
            } else {
                pageW = LOGICAL_W
                pageH = LOGICAL_H
            }

            let mediaBox = CGRect(x: 0, y: 0, width: pageW, height: pageH)
            var boxRect = mediaBox
            let boxData = NSData(bytes: &boxRect, length: MemoryLayout<CGRect>.size)
            let pageInfo: [CFString: Any] = [
                kCGPDFContextMediaBox: boxData,
            ]
            pdfCtx.beginPDFPage(pageInfo as CFDictionary)

            pdfCtx.interpolationQuality = .high
            pdfCtx.setShouldAntialias(true)
            pdfCtx.setAllowsAntialiasing(true)
            pdfCtx.setShouldSmoothFonts(true)

            if let pdfPage = sourcePdfPage {
                // Solid white paper background + native vector PDFPage draw (bottom-left Quartz coords)
                pdfCtx.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
                pdfCtx.fill(mediaBox)
                pdfCtx.saveGState()
                pdfPage.draw(with: .cropBox, to: pdfCtx)
                pdfCtx.restoreGState()
            }

            // Flip to top-left origin for SlidePad backgrounds, cards, strokes, and diagrams
            pdfCtx.saveGState()
            pdfCtx.translateBy(x: 0, y: pageH)
            pdfCtx.scaleBy(x: 1.0, y: -1.0)

            let nsCtx = NSGraphicsContext(cgContext: pdfCtx, flipped: true)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = nsCtx

            if sourcePdfPage == nil {
                let style = page.boardStyle ?? (kind == "board" ? "grid" : "light")
                drawBoardBackground(ctx: pdfCtx, style: style, pageW: pageW, pageH: pageH)
                let isDark = style.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "dark"
                drawPagePillLabel(ctx: pdfCtx, title: manifest.title, label: page.label, isDark: isDark, pageW: pageW)
            }

            // Draw AI cards BEFORE strokes & diagrams so teacher ink layers cleanly over cards (matching Stage!)
            if let cards = page.cards {
                for c in cards {
                    drawCard(ctx: pdfCtx, card: c, pageW: pageW, pageH: pageH)
                }
            }
            if let strokes = page.strokes {
                for s in strokes {
                    drawStroke(ctx: pdfCtx, stroke: s, pageW: pageW, pageH: pageH)
                }
            }
            if let diagrams = page.diagrams {
                for d in diagrams {
                    drawDiagram(ctx: pdfCtx, diag: d, pageW: pageW, pageH: pageH)
                }
            }

            NSGraphicsContext.restoreGraphicsState()
            pdfCtx.restoreGState()
            pdfCtx.endPDFPage()
        }
    }

    pdfCtx.closePDF()
}

let args = CommandLine.arguments
guard args.count == 3 else {
    fail("Usage: slidepad-pdf-export <manifest.json> <output.pdf>", code: 2)
}
exportPDF(manifestPath: args[1], outputPath: args[2])
