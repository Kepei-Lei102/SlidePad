import SwiftUI

/// Dedicated clean 4K External Display (HDMI / AirPlay) Stage View.
/// Zero toolbars, zero status chrome, zero teacher answer peek — 100% pure audience output!
struct ExternalStageView: View {
    @ObservedObject var store: PresentationStore

    var body: some View {
        ZStack {
            Color(hex: "#0B0F24").ignoresSafeArea()

            if let content = store.activeContent {
                GeometryReader { geo in
                    let stageSize = fit16by9(in: geo.size)
                    ZStack {
                        // Scaled Stage Base Stack (1:1 mirror of iPad 2-finger pinch-zoom & pan!)
                        ZStack {
                            // Layer 0: Permanently mounted SlideWebView or PDFExamView (never destroyed by Scratchpad!)
                            switch content {
                            case .htmlSlide(let url, _, _, _):
                                SlideWebView(url: url, isStage: true, store: store)
                            case .pdfExam(let url, _, _):
                                PDFExamView(url: url, isStage: true, store: store)
                            }

                            // Layer 1: Scratchpad Board overlay
                            ScratchpadBackgroundView(bg: store.board.bg)
                                .opacity(store.board.active ? 1 : 0)
                                .allowsHitTesting(false)
                        }
                        .frame(width: stageSize.width, height: stageSize.height)
                        .scaleEffect(store.effectiveStageViewportScale, anchor: .center)
                        .offset(
                            x: store.effectiveStageViewportOffsetX * stageSize.width,
                            y: store.effectiveStageViewportOffsetY * stageSize.height
                        )
                        .frame(width: stageSize.width, height: stageSize.height)
                        .clipped()

                        // Layer 1.5: Published AI Injected Cards ONLY (BELOW diagrams & ink so annotations circle/underline cards!)
                        InjectedCardOverlayView(store: store, isExternalStage: true)
                            .frame(width: stageSize.width, height: stageSize.height)
                            .clipped()

                        // Layer 2: Crisp 4K Vector Diagrams + 280ms Comet Laser (unscaled identity host, transformed natively!)
                        DiagramOverlayView(store: store, isStage: true)
                            .frame(width: stageSize.width, height: stageSize.height)
                            .clipped()

                        // Layer 3: Pixel-Locked Canonical 1280×720 PencilKit Renderer at 100% Identity Transform!
                        if shouldShowStagePencilLayer(for: content) {
                            ExternalPencilRenderView(
                                drawing: store.currentDrawing,
                                revision: store.drawingRevision &+ store.externalDrawingVersion,
                                pageKey: store.currentPageKey,
                                viewportScale: store.effectiveStageViewportScale,
                                viewportOffsetX: store.effectiveStageViewportOffsetX,
                                viewportOffsetY: store.effectiveStageViewportOffsetY
                            )
                            .frame(width: stageSize.width, height: stageSize.height)
                            .clipped()
                        }

                        // Layer 4: 100% Opaque Answer Curtain (unscaled on top, students NEVER see through!)
                        if store.curtainEnabled {
                            AnswerCurtainView(store: store, isStage: true)
                        }
                    }
                    .frame(width: stageSize.width, height: stageSize.height)
                    .clipped()
                    .position(x: geo.size.width / 2, y: geo.size.height / 2)
                }
                .ignoresSafeArea()

                // Layer 5: 100% Opaque Synced Blank Screen (Blackout / Whiteout)
                if store.blankMode != .none {
                    (store.blankMode == .white ? Color(hex: "#FBFCFE") : Color(hex: "#070A16"))
                        .ignoresSafeArea()
                        .transition(.opacity)
                }

                // Layer 6: Classroom Countdown Timer Pill (visible even during Blank Screen for timed discussions!)
                if store.classroomTimer.active {
                    VStack {
                        HStack {
                            Spacer()
                            ClassroomTimerPillView(
                                timer: store.classroomTimer,
                                isStage: true,
                                onTogglePause: nil,
                                onClear: nil
                            )
                        }
                        .padding(.top, 24)
                        .padding(.trailing, 28)
                        Spacer()
                    }
                    .transition(.scale(scale: 0.92).combined(with: .opacity))
                }
            } else {
                keynoteStandbyView
            }
        }
        .animation(.easeInOut(duration: 0.18), value: store.blankMode)
    }

    private func shouldShowStagePencilLayer(for content: PresentationContent) -> Bool {
        if store.board.active { return true }
        if case .htmlSlide = content { return true }
        return false
    }

    /// Keynote-grade midnight navy blueprint standby screen when connected to HDMI/AirPlay before opening a deck.
    private var keynoteStandbyView: some View {
        ZStack {
            RadialGradient(
                colors: [Color(hex: "#212D63"), Color(hex: "#151B3C"), Color(hex: "#0A0E22")],
                center: .topLeading,
                startRadius: 40,
                endRadius: 1200
            )
            .ignoresSafeArea()

            // Subtle blueprint micro-dot matrix
            Canvas { ctx, size in
                let step: CGFloat = 34
                var y: CGFloat = step / 2
                while y < size.height {
                    var x: CGFloat = step / 2
                    while x < size.width {
                        ctx.fill(
                            Path(ellipseIn: CGRect(x: x - 1, y: y - 1, width: 2, height: 2)),
                            with: .color(.white.opacity(0.08))
                        )
                        x += step
                    }
                    y += step
                }
            }
            .ignoresSafeArea()

            VStack(spacing: 26) {
                // Luminous 16:9 Stage Emblem
                ZStack {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .fill(Color.white.opacity(0.08))
                        .frame(width: 152, height: 92)
                        .overlay(
                            RoundedRectangle(cornerRadius: 22, style: .continuous)
                                .stroke(
                                    LinearGradient(
                                        colors: [Color.white.opacity(0.45), Color(hex: "#17B3A3").opacity(0.35)],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    ),
                                    lineWidth: 1.5
                                )
                        )
                        .shadow(color: Color.black.opacity(0.38), radius: 22, y: 12)

                    HStack(spacing: 10) {
                        Image(systemName: "rectangle.on.rectangle.angled")
                            .font(.system(size: 32, weight: .semibold))
                            .foregroundStyle(Color(hex: "#17B3A3"))
                        Circle()
                            .fill(Color(hex: "#F2B53C"))
                            .frame(width: 12, height: 12)
                            .shadow(color: Color(hex: "#F2B53C").opacity(0.8), radius: 8)
                    }
                }

                VStack(spacing: 10) {
                    Text("SlidePad 4K 教学投屏已就绪")
                        .font(.system(size: 36, weight: .bold, design: .rounded))
                        .foregroundColor(.white)

                    Text("请在 iPad 控制台选择 HTML 课件或 PDF 文档开始授课")
                        .font(.title3)
                        .foregroundColor(.white.opacity(0.66))
                }

                HStack(spacing: 10) {
                    Circle()
                        .fill(Color(hex: "#17B3A3"))
                        .frame(width: 9, height: 9)
                        .shadow(color: Color(hex: "#17B3A3"), radius: 6)
                    Text("16:9 矢量无损输出 · 私密答案抽屉已隔离")
                        .font(.subheadline.weight(.medium))
                        .foregroundColor(Color(hex: "#A7F3D0"))
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                .background(Color.white.opacity(0.07), in: Capsule())
                .overlay(Capsule().stroke(Color(hex: "#17B3A3").opacity(0.35), lineWidth: 1))
            }
            .padding(44)
            .background(Color(hex: "#151B3C").opacity(0.55), in: RoundedRectangle(cornerRadius: 32, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 32, style: .continuous)
                    .stroke(Color.white.opacity(0.14), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.45), radius: 36, y: 18)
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

/// Shared Classroom Countdown Timer Pill rendered on both External 4K HDMI Stage (`isStage: true`)
/// and iPad PresenterView (`isStage: false`, with 1-tap pause/resume & clear controls).
struct ClassroomTimerPillView: View {
    let timer: ClassroomTimerModel
    let isStage: Bool
    let onTogglePause: (() -> Void)?
    let onClear: (() -> Void)?

    var body: some View {
        TimelineView(.periodic(from: .now, by: timer.running ? 0.25 : 60.0)) { context in
            let now = context.date
            let remaining = timer.currentRemaining(at: now)
            let progress = timer.progress(at: now)
            let isExpired = timer.active && remaining <= 0.05
            let isWarning = !isExpired && remaining <= 30.0
            let accentColor: Color = isExpired
                ? Color(hex: "#F0655B")
                : (isWarning ? Color(hex: "#F2B53C") : Color(hex: "#17B3A3"))
            let timeText = timer.formattedTime(at: now)
            let pulseOpacity: Double = isExpired
                ? (0.68 + 0.32 * sin(now.timeIntervalSinceReferenceDate * 5.0))
                : 1.0

            HStack(spacing: isStage ? 10 : 7) {
                Image(systemName: !timer.running ? "pause.circle.fill" : (isExpired ? "alarm.fill" : "timer"))
                    .font(.system(size: isStage ? 18 : 13, weight: .bold))
                    .foregroundColor(accentColor)

                if !timer.label.isEmpty {
                    Text(timer.label)
                        .font(isStage ? .subheadline.bold() : .caption2.bold())
                        .foregroundColor(.white.opacity(0.84))
                        .lineLimit(1)
                }

                Text(timeText)
                    .font(.system(size: isStage ? 28 : 16, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundColor(isExpired ? Color(hex: "#FCA5A5") : (isWarning ? Color(hex: "#FDE68A") : .white))

                if !isStage {
                    if let onTogglePause {
                        Button(action: onTogglePause) {
                            Image(systemName: timer.running ? "pause.fill" : "play.fill")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundColor(.white)
                                .frame(width: 24, height: 24)
                                .background(Color.white.opacity(0.14), in: Circle())
                        }
                        .accessibilityLabel(timer.running ? "暂停倒计时" : "继续倒计时")
                    }
                    if let onClear {
                        Button(action: onClear) {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundColor(.white.opacity(0.82))
                                .frame(width: 24, height: 24)
                                .background(Color.white.opacity(0.10), in: Circle())
                        }
                        .accessibilityLabel("清除倒计时")
                    }
                }
            }
            .padding(.horizontal, isStage ? 18 : 12)
            .padding(.top, isStage ? 11 : 7)
            .padding(.bottom, isStage ? 15 : 11)
            .frame(minWidth: isStage ? 168 : 124)
            .overlay(alignment: .bottom) {
                GeometryReader { barGeo in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.white.opacity(0.14))
                        Capsule()
                            .fill(accentColor)
                            .frame(width: max(0, barGeo.size.width * CGFloat(progress)))
                    }
                }
                .frame(height: isStage ? 4 : 3)
                .padding(.horizontal, isStage ? 16 : 12)
                .padding(.bottom, isStage ? 6 : 5)
            }
            .background {
                RoundedRectangle(cornerRadius: isStage ? 18 : 14, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay(
                        RoundedRectangle(cornerRadius: isStage ? 18 : 14, style: .continuous)
                            .fill(Color(hex: "#151B3C").opacity(0.78))
                    )
            }
            .overlay(
                RoundedRectangle(cornerRadius: isStage ? 18 : 14, style: .continuous)
                    .stroke(accentColor.opacity(isExpired ? 0.85 : 0.45), lineWidth: isExpired ? 1.6 : 1.1)
            )
            .shadow(color: .black.opacity(0.42), radius: isStage ? 20 : 12, y: isStage ? 8 : 5)
            .opacity(pulseOpacity)
            .environment(\.colorScheme, .dark)
        }
    }
}
