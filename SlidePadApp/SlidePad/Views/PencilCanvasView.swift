import PencilKit
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass
import WebKit

/// Finger-only (`.direct`) viewport zoom & pan gestures attached at window level:
/// - 2-finger Pinch-to-Zoom (`1.0x ... 4.0x`), 2-finger simultaneous Pan, and 2-finger Double-Tap Reset (`100%`)
/// - 1-finger Pan when zoomed in (`viewportScale > 1.02`) so dragging left/right/up/down smoothly explores the
///   zoomed slide without triggering Reveal.js slide flips, while 1-finger taps still click buttons,
///   1-finger swipes at `1.0x` still flip slides natively, and Apple Pencil always draws uninterrupted!
/// - Automatically yields on Exam PDFs (native `PDFView` zoom/pan), HUD toolbars, Answer Curtain, popovers & drawers.
@MainActor
final class StagePinchZoomRecognizer: NSObject, UIGestureRecognizerDelegate {
    private let store: PresentationStore
    weak var anchorView: UIView?
    private weak var attachedWindow: UIWindow?
    private var pinchRecognizer: UIPinchGestureRecognizer?
    private var panRecognizer: UIPanGestureRecognizer?
    private var singleFingerPanRecognizer: UIPanGestureRecognizer?
    private var doubleTapRecognizer: UITapGestureRecognizer?

    private var isPinchActive = false
    private var isPanActive = false
    private var isSingleFingerPanActive = false
    private var hadTwoTouchesInPinch = true
    private var activeScale: CGFloat = 1.0
    private var activeOffsetX: CGFloat = 0.0
    private var activeOffsetY: CGFloat = 0.0
    private var lastPinchFocal: CGPoint = .zero

    init(store: PresentationStore) {
        self.store = store
    }

    func attach(to window: UIWindow?, anchorView: UIView?) {
        self.anchorView = anchorView
        if attachedWindow === window { return }
        detach()
        guard let window else { return }

        let directOnly = [NSNumber(value: UITouch.TouchType.direct.rawValue)]

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        pinch.allowedTouchTypes = directOnly
        pinch.cancelsTouchesInView = true
        pinch.delaysTouchesBegan = false
        pinch.delaysTouchesEnded = false
        pinch.delegate = self
        window.addGestureRecognizer(pinch)
        pinchRecognizer = pinch

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleTwoFingerPan(_:)))
        pan.minimumNumberOfTouches = 2
        pan.maximumNumberOfTouches = 2
        pan.allowedTouchTypes = directOnly
        pan.cancelsTouchesInView = true
        pan.delaysTouchesBegan = false
        pan.delaysTouchesEnded = false
        pan.delegate = self
        window.addGestureRecognizer(pan)
        panRecognizer = pan

        let singlePan = UIPanGestureRecognizer(target: self, action: #selector(handleSingleFingerPan(_:)))
        singlePan.minimumNumberOfTouches = 1
        singlePan.maximumNumberOfTouches = 1
        singlePan.allowedTouchTypes = directOnly
        singlePan.cancelsTouchesInView = true
        singlePan.delaysTouchesBegan = false
        singlePan.delaysTouchesEnded = false
        singlePan.delegate = self
        window.addGestureRecognizer(singlePan)
        singleFingerPanRecognizer = singlePan

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleTwoFingerDoubleTap(_:)))
        doubleTap.numberOfTouchesRequired = 2
        doubleTap.numberOfTapsRequired = 2
        doubleTap.allowedTouchTypes = directOnly
        doubleTap.cancelsTouchesInView = false
        doubleTap.delaysTouchesBegan = false
        doubleTap.delaysTouchesEnded = false
        doubleTap.delegate = self
        window.addGestureRecognizer(doubleTap)
        doubleTapRecognizer = doubleTap

        attachedWindow = window
    }

    func detach() {
        if let win = attachedWindow {
            if let pinchRecognizer { win.removeGestureRecognizer(pinchRecognizer) }
            if let panRecognizer { win.removeGestureRecognizer(panRecognizer) }
            if let singleFingerPanRecognizer { win.removeGestureRecognizer(singleFingerPanRecognizer) }
            if let doubleTapRecognizer { win.removeGestureRecognizer(doubleTapRecognizer) }
        }
        pinchRecognizer = nil
        panRecognizer = nil
        singleFingerPanRecognizer = nil
        doubleTapRecognizer = nil
        attachedWindow = nil
        isPinchActive = false
        isPanActive = false
        isSingleFingerPanActive = false
    }

    // MARK: - Hit-Test & Region Guards

    private func isLocationInCurtainRegion(_ loc: CGPoint, in anchor: UIView) -> Bool {
        guard store.curtainEnabled else { return false }
        let curtainTopY = max(24, anchor.bounds.height * store.curtainFraction)
        return loc.y >= curtainTopY - 24
    }

    /// Returns `true` only when the touch hit the actual interactive stage surface (`WKWebView`,
    /// `ScalingPKCanvasView`, or `PencilDiagramInteractionView`) rather than a SwiftUI HUD island,
    /// zoom pill, curtain handle, popover, menu, error card, or Answer Peek drawer.
    private func isTouchOnInteractiveStageSurface(_ view: UIView?) -> Bool {
        var current = view
        while let v = current {
            if v is UIControl { return false }
            let typeName = String(describing: type(of: v))
            if typeName.contains("ContextMenu") || typeName.contains("Popover") {
                return false
            }
            if v is WKWebView || v === store.pencilGate.canvasView || v === store.pencilGate.overlayView {
                return true
            }
            current = v.superview
        }
        return false
    }

    private func cancelSingleFingerPanIfActive() {
        isSingleFingerPanActive = false
        guard let singlePan = singleFingerPanRecognizer else { return }
        if singlePan.state == .began || singlePan.state == .changed {
            singlePan.isEnabled = false
            singlePan.isEnabled = true
        }
    }

    // MARK: - UIGestureRecognizerDelegate

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard touch.type == .direct else { return false }
        guard store.isViewportZoomSupported else { return false }
        guard let anchor = anchorView, anchor.bounds.width > 10, anchor.bounds.height > 10 else { return false }
        if let presented = anchor.window?.rootViewController?.presentedViewController, !presented.isBeingDismissed {
            return false
        }
        let loc = touch.location(in: anchor)
        guard anchor.bounds.contains(loc) else { return false }

        if gestureRecognizer === singleFingerPanRecognizer {
            guard store.isViewportZoomed else { return false }
            guard store.penOnly else { return false }
            guard !store.pencilGate.isPencilActive else { return false }
            guard !isPinchActive && !isPanActive else { return false }
            guard !isLocationInCurtainRegion(loc, in: anchor) else { return false }
            return isTouchOnInteractiveStageSurface(touch.view)
        }
        return true
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard store.isViewportZoomSupported else { return false }
        guard let anchor = anchorView, anchor.bounds.width > 10, anchor.bounds.height > 10 else { return false }
        if gestureRecognizer === singleFingerPanRecognizer {
            guard store.isViewportZoomed,
                  store.penOnly,
                  !store.pencilGate.isPencilActive,
                  !isPinchActive,
                  !isPanActive else { return false }
            let loc = gestureRecognizer.location(in: anchor)
            guard anchor.bounds.contains(loc), !isLocationInCurtainRegion(loc, in: anchor) else { return false }
            return true
        }
        if gestureRecognizer === panRecognizer {
            // Only engage 2-finger pan when zoomed in (or mid-pinch), preserving Scratchpad 2-finger page swipe at 1.0x!
            return store.isViewportZoomed || isPinchActive
        }
        if gestureRecognizer === doubleTapRecognizer {
            return store.isViewportZoomed
        }
        return true
    }

    private func belongsToWebViewOrScrollView(_ gr: UIGestureRecognizer) -> Bool {
        var v = gr.view
        while let current = v {
            if current is WKWebView || current is UIScrollView {
                return true
            }
            let typeName = String(describing: type(of: current))
            if typeName.contains("WK") {
                return true
            }
            v = current.superview
        }
        return false
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        if (gestureRecognizer === pinchRecognizer && otherGestureRecognizer === panRecognizer) ||
           (gestureRecognizer === panRecognizer && otherGestureRecognizer === pinchRecognizer) {
            return true
        }
        // Let 2-finger pinch/pan wake up if a 2nd finger lands mid-1-finger-pan;
        // handlePinch/handleTwoFingerPan immediately preempts & cancels the 1-finger pan.
        if (gestureRecognizer === singleFingerPanRecognizer &&
            (otherGestureRecognizer === pinchRecognizer || otherGestureRecognizer === panRecognizer)) ||
           ((gestureRecognizer === pinchRecognizer || gestureRecognizer === panRecognizer) &&
            otherGestureRecognizer === singleFingerPanRecognizer) {
            return true
        }
        // Ensure WebKit / UIScrollView gesture recognizers can NEVER prevent our pinch or pan from recognizing!
        // Because cancelsTouchesInView = true, WebKit touches are cancelled the instant pinch/pan begins.
        if (gestureRecognizer === pinchRecognizer ||
            gestureRecognizer === panRecognizer ||
            gestureRecognizer === singleFingerPanRecognizer),
           belongsToWebViewOrScrollView(otherGestureRecognizer) {
            return true
        }
        if gestureRecognizer === doubleTapRecognizer || otherGestureRecognizer is UIHoverGestureRecognizer {
            return true
        }
        return false
    }

    // MARK: - Gesture Handlers

    @objc private func handlePinch(_ gr: UIPinchGestureRecognizer) {
        guard let anchor = anchorView,
              anchor.bounds.width > 10,
              anchor.bounds.height > 10,
              store.isViewportZoomSupported else { return }

        let w = anchor.bounds.width
        let h = anchor.bounds.height

        switch gr.state {
        case .began:
            store.dismissRadialPalette()
            if !isPanActive && !isSingleFingerPanActive {
                activeScale = store.viewportScale
                activeOffsetX = store.viewportOffsetX
                activeOffsetY = store.viewportOffsetY
            }
            isPinchActive = true
            store.setWebZoomLocked(true)
            cancelSingleFingerPanIfActive()
            hadTwoTouchesInPinch = (gr.numberOfTouches >= 2)
            lastPinchFocal = gr.location(in: anchor)
            gr.scale = 1.0

        case .changed:
            // Guard against single-finger focal jump when one finger lifts before the other!
            guard gr.numberOfTouches >= 2 else {
                hadTwoTouchesInPinch = false
                gr.scale = 1.0
                return
            }
            let curFocal = gr.location(in: anchor)
            if !hadTwoTouchesInPinch {
                hadTwoTouchesInPinch = true
                lastPinchFocal = curFocal
                gr.scale = 1.0
                return
            }

            let scaleFactor = gr.scale
            gr.scale = 1.0

            let prevScale = max(1.0, activeScale)
            let nextScale = max(1.0, min(4.0, prevScale * scaleFactor))
            let ratio = nextScale / prevScale

            // Zoom smoothly around the 2-finger focal point (and track simultaneous focal translation)
            let nx0 = (lastPinchFocal.x - w * 0.5) / w
            let ny0 = (lastPinchFocal.y - h * 0.5) / h
            let nx1 = (curFocal.x - w * 0.5) / w
            let ny1 = (curFocal.y - h * 0.5) / h

            let rawOx = nx1 - (nx0 - activeOffsetX) * ratio
            let rawOy = ny1 - (ny0 - activeOffsetY) * ratio
            let clamped = PresentationStore.clampedViewport(
                scale: nextScale,
                offsetX: rawOx,
                offsetY: rawOy,
                snapThreshold: false
            )

            activeScale = clamped.scale
            activeOffsetX = clamped.offsetX
            activeOffsetY = clamped.offsetY
            lastPinchFocal = curFocal

            store.updateViewport(
                scale: clamped.scale,
                offsetX: clamped.offsetX,
                offsetY: clamped.offsetY,
                forceSend: false,
                snapThreshold: false
            )

        case .ended, .cancelled, .failed:
            isPinchActive = false
            hadTwoTouchesInPinch = true
            if !isPanActive && !isSingleFingerPanActive {
                finalizeGestureViewport()
            }

        default:
            break
        }
    }

    @objc private func handleTwoFingerPan(_ gr: UIPanGestureRecognizer) {
        guard let anchor = anchorView,
              anchor.bounds.width > 10,
              anchor.bounds.height > 10,
              store.isViewportZoomSupported else { return }

        let w = anchor.bounds.width
        let h = anchor.bounds.height

        switch gr.state {
        case .began:
            if !isPinchActive && !isSingleFingerPanActive {
                activeScale = store.viewportScale
                activeOffsetX = store.viewportOffsetX
                activeOffsetY = store.viewportOffsetY
            }
            isPanActive = true
            store.setWebZoomLocked(true)
            cancelSingleFingerPanIfActive()
            gr.setTranslation(.zero, in: anchor)

        case .changed:
            if isPinchActive {
                // Pinch already accounts for focal midpoint pan; zero out translation to prevent 2x drift
                gr.setTranslation(.zero, in: anchor)
                return
            }
            guard gr.numberOfTouches >= 2 else {
                gr.setTranslation(.zero, in: anchor)
                return
            }
            let delta = gr.translation(in: anchor)
            gr.setTranslation(.zero, in: anchor)

            let clamped = PresentationStore.clampedViewport(
                scale: activeScale,
                offsetX: activeOffsetX + delta.x / w,
                offsetY: activeOffsetY + delta.y / h,
                snapThreshold: false
            )
            activeScale = clamped.scale
            activeOffsetX = clamped.offsetX
            activeOffsetY = clamped.offsetY

            store.updateViewport(
                scale: clamped.scale,
                offsetX: clamped.offsetX,
                offsetY: clamped.offsetY,
                forceSend: false,
                snapThreshold: false
            )

        case .ended, .cancelled, .failed:
            isPanActive = false
            if !isPinchActive && !isSingleFingerPanActive {
                finalizeGestureViewport()
            }

        default:
            break
        }
    }

    @objc private func handleSingleFingerPan(_ gr: UIPanGestureRecognizer) {
        guard let anchor = anchorView,
              anchor.bounds.width > 10,
              anchor.bounds.height > 10,
              store.isViewportZoomSupported else { return }

        let w = anchor.bounds.width
        let h = anchor.bounds.height

        switch gr.state {
        case .began:
            guard store.isViewportZoomed,
                  !isPinchActive,
                  !isPanActive,
                  !store.pencilGate.isPencilActive else {
                cancelSingleFingerPanIfActive()
                return
            }
            activeScale = store.viewportScale
            activeOffsetX = store.viewportOffsetX
            activeOffsetY = store.viewportOffsetY
            isSingleFingerPanActive = true
            store.setWebZoomLocked(true)
            gr.setTranslation(.zero, in: anchor)

        case .changed:
            guard isSingleFingerPanActive,
                  !isPinchActive,
                  !isPanActive,
                  !store.pencilGate.isStroking,
                  gr.numberOfTouches == 1 else {
                gr.setTranslation(.zero, in: anchor)
                return
            }
            let delta = gr.translation(in: anchor)
            gr.setTranslation(.zero, in: anchor)

            let clamped = PresentationStore.clampedViewport(
                scale: activeScale,
                offsetX: activeOffsetX + delta.x / w,
                offsetY: activeOffsetY + delta.y / h,
                snapThreshold: false
            )
            activeScale = clamped.scale
            activeOffsetX = clamped.offsetX
            activeOffsetY = clamped.offsetY

            store.updateViewport(
                scale: clamped.scale,
                offsetX: clamped.offsetX,
                offsetY: clamped.offsetY,
                forceSend: false,
                snapThreshold: false
            )

        case .ended, .cancelled, .failed:
            let wasActive = isSingleFingerPanActive
            isSingleFingerPanActive = false
            if wasActive && !isPinchActive && !isPanActive {
                finalizeGestureViewport()
            }

        default:
            break
        }
    }

    @objc private func handleTwoFingerDoubleTap(_ gr: UITapGestureRecognizer) {
        guard gr.state == .ended,
              store.isViewportZoomSupported,
              store.isViewportZoomed else { return }
        isPinchActive = false
        isPanActive = false
        cancelSingleFingerPanIfActive()
        activeScale = 1.0
        activeOffsetX = 0.0
        activeOffsetY = 0.0
        store.resetViewport(animated: true)
    }

    private func finalizeGestureViewport() {
        if activeScale < 1.03 {
            activeScale = 1.0
            activeOffsetX = 0.0
            activeOffsetY = 0.0
            store.resetViewport(animated: true)
        } else {
            store.updateViewport(
                scale: activeScale,
                offsetX: activeOffsetX,
                offsetY: activeOffsetY,
                forceSend: true,
                snapThreshold: true
            )
        }
    }
}

/// Transparent stage-sized monitor that attaches:
/// 1. A window-level `UIHoverGestureRecognizer` (restricted to `.pencil`) to detect M5 Apple Pencil
///    approaching within 12mm WITHOUT blocking a single finger touch to `WKWebView` or `PDFView`!
/// 2. Hover-laser projection when Laser tool is active (projects glowing red comet without touching glass,
///    inverse-transforming coordinates cleanly when the stage is pinch-zoomed!).
/// 3. Window-level `UIPencilInteraction` supporting `preferredTapAction` + Apple Pencil Pro Squeeze (`iOS 17.5+`)!
/// 4. Window-level finger-only `StagePinchZoomRecognizer` for 2-finger pinch-zoom, 2-finger pan,
///    1-finger zoomed pan (`> 1.02x`), and 2-finger double-tap reset!
struct StageHoverMonitorView: UIViewRepresentable {
    @ObservedObject var store: PresentationStore

    func makeCoordinator() -> Coordinator {
        Coordinator(store: store)
    }

    func makeUIView(context: Context) -> HoverAnchorView {
        let view = HoverAnchorView()
        view.backgroundColor = .clear
        view.isOpaque = false
        view.isUserInteractionEnabled = false
        view.onWindowChange = { [weak coord = context.coordinator, weak view] newWindow in
            coord?.attach(to: newWindow, anchorView: view)
        }
        view.onBoundsSizeChange = { [weak store = store] in
            Task { @MainActor in
                store?.dismissRadialPalette()
            }
        }
        return view
    }

    func updateUIView(_ uiView: HoverAnchorView, context: Context) {
        context.coordinator.anchorView = uiView
        context.coordinator.pinchZoomRecognizer.anchorView = uiView
        if let win = uiView.window {
            context.coordinator.attach(to: win, anchorView: uiView)
        }
    }

    static func dismantleUIView(_ uiView: HoverAnchorView, coordinator: Coordinator) {
        uiView.onWindowChange = nil
        uiView.onBoundsSizeChange = nil
        coordinator.detach()
    }

    final class HoverAnchorView: UIView {
        var onWindowChange: ((UIWindow?) -> Void)?
        var onBoundsSizeChange: (() -> Void)?
        private var lastSize: CGSize = .zero

        override func didMoveToWindow() {
            super.didMoveToWindow()
            onWindowChange?(window)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            let sz = bounds.size
            if lastSize != .zero,
               (abs(sz.width - lastSize.width) > 1.0 || abs(sz.height - lastSize.height) > 1.0) {
                onBoundsSizeChange?()
            }
            if sz.width > 10 && sz.height > 10 {
                lastSize = sz
            }
        }
    }

    /// Zero-swallow non-cancelling touch-down observer that immediately dismisses the radial palette
    /// when a finger or Pencil touches outside the 236pt ring, letting the very first Pencil stroke draw!
    private final class RadialOutsideTouchDownObserver: UIGestureRecognizer {
        var onTouchBegan: ((UITouch) -> Void)?

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            super.touchesBegan(touches, with: event)
            if let touch = touches.first {
                onTouchBegan?(touch)
            }
            state = .failed
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate, UIPencilInteractionDelegate {
        let store: PresentationStore
        let pinchZoomRecognizer: StagePinchZoomRecognizer
        weak var anchorView: UIView?
        private weak var attachedWindow: UIWindow?
        private var hoverRecognizer: UIHoverGestureRecognizer?
        private var outsideDismissObserver: RadialOutsideTouchDownObserver?
        private var pencilInteraction: UIPencilInteraction?
        private var lastHoverLocationInAnchor: CGPoint?

        init(store: PresentationStore) {
            self.store = store
            self.pinchZoomRecognizer = StagePinchZoomRecognizer(store: store)
        }

        func attach(to window: UIWindow?, anchorView: UIView?) {
            self.anchorView = anchorView
            pinchZoomRecognizer.attach(to: window, anchorView: anchorView)
            if attachedWindow === window { return }
            detachHoverAndPencil()
            guard let window else { return }

            let hover = UIHoverGestureRecognizer(target: self, action: #selector(handlePencilHover(_:)))
            hover.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
            hover.cancelsTouchesInView = false
            hover.delaysTouchesBegan = false
            hover.delaysTouchesEnded = false
            hover.delegate = self
            window.addGestureRecognizer(hover)
            hoverRecognizer = hover

            let outsideObserver = RadialOutsideTouchDownObserver(target: nil, action: nil)
            outsideObserver.allowedTouchTypes = [
                NSNumber(value: UITouch.TouchType.pencil.rawValue),
                NSNumber(value: UITouch.TouchType.direct.rawValue),
            ]
            outsideObserver.cancelsTouchesInView = false
            outsideObserver.delaysTouchesBegan = false
            outsideObserver.delaysTouchesEnded = false
            outsideObserver.delegate = self
            outsideObserver.onTouchBegan = { [weak self] touch in
                MainActor.assumeIsolated {
                    self?.handlePotentialOutsidePaletteTouch(touch)
                }
            }
            window.addGestureRecognizer(outsideObserver)
            outsideDismissObserver = outsideObserver

            let interaction = UIPencilInteraction()
            interaction.delegate = self
            window.addInteraction(interaction)
            pencilInteraction = interaction

            attachedWindow = window
        }

        func detach() {
            pinchZoomRecognizer.detach()
            detachHoverAndPencil()
        }

        private func detachHoverAndPencil() {
            if let win = attachedWindow {
                if let hoverRecognizer {
                    win.removeGestureRecognizer(hoverRecognizer)
                }
                if let outsideDismissObserver {
                    win.removeGestureRecognizer(outsideDismissObserver)
                }
                if let pencilInteraction {
                    win.removeInteraction(pencilInteraction)
                }
            }
            hoverRecognizer = nil
            outsideDismissObserver = nil
            pencilInteraction = nil
            attachedWindow = nil
        }

        private func handlePotentialOutsidePaletteTouch(_ touch: UITouch) {
            guard store.isRadialPaletteVisible else { return }
            guard let anchor = anchorView, anchor.bounds.width > 10, anchor.bounds.height > 10 else {
                store.dismissRadialPalette()
                return
            }
            let loc = touch.location(in: anchor)
            let center = RadialPencilPaletteView.clampedCenter(
                for: store.radialPaletteAnchor,
                in: anchor.bounds.size
            )
            let radius = RadialPencilPaletteView.paletteDiameter * 0.5
            if hypot(loc.x - center.x, loc.y - center.y) > radius {
                store.dismissRadialPalette()
            }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            if gestureRecognizer === outsideDismissObserver {
                return store.isRadialPaletteVisible
            }
            return true
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }

        @objc private func handlePencilHover(_ gr: UIHoverGestureRecognizer) {
            guard let anchor = anchorView else { return }
            let bounds = anchor.bounds
            guard bounds.width > 10, bounds.height > 10 else { return }
            let loc = gr.location(in: anchor)
            let isInside = bounds.insetBy(dx: -8, dy: -8).contains(loc)

            switch gr.state {
            case .began, .changed:
                if isInside {
                    lastHoverLocationInAnchor = loc
                    store.pencilGate.hoverBeganOrChanged()
                    if #available(iOS 17.5, *) {
                        if store.activeTool == .highlighter {
                            store.updatePencilRollAngle(gr.rollAngle, isHoverBegin: gr.state == .began)
                        } else if store.pencilRollWidthFactor != 1.0 {
                            store.resetPencilRollWidthFactor()
                        }
                    }
                    if store.activeTool == .laser {
                        var unscaledX = loc.x
                        var unscaledY = loc.y
                        let scale = store.effectiveLocalViewportScale
                        if scale > 1.0001 {
                            let cx = bounds.width * 0.5
                            let cy = bounds.height * 0.5
                            let tx = store.effectiveLocalViewportOffsetX * bounds.width
                            let ty = store.effectiveLocalViewportOffsetY * bounds.height
                            unscaledX = cx + (loc.x - cx - tx) / scale
                            unscaledY = cy + (loc.y - cy - ty) / scale
                        }
                        let lx = max(0, min(SlidePadConstants.logicalWidth, (unscaledX / bounds.width) * SlidePadConstants.logicalWidth))
                        let ly = max(0, min(SlidePadConstants.logicalHeight, (unscaledY / bounds.height) * SlidePadConstants.logicalHeight))
                        store.updateLaser(logicalPoint: CGPoint(x: lx, y: ly), active: true)
                    }
                } else {
                    store.pencilGate.hoverEnded()
                    store.clearPencilRollBaseline()
                    if store.activeTool == .laser && !store.pencilGate.isStroking {
                        store.updateLaser(logicalPoint: nil, active: false)
                    }
                }
            case .ended, .cancelled, .failed:
                store.pencilGate.hoverEnded()
                store.clearPencilRollBaseline()
                if store.activeTool == .laser && !store.pencilGate.isStroking {
                    store.updateLaser(logicalPoint: nil, active: false)
                }
            default:
                break
            }
        }

        // MARK: - UIPencilInteractionDelegate

        func pencilInteractionDidTap(_ interaction: UIPencilInteraction) {
            store.handlePencilDoubleTap()
        }

        @available(iOS 17.5, *)
        func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
            guard squeeze.phase == .ended else { return }
            guard UIPencilInteraction.preferredSqueezeAction != .ignore else { return }
            let point: CGPoint
            if let anchor = anchorView, anchor.bounds.width > 10, anchor.bounds.height > 10 {
                if let pose = squeeze.hoverPose {
                    let sourceView = interaction.view ?? attachedWindow
                    point = anchor.convert(pose.location, from: sourceView)
                } else if let last = lastHoverLocationInAnchor {
                    point = last
                } else {
                    point = CGPoint(x: anchor.bounds.midX, y: anchor.bounds.midY)
                }
            } else {
                point = CGPoint(
                    x: store.currentCanvasSize.width * 0.5,
                    y: store.currentCanvasSize.height * 0.5
                )
            }
            store.toggleRadialPalette(at: point)
        }
    }
}

/// Zero-interference passive touch observer for optional Real-Time Live Ink Streaming.
/// Stays in `.possible` throughout `touchesBegan`/`touchesMoved` and transitions to `.failed`
/// on `touchesEnded`/`touchesCancelled`, receiving all coalesced touches with 0% chance of ever
/// cancelling or blocking `PKCanvasView`, `PDFView`, `UIScrollView`, or SwiftUI controls.
final class LivePencilStreamRecognizer: UIGestureRecognizer {
    var pointToCanonical: ((CGPoint) -> CGPoint?)?
    var onBegan: ((CGPoint, CGFloat) -> Void)?
    var onMoved: ((CGPoint, CGFloat) -> Void)?
    var onEnded: ((Bool) -> Void)?

    private weak var trackedTouch: UITouch?

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool {
        false
    }

    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool {
        false
    }

    override func reset() {
        super.reset()
        if trackedTouch != nil {
            trackedTouch = nil
            onEnded?(true)
        }
    }

    private func calibratedPressure(for touch: UITouch) -> CGFloat {
        touch.force > 0 ? min(1.0, max(0.15, touch.force / 2.2)) : 0.5
    }

    private func isTouchAllowed(_ touch: UITouch) -> Bool {
        allowedTouchTypes.contains(NSNumber(value: touch.type.rawValue))
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        guard trackedTouch == nil else { return }
        guard let view else {
            state = .failed
            return
        }
        guard let touch = touches.first(where: { isTouchAllowed($0) }) else { return }
        let loc = touch.location(in: view)
        guard let canonical = pointToCanonical?(loc) else { return }
        trackedTouch = touch
        onBegan?(canonical, calibratedPressure(for: touch))
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        guard let tracked = trackedTouch, touches.contains(tracked), let view else { return }
        let samples = event.coalescedTouches(for: tracked) ?? [tracked]
        for sample in samples {
            let loc = sample.location(in: view)
            if let canonical = pointToCanonical?(loc) {
                onMoved?(canonical, calibratedPressure(for: sample))
            }
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        guard let tracked = trackedTouch, touches.contains(tracked) else { return }
        if let view {
            let samples = event.coalescedTouches(for: tracked) ?? [tracked]
            for sample in samples {
                let loc = sample.location(in: view)
                if let canonical = pointToCanonical?(loc) {
                    onMoved?(canonical, calibratedPressure(for: sample))
                }
            }
        }
        trackedTouch = nil
        onEnded?(false)
        state = .failed
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        guard let tracked = trackedTouch, touches.contains(tracked) else { return }
        trackedTouch = nil
        onEnded?(true)
        state = .failed
    }
}

/// `PKCanvasView` subclass that maintains a canonical `1280×720` `PKDrawing` and
/// transforms strokes directly into the current viewport (`viewportScale`, `viewportOffsetX`, `viewportOffsetY`)
/// at 100% native Retina resolution without ever applying a SwiftUI `.scaleEffect()` to `PKTiledView`!
final class ScalingPKCanvasView: PKCanvasView {
    var canonicalDrawing: PKDrawing = PKDrawing()
    var lastAppliedRevision: UInt64 = .max
    var lastAppliedPageKey: String = ""
    var viewportScale: CGFloat = 1.0
    var viewportOffsetX: CGFloat = 0.0
    var viewportOffsetY: CGFloat = 0.0
    var onLayoutRescaleStart: (() -> Void)?
    var onLayoutRescaleEnd: (() -> Void)?
    private var lastScaledSize: CGSize = .zero

    func canonicalToViewTransform(for size: CGSize) -> CGAffineTransform {
        guard size.width > 10, size.height > 10 else { return .identity }
        let safeScale = (viewportScale.isFinite && viewportScale > 0.01) ? viewportScale : 1.0
        let safeOx = viewportOffsetX.isFinite ? viewportOffsetX : 0.0
        let safeOy = viewportOffsetY.isFinite ? viewportOffsetY : 0.0
        let sx = (size.width / SlidePadConstants.logicalWidth) * safeScale
        let sy = (size.height / SlidePadConstants.logicalHeight) * safeScale
        let tx = size.width * 0.5 * (1.0 - safeScale) + safeOx * size.width
        let ty = size.height * 0.5 * (1.0 - safeScale) + safeOy * size.height
        return CGAffineTransform(a: sx, b: 0, c: 0, d: sy, tx: tx, ty: ty)
    }

    func applyCanonicalDrawingIfNeeded(
        _ newCanonical: PKDrawing,
        revision: UInt64,
        pageKey: String,
        viewportScale newScale: CGFloat = 1.0,
        offsetX newOffsetX: CGFloat = 0.0,
        offsetY newOffsetY: CGFloat = 0.0
    ) {
        let drawingChanged = (revision != lastAppliedRevision) || (pageKey != lastAppliedPageKey)
        let viewportChanged =
            abs(newScale - viewportScale) > 0.0005 ||
            abs(newOffsetX - viewportOffsetX) > 0.0005 ||
            abs(newOffsetY - viewportOffsetY) > 0.0005
        guard drawingChanged || viewportChanged else { return }

        if drawingChanged {
            canonicalDrawing = newCanonical
            lastAppliedRevision = revision
            lastAppliedPageKey = pageKey
        }
        viewportScale = newScale
        viewportOffsetX = newOffsetX
        viewportOffsetY = newOffsetY
        applyScaledDrawingToCanvas()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let sz = bounds.size
        guard sz.width > 10, sz.height > 10 else { return }
        if abs(sz.width - lastScaledSize.width) > 0.5 || abs(sz.height - lastScaledSize.height) > 0.5 {
            applyScaledDrawingToCanvas()
        }
    }

    private func applyScaledDrawingToCanvas() {
        let sz = bounds.size
        guard sz.width > 10, sz.height > 10 else { return }
        lastScaledSize = sz
        onLayoutRescaleStart?()
        let transform = canonicalToViewTransform(for: sz)
        // Rebuild strokes with fresh PKStroke identities while preserving `stroke.path.creationDate`
        // so PencilKit never reuses stale cached Metal tiles across zoom/pan updates!
        if canonicalDrawing.strokes.isEmpty {
            drawing = PKDrawing()
        } else {
            let rebuilt = canonicalDrawing.strokes.map { stroke in
                PKStroke(
                    ink: stroke.ink,
                    path: stroke.path,
                    transform: stroke.transform.concatenating(transform),
                    mask: stroke.mask
                )
            }
            drawing = PKDrawing(strokes: rebuilt)
        }
        onLayoutRescaleEnd?()
    }
}

/// Native 120Hz Apple PencilKit canvas for HTML Slides & Scratchpad Board:
/// - Hover-gated on HTML slides (`isUserInteractionEnabled = false` when Pencil is not hovering!)
///   so 100% of finger taps, swipes, scrolling, sliders, Reveal navigation & Python inputs reach `WKWebView`!
/// - `.pencilOnly` in BOTH HTML slides and Scratchpad (unless fallback `"全触画"` is enabled) so palms never smudge!
/// - Canonical `1280×720` coordinate normalization + lightweight `drawingRevision` diffing (zero 120Hz jank!).
/// - Eraser also hit-tests & erases vector diagrams on the current page.
struct PencilCanvasView: UIViewRepresentable {
    @ObservedObject var store: PresentationStore
    let isInteractive: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(
            store: store,
            initialPenWidth: store.penWidth,
            initialHighlighterWidth: store.highlighterWidth
        )
    }

    func makeUIView(context: Context) -> ScalingPKCanvasView {
        let canvas = ScalingPKCanvasView()
        canvas.backgroundColor = .clear
        canvas.isOpaque = false
        canvas.isScrollEnabled = false
        canvas.bounces = false
        canvas.delegate = context.coordinator
        canvas.overrideUserInterfaceStyle = .light // Prevent Dark Mode from inverting chalk white / navy ink!
        canvas.drawingPolicy = store.penOnly ? .pencilOnly : .anyInput

        canvas.onLayoutRescaleStart = { [weak coord = context.coordinator] in
            coord?.updateDepth += 1
        }
        canvas.onLayoutRescaleEnd = { [weak coord = context.coordinator] in
            guard let coord else { return }
            coord.updateDepth = max(0, coord.updateDepth - 1)
        }

        // Simultaneous Eraser hit-test recognizer for erasing CS/Math vector diagrams alongside PK strokes
        let diagramErasePan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDiagramEraseGesture(_:)))
        diagramErasePan.cancelsTouchesInView = false
        diagramErasePan.delaysTouchesBegan = false
        diagramErasePan.delegate = context.coordinator
        canvas.addGestureRecognizer(diagramErasePan)
        context.coordinator.diagramErasePan = diagramErasePan

        let diagramEraseTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDiagramEraseGesture(_:)))
        diagramEraseTap.cancelsTouchesInView = false
        diagramEraseTap.delegate = context.coordinator
        canvas.addGestureRecognizer(diagramEraseTap)
        context.coordinator.diagramEraseTap = diagramEraseTap

        // Zero-interference passive recognizer for optional real-time live ink streaming
        let liveStream = LivePencilStreamRecognizer(target: nil, action: nil)
        liveStream.delegate = context.coordinator
        liveStream.allowedTouchTypes = store.penOnly
            ? [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
            : [NSNumber(value: UITouch.TouchType.pencil.rawValue), NSNumber(value: UITouch.TouchType.direct.rawValue)]
        liveStream.isEnabled = store.isLiveInkStreamEnabled && (store.activeTool == .pen || store.activeTool == .highlighter)
        liveStream.pointToCanonical = { [weak canvas] pt in
            guard let canvas, canvas.bounds.width > 10, canvas.bounds.height > 10 else { return nil }
            let inv = canvas.canonicalToViewTransform(for: canvas.bounds.size).inverted()
            return pt.applying(inv)
        }
        liveStream.onBegan = { [weak store] canonicalPt, pressure in
            MainActor.assumeIsolated {
                store?.beginLivePencilStroke(canonicalPoint: canonicalPt, pressure: pressure)
            }
        }
        liveStream.onMoved = { [weak store] canonicalPt, pressure in
            MainActor.assumeIsolated {
                store?.appendLivePencilPoint(canonicalPoint: canonicalPt, pressure: pressure)
            }
        }
        liveStream.onEnded = { [weak store] cancelled in
            MainActor.assumeIsolated {
                store?.endLivePencilStroke(cancelled: cancelled)
            }
        }
        canvas.addGestureRecognizer(liveStream)
        context.coordinator.liveStreamRecognizer = liveStream

        // Clean 2-finger horizontal swipe for turning Scratchpad pages (never triggers from palm!)
        let twoFingerSwipeLeft = UISwipeGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleScratchpadTwoFingerSwipe(_:)))
        twoFingerSwipeLeft.direction = .left
        twoFingerSwipeLeft.numberOfTouchesRequired = 2
        twoFingerSwipeLeft.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        canvas.addGestureRecognizer(twoFingerSwipeLeft)

        let twoFingerSwipeRight = UISwipeGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleScratchpadTwoFingerSwipe(_:)))
        twoFingerSwipeRight.direction = .right
        twoFingerSwipeRight.numberOfTouchesRequired = 2
        twoFingerSwipeRight.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        canvas.addGestureRecognizer(twoFingerSwipeRight)

        context.coordinator.canvasView = canvas
        store.pencilGate.canvasView = canvas
        applyTool(to: canvas, coordinator: context.coordinator)
        return canvas
    }

    func updateUIView(_ canvas: ScalingPKCanvasView, context: Context) {
        context.coordinator.updateDepth += 1
        defer { context.coordinator.updateDepth = max(0, context.coordinator.updateDepth - 1) }

        store.pencilGate.canvasView = canvas
        if canvas.bounds.size.width > 10 {
            store.currentCanvasSize = canvas.bounds.size
        }

        // On Exam PDF (when NOT in Scratchpad), PDFPageOverlayViewProvider handles PencilKit strokes directly!
        let isPDFNativeMarkup: Bool
        if !store.board.active, case .pdfExam = store.activeContent {
            isPDFNativeMarkup = true
        } else {
            isPDFNativeMarkup = false
        }

        if isPDFNativeMarkup {
            if !canvas.isHidden {
                canvas.isHidden = true
            }
        } else {
            if canvas.isHidden {
                canvas.isHidden = false
            }
            // Defer applying drawing/viewport transforms while an Apple Pencil stroke is actively in progress
            // so a remote viewport_state or UI update never interrupts mid-stroke ink!
            if !store.pencilGate.isStroking {
                canvas.applyCanonicalDrawingIfNeeded(
                    store.currentDrawing,
                    revision: store.drawingRevision,
                    pageKey: store.currentPageKey,
                    viewportScale: store.effectiveLocalViewportScale,
                    offsetX: store.effectiveLocalViewportOffsetX,
                    offsetY: store.effectiveLocalViewportOffsetY
                )
            }
        }

        let desiredPolicy: PKCanvasViewDrawingPolicy = store.penOnly ? .pencilOnly : .anyInput
        if canvas.drawingPolicy != desiredPolicy {
            canvas.drawingPolicy = desiredPolicy
        }

        // Update eraser diagram-hit & live ink stream recognizer allowed touch types
        let touchTypes: [NSNumber] = store.penOnly
            ? [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
            : [NSNumber(value: UITouch.TouchType.pencil.rawValue), NSNumber(value: UITouch.TouchType.direct.rawValue)]
        context.coordinator.diagramErasePan?.allowedTouchTypes = touchTypes
        context.coordinator.diagramEraseTap?.allowedTouchTypes = touchTypes
        if let liveStream = context.coordinator.liveStreamRecognizer {
            liveStream.allowedTouchTypes = touchTypes
            liveStream.isEnabled = isInteractive && !isPDFNativeMarkup && store.isLiveInkStreamEnabled && (store.activeTool == .pen || store.activeTool == .highlighter)
        }

        let usesPencilKit: Bool
        let usesOverlay: Bool
        switch store.activeTool {
        case .pen, .highlighter, .eraser:
            usesPencilKit = isInteractive && !isPDFNativeMarkup
            usesOverlay = false
        case .laser, .diagram:
            usesPencilKit = false
            usesOverlay = isInteractive
        }

        store.pencilGate.configure(
            usesPencilKit: usesPencilKit,
            usesOverlay: usesOverlay,
            allowAllTouch: !store.penOnly,
            alwaysActiveCanvas: store.board.active && store.currentCards.isEmpty
        )

        applyTool(to: canvas, coordinator: context.coordinator)
    }

    static func dismantleUIView(_ canvas: ScalingPKCanvasView, coordinator: Coordinator) {
        canvas.delegate = nil
        canvas.onLayoutRescaleStart = nil
        canvas.onLayoutRescaleEnd = nil
        coordinator.liveStreamRecognizer?.pointToCanonical = nil
        coordinator.liveStreamRecognizer?.onBegan = nil
        coordinator.liveStreamRecognizer?.onMoved = nil
        coordinator.liveStreamRecognizer?.onEnded = nil
        Task { @MainActor in
            if coordinator.store.pencilGate.canvasView === canvas {
                coordinator.store.pencilGate.canvasView = nil
            }
        }
    }

    private func applyTool(to canvas: ScalingPKCanvasView, coordinator: Coordinator) {
        let effectiveHL = store.effectiveHighlighterWidth
        coordinator.activePenWidth = store.penWidth
        coordinator.activeHighlighterWidth = effectiveHL

        let scale = max(1.0, store.effectiveLocalViewportScale)
        let scaleBucket = Int((scale * 20).rounded())
        let penBucket = Int((store.penWidth * 10).rounded())
        let hlBucket = Int((effectiveHL * 10).rounded())
        let toolKey = "\(store.activeTool)|\(store.selectedColor.hex)|p\(penBucket)|h\(hlBucket)|s\(scaleBucket)"
        guard coordinator.lastAppliedToolKey != toolKey else { return }
        coordinator.lastAppliedToolKey = toolKey

        let color = store.selectedColor.uiColor
        switch store.activeTool {
        case .pen:
            let desiredViewWidth = store.penWidth * 1.15 * scale
            let validRange = PKInkingTool.InkType.pen.validWidthRange
            let clampedWidth = max(validRange.lowerBound, min(validRange.upperBound, desiredViewWidth))
            coordinator.activeToolWidthCompensation = clampedWidth > 0 ? max(1.0, desiredViewWidth / clampedWidth) : 1.0
            canvas.tool = PKInkingTool(.pen, color: color, width: clampedWidth)
        case .highlighter:
            let desiredViewWidth = effectiveHL * scale
            let validRange = PKInkingTool.InkType.marker.validWidthRange
            let clampedWidth = max(validRange.lowerBound, min(validRange.upperBound, desiredViewWidth))
            coordinator.activeToolWidthCompensation = clampedWidth > 0 ? max(1.0, desiredViewWidth / clampedWidth) : 1.0
            canvas.tool = PKInkingTool(.marker, color: color.withAlphaComponent(0.36), width: clampedWidth)
        case .eraser:
            coordinator.activeToolWidthCompensation = 1.0
            canvas.tool = PKEraserTool(.vector)
        default:
            coordinator.activeToolWidthCompensation = 1.0
        }
    }

    final class Coordinator: NSObject, PKCanvasViewDelegate, UIGestureRecognizerDelegate {
        let store: PresentationStore
        weak var canvasView: ScalingPKCanvasView?
        weak var diagramErasePan: UIPanGestureRecognizer?
        weak var diagramEraseTap: UITapGestureRecognizer?
        weak var liveStreamRecognizer: LivePencilStreamRecognizer?
        var updateDepth: Int = 0
        var lastAppliedToolKey = ""
        var activeToolWidthCompensation: CGFloat = 1.0
        var activePenWidth: CGFloat
        var activeHighlighterWidth: CGFloat
        var strokeWidthCompensation: CGFloat = 1.0
        var strokePenWidth: CGFloat
        var strokeHighlighterWidth: CGFloat

        init(
            store: PresentationStore,
            initialPenWidth: CGFloat = 3.6,
            initialHighlighterWidth: CGFloat = 24.0
        ) {
            self.store = store
            self.activePenWidth = initialPenWidth
            self.activeHighlighterWidth = initialHighlighterWidth
            self.strokePenWidth = initialPenWidth
            self.strokeHighlighterWidth = initialHighlighterWidth
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }

        func canvasViewDidBeginUsingTool(_ canvasView: PKCanvasView) {
            MainActor.assumeIsolated {
                self.store.pencilGate.strokeBegan()
                self.store.dismissRadialPalette()
                self.strokePenWidth = self.store.penWidth
                self.strokeHighlighterWidth = self.store.effectiveHighlighterWidth
                self.strokeWidthCompensation = self.activeToolWidthCompensation
            }
        }

        func canvasViewDidEndUsingTool(_ canvasView: PKCanvasView) {
            MainActor.assumeIsolated {
                self.store.pencilGate.strokeEnded()
                self.store.resetPencilRollWidthFactor()
                if self.store.hasPendingRemoteViewport {
                    // Wait one short beat so PencilKit delivers `canvasViewDrawingDidChange` for the just-finished
                    // stroke before applying any deferred remote viewport_state (or flush if Eraser hit nothing).
                    Task { @MainActor [weak self, weak canvasView] in
                        try? await Task.sleep(nanoseconds: 80_000_000)
                        guard let self, !self.store.pencilGate.isStroking else { return }
                        self.store.flushPendingRemoteViewportIfNeeded()
                        if let scaling = canvasView as? ScalingPKCanvasView {
                            scaling.applyCanonicalDrawingIfNeeded(
                                self.store.currentDrawing,
                                revision: self.store.drawingRevision,
                                pageKey: self.store.currentPageKey,
                                viewportScale: self.store.effectiveLocalViewportScale,
                                offsetX: self.store.effectiveLocalViewportOffsetX,
                                offsetY: self.store.effectiveLocalViewportOffsetY
                            )
                        }
                    }
                }
            }
        }

        func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
            guard updateDepth == 0 else { return }
            let rawDrawing = canvasView.drawing
            let size = canvasView.bounds.size
            guard size.width > 10, size.height > 10 else { return }

            let scaling = canvasView as? ScalingPKCanvasView
            let previousCount = scaling?.canonicalDrawing.strokes.count ?? 0
            var adjustedRawDrawing = rawDrawing
            if strokeWidthCompensation > 1.02 && rawDrawing.strokes.count > previousCount {
                var strokes = rawDrawing.strokes
                for idx in previousCount..<strokes.count {
                    strokes[idx] = scalingStrokeWidth(strokes[idx], by: strokeWidthCompensation)
                }
                adjustedRawDrawing = PKDrawing(strokes: strokes)
                updateDepth += 1
                defer { updateDepth = max(0, updateDepth - 1) }
                canvasView.drawing = adjustedRawDrawing
            }

            if adjustedRawDrawing.strokes.count > previousCount {
                StrokeConverter.registerLogicalWidths(
                    forNewStrokesIn: adjustedRawDrawing,
                    startingAt: previousCount,
                    penWidth: strokePenWidth,
                    highlighterWidth: strokeHighlighterWidth
                )
            }

            let canonical: PKDrawing
            if let scaling {
                let inv = scaling.canonicalToViewTransform(for: size).inverted()
                canonical = adjustedRawDrawing.transformed(using: inv)
            } else {
                canonical = StrokeConverter.normalize(adjustedRawDrawing, from: size)
            }
            scaling?.canonicalDrawing = canonical
            let capturedPageKey = scaling?.lastAppliedPageKey
            let capturedRevision = scaling?.lastAppliedRevision

            MainActor.assumeIsolated {
                // Discard stale callbacks if a programmatic clear/undo/sync_full bumped drawingRevision
                if let capturedRevision, capturedRevision != .max, self.store.drawingRevision != capturedRevision {
                    return
                }
                self.store.currentCanvasSize = size
                let targetKey = (capturedPageKey?.isEmpty == false) ? capturedPageKey : nil
                self.store.updateCanonicalDrawing(canonical, forPageKey: targetKey)
                if !self.store.pencilGate.isStroking && self.store.hasPendingRemoteViewport {
                    self.store.flushPendingRemoteViewportIfNeeded()
                }
            }
        }

        private func scalingStrokeWidth(_ stroke: PKStroke, by factor: CGFloat) -> PKStroke {
            var scaledPoints: [PKStrokePoint] = []
            scaledPoints.reserveCapacity(stroke.path.count)
            for pt in stroke.path {
                scaledPoints.append(
                    PKStrokePoint(
                        location: pt.location,
                        timeOffset: pt.timeOffset,
                        size: CGSize(width: pt.size.width * factor, height: pt.size.height * factor),
                        opacity: pt.opacity,
                        force: pt.force,
                        azimuth: pt.azimuth,
                        altitude: pt.altitude
                    )
                )
            }
            let newPath = PKStrokePath(controlPoints: scaledPoints, creationDate: stroke.path.creationDate)
            return PKStroke(
                ink: stroke.ink,
                path: newPath,
                transform: stroke.transform,
                mask: stroke.mask
            )
        }

        @objc func handleDiagramEraseGesture(_ gr: UIGestureRecognizer) {
            guard let canvas = canvasView, canvas.bounds.width > 10, canvas.bounds.height > 10 else { return }
            let loc = gr.location(in: canvas)
            let inv = canvas.canonicalToViewTransform(for: canvas.bounds.size).inverted()
            let logicalPt = loc.applying(inv)
            Task { @MainActor in
                guard self.store.activeTool == .eraser else { return }
                let radius = max(8, 24 / max(1.0, self.store.effectiveLocalViewportScale))
                self.store.eraseDiagrams(near: logicalPt, radius: radius)
            }
        }

        @objc func handleScratchpadTwoFingerSwipe(_ gr: UISwipeGestureRecognizer) {
            Task { @MainActor in
                guard self.store.board.active, self.store.viewportScale <= 1.02 else { return }
                if gr.direction == .left {
                    self.store.switchBoardPage(delta: 1)
                } else if gr.direction == .right {
                    self.store.switchBoardPage(delta: -1)
                }
            }
        }
    }
}

/// Read-only crisp native `PKDrawing` renderer for the External HDMI / AirPlay 4K Stage!
/// Scales canonical `1280×720` drawings dynamically to 1080p/4K bounds + live viewport zoom/pan with zero `dataRepresentation()` overhead.
struct ExternalPencilRenderView: UIViewRepresentable {
    let drawing: PKDrawing
    let revision: UInt64
    let pageKey: String
    let viewportScale: CGFloat
    let viewportOffsetX: CGFloat
    let viewportOffsetY: CGFloat

    init(
        drawing: PKDrawing,
        revision: UInt64,
        pageKey: String,
        viewportScale: CGFloat = 1.0,
        viewportOffsetX: CGFloat = 0.0,
        viewportOffsetY: CGFloat = 0.0
    ) {
        self.drawing = drawing
        self.revision = revision
        self.pageKey = pageKey
        self.viewportScale = viewportScale
        self.viewportOffsetX = viewportOffsetX
        self.viewportOffsetY = viewportOffsetY
    }

    func makeUIView(context: Context) -> ScalingPKCanvasView {
        let canvas = ScalingPKCanvasView()
        canvas.backgroundColor = .clear
        canvas.isOpaque = false
        canvas.isUserInteractionEnabled = false
        canvas.isScrollEnabled = false
        canvas.overrideUserInterfaceStyle = .light
        return canvas
    }

    func updateUIView(_ canvas: ScalingPKCanvasView, context: Context) {
        canvas.applyCanonicalDrawingIfNeeded(
            drawing,
            revision: revision,
            pageKey: pageKey,
            viewportScale: viewportScale,
            offsetX: viewportOffsetX,
            offsetY: viewportOffsetY
        )
    }
}
