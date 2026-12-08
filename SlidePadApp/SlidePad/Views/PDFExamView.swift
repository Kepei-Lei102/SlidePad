import PDFKit
import PencilKit
import SwiftUI
import UIKit

private enum PDFExamNetwork {
    /// Dedicated proxy-free URLSession so campus Wi-Fi PAC/HTTP proxies never intercept local LAN / AWDL PDF fetches.
    static let directSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.connectionProxyDictionary = [:]
        cfg.waitsForConnectivity = false
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.timeoutIntervalForRequest = 15
        return URLSession(configuration: cfg)
    }()
}

/// Native iOS 16+ Exam PDF viewer powered by `PDFPageOverlayViewProvider` + `isInMarkupMode = true`:
/// - Fingers natively pinch-zoom, pan, scroll, and turn pages
/// - Apple Pencil writes directly onto per-page `PKCanvasView(drawingPolicy: .pencilOnly)` with ink locked to PDF page coordinates
/// - Holds iCloud security-scoped resource access for the entire active lifetime (released on disappear)
/// - Mirrors per-page ink 1:1 on External 4K HDMI Stage (`isStage: true`)!
struct PDFExamView: View {
    let url: URL
    let isStage: Bool
    @ObservedObject var store: PresentationStore

    @State private var document: PDFDocument?
    @State private var loadingError: String?
    @State private var accessedSecurityURL: URL?

    var body: some View {
        ZStack {
            Color.white
            if let doc = document {
                NativeMarkupPDFRepresentable(
                    document: doc,
                    isStage: isStage,
                    store: store
                )
            } else if let err = loadingError {
                VStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.largeTitle)
                        .foregroundColor(Color(hex: "#F2B53C"))
                    Text(err)
                        .foregroundColor(.secondary)
                }
            } else {
                ProgressView("加载 PDF 文档…")
                    .tint(Color(hex: "#17B3A3"))
            }
        }
        .task(id: url) {
            await loadPDF()
        }
        .onDisappear {
            releaseSecurityScope()
        }
    }

    private func releaseSecurityScope() {
        if let scoped = accessedSecurityURL {
            scoped.stopAccessingSecurityScopedResource()
            accessedSecurityURL = nil
        }
    }

    private func loadPDF() async {
        releaseSecurityScope()
        loadingError = nil

        if url.isFileURL {
            if url.startAccessingSecurityScopedResource() {
                accessedSecurityURL = url
            }
            if let doc = PDFDocument(url: url) {
                document = doc
                if !isStage {
                    store.markPDFDocumentLoaded(pageCount: doc.pageCount)
                }
            } else {
                loadingError = "无法读取本地 PDF 文件"
            }
            return
        }

        do {
            let (data, _) = try await PDFExamNetwork.directSession.data(from: url)
            if let doc = PDFDocument(data: data) {
                document = doc
                if !isStage {
                    store.markPDFDocumentLoaded(pageCount: doc.pageCount)
                }
            } else {
                loadingError = "PDF 数据格式无效"
            }
        } catch {
            loadingError = "加载失败：\(error.localizedDescription)"
        }
    }
}

private struct NativeMarkupPDFRepresentable: UIViewRepresentable {
    let document: PDFDocument
    let isStage: Bool
    @ObservedObject var store: PresentationStore

    func makeCoordinator() -> Coordinator {
        Coordinator(
            store: store,
            isStage: isStage,
            initialPenWidth: store.penWidth,
            initialHighlighterWidth: store.highlighterWidth
        )
    }

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.backgroundColor = .white
        view.displayMode = isStage ? .singlePage : .singlePageContinuous
        view.displayDirection = .vertical
        view.autoScales = true
        view.isUserInteractionEnabled = !isStage
        view.isInMarkupMode = !isStage
        view.pageOverlayViewProvider = context.coordinator

        context.coordinator.pdfView = view
        context.coordinator.document = document
        context.coordinator.beginProgrammaticPageJump()
        view.document = document

        let targetIdx = max(0, min(store.pdfPageIndex, max(0, document.pageCount - 1)))
        if let page = document.page(at: targetIdx) {
            view.go(to: page)
        }
        context.coordinator.lastObservedPageIndex = targetIdx
        context.coordinator.scheduleEndProgrammaticPageJump(delay: 0.25)

        context.coordinator.startObservingPageChanges(on: view)
        context.coordinator.registerMappersIfInteractive()
        return view
    }

    func updateUIView(_ view: PDFView, context: Context) {
        context.coordinator.document = document
        if !isStage {
            if view.bounds.width > 10, view.bounds.height > 10 {
                store.currentCanvasSize = view.bounds.size
            }
            context.coordinator.registerMappersIfInteractive()
            context.coordinator.ensureScrollObserverAttached(on: view)
        }

        if view.document !== document {
            context.coordinator.beginProgrammaticPageJump()
            context.coordinator.clearOverlays()
            view.document = document
            let targetIdx = max(0, min(store.pdfPageIndex, max(0, document.pageCount - 1)))
            if let targetPage = document.page(at: targetIdx) {
                view.go(to: targetPage)
            }
            context.coordinator.lastObservedPageIndex = targetIdx
            context.coordinator.scheduleEndProgrammaticPageJump(delay: 0.25)
            if !isStage {
                context.coordinator.ensureScrollObserverAttached(on: view)
            }
        }

        // Navigate PDFView when pageIndex changed via toolbar buttons or hardware arrow keys
        if let target = document.page(at: store.pdfPageIndex),
           view.currentPage !== target,
           context.coordinator.lastObservedPageIndex != store.pdfPageIndex {
            context.coordinator.beginProgrammaticPageJump()
            view.go(to: target)
            context.coordinator.lastObservedPageIndex = store.pdfPageIndex
            context.coordinator.scheduleEndProgrammaticPageJump(delay: 0.25)
        }

        // Sync active PencilKit tool, drawingPolicy, and canonical drawings across active page overlays
        context.coordinator.syncOverlaysFromStore()
    }

    static func dismantleUIView(_ uiView: PDFView, coordinator: Coordinator) {
        coordinator.stopObserving()
        coordinator.unregisterMappersIfInteractive()
        uiView.pageOverlayViewProvider = nil
        coordinator.clearOverlays()
    }

    final class Coordinator: NSObject, PDFPageOverlayViewProvider, PKCanvasViewDelegate, UIGestureRecognizerDelegate {
        let store: PresentationStore
        let isStage: Bool
        weak var pdfView: PDFView?
        weak var document: PDFDocument?

        private var pageToCanvas: [Int: ScalingPKCanvasView] = [:]
        private var canvasToPage: [ObjectIdentifier: Int] = [:]
        private var canvasToolKeys: [ObjectIdentifier: String] = [:]
        private var canvasEraseRecognizers: [ObjectIdentifier: (pan: UIPanGestureRecognizer, tap: UITapGestureRecognizer)] = [:]
        private var canvasLiveStreamRecognizers: [ObjectIdentifier: LivePencilStreamRecognizer] = [:]
        private var activePenWidth: CGFloat
        private var activeHighlighterWidth: CGFloat
        private var notificationObservers: [NSObjectProtocol] = []
        private var scrollOffsetObservation: NSKeyValueObservation?
        private weak var observedScrollView: UIScrollView?
        private var isCurtainActive: Bool = false
        private var updateDepth: Int = 0
        private var programmaticJumpToken: UInt64 = 0
        var isProgrammaticPageJump = false
        var lastObservedPageIndex: Int = 0

        init(
            store: PresentationStore,
            isStage: Bool,
            initialPenWidth: CGFloat = 3.6,
            initialHighlighterWidth: CGFloat = 24.0
        ) {
            self.store = store
            self.isStage = isStage
            self.activePenWidth = initialPenWidth
            self.activeHighlighterWidth = initialHighlighterWidth
        }

        deinit {
            stopObserving()
        }

        func beginProgrammaticPageJump() {
            programmaticJumpToken &+= 1
            isProgrammaticPageJump = true
        }

        func scheduleEndProgrammaticPageJump(delay: TimeInterval = 0.25) {
            let token = programmaticJumpToken
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.programmaticJumpToken == token else { return }
                self.isProgrammaticPageJump = false
            }
        }

        @MainActor
        func registerMappersIfInteractive() {
            guard !isStage else { return }
            store.registerPDFCoordinateMappers(
                owner: self,
                pointMapper: { [weak self] stagePt, stageSize in
                    self?.mapStagePointToPageLogical(stagePt, stageSize: stageSize)
                },
                curtainFractionMapper: { [weak self] stageY, stageSize in
                    self?.mapStageYToPageFraction(stageY, stageSize: stageSize)
                }
            )
        }

        func unregisterMappersIfInteractive() {
            guard !isStage else { return }
            let owner = self
            Task { @MainActor in
                owner.store.unregisterPDFCoordinateMappers(owner: owner)
            }
        }

        @MainActor
        func mapStagePointToPageLogical(_ stagePt: CGPoint, stageSize: CGSize) -> CGPoint? {
            guard let pdfView,
                  pdfView.bounds.width > 10,
                  pdfView.bounds.height > 10 else { return nil }

            let viewPt = stagePointToPDFViewPoint(stagePt, stageSize: stageSize, pdfViewBounds: pdfView.bounds.size)
            guard let uv = pdfViewPointToPageUV(viewPt, in: pdfView) else { return nil }
            let clampedU = max(0.0, min(1.0, uv.x))
            let clampedV = max(0.0, min(1.0, uv.y))
            return CGPoint(
                x: clampedU * SlidePadConstants.logicalWidth,
                y: clampedV * SlidePadConstants.logicalHeight
            )
        }

        @MainActor
        func mapStageYToPageFraction(_ stageY: CGFloat, stageSize: CGSize) -> CGFloat? {
            guard let pdfView,
                  pdfView.bounds.width > 10,
                  pdfView.bounds.height > 10 else { return nil }

            let viewY: CGFloat
            if stageSize.height > 10 {
                viewY = (stageY / stageSize.height) * pdfView.bounds.height
            } else {
                viewY = (stageY / SlidePadConstants.logicalHeight) * pdfView.bounds.height
            }
            let viewPt = CGPoint(x: pdfView.bounds.midX, y: viewY)
            guard let uv = pdfViewPointToPageUV(viewPt, in: pdfView) else { return nil }
            return uv.y
        }

        private func stagePointToPDFViewPoint(_ stagePt: CGPoint, stageSize: CGSize, pdfViewBounds: CGSize) -> CGPoint {
            let x: CGFloat
            let y: CGFloat
            if stageSize.width > 10, stageSize.height > 10 {
                x = (stagePt.x / stageSize.width) * pdfViewBounds.width
                y = (stagePt.y / stageSize.height) * pdfViewBounds.height
            } else {
                x = (stagePt.x / SlidePadConstants.logicalWidth) * pdfViewBounds.width
                y = (stagePt.y / SlidePadConstants.logicalHeight) * pdfViewBounds.height
            }
            return CGPoint(x: x, y: y)
        }

        @MainActor
        private func pdfViewPointToPageUV(_ viewPt: CGPoint, in pdfView: PDFView) -> CGPoint? {
            let targetIdx = store.pdfPageIndex

            // Primary path: convert directly into PDFKit's upright per-page overlay canvas.
            // Handles PDFView zoom, continuous vertical scroll offset, page margins, and page.rotation with 0.00px error.
            if let overlay = pageToCanvas[targetIdx],
               overlay.superview != nil,
               overlay.window != nil,
               overlay.bounds.width > 10,
               overlay.bounds.height > 10 {
                let overlayPt = pdfView.convert(viewPt, to: overlay)
                let u = overlayPt.x / overlay.bounds.width
                let v = overlayPt.y / overlay.bounds.height
                if u.isFinite && v.isFinite {
                    return CGPoint(x: u, y: v)
                }
            }

            // Fallback path: exact PDFKit page-coordinate conversion with full rotation handling.
            guard let page = pdfView.document?.page(at: targetIdx) ?? pdfView.currentPage else {
                return nil
            }
            let box = page.bounds(for: .cropBox)
            guard box.width > 1, box.height > 1 else { return nil }

            let pagePt = pdfView.convert(viewPt, to: page)
            let nx = (pagePt.x - box.minX) / box.width
            let ny = (pagePt.y - box.minY) / box.height
            let rot = ((page.rotation % 360) + 360) % 360

            let u: CGFloat
            let v: CGFloat
            switch rot {
            case 90:
                u = ny
                v = nx
            case 180:
                u = 1.0 - nx
                v = ny
            case 270:
                u = 1.0 - ny
                v = 1.0 - nx
            default:
                u = nx
                v = 1.0 - ny
            }
            guard u.isFinite && v.isFinite else { return nil }
            return CGPoint(x: u, y: v)
        }

        private func findPDFScrollView(in view: UIView) -> UIScrollView? {
            for sub in view.subviews {
                if let sv = sub as? UIScrollView, !(sv is PKCanvasView) {
                    return sv
                }
                if let nested = findPDFScrollView(in: sub) {
                    return nested
                }
            }
            return nil
        }

        func ensureScrollObserverAttached(on view: PDFView) {
            guard !isStage else { return }
            guard let sv = findPDFScrollView(in: view) else { return }
            if observedScrollView === sv, scrollOffsetObservation != nil { return }
            scrollOffsetObservation?.invalidate()
            observedScrollView = sv
            scrollOffsetObservation = sv.observe(\.contentOffset, options: [.new]) { [weak self] _, _ in
                guard let self, self.isCurtainActive else { return }
                Task { @MainActor [weak self] in
                    self?.store.syncCurtainForPDFViewportChange()
                }
            }
        }

        func startObservingPageChanges(on view: PDFView) {
            guard !isStage else { return }
            stopObserving()

            let pageObs = NotificationCenter.default.addObserver(
                forName: .PDFViewPageChanged,
                object: view,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.isProgrammaticPageJump,
                          let view = self.pdfView,
                          let doc = view.document,
                          let current = view.currentPage else { return }
                    let idx = doc.index(for: current)
                    guard idx != NSNotFound, idx >= 0 else { return }
                    self.lastObservedPageIndex = idx
                    if self.store.pdfPageIndex != idx {
                        self.store.setPDFPageIndex(idx, notifyServer: true, bumpRevision: false)
                    } else if self.isCurtainActive {
                        self.store.syncCurtainForPDFViewportChange()
                    }
                }
            }

            let scaleObs = NotificationCenter.default.addObserver(
                forName: .PDFViewScaleChanged,
                object: view,
                queue: .main
            ) { [weak self] _ in
                guard let self, self.isCurtainActive else { return }
                Task { @MainActor [weak self] in
                    self?.store.syncCurtainForPDFViewportChange()
                }
            }

            let visibleObs = NotificationCenter.default.addObserver(
                forName: .PDFViewVisiblePagesChanged,
                object: view,
                queue: .main
            ) { [weak self] _ in
                guard let self, self.isCurtainActive else { return }
                Task { @MainActor [weak self] in
                    self?.store.syncCurtainForPDFViewportChange()
                }
            }

            notificationObservers = [pageObs, scaleObs, visibleObs]
            ensureScrollObserverAttached(on: view)
        }

        func stopObserving() {
            for obs in notificationObservers {
                NotificationCenter.default.removeObserver(obs)
            }
            notificationObservers.removeAll()
            scrollOffsetObservation?.invalidate()
            scrollOffsetObservation = nil
            observedScrollView = nil
        }

        func clearOverlays() {
            for liveStream in canvasLiveStreamRecognizers.values {
                liveStream.pointToCanonical = nil
                liveStream.onBegan = nil
                liveStream.onMoved = nil
                liveStream.onEnded = nil
            }
            for canvas in pageToCanvas.values {
                canvas.delegate = nil
                canvas.onLayoutRescaleStart = nil
                canvas.onLayoutRescaleEnd = nil
            }
            pageToCanvas.removeAll()
            canvasToPage.removeAll()
            canvasToolKeys.removeAll()
            canvasEraseRecognizers.removeAll()
            canvasLiveStreamRecognizers.removeAll()
        }

        // MARK: - UIGestureRecognizerDelegate

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }

        @objc private func handlePDFDiagramEraseGesture(_ gr: UIGestureRecognizer) {
            guard let pdfView, pdfView.bounds.width > 10, pdfView.bounds.height > 10 else { return }
            let locInStage = gr.location(in: pdfView)
            let logicalPt = CGPoint(
                x: (locInStage.x / pdfView.bounds.width) * SlidePadConstants.logicalWidth,
                y: (locInStage.y / pdfView.bounds.height) * SlidePadConstants.logicalHeight
            )
            Task { @MainActor [weak self] in
                guard let self, self.store.activeTool == .eraser else { return }
                self.store.eraseDiagrams(near: logicalPt, radius: 24)
            }
        }

        // MARK: - PDFPageOverlayViewProvider

        func pdfView(_ view: PDFView, overlayViewFor page: PDFPage) -> UIView? {
            guard let doc = view.document ?? document else { return nil }
            let idx = doc.index(for: page)
            guard idx != NSNotFound else { return nil }

            if let existing = pageToCanvas[idx] {
                return existing
            }

            let canvas = ScalingPKCanvasView()
            canvas.backgroundColor = .clear
            canvas.isOpaque = false
            canvas.isScrollEnabled = false
            canvas.bounces = false
            canvas.overrideUserInterfaceStyle = .light
            canvas.delegate = isStage ? nil : self
            canvas.onLayoutRescaleStart = { [weak self] in self?.updateDepth += 1 }
            canvas.onLayoutRescaleEnd = { [weak self] in
                guard let self else { return }
                self.updateDepth = max(0, self.updateDepth - 1)
            }

            if !isStage {
                let erasePan = UIPanGestureRecognizer(target: self, action: #selector(handlePDFDiagramEraseGesture(_:)))
                erasePan.cancelsTouchesInView = false
                erasePan.delaysTouchesBegan = false
                erasePan.delegate = self
                canvas.addGestureRecognizer(erasePan)

                let eraseTap = UITapGestureRecognizer(target: self, action: #selector(handlePDFDiagramEraseGesture(_:)))
                eraseTap.cancelsTouchesInView = false
                eraseTap.delegate = self
                canvas.addGestureRecognizer(eraseTap)

                canvasEraseRecognizers[ObjectIdentifier(canvas)] = (erasePan, eraseTap)

                let liveStream = LivePencilStreamRecognizer(target: nil, action: nil)
                liveStream.delegate = self
                liveStream.isEnabled = false
                liveStream.pointToCanonical = { [weak canvas] pt in
                    guard let canvas, canvas.bounds.width > 10, canvas.bounds.height > 10 else { return nil }
                    return CGPoint(
                        x: (pt.x / canvas.bounds.width) * SlidePadConstants.logicalWidth,
                        y: (pt.y / canvas.bounds.height) * SlidePadConstants.logicalHeight
                    )
                }
                liveStream.onBegan = { [weak self] canonicalPt, pressure in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        if self.store.pdfPageIndex != idx {
                            self.lastObservedPageIndex = idx
                        }
                        self.store.beginLivePencilStroke(
                            canonicalPoint: canonicalPt,
                            pressure: pressure,
                            pdfPageIndex: idx
                        )
                    }
                }
                liveStream.onMoved = { [weak self] canonicalPt, pressure in
                    MainActor.assumeIsolated {
                        self?.store.appendLivePencilPoint(canonicalPoint: canonicalPt, pressure: pressure)
                    }
                }
                liveStream.onEnded = { [weak self] cancelled in
                    MainActor.assumeIsolated {
                        self?.store.endLivePencilStroke(cancelled: cancelled)
                    }
                }
                canvas.addGestureRecognizer(liveStream)
                canvasLiveStreamRecognizers[ObjectIdentifier(canvas)] = liveStream
            }

            pageToCanvas[idx] = canvas
            canvasToPage[ObjectIdentifier(canvas)] = idx

            Task { @MainActor in
                self.configure(canvas: canvas, pageIndex: idx)
            }
            return canvas
        }

        func pdfView(_ pdfView: PDFView, willDisplayOverlayView overlayView: UIView, for page: PDFPage) {
            guard let doc = pdfView.document ?? document,
                  let canvas = overlayView as? ScalingPKCanvasView else { return }
            let idx = doc.index(for: page)
            guard idx != NSNotFound else { return }
            Task { @MainActor in
                self.configure(canvas: canvas, pageIndex: idx)
            }
        }

        func pdfView(_ pdfView: PDFView, willEndDisplayingOverlayView overlayView: UIView, for page: PDFPage) {
            guard let doc = pdfView.document ?? document else { return }
            let idx = doc.index(for: page)
            if let canvas = overlayView as? ScalingPKCanvasView {
                let id = ObjectIdentifier(canvas)
                if let liveStream = canvasLiveStreamRecognizers.removeValue(forKey: id) {
                    liveStream.pointToCanonical = nil
                    liveStream.onBegan = nil
                    liveStream.onMoved = nil
                    liveStream.onEnded = nil
                }
                canvasToPage.removeValue(forKey: id)
                canvasToolKeys.removeValue(forKey: id)
                canvasEraseRecognizers.removeValue(forKey: id)
            }
            if idx != NSNotFound {
                pageToCanvas.removeValue(forKey: idx)
            }
        }

        @MainActor
        func syncOverlaysFromStore() {
            activePenWidth = store.penWidth
            activeHighlighterWidth = store.highlighterWidth
            isCurtainActive = store.curtainEnabled && !store.board.active
            for (idx, canvas) in pageToCanvas {
                configure(canvas: canvas, pageIndex: idx)
            }
        }

        @MainActor
        private func resolvedOverlayHeight(for canvas: ScalingPKCanvasView, pageIndex idx: Int) -> CGFloat {
            if canvas.bounds.height > 10 {
                return canvas.bounds.height
            }
            if let page = (pdfView?.document ?? document)?.page(at: idx) {
                let rect = page.bounds(for: .cropBox)
                let rot = ((page.rotation % 360) + 360) % 360
                let h = (rot == 90 || rot == 270) ? rect.width : rect.height
                if h > 10 { return h }
            }
            return SlidePadConstants.logicalHeight
        }

        @MainActor
        private func configure(canvas: ScalingPKCanvasView, pageIndex idx: Int) {
            updateDepth += 1
            defer { updateDepth = max(0, updateDepth - 1) }

            activePenWidth = store.penWidth
            activeHighlighterWidth = store.highlighterWidth

            let usesPencilKit: Bool
            switch store.activeTool {
            case .pen, .highlighter, .eraser:
                usesPencilKit = true
            case .laser, .diagram:
                usesPencilKit = false
            }

            canvas.isUserInteractionEnabled = !isStage && !store.board.active && usesPencilKit
            canvas.drawingPolicy = store.penOnly ? .pencilOnly : .anyInput

            if !isStage {
                let touchTypes: [NSNumber] = store.penOnly
                    ? [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
                    : [NSNumber(value: UITouch.TouchType.pencil.rawValue), NSNumber(value: UITouch.TouchType.direct.rawValue)]
                let canvasID = ObjectIdentifier(canvas)
                if let (erasePan, eraseTap) = canvasEraseRecognizers[canvasID] {
                    erasePan.allowedTouchTypes = touchTypes
                    eraseTap.allowedTouchTypes = touchTypes
                }
                if let liveStream = canvasLiveStreamRecognizers[canvasID] {
                    liveStream.allowedTouchTypes = touchTypes
                    liveStream.isEnabled = !store.board.active && store.isLiveInkStreamEnabled && (store.activeTool == .pen || store.activeTool == .highlighter)
                }
            }

            if !isStage {
                let overlayHeight = resolvedOverlayHeight(for: canvas, pageIndex: idx)
                let pageScale = max(0.4, min(3.0, overlayHeight / SlidePadConstants.logicalHeight))
                let penBucket = Int((store.penWidth * 10).rounded())
                let hlBucket = Int((store.highlighterWidth * 10).rounded())
                let heightBucket = Int(overlayHeight.rounded())
                let toolKey = "\(store.activeTool)|\(store.selectedColor.hex)|p\(penBucket)|h\(hlBucket)|H\(heightBucket)"
                let canvasID = ObjectIdentifier(canvas)
                if canvasToolKeys[canvasID] != toolKey {
                    canvasToolKeys[canvasID] = toolKey
                    let color = store.selectedColor.uiColor
                    switch store.activeTool {
                    case .pen:
                        let desiredWidth = store.penWidth * 1.15 * pageScale
                        let validRange = PKInkingTool.InkType.pen.validWidthRange
                        let clampedWidth = max(validRange.lowerBound, min(validRange.upperBound, desiredWidth))
                        canvas.tool = PKInkingTool(.pen, color: color, width: clampedWidth)
                    case .highlighter:
                        let desiredWidth = store.highlighterWidth * pageScale
                        let validRange = PKInkingTool.InkType.marker.validWidthRange
                        let clampedWidth = max(validRange.lowerBound, min(validRange.upperBound, desiredWidth))
                        canvas.tool = PKInkingTool(.marker, color: color.withAlphaComponent(0.36), width: clampedWidth)
                    case .eraser:
                        canvas.tool = PKEraserTool(.vector)
                    default:
                        break
                    }
                }
            }

            let key = store.pageKey(forPDFPage: idx)
            let target = store.drawings[key] ?? PKDrawing()
            let targetRevision = isStage
                ? (store.drawingRevision &+ store.externalDrawingVersion)
                : store.drawingRevision
            canvas.applyCanonicalDrawingIfNeeded(target, revision: targetRevision, pageKey: key)
        }

        // MARK: - PKCanvasViewDelegate

        func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
            guard !isStage, updateDepth == 0,
                  let idx = canvasToPage[ObjectIdentifier(canvasView)] else { return }
            let size = canvasView.bounds.size
            guard size.width > 10, size.height > 10 else { return }
            let rawDrawing = canvasView.drawing
            let scaling = canvasView as? ScalingPKCanvasView
            let previousCount = scaling?.canonicalDrawing.strokes.count ?? 0
            if rawDrawing.strokes.count > previousCount {
                StrokeConverter.registerLogicalWidths(
                    forNewStrokesIn: rawDrawing,
                    startingAt: previousCount,
                    penWidth: activePenWidth,
                    highlighterWidth: activeHighlighterWidth
                )
            }
            let canonical = StrokeConverter.normalize(rawDrawing, from: size)
            scaling?.canonicalDrawing = canonical
            let capturedRevision = scaling?.lastAppliedRevision

            Task { @MainActor in
                if let capturedRevision, capturedRevision != .max, self.store.drawingRevision != capturedRevision {
                    return
                }
                let key = self.store.pageKey(forPDFPage: idx)
                if self.store.pdfPageIndex != idx {
                    self.lastObservedPageIndex = idx
                    self.store.setPDFPageIndex(idx, notifyServer: true, bumpRevision: false)
                }
                self.store.updateCanonicalDrawing(canonical, forPageKey: key)
            }
        }
    }
}

/// Private Teacher-Only scrollable Mark Scheme PDF viewer (shown ONLY on iPad drawer, never on Stage!).
/// Keeps document and scroll position alive when drawer collapses, displays live page number,
/// includes header close `✕` button, and properly holds security-scoped access until disappear.
struct TeacherAnswerPeekView: View {
    let url: URL
    let onClose: () -> Void

    @State private var document: PDFDocument?
    @State private var currentPage: Int = 1
    @State private var totalPages: Int = 1
    @State private var accessedSecurityURL: URL?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Label("参考答案", systemImage: "eye.slash.fill")
                    .font(.caption.bold())
                    .foregroundColor(Color(hex: "#F2B53C"))

                Text("仅本机 · 投屏隐藏")
                    .font(.caption2)
                    .foregroundColor(.white.opacity(0.68))

                Spacer()

                Text("\(currentPage)/\(totalPages)")
                    .font(.caption2.monospacedDigit().bold())
                    .foregroundColor(.white.opacity(0.85))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.white.opacity(0.12), in: Capsule())

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.caption.bold())
                        .foregroundColor(.white.opacity(0.88))
                        .frame(width: 30, height: 30)
                        .background(Color.white.opacity(0.12), in: Circle())
                }
                .accessibilityLabel("关闭参考答案")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Color(hex: "#151B3C"))

            if let doc = document {
                ScrollableAnswerPDFRepresentable(
                    document: doc,
                    currentPage: $currentPage
                )
            } else {
                ProgressView("加载参考答案 PDF…")
                    .tint(Color(hex: "#17B3A3"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.white)
            }
        }
        .task(id: url) {
            await loadAnswerPDF()
        }
        .onDisappear {
            if let scoped = accessedSecurityURL {
                scoped.stopAccessingSecurityScopedResource()
                accessedSecurityURL = nil
            }
        }
    }

    private func loadAnswerPDF() async {
        if let scoped = accessedSecurityURL {
            scoped.stopAccessingSecurityScopedResource()
            accessedSecurityURL = nil
        }
        if url.isFileURL {
            if url.startAccessingSecurityScopedResource() {
                accessedSecurityURL = url
            }
            if let doc = PDFDocument(url: url) {
                document = doc
                totalPages = max(1, doc.pageCount)
                currentPage = 1
            }
        } else if let (data, _) = try? await PDFExamNetwork.directSession.data(from: url),
                  let doc = PDFDocument(data: data) {
            document = doc
            totalPages = max(1, doc.pageCount)
            currentPage = 1
        }
    }
}

private struct ScrollableAnswerPDFRepresentable: UIViewRepresentable {
    let document: PDFDocument
    @Binding var currentPage: Int

    func makeCoordinator() -> Coordinator {
        Coordinator(currentPage: $currentPage)
    }

    func makeUIView(context: Context) -> PDFView {
        let v = PDFView()
        v.document = document
        v.displayMode = .singlePageContinuous
        v.autoScales = true
        v.backgroundColor = UIColor.systemGray6
        context.coordinator.observe(v)
        return v
    }

    func updateUIView(_ uiView: PDFView, context: Context) {
        if uiView.document !== document {
            uiView.document = document
        }
    }

    static func dismantleUIView(_ uiView: PDFView, coordinator: Coordinator) {
        coordinator.stop()
    }

    final class Coordinator {
        @Binding var currentPage: Int
        private var observer: NSObjectProtocol?

        init(currentPage: Binding<Int>) {
            self._currentPage = currentPage
        }

        func observe(_ view: PDFView) {
            stop()
            observer = NotificationCenter.default.addObserver(
                forName: .PDFViewPageChanged,
                object: view,
                queue: .main
            ) { [weak self, weak view] _ in
                guard let self, let view, let doc = view.document, let page = view.currentPage else { return }
                let idx = doc.index(for: page)
                if idx != NSNotFound {
                    self.currentPage = idx + 1
                }
            }
        }

        func stop() {
            if let observer {
                NotificationCenter.default.removeObserver(observer)
                self.observer = nil
            }
        }
    }
}
