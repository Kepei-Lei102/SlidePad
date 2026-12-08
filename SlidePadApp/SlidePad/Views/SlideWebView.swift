import Combine
import SwiftUI
import WebKit

/// Weak proxy breaking the `WKUserContentController -> WKScriptMessageHandler` retain cycle.
private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var delegate: WKScriptMessageHandler?

    init(_ delegate: WKScriptMessageHandler) {
        self.delegate = delegate
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}

/// Native WKWebView host for Reveal.js / HTML slides (Reveal.js / HTML decks).
/// - Permanently mounted (never destroyed when toggling Scratchpad!)
/// - Bridges Reveal.js slide state, `availableRoutes()`, `.reveal .slides` viewport rect,
///   and interactive DOM events (`click`, debounced `input`, `change`, `media`)
/// - Queues pending `setState` until Reveal is ready (both iPad and External HDMI Stage!)
/// - Replays `dom_event` on External HDMI Stage (`isStage: true`) and auto-recovers from WebContent crashes.
struct SlideWebView: UIViewRepresentable {
    let url: URL
    let isStage: Bool
    @ObservedObject var store: PresentationStore

    func makeCoordinator() -> Coordinator {
        Coordinator(store: store, isStage: isStage)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []

        let ucc = WKUserContentController()
        let scriptSource = isStage ? Self.stageReplayJS : Self.presenterBridgeJS
        if !isStage {
            ucc.add(WeakScriptMessageHandler(context.coordinator), name: "slidepad")
        }
        let bridgeScript = WKUserScript(
            source: scriptSource,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
        ucc.addUserScript(bridgeScript)
        config.userContentController = ucc

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = UIColor(red: 0x15/255.0, green: 0x1B/255.0, blue: 0x3C/255.0, alpha: 1)
        context.coordinator.lockScrollViewZoom(on: webView)
        webView.isUserInteractionEnabled = !isStage
        webView.navigationDelegate = context.coordinator

        context.coordinator.attach(webView: webView)
        context.coordinator.loadedURL = url
        context.coordinator.lastReloadToken = store.slideReloadToken
        context.coordinator.loadSlide(url: url, in: webView)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        if context.coordinator.loadedURL != url || context.coordinator.lastReloadToken != store.slideReloadToken {
            context.coordinator.loadedURL = url
            context.coordinator.lastReloadToken = store.slideReloadToken
            context.coordinator.resetLoadedState()
            context.coordinator.loadSlide(url: url, in: webView)
        }
        if isStage {
            context.coordinator.applyStageRevealState(store.revealState)
        }
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.navigationDelegate = nil
        webView.scrollView.delegate = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "slidepad")
        webView.configuration.userContentController.removeAllUserScripts()
        coordinator.cleanup()
    }

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate, UIScrollViewDelegate {
        let store: PresentationStore
        let isStage: Bool
        weak var webView: WKWebView?
        var loadedURL: URL?
        var lastReloadToken: UInt64 = 0

        private var commandCancellable: AnyCancellable?
        private var stageDomCancellable: AnyCancellable?
        private var lastStageState: RevealStateModel?
        private var isDocumentLoaded = false
        private var hasReceivedDomReady = false
        private var hasReceivedRevealReady = false
        private var hasCommitted = false
        private var slowLoadTask: Task<Void, Never>?
        private var revealCheckTask: Task<Void, Never>?

        init(store: PresentationStore, isStage: Bool) {
            self.store = store
            self.isStage = isStage
        }

        func lockScrollViewZoom(on webView: WKWebView) {
            let sv = webView.scrollView
            sv.delegate = self
            sv.isScrollEnabled = false
            sv.bounces = false
            sv.bouncesZoom = false
            sv.minimumZoomScale = 1.0
            sv.maximumZoomScale = 1.0
            if abs(sv.zoomScale - 1.0) > 0.001 {
                sv.zoomScale = 1.0
            }
            sv.pinchGestureRecognizer?.isEnabled = false
            sv.panGestureRecognizer.isEnabled = false
            sv.contentInsetAdjustmentBehavior = .never
        }

        // MARK: - UIScrollViewDelegate

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            nil
        }

        func attach(webView: WKWebView) {
            self.webView = webView
            if !isStage {
                commandCancellable = store.webCommandSubject.sink { [weak self] cmd in
                    self?.execute(cmd)
                }
            } else {
                stageDomCancellable = store.stageDomEventSubject.sink { [weak self] payload in
                    self?.replayDomEventOnStage(payload)
                }
            }
        }

        func loadSlide(url: URL, in webView: WKWebView) {
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
            req.cachePolicy = .reloadIgnoringLocalCacheData
            if !isStage {
                startLoadWatchdog()
                Task { @MainActor [weak self] in
                    self?.store.slideLoadPhase = .loading
                }
            }
            webView.load(req)
        }

        func resetLoadedState() {
            isDocumentLoaded = false
            hasReceivedDomReady = false
            hasReceivedRevealReady = false
            hasCommitted = false
            lastStageState = nil
            slowLoadTask?.cancel()
            slowLoadTask = nil
            revealCheckTask?.cancel()
            revealCheckTask = nil
        }

        func cleanup() {
            slowLoadTask?.cancel()
            slowLoadTask = nil
            revealCheckTask?.cancel()
            revealCheckTask = nil
            commandCancellable?.cancel()
            commandCancellable = nil
            stageDomCancellable?.cancel()
            stageDomCancellable = nil
            webView = nil
        }

        private func startLoadWatchdog() {
            slowLoadTask?.cancel()
            slowLoadTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 7_000_000_000)
                guard !Task.isCancelled, let self, !self.isStage else { return }
                guard !self.isDocumentLoaded && !self.hasReceivedDomReady && !self.hasReceivedRevealReady else { return }
                if self.hasCommitted {
                    self.store.slideLoadPhase = .slowWarning(
                        "课件 HTML 已收到，但正在等待外部样式/脚本（如 cdnjs.cloudflare.com / jsdelivr）响应，校园网可能屏蔽了外网 CDN。"
                    )
                } else if let relayErr = self.store.p2pClient.lastRelayError, self.store.isUsingP2PTunnel {
                    self.store.slideLoadPhase = .slowWarning("点对点直连等待响应：\(relayErr)")
                } else {
                    self.store.slideLoadPhase = .slowWarning("正在等待 Mac 端返回课件数据，请确认 SlidePad Mac 正在运行…")
                }
            }
        }

        func applyStageRevealState(_ rev: RevealStateModel, force: Bool = false) {
            guard force || lastStageState != rev else { return }
            lastStageState = rev
            let js = "window.__spApplyState && window.__spApplyState({indexh:\(rev.indexh),indexv:\(rev.indexv),indexf:\(rev.indexf),overview:\(rev.overview ? "true" : "false")});"
            webView?.evaluateJavaScript(js, completionHandler: nil)
        }

        private func replayDomEventOnStage(_ payload: DomEventPayload) {
            guard let webView else { return }
            var dict: [String: Any] = [
                "event": payload.event,
                "selector": payload.selector,
            ]
            if let v = payload.value { dict["value"] = v }
            if let a = payload.action { dict["action"] = a }
            if let t = payload.currentTime { dict["currentTime"] = t }
            guard let data = try? JSONSerialization.data(withJSONObject: dict),
                  let json = String(data: data, encoding: .utf8) else { return }
            let js = "window.__spReplayDom && window.__spReplayDom(\(json));"
            webView.evaluateJavaScript(js, completionHandler: nil)
        }

        private func execute(_ cmd: PresentationStore.WebViewCommand) {
            guard let webView else { return }
            switch cmd {
            case .left:
                let js = """
                (function(){
                  if (window.Reveal) {
                    if (Reveal.prevFragment && Reveal.prevFragment()) return;
                    if (Reveal.left) { Reveal.left(); return; }
                  }
                  document.dispatchEvent(new KeyboardEvent('keydown', {key:'ArrowLeft', code:'ArrowLeft', keyCode:37, bubbles:true}));
                })();
                """
                webView.evaluateJavaScript(js, completionHandler: nil)
            case .right:
                let js = """
                (function(){
                  if (window.Reveal) {
                    if (Reveal.nextFragment && Reveal.nextFragment()) return;
                    if (Reveal.right) { Reveal.right(); return; }
                  }
                  document.dispatchEvent(new KeyboardEvent('keydown', {key:'ArrowRight', code:'ArrowRight', keyCode:39, bubbles:true}));
                })();
                """
                webView.evaluateJavaScript(js, completionHandler: nil)
            case .up:
                let js = """
                (function(){
                  if (window.Reveal && Reveal.up) { Reveal.up(); return; }
                  document.dispatchEvent(new KeyboardEvent('keydown', {key:'ArrowUp', code:'ArrowUp', keyCode:38, bubbles:true}));
                })();
                """
                webView.evaluateJavaScript(js, completionHandler: nil)
            case .down:
                let js = """
                (function(){
                  if (window.Reveal && Reveal.down) { Reveal.down(); return; }
                  document.dispatchEvent(new KeyboardEvent('keydown', {key:'ArrowDown', code:'ArrowDown', keyCode:40, bubbles:true}));
                })();
                """
                webView.evaluateJavaScript(js, completionHandler: nil)
            case .setState(let rev):
                let js = "window.__spApplyState && window.__spApplyState({indexh:\(rev.indexh),indexv:\(rev.indexv),indexf:\(rev.indexf),overview:\(rev.overview ? "true" : "false")});"
                webView.evaluateJavaScript(js, completionHandler: nil)
            case .setZoomLock(let locked):
                let js = "window.__spSetZoomLock && window.__spSetZoomLock(\(locked ? "true" : "false"));"
                webView.evaluateJavaScript(js, completionHandler: nil)
            }
        }

        // MARK: - WKNavigationDelegate

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            isDocumentLoaded = false
            hasCommitted = false
            hasReceivedDomReady = false
            hasReceivedRevealReady = false
            if !isStage {
                startLoadWatchdog()
                Task { @MainActor [weak self] in
                    self?.store.slideLoadPhase = .loading
                }
            }
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            hasCommitted = true
            lockScrollViewZoom(on: webView)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            isDocumentLoaded = true
            lockScrollViewZoom(on: webView)
            slowLoadTask?.cancel()
            slowLoadTask = nil

            Task { @MainActor [weak self] in
                guard let self else { return }
                let rev = self.store.revealState
                if self.isStage {
                    self.applyStageRevealState(rev, force: true)
                } else {
                    if case .failed = self.store.slideLoadPhase {
                        // Keep explicit failure state if already flagged
                    } else {
                        self.store.slideLoadPhase = .loaded
                    }
                    if self.store.isViewportZoomed {
                        self.execute(.setZoomLock(true))
                    }
                    if !self.hasReceivedRevealReady {
                        if rev.indexh > 0 || rev.indexv > 0 || rev.indexf >= 0 || rev.overview {
                            self.execute(.setState(rev))
                        }
                        self.scheduleRevealHealthCheck(in: webView)
                    }
                }
            }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            handleNavigationError(error)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            handleNavigationError(error)
        }

        private func handleNavigationError(_ error: Error) {
            let nsErr = error as NSError
            if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                return
            }
            slowLoadTask?.cancel()
            slowLoadTask = nil
            revealCheckTask?.cancel()
            revealCheckTask = nil
            guard !isStage else { return }

            let detail: String
            if store.isUsingP2PTunnel, let relayErr = store.p2pClient.lastRelayError, !relayErr.isEmpty {
                detail = "\(error.localizedDescription)\n（\(relayErr)）"
            } else {
                detail = error.localizedDescription
            }
            Task { @MainActor [weak self] in
                self?.store.slideLoadPhase = .failed("课件加载失败：\(detail)")
            }
        }

        private func scheduleRevealHealthCheck(in webView: WKWebView) {
            revealCheckTask?.cancel()
            revealCheckTask = Task { @MainActor [weak self, weak webView] in
                try? await Task.sleep(nanoseconds: 1_800_000_000)
                guard !Task.isCancelled, let self, let webView, !self.hasReceivedRevealReady else { return }
                let js = "Boolean(document.querySelector('.reveal')) && (typeof window.Reveal === 'undefined')"
                let result = try? await webView.evaluateJavaScript(js)
                guard !Task.isCancelled, !self.hasReceivedRevealReady,
                      let isMissingReveal = result as? Bool, isMissingReveal else { return }
                self.store.slideLoadPhase = .failed(
                    "Reveal.js 课件引擎未能加载（当前校园网可能拦截了 cdnjs.cloudflare.com，请在 Mac 端内置本地 Reveal 资源或开启网络访问）。"
                )
            }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            isDocumentLoaded = false
            hasCommitted = false
            hasReceivedDomReady = false
            hasReceivedRevealReady = false
            if let url = loadedURL {
                loadSlide(url: url, in: webView)
            } else {
                webView.reload()
            }
        }

        // MARK: - WKScriptMessageHandler

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let dict = message.body as? [String: Any],
                  let type = dict["type"] as? String else { return }
            Task { @MainActor in
                switch type {
                case "dom_ready":
                    self.hasReceivedDomReady = true
                    self.slowLoadTask?.cancel()
                    self.slowLoadTask = nil
                    if !self.isStage {
                        if case .failed = self.store.slideLoadPhase {
                            // Keep explicit failure state if already flagged
                        } else if self.store.slideLoadPhase != .loaded {
                            self.store.slideLoadPhase = .loaded
                        }
                        if !self.hasReceivedRevealReady, let webView = self.webView {
                            self.scheduleRevealHealthCheck(in: webView)
                        }
                    }

                case "reveal":
                    self.hasReceivedDomReady = true
                    self.hasReceivedRevealReady = true
                    self.slowLoadTask?.cancel()
                    self.slowLoadTask = nil
                    self.revealCheckTask?.cancel()
                    self.revealCheckTask = nil
                    if !self.isStage && self.store.slideLoadPhase != .loaded {
                        self.store.slideLoadPhase = .loaded
                    }
                    let rev = RevealStateModel(
                        indexh: dict["indexh"] as? Int ?? 0,
                        indexv: dict["indexv"] as? Int ?? 0,
                        indexf: dict["indexf"] as? Int ?? -1,
                        overview: dict["overview"] as? Bool ?? false
                    )
                    var routes: RevealRoutes?
                    if let r = dict["routes"] as? [String: Any] {
                        routes = RevealRoutes(
                            left: r["left"] as? Bool ?? false,
                            right: r["right"] as? Bool ?? false,
                            up: r["up"] as? Bool ?? false,
                            down: r["down"] as? Bool ?? false,
                            total: dict["total"] as? Int ?? 0
                        )
                    }
                    self.store.handleRevealChangeFromWeb(rev, routes: routes)

                case "slide_rect":
                    if let l = dict["left"] as? Double,
                       let t = dict["top"] as? Double,
                       let w = dict["width"] as? Double,
                       let h = dict["height"] as? Double {
                        self.store.handleSlideViewportRectFromWeb(
                            NormalizedSlideRect(left: CGFloat(l), top: CGFloat(t), width: CGFloat(w), height: CGFloat(h))
                        )
                    }

                case "dom":
                    self.store.handleDomEventFromWeb(
                        event: dict["event"] as? String ?? "click",
                        selector: dict["selector"] as? String ?? "",
                        value: dict["value"] as? String,
                        action: dict["action"] as? String,
                        currentTime: dict["currentTime"] as? Double
                    )

                default:
                    break
                }
            }
        }
    }

    // MARK: - Presenter Bridge JS (iPad)

    private static let presenterBridgeJS = """
    (function(){
      if (window.__SP_NATIVE_BRIDGE__) return;
      window.__SP_NATIVE_BRIDGE__ = true;
      window.__spPendingState = null;
      window.__spSuppress = false;
      window.__spSuppressTimer = null;
      window.__spZoomLocked = false;

      // 1. Force non-scalable viewport meta so WebKit never re-enables internal page zoom.
      function enforceNoZoomViewport(){
        try {
          var content = 'width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no';
          var meta = document.querySelector('meta[name="viewport"]');
          if (meta) {
            if (meta.getAttribute('content') !== content) meta.setAttribute('content', content);
          } else if (document.head) {
            meta = document.createElement('meta');
            meta.name = 'viewport';
            meta.content = content;
            document.head.appendChild(meta);
          }
        } catch(e){}
      }
      enforceNoZoomViewport();
      document.addEventListener('DOMContentLoaded', enforceNoZoomViewport, { once: true });

      // 2. Capture-phase multi-touch guards so 2-finger pinch/pan immediately aborts any
      //    Reveal.js finger-#1 swipe tracking and never flips slides on staggered finger lift!
      var multiTouchActive = false;
      var multiTouchLockUntil = 0;

      function cancelRevealTouch(){
        try {
          var revEl = document.querySelector('.reveal');
          if (revEl) {
            revEl.dispatchEvent(new Event('touchcancel', { bubbles: true }));
          }
        } catch(e){}
      }

      window.addEventListener('touchstart', function(e){
        if (e.touches && e.touches.length >= 2) {
          multiTouchActive = true;
          multiTouchLockUntil = performance.now() + 550;
          e.stopImmediatePropagation();
          e.preventDefault();
          cancelRevealTouch();
          return;
        }
        if (multiTouchActive || performance.now() < multiTouchLockUntil) {
          e.stopImmediatePropagation();
          e.preventDefault();
        }
      }, { capture: true, passive: false });

      window.addEventListener('touchmove', function(e){
        if (e.touches && e.touches.length >= 2) {
          multiTouchActive = true;
          multiTouchLockUntil = performance.now() + 550;
          e.stopImmediatePropagation();
          e.preventDefault();
          cancelRevealTouch();
          return;
        }
        if (multiTouchActive || performance.now() < multiTouchLockUntil) {
          e.stopImmediatePropagation();
          e.preventDefault();
        }
      }, { capture: true, passive: false });

      window.addEventListener('touchend', function(e){
        var remaining = e.touches ? e.touches.length : 0;
        if (multiTouchActive || performance.now() < multiTouchLockUntil) {
          e.stopImmediatePropagation();
          e.preventDefault();
          if (remaining === 0) {
            multiTouchActive = false;
            multiTouchLockUntil = Math.max(multiTouchLockUntil, performance.now() + 450);
          } else {
            multiTouchLockUntil = performance.now() + 450;
          }
        }
      }, { capture: true, passive: false });

      window.addEventListener('touchcancel', function(e){
        if (!e.isTrusted) return;
        var remaining = e.touches ? e.touches.length : 0;
        if (multiTouchActive && remaining === 0) {
          multiTouchActive = false;
          multiTouchLockUntil = Math.max(multiTouchLockUntil, performance.now() + 450);
        }
      }, { capture: true, passive: false });

      // 3. Explicit Reveal touch lock driven by native Swift pinch-zoom state.
      window.__spSetZoomLock = function(locked){
        window.__spZoomLocked = !!locked;
        if (window.__spZoomLocked) {
          cancelRevealTouch();
        }
        try {
          if (window.Reveal && Reveal.configure) {
            Reveal.configure({ touch: !window.__spZoomLocked });
          }
        } catch(e){}
      };

      function post(m){ try{ window.webkit.messageHandlers.slidepad.postMessage(m); }catch(e){} }

      var domReadySent = false;
      function notifyDomReady(){
        if (domReadySent) return;
        domReadySent = true;
        post({type: 'dom_ready'});
      }
      if (document.readyState !== 'loading') {
        notifyDomReady();
      } else {
        document.addEventListener('DOMContentLoaded', notifyDomReady, { once: true });
        window.addEventListener('load', notifyDomReady, { once: true });
      }

      function cssPath(el){
        if (!el || el === document.body) return '';
        if (el.id && document.querySelectorAll('#' + CSS.escape(el.id)).length === 1) return '#' + CSS.escape(el.id);
        var parts = [], node = el;
        while (node && node.nodeType === 1 && node !== document.body) {
          if (node.id && document.querySelectorAll('#' + CSS.escape(node.id)).length === 1) {
            parts.unshift('#' + CSS.escape(node.id)); break;
          }
          var tag = node.tagName.toLowerCase(), idx = 1, sib = node.previousElementSibling;
          while (sib) { if (sib.tagName === node.tagName) idx++; sib = sib.previousElementSibling; }
          parts.unshift(tag + ':nth-of-type(' + idx + ')');
          node = node.parentElement;
        }
        return parts.join(' > ');
      }

      function emitSlideRect(){
        var vw = window.innerWidth || 1, vh = window.innerHeight || 1;
        var el = document.querySelector('.reveal .slides');
        if (el) {
          var r = el.getBoundingClientRect();
          if (r.width > 50 && r.height > 50) {
            post({
              type: 'slide_rect',
              left: r.left / vw,
              top: r.top / vh,
              width: r.width / vw,
              height: r.height / vh
            });
            return;
          }
        }
        post({type:'slide_rect', left:0, top:0, width:1, height:1});
      }

      window.__spApplyState = function(rev){
        if (!rev) return;
        if (!window.Reveal || (Reveal.isReady && !Reveal.isReady())) {
          window.__spPendingState = rev;
          return;
        }
        if (window.__spSuppressTimer) {
          clearTimeout(window.__spSuppressTimer);
          window.__spSuppressTimer = null;
        }
        window.__spSuppress = true;
        try {
          var cur = Reveal.getState ? Reveal.getState() : null;
          if (!cur || cur.indexh !== rev.indexh || cur.indexv !== rev.indexv || (cur.indexf ?? -1) !== rev.indexf || !!cur.overview !== !!rev.overview) {
            Reveal.setState(rev);
          }
        } catch(e){}
        window.__spSuppressTimer = setTimeout(function(){
          window.__spSuppress = false;
          window.__spSuppressTimer = null;
          emitReveal(true);
        }, 90);
      };

      var lastRoutesKey = '';
      function computeRoutes(){
        var r = (window.Reveal && Reveal.availableRoutes) ? Reveal.availableRoutes() : {left:false, right:false, up:false, down:false};
        var f = (window.Reveal && Reveal.availableFragments) ? Reveal.availableFragments() : null;
        var curSlide = document.querySelector('.reveal .slides section.present:not(.stack)') || document.querySelector('.reveal .slides section.present');
        var hasPrevFrag = f ? !!f.prev : (curSlide ? !!curSlide.querySelector('.fragment.visible') : false);
        var hasNextFrag = f ? !!f.next : (curSlide ? !!curSlide.querySelector('.fragment:not(.visible)') : false);
        return {
          left: !!(r.left || hasPrevFrag),
          right: !!(r.right || hasNextFrag),
          up: !!r.up,
          down: !!r.down
        };
      }

      function emitReveal(forceRoutesOnly){
        if (!window.Reveal || !Reveal.getState) return;
        if (window.__spSuppress && !forceRoutesOnly) return;
        try {
          var s = Reveal.getState();
          var total = Reveal.getTotalSlides ? Reveal.getTotalSlides() : 0;
          var routes = computeRoutes();
          lastRoutesKey = [routes.left, routes.right, routes.up, routes.down].join(',');
          post({
            type: 'reveal',
            indexh: s.indexh || 0,
            indexv: s.indexv || 0,
            indexf: (s.indexf == null ? -1 : s.indexf),
            overview: !!s.overview,
            routes: routes,
            total: total
          });
        } catch(e){}
        emitSlideRect();
      }

      var slidesObserved = false;
      var revealObserved = false;
      function observeSlidesEl(){
        if (!window.ResizeObserver) return;
        if (!slidesObserved) {
          var slidesEl = document.querySelector('.reveal .slides');
          if (slidesEl) {
            slidesObserved = true;
            try {
              new ResizeObserver(function(){ emitSlideRect(); }).observe(slidesEl);
            } catch(e){}
          }
        }
        if (!revealObserved) {
          var revealEl = document.querySelector('.reveal');
          if (revealEl) {
            revealObserved = true;
            try {
              new ResizeObserver(function(){ emitSlideRect(); }).observe(revealEl);
            } catch(e){}
          }
        }
      }

      var revealBound = false;
      var revealReadyFired = false;
      function bindReveal(){
        if (revealBound) return;
        if (!window.Reveal || !Reveal.on) { setTimeout(bindReveal, 60); return; }
        revealBound = true;
        var onReady = function(){
          if (revealReadyFired) return;
          revealReadyFired = true;
          notifyDomReady();
          enforceNoZoomViewport();
          if (window.__spZoomLocked && window.Reveal && Reveal.configure) {
            try { Reveal.configure({ touch: false }); } catch(e){}
          }
          if (window.__spPendingState) {
            var p = window.__spPendingState;
            window.__spPendingState = null;
            window.__spApplyState(p);
          } else {
            emitReveal(false);
          }
          emitSlideRect();
          observeSlidesEl();
          setTimeout(function(){
            var cur = computeRoutes();
            var key = [cur.left, cur.right, cur.up, cur.down].join(',');
            if (key !== lastRoutesKey) {
              emitReveal(true);
            }
          }, 150);
        };
        Reveal.on('ready', onReady);
        Reveal.on('slidechanged', function(){ emitReveal(false); });
        Reveal.on('fragmentshown', function(){ emitReveal(false); });
        Reveal.on('fragmenthidden', function(){ emitReveal(false); });
        Reveal.on('overviewshown', function(){ emitReveal(false); });
        Reveal.on('overviewhidden', function(){ emitReveal(false); });
        Reveal.on('resize', emitSlideRect);

        if (Reveal.isReady && Reveal.isReady()) {
          onReady();
        }
        document.addEventListener('DOMContentLoaded', function(){
          if (!revealReadyFired && window.Reveal && Reveal.isReady && Reveal.isReady()) {
            onReady();
          }
        }, { once: true });
        observeSlidesEl();
      }
      bindReveal();
      window.addEventListener('resize', emitSlideRect);

      // Click sync (ignoring pen touches & Reveal built-in controls)
      document.addEventListener('click', function(ev){
        if (ev.pointerType === 'pen') return;
        var t = ev.target;
        if (!t || (t.closest && t.closest('.reveal .controls, .reveal .progress, #fs-btn'))) return;
        var el = (t.closest && t.closest('button, a, summary, input, label, select, [onclick], .click, .run, .fd-btn, .g-b, .g-skip, .g-sub, .pyrun, .pylock, .pbtn, .hot, .lamp, .pane, .no, .fold, .fix, .sq')) || t;
        var sel = cssPath(el);
        if (sel) post({type:'dom', event:'click', selector:sel});
      }, true);

      // Debounced input & immediate change sync (sliders, Python textareas, selects, checkboxes)
      var inputTimers = {};
      document.addEventListener('input', function(ev){
        var el = ev.target;
        if (!el || !el.matches || !el.matches('input, textarea, select')) return;
        var sel = cssPath(el);
        if (!sel) return;
        var val = (el.type === 'checkbox' || el.type === 'radio') ? (el.checked ? 'true' : 'false') : String(el.value);
        if (inputTimers[sel]) clearTimeout(inputTimers[sel]);
        inputTimers[sel] = setTimeout(function(){
          delete inputTimers[sel];
          post({type:'dom', event:'input', selector:sel, value:val});
        }, 120);
      }, true);

      document.addEventListener('change', function(ev){
        var el = ev.target;
        if (!el || !el.matches || !el.matches('input, textarea, select')) return;
        var sel = cssPath(el);
        if (!sel) return;
        var val = (el.type === 'checkbox' || el.type === 'radio') ? (el.checked ? 'true' : 'false') : String(el.value);
        post({type:'dom', event:'change', selector:sel, value:val});
      }, true);

      ['play','pause','seeked'].forEach(function(evt){
        document.addEventListener(evt, function(ev){
          var el = ev.target;
          if (!el || !el.matches || !el.matches('video, audio')) return;
          var sel = cssPath(el);
          if (sel) post({type:'dom', event:'media', action:evt, selector:sel, currentTime:el.currentTime||0});
        }, true);
      });
    })();
    """

    // MARK: - External HDMI Stage Replay JS (`isStage: true`)

    private static let stageReplayJS = """
    (function(){
      if (window.__SP_STAGE_REPLAY__) return;
      window.__SP_STAGE_REPLAY__ = true;
      window.__spPendingState = null;

      window.__spApplyState = function(rev){
        if (!rev) return;
        if (!window.Reveal || (Reveal.isReady && !Reveal.isReady())) {
          window.__spPendingState = rev;
          return;
        }
        try {
          var cur = Reveal.getState ? Reveal.getState() : null;
          if (!cur || cur.indexh !== rev.indexh || cur.indexv !== rev.indexv || (cur.indexf ?? -1) !== rev.indexf || !!cur.overview !== !!rev.overview) {
            Reveal.setState(rev);
          }
        } catch(e){}
      };

      window.__spReplayDom = function(msg){
        if (!msg || !msg.selector) return;
        try {
          var el = document.querySelector(msg.selector);
          if (!el) return;
          if (msg.event === 'click') {
            el.click();
          } else if (msg.event === 'input' || msg.event === 'change') {
            if (el.type === 'checkbox' || el.type === 'radio') {
              el.checked = (msg.value === 'true');
            } else if (msg.value != null) {
              el.value = msg.value;
            }
            el.dispatchEvent(new Event(msg.event, {bubbles:true}));
          } else if (msg.event === 'media') {
            if (typeof msg.currentTime === 'number' && Math.abs((el.currentTime || 0) - msg.currentTime) > 0.35) {
              el.currentTime = msg.currentTime;
            }
            if (msg.action === 'play') { el.play().catch(function(){}); }
            else if (msg.action === 'pause') { el.pause(); }
          }
        } catch(e){}
      };

      function bindStageReady(){
        if (!window.Reveal || !Reveal.on) { setTimeout(bindStageReady, 60); return; }
        var flush = function(){
          if (window.__spPendingState) {
            var p = window.__spPendingState;
            window.__spPendingState = null;
            window.__spApplyState(p);
          }
        };
        Reveal.on('ready', flush);
        if (Reveal.isReady && Reveal.isReady()) flush();
      }
      bindStageReady();
    })();
    """
}
