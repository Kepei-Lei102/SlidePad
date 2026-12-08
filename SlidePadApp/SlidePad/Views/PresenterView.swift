import SwiftUI
import UIKit

/// Full-screen iPad Presenter Workstation:
/// - Exact 16:9 stage aligned 1:1 with 1080p/4K HDMI & Mac Stage
/// - 3 Floating Studio Islands nestled inside the top & bottom 13" iPad Pro letterbox margins (zero scrolling!)
/// - M5 Apple Pencil 12mm Hover-gated drawing + 100% native finger control on HTML slides & Exam PDFs
/// - Hardware keyboard & wireless clicker arrow navigation, idle sleep prevention, unified Undo/Redo + Toast!
struct PresenterView: View {
    @ObservedObject var store: PresentationStore
    let content: PresentationContent

    @Namespace private var toolPillNamespace
    @Namespace private var compactToolPillNamespace
    @State private var showDiagramPicker = false
    @State private var showWidthPicker = false
    @State private var showColorPicker = false
    @State private var showClearDeckConfirm = false
    @State private var hudCollapsed = false
    @State private var answerDrawerWidth: CGFloat = 420
    @State private var drawerDragStartWidth: CGFloat?
    @State private var exportSharePayload: ExportSharePayload?
    @FocusState private var stageFocused: Bool

    private struct ExportSharePayload: Identifiable {
        let id = UUID()
        let items: [Any]
    }

    var body: some View {
        ZStack {
            Color(hex: "#0A0E22").ignoresSafeArea()

            HStack(spacing: 0) {
                // Main 16:9 Stage Workspace + Scoped Floating 3-Island Studio HUD
                // Kept strictly inside the left container so expanding the Teacher Answer Drawer
                // NEVER occludes the drawer header/close button, and the bottom dock stays centered on stage!
                ZStack {
                    GeometryReader { geo in
                        let stageSize = fit16by9(in: geo.size)
                        ZStack {
                            // Scaled Stage Base Stack (HTML Slides / PDF + Scratchpad Background)
                            ZStack {
                                // Layer 0: Permanently mounted SlideWebView or PDFExamView (NEVER destroyed on Scratchpad toggle!)
                                switch content {
                                case .htmlSlide(let url, _, _, _):
                                    SlideWebView(url: url, isStage: false, store: store)
                                case .pdfExam(let url, _, _):
                                    PDFExamView(url: url, isStage: false, store: store)
                                }

                                // Layer 1: Scratchpad Board overlay (opacity toggled, Layer 0 preserved!)
                                ScratchpadBackgroundView(bg: store.board.bg)
                                    .opacity(store.board.active ? 1 : 0)
                                    .allowsHitTesting(false)
                            }
                            .frame(width: stageSize.width, height: stageSize.height)
                            .scaleEffect(store.effectiveLocalViewportScale, anchor: .center)
                            .offset(
                                x: store.effectiveLocalViewportOffsetX * stageSize.width,
                                y: store.effectiveLocalViewportOffsetY * stageSize.height
                            )
                            .frame(width: stageSize.width, height: stageSize.height)
                            .clipped()

                            // Layer 1.5: Real-Time AI Injected Cards (BELOW Diagrams & Pencil so teacher draws right over formulas & SVGs!)
                            InjectedCardOverlayView(store: store, isExternalStage: false)
                                .frame(width: stageSize.width, height: stageSize.height)
                                .clipped()

                            // Layer 2: Unscaled Retina Vector Diagrams + 280ms Comet Laser + Pencil Interaction
                            // Applies viewportTransform natively inside Canvas & inverse-transforms touches cleanly!
                            DiagramOverlayView(store: store, isStage: false)
                                .frame(width: stageSize.width, height: stageSize.height)
                                .clipped()

                            // Layer 3: Native 120Hz Apple PencilKit Canvas at 100% Identity Transform!
                            // Keeps PKTiledView Metal renderer razor-sharp by transforming PKDrawing directly via canonicalToViewTransform.
                            PencilCanvasView(store: store, isInteractive: true)
                                .frame(width: stageSize.width, height: stageSize.height)
                                .clipped()
                                .opacity(shouldHideStagePencilLayer ? 0 : 1)

                            // Layer 4: Palm-Safe Answer Curtain ABOVE scaled stage & unscaled so finger ALWAYS drags handle cleanly!
                            if store.curtainEnabled {
                                AnswerCurtainView(store: store, isStage: false)
                            }

                            // Layer 4.5: Loading / slow-CDN / error overlay ABOVE canvas so Reload & Back buttons always work!
                            if case .htmlSlide = content, !store.board.active {
                                slideLoadStatusOverlay
                            }

                            // Layer 4.8: Teacher-side Blank Screen translucent veil + 1-tap restore pill
                            if store.blankMode != .none {
                                blankScreenTeacherOverlay
                                    .transition(.opacity)
                            }

                            // Layer 4.9: Apple Pencil Pro Squeeze Hover Radial Palette (strictly 236×236pt, zero full-stage backdrop!)
                            if store.isRadialPaletteVisible {
                                let center = RadialPencilPaletteView.clampedCenter(
                                    for: store.radialPaletteAnchor,
                                    in: stageSize
                                )
                                RadialPencilPaletteView(store: store)
                                    .offset(
                                        x: center.x - stageSize.width * 0.5,
                                        y: center.y - stageSize.height * 0.5
                                    )
                                    .transition(
                                        .asymmetric(
                                            insertion: .scale(scale: 0.72).combined(with: .opacity),
                                            removal: .scale(scale: 0.84).combined(with: .opacity)
                                        )
                                    )
                            }

                            // Layer 5: Zero-interference M5 12mm Hover + Apple Pencil Pro + 2-Finger Pinch-Zoom Monitor
                            StageHoverMonitorView(store: store)
                                .allowsHitTesting(false)
                        }
                        .animation(.spring(response: 0.24, dampingFraction: 0.78), value: store.isRadialPaletteVisible)
                        .frame(width: stageSize.width, height: stageSize.height)
                        .overlay {
                            let syncedZoomActive = store.isViewportZoomSynced && store.isViewportZoomed
                            RoundedRectangle(cornerRadius: 4)
                                .stroke(
                                    syncedZoomActive ? Color(hex: "#17B3A3").opacity(0.88) : Color.white.opacity(0.14),
                                    lineWidth: syncedZoomActive ? 1.5 : 1
                                )
                                .shadow(
                                    color: syncedZoomActive ? Color(hex: "#17B3A3").opacity(0.55) : .clear,
                                    radius: syncedZoomActive ? 8 : 0
                                )
                                .allowsHitTesting(false)
                        }
                        .clipped()
                        .position(x: geo.size.width / 2, y: geo.size.height / 2)
                    }

                    // Top-Center Split Studio Zoom Capsule when zoomed on HTML slides (zero slide occlusion!)
                    if store.isViewportZoomed && !store.board.active {
                        zoomResetPill
                            .transition(.scale(scale: 0.92).combined(with: .opacity))
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                            .padding(.top, 14)
                            .environment(\.colorScheme, .dark)
                    }

                    // Top-Trailing Floating Pills (Countdown Timer, plus Zoom Capsule when Scratchpad header owns Top-Center)
                    if store.classroomTimer.active || (store.isViewportZoomed && store.board.active) {
                        VStack(alignment: .trailing, spacing: 8) {
                            if store.classroomTimer.active {
                                ClassroomTimerPillView(
                                    timer: store.classroomTimer,
                                    isStage: false,
                                    onTogglePause: { store.toggleTimerPause() },
                                    onClear: { store.clearTimer() }
                                )
                                .transition(.scale(scale: 0.92).combined(with: .opacity))
                            }
                            if store.isViewportZoomed && store.board.active {
                                zoomResetPill
                                    .transition(.scale(scale: 0.92).combined(with: .opacity))
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                        .padding(.top, 64)
                        .padding(.trailing, 16)
                        .environment(\.colorScheme, .dark)
                    }

                    // Floating 3-Island Studio HUD (docked cleanly inside top & bottom stage margins)
                    if hudCollapsed {
                        collapsedHudButton
                            .environment(\.colorScheme, .dark)
                    } else {
                        VStack(spacing: 0) {
                            // Top Row: Top-Left Island + Centered Compact Scratchpad Header + Top-Right Island
                            ZStack {
                                HStack(spacing: 12) {
                                    topLeftIsland
                                    Spacer()
                                    topRightIsland
                                }
                                if store.board.active {
                                    scratchpadHeader
                                        .transition(.move(edge: .top).combined(with: .opacity))
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.top, 12)

                            Spacer()

                            // Clear-Page Undo Toast & Status Toast
                            if store.clearToastVisible {
                                clearUndoToast
                                    .padding(.bottom, 10)
                                    .transition(.move(edge: .bottom).combined(with: .opacity))
                            } else if let msg = store.statusToastMessage {
                                Text(msg)
                                    .font(.caption.bold())
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                                    .background(studioGlassSurface)
                                    .overlay(Capsule().stroke(Color(hex: "#17B3A3").opacity(0.5), lineWidth: 1))
                                    .padding(.bottom, 10)
                                    .transition(.opacity)
                            }

                            // Bottom-Center Responsive Creative Dock (Zero Horizontal Scrolling!)
                            bottomCreativeDock
                                .padding(.horizontal, 14)
                                .padding(.bottom, 12)
                        }
                        .environment(\.colorScheme, .dark)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                // Private Teacher-Only Answer Peek Drawer (kept alive when collapsed so scroll/page position is preserved!)
                if case .pdfExam(_, _, let ansURL) = content, let ansURL {
                    HStack(spacing: 0) {
                        // Resizable drag sash
                        ZStack {
                            Color(hex: "#151B3C")
                            Capsule()
                                .fill(Color.white.opacity(0.35))
                                .frame(width: 4, height: 42)
                        }
                        .frame(width: 14)
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 1)
                                .onChanged { val in
                                    let start = drawerDragStartWidth ?? answerDrawerWidth
                                    if drawerDragStartWidth == nil { drawerDragStartWidth = start }
                                    answerDrawerWidth = max(300, min(620, start - val.translation.width))
                                }
                                .onEnded { _ in
                                    drawerDragStartWidth = nil
                                }
                        )

                        TeacherAnswerPeekView(url: ansURL) {
                            withAnimation(.spring(duration: 0.22)) {
                                store.showAnswerPeek = false
                            }
                        }
                    }
                    .frame(width: store.showAnswerPeek ? answerDrawerWidth : 0)
                    .opacity(store.showAnswerPeek ? 1 : 0)
                    .clipped()
                    .allowsHitTesting(store.showAnswerPeek)
                }
            }
        }
        .statusBarHidden(true)
        .defersSystemGestures(on: .bottom)
        .focusable()
        .focusEffectDisabled()
        .focused($stageFocused)
        .onKeyPress(.leftArrow) {
            store.navigateDirection(.left)
            return .handled
        }
        .onKeyPress(.rightArrow) {
            store.navigateDirection(.right)
            return .handled
        }
        .onKeyPress(.upArrow) {
            store.navigateDirection(.up)
            return .handled
        }
        .onKeyPress(.downArrow) {
            store.navigateDirection(.down)
            return .handled
        }
        .onKeyPress(.space) {
            store.navigateDirection(.right)
            return .handled
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            stageFocused = true
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .sheet(item: $exportSharePayload) { payload in
            ActivityShareSheet(items: payload.items)
        }
        .confirmationDialog(
            "确定清空整套课件板书？",
            isPresented: $showClearDeckConfirm,
            titleVisibility: .visible
        ) {
            Button("清空整套板书", role: .destructive) {
                store.clearCurrentDeck()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将清除当前课件所有页面的手写笔迹、矢量图形、白板页与 AI 卡片，且不可撤销。")
        }
    }

    // MARK: - Slide Load / Error Diagnostics Overlay

    @ViewBuilder
    private var slideLoadStatusOverlay: some View {
        switch store.slideLoadPhase {
        case .idle, .loaded:
            EmptyView()
        case .loading:
            VStack(spacing: 12) {
                ProgressView()
                    .scaleEffect(1.15)
                    .tint(Color(hex: "#17B3A3"))
                Text("正在加载课件…")
                    .font(.subheadline.bold())
                    .foregroundColor(.white)
                if store.isUsingP2PTunnel {
                    Label("AWDL 点对点直连", systemImage: "dot.radiowaves.left.and.right")
                        .font(.caption2.bold())
                        .foregroundColor(Color(hex: "#5EEAD4"))
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 18)
            .background(Color(hex: "#151B3C").opacity(0.92), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.white.opacity(0.18), lineWidth: 1))
            .shadow(color: .black.opacity(0.45), radius: 18, y: 8)
            .allowsHitTesting(false)

        case .slowWarning(let message):
            VStack(spacing: 12) {
                HStack(spacing: 10) {
                    ProgressView()
                        .tint(Color(hex: "#F2B53C"))
                    Text("课件加载缓慢")
                        .font(.headline)
                        .foregroundColor(.white)
                }
                Text(message)
                    .font(.caption)
                    .foregroundColor(Color(hex: "#E8EEF9"))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
                HStack(spacing: 10) {
                    Button {
                        store.reloadActiveSlide()
                    } label: {
                        Label("重新加载", systemImage: "arrow.clockwise")
                            .font(.caption.bold())
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color(hex: "#17B3A3"))

                    Button("关闭提示") {
                        store.dismissSlideLoadWarning()
                    }
                    .buttonStyle(.bordered)
                    .tint(Color(hex: "#F2B53C"))

                    Button("返回课件库") {
                        store.closePresentation()
                    }
                    .buttonStyle(.bordered)
                    .tint(.white)
                }
            }
            .padding(22)
            .padding(.top, 6)
            .background(Color(hex: "#151B3C").opacity(0.95), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(Color(hex: "#F2B53C").opacity(0.55), lineWidth: 1.2)
                    .allowsHitTesting(false)
            )
            .overlay(alignment: .topTrailing) {
                Button {
                    store.dismissSlideLoadWarning()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(.white.opacity(0.85))
                        .frame(width: 30, height: 30)
                        .background(Color.white.opacity(0.12), in: Circle())
                }
                .padding(10)
                .accessibilityLabel("关闭提示")
            }
            .shadow(color: .black.opacity(0.5), radius: 22, y: 10)

        case .failed(let message):
            VStack(spacing: 14) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 32))
                    .foregroundColor(Color(hex: "#F0655B"))
                Text("无法显示课件")
                    .font(.headline)
                    .foregroundColor(.white)
                Text(message)
                    .font(.caption)
                    .foregroundColor(Color(hex: "#E8EEF9"))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 440)
                HStack(spacing: 10) {
                    Button {
                        store.reloadActiveSlide()
                    } label: {
                        Label("重新加载", systemImage: "arrow.clockwise")
                            .font(.caption.bold())
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color(hex: "#17B3A3"))

                    Button("返回课件库") {
                        store.closePresentation()
                    }
                    .buttonStyle(.bordered)
                    .tint(.white)
                }
            }
            .padding(24)
            .background(Color(hex: "#151B3C").opacity(0.96), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Color(hex: "#F0655B").opacity(0.6), lineWidth: 1.2))
            .shadow(color: .black.opacity(0.55), radius: 24, y: 12)
        }
    }

    // MARK: - Teacher-Side Blank Screen Overlay

    private var blankScreenTeacherOverlay: some View {
        let isWhite = (store.blankMode == .white)
        return ZStack {
            Color(hex: "#070A16")
                .opacity(isWhite ? 0.34 : 0.48)
                .allowsHitTesting(false)

            Button {
                store.setBlankMode(.none)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: isWhite ? "sun.max.fill" : "moon.fill")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundColor(isWhite ? Color(hex: "#F2B53C") : Color(hex: "#5EEAD4"))
                    Text(isWhite ? "大屏已白屏暂停 · 点击恢复" : "大屏已黑屏暂停 · 点击恢复")
                        .font(.subheadline.bold())
                        .foregroundColor(.white)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .background(studioGlassSurface)
                .overlay(
                    Capsule()
                        .stroke(
                            (isWhite ? Color(hex: "#F2B53C") : Color(hex: "#17B3A3")).opacity(0.65),
                            lineWidth: 1.2
                        )
                )
            }
            .accessibilityLabel("恢复大屏画面")
        }
    }

    // MARK: - Island 1: Top-Left (Back + Deck Code + Live Sync Pulse)

    private var topLeftIsland: some View {
        HStack(spacing: 8) {
            Button {
                store.closePresentation()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 40, height: 40)
                    .background(Color.white.opacity(0.08), in: Circle())
            }
            .accessibilityLabel("返回课件库")

            Text(content.compactBadge)
                .font(.caption.monospaced().bold())
                .foregroundColor(.white)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 180)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.white.opacity(0.08), in: Capsule())

            HStack(spacing: 6) {
                Circle()
                    .fill(isStageLinked ? Color(hex: "#17B3A3") : Color(hex: "#F2B53C"))
                    .frame(width: 8, height: 8)
                    .shadow(color: (isStageLinked ? Color(hex: "#17B3A3") : Color(hex: "#F2B53C")).opacity(0.8), radius: 4)
                Text(statusText)
                    .font(.caption2.bold())
                    .foregroundColor(isStageLinked ? Color(hex: "#A7F3D0") : Color(hex: "#FDE68A"))
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(Color.white.opacity(0.07), in: Capsule())
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(studioGlassSurface)
    }

    // MARK: - Island 2: Top-Right (Scratchpad, Curtain, Answer Peek, Overflow •••, Collapse)

    private var topRightIsland: some View {
        let menuHighlighted = !store.penOnly || store.blankMode != .none || store.classroomTimer.active || store.isLiveInkStreamEnabled
        let menuAccent: Color = {
            if store.blankMode != .none { return Color(hex: "#F2B53C") }
            if !store.penOnly { return Color(hex: "#F0655B") }
            if store.classroomTimer.active || store.isLiveInkStreamEnabled { return Color(hex: "#17B3A3") }
            return .white
        }()

        return HStack(spacing: 6) {
            islandToggleButton(
                system: "scribble.variable",
                label: "白板",
                active: store.board.active,
                activeColor: Color(hex: "#F2B53C"),
                activeForeground: Color(hex: "#151B3C")
            ) {
                withAnimation(.easeInOut(duration: 0.18)) {
                    store.toggleBoard()
                }
            }

            islandToggleButton(
                system: "rectangle.bottomhalf.inset.filled",
                label: "遮帘",
                active: store.curtainEnabled,
                activeColor: Color(hex: "#17B3A3")
            ) {
                withAnimation(.easeInOut(duration: 0.18)) {
                    store.setCurtainEnabled(!store.curtainEnabled)
                }
            }

            if hasAnswerPDF {
                islandToggleButton(
                    system: "sidebar.trailing",
                    label: "答案",
                    active: store.showAnswerPeek,
                    activeColor: Color(hex: "#F2B53C"),
                    activeForeground: Color(hex: "#151B3C")
                ) {
                    withAnimation(.spring(duration: 0.22)) {
                        store.showAnswerPeek.toggle()
                    }
                }
            }

            // Overflow `•••` Menu: Blank Screen + Classroom Timer + 全触画 + Export PNG + Clear Whole Deck
            Menu {
                Section("大屏暂停") {
                    Button {
                        store.toggleBlankMode(.black)
                    } label: {
                        Label(
                            store.blankMode == .black ? "恢复画面（当前黑屏）" : "黑屏暂停",
                            systemImage: store.blankMode == .black ? "checkmark.circle.fill" : "moon.fill"
                        )
                    }

                    Button {
                        store.toggleBlankMode(.white)
                    } label: {
                        Label(
                            store.blankMode == .white ? "恢复画面（当前白屏）" : "白屏暂停",
                            systemImage: store.blankMode == .white ? "checkmark.circle.fill" : "sun.max.fill"
                        )
                    }
                }

                Menu {
                    Button {
                        store.startTimer(seconds: 60, label: "1 分钟")
                    } label: {
                        Label("1 分钟", systemImage: "timer")
                    }
                    Button {
                        store.startTimer(seconds: 180, label: "3 分钟")
                    } label: {
                        Label("3 分钟", systemImage: "timer")
                    }
                    Button {
                        store.startTimer(seconds: 300, label: "5 分钟")
                    } label: {
                        Label("5 分钟", systemImage: "timer")
                    }
                    Button {
                        store.startTimer(seconds: 600, label: "10 分钟")
                    } label: {
                        Label("10 分钟", systemImage: "timer")
                    }

                    if store.classroomTimer.active {
                        Divider()
                        Button {
                            store.toggleTimerPause()
                        } label: {
                            Label(
                                store.classroomTimer.running ? "暂停倒计时" : "继续倒计时",
                                systemImage: store.classroomTimer.running ? "pause.fill" : "play.fill"
                            )
                        }
                        Button(role: .destructive) {
                            store.clearTimer()
                        } label: {
                            Label("清除倒计时", systemImage: "xmark.circle")
                        }
                    }
                } label: {
                    Label("课堂倒计时", systemImage: "timer")
                }

                Divider()

                Toggle(isOn: Binding(
                    get: { !store.penOnly },
                    set: { allTouch in
                        store.penOnly = !allTouch
                        store.showToast(allTouch ? "已开启全触画（手指/电容笔可书写）" : "已恢复 Apple Pencil 专画 · 手指原生遥控")
                    }
                )) {
                    Label("全触画模式（非悬停笔兜底）", systemImage: "hand.draw")
                }

                Toggle(isOn: Binding(
                    get: { store.isLiveInkStreamEnabled },
                    set: { newValue in
                        if newValue != store.isLiveInkStreamEnabled {
                            store.toggleLiveInkStream()
                        }
                    }
                )) {
                    Label(
                        store.isLiveInkStreamEnabled ? "实时笔迹流（已开 · 落笔同步）" : "实时笔迹流（已关 · 省电）",
                        systemImage: "dot.radiowaves.left.and.right"
                    )
                }

                Divider()

                Menu {
                    Button {
                        if let img = store.exportCurrentPageAnnotationPNG() {
                            exportSharePayload = ExportSharePayload(items: [img])
                        }
                    } label: {
                        Label("导出当前页 PNG", systemImage: "photo")
                    }

                    Button {
                        triggerPDFExport(includeAllPDFPages: false)
                    } label: {
                        Label(
                            store.isViewingPDF ? "导出有板书的页面 PDF" : "导出整套板书 PDF",
                            systemImage: "doc.richtext"
                        )
                    }
                    .disabled(store.isExportingPDF)

                    if store.isViewingPDF {
                        Button {
                            triggerPDFExport(includeAllPDFPages: true)
                        } label: {
                            Label("导出完整 PDF（含全部页面）", systemImage: "doc.on.doc")
                        }
                        .disabled(store.isExportingPDF)
                    }
                } label: {
                    Label(
                        store.isExportingPDF ? "正在导出板书…" : "导出板书",
                        systemImage: "square.and.arrow.up"
                    )
                }

                if !store.currentCards.isEmpty {
                    Divider()
                    Button(role: .destructive) {
                        store.clearCurrentSlideCards()
                    } label: {
                        Label("清除本页 AI 卡片", systemImage: "sparkles.rectangle.stack")
                    }
                }

                Divider()

                Button(role: .destructive) {
                    showClearDeckConfirm = true
                } label: {
                    Label("清空整套课件板书", systemImage: "trash.slash")
                }
            } label: {
                ZStack {
                    Circle()
                        .fill(
                            store.isExportingPDF
                                ? Color(hex: "#17B3A3").opacity(0.22)
                                : (menuHighlighted ? menuAccent.opacity(0.24) : Color.white.opacity(0.08))
                        )
                        .frame(width: 40, height: 40)
                    if store.isExportingPDF {
                        ProgressView()
                            .tint(Color(hex: "#17B3A3"))
                            .scaleEffect(0.82)
                    } else {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundColor(menuHighlighted ? menuAccent : .white)
                    }
                }
            }
            .accessibilityLabel("更多选项")

            Button {
                withAnimation(.spring(duration: 0.22)) { hudCollapsed = true }
            } label: {
                Image(systemName: "arrow.down.right.and.arrow.up.left")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.white.opacity(0.85))
                    .frame(width: 40, height: 40)
                    .background(Color.white.opacity(0.08), in: Circle())
            }
            .accessibilityLabel("收起悬浮栏")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(studioGlassSurface)
    }

    // MARK: - Split Studio Zoom Capsule (`[仅本机书写 / 大屏同步中 | 2.4× · 复位]`)

    private var zoomResetPill: some View {
        let synced = store.isViewportZoomSynced
        return HStack(spacing: 6) {
            // Left segment: 1-tap toggle between 仅本机书写 & 大屏同步中
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                withAnimation(.spring(response: 0.22, dampingFraction: 0.84)) {
                    store.toggleViewportZoomSync()
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: synced ? "tv.fill" : "pencil.and.scribble")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(synced ? Color(hex: "#151B3C") : Color(hex: "#5EEAD4"))
                    Text(synced ? "大屏同步中" : "仅本机书写")
                        .font(.caption.bold())
                        .foregroundColor(synced ? Color(hex: "#151B3C") : .white)
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(
                    synced ? Color(hex: "#F2B53C") : Color.white.opacity(0.08),
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(synced ? "切换为仅本机书写" : "切换为大屏同步缩放")

            Rectangle()
                .fill(Color.white.opacity(0.16))
                .frame(width: 1, height: 18)

            // Right segment: Reset viewport to 1.0× (preserves persisted sync mode!)
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                store.resetViewport(animated: true)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(Color(hex: "#5EEAD4"))
                    Text(String(format: "%.1f× · 复位", Double(store.viewportScale)))
                        .font(.caption.monospacedDigit().bold())
                        .foregroundColor(.white)
                        .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .frame(height: 28)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("复位缩放")
        }
        .padding(.horizontal, 5)
        .frame(height: 36)
        .background(studioGlassSurface)
        .overlay(
            Capsule().stroke(
                (synced ? Color(hex: "#F2B53C") : Color(hex: "#17B3A3")).opacity(0.62),
                lineWidth: 1.2
            )
        )
    }

    // MARK: - Top-Center Compact Scratchpad Header (`[方格 | 白板 | 黑板 | + 新页]`)

    private var scratchpadHeader: some View {
        HStack(spacing: 6) {
            ForEach(BoardBackground.allCases) { bg in
                Button {
                    store.setBoardBackground(bg)
                } label: {
                    HStack(spacing: 5) {
                        boardPaperSwatch(bg)
                        Text(compactBoardTitle(bg))
                            .font(.caption.bold())
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 34)
                    .background(store.board.bg == bg ? Color(hex: "#17B3A3") : Color.white.opacity(0.10), in: Capsule())
                    .foregroundColor(.white)
                }
            }

            dockDivider

            Button {
                store.addBoardPage()
            } label: {
                Label("新页", systemImage: "plus")
                    .font(.caption.bold())
                    .padding(.horizontal, 10)
                    .frame(height: 34)
                    .background(Color.white.opacity(0.12), in: Capsule())
                    .foregroundColor(.white)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(studioGlassSurface)
        .environment(\.colorScheme, .dark)
    }

    private func compactBoardTitle(_ bg: BoardBackground) -> String {
        switch bg {
        case .grid: return "方格"
        case .white: return "白板"
        case .dark: return "黑板"
        }
    }

    private func boardPaperSwatch(_ bg: BoardBackground) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 3)
                .fill(bg == .dark ? Color(hex: "#151B3C") : Color(hex: "#FBFCFE"))
                .frame(width: 14, height: 14)
            if bg == .grid {
                Image(systemName: "grid")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundColor(Color(hex: "#151B3C").opacity(0.65))
            } else if bg == .dark {
                Circle()
                    .fill(Color.white.opacity(0.6))
                    .frame(width: 3, height: 3)
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color.white.opacity(0.55), lineWidth: 0.8))
    }

    // MARK: - Island 3: Bottom-Center Responsive Creative Dock (Zero Scrolling, >=40pt Targets!)

    private var bottomCreativeDock: some View {
        ViewThatFits(in: .horizontal) {
            creativeDockContent(compact: false, namespace: toolPillNamespace)
            creativeDockContent(compact: true, namespace: compactToolPillNamespace)
        }
    }

    private func creativeDockContent(compact: Bool, namespace: Namespace.ID) -> some View {
        HStack(spacing: compact ? 6 : 8) {
            // 1. Route-aware Navigation Cluster
            navCluster

            dockDivider

            // 2. Drawing Tools with Matched-Geometry Active Capsule
            HStack(spacing: 4) {
                toolSegmentButton(system: "pencil.tip", label: "钢笔", tool: .pen, accent: Color(hex: "#17B3A3"), compact: compact, namespace: namespace)
                toolSegmentButton(system: "highlighter", label: "荧光", tool: .highlighter, accent: Color(hex: "#F2B53C"), compact: compact, namespace: namespace)
                toolSegmentButton(system: "eraser", label: "橡皮", tool: .eraser, accent: Color(hex: "#F0655B"), compact: compact, namespace: namespace)
                toolSegmentButton(system: "laser.burst", label: "激光", tool: .laser, accent: Color(hex: "#F0655B"), compact: compact, namespace: namespace)

                // DiagramKit Popover Button (icon-only when unselected; 2-char short label when active in Full layout!)
                Button {
                    showDiagramPicker.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: currentDiagramIcon)
                            .font(.system(size: 15, weight: .semibold))
                        if isDiagramSelected && !compact, let shortLabel = currentDiagramShortLabel {
                            Text(shortLabel)
                                .font(.caption.bold())
                                .lineLimit(1)
                                .transition(.opacity)
                        }
                    }
                    .padding(.horizontal, (isDiagramSelected && !compact) ? 12 : 10)
                    .frame(minWidth: 40, minHeight: 40)
                    .foregroundColor(.white)
                    .background {
                        if isDiagramSelected {
                            Capsule()
                                .fill(Color(hex: "#6366F1"))
                                .matchedGeometryEffect(id: "activeToolPill", in: namespace)
                        } else {
                            Capsule().fill(Color.white.opacity(0.08))
                        }
                    }
                }
                .popover(isPresented: $showDiagramPicker, arrowEdge: .bottom) {
                    diagramKitPopover
                }
                .accessibilityLabel(currentDiagramAccessibilityLabel)
            }

            dockDivider

            // 3. Five Brand Ink Swatches (or compact single-ring popover in narrow layouts!)
            if compact {
                compactColorSwatchButton
            } else {
                HStack(spacing: 7) {
                    ForEach(InkColorPreset.presets) { preset in
                        inkSwatchButton(preset, dismissColorPopover: false)
                    }
                }
            }

            // 4. Stroke-Width Popover Pill (Proportional Color Dot + Crisp Numeric Readout)
            Button {
                showWidthPicker.toggle()
            } label: {
                let isHL = store.isHighlighterWidthActive
                let dotDiameter: CGFloat = isHL
                    ? max(8, min(18, 6 + (store.highlighterWidth - 8.0) / 36.0 * 12.0))
                    : max(4, min(16, 3.5 + (store.penWidth - 1.0) / 15.0 * 12.5))
                let widthLabel = isHL
                    ? String(format: "%.0f", Double(store.highlighterWidth))
                    : String(format: "%.1f", Double(store.penWidth))
                let dotColor = Color(uiColor: store.selectedColor.isDark ? .white : store.selectedColor.uiColor)
                    .opacity(isHL ? 0.65 : 1.0)

                HStack(spacing: 6) {
                    ZStack {
                        Circle()
                            .fill(dotColor)
                            .frame(width: dotDiameter, height: dotDiameter)
                    }
                    .frame(width: 18, height: 18)

                    Text(widthLabel)
                        .font(.caption.monospacedDigit().bold())
                        .foregroundColor(.white)
                }
                .padding(.horizontal, compact ? 9 : 11)
                .frame(height: 40)
                .background(Color.white.opacity(0.10), in: Capsule())
                .overlay(Capsule().stroke(Color.white.opacity(0.16), lineWidth: 1))
            }
            .popover(isPresented: $showWidthPicker, arrowEdge: .bottom) {
                strokeWidthPopover
            }
            .accessibilityLabel("笔触粗细")

            dockDivider

            // 5. Unified Chronological Undo / Redo / Clear
            HStack(spacing: 4) {
                Button {
                    store.undo()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(store.canUndo ? .white : .white.opacity(0.28))
                        .frame(width: 40, height: 40)
                        .background(Color.white.opacity(store.canUndo ? 0.10 : 0.04), in: Circle())
                }
                .disabled(!store.canUndo)
                .accessibilityLabel("撤销")

                Button {
                    store.redo()
                } label: {
                    Image(systemName: "arrow.uturn.forward")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(store.canRedo ? .white : .white.opacity(0.28))
                        .frame(width: 40, height: 40)
                        .background(Color.white.opacity(store.canRedo ? 0.10 : 0.04), in: Circle())
                }
                .disabled(!store.canRedo)
                .accessibilityLabel("重做")

                Button {
                    store.clearCurrentPage()
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(Color(hex: "#F0655B"))
                        .frame(width: 40, height: 40)
                        .background(Color(hex: "#F0655B").opacity(0.14), in: Circle())
                }
                .accessibilityLabel("清空本页")
            }
        }
        .padding(.horizontal, compact ? 10 : 12)
        .padding(.vertical, 8)
        .background(studioGlassSurface)
        .fixedSize(horizontal: true, vertical: false)
    }

    private func inkSwatchButton(_ preset: InkColorPreset, dismissColorPopover: Bool) -> some View {
        let isSelected = (store.selectedColor == preset)
        return Button {
            store.selectedColor = preset
            if store.activeTool == .eraser || store.activeTool == .laser {
                withAnimation(.spring(duration: 0.2)) {
                    store.restoreDrawingToolIfNeeded()
                }
            }
            if dismissColorPopover {
                showColorPicker = false
            }
        } label: {
            ZStack {
                Circle()
                    .fill(Color(uiColor: preset.uiColor))
                    .frame(width: 24, height: 24)
                    .overlay(
                        Circle().stroke(
                            preset.isDark ? Color(hex: "#CBD5E1").opacity(0.85) : Color.white.opacity(0.35),
                            lineWidth: preset.isDark ? 1.8 : 1.0
                        )
                    )
                if isSelected {
                    Circle()
                        .stroke(Color(hex: "#17B3A3"), lineWidth: 2.8)
                        .frame(width: 31, height: 31)
                }
            }
            .frame(width: 34, height: 40)
        }
        .accessibilityLabel(preset.name)
    }

    private var compactColorSwatchButton: some View {
        Button {
            showColorPicker.toggle()
        } label: {
            ZStack {
                Circle()
                    .fill(Color(uiColor: store.selectedColor.uiColor))
                    .frame(width: 22, height: 22)
                    .overlay(
                        Circle().stroke(
                            store.selectedColor.isDark ? Color(hex: "#CBD5E1").opacity(0.9) : Color.white.opacity(0.4),
                            lineWidth: store.selectedColor.isDark ? 1.8 : 1.0
                        )
                    )
                Circle()
                    .stroke(Color(hex: "#17B3A3"), lineWidth: 2.4)
                    .frame(width: 30, height: 30)
            }
            .frame(width: 40, height: 40)
            .background(Color.white.opacity(0.08), in: Circle())
        }
        .popover(isPresented: $showColorPicker, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                Text("笔迹颜色")
                    .font(.caption.bold())
                    .foregroundColor(.secondary)
                HStack(spacing: 10) {
                    ForEach(InkColorPreset.presets) { preset in
                        inkSwatchButton(preset, dismissColorPopover: true)
                    }
                }
            }
            .padding(14)
        }
        .accessibilityLabel("切换笔迹颜色")
    }

    // MARK: - Route-Aware Navigation Cluster

    @ViewBuilder
    private var navCluster: some View {
        if store.board.active {
            HStack(spacing: 4) {
                navArrowButton("chevron.left", available: store.board.pageIndex > 0, highlightTeal: false) {
                    store.switchBoardPage(delta: -1)
                }
                Text("\(store.board.pageIndex + 1)/\(store.board.pages.count)")
                    .font(.caption.monospacedDigit().bold())
                    .foregroundColor(.white)
                    .frame(minWidth: 34)
                navArrowButton("chevron.right", available: store.board.pageIndex < store.board.pages.count - 1, highlightTeal: false) {
                    store.switchBoardPage(delta: 1)
                }
            }
        } else {
            switch content {
            case .htmlSlide:
                HStack(spacing: 4) {
                    navArrowButton("arrow.left", available: store.revealRoutes.left, highlightTeal: false) {
                        store.navigateDirection(.left)
                    }
                    navArrowButton("arrow.up", available: store.revealRoutes.up, highlightTeal: store.revealRoutes.up) {
                        store.navigateDirection(.up)
                    }
                    navArrowButton("arrow.down", available: store.revealRoutes.down, highlightTeal: store.revealRoutes.down) {
                        store.navigateDirection(.down)
                    }
                    navArrowButton("arrow.right", available: store.revealRoutes.right, highlightTeal: false) {
                        store.navigateDirection(.right)
                    }
                }
            case .pdfExam:
                HStack(spacing: 4) {
                    navArrowButton("chevron.left", available: store.pdfPageIndex > 0, highlightTeal: false) {
                        store.navigateDirection(.left)
                    }
                    Text("\(store.pdfPageIndex + 1)/\(store.pdfPageCount)")
                        .font(.caption.monospacedDigit().bold())
                        .foregroundColor(.white)
                        .frame(minWidth: 38)
                    navArrowButton("chevron.right", available: store.pdfPageIndex < store.pdfPageCount - 1, highlightTeal: false) {
                        store.navigateDirection(.right)
                    }
                }
            }
        }
    }

    private func navArrowButton(_ system: String, available: Bool, highlightTeal: Bool, action: @escaping () -> Void) -> some View {
        let isVerticalActive = available && highlightTeal
        return Button(action: action) {
            Image(systemName: system)
                .font(.system(size: 15, weight: .bold))
                .foregroundColor(
                    isVerticalActive
                        ? Color(hex: "#5EEAD4")
                        : (available ? .white : .white.opacity(0.28))
                )
                .frame(width: 40, height: 40)
                .background(
                    isVerticalActive
                        ? Color(hex: "#17B3A3").opacity(0.28)
                        : Color.white.opacity(available ? 0.16 : 0.04),
                    in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .stroke(
                            isVerticalActive
                                ? Color(hex: "#17B3A3")
                                : (available ? Color.white.opacity(0.28) : Color.clear),
                            lineWidth: isVerticalActive ? 1.5 : 1.0
                        )
                )
                .shadow(
                    color: isVerticalActive ? Color(hex: "#17B3A3").opacity(0.35) : .clear,
                    radius: 5,
                    y: 1
                )
        }
    }

    private func toolSegmentButton(
        system: String,
        label: String,
        tool: ActiveTool,
        accent: Color,
        compact: Bool,
        namespace: Namespace.ID
    ) -> some View {
        let isActive = (store.activeTool == tool)
        return Button {
            withAnimation(.spring(response: 0.24, dampingFraction: 0.8)) {
                store.selectTool(tool)
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: system)
                    .font(.system(size: 15, weight: .semibold))
                if isActive && !compact {
                    Text(label)
                        .font(.caption.bold())
                        .transition(.opacity)
                }
            }
            .padding(.horizontal, (isActive && !compact) ? 12 : 10)
            .frame(minWidth: 40, minHeight: 40)
            .foregroundColor(isActive && accent == Color(hex: "#F2B53C") ? Color(hex: "#151B3C") : .white)
            .background {
                if isActive {
                    Capsule()
                        .fill(accent)
                        .matchedGeometryEffect(id: "activeToolPill", in: namespace)
                } else {
                    Capsule().fill(Color.white.opacity(0.08))
                }
            }
        }
        .accessibilityLabel(label)
    }

    // MARK: - Popovers (Stroke Width & DiagramKit with 44×28pt Canvas Previews)

    private var strokeWidthPopoverTitle: String {
        switch store.effectiveDrawingToolForWidth {
        case .highlighter:
            return "荧光笔粗细"
        case .diagram:
            return "作图线条粗细"
        default:
            return "钢笔粗细"
        }
    }

    private var strokeWidthPopover: some View {
        let isHL = store.isHighlighterWidthActive
        let currentWidth = store.activeStrokeWidth
        let range: ClosedRange<CGFloat> = isHL ? 8.0...44.0 : 1.0...16.0
        let step: CGFloat = isHL ? 1.0 : 0.2
        let readout = isHL
            ? String(format: "%.0f pt", Double(currentWidth))
            : String(format: "%.1f pt", Double(currentWidth))
        let presets: [(width: CGFloat, label: String, num: String)] = isHL
            ? [
                (14.0, "细", "14"),
                (24.0, "标准", "24"),
                (32.0, "粗", "32"),
                (42.0, "特粗", "42"),
            ]
            : [
                (1.6, "极细", "1.6"),
                (2.6, "细", "2.6"),
                (3.6, "标准", "3.6"),
                (6.2, "粗", "6.2"),
                (10.0, "特粗", "10"),
            ]
        let isWhiteInk = (store.selectedColor.hex == "#FFFFFF")
        let previewStrokeColor = Color(uiColor: store.selectedColor.uiColor)
            .opacity(isHL ? 0.42 : 1.0)
        let previewLineWidth: CGFloat = isHL
            ? max(6, min(28, currentWidth * 0.62))
            : max(1.5, min(18, currentWidth * 1.15))

        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text(strokeWidthPopoverTitle)
                    .font(.subheadline.bold())
                Spacer()
                Text(readout)
                    .font(.subheadline.monospacedDigit().bold())
                    .foregroundColor(Color(hex: "#17B3A3"))
            }

            // Live curved stroke preview
            Canvas { ctx, size in
                let padX: CGFloat = 18
                let midY = size.height * 0.5
                let amp = min(14, size.height * 0.28)
                var wave = Path()
                let steps = 48
                for i in 0...steps {
                    let t = CGFloat(i) / CGFloat(steps)
                    let x = padX + (size.width - padX * 2) * t
                    let y = midY - sin(t * .pi * 2.0) * amp
                    if i == 0 {
                        wave.move(to: CGPoint(x: x, y: y))
                    } else {
                        wave.addLine(to: CGPoint(x: x, y: y))
                    }
                }
                ctx.stroke(
                    wave,
                    with: .color(previewStrokeColor),
                    style: StrokeStyle(lineWidth: previewLineWidth, lineCap: .round, lineJoin: .round)
                )
            }
            .frame(height: 54)
            .background(
                (isWhiteInk ? Color(hex: "#151B3C") : Color(hex: "#F1F5F9")),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color.primary.opacity(0.12), lineWidth: 1)
            )

            // Continuous fine-tuning slider
            HStack(spacing: 10) {
                Circle()
                    .fill(Color.secondary.opacity(0.65))
                    .frame(width: 5, height: 5)
                Slider(
                    value: Binding(
                        get: { store.activeStrokeWidth },
                        set: { store.setActiveStrokeWidth($0) }
                    ),
                    in: range,
                    step: step
                )
                .tint(Color(hex: "#17B3A3"))
                Circle()
                    .fill(Color.secondary.opacity(0.65))
                    .frame(width: 14, height: 14)
            }

            // Quick preset buttons (keep popover open so presenter can fine-tune with slider)
            HStack(spacing: 6) {
                ForEach(presets, id: \.width) { item in
                    let selected = abs(currentWidth - item.width) < (isHL ? 0.6 : 0.15)
                    Button {
                        store.setActiveStrokeWidth(item.width)
                    } label: {
                        VStack(spacing: 3) {
                            Text(item.label)
                                .font(.caption2.bold())
                                .lineLimit(1)
                            Text(item.num)
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .opacity(0.8)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(
                            selected ? Color(hex: "#17B3A3").opacity(0.24) : Color.secondary.opacity(0.12),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(selected ? Color(hex: "#17B3A3") : Color.clear, lineWidth: 1.8)
                        )
                    }
                    .foregroundColor(.primary)
                }
            }
        }
        .padding(16)
        .frame(width: 288)
    }

    private var diagramKitPopover: some View {
        let mathKinds = DiagramKind.allCases.filter { $0.category == "数学坐标系" }
        let geoKinds = DiagramKind.allCases.filter { $0.category == "几何与辅助线" }
        let tableKinds = DiagramKind.allCases.filter { $0.category == "表格与数据结构" }

        return VStack(alignment: .leading, spacing: 12) {
            // Header Row: Title + Compact "放完回钢笔" Pill Toggle
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("课堂矢量作图套件")
                        .font(.headline)
                    Text("Apple Pencil 拖动缩放或单点放置（4K 矢量同步）")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)

                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    store.returnToPenAfterDiagram.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: store.returnToPenAfterDiagram ? "checkmark.circle.fill" : "pencil.tip")
                            .font(.system(size: 11, weight: .bold))
                        Text("放完回钢笔")
                            .font(.caption2.bold())
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .background(
                        store.returnToPenAfterDiagram ? Color(hex: "#17B3A3") : Color.secondary.opacity(0.14),
                        in: Capsule()
                    )
                    .foregroundColor(store.returnToPenAfterDiagram ? .white : .primary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("放完回钢笔")
            }

            // Row 1 (3): 数学坐标系
            diagramBentoRow(title: "数学坐标系", kinds: mathKinds, columnsCount: 3, compactTiles: false)

            // Row 2 (5): 几何与辅助线
            diagramBentoRow(title: "几何与辅助线", kinds: geoKinds, columnsCount: 5, compactTiles: true)

            // Row 3 (5): 表格与数据结构
            diagramBentoRow(title: "表格与数据结构", kinds: tableKinds, columnsCount: 5, compactTiles: true)
        }
        .padding(16)
        .frame(width: 412)
    }

    private func diagramBentoRow(
        title: String,
        kinds: [DiagramKind],
        columnsCount: Int,
        compactTiles: Bool
    ) -> some View {
        let cols = Array(repeating: GridItem(.flexible(), spacing: compactTiles ? 7 : 8), count: columnsCount)
        return VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption.bold())
                .foregroundColor(.secondary)
            LazyVGrid(columns: cols, spacing: compactTiles ? 7 : 8) {
                ForEach(kinds) { kind in
                    let selected = (store.activeTool == .diagram(kind))
                    Button {
                        withAnimation(.spring(duration: 0.2)) {
                            store.selectTool(.diagram(kind))
                        }
                        showDiagramPicker = false
                    } label: {
                        VStack(spacing: 5) {
                            DiagramVectorRenderer.previewView(
                                for: kind,
                                color: selected ? .white : Color(hex: "#17B3A3")
                            )
                            Text(compactTiles ? kind.shortLabel : kind.label)
                                .font(.caption2.bold())
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, compactTiles ? 8 : 9)
                        .padding(.horizontal, 4)
                        .background(
                            selected ? Color(hex: "#6366F1") : Color.secondary.opacity(0.12),
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                        )
                        .foregroundColor(selected ? .white : .primary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(kind.label)
                }
            }
        }
    }

    // MARK: - Clear-Page 3-Second Undo Toast & Collapsed Floating Button

    private var clearUndoToast: some View {
        HStack(spacing: 12) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundColor(Color(hex: "#17B3A3"))
            Text("已清空本页")
                .font(.subheadline.bold())
                .foregroundColor(.white)
            Button("撤销") {
                store.undo()
            }
            .font(.subheadline.bold())
            .foregroundColor(Color(hex: "#151B3C"))
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(Color(hex: "#F2B53C"), in: Capsule())
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(Color(hex: "#151B3C").opacity(0.94), in: Capsule())
        .overlay(Capsule().stroke(Color(hex: "#F2B53C").opacity(0.45), lineWidth: 1))
        .shadow(color: .black.opacity(0.4), radius: 14, y: 6)
    }

    private var collapsedHudButton: some View {
        VStack {
            HStack {
                Spacer()
                Button {
                    withAnimation(.spring(duration: 0.22)) { hudCollapsed = false }
                } label: {
                    HStack(spacing: 8) {
                        if store.board.active {
                            Text("白板 \(store.board.pageIndex + 1)/\(store.board.pages.count)")
                                .font(.caption2.monospacedDigit().bold())
                                .foregroundColor(Color(hex: "#F2B53C"))
                                .padding(.leading, 4)
                        }
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundColor(Color(hex: "#17B3A3"))
                            .frame(width: 34, height: 34)
                            .background(Color.white.opacity(0.10), in: Circle())
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 5)
                    .background(studioGlassSurface)
                }
                .padding(.top, 12)
                .padding(.trailing, 16)
                .accessibilityLabel("展开工具栏")
            }
            Spacer()
        }
    }

    // MARK: - Styling & Computed Helpers

    private var studioGlassSurface: some View {
        Capsule()
            .fill(.ultraThinMaterial)
            .overlay(
                Capsule()
                    .fill(Color(hex: "#151B3C").opacity(0.76))
            )
            .overlay(
                Capsule()
                    .stroke(
                        LinearGradient(
                            colors: [Color.white.opacity(0.26), Color.white.opacity(0.08)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 1
                    )
            )
            .shadow(color: .black.opacity(0.40), radius: 18, y: 8)
    }

    private var dockDivider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.16))
            .frame(width: 1, height: 24)
            .padding(.horizontal, 2)
    }

    private func islandToggleButton(
        system: String,
        label: String,
        active: Bool,
        activeColor: Color,
        activeForeground: Color = .white,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: system)
                    .font(.system(size: 14, weight: .semibold))
                Text(label)
                    .font(.caption.bold())
            }
            .padding(.horizontal, 12)
            .frame(height: 40)
            .background(active ? activeColor : Color.white.opacity(0.08), in: Capsule())
            .foregroundColor(active ? activeForeground : .white)
        }
    }

    private var shouldHideStagePencilLayer: Bool {
        if store.board.active { return false }
        if case .pdfExam = content { return true }
        return false
    }

    private var hasAnswerPDF: Bool {
        if case .pdfExam(_, _, let ansURL) = content, ansURL != nil { return true }
        return false
    }

    private var isStageLinked: Bool {
        store.hasExternalDisplay || (store.isSyncConnected && store.syncClients.stage > 0)
    }

    private var statusText: String {
        if store.hasExternalDisplay { return "外接4K屏" }
        if store.isSyncConnected {
            return store.syncClients.stage > 0 ? "Mac大屏已连" : "已连Mac · 待开大屏"
        }
        return "单机演示"
    }

    private var isDiagramSelected: Bool {
        if case .diagram = store.activeTool { return true }
        return false
    }

    private var currentDiagramIcon: String {
        if case .diagram(let k) = store.activeTool { return k.systemImage }
        return "chart.xyaxis.line"
    }

    private var currentDiagramShortLabel: String? {
        if case .diagram(let k) = store.activeTool { return k.shortLabel }
        return nil
    }

    private var currentDiagramAccessibilityLabel: String {
        if case .diagram(let k) = store.activeTool { return k.label }
        return "作图"
    }

    private func triggerPDFExport(includeAllPDFPages: Bool) {
        Task { @MainActor in
            if let pdfURL = await store.exportFullDeckPDF(includeAllPDFPages: includeAllPDFPages) {
                exportSharePayload = ExportSharePayload(items: [pdfURL])
            }
        }
    }

    private func fit16by9(in container: CGSize) -> CGSize {
        let aspect = SlidePadConstants.logicalWidth / SlidePadConstants.logicalHeight
        var w = container.width
        var h = w / aspect
        if h > container.height {
            h = container.height
            w = h * aspect
        }
        return CGSize(width: max(1, w), height: max(1, h))
    }
}

private struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let vc = UIActivityViewController(activityItems: items, applicationActivities: nil)
        if let pop = vc.popoverPresentationController, let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
           let rootView = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController?.view {
            pop.sourceView = rootView
            pop.sourceRect = CGRect(x: rootView.bounds.midX, y: rootView.bounds.midY, width: 1, height: 1)
            pop.permittedArrowDirections = []
        }
        return vc
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
