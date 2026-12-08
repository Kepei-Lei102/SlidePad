import Combine
import Foundation
import PDFKit
import PencilKit
import SwiftUI
import UIKit
import WebKit

/// Synchronous, zero-latency UIKit gate driven by M5 Apple Pencil 12mm Hover
/// + 250ms palm-rejection cooldown.
/// When Pencil is NOT hovering (and fallback `penOnly == true` on HTML slides),
/// both `PKCanvasView` and the UIKit Diagram/Laser overlay have `isUserInteractionEnabled = false`,
/// allowing 100% of finger taps, swipes, scrolling, sliders, Reveal navigation, and Python inputs
/// to reach `WKWebView` natively!
@MainActor
final class PencilStageGate {
    weak var canvasView: PKCanvasView?
    weak var overlayView: UIView?

    private(set) var isHoveringStage: Bool = false
    private(set) var isStroking: Bool = false

    /// True while Apple Pencil is hovering within 12mm, actively drawing, or inside the 250ms palm-rejection cooldown.
    var isPencilActive: Bool {
        isHoveringStage || isStroking || cooldownTask != nil
    }

    private var cooldownTask: Task<Void, Never>?
    private var currentUsesPencilKit: Bool = true
    private var currentUsesOverlay: Bool = false
    private var currentAllowAllTouch: Bool = false
    private var currentAlwaysActiveCanvas: Bool = false // e.g., Scratchpad mode

    func configure(
        usesPencilKit: Bool,
        usesOverlay: Bool,
        allowAllTouch: Bool,
        alwaysActiveCanvas: Bool
    ) {
        currentUsesPencilKit = usesPencilKit
        currentUsesOverlay = usesOverlay
        currentAllowAllTouch = allowAllTouch
        currentAlwaysActiveCanvas = alwaysActiveCanvas
        applyGateState()
    }

    func hoverBeganOrChanged() {
        cooldownTask?.cancel()
        cooldownTask = nil
        if !isHoveringStage {
            isHoveringStage = true
            applyGateState()
        }
    }

    func hoverEnded() {
        isHoveringStage = false
        scheduleCooldownIfIdle()
    }

    func strokeBegan() {
        cooldownTask?.cancel()
        cooldownTask = nil
        isStroking = true
        applyGateState()
    }

    func strokeEnded() {
        isStroking = false
        scheduleCooldownIfIdle()
    }

    func reset() {
        cooldownTask?.cancel()
        cooldownTask = nil
        isHoveringStage = false
        isStroking = false
        applyGateState()
    }

    private func scheduleCooldownIfIdle() {
        guard !isStroking, !isHoveringStage else { return }
        cooldownTask?.cancel()
        cooldownTask = Task { @MainActor [weak self] in
            // 250ms palm-rejection cooldown after Pencil leaves hover/glass
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled, let self else { return }
            self.cooldownTask = nil
            if !self.isHoveringStage && !self.isStroking {
                self.applyGateState()
            }
        }
    }

    private func applyGateState() {
        let pencilWindowOpen = isHoveringStage || isStroking || cooldownTask != nil || currentAllowAllTouch
        let canvasActive = currentUsesPencilKit && (currentAlwaysActiveCanvas || pencilWindowOpen)
        let overlayActive = currentUsesOverlay && (currentAlwaysActiveCanvas || pencilWindowOpen)

        if let canvasView, canvasView.isUserInteractionEnabled != canvasActive {
            canvasView.isUserInteractionEnabled = canvasActive
        }
        if let overlayView, overlayView.isUserInteractionEnabled != overlayActive {
            overlayView.isUserInteractionEnabled = overlayActive
        }
    }
}

/// Live loading/error state of the active HTML slide `WKWebView` so the presenter
/// never sees an unexplained solid `#151B3C` blank screen on CDN timeout or tunnel error.
enum SlideLoadPhase: Equatable {
    case idle
    case loading
    case loaded
    case slowWarning(String)
    case failed(String)
}

/// Central shared state observed simultaneously by the iPad presenter UI
/// and the External Display (HDMI / AirPlay) 4K Stage window.
@MainActor
final class PresentationStore: ObservableObject {
    static let shared = PresentationStore()

    // Services
    let bonjour = BonjourBrowser()
    let p2pClient = P2PTunnelClient()
    let syncClient = SyncClient()
    let localServer = LocalHTTPServer()
    let pencilGate = PencilStageGate()

    // Mirrored SyncClient status (fixes SwiftUI nested ObservableObject non-refresh bug!)
    @Published var isSyncConnected: Bool = false
    @Published var syncClients: ClientCounts = ClientCounts()

    // Connection / Library
    @Published var connectedServerURL: URL?
    @Published var serverInfo: ServerInfoResponse?
    @Published var isUsingP2PTunnel: Bool = false
    @Published var connectedMacDisplayName: String = ""
    @Published private(set) var isConnectingP2P: Bool = false
    @Published var localFolderURL: URL?
    @Published var localBaseURL: URL?
    @Published var localDecks: [DeckItem] = []
    @Published var localPDFs: [PDFExamItem] = []
    @Published var connectionError: String?
    @Published var isLoadingLocalFolder: Bool = false

    // Active Content
    @Published var activeContent: PresentationContent?
    @Published var slideLoadPhase: SlideLoadPhase = .idle
    @Published var slideReloadToken: UInt64 = 0
    @Published var revealState = RevealStateModel()
    @Published var revealRoutes = RevealRoutes()
    @Published var slideViewportRect: NormalizedSlideRect = .full
    @Published var pdfPageIndex: Int = 0
    @Published var pdfPageCount: Int = 1

    // Canonical 1280×720 PencilKit Drawings keyed by namespaced pageKey
    // ("\(docID)::slide::\(h)-\(v)", "\(docID)::board::\(idx)", "\(docID)::pdf::\(page)")
    @Published var drawings: [String: PKDrawing] = [:]
    // Lightweight revision counter eliminating PKDrawing.dataRepresentation() in 120Hz updateUIView!
    @Published var drawingRevision: UInt64 = 0
    // Monotonic counter bumped on local strokes so External 4K HDMI Stage re-renders live without disturbing iPad PKCanvasView.
    @Published var externalDrawingVersion: UInt64 = 0

    // CS & Math Vector Diagrams / Shapes keyed by namespaced pageKey (canonical 1280×720)
    @Published var diagrams: [String: [VectorStroke]] = [:]
    @Published var activePreviewDiagram: VectorStroke?

    // Real-Time AI Injected Cards keyed by canonical slideKey ("0-0", "pdf:page-0", "board:0")
    @Published var cardsBySlide: [String: [InjectedCard]] = [:]

    // Apple Pencil Pro Squeeze Hover Radial Palette & Barrel Roll Highlighter Width
    @Published var isRadialPaletteVisible: Bool = false
    @Published var radialPaletteAnchor: CGPoint = .zero
    @Published var pencilRollWidthFactor: CGFloat = 1.0

    // PDF Export progress state
    @Published var isExportingPDF: Bool = false

    // Scratchpad Board
    @Published var board = BoardStateModel()

    // Tool & Ink state
    @Published var activeTool: ActiveTool = .pen
    @Published var selectedColor: InkColorPreset = InkColorPreset.presets[0]
    @Published var penWidth: CGFloat = 3.6 {
        didSet {
            let clamped = max(1.0, min(16.0, penWidth))
            if clamped != penWidth {
                penWidth = clamped
                return
            }
            UserDefaults.standard.set(Double(clamped), forKey: Self.penWidthKey)
        }
    }
    @Published var highlighterWidth: CGFloat = 24.0 {
        didSet {
            let clamped = max(8.0, min(44.0, highlighterWidth))
            if clamped != highlighterWidth {
                highlighterWidth = clamped
                return
            }
            UserDefaults.standard.set(Double(clamped), forKey: Self.highlighterWidthKey)
        }
    }
    /// Default TRUE = M5 Apple Pencil-only drawing & 100% native finger control.
    /// Toggle OFF via overflow `•••` menu ("全触画") for capacitive styluses / finger drawing.
    @Published var penOnly: Bool = true
    /// Optional real-time live ink streaming to Mac Stage while drawing (default `false` for battery savings).
    @Published var isLiveInkStreamEnabled: Bool = false {
        didSet {
            UserDefaults.standard.set(isLiveInkStreamEnabled, forKey: Self.liveInkStreamEnabledKey)
        }
    }
    /// Optional auto-switch back to pen after placing one diagram ("放完回钢笔").
    @Published var returnToPenAfterDiagram: Bool = false

    // Laser pointer (canonical 1280×720) + 280ms decaying comet trail
    @Published var laserPoint: CGPoint?
    @Published var laserActive: Bool = false
    @Published var laserTrail: [LaserTrailPoint] = []

    // Answer Curtain (synced to Mac Stage & External HDMI Stage!)
    @Published var curtainEnabled: Bool = false
    /// 0.0 (top) ... 1.0 (bottom): area BELOW curtainFraction is covered!
    @Published var curtainFraction: CGFloat = 0.55

    // Stage Viewport Pinch-to-Zoom & Pan (1.0x ... 4.0x)
    // Dual-Mode: default `false` ("仅本机书写"), 1-tap toggle `true` ("大屏同步中")
    @Published var isViewportZoomSynced: Bool = false {
        didSet {
            UserDefaults.standard.set(isViewportZoomSynced, forKey: Self.syncZoomToStageKey)
        }
    }
    @Published var viewportScale: CGFloat = 1.0
    @Published var viewportOffsetX: CGFloat = 0.0
    @Published var viewportOffsetY: CGFloat = 0.0

    // Synced Classroom Blank Screen (Black/White pause) & Countdown Timer
    @Published var blankMode: BlankScreenMode = .none
    @Published var classroomTimer = ClassroomTimerModel()

    /// Private Teacher Mark Scheme Peek (NEVER shown on External HDMI/AirPlay Stage or Mac Stage!)
    @Published var showAnswerPeek: Bool = false

    // Undo / Redo Toast state
    @Published var clearToastVisible: Bool = false
    @Published var statusToastMessage: String?

    // External display status
    @Published var hasExternalDisplay: Bool = false

    // Publishers
    let webCommandSubject = PassthroughSubject<WebViewCommand, Never>()
    let stageDomEventSubject = PassthroughSubject<DomEventPayload, Never>()
    var currentCanvasSize: CGSize = SlidePadConstants.logicalSize

    // Exact PDF stage-to-page coordinate mappers registered by active interactive PDFExamView (!isStage)
    var pdfStageToPageMapper: ((CGPoint, CGSize) -> CGPoint?)?
    var pdfStageYToPageFractionMapper: ((CGFloat, CGSize) -> CGFloat?)?
    private var pdfMapperOwnerID: ObjectIdentifier?
    private var pdfDiagramPageStrokes: [String: VectorStroke] = [:]
    private var pdfCurtainTrailingSyncTask: Task<Void, Never>?

    enum WebViewCommand {
        case left
        case right
        case up
        case down
        case setState(RevealStateModel)
        case setZoomLock(Bool)
    }

    private var previousDrawingTool: ActiveTool = .pen
    private var undoStacks: [String: [PageSnapshot]] = [:]
    private var redoStacks: [String: [PageSnapshot]] = [:]
    private var clearToastTask: Task<Void, Never>?
    private var statusToastTask: Task<Void, Never>?
    private var webZoomLocked: Bool = false
    private var webZoomUnlockTask: Task<Void, Never>?
    private var lastLaserSendTime: TimeInterval = 0
    private var lastCurtainSendTime: TimeInterval = 0
    private var lastViewportSendTime: TimeInterval = 0
    private var liveStrokeId: String?
    private var liveStrokePendingCleanupId: String?
    private var liveStrokeIsBoard: Bool = false
    private var liveStrokeIsPDF: Bool = false
    private var lastStreamedPoint: CGPoint?
    private var lastStreamFlushTime: TimeInterval = 0
    private var pendingStreamPoints: [[Double]] = []
    private var liveStrokeFlushTask: Task<Void, Never>?
    private var liveStrokeCleanupTask: Task<Void, Never>?
    private var liveInkSyncGeneration: UInt64 = 0
    private var pendingRemoteViewport: ViewportStateModel?
    private var baselineRollAngle: CGFloat?
    private var cancellables = Set<AnyCancellable>()
    private var hasAttemptedP2PAutoReconnect = false
    private var pdfDocumentLoaded = false
    private var activeRemotePDFFile: String?
    private var isRecoveringP2P = false

    /// Proxy-free URLSession for Mac REST API calls (consistent with SyncClient so AWDL loopback / LAN never hit campus proxies).
    private let directAPISession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.connectionProxyDictionary = [:]
        cfg.waitsForConnectivity = false
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.timeoutIntervalForRequest = 10
        return URLSession(configuration: cfg)
    }()

    private static let lastMacURLKey = "SlidePad.lastMacURL"
    private static let lastP2PMacNameKey = "SlidePad.lastP2PMacName"
    private static let lastFolderBookmarkKey = "SlidePad.lastLocalFolderBookmark"
    private static let penWidthKey = "SlidePad.penWidth"
    private static let highlighterWidthKey = "SlidePad.highlighterWidth"
    private static let syncZoomToStageKey = "SlidePad.syncZoomToStage"
    private static let liveInkStreamEnabledKey = "SlidePad.liveInkStreamEnabled"

    private init() {
        if let savedPen = UserDefaults.standard.object(forKey: Self.penWidthKey) as? Double, savedPen.isFinite {
            self.penWidth = max(1.0, min(16.0, CGFloat(savedPen)))
        }
        if let savedHighlighter = UserDefaults.standard.object(forKey: Self.highlighterWidthKey) as? Double, savedHighlighter.isFinite {
            self.highlighterWidth = max(8.0, min(44.0, CGFloat(savedHighlighter)))
        }
        self.isViewportZoomSynced = UserDefaults.standard.bool(forKey: Self.syncZoomToStageKey)
        self.isLiveInkStreamEnabled = UserDefaults.standard.bool(forKey: Self.liveInkStreamEnabledKey)
        purgeLegacyDiskNotes()

        syncClient.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        p2pClient.$discoveredP2PMacs
            .receive(on: DispatchQueue.main)
            .sink { [weak self] macs in
                self?.attemptP2PAutoReconnectIfNeeded(from: macs)
            }
            .store(in: &cancellables)

        p2pClient.onTunnelInterrupted = { [weak self] in
            Task { @MainActor [weak self] in
                await self?.recoverP2PTunnelIfNeeded()
            }
        }

        syncClient.onPresenceUpdated = { [weak self] clients, connected in
            guard let self else { return }
            self.syncClients = clients
            self.isSyncConnected = connected && self.syncClient.isDeckSyncActive
        }

        syncClient.onRevealStateReceived = { [weak self] rev in
            guard let self else { return }
            let slideChanged = (self.revealState.slideKey != rev.slideKey)
            self.revealState = rev
            self.webCommandSubject.send(.setState(rev))
            if slideChanged {
                self.cancelActiveLiveStroke(notifyServer: false)
                self.drawingRevision &+= 1
                self.resetViewport(animated: false, notifyServer: false)
            }
        }

        syncClient.onPDFStateReceived = { [weak self] pageIndex in
            guard let self, self.isViewingPDF else { return }
            let clamped = self.pdfDocumentLoaded
                ? max(0, min(max(1, self.pdfPageCount) - 1, pageIndex))
                : max(0, pageIndex)
            if self.pdfPageIndex != clamped {
                self.cancelActiveLiveStroke(notifyServer: false)
                self.pdfPageIndex = clamped
                self.drawingRevision &+= 1
            }
        }

        syncClient.onBoardStateReceived = { [weak self] bd in
            guard let self else { return }
            let boardChanged = (self.board.active != bd.active) || (self.board.pageIndex != bd.pageIndex)
            self.board = bd
            self.drawingRevision &+= 1
            if boardChanged {
                self.cancelActiveLiveStroke(notifyServer: false)
                self.resetViewport(animated: false, notifyServer: false)
            }
        }

        syncClient.onCurtainStateReceived = { [weak self] curtain in
            guard let self else { return }
            self.curtainEnabled = curtain.enabled
            self.curtainFraction = max(0.08, min(0.88, CGFloat(curtain.fraction)))
        }

        syncClient.onViewportStateReceived = { [weak self] vp in
            guard let self else { return }
            self.applyRemoteViewport(vp)
        }

        syncClient.onBlankStateReceived = { [weak self] mode in
            guard let self else { return }
            withAnimation(.easeInOut(duration: 0.18)) {
                self.blankMode = mode
            }
        }

        syncClient.onTimerStateReceived = { [weak self] timer in
            guard let self else { return }
            self.classroomTimer = timer
        }

        syncClient.onSyncFullReceived = { [weak self] payload in
            self?.handleSyncFull(payload)
        }

        syncClient.onSetStrokesReceived = { [weak self] target, slideKey, pageIndex, strokes in
            self?.handleRemoteSetStrokes(target: target, slideKey: slideKey, pageIndex: pageIndex, strokes: strokes)
        }

        syncClient.onCardUpsertReceived = { [weak self] slideKey, card in
            self?.handleRemoteCardUpsert(slideKey: slideKey, card: card)
        }

        syncClient.onCardRemoveReceived = { [weak self] slideKey, cardId in
            self?.handleRemoteCardRemove(slideKey: slideKey, cardId: cardId)
        }

        syncClient.onCardClearReceived = { [weak self] slideKey in
            self?.handleRemoteCardClear(slideKey: slideKey)
        }

        syncClient.onNavigateDeckReceived = { [weak self] deckFile, query in
            self?.handleRemoteNavigateDeck(deckFile: deckFile, query: query)
        }

        syncClient.onLibraryUpdatedReceived = { [weak self] in
            guard let self else { return }
            Task { @MainActor [weak self] in
                await self?.refreshServerInfo()
            }
        }

        syncClient.onNavCommandReceived = { [weak self] action in
            guard let self else { return }
            switch action.lowercased() {
            case "next", "right":
                self.navigateDirection(.right)
            case "prev", "left":
                self.navigateDirection(.left)
            case "up":
                self.navigateDirection(.up)
            case "down":
                self.navigateDirection(.down)
            default:
                break
            }
        }
    }

    // MARK: - Namespaced Page Keys & Accessors

    var activeDocID: String {
        activeContent?.docID ?? "default"
    }

    var baseURL: URL? {
        connectedServerURL ?? localBaseURL
    }

    /// Canonical cross-platform slide/page key matching `slidepad/server.py` (`"0-0"`, `"pdf:page-0"`, `"board:0"`).
    var activeAnnotationKey: String {
        if board.active {
            return "board:\(board.pageIndex)"
        }
        switch activeContent {
        case .pdfExam:
            return "pdf:page-\(pdfPageIndex)"
        default:
            return revealState.slideKey
        }
    }

    var currentCards: [InjectedCard] {
        cardsBySlide[activeAnnotationKey] ?? []
    }

    var currentPublishedCards: [InjectedCard] {
        currentCards.filter { $0.published }
    }

    var effectiveHighlighterWidth: CGFloat {
        max(8.0, min(44.0, highlighterWidth * pencilRollWidthFactor))
    }

    func pageKey(forSlide slideKey: String, docID: String? = nil) -> String {
        "\(docID ?? activeDocID)::slide::\(slideKey)"
    }

    func pageKey(forBoardPage idx: Int, docID: String? = nil) -> String {
        "\(docID ?? activeDocID)::board::\(idx)"
    }

    func pageKey(forPDFPage idx: Int, docID: String? = nil) -> String {
        "\(docID ?? activeDocID)::pdf::\(idx)"
    }

    var currentPageKey: String {
        if board.active {
            return pageKey(forBoardPage: board.pageIndex)
        }
        switch activeContent {
        case .pdfExam:
            return pageKey(forPDFPage: pdfPageIndex)
        default:
            return pageKey(forSlide: revealState.slideKey)
        }
    }

    var currentDrawing: PKDrawing {
        drawings[currentPageKey] ?? PKDrawing()
    }

    var currentDiagrams: [VectorStroke] {
        diagrams[currentPageKey] ?? []
    }

    var canUndo: Bool {
        !(undoStacks[currentPageKey]?.isEmpty ?? true)
    }

    var canRedo: Bool {
        !(redoStacks[currentPageKey]?.isEmpty ?? true)
    }

    /// Updates the canonical `1280×720` drawing produced by `PKCanvasView` on the active or specified page.
    func updateCanonicalDrawing(_ newDrawing: PKDrawing, forPageKey key: String? = nil, recordUndo: Bool = true) {
        if isRadialPaletteVisible {
            isRadialPaletteVisible = false
        }
        let targetKey = key ?? currentPageKey
        let prev = drawings[targetKey] ?? PKDrawing()
        if recordUndo && prev.strokes.count != newDrawing.strokes.count {
            pushUndoSnapshot(for: targetKey, drawing: prev, diagrams: diagrams[targetKey] ?? [])
        }
        drawings[targetKey] = newDrawing
        externalDrawingVersion &+= 1
        if targetKey == currentPageKey {
            syncCurrentPageInkToMac()
        }
    }

    /// Programmatically bumps revision so PKCanvasView & ExternalPencilRenderView sync immediately.
    func bumpDrawingRevision() {
        drawingRevision &+= 1
    }

    // MARK: - Connection Preferences & Session-Only Ink Cleanup

    var savedMacAddressString: String {
        UserDefaults.standard.string(forKey: Self.lastMacURLKey) ?? ""
    }

    func restoreLastLocalFolderIfAvailable() {
        guard localFolderURL == nil,
              let data = UserDefaults.standard.data(forKey: Self.lastFolderBookmarkKey) else { return }
        var stale = false
        guard let url = try? URL(
            resolvingBookmarkData: data,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        ) else { return }
        Task {
            await loadLocalFolder(url, persistBookmark: stale)
        }
    }

    /// Session-only ink policy: remove any legacy `SlidePadNotes/` files persisted on disk by older builds
    /// so previous test/class strokes never reappear across app restarts.
    private func purgeLegacyDiskNotes() {
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            if let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
                let legacyDir = appSupport.appendingPathComponent("SlidePadNotes", isDirectory: true)
                if fm.fileExists(atPath: legacyDir.path) {
                    try? fm.removeItem(at: legacyDir)
                }
            }
            let tmpLegacyDir = fm.temporaryDirectory.appendingPathComponent("SlidePadNotes", isDirectory: true)
            if fm.fileExists(atPath: tmpLegacyDir.path) {
                try? fm.removeItem(at: tmpLegacyDir)
            }
        }
    }

    // MARK: - Mac Connection

    func connectToP2PMac(_ mac: DiscoveredP2PMac) async {
        guard !isConnectingP2P else { return }
        isConnectingP2P = true
        defer { isConnectingP2P = false }

        hasAttemptedP2PAutoReconnect = true
        connectionError = nil
        do {
            let tunnelURL = try await p2pClient.startTunnel(to: mac)
            await connectToMac(baseURL: tunnelURL, displayName: mac.name)
            if connectedServerURL == tunnelURL {
                isUsingP2PTunnel = true
                connectedMacDisplayName = mac.name
                UserDefaults.standard.set(mac.name, forKey: Self.lastP2PMacNameKey)
            } else {
                p2pClient.stopTunnel()
                isUsingP2PTunnel = false
                connectedMacDisplayName = ""
            }
        } catch {
            p2pClient.stopTunnel()
            isUsingP2PTunnel = false
            connectedMacDisplayName = ""
            connectionError = error.localizedDescription
        }
    }

    func connectToMac(baseURL: URL, displayName: String? = nil) async {
        connectionError = nil
        let isLoopbackP2P = (baseURL.host == "127.0.0.1")
        if !isLoopbackP2P {
            p2pClient.stopTunnel()
            isUsingP2PTunnel = false
        }
        do {
            let info = try await syncClient.fetchServerInfo(baseURL: baseURL)
            let cleanURL = syncClient.serverBaseURL ?? baseURL
            connectedServerURL = cleanURL
            serverInfo = info
            syncClients = info.clients
            if isLoopbackP2P {
                isUsingP2PTunnel = true
                if let displayName, !displayName.isEmpty {
                    connectedMacDisplayName = displayName
                } else if let activeName = p2pClient.activeP2PName {
                    connectedMacDisplayName = activeName
                }
            } else {
                isUsingP2PTunnel = false
                connectedMacDisplayName = displayName ?? (cleanURL.host ?? cleanURL.absoluteString)
                UserDefaults.standard.set(cleanURL.absoluteString, forKey: Self.lastMacURLKey)
            }
            if activeContent == nil {
                syncClient.connectWebSocket(deck: "*", query: "")
            }
        } catch {
            connectionError = error.localizedDescription
        }
    }

    func disconnectMac() {
        cancelActiveLiveStroke(notifyServer: false)
        hasAttemptedP2PAutoReconnect = true
        syncClient.disconnectWebSocket()
        p2pClient.stopTunnel()
        connectedServerURL = nil
        serverInfo = nil
        isSyncConnected = false
        isUsingP2PTunnel = false
        connectedMacDisplayName = ""
        syncClients = ClientCounts()
        blankMode = .none
        classroomTimer = ClassroomTimerModel()
        cardsBySlide.removeAll()
        isRadialPaletteVisible = false
        pencilRollWidthFactor = 1.0
        baselineRollAngle = nil
        pendingRemoteViewport = nil
        pdfCurtainTrailingSyncTask?.cancel()
        pdfCurtainTrailingSyncTask = nil
    }

    func refreshServerInfo() async {
        guard let url = connectedServerURL else { return }
        if let info = try? await syncClient.fetchServerInfo(baseURL: url),
           connectedServerURL == url {
            serverInfo = info
            syncClients = info.clients
        }
    }

    // MARK: - Foreground / Wake Auto-Recovery

    func handleAppDidBecomeActive() async {
        if isUsingP2PTunnel {
            await recoverP2PTunnelIfNeeded()
        } else if connectedServerURL != nil && !syncClient.isConnected {
            reconnectSyncWebSocketForCurrentState()
        }

        if localFolderURL != nil, let newLocalURL = await localServer.ensureRunning() {
            let localPortChanged = (localBaseURL != newLocalURL)
            localBaseURL = newLocalURL
            if localPortChanged,
               case .htmlSlide(let url, let deck, let audience, false) = activeContent,
               let rewritten = replacingHostAndPort(of: url, with: newLocalURL) {
                activeContent = .htmlSlide(url: rewritten, deck: deck, audience: audience, isRemote: false)
                slideReloadToken &+= 1
            }
        }
    }

    private func recoverP2PTunnelIfNeeded() async {
        guard isUsingP2PTunnel, !isRecoveringP2P else { return }
        isRecoveringP2P = true
        defer { isRecoveringP2P = false }

        guard let newURL = await p2pClient.ensureTunnelHealthy() else { return }
        let portChanged = (connectedServerURL != newURL)
        if portChanged {
            connectedServerURL = newURL
            rewriteActiveRemoteURLs(to: newURL)
            syncClient.updateServerBaseURL(newURL)
        }
        if portChanged || !syncClient.isConnected {
            reconnectSyncWebSocketForCurrentState()
        }
        await refreshServerInfo()
    }

    private func reconnectSyncWebSocketForCurrentState() {
        guard connectedServerURL != nil else { return }
        switch activeContent {
        case .htmlSlide(_, let deck, let audience, true):
            let query = audience.map { "aud=\($0)" } ?? ""
            syncClient.connectWebSocket(deck: deck.file, query: query)
        case .pdfExam(let url, _, _) where !url.isFileURL:
            let deckPath = activeRemotePDFFile ?? remoteDeckPath(from: url)
            if !deckPath.isEmpty {
                syncClient.connectWebSocket(deck: deckPath, query: "")
            }
        case .none:
            syncClient.connectWebSocket(deck: "*", query: "")
        default:
            break
        }
    }

    private func rewriteActiveRemoteURLs(to newBaseURL: URL) {
        switch activeContent {
        case .htmlSlide(let url, let deck, let audience, true):
            if let rewritten = replacingHostAndPort(of: url, with: newBaseURL) {
                activeContent = .htmlSlide(url: rewritten, deck: deck, audience: audience, isRemote: true)
                slideReloadToken &+= 1
            }
        case .pdfExam(let url, let title, let ansURL) where !url.isFileURL:
            if let rewrittenPDF = replacingHostAndPort(of: url, with: newBaseURL) {
                let rewrittenAns = ansURL.flatMap { replacingHostAndPort(of: $0, with: newBaseURL) } ?? ansURL
                activeContent = .pdfExam(url: rewrittenPDF, title: title, answerURL: rewrittenAns)
            }
        default:
            break
        }
    }

    private func replacingHostAndPort(of url: URL, with baseURL: URL) -> URL? {
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let baseComps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        comps.scheme = baseComps.scheme
        comps.host = baseComps.host
        comps.port = baseComps.port
        return comps.url
    }

    private func remoteDeckPath(from url: URL) -> String {
        let path = url.path
        if path.hasPrefix("/slides/") {
            return String(path.dropFirst("/slides/".count))
        }
        return path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    // MARK: - Remote Categories & Library Management

    @discardableResult
    private func postLibraryAPI(path: String, body: [String: Any]) async -> Bool {
        guard let baseURL = connectedServerURL else { return false }
        let url = baseURL.appendingPathComponent(path)
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 6.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        guard let payload = try? JSONSerialization.data(withJSONObject: body) else { return false }
        req.httpBody = payload
        do {
            let (_, response) = try await directAPISession.data(for: req)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                showToast("同步失败，请检查 SlidePad Mac 连接")
                return false
            }
            await refreshServerInfo()
            return true
        } catch {
            showToast("同步失败：\(error.localizedDescription)")
            return false
        }
    }

    func addCategory(name: String, color: String) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if await postLibraryAPI(
            path: "__slidepad__/api/categories/add",
            body: ["name": trimmed, "color": color]
        ) {
            showToast("已新建分类「\(trimmed)」")
        }
    }

    func renameCategory(target: String, name: String, color: String) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty, !trimmed.isEmpty else { return }
        if await postLibraryAPI(
            path: "__slidepad__/api/categories/rename",
            body: ["target": target, "name": trimmed, "color": color]
        ) {
            showToast("已更新分类「\(trimmed)」")
        }
    }

    func removeCategory(target: String) async {
        guard !target.isEmpty else { return }
        if await postLibraryAPI(
            path: "__slidepad__/api/categories/remove",
            body: ["target": target]
        ) {
            showToast("已删除分类（课件已保留）")
        }
    }

    func reorderCategories(ids: [String]) async {
        guard !ids.isEmpty else { return }
        _ = await postLibraryAPI(
            path: "__slidepad__/api/categories/reorder",
            body: ["ids": ids]
        )
    }

    func assignCategory(target: String, category: String) async {
        guard !target.isEmpty else { return }
        if await postLibraryAPI(
            path: "__slidepad__/api/library/set_category",
            body: ["target": target, "category": category]
        ) {
            if category.isEmpty {
                showToast("已移出分类")
            } else {
                let displayName = serverInfo?.categories?.first(where: { $0.id == category })?.name ?? category
                showToast("已移动到「\(displayName)」")
            }
        }
    }

    func removeLibraryItem(target: String) async {
        guard !target.isEmpty else { return }
        if await postLibraryAPI(
            path: "__slidepad__/api/library/remove",
            body: ["target": target]
        ) {
            showToast("已从列表移除")
        }
    }

    private func attemptP2PAutoReconnectIfNeeded(from macs: [DiscoveredP2PMac]) {
        guard !hasAttemptedP2PAutoReconnect,
              connectedServerURL == nil,
              !isConnectingP2P,
              let savedName = UserDefaults.standard.string(forKey: Self.lastP2PMacNameKey),
              !savedName.isEmpty,
              let matched = macs.first(where: { $0.name == savedName }) else {
            return
        }
        hasAttemptedP2PAutoReconnect = true
        Task { @MainActor [weak self] in
            await self?.connectToP2PMac(matched)
        }
    }

    // MARK: - Local / iCloud Folder Loading

    func loadLocalFolder(_ folderURL: URL, persistBookmark: Bool = true) async {
        isLoadingLocalFolder = true
        defer { isLoadingLocalFolder = false }
        do {
            let base = try await localServer.start(serving: folderURL)
            localFolderURL = folderURL
            localBaseURL = base
            scanLocalFolder(folderURL)
            connectionError = nil
            if persistBookmark,
               let bookmark = try? folderURL.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
                UserDefaults.standard.set(bookmark, forKey: Self.lastFolderBookmarkKey)
            }
        } catch {
            connectionError = "无法启动本地目录服务：\(error.localizedDescription)"
        }
    }

    private func scanLocalFolder(_ folderURL: URL) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: folderURL, includingPropertiesForKeys: nil) else { return }
        var decks: [DeckItem] = []
        var pdfNames: Set<String> = []

        for url in items.sorted(by: { $0.lastPathComponent.lowercased() < $1.lastPathComponent.lowercased() }) {
            let name = url.lastPathComponent
            let ext = url.pathExtension.lowercased()
            if ext == "html", name.lowercased() != "index.html" {
                let both = name.hasSuffix("_Both.html") ? "1" : "0"
                let parts = parseCodeAndTopic(from: name)
                decks.append(DeckItem(file: name, lane: parts.lane, code: parts.code, topic: parts.topic, both: both, mtime: nil))
            } else if ext == "pdf" {
                pdfNames.insert(name)
            }
        }

        var pdfs: [PDFExamItem] = []
        for name in pdfNames.sorted(by: { $0.lowercased() < $1.lowercased() }) where !name.contains("_ANSWERS") {
            let stem = String(name.dropLast(4))
            let ans = "\(stem)_ANSWERS.pdf"
            let parts = parseCodeAndTopic(from: name)
            pdfs.append(PDFExamItem(
                file: name,
                kind: name.lowercased().hasPrefix("practice") ? "practice" : "pdf",
                lane: parts.lane,
                code: parts.code,
                topic: parts.topic,
                answerFile: pdfNames.contains(ans) ? ans : ""
            ))
        }

        localDecks = decks
        localPDFs = pdfs
    }

    private func parseCodeAndTopic(from filename: String) -> (lane: String, code: String, topic: String) {
        let stem = (filename as NSString).deletingPathExtension
        let tokens = stem.split(separator: "_").map(String.init)
        if tokens.count >= 3, let second = tokens.dropFirst().first,
           (second.hasPrefix("U") || second.hasPrefix("A")) {
            let lane = second.hasPrefix("U") ? "U" : "A"
            var rest = Array(tokens.dropFirst(2))
            if let last = rest.last, ["Both", "AL", "IG", "A2"].contains(last) {
                rest.removeLast()
            }
            return (lane, second, rest.joined(separator: " "))
        }
        return ("", "", stem.replacingOccurrences(of: "_", with: " "))
    }

    // MARK: - Open / Close Content

    func openRemoteDeck(_ deck: DeckItem, audience: String?, notifyServer: Bool = true) {
        guard let base = connectedServerURL else { return }
        let query = audience.map { "aud=\($0)" } ?? ""
        guard var comps = URLComponents(url: base.appendingPathComponent("slides/\(deck.file)"), resolvingAgainstBaseURL: false) else { return }
        var qItems = [URLQueryItem(name: "role", value: "native")]
        if let audience { qItems.append(URLQueryItem(name: "aud", value: audience)) }
        comps.queryItems = qItems
        guard let url = comps.url else { return }

        bonjour.stop()
        p2pClient.stopBrowsing()
        syncClient.disconnectWebSocket()
        resetDeckVolatileState()
        let content: PresentationContent = .htmlSlide(url: url, deck: deck, audience: audience, isRemote: true)
        activeContent = content
        drawingRevision &+= 1

        Task {
            if notifyServer {
                await syncClient.openDeckOnServer(deck: deck.file, query: query)
            }
            guard self.activeContent == content, self.connectedServerURL != nil else { return }
            syncClient.connectWebSocket(deck: deck.file, query: query)
        }
    }

    func openLocalDeck(_ deck: DeckItem, audience: String?) {
        guard let base = localBaseURL else { return }
        guard var comps = URLComponents(url: base.appendingPathComponent("slides/\(deck.file)"), resolvingAgainstBaseURL: false) else { return }
        var qItems = [URLQueryItem(name: "role", value: "native")]
        if let audience { qItems.append(URLQueryItem(name: "aud", value: audience)) }
        comps.queryItems = qItems
        guard let url = comps.url else { return }

        bonjour.stop()
        p2pClient.stopBrowsing()
        resetDeckVolatileState()
        let content: PresentationContent = .htmlSlide(url: url, deck: deck, audience: audience, isRemote: false)
        activeContent = content
        drawingRevision &+= 1
    }

    func openRemotePDF(_ item: PDFExamItem, notifyServer: Bool = true) {
        guard let base = connectedServerURL else { return }
        let pdfURL = base.appendingPathComponent("slides/\(item.file)")
        let ansURL = item.hasAnswer ? base.appendingPathComponent("slides/\(item.answerFile)") : nil
        bonjour.stop()
        p2pClient.stopBrowsing()
        syncClient.disconnectWebSocket()
        resetDeckVolatileState()
        ensureVisibleInkOnLightSurface()
        activeRemotePDFFile = item.file
        let content: PresentationContent = .pdfExam(url: pdfURL, title: "\(item.code) \(item.topic)".trimmingCharacters(in: .whitespaces), answerURL: ansURL)
        activeContent = content
        drawingRevision &+= 1

        Task {
            if notifyServer {
                await syncClient.openDeckOnServer(deck: item.file, query: "")
            }
            guard self.activeContent == content, self.connectedServerURL != nil else { return }
            syncClient.connectWebSocket(deck: item.file, query: "")
        }
    }

    func openLocalPDF(_ item: PDFExamItem) {
        guard let folder = localFolderURL else { return }
        let pdfURL = folder.appendingPathComponent(item.file)
        let ansURL = item.hasAnswer ? folder.appendingPathComponent(item.answerFile) : nil
        bonjour.stop()
        p2pClient.stopBrowsing()
        resetDeckVolatileState()
        ensureVisibleInkOnLightSurface()
        let content: PresentationContent = .pdfExam(url: pdfURL, title: "\(item.code) \(item.topic)".trimmingCharacters(in: .whitespaces), answerURL: ansURL)
        activeContent = content
        drawingRevision &+= 1
    }

    func openStandalonePDF(url: URL) {
        bonjour.stop()
        p2pClient.stopBrowsing()
        resetDeckVolatileState()
        ensureVisibleInkOnLightSurface()
        let content: PresentationContent = .pdfExam(url: url, title: url.deletingPathExtension().lastPathComponent, answerURL: nil)
        activeContent = content
        drawingRevision &+= 1
    }

    func closePresentation() {
        cancelActiveLiveStroke(notifyServer: true)
        pencilGate.reset()
        resetViewport(animated: false)
        activeContent = nil
        activeRemotePDFFile = nil
        pdfDocumentLoaded = false
        clearPDFCoordinateMappers()
        pdfDiagramPageStrokes.removeAll()
        pdfCurtainTrailingSyncTask?.cancel()
        pdfCurtainTrailingSyncTask = nil
        if connectedServerURL != nil {
            syncClient.connectWebSocket(deck: "*", query: "")
        } else {
            syncClient.disconnectWebSocket()
        }
        slideLoadPhase = .idle
        board.active = false
        showAnswerPeek = false
        curtainEnabled = false
        laserActive = false
        laserPoint = nil
        laserTrail.removeAll()
        clearToastVisible = false
        isRadialPaletteVisible = false
        pencilRollWidthFactor = 1.0
        baselineRollAngle = nil
        pendingRemoteViewport = nil
    }

    func reloadActiveSlide() {
        slideLoadPhase = .loading
        slideReloadToken &+= 1
    }

    func dismissSlideLoadWarning() {
        if case .slowWarning = slideLoadPhase {
            slideLoadPhase = .loaded
        }
    }

    private func resetDeckVolatileState() {
        cancelActiveLiveStroke(notifyServer: false)
        pencilGate.reset()
        slideLoadPhase = .idle
        revealState = RevealStateModel()
        revealRoutes = RevealRoutes()
        slideViewportRect = .full
        pdfPageIndex = 0
        pdfPageCount = 1
        pdfDocumentLoaded = false
        activeRemotePDFFile = nil
        clearPDFCoordinateMappers()
        pdfDiagramPageStrokes.removeAll()
        pdfCurtainTrailingSyncTask?.cancel()
        pdfCurtainTrailingSyncTask = nil
        board = BoardStateModel()
        showAnswerPeek = false
        curtainEnabled = false
        curtainFraction = 0.55
        resetViewport(animated: false, notifyServer: false)
        laserActive = false
        laserPoint = nil
        laserTrail.removeAll()
        activePreviewDiagram = nil
        clearToastVisible = false
        cardsBySlide.removeAll()
        isRadialPaletteVisible = false
        pencilRollWidthFactor = 1.0
        baselineRollAngle = nil
        pendingRemoteViewport = nil
        if drawings.isEmpty {
            StrokeConverter.clearLogicalWidthRegistry()
        }
    }

    private func ensureVisibleInkOnLightSurface() {
        if selectedColor.hex == "#FFFFFF" {
            selectedColor = InkColorPreset.presets[4] // Midnight navy (#151B3C)
        }
    }

    // MARK: - PDF State Helpers

    var isViewingPDF: Bool {
        if case .pdfExam = activeContent { return true }
        return false
    }

    var isViewingRemotePDF: Bool {
        if case .pdfExam(let url, _, _) = activeContent, !url.isFileURL {
            return true
        }
        return false
    }

    func markPDFDocumentLoaded(pageCount: Int) {
        let safeCount = max(1, pageCount)
        pdfPageCount = safeCount
        pdfDocumentLoaded = true
        let clamped = max(0, min(safeCount - 1, pdfPageIndex))
        if clamped != pdfPageIndex {
            pdfPageIndex = clamped
        }
    }

    func registerPDFCoordinateMappers(
        owner: AnyObject,
        pointMapper: @escaping (CGPoint, CGSize) -> CGPoint?,
        curtainFractionMapper: @escaping (CGFloat, CGSize) -> CGFloat?
    ) {
        pdfMapperOwnerID = ObjectIdentifier(owner)
        pdfStageToPageMapper = pointMapper
        pdfStageYToPageFractionMapper = curtainFractionMapper
    }

    func unregisterPDFCoordinateMappers(owner: AnyObject) {
        guard pdfMapperOwnerID == ObjectIdentifier(owner) else { return }
        clearPDFCoordinateMappers()
    }

    private func clearPDFCoordinateMappers() {
        pdfMapperOwnerID = nil
        pdfStageToPageMapper = nil
        pdfStageYToPageFractionMapper = nil
    }

    func setPDFPageIndex(_ index: Int, notifyServer: Bool = true, bumpRevision: Bool = true) {
        let upper = max(0, pdfPageCount - 1)
        let clamped = max(0, min(upper, index))
        guard clamped != pdfPageIndex else { return }
        cancelActiveLiveStroke(notifyServer: true)
        pdfPageIndex = clamped
        if bumpRevision {
            drawingRevision &+= 1
        }
        if notifyServer && isViewingRemotePDF {
            syncClient.sendPDFState(pageIndex: clamped)
        }
        if curtainEnabled && !board.active {
            syncCurtainForPDFViewportChange()
        }
    }

    // MARK: - Sync Full & Remote Deck Navigation

    private func hasAnyLocalInk(forDocID docID: String) -> Bool {
        let prefix = "\(docID)::"
        if drawings.contains(where: { $0.key.hasPrefix(prefix) && !$0.value.strokes.isEmpty }) {
            return true
        }
        if diagrams.contains(where: { $0.key.hasPrefix(prefix) && !$0.value.isEmpty }) {
            return true
        }
        return false
    }

    private func handleSyncFull(_ payload: SyncFullPayload) {
        let docID = activeDocID
        let hadLocalDeckInk = hasAnyLocalInk(forDocID: docID)

        if let rev = payload.reveal {
            revealState = rev
            webCommandSubject.send(.setState(rev))
        }
        if let pdfPage = payload.pdfPage, isViewingPDF {
            let clamped = pdfDocumentLoaded
                ? max(0, min(max(1, pdfPageCount) - 1, pdfPage))
                : max(0, pdfPage)
            pdfPageIndex = clamped
        }
        if let curtain = payload.curtain {
            curtainEnabled = curtain.enabled
            curtainFraction = max(0.08, min(0.88, CGFloat(curtain.fraction)))
        }
        if let vp = payload.viewport {
            applyRemoteViewport(vp)
        } else {
            resetViewport(animated: false, notifyServer: false)
        }
        if let blank = payload.blank {
            blankMode = blank
        }
        if let timer = payload.timer {
            classroomTimer = timer
        }

        // Sync AI Injected Cards (normalized keys)
        var normalizedCards: [String: [InjectedCard]] = [:]
        for (rawKey, list) in payload.cardsBySlide where !list.isEmpty {
            let key = canonicalCardSlideKey(rawKey)
            normalizedCards[key] = (normalizedCards[key] ?? []) + list
        }
        cardsBySlide = normalizedCards

        // 1. Sync slide & PDF strokes (handle BOTH cleared/empty slides AND hydrated in-session ink + diagrams)
        let slidePrefix = "\(docID)::slide::"
        let pdfPrefix = "\(docID)::pdf::"
        let nonEmptySlideKeys = Set(payload.strokesBySlide.compactMap { $0.value.isEmpty ? nil : $0.key })

        for existingKey in Array(drawings.keys) where existingKey.hasPrefix(slidePrefix) {
            let sk = String(existingKey.dropFirst(slidePrefix.count))
            if !nonEmptySlideKeys.contains(sk) {
                if let removed = drawings.removeValue(forKey: existingKey) {
                    StrokeConverter.unregisterLogicalWidths(for: removed)
                }
                undoStacks.removeValue(forKey: existingKey)
                redoStacks.removeValue(forKey: existingKey)
            }
        }
        for existingKey in Array(diagrams.keys) where existingKey.hasPrefix(slidePrefix) {
            let sk = String(existingKey.dropFirst(slidePrefix.count))
            if !nonEmptySlideKeys.contains(sk) {
                diagrams.removeValue(forKey: existingKey)
            }
        }
        if isViewingPDF {
            for existingKey in Array(drawings.keys) where existingKey.hasPrefix(pdfPrefix) {
                let pageIdxStr = String(existingKey.dropFirst(pdfPrefix.count))
                if !nonEmptySlideKeys.contains("pdf-\(pageIdxStr)") {
                    if let removed = drawings.removeValue(forKey: existingKey) {
                        StrokeConverter.unregisterLogicalWidths(for: removed)
                    }
                    undoStacks.removeValue(forKey: existingKey)
                    redoStacks.removeValue(forKey: existingKey)
                }
            }
            for existingKey in Array(diagrams.keys) where existingKey.hasPrefix(pdfPrefix) {
                let pageIdxStr = String(existingKey.dropFirst(pdfPrefix.count))
                if !nonEmptySlideKeys.contains("pdf-\(pageIdxStr)") {
                    diagrams.removeValue(forKey: existingKey)
                }
            }
        }

        for (slideKey, strokes) in payload.strokesBySlide where !strokes.isEmpty {
            let sKey: String
            let rect: NormalizedSlideRect
            if isViewingPDF, slideKey.hasPrefix("pdf-"), let pdfIdx = Int(slideKey.dropFirst(4)) {
                sKey = pageKey(forPDFPage: pdfIdx, docID: docID)
                rect = .full
            } else {
                sKey = pageKey(forSlide: slideKey, docID: docID)
                rect = slideViewportRect
            }
            let diagramStrokes = strokes
                .filter { isVectorDiagramTool($0.tool) }
                .map { rect.mapStrokeRevealToStage($0) }
            let inkStrokes = strokes.filter { $0.tool == "pen" || $0.tool == "highlighter" }

            if (diagrams[sKey]?.isEmpty ?? true) && !diagramStrokes.isEmpty {
                diagrams[sKey] = diagramStrokes
                if isViewingPDF && slideKey.hasPrefix("pdf-") {
                    for d in diagramStrokes {
                        pdfDiagramPageStrokes[d.id] = d
                    }
                }
            }
            if (drawings[sKey]?.strokes.isEmpty ?? true) && !inkStrokes.isEmpty {
                let imported = StrokeConverter.fromVectorStrokes(inkStrokes, slideRect: rect)
                if !imported.strokes.isEmpty {
                    drawings[sKey] = imported
                }
            }
        }

        // 2. Sync scratchpad board state & strokes
        let boardPrefix = "\(docID)::board::"
        var allBoardPagesEmpty = true
        if let bd = payload.board {
            board = bd
            for existingKey in Array(drawings.keys) where existingKey.hasPrefix(boardPrefix) {
                if let idx = Int(existingKey.dropFirst(boardPrefix.count)),
                   (idx < 0 || idx >= bd.pages.count || bd.pages[idx].isEmpty) {
                    if let removed = drawings.removeValue(forKey: existingKey) {
                        StrokeConverter.unregisterLogicalWidths(for: removed)
                    }
                    undoStacks.removeValue(forKey: existingKey)
                    redoStacks.removeValue(forKey: existingKey)
                }
            }
            for existingKey in Array(diagrams.keys) where existingKey.hasPrefix(boardPrefix) {
                if let idx = Int(existingKey.dropFirst(boardPrefix.count)),
                   (idx < 0 || idx >= bd.pages.count || bd.pages[idx].isEmpty) {
                    diagrams.removeValue(forKey: existingKey)
                }
            }
            for (idx, pageStrokes) in bd.pages.enumerated() where !pageStrokes.isEmpty {
                allBoardPagesEmpty = false
                let bKey = pageKey(forBoardPage: idx, docID: docID)
                let diagramStrokes = pageStrokes.filter { isVectorDiagramTool($0.tool) }
                let inkStrokes = pageStrokes.filter { $0.tool == "pen" || $0.tool == "highlighter" }

                if (diagrams[bKey]?.isEmpty ?? true) && !diagramStrokes.isEmpty {
                    diagrams[bKey] = diagramStrokes
                }
                if (drawings[bKey]?.strokes.isEmpty ?? true) && !inkStrokes.isEmpty {
                    let imported = StrokeConverter.fromVectorStrokes(inkStrokes, slideRect: .full)
                    if !imported.strokes.isEmpty {
                        drawings[bKey] = imported
                    }
                }
            }
        }

        // If the server sent an empty full snapshot (e.g. "清空当前课件板书" from Mac Dashboard),
        // also clear transient preview/toast and notify the presenter cleanly.
        if nonEmptySlideKeys.isEmpty && allBoardPagesEmpty {
            activePreviewDiagram = nil
            clearToastTask?.cancel()
            clearToastVisible = false
            if drawings.isEmpty {
                StrokeConverter.clearLogicalWidthRegistry()
            }
            if hadLocalDeckInk {
                showToast("已清空整套课件板书")
            }
        }

        drawingRevision &+= 1
    }

    private func handleRemoteSetStrokes(target: String, slideKey: String?, pageIndex: Int?, strokes: [VectorStroke]) {
        let key: String
        let rect: NormalizedSlideRect
        if target == "board" {
            let idx = pageIndex ?? board.pageIndex
            key = pageKey(forBoardPage: idx)
            rect = .full
            while board.pages.count <= idx {
                board.pages.append([])
            }
            board.pages[idx] = strokes
        } else if let sk = slideKey, sk.hasPrefix("pdf-"), let pdfIdx = Int(sk.dropFirst(4)) {
            key = pageKey(forPDFPage: pdfIdx)
            rect = .full
        } else if isViewingPDF {
            key = pageKey(forPDFPage: pdfPageIndex)
            rect = .full
        } else {
            let sk = slideKey ?? revealState.slideKey
            key = pageKey(forSlide: sk)
            rect = slideViewportRect
        }

        let diagramStrokes = strokes
            .filter { isVectorDiagramTool($0.tool) }
            .map { rect.mapStrokeRevealToStage($0) }
        let inkStrokes = strokes.filter { $0.tool == "pen" || $0.tool == "highlighter" }

        if let oldDrawing = drawings[key] {
            StrokeConverter.unregisterLogicalWidths(for: oldDrawing)
        }
        diagrams[key] = diagramStrokes
        if target != "board", (isViewingPDF || (slideKey?.hasPrefix("pdf-") == true)) {
            for d in diagramStrokes {
                pdfDiagramPageStrokes[d.id] = d
            }
        }
        drawings[key] = inkStrokes.isEmpty ? PKDrawing() : StrokeConverter.fromVectorStrokes(inkStrokes, slideRect: rect)
        undoStacks.removeValue(forKey: key)
        redoStacks.removeValue(forKey: key)
        if key == currentPageKey {
            activePreviewDiagram = nil
        }
        drawingRevision &+= 1
    }

    private func handleRemoteNavigateDeck(deckFile: String, query: String) {
        guard !deckFile.isEmpty, connectedServerURL != nil else { return }
        if deckFile.lowercased().hasSuffix(".pdf") {
            let expectedURL = connectedServerURL?.appendingPathComponent("slides/\(deckFile)")
            if case .pdfExam(let currentURL, _, _) = activeContent, currentURL == expectedURL {
                return
            }
            let foundPDF = serverInfo?.pdfs?.first(where: { $0.file == deckFile }) ?? {
                let parts = parseCodeAndTopic(from: deckFile)
                return PDFExamItem(
                    file: deckFile,
                    kind: deckFile.lowercased().hasPrefix("practice") ? "practice" : "pdf",
                    lane: parts.lane,
                    code: parts.code,
                    topic: parts.topic,
                    answerFile: ""
                )
            }()
            openRemotePDF(foundPDF, notifyServer: false)
            return
        }
        var aud: String?
        for pair in query.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            if kv.count == 2 && kv[0] == "aud" {
                aud = String(kv[1])
            }
        }
        if case .htmlSlide(_, let currentDeck, let currentAud, true) = activeContent,
           currentDeck.file == deckFile, currentAud == aud {
            return
        }
        let foundDeck = serverInfo?.decks.first(where: { $0.file == deckFile }) ?? {
            let parts = parseCodeAndTopic(from: deckFile)
            return DeckItem(file: deckFile, lane: parts.lane, code: parts.code, topic: parts.topic, both: deckFile.hasSuffix("_Both.html") ? "1" : "0", mtime: nil)
        }()
        openRemoteDeck(foundDeck, audience: aud, notifyServer: false)
    }

    private func isVectorDiagramTool(_ tool: String) -> Bool {
        DiagramKind(rawValue: tool) != nil
    }

    // MARK: - Tool, Apple Pencil Pro & Board Controls

    func handlePencilDoubleTap() {
        switch UIPencilInteraction.preferredTapAction {
        case .ignore:
            return
        case .switchEraser:
            toggleEraser()
        case .switchPrevious:
            togglePreviousTool()
        default:
            toggleEraser()
        }
    }

    func handlePencilSqueeze(at point: CGPoint? = nil) {
        let anchor = point ?? CGPoint(x: currentCanvasSize.width * 0.5, y: currentCanvasSize.height * 0.5)
        toggleRadialPalette(at: anchor)
    }

    func toggleRadialPalette(at point: CGPoint) {
        let generator = UIImpactFeedbackGenerator(style: .light)
        generator.impactOccurred()
        if isRadialPaletteVisible {
            withAnimation(.spring(response: 0.22, dampingFraction: 0.82)) {
                isRadialPaletteVisible = false
            }
        } else {
            radialPaletteAnchor = point
            withAnimation(.spring(response: 0.24, dampingFraction: 0.78)) {
                isRadialPaletteVisible = true
            }
        }
    }

    func dismissRadialPalette() {
        guard isRadialPaletteVisible else { return }
        withAnimation(.easeOut(duration: 0.16)) {
            isRadialPaletteVisible = false
        }
    }

    func updatePencilRollAngle(_ rollAngle: CGFloat, isHoverBegin: Bool = false) {
        guard activeTool == .highlighter else {
            baselineRollAngle = nil
            if pencilRollWidthFactor != 1.0 {
                pencilRollWidthFactor = 1.0
            }
            return
        }
        guard rollAngle.isFinite else { return }
        if isHoverBegin || baselineRollAngle == nil {
            baselineRollAngle = rollAngle
            return
        }
        guard let base = baselineRollAngle else { return }
        // Track barrel roll strictly as wrapped delta from hover-begin grip angle (zero grip drift!)
        let delta = atan2(sin(rollAngle - base), cos(rollAngle - base))
        let s = sin(delta)
        let target: CGFloat = s >= 0 ? (1.0 + 0.38 * s) : (1.0 + 0.28 * s)
        let clamped = max(0.72, min(1.38, target))
        if abs(clamped - pencilRollWidthFactor) >= 0.04 {
            pencilRollWidthFactor = clamped
        }
    }

    func clearPencilRollBaseline() {
        baselineRollAngle = nil
    }

    func resetPencilRollWidthFactor() {
        baselineRollAngle = nil
        if abs(pencilRollWidthFactor - 1.0) > 0.005 {
            pencilRollWidthFactor = 1.0
        }
    }

    func toggleEraser() {
        if activeTool == .eraser {
            let target: ActiveTool
            switch previousDrawingTool {
            case .eraser, .laser:
                target = .pen
            default:
                target = previousDrawingTool
            }
            activeTool = target
        } else {
            if activeTool != .laser {
                previousDrawingTool = activeTool
            }
            activeTool = .eraser
        }
    }

    func togglePreviousTool() {
        let prev = previousDrawingTool
        if activeTool != .eraser && activeTool != .laser {
            previousDrawingTool = activeTool
        }
        activeTool = (prev == activeTool) ? .eraser : prev
    }

    func selectTool(_ tool: ActiveTool) {
        if activeTool != .eraser && activeTool != .laser && tool != activeTool {
            previousDrawingTool = activeTool
        }
        activeTool = tool
        if tool != .highlighter {
            resetPencilRollWidthFactor()
        }
        if tool != .laser {
            updateLaser(logicalPoint: nil, active: false)
        }
    }

    func restoreDrawingToolIfNeeded() {
        guard activeTool == .eraser || activeTool == .laser else { return }
        let target: ActiveTool
        switch previousDrawingTool {
        case .eraser, .laser:
            target = .pen
        default:
            target = previousDrawingTool
        }
        selectTool(target)
    }

    func toggleBoard(_ force: Bool? = nil) {
        let next = force ?? !board.active
        guard next != board.active else { return }
        cancelActiveLiveStroke(notifyServer: true)
        board.active = next
        if board.active {
            if board.bg == .dark && selectedColor.hex == "#151B3C" {
                selectedColor = InkColorPreset.presets[3] // Chalk white on dark blackboard
            } else if board.bg != .dark {
                ensureVisibleInkOnLightSurface()
            }
        } else if isViewingPDF {
            ensureVisibleInkOnLightSurface()
        }
        drawingRevision &+= 1
        resetViewport()
        syncClient.sendBoardState(board)
        if curtainEnabled && isViewingPDF {
            lastCurtainSendTime = Date().timeIntervalSinceReferenceDate
            syncClient.sendCurtainState(enabled: true, fraction: effectiveCurtainFractionForMacSync())
        }
    }

    func setBoardBackground(_ bg: BoardBackground) {
        board.bg = bg
        if bg == .dark && selectedColor.hex == "#151B3C" {
            selectedColor = InkColorPreset.presets[3]
        } else if bg != .dark {
            ensureVisibleInkOnLightSurface()
        }
        syncClient.sendBoardState(board)
    }

    func addBoardPage() {
        cancelActiveLiveStroke(notifyServer: true)
        board.pages.append([])
        board.pageIndex = board.pages.count - 1
        drawingRevision &+= 1
        resetViewport()
        syncClient.sendBoardState(board, addPage: true)
    }

    func switchBoardPage(delta: Int) {
        let next = max(0, min(board.pages.count - 1, board.pageIndex + delta))
        guard next != board.pageIndex else { return }
        cancelActiveLiveStroke(notifyServer: true)
        board.pageIndex = next
        drawingRevision &+= 1
        resetViewport()
        syncClient.sendBoardState(board)
    }

    var effectiveDrawingToolForWidth: ActiveTool {
        if activeTool == .eraser || activeTool == .laser {
            switch previousDrawingTool {
            case .eraser, .laser:
                return .pen
            default:
                return previousDrawingTool
            }
        }
        return activeTool
    }

    var isHighlighterWidthActive: Bool {
        effectiveDrawingToolForWidth == .highlighter
    }

    var activeStrokeWidth: CGFloat {
        isHighlighterWidthActive ? highlighterWidth : penWidth
    }

    func setActiveStrokeWidth(_ width: CGFloat) {
        restoreDrawingToolIfNeeded()
        if isHighlighterWidthActive {
            highlighterWidth = max(8.0, min(44.0, width))
        } else {
            penWidth = max(1.0, min(16.0, width))
        }
    }

    // MARK: - Stage Viewport Pinch-to-Zoom & Pan (1.0x ... 4.0x)

    /// Locks or unlocks Reveal.js touch swiping in `SlideWebView`.
    /// Locking is immediate; unlocking uses a 380ms debounce after returning to 1.0x so
    /// residual single-finger liftoff never accidentally flips a slide.
    func setWebZoomLocked(_ locked: Bool, debounceUnlockMs: UInt64 = 380) {
        webZoomUnlockTask?.cancel()
        webZoomUnlockTask = nil
        if locked {
            if !webZoomLocked {
                webZoomLocked = true
                webCommandSubject.send(.setZoomLock(true))
            }
        } else {
            guard webZoomLocked else { return }
            if debounceUnlockMs == 0 {
                webZoomLocked = false
                webCommandSubject.send(.setZoomLock(false))
            } else {
                webZoomUnlockTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: debounceUnlockMs * 1_000_000)
                    guard !Task.isCancelled, let self else { return }
                    self.webZoomUnlockTask = nil
                    guard !self.isViewportZoomed else { return }
                    self.webZoomLocked = false
                    self.webCommandSubject.send(.setZoomLock(false))
                }
            }
        }
    }

    /// Viewport pinch-zoom is active on HTML Slides and Scratchpad Board (Exam PDF uses native PDFView zoom).
    var isViewportZoomSupported: Bool {
        if board.active { return true }
        if case .htmlSlide = activeContent { return true }
        return false
    }

    var isViewportZoomed: Bool {
        isViewportZoomSupported && viewportScale > 1.02
    }

    var effectiveLocalViewportScale: CGFloat {
        isViewportZoomSupported ? viewportScale : 1.0
    }

    var effectiveLocalViewportOffsetX: CGFloat {
        isViewportZoomSupported ? viewportOffsetX : 0.0
    }

    var effectiveLocalViewportOffsetY: CGFloat {
        isViewportZoomSupported ? viewportOffsetY : 0.0
    }

    var effectiveStageViewportScale: CGFloat {
        isViewportZoomSynced ? effectiveLocalViewportScale : 1.0
    }

    var effectiveStageViewportOffsetX: CGFloat {
        isViewportZoomSynced ? effectiveLocalViewportOffsetX : 0.0
    }

    var effectiveStageViewportOffsetY: CGFloat {
        isViewportZoomSynced ? effectiveLocalViewportOffsetY : 0.0
    }

    private var currentViewportSlideRectForMacSync: NormalizedSlideRect? {
        guard !board.active && !isViewingPDF && slideViewportRect.isValid else { return nil }
        return slideViewportRect
    }

    func toggleViewportZoomSync() {
        isViewportZoomSynced.toggle()
        lastViewportSendTime = Date().timeIntervalSinceReferenceDate
        if isViewportZoomSynced {
            syncClient.sendViewportState(
                scale: Double(effectiveLocalViewportScale),
                offsetX: Double(effectiveLocalViewportOffsetX),
                offsetY: Double(effectiveLocalViewportOffsetY),
                slideRect: currentViewportSlideRectForMacSync
            )
            showToast("已开启大屏同步缩放")
        } else {
            syncClient.sendViewportState(scale: 1.0, offsetX: 0.0, offsetY: 0.0)
            showToast("已切回仅本机书写（大屏恢复 100%）")
        }
    }

    static func clampedViewport(
        scale: CGFloat,
        offsetX: CGFloat,
        offsetY: CGFloat,
        snapThreshold: Bool = true
    ) -> (scale: CGFloat, offsetX: CGFloat, offsetY: CGFloat) {
        let safeScale = scale.isFinite ? scale : 1.0
        let safeX = offsetX.isFinite ? offsetX : 0.0
        let safeY = offsetY.isFinite ? offsetY : 0.0
        let clampedScale = max(1.0, min(4.0, safeScale))
        if (snapThreshold && clampedScale < 1.03) || clampedScale <= 1.0001 {
            return (1.0, 0.0, 0.0)
        }
        let maxOff = 0.5 * (clampedScale - 1.0)
        let clampedX = max(-maxOff, min(maxOff, safeX))
        let clampedY = max(-maxOff, min(maxOff, safeY))
        return (clampedScale, clampedX, clampedY)
    }

    func updateViewport(
        scale: CGFloat,
        offsetX: CGFloat,
        offsetY: CGFloat,
        forceSend: Bool = false,
        snapThreshold: Bool = true
    ) {
        let clamped = Self.clampedViewport(
            scale: scale,
            offsetX: offsetX,
            offsetY: offsetY,
            snapThreshold: snapThreshold
        )
        let snappedBackToIdentity = (clamped.scale == 1.0 && viewportScale > 1.0)
        if forceSend && snappedBackToIdentity {
            withAnimation(.spring(response: 0.25, dampingFraction: 0.86)) {
                viewportScale = 1.0
                viewportOffsetX = 0.0
                viewportOffsetY = 0.0
            }
        } else {
            viewportScale = clamped.scale
            viewportOffsetX = clamped.offsetX
            viewportOffsetY = clamped.offsetY
        }

        if clamped.scale > 1.02 {
            setWebZoomLocked(true)
        } else if forceSend {
            setWebZoomLocked(false, debounceUnlockMs: 380)
        }

        guard isViewportZoomSynced else { return }
        let now = Date().timeIntervalSinceReferenceDate
        if forceSend || snappedBackToIdentity || (now - lastViewportSendTime) >= 0.020 {
            lastViewportSendTime = now
            syncClient.sendViewportState(
                scale: Double(clamped.scale),
                offsetX: Double(clamped.offsetX),
                offsetY: Double(clamped.offsetY),
                slideRect: currentViewportSlideRectForMacSync
            )
        }
    }

    func resetViewport(animated: Bool = true, notifyServer: Bool = true) {
        pendingRemoteViewport = nil
        let wasZoomed = (viewportScale != 1.0 || viewportOffsetX != 0.0 || viewportOffsetY != 0.0)
        let apply = {
            self.viewportScale = 1.0
            self.viewportOffsetX = 0.0
            self.viewportOffsetY = 0.0
        }
        if animated && wasZoomed {
            withAnimation(.spring(response: 0.26, dampingFraction: 0.86)) {
                apply()
            }
        } else {
            apply()
        }
        setWebZoomLocked(false, debounceUnlockMs: animated ? 380 : 0)
        if notifyServer && isViewportZoomSynced {
            lastViewportSendTime = Date().timeIntervalSinceReferenceDate
            syncClient.sendViewportState(
                scale: 1.0,
                offsetX: 0.0,
                offsetY: 0.0,
                slideRect: currentViewportSlideRectForMacSync
            )
        }
    }

    var hasPendingRemoteViewport: Bool {
        pendingRemoteViewport != nil
    }

    func flushPendingRemoteViewportIfNeeded() {
        guard !pencilGate.isStroking, let pending = pendingRemoteViewport else { return }
        pendingRemoteViewport = nil
        applyRemoteViewport(pending)
    }

    private func applyRemoteViewport(_ vp: ViewportStateModel) {
        if pencilGate.isStroking {
            pendingRemoteViewport = vp
            return
        }
        let clamped = Self.clampedViewport(
            scale: CGFloat(vp.scale),
            offsetX: CGFloat(vp.offsetX),
            offsetY: CGFloat(vp.offsetY),
            snapThreshold: false
        )
        viewportScale = clamped.scale
        viewportOffsetX = clamped.offsetX
        viewportOffsetY = clamped.offsetY
        setWebZoomLocked(clamped.scale > 1.02, debounceUnlockMs: 380)
    }

    // MARK: - Curtain Sync

    func effectiveCurtainFractionForMacSync() -> Double {
        let clampedStage = max(0.08, min(0.88, curtainFraction))
        if isViewingPDF && !board.active, let mapper = pdfStageYToPageFractionMapper {
            let stageSize = currentCanvasSize
            let stageY = stageSize.height * clampedStage
            if let pageFrac = mapper(stageY, stageSize), pageFrac.isFinite {
                return Double(max(0.08, min(0.88, pageFrac)))
            }
        }
        return Double(clampedStage)
    }

    func setCurtainEnabled(_ enabled: Bool) {
        curtainEnabled = enabled
        pdfCurtainTrailingSyncTask?.cancel()
        pdfCurtainTrailingSyncTask = nil
        lastCurtainSendTime = Date().timeIntervalSinceReferenceDate
        syncClient.sendCurtainState(enabled: enabled, fraction: effectiveCurtainFractionForMacSync())
    }

    func setCurtainFraction(_ fraction: CGFloat, forceSend: Bool = false) {
        let clamped = max(0.08, min(0.88, fraction))
        curtainFraction = clamped
        let now = Date().timeIntervalSinceReferenceDate
        if forceSend || (now - lastCurtainSendTime) >= 0.033 {
            lastCurtainSendTime = now
            syncClient.sendCurtainState(enabled: curtainEnabled, fraction: effectiveCurtainFractionForMacSync())
        }
    }

    /// Throttled (~30fps + 60ms trailing flush) curtain sync when scrolling or zooming an interactive PDF.
    func syncCurtainForPDFViewportChange() {
        guard curtainEnabled, isViewingPDF, !board.active else { return }
        let now = Date().timeIntervalSinceReferenceDate
        if (now - lastCurtainSendTime) >= 0.033 {
            lastCurtainSendTime = now
            syncClient.sendCurtainState(enabled: true, fraction: effectiveCurtainFractionForMacSync())
        }
        pdfCurtainTrailingSyncTask?.cancel()
        pdfCurtainTrailingSyncTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 60_000_000)
            guard !Task.isCancelled, let self,
                  self.curtainEnabled, self.isViewingPDF, !self.board.active else { return }
            self.lastCurtainSendTime = Date().timeIntervalSinceReferenceDate
            self.syncClient.sendCurtainState(enabled: true, fraction: self.effectiveCurtainFractionForMacSync())
        }
    }

    // MARK: - Synced Blank Screen & Classroom Countdown Timer

    func setBlankMode(_ mode: BlankScreenMode, notifyServer: Bool = true) {
        withAnimation(.easeInOut(duration: 0.18)) {
            blankMode = mode
        }
        if notifyServer {
            syncClient.sendBlankState(mode)
        }
    }

    func toggleBlankMode(_ target: BlankScreenMode) {
        setBlankMode(blankMode == target ? .none : target)
    }

    func startTimer(seconds: Double, label: String = "") {
        let safeSecs = max(1, seconds)
        let now = Date().timeIntervalSince1970
        let model = ClassroomTimerModel(
            active: true,
            running: true,
            endsAt: now + safeSecs,
            remainingSec: safeSecs,
            totalSec: safeSecs,
            label: label
        )
        classroomTimer = model
        syncClient.sendTimerState(model)
    }

    func toggleTimerPause() {
        guard classroomTimer.active else { return }
        let now = Date().timeIntervalSince1970
        var updated = classroomTimer
        if updated.running {
            let rem = max(0, updated.endsAt > 0 ? (updated.endsAt - now) : updated.remainingSec)
            updated.running = false
            updated.endsAt = 0
            updated.remainingSec = rem
        } else {
            let rem = max(0, updated.remainingSec)
            guard rem > 0 else { return }
            updated.running = true
            updated.endsAt = now + rem
        }
        classroomTimer = updated
        syncClient.sendTimerState(updated)
    }

    func clearTimer() {
        let cleared = ClassroomTimerModel()
        classroomTimer = cleared
        syncClient.sendTimerState(cleared)
    }

    // MARK: - Unified Chronological Undo / Redo / Clear / Diagram Eraser

    private func pushUndoSnapshot(for key: String, drawing: PKDrawing, diagrams diag: [VectorStroke]) {
        var stack = undoStacks[key] ?? []
        stack.append(PageSnapshot(drawing: drawing, diagrams: diag))
        if stack.count > 40 {
            stack.removeFirst(stack.count - 40)
        }
        undoStacks[key] = stack
        redoStacks[key] = []
    }

    func clearCurrentPage() {
        let key = currentPageKey
        let prevDrawing = drawings[key] ?? PKDrawing()
        let prevDiagrams = diagrams[key] ?? []
        let hadLocalInk = !prevDrawing.strokes.isEmpty || !prevDiagrams.isEmpty

        if hadLocalInk {
            pushUndoSnapshot(for: key, drawing: prevDrawing, diagrams: prevDiagrams)
        }
        drawings[key] = PKDrawing()
        diagrams[key] = []
        activePreviewDiagram = nil
        if board.active, board.pageIndex >= 0, board.pageIndex < board.pages.count {
            board.pages[board.pageIndex] = []
        }
        drawingRevision &+= 1
        // Always broadcast empty strokes to Mac Stage even if iPad local state was empty
        // (guarantees any remote/restored strokes on Mac Stage are immediately cleared!).
        syncCurrentPageInkToMac()

        if hadLocalInk {
            clearToastTask?.cancel()
            withAnimation(.spring(duration: 0.22)) {
                clearToastVisible = true
            }
            clearToastTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 3_200_000_000)
                guard !Task.isCancelled, let self else { return }
                withAnimation(.easeOut(duration: 0.25)) {
                    self.clearToastVisible = false
                }
            }
        } else {
            showToast("已清空本页")
        }
    }

    func clearCurrentDeck() {
        cancelActiveLiveStroke(notifyServer: false)
        let prefix = "\(activeDocID)::"
        for (key, drawing) in drawings where key.hasPrefix(prefix) {
            StrokeConverter.unregisterLogicalWidths(for: drawing)
        }
        drawings = drawings.filter { !$0.key.hasPrefix(prefix) }
        if drawings.isEmpty {
            StrokeConverter.clearLogicalWidthRegistry()
        }
        diagrams = diagrams.filter { !$0.key.hasPrefix(prefix) }
        cardsBySlide.removeAll()
        pdfDiagramPageStrokes.removeAll()
        undoStacks = undoStacks.filter { !$0.key.hasPrefix(prefix) }
        redoStacks = redoStacks.filter { !$0.key.hasPrefix(prefix) }
        activePreviewDiagram = nil
        board.pages = [[]]
        board.pageIndex = 0
        clearToastTask?.cancel()
        clearToastVisible = false
        drawingRevision &+= 1
        resetViewport(animated: false, notifyServer: false)
        syncClient.sendClearDeck()
        showToast("已清空整套课件板书")
    }

    func undo() {
        let key = currentPageKey
        guard var stack = undoStacks[key], let previous = stack.popLast() else { return }
        undoStacks[key] = stack

        var rStack = redoStacks[key] ?? []
        rStack.append(PageSnapshot(drawing: drawings[key] ?? PKDrawing(), diagrams: diagrams[key] ?? []))
        if rStack.count > 40 { rStack.removeFirst() }
        redoStacks[key] = rStack

        drawings[key] = previous.drawing
        diagrams[key] = previous.diagrams
        drawingRevision &+= 1
        clearToastVisible = false
        syncCurrentPageInkToMac()
    }

    func redo() {
        let key = currentPageKey
        guard var rStack = redoStacks[key], let next = rStack.popLast() else { return }
        redoStacks[key] = rStack

        var uStack = undoStacks[key] ?? []
        uStack.append(PageSnapshot(drawing: drawings[key] ?? PKDrawing(), diagrams: diagrams[key] ?? []))
        undoStacks[key] = uStack

        drawings[key] = next.drawing
        diagrams[key] = next.diagrams
        drawingRevision &+= 1
        syncCurrentPageInkToMac()
    }

    func showToast(_ message: String) {
        statusToastTask?.cancel()
        withAnimation(.spring(duration: 0.2)) {
            statusToastMessage = message
        }
        statusToastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            guard !Task.isCancelled, let self else { return }
            withAnimation(.easeOut(duration: 0.25)) {
                self.statusToastMessage = nil
            }
        }
    }

    func commitDiagram(_ stroke: VectorStroke) {
        if isRadialPaletteVisible {
            isRadialPaletteVisible = false
        }
        let key = currentPageKey
        pushUndoSnapshot(for: key, drawing: drawings[key] ?? PKDrawing(), diagrams: diagrams[key] ?? [])

        activePreviewDiagram = nil
        var list = diagrams[key] ?? []
        list.append(stroke)
        diagrams[key] = list

        // Send `stroke_end` first so Mac Stage clears `activeRemoteStroke` (zero ghosting!)
        let mappedForMac = mapStrokeForMacSync(stroke)
        if isViewingPDF && !board.active {
            pdfDiagramPageStrokes[stroke.id] = mappedForMac
        }
        if board.active {
            syncClient.sendStrokeEnd(target: "board", slideKey: nil, pageIndex: board.pageIndex, stroke: mappedForMac)
        } else {
            let targetSlideKey = isViewingPDF ? "pdf-\(pdfPageIndex)" : revealState.slideKey
            syncClient.sendStrokeEnd(target: "slide", slideKey: targetSlideKey, pageIndex: nil, stroke: mappedForMac)
        }
        syncCurrentPageInkToMac()

        if returnToPenAfterDiagram {
            selectTool(.pen)
        }
    }

    /// Hit-tests `currentDiagrams` in canonical 1280×720 space so the Eraser tool can erase vector diagrams too!
    @discardableResult
    func eraseDiagrams(near logicalPoint: CGPoint, radius: CGFloat = 24) -> Bool {
        let key = currentPageKey
        guard let list = diagrams[key], !list.isEmpty else { return false }
        var remaining: [VectorStroke] = []
        var removedAny = false

        for stroke in list {
            if diagramHitTest(stroke: stroke, point: logicalPoint, tolerance: radius) {
                removedAny = true
            } else {
                remaining.append(stroke)
            }
        }
        guard removedAny else { return false }

        pushUndoSnapshot(for: key, drawing: drawings[key] ?? PKDrawing(), diagrams: list)
        diagrams[key] = remaining
        syncCurrentPageInkToMac()
        return true
    }

    private func diagramHitTest(stroke: VectorStroke, point: CGPoint, tolerance: CGFloat) -> Bool {
        guard let first = stroke.points.first, let last = stroke.points.last,
              first.count >= 2, last.count >= 2 else { return false }
        let p0 = CGPoint(x: first[0], y: first[1])
        let p1 = CGPoint(x: last[0], y: last[1])

        if stroke.tool == "arrow" || stroke.tool == "dashed_line" || stroke.tool == "line" {
            return distancePointToSegment(point, p0, p1) <= tolerance
        }
        if stroke.tool == "number_line" {
            let oy = (p0.y + p1.y) * 0.5
            let span = max(abs(p1.x - p0.x), 128.0)
            let ox = (p0.x + p1.x) * 0.5
            let xMin = ox - span * 0.5
            let xMax = ox + span * 0.5
            let vertTol = max(28.0, tolerance)
            return point.x >= xMin - tolerance && point.x <= xMax + tolerance && abs(point.y - oy) <= vertTol
        }
        let rect = CGRect(
            x: min(p0.x, p1.x),
            y: min(p0.y, p1.y),
            width: max(16, abs(p1.x - p0.x)),
            height: max(16, abs(p1.y - p0.y))
        )
        if stroke.tool == "polar" {
            let outerR = max(32.0, min(rect.width, rect.height) * 0.5)
            return hypot(point.x - rect.midX, point.y - rect.midY) <= outerR + tolerance
        }
        let expanded = rect.insetBy(dx: -tolerance, dy: -tolerance)
        guard expanded.contains(point) else { return false }
        // For hollow shapes (rect/circle/triangle/node), match near perimeter or interior for compact diagrams
        if stroke.tool == "axes" || stroke.tool == "bits8" || stroke.tool == "array" || stroke.tool == "truthtable" || stroke.tool == "node_linked" {
            return true
        }
        let inner = rect.insetBy(dx: tolerance, dy: tolerance)
        if inner.width > 20 && inner.height > 20 {
            return !inner.contains(point)
        }
        return true
    }

    private func distancePointToSegment(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let lenSq = dx * dx + dy * dy
        if lenSq < 0.001 { return hypot(p.x - a.x, p.y - a.y) }
        let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / lenSq))
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
    }

    // MARK: - Laser Pointer + 280ms Comet Trail

    func updateLaser(logicalPoint: CGPoint?, active: Bool) {
        let now = Date()
        laserActive = active
        laserPoint = active ? logicalPoint : nil

        if active, let pt = logicalPoint {
            laserTrail.append(LaserTrailPoint(point: pt, timestamp: now))
            let cutoff = now.addingTimeInterval(-0.28)
            laserTrail.removeAll { $0.timestamp < cutoff }
            if laserTrail.count > 28 {
                laserTrail.removeFirst(laserTrail.count - 28)
            }
        } else {
            laserTrail.removeAll()
        }

        // Throttle network packets to ~60Hz (while always sending `active == false` immediately)
        let ts = now.timeIntervalSinceReferenceDate
        if !active || (ts - lastLaserSendTime) >= 0.016 {
            lastLaserSendTime = ts
            let mapped = logicalPoint.map { mapPointForMacSync($0) }
            syncClient.sendLaser(
                x: mapped.map { Double($0.x) },
                y: mapped.map { Double($0.y) },
                active: active
            )
        }
    }

    // MARK: - Web & Stage Sync Helpers

    func handleRevealChangeFromWeb(_ state: RevealStateModel, routes: RevealRoutes?) {
        let slideChanged = (revealState.slideKey != state.slideKey)
        revealState = state
        if let routes {
            revealRoutes = routes
        }
        if slideChanged {
            cancelActiveLiveStroke(notifyServer: true)
            drawingRevision &+= 1
            resetViewport()
        }
        syncClient.sendRevealState(state)
    }

    func handleSlideViewportRectFromWeb(_ rect: NormalizedSlideRect) {
        guard rect.isValid else { return }
        if abs(rect.left - slideViewportRect.left) > 0.002 ||
            abs(rect.top - slideViewportRect.top) > 0.002 ||
            abs(rect.width - slideViewportRect.width) > 0.002 ||
            abs(rect.height - slideViewportRect.height) > 0.002 {
            slideViewportRect = rect
            if isViewportZoomSynced && isViewportZoomed {
                lastViewportSendTime = Date().timeIntervalSinceReferenceDate
                syncClient.sendViewportState(
                    scale: Double(effectiveLocalViewportScale),
                    offsetX: Double(effectiveLocalViewportOffsetX),
                    offsetY: Double(effectiveLocalViewportOffsetY),
                    slideRect: currentViewportSlideRectForMacSync
                )
            }
        }
    }

    func handleDomEventFromWeb(event: String, selector: String, value: String?, action: String?, currentTime: Double?) {
        let payload = DomEventPayload(event: event, selector: selector, value: value, action: action, currentTime: currentTime)
        stageDomEventSubject.send(payload)
        syncClient.sendDomEvent(event: event, selector: selector, value: value, action: action, currentTime: currentTime)
    }

    func mapPointForMacSync(_ pt: CGPoint) -> CGPoint {
        if board.active { return pt }
        if case .htmlSlide = activeContent {
            return slideViewportRect.stageToReveal(pt)
        }
        if isViewingPDF, let mapper = pdfStageToPageMapper {
            let stageSize = currentCanvasSize
            let stagePt = CGPoint(
                x: (pt.x / SlidePadConstants.logicalWidth) * stageSize.width,
                y: (pt.y / SlidePadConstants.logicalHeight) * stageSize.height
            )
            if let mapped = mapper(stagePt, stageSize) {
                return mapped
            }
        }
        return pt
    }

    func mapStrokeForMacSync(_ stroke: VectorStroke) -> VectorStroke {
        if board.active { return stroke }
        if case .htmlSlide = activeContent {
            return slideViewportRect.mapStrokeStageToReveal(stroke)
        }
        if isViewingPDF, let mapper = pdfStageToPageMapper {
            let stageSize = currentCanvasSize
            var copy = stroke
            copy.points = stroke.points.map { p in
                guard p.count >= 2 else { return p }
                let stagePt = CGPoint(
                    x: (p[0] / SlidePadConstants.logicalWidth) * stageSize.width,
                    y: (p[1] / SlidePadConstants.logicalHeight) * stageSize.height
                )
                let mapped = mapper(stagePt, stageSize) ?? CGPoint(x: p[0], y: p[1])
                var out = [((Double(mapped.x) * 10).rounded() / 10), ((Double(mapped.y) * 10).rounded() / 10)]
                if p.count >= 3 { out.append(p[2]) }
                return out
            }
            return copy
        }
        return stroke
    }

    func sendDiagramPreviewToMac(isNew: Bool, stroke: VectorStroke) {
        let mapped = mapStrokeForMacSync(stroke)
        syncClient.sendStrokePreview(type: isNew ? "stroke_start" : "stroke_points", stroke: mapped)
    }

    // MARK: - Optional Real-Time Live Ink Stream (Default OFF for Battery Savings)

    func toggleLiveInkStream() {
        isLiveInkStreamEnabled.toggle()
        if !isLiveInkStreamEnabled {
            cancelActiveLiveStroke(notifyServer: true)
        }
        showToast(
            isLiveInkStreamEnabled
                ? "实时笔迹流已开启 · 落笔即同步大屏"
                : "实时笔迹流已关闭 · 抬笔同步省电"
        )
    }

    func beginLivePencilStroke(canonicalPoint: CGPoint, pressure: CGFloat, pdfPageIndex: Int? = nil) {
        guard isLiveInkStreamEnabled,
              syncClient.isDeckSyncActive,
              (activeTool == .pen || activeTool == .highlighter) else { return }

        cancelActiveLiveStroke(notifyServer: true)

        if let pdfPageIndex, !board.active, self.pdfPageIndex != pdfPageIndex {
            setPDFPageIndex(pdfPageIndex, notifyServer: true, bumpRevision: false)
        }

        let isBoard = board.active
        let isPDF = !isBoard && isViewingPDF
        let mapped = mapCanonicalPointForLiveStroke(canonicalPoint, isBoard: isBoard, isPDF: isPDF)
        guard mapped.x.isFinite && mapped.y.isFinite else { return }

        let revealWidthScale: CGFloat = (!isBoard && !isPDF && slideViewportRect.isValid)
            ? (1.0 / max(0.2, slideViewportRect.width))
            : 1.0
        let isHighlighter = (activeTool == .highlighter)
        let baseWidth = isHighlighter ? effectiveHighlighterWidth : penWidth
        let rawSize = Double(baseWidth * revealWidthScale)
        let clampedSize = isHighlighter
            ? max(6.0, min(52.0, rawSize))
            : max(1.0, min(22.0, rawSize))
        let size = Self.round1(clampedSize)

        let clampedPressure = Self.round2(min(1.0, max(0.15, Double(pressure.isFinite ? pressure : 0.5))))
        let firstPt = [Self.round1(Double(mapped.x)), Self.round1(Double(mapped.y)), clampedPressure]

        let sid = "live_\(UUID().uuidString.prefix(8))"
        liveStrokeId = sid
        liveStrokePendingCleanupId = nil
        liveStrokeIsBoard = isBoard
        liveStrokeIsPDF = isPDF
        lastStreamedPoint = mapped
        lastStreamFlushTime = Date().timeIntervalSinceReferenceDate
        pendingStreamPoints = []

        let stroke = VectorStroke(
            id: sid,
            tool: isHighlighter ? "highlighter" : "pen",
            color: selectedColor.hex,
            size: size,
            points: [firstPt]
        )

        if isBoard {
            syncClient.sendLiveStrokeStart(target: "board", slideKey: nil, pageIndex: board.pageIndex, stroke: stroke)
        } else if isPDF {
            syncClient.sendLiveStrokeStart(target: "slide", slideKey: "pdf-\(self.pdfPageIndex)", pageIndex: nil, stroke: stroke)
        } else {
            syncClient.sendLiveStrokeStart(target: "slide", slideKey: revealState.slideKey, pageIndex: nil, stroke: stroke)
        }
    }

    func appendLivePencilPoint(canonicalPoint: CGPoint, pressure: CGFloat) {
        guard liveStrokeId != nil,
              isLiveInkStreamEnabled,
              syncClient.isDeckSyncActive else { return }

        let mapped = mapCanonicalPointForLiveStroke(
            canonicalPoint,
            isBoard: liveStrokeIsBoard,
            isPDF: liveStrokeIsPDF
        )
        guard mapped.x.isFinite && mapped.y.isFinite else { return }

        if let last = lastStreamedPoint {
            let dx = mapped.x - last.x
            let dy = mapped.y - last.y
            if (dx * dx + dy * dy) < 3.2 {
                return
            }
        }
        lastStreamedPoint = mapped

        let clampedPressure = Self.round2(min(1.0, max(0.15, Double(pressure.isFinite ? pressure : 0.5))))
        pendingStreamPoints.append([
            Self.round1(Double(mapped.x)),
            Self.round1(Double(mapped.y)),
            clampedPressure,
        ])

        let now = Date().timeIntervalSinceReferenceDate
        if (now - lastStreamFlushTime) >= 0.028 || pendingStreamPoints.count >= 6 {
            flushPendingLiveStrokePoints(now: now)
        } else if liveStrokeFlushTask == nil {
            liveStrokeFlushTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 30_000_000)
                guard !Task.isCancelled, let self else { return }
                self.liveStrokeFlushTask = nil
                self.flushPendingLiveStrokePoints(now: Date().timeIntervalSinceReferenceDate)
            }
        }
    }

    func endLivePencilStroke(cancelled: Bool) {
        guard let sid = liveStrokeId else { return }
        liveStrokeFlushTask?.cancel()
        liveStrokeFlushTask = nil

        if cancelled {
            pendingStreamPoints.removeAll()
            liveStrokeId = nil
            liveStrokePendingCleanupId = nil
            lastStreamedPoint = nil
            liveStrokeCleanupTask?.cancel()
            liveStrokeCleanupTask = nil
            syncClient.sendLiveStrokeCancel(strokeId: sid)
            return
        }

        flushPendingLiveStrokePoints(now: Date().timeIntervalSinceReferenceDate)
        liveStrokeId = nil
        liveStrokePendingCleanupId = sid
        lastStreamedPoint = nil
        pendingStreamPoints.removeAll()

        let genAtEnd = liveInkSyncGeneration
        liveStrokeCleanupTask?.cancel()
        liveStrokeCleanupTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled, let self else { return }
            self.liveStrokeCleanupTask = nil
            guard self.liveInkSyncGeneration == genAtEnd else { return }
            if self.liveStrokePendingCleanupId == sid {
                self.liveStrokePendingCleanupId = nil
            }
            self.syncClient.sendLiveStrokeCancel(strokeId: sid)
        }
    }

    private func mapCanonicalPointForLiveStroke(_ canonicalPoint: CGPoint, isBoard: Bool, isPDF: Bool) -> CGPoint {
        if isBoard || isPDF {
            return canonicalPoint
        }
        return slideViewportRect.stageToReveal(canonicalPoint)
    }

    private func flushPendingLiveStrokePoints(now: TimeInterval) {
        liveStrokeFlushTask?.cancel()
        liveStrokeFlushTask = nil
        guard let sid = liveStrokeId, !pendingStreamPoints.isEmpty else { return }
        let batch = pendingStreamPoints
        pendingStreamPoints.removeAll(keepingCapacity: true)
        lastStreamFlushTime = now
        syncClient.sendLiveStrokePoints(strokeId: sid, points: batch)
    }

    private func cancelActiveLiveStroke(notifyServer: Bool) {
        liveStrokeFlushTask?.cancel()
        liveStrokeFlushTask = nil
        liveStrokeCleanupTask?.cancel()
        liveStrokeCleanupTask = nil
        pendingStreamPoints.removeAll()
        lastStreamedPoint = nil

        let activeId = liveStrokeId
        let pendingId = liveStrokePendingCleanupId
        liveStrokeId = nil
        liveStrokePendingCleanupId = nil

        if notifyServer {
            if let activeId {
                syncClient.sendLiveStrokeCancel(strokeId: activeId)
            } else if let pendingId {
                syncClient.sendLiveStrokeCancel(strokeId: pendingId)
            }
        }
    }

    private static func round1(_ v: Double) -> Double { (v * 10).rounded() / 10 }
    private static func round2(_ v: Double) -> Double { (v * 100).rounded() / 100 }

    func syncCurrentPageInkToMac() {
        liveInkSyncGeneration &+= 1
        liveStrokeFlushTask?.cancel()
        liveStrokeFlushTask = nil
        liveStrokeCleanupTask?.cancel()
        liveStrokeCleanupTask = nil
        liveStrokePendingCleanupId = nil
        liveStrokeId = nil
        lastStreamedPoint = nil
        pendingStreamPoints.removeAll()

        guard syncClient.isDeckSyncActive else { return }
        let activeSlideRect: NormalizedSlideRect = (board.active || isViewingPDF) ? .full : slideViewportRect
        let pkVectors = StrokeConverter.toVectorStrokes(canonicalDrawing: currentDrawing, slideRect: activeSlideRect)
        let mappedDiagrams: [VectorStroke]
        if board.active {
            mappedDiagrams = currentDiagrams
        } else if isViewingPDF {
            mappedDiagrams = currentDiagrams.map { pdfDiagramPageStrokes[$0.id] ?? mapStrokeForMacSync($0) }
        } else {
            mappedDiagrams = currentDiagrams.map { slideViewportRect.mapStrokeStageToReveal($0) }
        }
        let combined = mappedDiagrams + pkVectors
        if board.active {
            syncClient.sendStrokes(target: "board", slideKey: nil, pageIndex: board.pageIndex, strokes: combined)
        } else if isViewingPDF {
            syncClient.sendStrokes(target: "slide", slideKey: "pdf-\(pdfPageIndex)", pageIndex: nil, strokes: combined)
        } else {
            syncClient.sendStrokes(target: "slide", slideKey: revealState.slideKey, pageIndex: nil, strokes: combined)
        }
    }

    // MARK: - Unified Navigation (Buttons + Hardware Keyboard / Wireless Clicker)

    func navigateDirection(_ dir: WebViewCommand) {
        if board.active {
            switch dir {
            case .left: switchBoardPage(delta: -1)
            case .right: switchBoardPage(delta: 1)
            default: break
            }
            return
        }
        switch activeContent {
        case .htmlSlide:
            webCommandSubject.send(dir)
        case .pdfExam:
            switch dir {
            case .left, .up:
                setPDFPageIndex(pdfPageIndex - 1, notifyServer: true)
            case .right, .down:
                setPDFPageIndex(pdfPageIndex + 1, notifyServer: true)
            case .setState, .setZoomLock:
                break
            }
        case .none:
            break
        }
    }

    // MARK: - Real-Time AI Injected Cards (Teacher-Preview Safety Gate)

    private func canonicalCardSlideKey(_ rawKey: String) -> String {
        let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("pdf-") {
            return "pdf:page-\(trimmed.dropFirst(4))"
        }
        return trimmed
    }

    private func handleRemoteCardUpsert(slideKey: String, card: InjectedCard) {
        let key = canonicalCardSlideKey(slideKey)
        var list = cardsBySlide[key] ?? []
        if let idx = list.firstIndex(where: { $0.id == card.id }) {
            list[idx] = card
        } else {
            list.append(card)
            if !card.published && key == activeAnnotationKey {
                showToast("收到 AI 预览卡片 · 仅教师可见")
            }
        }
        cardsBySlide[key] = list
    }

    private func handleRemoteCardRemove(slideKey: String, cardId: String) {
        let key = canonicalCardSlideKey(slideKey)
        guard var list = cardsBySlide[key] else { return }
        list.removeAll { $0.id == cardId }
        if list.isEmpty {
            cardsBySlide.removeValue(forKey: key)
        } else {
            cardsBySlide[key] = list
        }
    }

    private func handleRemoteCardClear(slideKey: String?) {
        if let slideKey, !slideKey.isEmpty {
            cardsBySlide.removeValue(forKey: canonicalCardSlideKey(slideKey))
        } else {
            cardsBySlide.removeAll()
        }
    }

    private func locateCard(_ id: String) -> (slideKey: String, index: Int)? {
        let preferred = activeAnnotationKey
        if let list = cardsBySlide[preferred], let idx = list.firstIndex(where: { $0.id == id }) {
            return (preferred, idx)
        }
        for (key, list) in cardsBySlide {
            if let idx = list.firstIndex(where: { $0.id == id }) {
                return (key, idx)
            }
        }
        return nil
    }

    func publishCard(_ id: String) {
        guard let loc = locateCard(id), var list = cardsBySlide[loc.slideKey] else { return }
        var updated = list[loc.index]
        updated.published = true
        list[loc.index] = updated
        cardsBySlide[loc.slideKey] = list
        syncClient.sendCardUpsert(slideKey: loc.slideKey, card: updated)
        showToast("卡片已投到大屏")
    }

    func moveCard(_ id: String, x: Double, y: Double) {
        guard let loc = locateCard(id), var list = cardsBySlide[loc.slideKey] else { return }
        var updated = list[loc.index]
        let clampedW = max(0.18, min(0.90, updated.w.isFinite ? updated.w : 0.42))
        let maxX = max(0.015, 0.985 - clampedW)
        updated.w = clampedW
        updated.x = max(0.015, min(maxX, x.isFinite ? x : updated.x))
        updated.y = max(0.02, min(0.85, y.isFinite ? y : updated.y))
        list[loc.index] = updated
        cardsBySlide[loc.slideKey] = list
        syncClient.sendCardUpsert(slideKey: loc.slideKey, card: updated)
    }

    func removeCard(_ id: String) {
        guard let loc = locateCard(id), var list = cardsBySlide[loc.slideKey] else { return }
        list.remove(at: loc.index)
        if list.isEmpty {
            cardsBySlide.removeValue(forKey: loc.slideKey)
        } else {
            cardsBySlide[loc.slideKey] = list
        }
        syncClient.sendCardRemove(slideKey: loc.slideKey, cardId: id)
    }

    func clearCurrentSlideCards() {
        let key = activeAnnotationKey
        cardsBySlide.removeValue(forKey: key)
        syncClient.sendCardClear(slideKey: key)
        showToast("已清除本页 AI 卡片")
    }

    // MARK: - Full-Deck Annotated PDF Export & Current-Page PNG Export

    /// Exports current page's canonical 1280×720 annotations (background + published cards + diagrams + vector ink)
    /// as a crisp PNG image matching Stage layering.
    func exportCurrentPageAnnotationPNG() -> UIImage? {
        let size = SlidePadConstants.logicalSize
        let bounds = CGRect(origin: .zero, size: size)
        let inkVectors = StrokeConverter.toVectorStrokes(canonicalDrawing: currentDrawing, slideRect: .full)
        let diags = currentDiagrams
        let cards = currentPublishedCards
        let isBoard = board.active
        let bg = board.bg

        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { ctx in
            let cg = ctx.cgContext
            if isBoard {
                SlidePadPDFExportRenderer.drawBoardPaperBackground(bg: bg, in: cg, rect: bounds)
            } else {
                UIColor.white.setFill()
                ctx.fill(bounds)
            }
            for card in cards {
                SlidePadPDFExportRenderer.drawInjectedCardForExport(card, in: cg, targetRect: bounds)
            }
            for diag in diags {
                SlidePadPDFExportRenderer.drawVectorDiagramForExport(diag, in: cg, targetRect: bounds)
            }
            for stroke in inkVectors {
                SlidePadPDFExportRenderer.drawVectorInkStrokeForExport(stroke, in: cg, targetRect: bounds)
            }
        }
    }

    /// Exports the full annotated deck (HTML slides or Exam PDF pages + all non-empty Scratchpad pages)
    /// off the MainActor using true CoreGraphics vectors for pen/highlighter strokes & diagrams!
    func exportFullDeckPDF(includeAllPDFPages: Bool = false) async -> URL? {
        guard let content = activeContent else { return nil }
        guard !isExportingPDF else { return nil }
        isExportingPDF = true
        defer { isExportingPDF = false }

        let docID = activeDocID
        let deckTitle = content.displayTitle
        let boardIndices = collectNonEmptyBoardPageIndices(forDocID: docID)

        // Prepare live slide snapshot on MainActor (only when viewing HTML slide without board overlay)
        var liveSlideSnapshot: UIImage?
        if case .htmlSlide = content, !board.active {
            liveSlideSnapshot = await captureLiveStageWebViewSnapshot()
        }

        // Load PDF data on MainActor / network before handing immutable snapshot to background worker
        var isPDFContent = false
        var pdfData: Data?
        if case .pdfExam(let pdfURL, _, _) = content {
            isPDFContent = true
            if pdfURL.isFileURL {
                let accessed = pdfURL.startAccessingSecurityScopedResource()
                defer {
                    if accessed { pdfURL.stopAccessingSecurityScopedResource() }
                }
                pdfData = try? Data(contentsOf: pdfURL)
            } else {
                if let (data, _) = try? await directAPISession.data(from: pdfURL) {
                    pdfData = data
                }
            }
        }

        // Build immutable snapshot on MainActor (pre-converting PKDrawings to canonical VectorStrokes)
        let prefix = "\(docID)::"
        var inkVectorsByPageKey: [String: [VectorStroke]] = [:]
        for (k, drawing) in drawings where k.hasPrefix(prefix) && !drawing.strokes.isEmpty {
            let vectors = StrokeConverter.toVectorStrokes(canonicalDrawing: drawing, slideRect: .full)
            if !vectors.isEmpty {
                inkVectorsByPageKey[k] = vectors
            }
        }
        var diagramsByPageKey: [String: [VectorStroke]] = [:]
        for (k, list) in diagrams where k.hasPrefix(prefix) && !list.isEmpty {
            diagramsByPageKey[k] = list
        }
        var publishedCardsByKey: [String: [InjectedCard]] = [:]
        for (rawKey, list) in cardsBySlide {
            let published = list.filter { $0.published }
            if !published.isEmpty {
                let canonical = canonicalCardSlideKey(rawKey)
                publishedCardsByKey[canonical] = (publishedCardsByKey[canonical] ?? []) + published
            }
        }

        var htmlSlideKeys = collectAnnotatedHTMLSlideKeys(forDocID: docID)
        if !isPDFContent && htmlSlideKeys.isEmpty && boardIndices.isEmpty {
            htmlSlideKeys = [revealState.slideKey]
        }

        let pdfOutputURL = makeExportPDFTempURL(title: deckTitle)
        let snapshot = SlidePadPDFExportSnapshot(
            docID: docID,
            deckTitle: deckTitle,
            isPDF: isPDFContent,
            pdfData: pdfData,
            includeAllPDFPages: includeAllPDFPages,
            currentPDFPageIndex: pdfPageIndex,
            currentRevealSlideKey: revealState.slideKey,
            liveSlideSnapshot: liveSlideSnapshot,
            boardBg: board.bg,
            boardIndices: boardIndices,
            htmlSlideKeys: htmlSlideKeys,
            inkVectorsByPageKey: inkVectorsByPageKey,
            diagramsByPageKey: diagramsByPageKey,
            publishedCardsByKey: publishedCardsByKey,
            outputURL: pdfOutputURL
        )

        // Clean up stale exported PDFs & run heavy vector PDF generation off the MainActor
        let result: Result<Int, Error> = await Task.detached(priority: .userInitiated) {
            SlidePadPDFExportRenderer.cleanupStaleTempExportPDFs(keeping: snapshot.outputURL)
            do {
                let count = try SlidePadPDFExportRenderer.render(snapshot: snapshot)
                return .success(count)
            } catch {
                return .failure(error)
            }
        }.value

        switch result {
        case .success(let renderedPages):
            if renderedPages > 0 {
                showToast("已生成板书 PDF（\(renderedPages) 页）")
                return pdfOutputURL
            }
            return nil
        case .failure(let error):
            showToast("PDF 导出失败：\(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - PDF Export Helpers

    private func collectAnnotatedHTMLSlideKeys(forDocID docID: String) -> [String] {
        let slidePrefix = "\(docID)::slide::"
        var keys = Set<String>()

        for (k, drawing) in drawings where k.hasPrefix(slidePrefix) && !drawing.strokes.isEmpty {
            keys.insert(String(k.dropFirst(slidePrefix.count)))
        }
        for (k, list) in diagrams where k.hasPrefix(slidePrefix) && !list.isEmpty {
            keys.insert(String(k.dropFirst(slidePrefix.count)))
        }
        for (k, list) in cardsBySlide {
            if !k.hasPrefix("board:") && !k.hasPrefix("pdf:") && !k.hasPrefix("pdf-") {
                if list.contains(where: { $0.published }) {
                    keys.insert(k)
                }
            }
        }

        return keys.sorted { lhs, rhs in
            let lp = parseSlideKeyPair(lhs)
            let rp = parseSlideKeyPair(rhs)
            if lp.0 != rp.0 { return lp.0 < rp.0 }
            if lp.1 != rp.1 { return lp.1 < rp.1 }
            return lhs < rhs
        }
    }

    private func parseSlideKeyPair(_ key: String) -> (Int, Int) {
        let parts = key.split(separator: "-")
        let h = parts.first.flatMap { Int($0) } ?? Int.max
        let v = parts.dropFirst().first.flatMap { Int($0) } ?? 0
        return (h, v)
    }

    private func collectNonEmptyBoardPageIndices(forDocID docID: String) -> [Int] {
        let boardPrefix = "\(docID)::board::"
        var indices = Set<Int>()

        for (k, drawing) in drawings where k.hasPrefix(boardPrefix) && !drawing.strokes.isEmpty {
            if let idx = Int(k.dropFirst(boardPrefix.count)), idx >= 0 {
                indices.insert(idx)
            }
        }
        for (k, list) in diagrams where k.hasPrefix(boardPrefix) && !list.isEmpty {
            if let idx = Int(k.dropFirst(boardPrefix.count)), idx >= 0 {
                indices.insert(idx)
            }
        }
        for (k, list) in cardsBySlide where k.hasPrefix("board:") {
            if list.contains(where: { $0.published }),
               let idx = Int(k.dropFirst("board:".count)), idx >= 0 {
                indices.insert(idx)
            }
        }

        return indices.sorted()
    }

    private func makeExportPDFTempURL(title: String) -> URL {
        let invalid = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        let cleaned = title
            .components(separatedBy: invalid)
            .joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let safeTitle = cleaned.isEmpty ? "SlidePad" : String(cleaned.prefix(48))
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = fmt.string(from: Date())
        let filename = "\(safeTitle)-板书-\(stamp).pdf"
        return FileManager.default.temporaryDirectory.appendingPathComponent(filename)
    }

    private func captureLiveStageWebViewSnapshot() async -> UIImage? {
        guard let windowScene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive && $0.session.role == .windowApplication }),
              let rootView = windowScene.windows.first(where: { $0.isKeyWindow }) ?? windowScene.windows.first,
              let webView = findPrimarySlideWebView(in: rootView) else {
            return nil
        }
        let cfg = WKSnapshotConfiguration()
        cfg.afterScreenUpdates = false
        return try? await webView.takeSnapshot(configuration: cfg)
    }

    private func findPrimarySlideWebView(in view: UIView) -> WKWebView? {
        if let wv = view as? WKWebView, !wv.isHidden, wv.alpha > 0.05,
           wv.bounds.width >= 400, wv.bounds.height >= 220 {
            return wv
        }
        for sub in view.subviews {
            if let found = findPrimarySlideWebView(in: sub) {
                return found
            }
        }
        return nil
    }
}

// MARK: - Off-MainActor Vector PDF & PNG Export Engine

private struct SlidePadPDFExportSnapshot: @unchecked Sendable {
    let docID: String
    let deckTitle: String
    let isPDF: Bool
    let pdfData: Data?
    let includeAllPDFPages: Bool
    let currentPDFPageIndex: Int
    let currentRevealSlideKey: String
    let liveSlideSnapshot: UIImage?
    let boardBg: BoardBackground
    let boardIndices: [Int]
    let htmlSlideKeys: [String]
    let inkVectorsByPageKey: [String: [VectorStroke]]
    let diagramsByPageKey: [String: [VectorStroke]]
    let publishedCardsByKey: [String: [InjectedCard]]
    let outputURL: URL

    func pageKey(forSlide slideKey: String) -> String {
        "\(docID)::slide::\(slideKey)"
    }

    func pageKey(forBoardPage idx: Int) -> String {
        "\(docID)::board::\(idx)"
    }

    func pageKey(forPDFPage idx: Int) -> String {
        "\(docID)::pdf::\(idx)"
    }
}

private enum SlidePadPDFExportRenderer {
    static func cleanupStaleTempExportPDFs(keeping keepURL: URL) {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory
        guard let items = try? fm.contentsOfDirectory(
            at: tmpDir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let cutoff = Date().addingTimeInterval(-300) // Remove exported PDFs older than 5 minutes
        for url in items {
            guard url != keepURL,
                  url.pathExtension.lowercased() == "pdf",
                  url.lastPathComponent.contains("-板书-") else { continue }
            let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if mtime < cutoff {
                try? fm.removeItem(at: url)
            }
        }
    }

    static func render(snapshot: SlidePadPDFExportSnapshot) throws -> Int {
        let defaultBounds = CGRect(origin: .zero, size: SlidePadConstants.logicalSize)
        let meta: [String: Any] = [
            kCGPDFContextTitle as String: snapshot.deckTitle,
            kCGPDFContextCreator as String: "SlidePad iPad",
        ]
        let format = UIGraphicsPDFRendererFormat()
        format.documentInfo = meta
        let renderer = UIGraphicsPDFRenderer(bounds: defaultBounds, format: format)

        var renderedPages = 0

        try renderer.writePDF(to: snapshot.outputURL) { pdfCtx in
            let cg = pdfCtx.cgContext

            if snapshot.isPDF {
                let loadedPDFDoc = snapshot.pdfData.flatMap { PDFDocument(data: $0) }
                if let doc = loadedPDFDoc, doc.pageCount > 0 {
                    var selectedIndices: [Int] = []
                    if snapshot.includeAllPDFPages {
                        selectedIndices = Array(0..<doc.pageCount)
                    } else {
                        for idx in 0..<doc.pageCount {
                            let pKey = snapshot.pageKey(forPDFPage: idx)
                            let hasInk = !(snapshot.inkVectorsByPageKey[pKey]?.isEmpty ?? true)
                            let hasDiag = !(snapshot.diagramsByPageKey[pKey]?.isEmpty ?? true)
                            let hasCards = !(snapshot.publishedCardsByKey["pdf:page-\(idx)"]?.isEmpty ?? true)
                            if hasInk || hasDiag || hasCards {
                                selectedIndices.append(idx)
                            }
                        }
                        if selectedIndices.isEmpty && snapshot.boardIndices.isEmpty {
                            selectedIndices = [max(0, min(doc.pageCount - 1, snapshot.currentPDFPageIndex))]
                        }
                    }

                    for idx in selectedIndices {
                        autoreleasepool {
                            guard let page = doc.page(at: idx) else { return }
                            let rawBox = page.bounds(for: .cropBox)
                            let rotation = ((page.rotation % 360) + 360) % 360
                            let pageSize = (rotation == 90 || rotation == 270)
                                ? CGSize(width: rawBox.height, height: rawBox.width)
                                : rawBox.size
                            let pageBounds = CGRect(
                                origin: .zero,
                                size: CGSize(width: max(100, pageSize.width), height: max(100, pageSize.height))
                            )
                            pdfCtx.beginPage(withBounds: pageBounds, pageInfo: [:])
                            renderedPages += 1

                            UIColor.white.setFill()
                            cg.fill(pageBounds)

                            // Draw original PDF vector page with Quartz Y-flip
                            cg.saveGState()
                            cg.translateBy(x: 0, y: pageBounds.height)
                            cg.scaleBy(x: 1, y: -1)
                            page.draw(with: .cropBox, to: cg)
                            cg.restoreGState()

                            // Stage-matched layering: Published Cards -> Vector Diagrams -> Vector Ink!
                            let pKey = snapshot.pageKey(forPDFPage: idx)
                            for card in snapshot.publishedCardsByKey["pdf:page-\(idx)"] ?? [] {
                                drawInjectedCardForExport(card, in: cg, targetRect: pageBounds)
                            }
                            for diag in snapshot.diagramsByPageKey[pKey] ?? [] {
                                drawVectorDiagramForExport(diag, in: cg, targetRect: pageBounds)
                            }
                            for stroke in snapshot.inkVectorsByPageKey[pKey] ?? [] {
                                drawVectorInkStrokeForExport(stroke, in: cg, targetRect: pageBounds)
                            }
                        }
                    }
                } else if snapshot.boardIndices.isEmpty {
                    autoreleasepool {
                        let idx = max(0, snapshot.currentPDFPageIndex)
                        pdfCtx.beginPage(withBounds: defaultBounds, pageInfo: [:])
                        renderedPages += 1
                        drawStudioSlideSheet(title: snapshot.deckTitle, badge: "第 \(idx + 1) 页", in: cg, rect: defaultBounds)
                        let pKey = snapshot.pageKey(forPDFPage: idx)
                        for card in snapshot.publishedCardsByKey["pdf:page-\(idx)"] ?? [] {
                            drawInjectedCardForExport(card, in: cg, targetRect: defaultBounds)
                        }
                        for diag in snapshot.diagramsByPageKey[pKey] ?? [] {
                            drawVectorDiagramForExport(diag, in: cg, targetRect: defaultBounds)
                        }
                        for stroke in snapshot.inkVectorsByPageKey[pKey] ?? [] {
                            drawVectorInkStrokeForExport(stroke, in: cg, targetRect: defaultBounds)
                        }
                    }
                }
            } else {
                for sk in snapshot.htmlSlideKeys {
                    autoreleasepool {
                        pdfCtx.beginPage(withBounds: defaultBounds, pageInfo: [:])
                        renderedPages += 1

                        if sk == snapshot.currentRevealSlideKey, let snap = snapshot.liveSlideSnapshot {
                            UIColor(red: 0x15/255.0, green: 0x1B/255.0, blue: 0x3C/255.0, alpha: 1).setFill()
                            cg.fill(defaultBounds)
                            snap.draw(in: defaultBounds)
                            drawExportCornerPill(text: "Slide \(sk)", darkPaper: true, in: cg, rect: defaultBounds)
                        } else {
                            drawStudioSlideSheet(title: snapshot.deckTitle, badge: "Slide \(sk)", in: cg, rect: defaultBounds)
                        }

                        let pKey = snapshot.pageKey(forSlide: sk)
                        for card in snapshot.publishedCardsByKey[sk] ?? [] {
                            drawInjectedCardForExport(card, in: cg, targetRect: defaultBounds)
                        }
                        for diag in snapshot.diagramsByPageKey[pKey] ?? [] {
                            drawVectorDiagramForExport(diag, in: cg, targetRect: defaultBounds)
                        }
                        for stroke in snapshot.inkVectorsByPageKey[pKey] ?? [] {
                            drawVectorInkStrokeForExport(stroke, in: cg, targetRect: defaultBounds)
                        }
                    }
                }
            }

            // Always append all non-empty Scratchpad (`board:*`) pages in order
            for bIdx in snapshot.boardIndices {
                autoreleasepool {
                    pdfCtx.beginPage(withBounds: defaultBounds, pageInfo: [:])
                    renderedPages += 1

                    drawBoardPaperBackground(bg: snapshot.boardBg, in: cg, rect: defaultBounds)
                    drawExportCornerPill(
                        text: "\(snapshot.deckTitle) · 白板 P\(bIdx + 1)",
                        darkPaper: snapshot.boardBg == .dark,
                        in: cg,
                        rect: defaultBounds
                    )

                    let bKey = snapshot.pageKey(forBoardPage: bIdx)
                    for card in snapshot.publishedCardsByKey["board:\(bIdx)"] ?? [] {
                        drawInjectedCardForExport(card, in: cg, targetRect: defaultBounds)
                    }
                    for diag in snapshot.diagramsByPageKey[bKey] ?? [] {
                        drawVectorDiagramForExport(diag, in: cg, targetRect: defaultBounds)
                    }
                    for stroke in snapshot.inkVectorsByPageKey[bKey] ?? [] {
                        drawVectorInkStrokeForExport(stroke, in: cg, targetRect: defaultBounds)
                    }
                }
            }
        }

        return renderedPages
    }

    static func drawBoardPaperBackground(bg: BoardBackground, in cg: CGContext, rect: CGRect) {
        cg.saveGState()
        defer { cg.restoreGState() }

        let sx = rect.width / SlidePadConstants.logicalWidth
        let sy = rect.height / SlidePadConstants.logicalHeight
        let ws = sy

        switch bg {
        case .white:
            UIColor(red: 0xFB/255.0, green: 0xFC/255.0, blue: 0xFE/255.0, alpha: 1).setFill()
            cg.fill(rect)

        case .grid:
            UIColor(red: 0xFB/255.0, green: 0xFC/255.0, blue: 0xFE/255.0, alpha: 1).setFill()
            cg.fill(rect)

            let minorStep: CGFloat = 32
            let majorEvery = 5
            let minorColor = UIColor(red: 0x15/255.0, green: 0x1B/255.0, blue: 0x3C/255.0, alpha: 0.085)
            let majorColor = UIColor(red: 0x15/255.0, green: 0x1B/255.0, blue: 0x3C/255.0, alpha: 0.18)

            let minorPath = CGMutablePath()
            let majorPath = CGMutablePath()

            var col = 0
            while CGFloat(col) * minorStep <= SlidePadConstants.logicalWidth + 0.5 {
                let x = rect.minX + CGFloat(col) * minorStep * sx
                let target = (col % majorEvery == 0) ? majorPath : minorPath
                target.move(to: CGPoint(x: x, y: rect.minY))
                target.addLine(to: CGPoint(x: x, y: rect.maxY))
                col += 1
            }

            var row = 0
            while CGFloat(row) * minorStep <= SlidePadConstants.logicalHeight + 0.5 {
                let y = rect.minY + CGFloat(row) * minorStep * sy
                let target = (row % majorEvery == 0) ? majorPath : minorPath
                target.move(to: CGPoint(x: rect.minX, y: y))
                target.addLine(to: CGPoint(x: rect.maxX, y: y))
                row += 1
            }

            cg.addPath(minorPath)
            cg.setStrokeColor(minorColor.cgColor)
            cg.setLineWidth(max(0.75, 1.0 * ws))
            cg.strokePath()

            cg.addPath(majorPath)
            cg.setStrokeColor(majorColor.cgColor)
            cg.setLineWidth(max(1.0, 1.3 * ws))
            cg.strokePath()

        case .dark:
            UIColor(red: 0x15/255.0, green: 0x1B/255.0, blue: 0x3C/255.0, alpha: 1).setFill()
            cg.fill(rect)

            let logicalStep: CGFloat = 36
            let dotR = max(0.9, 1.25 * ws)
            cg.setFillColor(UIColor.white.withAlphaComponent(0.15).cgColor)
            var ly: CGFloat = logicalStep / 2
            while ly < SlidePadConstants.logicalHeight {
                var lx: CGFloat = logicalStep / 2
                while lx < SlidePadConstants.logicalWidth {
                    let x = rect.minX + lx * sx
                    let y = rect.minY + ly * sy
                    cg.fillEllipse(in: CGRect(x: x - dotR, y: y - dotR, width: dotR * 2, height: dotR * 2))
                    lx += logicalStep
                }
                ly += logicalStep
            }
        }
    }

    static func drawStudioSlideSheet(title: String, badge: String, in cg: CGContext, rect: CGRect) {
        cg.saveGState()
        defer { cg.restoreGState() }

        UIColor(red: 0xFA/255.0, green: 0xFB/255.0, blue: 0xFD/255.0, alpha: 1).setFill()
        cg.fill(rect)

        UIColor(red: 0x17/255.0, green: 0xB3/255.0, blue: 0xA3/255.0, alpha: 0.9).setFill()
        cg.fill(CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: 4))

        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: UIColor(red: 0x15/255.0, green: 0x1B/255.0, blue: 0x3C/255.0, alpha: 0.45),
        ]
        (title as NSString).draw(
            in: CGRect(x: rect.minX + 24, y: rect.minY + 14, width: rect.width * 0.65, height: 22),
            withAttributes: titleAttrs
        )
        drawExportCornerPill(text: badge, darkPaper: false, in: cg, rect: rect)
    }

    static func drawExportCornerPill(text: String, darkPaper: Bool, in cg: CGContext, rect: CGRect) {
        cg.saveGState()
        defer { cg.restoreGState() }

        let attrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedSystemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: darkPaper
                ? UIColor.white.withAlphaComponent(0.88)
                : UIColor(red: 0x15/255.0, green: 0x1B/255.0, blue: 0x3C/255.0, alpha: 0.85),
        ]
        let textSize = (text as NSString).size(withAttributes: attrs)
        let padX: CGFloat = 12
        let padY: CGFloat = 5
        let pillW = min(rect.width * 0.5, textSize.width + padX * 2)
        let pillH = textSize.height + padY * 2
        let pillRect = CGRect(
            x: rect.maxX - pillW - 18,
            y: rect.minY + 14,
            width: pillW,
            height: pillH
        )
        let pillPath = UIBezierPath(roundedRect: pillRect, cornerRadius: pillH * 0.5)
        (darkPaper
            ? UIColor.white.withAlphaComponent(0.14)
            : UIColor(red: 0x15/255.0, green: 0x1B/255.0, blue: 0x3C/255.0, alpha: 0.08)
        ).setFill()
        pillPath.fill()

        (text as NSString).draw(
            in: CGRect(
                x: pillRect.minX + padX,
                y: pillRect.minY + padY,
                width: pillW - padX * 2,
                height: textSize.height
            ),
            withAttributes: attrs
        )
    }

    static func uiColor(fromHex hex: String) -> UIColor {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&int)
        if cleaned.count == 6 {
            let r = CGFloat((int >> 16) & 0xFF) / 255.0
            let g = CGFloat((int >> 8) & 0xFF) / 255.0
            let b = CGFloat(int & 0xFF) / 255.0
            return UIColor(red: r, green: g, blue: b, alpha: 1)
        }
        return UIColor(red: 0x17/255.0, green: 0xB3/255.0, blue: 0xA3/255.0, alpha: 1)
    }

    /// Renders a canonical `pen` or `highlighter` `VectorStroke` as crisp resolution-independent CoreGraphics vectors!
    /// Uses `ws = targetRect.height / 720` (avoiding A4 portrait distortion) and unified `0.36` highlighter alpha.
    static func drawVectorInkStrokeForExport(_ stroke: VectorStroke, in cg: CGContext, targetRect: CGRect) {
        guard !stroke.points.isEmpty else { return }
        let sx = targetRect.width / SlidePadConstants.logicalWidth
        let sy = targetRect.height / SlidePadConstants.logicalHeight
        let ws = sy
        let isHighlighter = (stroke.tool == "highlighter")
        let baseColor = uiColor(fromHex: stroke.color)
        let lineWidth = max(1.0, CGFloat(stroke.size.isFinite ? stroke.size : 3.6) * ws)

        var pts: [CGPoint] = []
        pts.reserveCapacity(stroke.points.count)
        for p in stroke.points where p.count >= 2 && p[0].isFinite && p[1].isFinite {
            pts.append(CGPoint(
                x: targetRect.minX + CGFloat(p[0]) * sx,
                y: targetRect.minY + CGFloat(p[1]) * sy
            ))
        }
        guard !pts.isEmpty else { return }

        cg.saveGState()
        defer { cg.restoreGState() }

        if isHighlighter {
            cg.setAlpha(0.36)
            cg.beginTransparencyLayer(auxiliaryInfo: nil)
        }

        cg.setStrokeColor(baseColor.cgColor)
        cg.setFillColor(baseColor.cgColor)
        cg.setLineWidth(lineWidth)
        cg.setLineCap(.round)
        cg.setLineJoin(.round)

        if pts.count == 1 {
            let r = lineWidth * 0.5
            cg.fillEllipse(in: CGRect(x: pts[0].x - r, y: pts[0].y - r, width: r * 2, height: r * 2))
        } else {
            let path = CGMutablePath()
            path.move(to: pts[0])
            if pts.count == 2 {
                path.addLine(to: pts[1])
            } else {
                for i in 1..<(pts.count - 1) {
                    let mid = CGPoint(
                        x: (pts[i].x + pts[i + 1].x) * 0.5,
                        y: (pts[i].y + pts[i + 1].y) * 0.5
                    )
                    path.addQuadCurve(to: mid, control: pts[i])
                }
                path.addLine(to: pts[pts.count - 1])
            }
            cg.addPath(path)
            cg.strokePath()
        }

        if isHighlighter {
            cg.endTransparencyLayer()
        }
    }

    static func drawVectorDiagramForExport(_ stroke: VectorStroke, in cg: CGContext, targetRect: CGRect) {
        guard let first = stroke.points.first, let last = stroke.points.last,
              first.count >= 2, last.count >= 2,
              first[0].isFinite, first[1].isFinite, last[0].isFinite, last[1].isFinite else { return }

        cg.saveGState()
        defer { cg.restoreGState() }

        let sx = targetRect.width / SlidePadConstants.logicalWidth
        let sy = targetRect.height / SlidePadConstants.logicalHeight
        let ws = sy
        let p0 = CGPoint(x: targetRect.minX + CGFloat(first[0]) * sx, y: targetRect.minY + CGFloat(first[1]) * sy)
        let p1 = CGPoint(x: targetRect.minX + CGFloat(last[0]) * sx, y: targetRect.minY + CGFloat(last[1]) * sy)
        let rect = CGRect(
            x: min(p0.x, p1.x),
            y: min(p0.y, p1.y),
            width: max(8, abs(p1.x - p0.x)),
            height: max(8, abs(p1.y - p0.y))
        )
        let color = uiColor(fromHex: stroke.color)
        let lw = max(1.2, CGFloat(stroke.size.isFinite ? stroke.size : 3.6) * ws)
        cg.setStrokeColor(color.cgColor)
        cg.setFillColor(color.cgColor)
        cg.setLineWidth(lw)
        cg.setLineCap(.round)
        cg.setLineJoin(.round)

        switch stroke.tool {
        case "dashed_line":
            cg.setLineDash(phase: 0, lengths: [10 * ws, 7 * ws])
            cg.move(to: p0)
            cg.addLine(to: p1)
            cg.strokePath()

        case "arrow":
            cg.move(to: p0)
            cg.addLine(to: p1)
            cg.strokePath()
            let dx = p1.x - p0.x, dy = p1.y - p0.y
            if hypot(dx, dy) > 4 {
                let ang = atan2(dy, dx)
                let hl = max(12 * ws, lw * 4.0)
                cg.move(to: p1)
                cg.addLine(to: CGPoint(x: p1.x - hl * cos(ang - .pi / 6), y: p1.y - hl * sin(ang - .pi / 6)))
                cg.addLine(to: CGPoint(x: p1.x - hl * cos(ang + .pi / 6), y: p1.y - hl * sin(ang + .pi / 6)))
                cg.closePath()
                cg.fillPath()
            }

        case "rect":
            let r = min(10 * ws, rect.width * 0.25, rect.height * 0.25)
            cg.addPath(UIBezierPath(roundedRect: rect, cornerRadius: r).cgPath)
            cg.strokePath()

        case "circle":
            cg.strokeEllipse(in: rect)

        case "triangle":
            cg.move(to: CGPoint(x: rect.minX, y: rect.minY))
            cg.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            cg.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            cg.closePath()
            cg.strokePath()
            let sq = min(18 * ws, rect.width * 0.22, rect.height * 0.22)
            cg.setLineWidth(lw * 0.8)
            cg.move(to: CGPoint(x: rect.minX, y: rect.maxY - sq))
            cg.addLine(to: CGPoint(x: rect.minX + sq, y: rect.maxY - sq))
            cg.addLine(to: CGPoint(x: rect.minX + sq, y: rect.maxY))
            cg.strokePath()

        case "axes":
            let ox = rect.midX
            let oy = rect.midY
            let stepX = 32.0 * sx
            let stepY = 32.0 * sy
            let inset = 8.0 * ws
            let tickInset = 12.0 * ws

            let minorGrid = CGMutablePath()
            let majorGrid = CGMutablePath()
            let minorTicks = CGMutablePath()
            let majorTicks = CGMutablePath()

            var kx = 1
            while ox + CGFloat(kx) * stepX < rect.maxX - inset || ox - CGFloat(kx) * stepX > rect.minX + inset {
                let isMajor = (kx % 5 == 0)
                let tickHalf = isMajor ? 5.5 * ws : 3.5 * ws
                for sign in [-1, 1] {
                    let gx = ox + CGFloat(sign * kx) * stepX
                    if gx > rect.minX + inset && gx < rect.maxX - inset {
                        let gridPath = isMajor ? majorGrid : minorGrid
                        gridPath.move(to: CGPoint(x: gx, y: rect.minY + inset * 0.5))
                        gridPath.addLine(to: CGPoint(x: gx, y: rect.maxY - inset * 0.5))
                        if gx > rect.minX + tickInset && gx < rect.maxX - tickInset {
                            let tickPath = isMajor ? majorTicks : minorTicks
                            tickPath.move(to: CGPoint(x: gx, y: oy - tickHalf))
                            tickPath.addLine(to: CGPoint(x: gx, y: oy + tickHalf))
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
                        let gridPath = isMajor ? majorGrid : minorGrid
                        gridPath.move(to: CGPoint(x: rect.minX + inset * 0.5, y: gy))
                        gridPath.addLine(to: CGPoint(x: rect.maxX - inset * 0.5, y: gy))
                        if gy > rect.minY + tickInset && gy < rect.maxY - tickInset {
                            let tickPath = isMajor ? majorTicks : minorTicks
                            tickPath.move(to: CGPoint(x: ox - tickHalf, y: gy))
                            tickPath.addLine(to: CGPoint(x: ox + tickHalf, y: gy))
                        }
                    }
                }
                ky += 1
                if ky > 64 { break }
            }

            cg.saveGState()
            cg.addPath(minorGrid)
            cg.setStrokeColor(color.withAlphaComponent(0.18).cgColor)
            cg.setLineWidth(max(0.6, 1.0 * ws))
            cg.strokePath()

            cg.addPath(majorGrid)
            cg.setStrokeColor(color.withAlphaComponent(0.32).cgColor)
            cg.setLineWidth(max(0.8, 1.3 * ws))
            cg.strokePath()
            cg.restoreGState()

            cg.move(to: CGPoint(x: rect.minX, y: oy))
            cg.addLine(to: CGPoint(x: rect.maxX, y: oy))
            cg.move(to: CGPoint(x: ox, y: rect.maxY))
            cg.addLine(to: CGPoint(x: ox, y: rect.minY))
            cg.strokePath()

            cg.saveGState()
            cg.addPath(minorTicks)
            cg.setStrokeColor(color.withAlphaComponent(0.82).cgColor)
            cg.setLineWidth(max(0.9, lw * 0.68))
            cg.strokePath()

            cg.addPath(majorTicks)
            cg.setStrokeColor(color.cgColor)
            cg.setLineWidth(max(1.1, lw * 0.85))
            cg.strokePath()
            cg.restoreGState()

            let ah = max(4, 11 * ws)
            let aw = max(2, 5 * ws)
            cg.move(to: CGPoint(x: rect.maxX, y: oy))
            cg.addLine(to: CGPoint(x: rect.maxX - ah, y: oy - aw))
            cg.addLine(to: CGPoint(x: rect.maxX - ah, y: oy + aw))
            cg.closePath()
            cg.fillPath()

            cg.move(to: CGPoint(x: ox, y: rect.minY))
            cg.addLine(to: CGPoint(x: ox - aw, y: rect.minY + ah))
            cg.addLine(to: CGPoint(x: ox + aw, y: rect.minY + ah))
            cg.closePath()
            cg.fillPath()

            let serifFont = UIFont(name: "Georgia-Bold", size: max(9, 15 * ws)) ?? UIFont.boldSystemFont(ofSize: max(9, 15 * ws))
            let labelAttrs: [NSAttributedString.Key: Any] = [.font: serifFont, .foregroundColor: color]
            drawCenteredText("x", at: CGPoint(x: rect.maxX - 11 * ws, y: oy + 16 * ws), attrs: labelAttrs)
            drawCenteredText("y", at: CGPoint(x: ox + 13 * ws, y: rect.minY + 11 * ws), attrs: labelAttrs)
            drawCenteredText("O", at: CGPoint(x: ox - 13 * ws, y: oy + 14 * ws), attrs: labelAttrs)
            if ox + stepX < rect.maxX - 18 * ws {
                let unitAttrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.monospacedSystemFont(ofSize: max(7, 11 * ws), weight: .semibold),
                    .foregroundColor: color.withAlphaComponent(0.75),
                ]
                drawCenteredText("1", at: CGPoint(x: ox + stepX, y: oy + 13 * ws), attrs: unitAttrs)
            }

        case "number_line":
            let oy = (p0.y + p1.y) * 0.5
            let span = max(abs(p1.x - p0.x), 128.0 * sx)
            let ox = (p0.x + p1.x) * 0.5
            let xMin = ox - span * 0.5
            let xMax = ox + span * 0.5
            let stepX = 32.0 * sx

            cg.move(to: CGPoint(x: xMin, y: oy))
            cg.addLine(to: CGPoint(x: xMax, y: oy))
            cg.strokePath()

            let ah = max(5, 12 * ws)
            let aw = max(2.5, 5.5 * ws)
            cg.move(to: CGPoint(x: xMax, y: oy))
            cg.addLine(to: CGPoint(x: xMax - ah, y: oy - aw))
            cg.addLine(to: CGPoint(x: xMax - ah, y: oy + aw))
            cg.closePath()
            cg.fillPath()

            let maxRight = max(0, Int(floor((xMax - 18 * ws - ox) / stepX)))
            let maxLeft = max(0, Int(floor((ox - (xMin + 8 * ws)) / stepX)))
            let totalUnits = maxLeft + maxRight
            let labelStep = (totalUnits <= 14) ? 1 : 2

            let minorTicks = CGMutablePath()
            let majorTicks = CGMutablePath()
            let halfTicks = CGMutablePath()

            majorTicks.move(to: CGPoint(x: ox, y: oy - 8.5 * ws))
            majorTicks.addLine(to: CGPoint(x: ox, y: oy + 8.5 * ws))

            let numAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedSystemFont(ofSize: max(7, 12 * ws), weight: .bold),
                .foregroundColor: color,
            ]
            for k in -maxLeft...maxRight {
                let tx = ox + CGFloat(k) * stepX
                if k != 0 {
                    let isMajor = (abs(k) % 5 == 0)
                    let th = isMajor ? 8.0 * ws : 5.0 * ws
                    let target = isMajor ? majorTicks : minorTicks
                    target.move(to: CGPoint(x: tx, y: oy - th))
                    target.addLine(to: CGPoint(x: tx, y: oy + th))
                }
                if totalUnits <= 8 {
                    let hx = tx + stepX * 0.5
                    if hx > xMin + 6 * ws && hx < xMax - 16 * ws {
                        halfTicks.move(to: CGPoint(x: hx, y: oy - 2.4 * ws))
                        halfTicks.addLine(to: CGPoint(x: hx, y: oy + 2.4 * ws))
                    }
                }
                if k == 0 || abs(k) % labelStep == 0 {
                    drawCenteredText("\(k)", at: CGPoint(x: tx, y: oy + 17 * ws), attrs: numAttrs)
                }
            }
            if totalUnits <= 8 {
                let firstHalfX = ox - CGFloat(maxLeft) * stepX - stepX * 0.5
                if firstHalfX > xMin + 6 * ws {
                    halfTicks.move(to: CGPoint(x: firstHalfX, y: oy - 2.4 * ws))
                    halfTicks.addLine(to: CGPoint(x: firstHalfX, y: oy + 2.4 * ws))
                }
            }

            cg.saveGState()
            cg.addPath(halfTicks)
            cg.setStrokeColor(color.withAlphaComponent(0.45).cgColor)
            cg.setLineWidth(max(0.7, 1.0 * ws))
            cg.strokePath()

            cg.addPath(minorTicks)
            cg.setStrokeColor(color.withAlphaComponent(0.88).cgColor)
            cg.setLineWidth(max(0.9, lw * 0.72))
            cg.strokePath()

            cg.addPath(majorTicks)
            cg.setStrokeColor(color.cgColor)
            cg.setLineWidth(max(1.1, lw * 0.88))
            cg.strokePath()
            cg.restoreGState()

            let dotR = max(2.0, 2.6 * ws)
            cg.fillEllipse(in: CGRect(x: ox - dotR, y: oy - dotR, width: dotR * 2, height: dotR * 2))

        case "polar":
            let ox = rect.midX
            let oy = rect.midY
            let unitR = 32.0 * min(sx, sy)
            let maxR = max(unitR, min(rect.width, rect.height) * 0.5 - 10.0 * ws)
            let ringCount = max(1, Int(floor(maxR / unitR)))
            let outerR = CGFloat(ringCount) * unitR

            cg.saveGState()
            for k in 1...ringCount {
                let r = CGFloat(k) * unitR
                let isMajor = (k % 5 == 0) || (k == ringCount)
                cg.setStrokeColor(color.withAlphaComponent(isMajor ? 0.40 : 0.24).cgColor)
                cg.setLineWidth(isMajor ? max(0.9, 1.3 * ws) : max(0.7, 1.0 * ws))
                cg.strokeEllipse(in: CGRect(x: ox - r, y: oy - r, width: r * 2, height: r * 2))
            }

            let rayStartR = 0.35 * unitR
            let cardinalRays = CGMutablePath()
            let minorRays = CGMutablePath()
            for stepIdx in 1..<12 {
                let deg = stepIdx * 30
                let rad = CGFloat(deg) * .pi / 180.0
                let pStart = CGPoint(x: ox + cos(rad) * rayStartR, y: oy - sin(rad) * rayStartR)
                let pEnd = CGPoint(x: ox + cos(rad) * outerR, y: oy - sin(rad) * outerR)
                let target = (deg % 90 == 0) ? cardinalRays : minorRays
                target.move(to: pStart)
                target.addLine(to: pEnd)
            }
            cg.addPath(minorRays)
            cg.setStrokeColor(color.withAlphaComponent(0.18).cgColor)
            cg.setLineWidth(max(0.65, 1.0 * ws))
            cg.strokePath()

            cg.addPath(cardinalRays)
            cg.setStrokeColor(color.withAlphaComponent(0.34).cgColor)
            cg.setLineWidth(max(0.8, 1.15 * ws))
            cg.strokePath()

            let ticks45 = CGMutablePath()
            for deg in [45, 135, 225, 315] {
                let rad = CGFloat(deg) * .pi / 180.0
                let r0 = max(rayStartR, outerR - 6.0 * ws)
                let r1 = outerR + 3.0 * ws
                ticks45.move(to: CGPoint(x: ox + cos(rad) * r0, y: oy - sin(rad) * r0))
                ticks45.addLine(to: CGPoint(x: ox + cos(rad) * r1, y: oy - sin(rad) * r1))
            }
            cg.addPath(ticks45)
            cg.setStrokeColor(color.withAlphaComponent(0.42).cgColor)
            cg.setLineWidth(max(0.8, 1.1 * ws))
            cg.strokePath()
            cg.restoreGState()

            let axisEndX = ox + outerR + 10.0 * ws
            cg.move(to: CGPoint(x: ox, y: oy))
            cg.addLine(to: CGPoint(x: axisEndX, y: oy))
            cg.strokePath()

            let ah = max(4.5, 11 * ws)
            let aw = max(2.2, 5 * ws)
            cg.move(to: CGPoint(x: axisEndX, y: oy))
            cg.addLine(to: CGPoint(x: axisEndX - ah, y: oy - aw))
            cg.addLine(to: CGPoint(x: axisEndX - ah, y: oy + aw))
            cg.closePath()
            cg.fillPath()

            let poleR = max(2.0, 2.8 * ws)
            cg.fillEllipse(in: CGRect(x: ox - poleR, y: oy - poleR, width: poleR * 2, height: poleR * 2))

            let serifFont = UIFont(name: "Georgia-Bold", size: max(9, 15 * ws)) ?? UIFont.boldSystemFont(ofSize: max(9, 15 * ws))
            let labelAttrs: [NSAttributedString.Key: Any] = [.font: serifFont, .foregroundColor: color]
            drawCenteredText("O", at: CGPoint(x: ox - 13 * ws, y: oy + 14 * ws), attrs: labelAttrs)
            drawCenteredText("x", at: CGPoint(x: ox + outerR + 6 * ws, y: oy + 16 * ws), attrs: labelAttrs)

            let unitAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedSystemFont(ofSize: max(7, 11 * ws), weight: .semibold),
                .foregroundColor: color.withAlphaComponent(0.74),
            ]
            drawCenteredText("1", at: CGPoint(x: ox + unitR, y: oy + 13 * ws), attrs: unitAttrs)
            if ringCount >= 2 {
                drawCenteredText("2", at: CGPoint(x: ox + 2 * unitR, y: oy + 13 * ws), attrs: unitAttrs)
            }

        case "bits8", "array":
            let cols = 8
            let cw = rect.width / CGFloat(cols)
            let labels = stroke.tool == "bits8"
                ? ["128", "64", "32", "16", "8", "4", "2", "1"]
                : ["0", "1", "2", "3", "4", "5", "6", "7"]
            let headerH = 22 * ws
            let boxTop = rect.minY + headerH
            let boxH = max(8, rect.height - headerH)
            cg.stroke(CGRect(x: rect.minX, y: boxTop, width: rect.width, height: boxH))
            let lblAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedSystemFont(ofSize: max(8, 13 * ws), weight: .bold),
                .foregroundColor: color,
            ]
            for i in 0..<cols {
                let cx = rect.minX + CGFloat(i) * cw
                if i > 0 {
                    cg.move(to: CGPoint(x: cx, y: boxTop))
                    cg.addLine(to: CGPoint(x: cx, y: boxTop + boxH))
                    cg.strokePath()
                }
                let lbl = labels[i] as NSString
                let sz = lbl.size(withAttributes: lblAttrs)
                lbl.draw(at: CGPoint(x: cx + (cw - sz.width) * 0.5, y: boxTop - sz.height - 3 * ws), withAttributes: lblAttrs)
            }

        case "truthtable":
            let cols = 4, rows = 5
            let cw = rect.width / CGFloat(cols)
            let rh = rect.height / CGFloat(rows)
            cg.stroke(rect)
            for c in 1..<cols {
                cg.move(to: CGPoint(x: rect.minX + CGFloat(c) * cw, y: rect.minY))
                cg.addLine(to: CGPoint(x: rect.minX + CGFloat(c) * cw, y: rect.maxY))
                cg.strokePath()
            }
            for r in 1..<rows {
                cg.setLineWidth(r == 1 ? lw * 1.6 : lw * 0.85)
                cg.move(to: CGPoint(x: rect.minX, y: rect.minY + CGFloat(r) * rh))
                cg.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + CGFloat(r) * rh))
                cg.strokePath()
            }

        case "node_circle":
            let r = max(6, min(rect.width, rect.height) / 2)
            cg.strokeEllipse(in: CGRect(x: rect.midX - r, y: rect.midY - r, width: r * 2, height: r * 2))

        case "node_linked":
            cg.stroke(rect)
            let splitX = rect.minX + rect.width * 0.65
            cg.move(to: CGPoint(x: splitX, y: rect.minY))
            cg.addLine(to: CGPoint(x: splitX, y: rect.maxY))
            cg.strokePath()
            let dotR = max(2.2, 4 * ws)
            cg.fillEllipse(in: CGRect(x: splitX + rect.width * 0.175 - dotR, y: rect.midY - dotR, width: dotR * 2, height: dotR * 2))

        default:
            break
        }
    }

    private static func drawCenteredText(_ text: String, at center: CGPoint, attrs: [NSAttributedString.Key: Any]) {
        let ns = text as NSString
        let sz = ns.size(withAttributes: attrs)
        ns.draw(at: CGPoint(x: center.x - sz.width * 0.5, y: center.y - sz.height * 0.5), withAttributes: attrs)
    }

    static func drawInjectedCardForExport(_ card: InjectedCard, in cg: CGContext, targetRect: CGRect) {
        cg.saveGState()
        defer { cg.restoreGState() }

        let ws = targetRect.height / SlidePadConstants.logicalHeight
        let clampedW = max(0.18, min(0.90, card.w.isFinite ? card.w : 0.42))
        let maxX = max(0.015, 0.985 - clampedW)
        let normX = max(0.015, min(maxX, card.x.isFinite ? card.x : 0.08))
        let normY = max(0.02, min(0.85, card.y.isFinite ? card.y : 0.10))

        let x = targetRect.minX + CGFloat(normX) * targetRect.width
        let y = targetRect.minY + CGFloat(normY) * targetRect.height
        let w = CGFloat(clampedW) * targetRect.width
        let pad: CGFloat = max(8, 14 * ws)

        let isDark = (card.theme == "dark")
        let isAccent = (card.theme == "accent")
        let bgColor: UIColor = isDark
            ? UIColor(red: 0x15/255.0, green: 0x1B/255.0, blue: 0x3C/255.0, alpha: 0.93)
            : (isAccent
                ? UIColor(red: 0xEC/255.0, green: 0xFE/255.0, blue: 0xFF/255.0, alpha: 0.96)
                : UIColor(white: 1.0, alpha: 0.96))
        let borderColor: UIColor = isAccent
            ? UIColor(red: 0x17/255.0, green: 0xB3/255.0, blue: 0xA3/255.0, alpha: 0.52)
            : (isDark
                ? UIColor.white.withAlphaComponent(0.22)
                : UIColor(red: 0xCB/255.0, green: 0xD5/255.0, blue: 0xE1/255.0, alpha: 1))
        let titleColor: UIColor = isDark
            ? UIColor(red: 0x5E/255.0, green: 0xEA/255.0, blue: 0xD4/255.0, alpha: 1)
            : (isAccent
                ? UIColor(red: 0x0F/255.0, green: 0x76/255.0, blue: 0x6E/255.0, alpha: 1)
                : UIColor(red: 0x0F/255.0, green: 0x17/255.0, blue: 0x2A/255.0, alpha: 1))
        let bodyColor: UIColor = isDark
            ? UIColor.white.withAlphaComponent(0.95)
            : (isAccent
                ? UIColor(red: 0x0F/255.0, green: 0x3D/255.0, blue: 0x3E/255.0, alpha: 1)
                : UIColor(red: 0x1E/255.0, green: 0x29/255.0, blue: 0x3B/255.0, alpha: 1))

        let titleText = card.title.isEmpty ? "AI 卡片" : card.title
        let displayBody: String = {
            if card.kind == "svg" {
                return "[SVG 图示卡片]"
            }
            return card.content
        }()

        let fontSize = max(9, 14 * ws)
        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: fontSize, weight: .bold),
            .foregroundColor: titleColor,
        ]
        let bodyPara = NSMutableParagraphStyle()
        bodyPara.lineSpacing = max(2, 3 * ws)
        let bodyAttrs: [NSAttributedString.Key: Any] = [
            .font: card.kind == "latex"
                ? UIFont.monospacedSystemFont(ofSize: fontSize, weight: .medium)
                : UIFont.systemFont(ofSize: fontSize, weight: .regular),
            .foregroundColor: bodyColor,
            .paragraphStyle: bodyPara,
        ]

        let innerW = max(60, w - pad * 2)
        let titleRect = (titleText as NSString).boundingRect(
            with: CGSize(width: innerW, height: 48 * ws),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: titleAttrs,
            context: nil
        )
        let bodyRect = (displayBody as NSString).boundingRect(
            with: CGSize(width: innerW, height: targetRect.height * 0.6),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: bodyAttrs,
            context: nil
        )

        let gap = max(5, 8 * ws)
        let totalH = min(targetRect.maxY - y - 10, pad + ceil(titleRect.height) + gap + ceil(bodyRect.height) + pad)
        let cardRect = CGRect(x: x, y: y, width: w, height: max(48 * ws, totalH))
        let path = UIBezierPath(roundedRect: cardRect, cornerRadius: max(8, 12 * ws))
        bgColor.setFill()
        path.fill()
        borderColor.setStroke()
        path.lineWidth = max(0.8, 1.25 * ws)
        path.stroke()

        (titleText as NSString).draw(
            with: CGRect(x: cardRect.minX + pad, y: cardRect.minY + pad, width: innerW, height: ceil(titleRect.height) + 2),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: titleAttrs,
            context: nil
        )
        let bodyTop = cardRect.minY + pad + ceil(titleRect.height) + gap
        let availBodyH = max(14, cardRect.maxY - bodyTop - pad)
        (displayBody as NSString).draw(
            with: CGRect(x: cardRect.minX + pad, y: bodyTop, width: innerW, height: availBodyH),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: bodyAttrs,
            context: nil
        )
    }
}
