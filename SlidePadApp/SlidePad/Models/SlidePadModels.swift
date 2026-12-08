import Foundation
import PencilKit
import SwiftUI

enum SlidePadConstants {
    static let logicalWidth: CGFloat = 1280
    static let logicalHeight: CGFloat = 720
    static let logicalSize = CGSize(width: logicalWidth, height: logicalHeight)
}

struct CategoryItem: Identifiable, Codable, Hashable {
    let id: String
    let name: String
    let color: String

    static let defaultPalette: [String] = [
        "#17B3A3",
        "#F2B53C",
        "#6366F1",
        "#F0655B",
        "#10B981",
        "#EC4899",
        "#0EA5E9",
        "#8B5CF6",
    ]

    static let colorPalette: [String] = defaultPalette
}

struct DeckItem: Identifiable, Codable, Hashable {
    var id: String { file }
    let file: String
    let lane: String
    let code: String
    let topic: String
    let both: String
    let mtime: String?
    let source: String?
    let category: String?

    init(
        file: String,
        lane: String,
        code: String,
        topic: String,
        both: String,
        mtime: String?,
        source: String? = nil,
        category: String? = nil
    ) {
        self.file = file
        self.lane = lane
        self.code = code
        self.topic = topic
        self.both = both
        self.mtime = mtime
        self.source = source
        self.category = category
    }

    var isBothRoute: Bool { both == "1" }

    var effectiveCategory: String {
        if let category, !category.isEmpty {
            return category
        }
        return lane
    }
}

struct PDFExamItem: Identifiable, Codable, Hashable {
    var id: String { file }
    let file: String
    let kind: String
    let lane: String
    let code: String
    let topic: String
    let answerFile: String
    let source: String?
    let category: String?

    init(
        file: String,
        kind: String,
        lane: String,
        code: String,
        topic: String,
        answerFile: String,
        source: String? = nil,
        category: String? = nil
    ) {
        self.file = file
        self.kind = kind
        self.lane = lane
        self.code = code
        self.topic = topic
        self.answerFile = answerFile
        self.source = source
        self.category = category
    }

    var hasAnswer: Bool { !answerFile.isEmpty }

    var effectiveCategory: String {
        if let category, !category.isEmpty {
            return category
        }
        return lane
    }
}

struct LanIPItem: Codable, Hashable {
    let iface: String
    let label: String
    let ip: String
}

struct ClientCounts: Codable, Hashable {
    var stage: Int = 0
    var pad: Int = 0
    var launcher: Int = 0
}

struct ServerInfoResponse: Codable {
    let slidesDir: String
    let port: Int
    let lanIps: [LanIPItem]
    let padUrl: String
    let stageUrl: String
    let currentDeck: String
    let currentQuery: String
    let clients: ClientCounts
    let categories: [CategoryItem]?
    let decks: [DeckItem]
    let pdfs: [PDFExamItem]?
}

struct RevealStateModel: Codable, Equatable {
    var indexh: Int = 0
    var indexv: Int = 0
    var indexf: Int = -1
    var overview: Bool = false

    var slideKey: String { "\(indexh)-\(indexv)" }
}

struct RevealRoutes: Codable, Equatable {
    var left: Bool = false
    var right: Bool = true
    var up: Bool = false
    var down: Bool = false
    var total: Int = 0
}

struct CurtainStateModel: Codable, Equatable {
    var enabled: Bool = false
    var fraction: Double = 0.55
}

struct ViewportStateModel: Codable, Equatable {
    var scale: Double = 1.0
    var offsetX: Double = 0.0
    var offsetY: Double = 0.0
}

enum BlankScreenMode: String, Codable, CaseIterable, Equatable {
    case none
    case black
    case white

    var displayName: String {
        switch self {
        case .none: return "正常画面"
        case .black: return "黑屏暂停"
        case .white: return "白屏暂停"
        }
    }
}

struct ClassroomTimerModel: Codable, Equatable {
    var active: Bool = false
    var running: Bool = false
    var endsAt: Double = 0
    var remainingSec: Double = 0
    var totalSec: Double = 0
    var label: String = ""

    func currentRemaining(at now: Date = Date()) -> Double {
        guard active else { return 0 }
        if running && endsAt > 0 {
            return max(0, endsAt - now.timeIntervalSince1970)
        }
        return max(0, remainingSec)
    }

    func progress(at now: Date = Date()) -> Double {
        guard active, totalSec > 0 else { return 0 }
        return max(0, min(1, currentRemaining(at: now) / totalSec))
    }

    func formattedTime(at now: Date = Date()) -> String {
        let secs = Int(ceil(currentRemaining(at: now)))
        let m = secs / 60
        let s = secs % 60
        return String(format: "%02d:%02d", m, s)
    }
}

/// Normalized bounding rectangle of `.reveal .slides` inside the WKWebView viewport (0.0...1.0).
/// Used to align iPad 16:9 stage coordinates 1:1 with Mac Stage's `.reveal .slides` overlay.
struct NormalizedSlideRect: Equatable {
    var left: CGFloat = 0
    var top: CGFloat = 0
    var width: CGFloat = 1
    var height: CGFloat = 1

    static let full = NormalizedSlideRect(left: 0, top: 0, width: 1, height: 1)

    var isValid: Bool {
        width > 0.2 && width <= 1.01 && height > 0.2 && height <= 1.01 && left >= -0.05 && top >= -0.05
    }

    /// Maps a canonical 1280×720 stage point to `.reveal .slides` 1280×720 logical space.
    func stageToReveal(_ pt: CGPoint) -> CGPoint {
        guard isValid else { return pt }
        let nx = ((pt.x / SlidePadConstants.logicalWidth) - left) / width
        let ny = ((pt.y / SlidePadConstants.logicalHeight) - top) / height
        return CGPoint(x: nx * SlidePadConstants.logicalWidth, y: ny * SlidePadConstants.logicalHeight)
    }

    /// Inverse maps a `.reveal .slides` 1280×720 logical point back to canonical 1280×720 stage space.
    func revealToStage(_ pt: CGPoint) -> CGPoint {
        guard isValid else { return pt }
        let nx = left + (pt.x / SlidePadConstants.logicalWidth) * width
        let ny = top + (pt.y / SlidePadConstants.logicalHeight) * height
        return CGPoint(x: nx * SlidePadConstants.logicalWidth, y: ny * SlidePadConstants.logicalHeight)
    }

    func mapStrokeStageToReveal(_ stroke: VectorStroke) -> VectorStroke {
        guard isValid else { return stroke }
        var copy = stroke
        copy.points = stroke.points.map { p in
            guard p.count >= 2 else { return p }
            let mapped = stageToReveal(CGPoint(x: p[0], y: p[1]))
            var out = [round1(Double(mapped.x)), round1(Double(mapped.y))]
            if p.count >= 3 { out.append(p[2]) }
            return out
        }
        copy.size = round1(stroke.size / Double(max(0.2, width)))
        return copy
    }

    func mapStrokeRevealToStage(_ stroke: VectorStroke) -> VectorStroke {
        guard isValid else { return stroke }
        var copy = stroke
        copy.points = stroke.points.map { p in
            guard p.count >= 2 else { return p }
            let mapped = revealToStage(CGPoint(x: p[0], y: p[1]))
            var out = [round1(Double(mapped.x)), round1(Double(mapped.y))]
            if p.count >= 3 { out.append(p[2]) }
            return out
        }
        copy.size = round1(stroke.size * Double(width))
        return copy
    }

    private func round1(_ v: Double) -> Double { (v * 10).rounded() / 10 }
}

struct VectorStroke: Identifiable, Codable, Equatable {
    var id: String
    var tool: String
    var color: String
    var size: Double
    /// Each point is [x, y, pressure] in 1280x720 logical space
    var points: [[Double]]
}

/// Real-time AI / CLI injected knowledge card overlay (LaTeX, Markdown-lite text, or sanitized SVG)
/// with Teacher-Preview Safety Gate (`published == false` stays private on iPad until published).
struct InjectedCard: Identifiable, Codable, Equatable {
    var id: String
    var kind: String        // "latex" | "text" | "svg"
    var title: String
    var content: String
    var x: Double           // Normalized stage X (0.02 ... 0.85)
    var y: Double           // Normalized stage Y (0.02 ... 0.85)
    var w: Double           // Normalized stage width (0.18 ... 0.90)
    var theme: String       // "light" | "dark" | "accent"
    var published: Bool
    var createdAt: Double

    enum CodingKeys: String, CodingKey {
        case id, kind, title, content, x, y, w, theme, published, createdAt
    }

    init(
        id: String = "card_\(UUID().uuidString.prefix(8))",
        kind: String = "text",
        title: String = "",
        content: String = "",
        x: Double = 0.08,
        y: Double = 0.10,
        w: Double = 0.42,
        theme: String = "light",
        published: Bool = true,
        createdAt: Double = Date().timeIntervalSince1970
    ) {
        let clampedW = max(0.18, min(0.90, w.isFinite ? w : 0.42))
        let maxX = max(0.015, 0.985 - clampedW)
        self.id = id
        self.kind = kind
        self.title = title
        self.content = content
        self.w = clampedW
        self.x = max(0.015, min(maxX, x.isFinite ? x : 0.08))
        self.y = max(0.02, min(0.85, y.isFinite ? y : 0.10))
        self.theme = theme
        self.published = published
        self.createdAt = createdAt.isFinite ? createdAt : 0
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawId = try c.decodeIfPresent(String.self, forKey: .id) ?? "card_\(UUID().uuidString.prefix(8))"
        let rawKind = (try c.decodeIfPresent(String.self, forKey: .kind) ?? "text").lowercased()
        let rawTitle = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        let rawContent = try c.decodeIfPresent(String.self, forKey: .content) ?? ""
        let rawX = try c.decodeIfPresent(Double.self, forKey: .x) ?? 0.08
        let rawY = try c.decodeIfPresent(Double.self, forKey: .y) ?? 0.10
        let rawW = try c.decodeIfPresent(Double.self, forKey: .w) ?? 0.42
        let rawTheme = (try c.decodeIfPresent(String.self, forKey: .theme) ?? "light").lowercased()
        let rawPublished = try c.decodeIfPresent(Bool.self, forKey: .published) ?? true
        let rawCreated = try c.decodeIfPresent(Double.self, forKey: .createdAt) ?? 0

        self.init(
            id: rawId,
            kind: rawKind,
            title: rawTitle,
            content: rawContent,
            x: rawX,
            y: rawY,
            w: rawW,
            theme: rawTheme,
            published: rawPublished,
            createdAt: rawCreated
        )
    }
}

struct PageSnapshot {
    let drawing: PKDrawing
    let diagrams: [VectorStroke]
}

struct DomEventPayload: Equatable {
    let event: String
    let selector: String
    let value: String?
    let action: String?
    let currentTime: Double?
}

struct LaserTrailPoint: Identifiable {
    let id = UUID()
    let point: CGPoint
    let timestamp: Date
}

enum BoardBackground: String, Codable, CaseIterable, Identifiable {
    case grid
    case white
    case dark

    var id: String { rawValue }
    var title: String {
        switch self {
        case .grid: return "方格纸"
        case .white: return "白板"
        case .dark: return "深蓝黑板"
        }
    }
}

struct BoardStateModel: Codable, Equatable {
    var active: Bool = false
    var bg: BoardBackground = .grid
    var pageIndex: Int = 0
    var pages: [[VectorStroke]] = [[]]
}

enum DiagramKind: String, CaseIterable, Identifiable {
    // Row 1 (3): 数学坐标系
    case axes
    case numberLine = "number_line"
    case polar

    // Row 2 (5): 几何与辅助线
    case arrow
    case dashedLine = "dashed_line"
    case rect
    case circle
    case triangle

    // Row 3 (5): 表格与数据结构
    case bits8
    case array
    case truthtable
    case nodeCircle = "node_circle"
    case nodeLinked = "node_linked"

    static let categories: [String] = [
        "数学坐标系",
        "几何与辅助线",
        "表格与数据结构",
    ]

    var id: String { rawValue }

    var label: String {
        switch self {
        case .axes: return "直角坐标系"
        case .numberLine: return "数轴"
        case .polar: return "极坐标"
        case .arrow: return "直线箭头"
        case .dashedLine: return "虚线辅助"
        case .rect: return "方框"
        case .circle: return "圆/椭圆"
        case .triangle: return "直角三角"
        case .bits8: return "8-bit权重"
        case .array: return "数组下标"
        case .truthtable: return "网格表格"
        case .nodeCircle: return "树/图节点"
        case .nodeLinked: return "链表节点"
        }
    }

    var shortLabel: String {
        switch self {
        case .axes: return "坐标"
        case .numberLine: return "数轴"
        case .polar: return "极标"
        case .arrow: return "箭头"
        case .dashedLine: return "虚线"
        case .rect: return "矩形"
        case .circle: return "圆形"
        case .triangle: return "三角"
        case .bits8: return "位权"
        case .array: return "数组"
        case .truthtable: return "表格"
        case .nodeCircle: return "节点"
        case .nodeLinked: return "链表"
        }
    }

    var systemImage: String {
        switch self {
        case .axes: return "chart.xyaxis.line"
        case .numberLine: return "arrow.left.and.right"
        case .polar: return "scope"
        case .arrow: return "arrow.up.right"
        case .dashedLine: return "line.diagonal"
        case .rect: return "rectangle"
        case .circle: return "circle"
        case .triangle: return "triangle"
        case .bits8: return "number.square"
        case .array: return "rectangle.split.3x1"
        case .truthtable: return "tablecells"
        case .nodeCircle: return "circle.circle"
        case .nodeLinked: return "rectangle.split.2x1"
        }
    }

    var category: String {
        switch self {
        case .axes, .numberLine, .polar:
            return "数学坐标系"
        case .arrow, .dashedLine, .rect, .circle, .triangle:
            return "几何与辅助线"
        case .bits8, .array, .truthtable, .nodeCircle, .nodeLinked:
            return "表格与数据结构"
        }
    }
}

enum ActiveTool: Equatable {
    case pen
    case highlighter
    case eraser
    case laser
    case diagram(DiagramKind)
}

enum PresentationContent: Equatable {
    case htmlSlide(url: URL, deck: DeckItem, audience: String?, isRemote: Bool)
    case pdfExam(url: URL, title: String, answerURL: URL?)

    var displayTitle: String {
        switch self {
        case .htmlSlide(_, let deck, let aud, _):
            let suffix = aud.map { " (\($0.uppercased()))" } ?? ""
            return "\(deck.code.isEmpty ? "" : deck.code + " · ")\(deck.topic)\(suffix)"
        case .pdfExam(_, let title, _):
            return title
        }
    }

    var compactBadge: String {
        switch self {
        case .htmlSlide(_, let deck, let aud, _):
            let base = deck.code.isEmpty ? deck.topic : deck.code
            if let aud, !aud.isEmpty {
                return "\(base) · \(aud.uppercased())"
            }
            return base
        case .pdfExam(_, let title, _):
            return title
        }
    }

    /// Stable per-document namespace key preventing ink bleed across decks/routes/PDFs.
    var docID: String {
        switch self {
        case .htmlSlide(_, let deck, let aud, _):
            let q = aud.map { "?aud=\($0)" } ?? ""
            return "html::\(deck.file)\(q)"
        case .pdfExam(let url, let title, _):
            let name = url.lastPathComponent.isEmpty ? title : url.lastPathComponent
            return "pdf::\(name)::\(Self.stablePathHash(url.path))"
        }
    }

    private static func stablePathHash(_ path: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in path.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return String(format: "%016llx", hash)
    }
}

struct InkColorPreset: Identifiable, Equatable {
    let id: String
    let name: String
    let hex: String
    let uiColor: UIColor
    let isDark: Bool

    static let presets: [InkColorPreset] = [
        InkColorPreset(id: "coral", name: "珊瑚红", hex: "#F0655B", uiColor: UIColor(red: 0xF0/255.0, green: 0x65/255.0, blue: 0x5B/255.0, alpha: 1), isDark: false),
        InkColorPreset(id: "gold", name: "高亮金", hex: "#F2B53C", uiColor: UIColor(red: 0xF2/255.0, green: 0xB5/255.0, blue: 0x3C/255.0, alpha: 1), isDark: false),
        InkColorPreset(id: "teal", name: "青碧色", hex: "#17B3A3", uiColor: UIColor(red: 0x17/255.0, green: 0xB3/255.0, blue: 0xA3/255.0, alpha: 1), isDark: false),
        InkColorPreset(id: "white", name: "粉笔白", hex: "#FFFFFF", uiColor: .white, isDark: false),
        InkColorPreset(id: "navy", name: "午夜蓝", hex: "#151B3C", uiColor: UIColor(red: 0x15/255.0, green: 0x1B/255.0, blue: 0x3C/255.0, alpha: 1), isDark: true),
        InkColorPreset(id: "indigo", name: "靛青蓝", hex: "#6366F1", uiColor: UIColor(red: 0x63/255.0, green: 0x66/255.0, blue: 0xF1/255.0, alpha: 1), isDark: false),
    ]
}

extension Color {
    init(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&int)
        let r, g, b: Double
        if cleaned.count == 6 {
            r = Double((int >> 16) & 0xFF) / 255.0
            g = Double((int >> 8) & 0xFF) / 255.0
            b = Double(int & 0xFF) / 255.0
        } else {
            r = 1; g = 0.3; b = 0.3
        }
        self.init(red: r, green: g, blue: b)
    }
}
