import SwiftUI
import UIKit
import WebKit

/// Real-Time AI Injected Cards Overlay with Teacher-Preview Safety Gate:
/// - Mounted BELOW `DiagramOverlayView` and `PencilCanvasView` so teachers can circle/underline AI formulas & SVGs!
/// - Maps card `x/y/w` through `slideViewportRect` (matching Mac Stage 1:1) and follows viewport zoom
///   (`effectiveLocalViewport` on iPad, `effectiveStageViewport` on External 4K HDMI Stage).
/// - Card body is strictly `.allowsHitTesting(false)` so Apple Pencil writes effortlessly across cards;
///   header dragging uses a finger-only UIKit handle (`allowedTouchTypes = [.direct]`, transparent to Pencil!).
struct InjectedCardOverlayView: View {
    @ObservedObject var store: PresentationStore
    var isExternalStage: Bool = false

    var body: some View {
        let cards = isExternalStage ? store.currentPublishedCards : store.currentCards
        if !cards.isEmpty {
            let vpScale = isExternalStage ? store.effectiveStageViewportScale : store.effectiveLocalViewportScale
            let vpOffsetX = isExternalStage ? store.effectiveStageViewportOffsetX : store.effectiveLocalViewportOffsetX
            let vpOffsetY = isExternalStage ? store.effectiveStageViewportOffsetY : store.effectiveLocalViewportOffsetY
            let activeSlideRect: NormalizedSlideRect = (!store.board.active && !store.isViewingPDF && store.slideViewportRect.isValid)
                ? store.slideViewportRect
                : .full

            GeometryReader { geo in
                let stageSize = geo.size
                ZStack(alignment: .topLeading) {
                    ForEach(cards) { card in
                        InjectedCardItemView(
                            store: store,
                            card: card,
                            stageSize: stageSize,
                            slideRect: activeSlideRect,
                            viewportScale: vpScale,
                            baseURL: store.baseURL,
                            isExternalStage: isExternalStage,
                            onPublish: { store.publishCard(card.id) },
                            onRemove: { store.removeCard(card.id) },
                            onMove: { nx, ny in store.moveCard(card.id, x: nx, y: ny) }
                        )
                        .transition(.scale(scale: 0.94).combined(with: .opacity))
                    }
                }
                .frame(width: stageSize.width, height: stageSize.height, alignment: .topLeading)
                .scaleEffect(vpScale, anchor: .center)
                .offset(
                    x: vpOffsetX * stageSize.width,
                    y: vpOffsetY * stageSize.height
                )
                .frame(width: stageSize.width, height: stageSize.height)
                .clipped()
            }
            .allowsHitTesting(!isExternalStage)
            .animation(.spring(response: 0.24, dampingFraction: 0.84), value: cards)
        }
    }
}

private struct InjectedCardItemView: View {
    @ObservedObject var store: PresentationStore
    let card: InjectedCard
    let stageSize: CGSize
    let slideRect: NormalizedSlideRect
    let viewportScale: CGFloat
    let baseURL: URL?
    let isExternalStage: Bool
    let onPublish: () -> Void
    let onRemove: () -> Void
    let onMove: (Double, Double) -> Void

    @State private var dragOffset: CGSize = .zero
    @State private var webContentHeight: CGFloat = 72

    private var isPreviewOnly: Bool {
        !card.published && !isExternalStage
    }

    private var needsRichWebView: Bool {
        if card.kind == "latex" || card.kind == "svg" {
            return true
        }
        return card.content.contains("$")
    }

    private var cardScale: CGFloat {
        max(0.55, min(2.4, stageSize.width / SlidePadConstants.logicalWidth))
    }

    private var slideBoxOriginX: CGFloat {
        slideRect.left * stageSize.width
    }

    private var slideBoxOriginY: CGFloat {
        slideRect.top * stageSize.height
    }

    private var slideBoxWidth: CGFloat {
        max(1, slideRect.width * stageSize.width)
    }

    private var slideBoxHeight: CGFloat {
        max(1, slideRect.height * stageSize.height)
    }

    private var clampedNormW: Double {
        max(0.18, min(0.90, card.w.isFinite ? card.w : 0.42))
    }

    private var cardWidth: CGFloat {
        CGFloat(clampedNormW) * slideBoxWidth
    }

    private var isDarkTheme: Bool {
        card.theme == "dark"
    }

    private var isAccentTheme: Bool {
        card.theme == "accent"
    }

    private var isLightSurface: Bool {
        !isDarkTheme
    }

    private var cardBackgroundColor: Color {
        if isDarkTheme {
            return Color(hex: "#151B3C").opacity(0.90)
        }
        if isAccentTheme {
            return Color(hex: "#ECFEFF").opacity(0.96)
        }
        return Color.white.opacity(0.96)
    }

    private var primaryTextColor: Color {
        if isDarkTheme {
            return .white
        }
        if isAccentTheme {
            return Color(hex: "#0F3D3E")
        }
        return Color(hex: "#0F172A")
    }

    private var headerAccentColor: Color {
        if isPreviewOnly {
            return Color(hex: "#D97706")
        }
        if isDarkTheme {
            return Color(hex: "#5EEAD4")
        }
        return Color(hex: "#0F766E")
    }

    private var borderStrokeColor: Color {
        if isPreviewOnly {
            return Color(hex: "#F2B53C")
        }
        if isAccentTheme {
            return Color(hex: "#17B3A3").opacity(0.52)
        }
        if isDarkTheme {
            return Color.white.opacity(0.22)
        }
        return Color(hex: "#CBD5E1")
    }

    var body: some View {
        let maxNormX = max(0.015, 0.985 - clampedNormW)
        let normX = max(0.015, min(maxNormX, card.x.isFinite ? card.x : 0.08))
        let normY = max(0.02, min(0.85, card.y.isFinite ? card.y : 0.10))

        let baseX = slideBoxOriginX + CGFloat(normX) * slideBoxWidth
        let baseY = slideBoxOriginY + CGFloat(normY) * slideBoxHeight
        let minPxX = slideBoxOriginX + 0.015 * slideBoxWidth
        let maxPxX = max(minPxX, slideBoxOriginX + CGFloat(maxNormX) * slideBoxWidth)
        let minPxY = slideBoxOriginY + 0.02 * slideBoxHeight
        let maxPxY = max(minPxY, slideBoxOriginY + 0.85 * slideBoxHeight)
        let clampedX = max(minPxX, min(maxPxX, baseX + dragOffset.width))
        let clampedY = max(minPxY, min(maxPxY, baseY + dragOffset.height))

        let cornerRadius = max(10, 14 * cardScale)
        let bodyPadH = max(10, 15 * cardScale)
        let bodyPadV = max(8, 12 * cardScale)
        let baseFontSize = max(11, 16 * cardScale)

        VStack(alignment: .leading, spacing: 0) {
            // Card Header: Finger-only UIKit drag handle on title region + 36×36pt ✕ button
            cardHeader(baseX: baseX, baseY: baseY)

            Divider()
                .overlay(isLightSurface ? Color(hex: "#0F3D3E").opacity(0.10) : Color.white.opacity(0.12))
                .allowsHitTesting(false)

            // Card Body: Strictly non-hit-testing so Apple Pencil writes right over formulas & SVGs!
            Group {
                if needsRichWebView {
                    InjectedCardRichWebView(
                        kind: card.kind,
                        content: card.content,
                        theme: card.theme,
                        fontSize: baseFontSize,
                        baseURL: baseURL,
                        measuredHeight: $webContentHeight
                    )
                    .frame(height: max(36 * cardScale, min(stageSize.height * 0.62, webContentHeight)))
                } else {
                    plainTextBody(fontSize: baseFontSize)
                }
            }
            .padding(.horizontal, bodyPadH)
            .padding(.vertical, bodyPadV)
            .allowsHitTesting(false)

            // Teacher-Preview Safety Gate Action Bar (ONLY on iPad when unpublished!)
            if isPreviewOnly {
                Divider()
                    .overlay(Color(hex: "#F2B53C").opacity(0.36))
                    .allowsHitTesting(false)

                HStack(spacing: 8) {
                    Button {
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        onPublish()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "airplayvideo")
                                .font(.system(size: max(10, 12 * cardScale), weight: .bold))
                            Text("投到大屏")
                                .font(.system(size: max(11, 13 * cardScale), weight: .bold))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 12)
                        .frame(height: 32)
                        .background(Color(hex: "#17B3A3"), in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        onRemove()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "trash")
                                .font(.system(size: max(10, 11 * cardScale), weight: .bold))
                            Text("丢弃")
                                .font(.system(size: max(11, 13 * cardScale), weight: .bold))
                        }
                        .foregroundColor(Color(hex: "#F0655B"))
                        .padding(.horizontal, 11)
                        .frame(height: 32)
                        .background(Color(hex: "#F0655B").opacity(0.16), in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Spacer(minLength: 0)
                }
                .padding(.horizontal, max(10, 12 * cardScale))
                .padding(.vertical, max(7, 8 * cardScale))
                .background(Color(hex: "#F2B53C").opacity(0.12))
            }
        }
        .frame(width: cardWidth, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(cardBackgroundColor)
                )
                .allowsHitTesting(false)
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay {
            Group {
                if isPreviewOnly {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .stroke(
                            borderStrokeColor,
                            style: StrokeStyle(lineWidth: 2.0, dash: [7, 4])
                        )
                } else {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .stroke(borderStrokeColor, lineWidth: 1.25)
                }
            }
            .allowsHitTesting(false)
        }
        .shadow(
            color: isPreviewOnly ? Color(hex: "#F2B53C").opacity(0.24) : Color.black.opacity(0.26),
            radius: 16,
            y: 7
        )
        .offset(x: clampedX, y: clampedY)
        .environment(\.colorScheme, isLightSurface ? .light : .dark)
    }

    private func cardHeader(baseX: CGFloat, baseY: CGFloat) -> some View {
        let titleFontSize = max(11, 14 * cardScale)
        let padH = max(10, 13 * cardScale)
        let padV = max(6, 8 * cardScale)
        let narrowHeader = cardWidth < 340

        return HStack(spacing: 4) {
            ZStack {
                HStack(spacing: 7) {
                    if !isExternalStage {
                        Image(systemName: "line.3.horizontal")
                            .font(.system(size: max(9, 11 * cardScale), weight: .bold))
                            .foregroundColor(primaryTextColor.opacity(0.42))
                    }

                    Image(systemName: cardIconName)
                        .font(.system(size: max(10, 13 * cardScale), weight: .bold))
                        .foregroundColor(headerAccentColor)

                    Text(card.title.isEmpty ? "AI 知识卡片" : card.title)
                        .font(.system(size: titleFontSize, weight: .bold))
                        .foregroundColor(primaryTextColor)
                        .lineLimit(1)

                    if isPreviewOnly {
                        HStack(spacing: 3) {
                            Image(systemName: "eye.slash.fill")
                                .font(.system(size: 9, weight: .bold))
                            Text(narrowHeader ? "仅预览" : "AI 预览 · 仅教师可见")
                                .font(.system(size: 10, weight: .bold))
                                .lineLimit(1)
                        }
                        .foregroundColor(Color(hex: "#151B3C"))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color(hex: "#F2B53C"), in: Capsule())
                        .fixedSize(horizontal: true, vertical: false)
                    }

                    Spacer(minLength: 4)
                }
                .padding(.leading, padH)
                .padding(.trailing, isExternalStage ? padH : 4)
                .padding(.vertical, padV)
                .allowsHitTesting(false)

                if !isExternalStage {
                    CardFingerDragHandleView(
                        store: store,
                        viewportScale: viewportScale,
                        onDragChanged: { translation in
                            dragOffset = translation
                        },
                        onDragEnded: { translation in
                            let finalNormX = (baseX + translation.width - slideBoxOriginX) / slideBoxWidth
                            let finalNormY = (baseY + translation.height - slideBoxOriginY) / slideBoxHeight
                            dragOffset = .zero
                            onMove(Double(finalNormX), Double(finalNormY))
                        }
                    )
                }
            }

            if !isExternalStage {
                Button {
                    onRemove()
                } label: {
                    ZStack {
                        Circle()
                            .fill(isLightSurface ? Color.black.opacity(0.07) : Color.white.opacity(0.11))
                            .frame(width: 26, height: 26)
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(primaryTextColor.opacity(0.78))
                    }
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, 4)
                .accessibilityLabel("关闭卡片")
            }
        }
    }

    private var cardIconName: String {
        switch card.kind {
        case "latex": return "function"
        case "svg": return "point.3.connected.trianglepath.dotted"
        default: return "sparkles"
        }
    }

    private func formattedPlainText() -> String {
        card.content
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                    return "• " + trimmed.dropFirst(2)
                }
                return String(line)
            }
            .joined(separator: "\n")
    }

    @ViewBuilder
    private func plainTextBody(fontSize: CGFloat) -> some View {
        let displayText = formattedPlainText()
        if let attr = try? AttributedString(
            markdown: displayText,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            Text(attr)
                .font(.system(size: fontSize, weight: .regular))
                .foregroundColor(primaryTextColor.opacity(0.95))
                .lineSpacing(max(3, 4 * cardScale))
                .fixedSize(horizontal: false, vertical: true)
        } else {
            Text(displayText)
                .font(.system(size: fontSize, weight: .regular))
                .foregroundColor(primaryTextColor.opacity(0.95))
                .lineSpacing(max(3, 4 * cardScale))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Finger-Only UIKit Drag Handle for Card Header (Strictly Transparent to Apple Pencil!)

private struct CardFingerDragHandleView: UIViewRepresentable {
    @ObservedObject var store: PresentationStore
    let viewportScale: CGFloat
    let onDragChanged: (CGSize) -> Void
    let onDragEnded: (CGSize) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            store: store,
            viewportScale: viewportScale,
            onDragChanged: onDragChanged,
            onDragEnded: onDragEnded
        )
    }

    func makeUIView(context: Context) -> FingerOnlyHandleUIView {
        let view = FingerOnlyHandleUIView()
        view.backgroundColor = .clear
        view.isOpaque = false
        view.shouldPassThrough = { [weak store] in
            store?.pencilGate.isPencilActive ?? false
        }

        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePan(_:)))
        pan.minimumNumberOfTouches = 1
        pan.maximumNumberOfTouches = 1
        pan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        pan.cancelsTouchesInView = true
        pan.delegate = context.coordinator
        view.addGestureRecognizer(pan)
        return view
    }

    func updateUIView(_ uiView: FingerOnlyHandleUIView, context: Context) {
        context.coordinator.viewportScale = viewportScale
        context.coordinator.onDragChanged = onDragChanged
        context.coordinator.onDragEnded = onDragEnded
        uiView.shouldPassThrough = { [weak store] in
            store?.pencilGate.isPencilActive ?? false
        }
    }

    final class FingerOnlyHandleUIView: UIView {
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
        var viewportScale: CGFloat
        var onDragChanged: (CGSize) -> Void
        var onDragEnded: (CGSize) -> Void
        private var startWindowPoint: CGPoint?

        init(
            store: PresentationStore,
            viewportScale: CGFloat,
            onDragChanged: @escaping (CGSize) -> Void,
            onDragEnded: @escaping (CGSize) -> Void
        ) {
            self.store = store
            self.viewportScale = viewportScale
            self.onDragChanged = onDragChanged
            self.onDragEnded = onDragEnded
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard touch.type == .direct else { return false }
            guard !store.pencilGate.isPencilActive else { return false }
            return true
        }

        @objc func handlePan(_ gr: UIPanGestureRecognizer) {
            let refView = gr.view?.window ?? gr.view?.superview
            let loc = gr.location(in: refView)
            let scale = max(1.0, viewportScale)

            switch gr.state {
            case .began:
                startWindowPoint = loc
            case .changed:
                let origin = startWindowPoint ?? loc
                if startWindowPoint == nil { startWindowPoint = origin }
                let dx = (loc.x - origin.x) / scale
                let dy = (loc.y - origin.y) / scale
                onDragChanged(CGSize(width: dx, height: dy))
            case .ended, .cancelled, .failed:
                let origin = startWindowPoint ?? loc
                startWindowPoint = nil
                let dx = (loc.x - origin.x) / scale
                let dy = (loc.y - origin.y) / scale
                onDragEnded(CGSize(width: dx, height: dy))
            default:
                break
            }
        }
    }
}

// MARK: - Lightweight Transparent Auto-Sizing WKWebView for LaTeX / Sandboxed SVG / Math Text

private final class WeakCardMessageHandler: NSObject, WKScriptMessageHandler {
    weak var delegate: WKScriptMessageHandler?

    init(_ delegate: WKScriptMessageHandler) {
        self.delegate = delegate
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}

private struct InjectedCardRichWebView: UIViewRepresentable {
    let kind: String
    let content: String
    let theme: String
    let fontSize: CGFloat
    let baseURL: URL?
    @Binding var measuredHeight: CGFloat

    func makeCoordinator() -> Coordinator {
        Coordinator(measuredHeight: $measuredHeight)
    }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        let ucc = WKUserContentController()
        ucc.add(WeakCardMessageHandler(context.coordinator), name: "cardHeight")
        cfg.userContentController = ucc

        let webView = WKWebView(frame: .zero, configuration: cfg)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.bounces = false
        webView.isUserInteractionEnabled = false

        loadIfNeeded(in: webView, coordinator: context.coordinator)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.measuredHeight = $measuredHeight
        loadIfNeeded(in: webView, coordinator: context.coordinator)
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "cardHeight")
    }

    private func loadIfNeeded(in webView: WKWebView, coordinator: Coordinator) {
        let fontBucket = Int((fontSize * 2).rounded())
        let effectiveBase = (kind == "svg") ? nil : baseURL
        let key = "\(kind)|\(theme)|f\(fontBucket)|\(effectiveBase?.absoluteString ?? "")|\(content)"
        guard coordinator.lastLoadedKey != key else { return }
        coordinator.lastLoadedKey = key
        let html = buildHTML(effectiveBase: effectiveBase)
        webView.loadHTMLString(html, baseURL: effectiveBase)
    }

    private func buildHTML(effectiveBase: URL?) -> String {
        let isDark = (theme == "dark")
        let isAccent = (theme == "accent")
        let fgHex: String = isDark ? "#F8FAFC" : (isAccent ? "#0F3D3E" : "#0F172A")
        let codeBg: String = isDark
            ? "rgba(255,255,255,0.12)"
            : (isAccent ? "rgba(15,61,62,0.09)" : "rgba(15,23,42,0.08)")
        let cssFontSize = String(format: "%.1f", Double(fontSize))

        let katexLinks: String
        if kind != "svg", let base = effectiveBase {
            let root = base.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            katexLinks = """
            <link rel="stylesheet" href="\(root)/__slidepad__/vendor/katex/katex.min.css">
            <script defer src="\(root)/__slidepad__/vendor/katex/katex.min.js" onload="window.__spRender && window.__spRender()"></script>
            """
        } else {
            katexLinks = ""
        }

        let safePayload: String = {
            if kind == "svg" {
                return Self.buildSandboxedSVGDataURI(content)
            }
            return content
        }()
        let payloadJSON = Self.jsonStringLiteral(safePayload)
        let kindJSON = Self.jsonStringLiteral(kind)

        return """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no">
        \(katexLinks)
        <style>
          html, body {
            margin: 0;
            padding: 0;
            background: transparent;
            color: \(fgHex);
            font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", sans-serif;
            font-size: \(cssFontSize)px;
            line-height: 1.5;
            overflow: hidden;
            -webkit-text-size-adjust: 100%;
          }
          #root {
            width: 100%;
            box-sizing: border-box;
            word-wrap: break-word;
            overflow-wrap: anywhere;
          }
          #root img.sp-svg-img {
            display: block;
            max-width: 100%;
            height: auto;
            margin: 0 auto;
          }
          .katex-display {
            margin: 4px 0 !important;
            overflow-x: auto;
            overflow-y: hidden;
          }
          code {
            font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
            font-size: 0.9em;
            background: \(codeBg);
            padding: 1px 5px;
            border-radius: 5px;
          }
          .math-fallback {
            font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
            font-size: 0.92em;
            white-space: pre-wrap;
          }
        </style>
        </head>
        <body>
        <div id="root"></div>
        <script>
        (function() {
          var KIND = \(kindJSON);
          var CONTENT = \(payloadJSON);

          function postHeight() {
            var root = document.getElementById('root');
            if (!root) return;
            var h = Math.ceil(Math.max(root.scrollHeight, root.getBoundingClientRect().height));
            if (h > 0 && window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.cardHeight) {
              window.webkit.messageHandlers.cardHeight.postMessage(h);
            }
          }

          function escapeHtml(s) {
            return String(s)
              .replace(/&/g, '&amp;')
              .replace(/</g, '&lt;')
              .replace(/>/g, '&gt;')
              .replace(/"/g, '&quot;');
          }

          function renderTextWithMath(root, text) {
            // 1. Extract inline `code` spans FIRST so `$x$` renders as literal code (matching Stage!)
            var codeTokens = [];
            var withPlaceholders = String(text).replace(/`([^`]+)`/g, function(_, codeStr) {
              var idx = codeTokens.length;
              codeTokens.push(codeStr);
              return '\\uE000CODE' + idx + '\\uE001';
            });

            var parts = [];
            var re = /\\$\\$([\\s\\S]+?)\\$\\$|\\$([^$\\n]+?)\\$/g;
            var last = 0;
            var m;
            while ((m = re.exec(withPlaceholders)) !== null) {
              if (m.index > last) {
                parts.push({ type: 'text', value: withPlaceholders.slice(last, m.index) });
              }
              if (m[1] !== undefined) {
                parts.push({ type: 'block', value: m[1] });
              } else {
                parts.push({ type: 'inline', value: m[2] });
              }
              last = re.lastIndex;
            }
            if (last < withPlaceholders.length) {
              parts.push({ type: 'text', value: withPlaceholders.slice(last) });
            }

            root.innerHTML = '';
            parts.forEach(function(p) {
              if (p.type === 'text') {
                var span = document.createElement('span');
                var lines = p.value.split('\\n').map(function(ln) {
                  if (/^\\s*[-*]\\s+/.test(ln)) {
                    return '• ' + ln.replace(/^\\s*[-*]\\s+/, '');
                  }
                  return ln;
                }).join('\\n');
                var html = escapeHtml(lines)
                  .replace(/\\*\\*(.+?)\\*\\*/g, '<strong>$1</strong>')
                  .replace(/\\uE000CODE(\\d+)\\uE001/g, function(_, idx) {
                    var raw = codeTokens[Number(idx)] || '';
                    return '<code>' + escapeHtml(raw) + '</code>';
                  })
                  .replace(/\\n/g, '<br>');
                span.innerHTML = html;
                root.appendChild(span);
              } else {
                var mathText = p.value.replace(/\\uE000CODE(\\d+)\\uE001/g, function(_, idx) {
                  return '`' + (codeTokens[Number(idx)] || '') + '`';
                });
                var el = document.createElement(p.type === 'block' ? 'div' : 'span');
                if (window.katex) {
                  try {
                    window.katex.render(mathText, el, { displayMode: p.type === 'block', throwOnError: false, trust: false });
                  } catch (e) {
                    el.className = 'math-fallback';
                    el.textContent = mathText;
                  }
                } else {
                  el.className = 'math-fallback';
                  el.textContent = mathText;
                }
                root.appendChild(el);
              }
            });
          }

          window.__spRender = function() {
            var root = document.getElementById('root');
            if (!root) return;
            if (KIND === 'svg') {
              root.innerHTML = '';
              if (CONTENT && CONTENT.indexOf('data:image/svg+xml;base64,') === 0) {
                var img = document.createElement('img');
                img.className = 'sp-svg-img';
                img.alt = 'SVG diagram';
                img.onload = function() {
                  postHeight();
                  setTimeout(postHeight, 60);
                };
                img.src = CONTENT;
                root.appendChild(img);
              } else {
                root.textContent = 'SVG 内容无法解析';
              }
            } else if (KIND === 'latex') {
              root.innerHTML = '';
              if (window.katex) {
                try {
                  window.katex.render(CONTENT, root, { displayMode: true, throwOnError: false, trust: false });
                } catch (e) {
                  root.className = 'math-fallback';
                  root.textContent = CONTENT;
                }
              } else {
                root.className = 'math-fallback';
                root.textContent = CONTENT;
              }
            } else {
              renderTextWithMath(root, CONTENT);
            }
            postHeight();
            setTimeout(postHeight, 80);
            setTimeout(postHeight, 240);
          };

          if (document.readyState === 'loading') {
            document.addEventListener('DOMContentLoaded', window.__spRender);
          } else {
            window.__spRender();
          }
          window.addEventListener('load', function() {
            window.__spRender();
            postHeight();
          });
        })();
        </script>
        </body>
        </html>
        """
    }

    /// Strictly sanitizes SVG markup and encodes it as a sandboxed `data:image/svg+xml;base64,...` URI
    /// so untrusted `<style>`, `<script>`, `<animate>`, event handlers, or external beacons can NEVER execute or leak!
    private static func buildSandboxedSVGDataURI(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().contains("<svg") else { return "" }

        var result = trimmed
        let forbiddenTags = [
            "script", "foreignObject", "iframe", "object", "embed",
            "style", "animate", "set", "animateMotion", "animateTransform",
        ]
        for tag in forbiddenTags {
            let blockPattern = "(?is)<\\s*\(tag)\\b[^>]*>.*?<\\s*/\\s*\(tag)\\s*>"
            if let regex = try? NSRegularExpression(pattern: blockPattern) {
                let range = NSRange(result.startIndex..., in: result)
                result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: "")
            }
            let selfClosing = "(?is)<\\s*\(tag)\\b[^>]*/\\s*>"
            if let regex = try? NSRegularExpression(pattern: selfClosing) {
                let range = NSRange(result.startIndex..., in: result)
                result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: "")
            }
        }
        // Strip inline on* event attributes
        if let onEventRegex = try? NSRegularExpression(pattern: "(?is)\\son[a-z0-9_\\-]+\\s*=\\s*(?:\"[^\"]*\"|'[^']*'|[^\\s>]+)") {
            let range = NSRange(result.startIndex..., in: result)
            result = onEventRegex.stringByReplacingMatches(in: result, range: range, withTemplate: "")
        }
        // Strip javascript:, data:text/html, and external http(s) href / xlink:href / src attributes
        if let badHrefRegex = try? NSRegularExpression(pattern: "(?is)\\s(?:xlink:)?(?:href|src)\\s*=\\s*(?:\"\\s*(?:javascript:|data:text/html|https?:|//)[^\"]*\"|'\\s*(?:javascript:|data:text/html|https?:|//)[^']*')") {
            let range = NSRange(result.startIndex..., in: result)
            result = badHrefRegex.stringByReplacingMatches(in: result, range: range, withTemplate: "")
        }
        // Strip external url(http...) inside inline style attributes
        if let extUrlRegex = try? NSRegularExpression(pattern: "(?is)url\\(\\s*['\"]?\\s*(?:https?:|//|javascript:)[^)]*\\)") {
            let range = NSRange(result.startIndex..., in: result)
            result = extUrlRegex.stringByReplacingMatches(in: result, range: range, withTemplate: "none")
        }

        // Ensure standalone SVG namespace so <img src="data:image/svg+xml;base64,..."> renders reliably
        if let svgTagRegex = try? NSRegularExpression(pattern: "(?is)<\\s*svg\\b([^>]*)>"),
           let match = svgTagRegex.firstMatch(in: result, range: NSRange(result.startIndex..., in: result)),
           let attrsRange = Range(match.range(at: 1), in: result) {
            let attrs = String(result[attrsRange])
            if !attrs.lowercased().contains("xmlns=") {
                if let tagRange = Range(match.range, in: result) {
                    result.replaceSubrange(tagRange, with: "<svg xmlns=\"http://www.w3.org/2000/svg\"\(attrs)>")
                }
            }
        }

        guard let data = result.data(using: .utf8) else { return "" }
        return "data:image/svg+xml;base64,\(data.base64EncodedString())"
    }

    private static func jsonStringLiteral(_ value: String) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: [value]),
           let arrStr = String(data: data, encoding: .utf8),
           arrStr.count >= 2 {
            // Strip surrounding [ and ] and escape </script> & <!-- so inline <script> can NEVER break!
            var inner = String(arrStr.dropFirst().dropLast())
            inner = inner.replacingOccurrences(of: "</", with: "<\\/")
            inner = inner.replacingOccurrences(of: "<!--", with: "<\\!--")
            inner = inner.replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            inner = inner.replacingOccurrences(of: "\u{2029}", with: "\\u2029")
            return inner
        }
        return "\"\""
    }

    final class Coordinator: NSObject, WKScriptMessageHandler {
        var measuredHeight: Binding<CGFloat>
        var lastLoadedKey: String = ""

        init(measuredHeight: Binding<CGFloat>) {
            self.measuredHeight = measuredHeight
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "cardHeight",
                  let num = message.body as? NSNumber else { return }
            let h = CGFloat(num.doubleValue)
            guard h.isFinite, h > 8 else { return }
            let clamped = max(32, min(460, h + 4))
            Task { @MainActor in
                if abs(self.measuredHeight.wrappedValue - clamped) > 2 {
                    self.measuredHeight.wrappedValue = clamped
                }
            }
        }
    }
}
