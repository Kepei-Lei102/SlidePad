import AppKit
import CoreGraphics
import SwiftUI
import WebKit

/// Custom NSWindow subclass that can still become key/main when borderless on an external display,
/// supports ⌘/⌥ + left-drag anywhere in windowed mode, and handles Escape exits cleanly.
private final class StageWindow: NSWindow {
    var onEscapeKey: (() -> Bool)?
    var canPerformModifierDrag: (() -> Bool)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown,
           canPerformModifierDrag?() == true {
            let flags = event.modifierFlags.intersection([.command, .option, .control])
            let hasDragModifier = (flags.contains(.command) || flags.contains(.option)) && !flags.contains(.control)
            if hasDragModifier, !isPointInStandardWindowButtons(event.locationInWindow) {
                performDrag(with: event)
                return
            }
        }
        super.sendEvent(event)
    }

    private func isPointInStandardWindowButtons(_ locationInWindow: NSPoint) -> Bool {
        let buttonTypes: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
        for type in buttonTypes {
            guard let button = standardWindowButton(type),
                  !button.isHidden,
                  let superview = button.superview else {
                continue
            }
            let pt = superview.convert(locationInWindow, from: nil)
            if button.frame.contains(pt) {
                return true
            }
        }
        return false
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53,
           event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
            if !event.isARepeat {
                _ = onEscapeKey?()
            }
            return
        }
        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        if onEscapeKey?() == true {
            return
        }
        super.cancelOperation(sender)
    }
}

/// Completely transparent (0-alpha, 0-drawn-pixel) drag strip overlay active only in windowed mode.
/// Tracks >= 2.5pt drag hysteresis before invoking `performDrag(with:)`; shorter clicks pass through cleanly.
private final class StageInvisibleDragZoneView: NSView {
    weak var passthroughTargetView: NSView?
    var canDrag: (() -> Bool)?
    var onMouseActivity: ((NSPoint) -> Void)?

    private static let dragHysteresisPoints: CGFloat = 2.5
    private var trackingAreaRef: NSTrackingArea?
    private var isPointerInside = false

    override var isOpaque: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = CGColor(gray: 0.0, alpha: 0.0)
        layer?.isOpaque = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        // Intentionally draws zero pixels (0-alpha audience-invisible overlay).
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        guard !isHidden, canDrag?() ?? true else { return }
        addCursorRect(bounds, cursor: .openHand)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .cursorUpdate, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func cursorUpdate(with event: NSEvent) {
        guard !isHidden, canDrag?() ?? true else {
            super.cursorUpdate(with: event)
            return
        }
        NSCursor.openHand.set()
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        guard !isHidden, canDrag?() ?? true else { return }
        isPointerInside = true
        NSCursor.openHand.set()
        onMouseActivity?(event.locationInWindow)
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        guard !isHidden, canDrag?() ?? true else { return }
        NSCursor.openHand.set()
        onMouseActivity?(event.locationInWindow)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isPointerInside = false
        NSCursor.arrow.set()
    }

    override func mouseDown(with downEvent: NSEvent) {
        guard let win = window, !isHidden, canDrag?() ?? true else {
            super.mouseDown(with: downEvent)
            return
        }

        let startPoint = downEvent.locationInWindow
        var didDrag = false
        var mouseUpEvent: NSEvent?

        while let nextEvent = win.nextEvent(
            matching: [.leftMouseDragged, .leftMouseUp],
            until: .distantFuture,
            inMode: .eventTracking,
            dequeue: true
        ) {
            if nextEvent.type == .leftMouseUp {
                mouseUpEvent = nextEvent
                break
            }
            if nextEvent.type == .leftMouseDragged {
                let pt = nextEvent.locationInWindow
                let distance = hypot(pt.x - startPoint.x, pt.y - startPoint.y)
                if distance >= Self.dragHysteresisPoints {
                    didDrag = true
                    NSCursor.closedHand.set()
                    win.performDrag(with: downEvent)
                    if isPointerInside {
                        NSCursor.openHand.set()
                    } else {
                        NSCursor.arrow.set()
                    }
                    break
                }
            }
        }

        if !didDrag {
            forwardClickToUnderlyingView(downEvent: downEvent, upEvent: mouseUpEvent)
        }
    }

    private func forwardClickToUnderlyingView(downEvent: NSEvent, upEvent: NSEvent?) {
        guard let container = superview, let targetRoot = passthroughTargetView else { return }
        let pointInContainer = container.convert(downEvent.locationInWindow, from: nil)
        guard let hitView = targetRoot.hitTest(pointInContainer), hitView !== self else { return }
        hitView.mouseDown(with: downEvent)
        if let upEvent {
            hitView.mouseUp(with: upEvent)
        }
    }
}

/// Container view with NSTrackingArea for reliable hover enter/exit & move callbacks alongside WKWebView
/// and audience-invisible top/bottom safe drag strips in windowed mode.
private final class StageHoverContainerView: NSView {
    var onMouseActivity: ((NSPoint) -> Void)?
    var onMouseExitedWindow: (() -> Void)?
    let topDragZone = StageInvisibleDragZoneView(frame: .zero)
    let bottomDragZone = StageInvisibleDragZoneView(frame: .zero)
    private var trackingAreaRef: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addSubview(topDragZone)
        addSubview(bottomDragZone)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func installContentView(_ content: NSView) {
        content.frame = bounds
        content.autoresizingMask = [.width, .height]
        addSubview(content, positioned: .below, relativeTo: topDragZone)
        topDragZone.passthroughTargetView = content
        bottomDragZone.passthroughTargetView = content
        layoutDragZones()
    }

    func setDragZonesHidden(_ hidden: Bool) {
        topDragZone.isHidden = hidden
        bottomDragZone.isHidden = hidden
        if let win = window {
            win.invalidateCursorRects(for: topDragZone)
            win.invalidateCursorRects(for: bottomDragZone)
        }
    }

    override func layout() {
        super.layout()
        layoutDragZones()
    }

    private func layoutDragZones() {
        let w = bounds.width
        let h = bounds.height

        // Top Safe Drag Strip: height 32pt, x: 185 ... (width - 185), fallback 82 ... (width - 82) on narrow windows
        let topHeight: CGFloat = 32.0
        let topInset: CGFloat = (w - 370.0) >= 120.0 ? 185.0 : 82.0
        let topWidth = max(0.0, w - topInset * 2.0)
        topDragZone.frame = NSRect(x: topInset, y: max(0.0, h - topHeight), width: topWidth, height: topHeight)

        // Bottom Rim Drag Strip: height 14pt, x: 80 ... (width - 80)
        let bottomHeight: CGFloat = 14.0
        let bottomInset: CGFloat = 80.0
        let bottomWidth = max(0.0, w - bottomInset * 2.0)
        bottomDragZone.frame = NSRect(x: bottomInset, y: 0.0, width: bottomWidth, height: bottomHeight)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onMouseActivity?(event.locationInWindow)
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        onMouseActivity?(event.locationInWindow)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onMouseExitedWindow?()
    }
}

/// Manages a clean, distraction-free native 4K Stage window (no browser tabs or URL bar!).
/// Ideal for:
/// 1. Sending borderless full-frame directly to an external HDMI projector / monitor (no Space switching)
/// 2. Selecting cleanly as a single 16:9 window in Tencent Meeting / Zoom screen share with auto-hiding traffic lights
@MainActor
final class StageWindowController: NSObject, NSWindowDelegate, ObservableObject {
    static let shared = StageWindowController()

    private static let stageNavyColor = NSColor(
        srgbRed: 21.0 / 255.0,
        green: 27.0 / 255.0,
        blue: 60.0 / 255.0,
        alpha: 1.0
    )
    private static let windowedStyleMask: NSWindow.StyleMask = [
        .titled, .closable, .miniaturizable, .resizable, .fullSizeContentView
    ]
    private static let topHoverZoneHeight: CGFloat = 48.0
    private static let trafficLightFadeDelay: TimeInterval = 1.5
    private static let hoverGripSize = NSSize(width: 144.0, height: 24.0)
    private static let hoverGripTopOffset: CGFloat = 22.0

    @Published private(set) var isWindowVisible: Bool = false
    @Published private(set) var availableScreens: [NSScreen] = NSScreen.screens
    @Published private(set) var isExternalBorderless: Bool = false
    @Published private(set) var isNativeFullscreen: Bool = false
    @Published private(set) var currentScreenName: String?

    private var window: StageWindow?
    private var hoverContainer: StageHoverContainerView?
    private var hoverGripPanel: NSPanel?
    private var webView: WKWebView?
    private var loadedURL: URL?
    private var sleepAssertion: NSObjectProtocol?

    private var trafficLightHideTimer: Timer?
    private var localMouseMonitor: Any?
    private var localKeyMonitor: Any?
    private var trafficLightsVisible: Bool = true

    private var savedWindowedFrame: NSRect?
    private var externalScreenID: CGDirectDisplayID?
    private var pendingExternalScreen: NSScreen?
    private var pendingBuiltInFullscreenScreen: NSScreen?
    private var screenObserver: NSObjectProtocol?

    private override init() {
        super.init()
        self.availableScreens = NSScreen.screens
        self.screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleScreenParametersChanged()
            }
        }
    }

    func screenDisplayID(_ screen: NSScreen) -> CGDirectDisplayID? {
        guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }
        return CGDirectDisplayID(num.uint32Value)
    }

    func isExternalScreen(_ screen: NSScreen) -> Bool {
        guard availableScreens.count > 1 else { return false }
        if let displayID = screenDisplayID(screen) {
            return CGDisplayIsBuiltin(displayID) == 0
        }
        return screen != availableScreens.first
    }

    func openStage(url: URL, targetScreen: NSScreen? = nil, fullscreen: Bool = false) {
        if let existing = window {
            if loadedURL != url {
                loadURL(url, in: webView)
            }
            if targetScreen == nil && !fullscreen && isExternalBorderless {
                restoreWindowedMode()
            }
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)

            if let screen = targetScreen {
                routeWindow(existing, to: screen, fullscreen: fullscreen)
            } else if fullscreen && !existing.styleMask.contains(.fullScreen) {
                existing.toggleFullScreen(nil)
            }
            return
        }

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.mediaTypesRequiringUserActionForPlayback = []
        // Disable HTML5 element fullscreen inside the native Mac Stage window so web pages
        // never create an overlay window that breaks Tencent Meeting single-window screen sharing.
        config.preferences.isElementFullscreenEnabled = false
        // Prevent Reveal.js's built-in unsynced 'B'/'W' pause and 'Escape' overview shortcuts from
        // colliding with SlidePad's synchronized presentation controls, while allowing typing, dialogs,
        // and embedded iframe editors to work normally.
        let stageKeyGuardJS = """
        (function() {
          function isEditableNode(node) {
            var el = node;
            while (el) {
              var tag = (el.tagName || '').toUpperCase();
              if (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT' || !!el.isContentEditable) {
                return true;
              }
              if (tag === 'IFRAME') {
                try {
                  var doc = el.contentDocument;
                  var inner = doc && doc.activeElement;
                  if (inner) {
                    var innerTag = (inner.tagName || '').toUpperCase();
                    if (innerTag === 'INPUT' || innerTag === 'TEXTAREA' || innerTag === 'SELECT' || !!inner.isContentEditable) {
                      return true;
                    }
                  }
                } catch (_) {}
                return true;
              }
              if (el.shadowRoot && el.shadowRoot.activeElement && el.shadowRoot.activeElement !== el) {
                el = el.shadowRoot.activeElement;
                continue;
              }
              return false;
            }
            return false;
          }

          window.addEventListener('keydown', function(e) {
            if (e.metaKey || e.ctrlKey || e.altKey || e.isComposing) return;
            var k = (e.key || '').toLowerCase();
            if (k === 'b' || k === 'w') {
              if (isEditableNode(document.activeElement)) return;
              e.preventDefault();
              e.stopImmediatePropagation();
              return;
            }
            if (k === 'escape') {
              var active = document.activeElement;
              var editing = isEditableNode(active);
              var hasOpenDialog = !!document.querySelector('dialog[open]');
              if (editing || hasOpenDialog) {
                if (editing && active && typeof active.blur === 'function') {
                  var tag = (active.tagName || '').toUpperCase();
                  if (tag === 'INPUT' || tag === 'TEXTAREA' || !!active.isContentEditable) {
                    setTimeout(function() {
                      if (!e.defaultPrevented && document.activeElement === active) {
                        active.blur();
                      }
                    }, 0);
                  }
                }
                return;
              }
              e.preventDefault();
              e.stopImmediatePropagation();
            }
          }, true);
        })();
        """
        config.userContentController.addUserScript(
            WKUserScript(source: stageKeyGuardJS, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )

        let targetVisibleFrame = (targetScreen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1280, height: 720)
        let initialRect = centered16x9Frame(in: targetVisibleFrame)
        let contentBounds = NSRect(origin: .zero, size: initialRect.size)

        let wv = WKWebView(frame: contentBounds, configuration: config)
        wv.autoresizingMask = [.width, .height]
        wv.underPageBackgroundColor = Self.stageNavyColor
        loadURL(url, in: wv)
        self.webView = wv

        let container = StageHoverContainerView(frame: contentBounds)
        container.autoresizingMask = [.width, .height]
        container.wantsLayer = true
        container.layer?.backgroundColor = Self.stageNavyColor.cgColor
        container.installContentView(wv)

        container.onMouseActivity = { [weak self] location in
            self?.handleMouseActivity(at: location)
        }
        container.onMouseExitedWindow = { [weak self] in
            self?.scheduleTrafficLightHide(delay: 0.45)
        }
        let canDragWindowed: () -> Bool = { [weak self] in
            self?.isWindowedDraggable ?? false
        }
        container.topDragZone.canDrag = canDragWindowed
        container.bottomDragZone.canDrag = canDragWindowed
        container.topDragZone.onMouseActivity = { [weak self] location in
            self?.handleMouseActivity(at: location)
        }
        container.bottomDragZone.onMouseActivity = { [weak self] location in
            self?.handleMouseActivity(at: location)
        }
        self.hoverContainer = container

        let win = StageWindow(
            contentRect: initialRect,
            styleMask: Self.windowedStyleMask,
            backing: .buffered,
            defer: false
        )
        configureWindowedChrome(win)
        win.backgroundColor = Self.stageNavyColor
        win.acceptsMouseMovedEvents = true
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.canPerformModifierDrag = canDragWindowed
        win.onEscapeKey = { [weak self] in
            self?.handleEscapeFullscreenExit() ?? false
        }
        win.contentView = container
        win.setFrame(initialRect, display: false)

        self.window = win
        self.isWindowVisible = true
        self.isExternalBorderless = false
        self.isNativeFullscreen = false
        self.trafficLightsVisible = true
        self.currentScreenName = win.screen?.localizedName

        beginDisplaySleepAssertion()
        installMouseMonitor()
        installKeyMonitor()
        updateDragZonesVisibility()

        win.makeKeyAndOrderFront(nil)
        attachHoverGripPanelIfNeeded(to: win, initialAlpha: 1.0)
        scheduleTrafficLightHide(delay: Self.trafficLightFadeDelay)
        NSApp.activate(ignoringOtherApps: true)

        if let screen = targetScreen {
            routeWindow(win, to: screen, fullscreen: fullscreen)
        } else if fullscreen {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak win] in
                guard let win, !win.styleMask.contains(.fullScreen) else { return }
                win.toggleFullScreen(nil)
            }
        }
    }

    func reloadIfOpen(url: URL) {
        guard isWindowVisible, let wv = webView else { return }
        loadURL(url, in: wv, ignoreCache: true)
    }

    func sendToScreen(_ screen: NSScreen, url: URL? = nil) {
        let targetURL = url ?? loadedURL ?? ServerManager.shared.stageURL
        if let existing = window {
            if loadedURL != targetURL {
                loadURL(targetURL, in: webView)
            }
            routeWindow(existing, to: screen, fullscreen: true)
        } else {
            openStage(url: targetURL, targetScreen: screen, fullscreen: true)
        }
    }

    func sendToScreen(_ screen: NSScreen) {
        sendToScreen(screen, url: nil)
    }

    func sendToExternalScreen(url: URL) {
        let screens = NSScreen.screens
        self.availableScreens = screens
        let target = screens.first(where: { isExternalScreen($0) })
            ?? screens.first(where: { $0 != NSScreen.main })
            ?? screens.last
            ?? NSScreen.main
        if let target {
            sendToScreen(target, url: url)
        } else {
            openStage(url: url, fullscreen: true)
        }
    }

    func restoreWindowedMode(on targetScreen: NSScreen? = nil) {
        guard let win = window else { return }
        pendingExternalScreen = nil
        pendingBuiltInFullscreenScreen = nil

        if win.styleMask.contains(.fullScreen) {
            win.toggleFullScreen(nil)
            return
        }

        if isExternalBorderless {
            isExternalBorderless = false
            externalScreenID = nil
            win.level = .normal
            win.styleMask = Self.windowedStyleMask
            configureWindowedChrome(win)

            let frame: NSRect
            if let screen = targetScreen {
                frame = centered16x9Frame(in: screen.visibleFrame)
            } else if let saved = savedWindowedFrame {
                frame = saved
            } else {
                let fallbackScreen = NSScreen.main ?? NSScreen.screens.first
                frame = centered16x9Frame(in: fallbackScreen?.visibleFrame ?? NSRect(x: 100, y: 100, width: 1280, height: 720))
            }
            win.setFrame(frame, display: true)
            currentScreenName = win.screen?.localizedName
            updateDragZonesVisibility()
            win.makeKeyAndOrderFront(nil)
            attachHoverGripPanelIfNeeded(to: win, initialAlpha: 1.0)
            setTrafficLightsAlpha(1.0, animated: false)
            scheduleTrafficLightHide(delay: Self.trafficLightFadeDelay)
        }
    }

    func toggleStageFullscreen(url: URL? = nil) {
        guard let win = window else {
            openStage(url: url ?? ServerManager.shared.stageURL, fullscreen: true)
            return
        }
        if isExternalBorderless {
            restoreWindowedMode()
            return
        }
        if win.styleMask.contains(.fullScreen) {
            win.toggleFullScreen(nil)
            return
        }
        if let screen = win.screen, isExternalScreen(screen) {
            applyBorderlessExternalMode(win, on: screen)
        } else {
            win.toggleFullScreen(nil)
        }
    }

    func closeStage() {
        window?.close()
    }

    // MARK: - Routing & Multi-Screen Presentation

    private func routeWindow(_ win: StageWindow, to screen: NSScreen, fullscreen: Bool) {
        if fullscreen && isExternalScreen(screen) {
            applyBorderlessExternalMode(win, on: screen)
            return
        }

        // Built-in or windowed placement
        if isExternalBorderless {
            restoreWindowedMode(on: screen)
        }

        if win.styleMask.contains(.fullScreen) {
            if win.screen == screen {
                currentScreenName = screen.localizedName
                return
            }
            pendingBuiltInFullscreenScreen = fullscreen ? screen : nil
            win.toggleFullScreen(nil)
            return
        }

        let centered = centered16x9Frame(in: screen.visibleFrame)
        win.setFrame(centered, display: true)
        currentScreenName = screen.localizedName
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        if fullscreen {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak win] in
                guard let win, !win.styleMask.contains(.fullScreen) else { return }
                win.toggleFullScreen(nil)
            }
        }
    }

    private func applyBorderlessExternalMode(_ win: StageWindow, on screen: NSScreen) {
        if win.styleMask.contains(.fullScreen) {
            pendingExternalScreen = screen
            win.toggleFullScreen(nil)
            return
        }

        if !isExternalBorderless {
            savedWindowedFrame = win.frame
        }
        trafficLightHideTimer?.invalidate()
        trafficLightHideTimer = nil
        detachHoverGripPanel()

        // Clear aspect ratio clamp so the borderless canvas fills the exact external display frame cleanly
        win.contentAspectRatio = NSSize(width: 0, height: 0)
        win.styleMask = [.borderless]
        win.backgroundColor = Self.stageNavyColor
        // Sit just above the external display's menu bar without triggering a macOS Space transition
        win.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 1)
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        win.setFrame(screen.frame, display: true)
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        isExternalBorderless = true
        externalScreenID = screenDisplayID(screen)
        currentScreenName = screen.localizedName
        updateDragZonesVisibility()
    }

    private func configureWindowedChrome(_ win: NSWindow) {
        win.title = "SlidePad 投屏大屏 (Stage)"
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .hidden
        win.collectionBehavior = [.fullScreenPrimary]
        win.contentAspectRatio = NSSize(width: 16, height: 9)
        win.contentMinSize = NSSize(width: 640, height: 360)
    }

    private func centered16x9Frame(in visibleFrame: NSRect) -> NSRect {
        let widthFraction: CGFloat = visibleFrame.width <= 1550 ? 0.74 : 0.88
        let maxW = visibleFrame.width * widthFraction
        let maxH = visibleFrame.height * 0.88
        let w = min(1280, min(maxW, maxH * 16.0 / 9.0))
        let h = w * 9.0 / 16.0
        return NSRect(
            x: visibleFrame.midX - w / 2.0,
            y: visibleFrame.midY - h / 2.0,
            width: w,
            height: h
        )
    }

    private func loadURL(_ url: URL, in wv: WKWebView?, ignoreCache: Bool = false) {
        guard let wv else { return }
        var req = URLRequest(url: url)
        if ignoreCache {
            req.cachePolicy = .reloadIgnoringLocalCacheData
        }
        loadedURL = url
        wv.load(req)
    }

    private func handleScreenParametersChanged() {
        availableScreens = NSScreen.screens
        guard isExternalBorderless, let win = window else {
            currentScreenName = window?.screen?.localizedName
            return
        }

        if let expectedID = externalScreenID,
           let matched = availableScreens.first(where: { screenDisplayID($0) == expectedID }) {
            win.setFrame(matched.frame, display: true)
            currentScreenName = matched.localizedName
        } else {
            // External monitor was disconnected — gracefully return to 16:9 windowed mode on primary display
            restoreWindowedMode(on: NSScreen.main ?? availableScreens.first)
        }
    }

    // MARK: - Spotless Traffic-Light Auto-Hide (Tencent Meeting Window Share)

    private func installMouseMonitor() {
        removeMouseMonitor()
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] event in
            guard let self, let win = self.window, event.window === win else { return event }
            self.handleMouseActivity(at: event.locationInWindow)
            return event
        }
    }

    private func removeMouseMonitor() {
        if let monitor = localMouseMonitor {
            NSEvent.removeMonitor(monitor)
            localMouseMonitor = nil
        }
    }

    // MARK: - Native Stage Fullscreen & Escape Shortcuts

    private func installKeyMonitor() {
        removeKeyMonitor()
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handleStageKeyDown(event)
        }
    }

    private func removeKeyMonitor() {
        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
            localKeyMonitor = nil
        }
    }

    @discardableResult
    private func handleEscapeFullscreenExit() -> Bool {
        // 1. Clear synchronized black/white blank screen first before exiting fullscreen.
        if ServerManager.shared.blankMode != "none" {
            ServerManager.shared.setBlankMode("none")
            return true
        }
        guard let win = window else { return false }
        // 2. Exit external borderless presentation mode if active.
        if isExternalBorderless {
            restoreWindowedMode()
            return true
        }
        // 3. Exit native macOS fullscreen if active.
        if win.styleMask.contains(.fullScreen) {
            win.toggleFullScreen(nil)
            return true
        }
        // 4. Normal windowed mode: still consume Esc so it never leaks into Reveal.js Overview mode.
        return true
    }

    private static let isEditingTextJS = """
    (() => {
      const isEditable = (node) => {
        let el = node;
        while (el) {
          const tag = (el.tagName || '').toUpperCase();
          if (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT' || !!el.isContentEditable) {
            return true;
          }
          if (tag === 'IFRAME') {
            try {
              const doc = el.contentDocument;
              const inner = doc && doc.activeElement;
              if (inner) {
                const innerTag = (inner.tagName || '').toUpperCase();
                if (innerTag === 'INPUT' || innerTag === 'TEXTAREA' || innerTag === 'SELECT' || !!inner.isContentEditable) {
                  return true;
                }
              }
            } catch (_) {}
            return true;
          }
          if (el.shadowRoot && el.shadowRoot.activeElement && el.shadowRoot.activeElement !== el) {
            el = el.shadowRoot.activeElement;
            continue;
          }
          return false;
        }
        return false;
      };
      return isEditable(document.activeElement);
    })()
    """

    private func handleStageKeyDown(_ event: NSEvent) -> NSEvent? {
        guard let win = window, event.window === win, win.isKeyWindow else { return event }
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])

        // Esc (keyCode 53):
        // - Clear blank mode or exit borderless/native fullscreen immediately.
        // - In windowed mode, pass through to WKWebView so in-page dialogs/inputs/IME/iframes can
        //   handle Esc cleanly, while stageKeyGuardJS still blocks Esc from leaking into Reveal.js Overview.
        if event.keyCode == 53 && flags.isEmpty {
            if ServerManager.shared.blankMode != "none" || isExternalBorderless || win.styleMask.contains(.fullScreen) {
                if !event.isARepeat {
                    _ = handleEscapeFullscreenExit()
                }
                return nil
            }
            return webView != nil ? event : nil
        }

        let lowerChar = event.charactersIgnoringModifiers?.lowercased()

        // Ctrl+Cmd+F: toggle native stage fullscreen (handles both borderless external & native fullscreen)
        if lowerChar == "f" && flags == [.command, .control] {
            if !event.isARepeat {
                toggleStageFullscreen()
            }
            return nil
        }

        // Plain B / W (no Cmd/Ctrl/Option modifiers): toggle synced blackout / whiteout unless typing in HTML input
        if let char = lowerChar,
           (char == "b" || char == "w"),
           flags.intersection([.command, .control, .option]).isEmpty,
           !event.isARepeat {
            let targetMode = (char == "b") ? "black" : "white"
            if let wv = webView {
                wv.evaluateJavaScript(Self.isEditingTextJS) { result, _ in
                    let isEditingText = (result as? Bool) ?? false
                    guard !isEditingText else { return }
                    Task { @MainActor in
                        ServerManager.shared.toggleBlankMode(targetMode)
                    }
                }
                return event
            } else {
                ServerManager.shared.toggleBlankMode(targetMode)
                return nil
            }
        }

        // Plain F (no Cmd/Ctrl/Option modifiers): toggle native stage fullscreen unless typing in an HTML input/textarea
        if lowerChar == "f",
           flags.intersection([.command, .control, .option]).isEmpty,
           !event.isARepeat {
            if let wv = webView {
                wv.evaluateJavaScript(Self.isEditingTextJS) { [weak self] result, _ in
                    let isEditingText = (result as? Bool) ?? false
                    guard !isEditingText else { return }
                    Task { @MainActor [weak self] in
                        self?.toggleStageFullscreen()
                    }
                }
                return event
            } else {
                toggleStageFullscreen()
                return nil
            }
        }

        return event
    }

    private func handleMouseActivity(at locationInWindow: NSPoint) {
        guard let win = window, isWindowedDraggable else { return }
        let distFromTop = win.frame.height - locationInWindow.y
        if distFromTop >= 0 && distFromTop <= Self.topHoverZoneHeight {
            setTrafficLightsAlpha(1.0, animated: true)
            scheduleTrafficLightHide(delay: Self.trafficLightFadeDelay)
        } else if trafficLightsVisible {
            scheduleTrafficLightHide(delay: Self.trafficLightFadeDelay)
        }
    }

    private func scheduleTrafficLightHide(delay: TimeInterval) {
        trafficLightHideTimer?.invalidate()
        trafficLightHideTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.setTrafficLightsAlpha(0.0, animated: true)
            }
        }
    }

    private var isWindowedDraggable: Bool {
        guard let win = window else { return false }
        return !isExternalBorderless && !isNativeFullscreen && !win.styleMask.contains(.fullScreen)
    }

    private func updateDragZonesVisibility() {
        hoverContainer?.setDragZonesHidden(!isWindowedDraggable)
    }

    private func makeHoverGripPanel() -> NSPanel {
        let rect = NSRect(origin: .zero, size: Self.hoverGripSize)
        let panel = NSPanel(
            contentRect: rect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.sharingType = .none
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.collectionBehavior = [.transient, .ignoresCycle]
        panel.alphaValue = 0.0

        let visualEffect = NSVisualEffectView(frame: rect)
        visualEffect.autoresizingMask = [.width, .height]
        visualEffect.material = .hudWindow
        visualEffect.blendingMode = .withinWindow
        visualEffect.state = .active
        visualEffect.appearance = NSAppearance(named: .darkAqua)
        visualEffect.wantsLayer = true
        visualEffect.layer?.cornerRadius = rect.height / 2.0
        visualEffect.layer?.masksToBounds = true
        visualEffect.layer?.backgroundColor = NSColor(
            srgbRed: 15.0 / 255.0,
            green: 20.0 / 255.0,
            blue: 44.0 / 255.0,
            alpha: 0.72
        ).cgColor
        visualEffect.layer?.borderColor = NSColor.white.withAlphaComponent(0.20).cgColor
        visualEffect.layer?.borderWidth = 0.75

        let label = NSTextField(labelWithString: "⠿ 拖动窗口 · ⌘任意处拖")
        label.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        label.textColor = NSColor.white.withAlphaComponent(0.94)
        label.alignment = .center
        label.lineBreakMode = .byClipping
        label.translatesAutoresizingMaskIntoConstraints = false
        visualEffect.addSubview(label)

        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: visualEffect.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: visualEffect.centerYAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: visualEffect.leadingAnchor, constant: 6),
            label.trailingAnchor.constraint(lessThanOrEqualTo: visualEffect.trailingAnchor, constant: -6),
        ])

        panel.contentView = visualEffect
        return panel
    }

    private func repositionHoverGripPanel(for win: NSWindow) {
        guard let panel = hoverGripPanel else { return }
        let size = Self.hoverGripSize
        let origin = NSPoint(
            x: round(win.frame.midX - size.width / 2.0),
            y: round(win.frame.maxY - Self.hoverGripTopOffset - size.height / 2.0)
        )
        panel.setFrame(NSRect(origin: origin, size: size), display: false)
    }

    private func attachHoverGripPanelIfNeeded(to win: NSWindow, initialAlpha: CGFloat? = nil) {
        guard !isExternalBorderless, !isNativeFullscreen, !win.styleMask.contains(.fullScreen) else {
            detachHoverGripPanel()
            return
        }
        let panel = hoverGripPanel ?? makeHoverGripPanel()
        hoverGripPanel = panel
        repositionHoverGripPanel(for: win)
        if panel.parent !== win {
            panel.alphaValue = initialAlpha ?? (trafficLightsVisible ? 1.0 : 0.0)
            win.addChildWindow(panel, ordered: .above)
        }
    }

    private func detachHoverGripPanel(close: Bool = false) {
        guard let panel = hoverGripPanel else { return }
        if let parent = panel.parent {
            parent.removeChildWindow(panel)
        }
        panel.alphaValue = 0.0
        panel.orderOut(nil)
        if close {
            panel.close()
            hoverGripPanel = nil
        }
    }

    private func setTrafficLightsAlpha(_ alpha: CGFloat, animated: Bool) {
        guard let win = window, !isExternalBorderless, !isNativeFullscreen, !win.styleMask.contains(.fullScreen) else { return }
        let buttons: [NSButton] = [
            win.standardWindowButton(.closeButton),
            win.standardWindowButton(.miniaturizeButton),
            win.standardWindowButton(.zoomButton),
        ].compactMap { $0 }

        let targetVisible = alpha > 0.01
        if animated && targetVisible == trafficLightsVisible {
            return
        }
        trafficLightsVisible = targetVisible

        if targetVisible {
            attachHoverGripPanelIfNeeded(to: win, initialAlpha: animated ? 0.0 : alpha)
            repositionHoverGripPanel(for: win)
        }
        let panel = hoverGripPanel

        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = targetVisible ? 0.18 : 0.25
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                for button in buttons {
                    button.animator().alphaValue = alpha
                }
                panel?.animator().alphaValue = alpha
            }
        } else {
            for button in buttons {
                button.alphaValue = alpha
            }
            panel?.alphaValue = alpha
        }
    }

    // MARK: - Display Idle Sleep Prevention

    private func beginDisplaySleepAssertion() {
        guard sleepAssertion == nil else { return }
        sleepAssertion = ProcessInfo.processInfo.beginActivity(
            options: .idleDisplaySleepDisabled,
            reason: "SlidePad Stage Presenting"
        )
    }

    private func endDisplaySleepAssertion() {
        if let assertion = sleepAssertion {
            ProcessInfo.processInfo.endActivity(assertion)
            sleepAssertion = nil
        }
    }

    // MARK: - NSWindowDelegate

    func windowWillEnterFullScreen(_ notification: Notification) {
        isNativeFullscreen = true
        trafficLightHideTimer?.invalidate()
        trafficLightHideTimer = nil
        detachHoverGripPanel()
        updateDragZonesVisibility()
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        isNativeFullscreen = true
        detachHoverGripPanel()
        updateDragZonesVisibility()
        currentScreenName = window?.screen?.localizedName
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        isNativeFullscreen = false
        guard let win = window else { return }
        if let extScreen = pendingExternalScreen {
            pendingExternalScreen = nil
            applyBorderlessExternalMode(win, on: extScreen)
            return
        }
        if let builtInScreen = pendingBuiltInFullscreenScreen {
            pendingBuiltInFullscreenScreen = nil
            routeWindow(win, to: builtInScreen, fullscreen: true)
            return
        }
        updateDragZonesVisibility()
        attachHoverGripPanelIfNeeded(to: win, initialAlpha: 1.0)
        setTrafficLightsAlpha(1.0, animated: false)
        scheduleTrafficLightHide(delay: Self.trafficLightFadeDelay)
    }

    func windowDidResize(_ notification: Notification) {
        if let win = window, isWindowedDraggable {
            repositionHoverGripPanel(for: win)
        }
    }

    func windowDidMove(_ notification: Notification) {
        if let win = window, isWindowedDraggable {
            repositionHoverGripPanel(for: win)
        }
    }

    func windowDidChangeScreen(_ notification: Notification) {
        if !isExternalBorderless {
            currentScreenName = window?.screen?.localizedName
            if let win = window, isWindowedDraggable {
                repositionHoverGripPanel(for: win)
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        trafficLightHideTimer?.invalidate()
        trafficLightHideTimer = nil
        detachHoverGripPanel(close: true)
        removeMouseMonitor()
        removeKeyMonitor()
        endDisplaySleepAssertion()

        isWindowVisible = false
        isExternalBorderless = false
        isNativeFullscreen = false
        externalScreenID = nil
        pendingExternalScreen = nil
        pendingBuiltInFullscreenScreen = nil
        currentScreenName = nil
        loadedURL = nil

        webView?.loadHTMLString("", baseURL: nil)
        webView = nil
        hoverContainer = nil
        window = nil
    }
}
