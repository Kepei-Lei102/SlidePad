/* SlidePad Overlay Engine — HiDPI 4K Vector Ink, Apple Pencil/Finger Separation,
 * Multi-page Scratchpad, Laser Pointer, Reveal.js & Interactive DOM Sync.
 */
(function () {
  "use strict";

  if (window.__SLIDEPAD_LOADED__) return;
  window.__SLIDEPAD_LOADED__ = true;

  const LOGICAL_W = 1280;
  const LOGICAL_H = 720;

  const urlParams = new URLSearchParams(window.location.search);
  const IS_PDF_STAGE = window.__SLIDEPAD_PDF_STAGE__ === true;
  const HOST_PARAM = (urlParams.get("host") || "").trim();
  const TOKEN_PARAM = (urlParams.get("token") || "").trim();
  const IS_MAC_APP = HOST_PARAM === "macapp";
  const isTouchTablet =
    /iPad|iPhone|iPod/i.test(navigator.userAgent) ||
    (navigator.platform === "MacIntel" && navigator.maxTouchPoints > 1);

  const ROLE = IS_PDF_STAGE
    ? "stage"
    : (urlParams.get("role") || (isTouchTablet ? "pad" : "stage")).toLowerCase();
  if (ROLE === "native") return; // Managed natively by SlidePad iPadOS Swift App
  const IS_PAD = ROLE === "pad";
  const IS_STAGE = ROLE === "stage";

  // Extract deck path relative to /slides/ (or ?file=... in PDF Stage mode)
  const pathname = decodeURIComponent(window.location.pathname);
  let deckPath = "";
  if (IS_PDF_STAGE) {
    const rawFile = (urlParams.get("file") || "").trim();
    deckPath = rawFile.startsWith("/slides/")
      ? rawFile.slice("/slides/".length).replace(/^\/+/, "")
      : rawFile.replace(/^\/+/, "");
  } else {
    deckPath = pathname.startsWith("/slides/") ? pathname.slice("/slides/".length) : pathname.replace(/^\/+/, "");
  }

  // Preserve non-role/non-host/non-token query params (e.g. aud=al / aud=ig) in canonical sorted order
  const extraParams = new URLSearchParams(window.location.search);
  extraParams.delete("role");
  extraParams.delete("host");
  extraParams.delete("token");
  if (IS_PDF_STAGE) extraParams.delete("file");
  extraParams.sort();
  const deckQuery = extraParams.toString();
  const stateKey = deckQuery ? `${deckPath}?${deckQuery}` : deckPath;

  function encodeDeckPath(path) {
    return String(path || "")
      .replace(/^\/+/, "")
      .split("/")
      .map((seg) => encodeURIComponent(seg))
      .join("/");
  }

  const TWO_PT_TOOLS = new Set([
    "arrow",
    "rect",
    "line",
    "dashed_line",
    "circle",
    "triangle",
    "axes",
    "number_line",
    "polar",
    "bits8",
    "array",
    "truthtable",
    "node_circle",
    "node_linked",
  ]);

  const BOX_DIAGRAM_TOOLS = new Set([
    "rect",
    "circle",
    "triangle",
    "axes",
    "number_line",
    "polar",
    "bits8",
    "array",
    "truthtable",
    "node_circle",
    "node_linked",
  ]);

  // If this is index.html rather than a deck, just ensure links preserve ?role=
  if (deckPath.toLowerCase() === "index.html") {
    document.addEventListener("click", (ev) => {
      const a = ev.target && ev.target.closest && ev.target.closest("a[href]");
      if (!a) return;
      const href = a.getAttribute("href");
      if (!href || href.startsWith("#") || href.startsWith("http")) return;
      if (href.endsWith(".html")) {
        ev.preventDefault();
        const targetUrl = new URL(a.href);
        targetUrl.searchParams.set("role", ROLE);
        window.location.href = targetUrl.href;
      }
    });
    return;
  }

  // ==================== State ====================
  const state = {
    ws: null,
    connected: false,
    clients: { stage: 0, pad: 0, launcher: 0 },

    // Slide strokes: { "h-v": [Stroke, ...] } or { "pdf-0": [Stroke, ...] }
    strokesBySlide: {},
    // Session-only injected AI cards: { "0-0" | "pdf:page-0" | "board:0": [Card, ...] }
    cardsBySlide: {},
    undoStacks: {}, // key -> array of snapshots
    redoStacks: {},

    // PDF Stage active page index (0-based)
    pdfPage: 0,

    // Scratchpad board
    board: {
      active: false,
      bg: "grid", // "grid" | "white" | "dark"
      pageIndex: 0,
      pages: [[]],
    },

    // Synchronized Answer Curtain
    curtain: {
      enabled: false,
      fraction: 0.55,
    },

    // Synchronized Pinch-to-Zoom & Pan Viewport
    viewport: {
      scale: 1,
      offsetX: 0,
      offsetY: 0,
    },
    viewportRaf: null,

    // Synchronized Black / White Screen Pause
    blank: {
      mode: "none", // "none" | "black" | "white"
    },

    // Synchronized Classroom Countdown Timer
    timer: {
      active: false,
      running: false,
      endsAt: 0,
      remainingSec: 0,
      totalSec: 0,
      label: "",
    },
    timerInterval: null,

    // Current drawing tool (Pad)
    tool: "pen", // "pen" | "highlighter" | "arrow" | "rect" | "line" | "eraser" | "laser"
    color: "#F0655B",
    size: 3.4, // logical px
    penOnly: true, // Pencil draws, finger interacts natively!

    // Active stroke in progress (local or remote)
    activeLocalStroke: null,
    activeRemoteStroke: null,
    liveInkRaf: null,
    activePointerId: null,
    lastPressure: 0.5,
    erasedInDrag: false,

    // Laser trail points: [{x, y, t}]
    laserTrail: [],
    laserActive: false,
    laserRaf: null,

    // Sync guards
    suppressRevealSync: false,
    suppressRevealTimer: null,
    suppressDomEcho: false,
    suppressDomEchoTimer: null,
    pendingRevealState: null,

    // Current logical-to-viewport rect
    stageRect: { left: 0, top: 0, width: window.innerWidth, height: window.innerHeight },
    stageRectMeasured: false,
    canvasDpr: Math.min(window.devicePixelRatio || 1, 3),
    revealOrigin: { left: 0, top: 0 },
  };

  // ==================== DOM Elements ====================
  const boardBg = document.createElement("div");
  boardBg.id = "sp-board-bg";
  boardBg.className = "bg-grid";

  const inkCanvas = document.createElement("canvas");
  inkCanvas.id = "sp-ink-canvas";
  const inkCtx = inkCanvas.getContext("2d");

  const cardsLayerEl = document.createElement("div");
  cardsLayerEl.id = "sp-cards-layer";

  const curtainEl = document.createElement("div");
  curtainEl.id = "sp-curtain";

  const laserCanvas = document.createElement("canvas");
  laserCanvas.id = "sp-laser-canvas";
  const laserCtx = laserCanvas.getContext("2d");

  const blankEl = document.createElement("div");
  blankEl.id = "sp-blank-overlay";
  blankEl.className = "mode-black";

  const timerPillEl = document.createElement("div");
  timerPillEl.id = "sp-timer-pill";
  timerPillEl.innerHTML =
    '<div class="sp-timer-top"><span class="sp-timer-dot"></span><span class="sp-timer-label"></span><span class="sp-timer-time">00:00</span></div>' +
    '<div class="sp-timer-bar"><div class="sp-timer-fill"></div></div>';
  const timerLabelEl = timerPillEl.querySelector(".sp-timer-label");
  const timerTimeEl = timerPillEl.querySelector(".sp-timer-time");
  const timerFillEl = timerPillEl.querySelector(".sp-timer-fill");

  const toastEl = document.createElement("div");
  toastEl.id = "sp-toast";

  document.body.appendChild(boardBg);
  document.body.appendChild(inkCanvas);
  document.body.appendChild(cardsLayerEl);
  document.body.appendChild(curtainEl);
  document.body.appendChild(laserCanvas);
  document.body.appendChild(blankEl);
  document.body.appendChild(timerPillEl);
  document.body.appendChild(toastEl);

  function applyBlankUI() {
    const mode = state.blank && (state.blank.mode === "black" || state.blank.mode === "white")
      ? state.blank.mode
      : "none";
    if (mode === "black") {
      blankEl.classList.add("mode-black");
      blankEl.classList.remove("mode-white");
      blankEl.classList.add("active");
    } else if (mode === "white") {
      blankEl.classList.add("mode-white");
      blankEl.classList.remove("mode-black");
      blankEl.classList.add("active");
    } else {
      blankEl.classList.remove("active");
    }
  }

  function setBlankMode(mode, broadcast) {
    const clean = mode === "black" || mode === "white" ? mode : "none";
    state.blank.mode = clean;
    applyBlankUI();
    if (broadcast) {
      sendWs({ type: "blank_state", mode: clean, blank: { mode: clean } });
    }
  }

  function stopTimerTick() {
    if (state.timerInterval) {
      clearInterval(state.timerInterval);
      state.timerInterval = null;
    }
  }

  function computeTimerRemaining() {
    const t = state.timer;
    if (!t || !t.active) return 0;
    if (t.running && t.endsAt > 0) {
      return Math.max(0, t.endsAt - Date.now() / 1000);
    }
    return Math.max(0, Number.isFinite(t.remainingSec) ? t.remainingSec : 0);
  }

  function formatTimerClock(sec) {
    const whole = sec <= 0 ? 0 : Math.ceil(sec);
    const h = Math.floor(whole / 3600);
    const m = Math.floor((whole % 3600) / 60);
    const s = whole % 60;
    const mm = String(m).padStart(2, "0");
    const ss = String(s).padStart(2, "0");
    return h > 0 ? `${h}:${mm}:${ss}` : `${mm}:${ss}`;
  }

  function renderTimerTick() {
    const t = state.timer;
    if (!t || !t.active) {
      stopTimerTick();
      timerPillEl.classList.remove("active", "paused", "warning", "expired");
      return;
    }

    const rem = computeTimerRemaining();
    const total = t.totalSec > 0 ? t.totalSec : Math.max(rem, 1);
    const pct = Math.max(0, Math.min(100, (rem / total) * 100));

    timerLabelEl.textContent = t.label || "";
    timerTimeEl.textContent = formatTimerClock(rem);
    timerFillEl.style.width = `${pct.toFixed(1)}%`;

    timerPillEl.classList.add("active");
    timerPillEl.classList.toggle("paused", !t.running && rem > 0);
    timerPillEl.classList.toggle("warning", rem > 0 && rem <= 30);
    timerPillEl.classList.toggle("expired", rem <= 0);

    if (t.running && rem > 0) {
      if (!state.timerInterval) {
        state.timerInterval = setInterval(renderTimerTick, 250);
      }
    } else {
      stopTimerTick();
    }
  }

  function applyRemoteTimerState(raw) {
    if (!raw || typeof raw !== "object" || !raw.active) {
      state.timer = {
        active: false,
        running: false,
        endsAt: 0,
        remainingSec: 0,
        totalSec: 0,
        label: "",
      };
      renderTimerTick();
      return;
    }
    state.timer = {
      active: true,
      running: !!raw.running,
      endsAt: typeof raw.endsAt === "number" && Number.isFinite(raw.endsAt) ? raw.endsAt : 0,
      remainingSec: typeof raw.remainingSec === "number" && Number.isFinite(raw.remainingSec) ? raw.remainingSec : 0,
      totalSec: typeof raw.totalSec === "number" && Number.isFinite(raw.totalSec) ? raw.totalSec : 0,
      label: typeof raw.label === "string" ? raw.label : "",
    };
    renderTimerTick();
  }

  function applyCurtainUI() {
    const enabled = !!(state.curtain && state.curtain.enabled);
    const rawFrac = state.curtain && typeof state.curtain.fraction === "number" ? state.curtain.fraction : 0.55;
    const frac = Math.max(0.08, Math.min(0.88, Number.isFinite(rawFrac) ? rawFrac : 0.55));
    const rect = state.stageRect;
    const topPx = Math.round(rect.top + rect.height * frac);
    curtainEl.style.top = topPx + "px";
    curtainEl.classList.toggle("active", enabled);
  }

  function validateSlideRect(raw) {
    if (!raw || typeof raw !== "object") return null;
    const left = Number(raw.left);
    const top = Number(raw.top);
    const width = Number(raw.width);
    const height = Number(raw.height);
    if (
      !Number.isFinite(left) ||
      !Number.isFinite(top) ||
      !Number.isFinite(width) ||
      !Number.isFinite(height)
    ) {
      return null;
    }
    if (width <= 0.1 || height <= 0.1) return null;
    return { left, top, width, height };
  }

  function clampViewport(raw, fallback) {
    const base = fallback || { scale: 1, offsetX: 0, offsetY: 0 };
    let scale = typeof base.scale === "number" && Number.isFinite(base.scale) ? base.scale : 1;
    let offsetX = typeof base.offsetX === "number" && Number.isFinite(base.offsetX) ? base.offsetX : 0;
    let offsetY = typeof base.offsetY === "number" && Number.isFinite(base.offsetY) ? base.offsetY : 0;
    let slideRect = validateSlideRect(base.slideRect);

    if (raw && typeof raw === "object") {
      if (typeof raw.scale === "number" && Number.isFinite(raw.scale)) {
        scale = Math.max(1, Math.min(4, raw.scale));
      }
      if (typeof raw.offsetX === "number" && Number.isFinite(raw.offsetX)) {
        offsetX = raw.offsetX;
      }
      if (typeof raw.offsetY === "number" && Number.isFinite(raw.offsetY)) {
        offsetY = raw.offsetY;
      }
      if ("slideRect" in raw) {
        if (raw.slideRect == null) {
          slideRect = null;
        } else {
          const validSr = validateSlideRect(raw.slideRect);
          if (validSr) slideRect = validSr;
        }
      }
    }

    scale = Math.max(1, Math.min(4, scale));
    const maxOff = 0.5 * (scale - 1);
    offsetX = Math.max(-maxOff, Math.min(maxOff, offsetX));
    offsetY = Math.max(-maxOff, Math.min(maxOff, offsetY));
    if (Math.abs(offsetX) < 1e-6) offsetX = 0;
    if (Math.abs(offsetY) < 1e-6) offsetY = 0;
    if (Math.abs(scale - 1) < 1e-6) {
      scale = 1;
      offsetX = 0;
      offsetY = 0;
    }
    const out = { scale, offsetX, offsetY };
    if (slideRect) out.slideRect = slideRect;
    return out;
  }

  function fit16x9(vw, vh) {
    const aspect = LOGICAL_W / LOGICAL_H;
    let w = vw;
    let h = vw / aspect;
    if (h > vh) {
      h = vh;
      w = vh * aspect;
    }
    return { left: (vw - w) / 2, top: (vh - h) / 2, width: w, height: h };
  }

  function computeFullStageRect() {
    const sr = state.viewport && state.viewport.slideRect;
    if (sr && sr.width > 0.2 && sr.height > 0.2 && !state.board.active && !IS_PDF_STAGE) {
      const S = state.stageRect;
      const Vw = S.width / sr.width;
      const Vh = S.height / sr.height;
      const Vl = S.left - sr.left * Vw;
      const Vt = S.top - sr.top * Vh;
      return { left: Vl, top: Vt, width: Vw, height: Vh };
    }
    if (IS_PDF_STAGE && !state.board.active) {
      return state.stageRect;
    }
    return fit16x9(
      Math.max(1, window.innerWidth || LOGICAL_W),
      Math.max(1, window.innerHeight || LOGICAL_H)
    );
  }

  function getStageContentEl() {
    if (IS_PDF_STAGE) {
      return document.getElementById("sp-pdf-page-box");
    }
    return document.querySelector(".reveal");
  }

  function getDeckZoomTargets() {
    if (IS_PDF_STAGE) {
      const box = document.getElementById("sp-pdf-page-box");
      return box ? [box] : [];
    }
    return Array.from(
      document.querySelectorAll('body > *:not([id^="sp-"]):not(script):not(style):not(link)')
    );
  }

  function applyViewportTransform() {
    if (state.viewportRaf) {
      cancelAnimationFrame(state.viewportRaf);
      state.viewportRaf = null;
    }
    const vp = clampViewport(state.viewport);
    state.viewport = vp;

    const isIdentity = vp.scale === 1 && vp.offsetX === 0 && vp.offsetY === 0;

    isApplyingViewport = true;
    try {
      // Never apply CSS transform to full-window vector canvases (inkCanvas & laserCanvas)!
      for (const c of [inkCanvas, laserCanvas]) {
        c.style.removeProperty("transform");
        c.style.removeProperty("transform-origin");
        c.classList.remove("sp-viewport-target");
      }

      if (isIdentity) {
        document.documentElement.classList.remove("sp-viewport-zoomed");
        document.body.classList.remove("sp-viewport-zoomed");
        const zoomedNodes = Array.from(document.querySelectorAll('[data-sp-zoomed="1"]'));
        for (const el of [...zoomedNodes, boardBg, cardsLayerEl]) {
          if (!el) continue;
          el.style.removeProperty("transform");
          el.style.removeProperty("transform-origin");
          el.classList.remove("sp-viewport-target");
          if (el.dataset && el.dataset.spZoomed) {
            delete el.dataset.spZoomed;
          }
        }
      } else {
        if (
          !state.stageRectMeasured ||
          !state.stageRect ||
          state.stageRect.width < 50 ||
          state.stageRect.height < 50
        ) {
          const measured = computeStageRect();
          if (measured && measured.width >= 50 && measured.height >= 50) {
            state.stageRect = measured;
            state.stageRectMeasured = true;
          } else {
            state.stageRect = {
              left: 0,
              top: 0,
              width: Math.max(1, window.innerWidth || LOGICAL_W),
              height: Math.max(1, window.innerHeight || LOGICAL_H),
            };
          }
        }

        const rect = state.stageRect;
        if (!cardsLayerEl.style.width || parseFloat(cardsLayerEl.style.width) < 50) {
          cardsLayerEl.style.left = rect.left + "px";
          cardsLayerEl.style.top = rect.top + "px";
          cardsLayerEl.style.width = rect.width + "px";
          cardsLayerEl.style.height = rect.height + "px";
        }

        const V = computeFullStageRect();
        const fullCx = V.left + V.width / 2;
        const fullCy = V.top + V.height / 2;
        const tx = vp.offsetX * V.width;
        const ty = vp.offsetY * V.height;
        const transformStr = `translate3d(${tx.toFixed(2)}px, ${ty.toFixed(2)}px, 0) scale(${vp.scale})`;

        document.documentElement.classList.add("sp-viewport-zoomed");
        document.body.classList.add("sp-viewport-zoomed");

        // Cards layer is fixed at (rect.left, rect.top, rect.width, rect.height),
        // pin its local origin to (fullCx, fullCy) so cards stay 100% locked to slides & ink.
        cardsLayerEl.classList.add("sp-viewport-target");
        cardsLayerEl.style.setProperty(
          "transform-origin",
          `${(fullCx - rect.left).toFixed(2)}px ${(fullCy - rect.top).toFixed(2)}px`,
          "important"
        );
        cardsLayerEl.style.setProperty("transform", transformStr, "important");

        // Scratchpad background is fixed inset: 0 (top-left 0, 0), so pin origin to (fullCx, fullCy).
        boardBg.classList.add("sp-viewport-target");
        boardBg.style.setProperty("transform-origin", `${fullCx.toFixed(2)}px ${fullCy.toFixed(2)}px`, "important");
        boardBg.style.setProperty("transform", transformStr, "important");

        // Transform ALL non-SlidePad deck elements pinned to (fullCx, fullCy) in their own local coords.
        const targets = getDeckZoomTargets();
        for (const el of targets) {
          if (!el) continue;
          if (!el._spBaseOrigin && el.dataset.spZoomed !== "1") {
            const br = el.getBoundingClientRect();
            el._spBaseOrigin = { left: br.left, top: br.top };
          }
          const baseOrigin = el._spBaseOrigin || { left: 0, top: 0 };
          const ox = fullCx - baseOrigin.left;
          const oy = fullCy - baseOrigin.top;
          el.dataset.spZoomed = "1";
          el.classList.add("sp-viewport-target");
          el.style.setProperty("transform-origin", `${ox.toFixed(2)}px ${oy.toFixed(2)}px`, "important");
          el.style.setProperty("transform", transformStr, "important");
        }
      }
    } finally {
      isApplyingViewport = false;
    }

    // Re-render full-window vector canvases with updated viewport transform matrix
    redrawInk();
    if (state.laserTrail.length > 0 || state.laserActive) {
      if (!state.laserRaf) {
        state.laserRaf = requestAnimationFrame(renderLaserLoop);
      }
    }
  }

  function scheduleViewportTransform() {
    if (state.viewportRaf) return;
    state.viewportRaf = requestAnimationFrame(() => {
      state.viewportRaf = null;
      applyViewportTransform();
    });
  }

  let toastTimer = null;
  function showToast(msg, duration = 1800) {
    toastEl.textContent = msg;
    toastEl.classList.add("show");
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => toastEl.classList.remove("show"), duration);
  }

  // ==================== Slide Key Helpers ====================
  function getReveal() {
    return typeof window.Reveal !== "undefined" && window.Reveal && typeof window.Reveal.getIndices === "function"
      ? window.Reveal
      : null;
  }

  function getCurrentSlideKey() {
    if (IS_PDF_STAGE) {
      return `pdf-${state.pdfPage || 0}`;
    }
    const rev = getReveal();
    if (rev) {
      try {
        const idx = rev.getIndices();
        return `${idx.h || 0}-${idx.v || 0}`;
      } catch (_e) {}
    }
    return "0-0";
  }

  function normalizeSlideKey(raw) {
    if (raw == null) return getCurrentSlideKey();
    let s = String(raw).trim();
    if (!s) return getCurrentSlideKey();
    const markerIdx = s.lastIndexOf("slide::");
    if (markerIdx !== -1) s = s.slice(markerIdx + "slide::".length).trim();
    if (!s) return getCurrentSlideKey();
    if (/^\d+$/.test(s)) return `${s}-0`;
    return s;
  }

  function getActiveTarget() {
    if (state.board.active) {
      return {
        target: "board",
        pageIndex: state.board.pageIndex,
        stackKey: `board::${state.board.pageIndex}`,
      };
    }
    const sk = getCurrentSlideKey();
    return {
      target: "slide",
      slideKey: sk,
      stackKey: `slide::${sk}`,
    };
  }

  function getActiveStrokes() {
    if (state.board.active) {
      while (state.board.pages.length <= state.board.pageIndex) {
        state.board.pages.push([]);
      }
      return state.board.pages[state.board.pageIndex];
    }
    const sk = getCurrentSlideKey();
    if (!state.strokesBySlide[sk]) state.strokesBySlide[sk] = [];
    return state.strokesBySlide[sk];
  }

  function setActiveStrokes(arr) {
    if (state.board.active) {
      while (state.board.pages.length <= state.board.pageIndex) {
        state.board.pages.push([]);
      }
      state.board.pages[state.board.pageIndex] = arr;
    } else {
      state.strokesBySlide[getCurrentSlideKey()] = arr;
    }
  }

  function pushUndoSnapshot() {
    const { stackKey } = getActiveTarget();
    const snap = JSON.parse(JSON.stringify(getActiveStrokes()));
    if (!state.undoStacks[stackKey]) state.undoStacks[stackKey] = [];
    state.undoStacks[stackKey].push(snap);
    if (state.undoStacks[stackKey].length > 50) state.undoStacks[stackKey].shift();
    state.redoStacks[stackKey] = [];
  }

  // ==================== HiDPI 4K / 1080p Canvas Layout ====================
  let isMeasuringStage = false;
  let isApplyingViewport = false;

  function computeStageRect() {
    const contentEl = getStageContentEl();
    const zoomedEls = Array.from(document.querySelectorAll('[data-sp-zoomed="1"]'));
    const savedStyles = [];

    isMeasuringStage = true;
    try {
      for (const el of zoomedEls) {
        savedStyles.push({
          el,
          transform: el.style.getPropertyValue("transform"),
          transformPrio: el.style.getPropertyPriority("transform"),
          transition: el.style.getPropertyValue("transition"),
          transitionPrio: el.style.getPropertyPriority("transition"),
        });
        el.style.setProperty("transition", "none", "important");
        el.style.removeProperty("transform");
      }

      for (const el of getDeckZoomTargets()) {
        if (!el) continue;
        const br = el.getBoundingClientRect();
        el._spBaseOrigin = { left: br.left, top: br.top };
      }

      if (contentEl) {
        const rr = contentEl.getBoundingClientRect();
        state.revealOrigin = { left: rr.left, top: rr.top };
      } else {
        state.revealOrigin = { left: 0, top: 0 };
      }

      if (state.board.active) {
        // Maximize exact 16:9 area inside viewport so iPad (4:3) & 1080p/4K HDMI (16:9) align 1:1
        return fit16x9(window.innerWidth, window.innerHeight);
      }

      if (IS_PDF_STAGE && contentEl) {
        const pr = contentEl.getBoundingClientRect();
        if (pr.width > 50 && pr.height > 50) {
          return { left: pr.left, top: pr.top, width: pr.width, height: pr.height };
        }
      }

      const slidesEl = document.querySelector(".reveal .slides");
      if (slidesEl) {
        const r = slidesEl.getBoundingClientRect();
        if (r.width > 50 && r.height > 50) {
          return { left: r.left, top: r.top, width: r.width, height: r.height };
        }
      }
      return { left: 0, top: 0, width: window.innerWidth, height: window.innerHeight };
    } finally {
      for (const s of savedStyles) {
        if (s.transform) {
          s.el.style.setProperty("transform", s.transform, s.transformPrio);
        } else {
          s.el.style.removeProperty("transform");
        }
        if (s.transition) {
          s.el.style.setProperty("transition", s.transition, s.transitionPrio);
        } else {
          s.el.style.removeProperty("transition");
        }
      }
      isMeasuringStage = false;
    }
  }

  function resizeCanvases() {
    if (isMeasuringStage || isApplyingViewport) return;
    const rect = computeStageRect();
    state.stageRect = rect;
    state.stageRectMeasured = rect.width >= 50 && rect.height >= 50;

    // Scale Scratchpad grid/dots proportionally to the 1280x720 stage box
    // Aligns 1:1 with iPad ScratchpadBackgroundView.swift (minor=32, major=160, dotStep=36 @ half-step)
    const sxCss = rect.width / LOGICAL_W;
    const syCss = rect.height / LOGICAL_H;
    boardBg.style.setProperty("--sp-minor-x", (32 * sxCss).toFixed(3) + "px");
    boardBg.style.setProperty("--sp-minor-y", (32 * syCss).toFixed(3) + "px");
    boardBg.style.setProperty("--sp-major-x", (160 * sxCss).toFixed(3) + "px");
    boardBg.style.setProperty("--sp-major-y", (160 * syCss).toFixed(3) + "px");
    boardBg.style.setProperty("--sp-dot-x", (36 * sxCss).toFixed(3) + "px");
    boardBg.style.setProperty("--sp-dot-y", (36 * syCss).toFixed(3) + "px");
    boardBg.style.setProperty("--sp-dot-r", Math.max(0.9, 1.25 * Math.min(sxCss, syCss)).toFixed(2) + "px");
    boardBg.style.setProperty("--sp-ox", rect.left.toFixed(2) + "px");
    boardBg.style.setProperty("--sp-oy", rect.top.toFixed(2) + "px");
    boardBg.style.setProperty("--sp-dot-ox", (rect.left + 18 * sxCss).toFixed(2) + "px");
    boardBg.style.setProperty("--sp-dot-oy", (rect.top + 18 * syCss).toFixed(2) + "px");

    // Full-window unscaled 4K vector canvases (zero clipping in margins, zero Metal bloat!)
    const vw = Math.max(1, window.innerWidth || LOGICAL_W);
    const vh = Math.max(1, window.innerHeight || LOGICAL_H);
    const dpr = Math.min(window.devicePixelRatio || 1, 3);
    state.canvasDpr = dpr;
    const pw = Math.max(1, Math.round(vw * dpr));
    const ph = Math.max(1, Math.round(vh * dpr));

    for (const c of [inkCanvas, laserCanvas]) {
      c.style.left = "0px";
      c.style.top = "0px";
      c.style.width = vw + "px";
      c.style.height = vh + "px";
      if (c.width !== pw || c.height !== ph) {
        c.width = pw;
        c.height = ph;
      }
    }
    cardsLayerEl.style.left = rect.left + "px";
    cardsLayerEl.style.top = rect.top + "px";
    cardsLayerEl.style.width = rect.width + "px";
    cardsLayerEl.style.height = rect.height + "px";
    const cardScale = Math.max(0.55, Math.min(3.2, rect.width / LOGICAL_W));
    cardsLayerEl.style.setProperty("--sp-card-scale", cardScale.toFixed(4));

    applyCurtainUI();
    applyViewportTransform();
    renderCards();
  }

  window.__spOnPdfLayout = (clampedPage) => {
    if (IS_PDF_STAGE && typeof clampedPage === "number" && Number.isFinite(clampedPage)) {
      state.pdfPage = Math.max(0, Math.floor(clampedPage));
    }
    resizeCanvases();
  };

  function clientToLogical(clientX, clientY) {
    const r = state.stageRect;
    const vp = state.viewport;
    let ux = clientX;
    let uy = clientY;
    if (vp && (vp.scale !== 1 || vp.offsetX !== 0 || vp.offsetY !== 0)) {
      const V = computeFullStageRect();
      const fullCx = V.left + V.width / 2;
      const fullCy = V.top + V.height / 2;
      const tx = vp.offsetX * V.width;
      const ty = vp.offsetY * V.height;
      ux = fullCx + (clientX - fullCx - tx) / vp.scale;
      uy = fullCy + (clientY - fullCy - ty) / vp.scale;
    }
    return [
      ((ux - r.left) / r.width) * LOGICAL_W,
      ((uy - r.top) / r.height) * LOGICAL_H,
    ];
  }

  // ==================== Vector Stroke Renderer (HiDPI) ====================
  function drawStroke(ctx, stroke, scaleOpts) {
    const pts = stroke.points;
    if (!pts || pts.length === 0) return;

    const sx = scaleOpts ? scaleOpts.sx : 1;
    const sy = scaleOpts ? scaleOpts.sy : 1;
    const ws = scaleOpts ? scaleOpts.wScale : 1;

    ctx.save();
    ctx.lineCap = "round";
    ctx.lineJoin = "round";

    if (stroke.tool === "highlighter") {
      ctx.globalAlpha = 0.36;
      ctx.strokeStyle = stroke.color;
      ctx.lineWidth = (stroke.size || 24) * ws;
      ctx.beginPath();
      ctx.moveTo(pts[0][0] * sx, pts[0][1] * sy);
      if (pts.length === 1) {
        ctx.lineTo(pts[0][0] * sx + 0.1 * ws, pts[0][1] * sy);
      } else {
        for (let i = 1; i < pts.length - 1; i++) {
          const mx = ((pts[i][0] + pts[i + 1][0]) * sx) / 2;
          const my = ((pts[i][1] + pts[i + 1][1]) * sy) / 2;
          ctx.quadraticCurveTo(pts[i][0] * sx, pts[i][1] * sy, mx, my);
        }
        const last = pts[pts.length - 1];
        ctx.lineTo(last[0] * sx, last[1] * sy);
      }
      ctx.stroke();
      ctx.restore();
      return;
    }

    // CS & Math Teaching Diagram Stamps (rendered at native 4K vector resolution!)
    if (
      stroke.tool === "axes" ||
      stroke.tool === "number_line" ||
      stroke.tool === "polar" ||
      stroke.tool === "bits8" ||
      stroke.tool === "array" ||
      stroke.tool === "truthtable" ||
      stroke.tool === "node_circle" ||
      stroke.tool === "node_linked" ||
      stroke.tool === "circle" ||
      stroke.tool === "triangle" ||
      stroke.tool === "dashed_line"
    ) {
      const p0 = pts[0];
      const p1 = pts[pts.length - 1];
      const p0x = p0[0] * sx;
      const p0y = p0[1] * sy;
      const p1x = p1[0] * sx;
      const p1y = p1[1] * sy;
      const x = Math.min(p0x, p1x);
      const y = Math.min(p0y, p1y);
      const w = Math.max(12 * ws, Math.abs(p1x - p0x));
      const h = Math.max(12 * ws, Math.abs(p1y - p0y));
      const lw = (stroke.size || 2.8) * ws;
      ctx.strokeStyle = stroke.color;
      ctx.fillStyle = stroke.color;
      ctx.lineWidth = lw;

      if (stroke.tool === "dashed_line") {
        ctx.setLineDash([10 * ws, 7 * ws]);
        ctx.beginPath();
        ctx.moveTo(p0x, p0y);
        ctx.lineTo(p1x, p1y);
        ctx.stroke();
      } else if (stroke.tool === "circle") {
        const cx = (p0x + p1x) / 2;
        const cy = (p0y + p1y) / 2;
        const rx = Math.max(6 * ws, Math.abs(p1x - p0x) / 2);
        const ry = Math.max(6 * ws, Math.abs(p1y - p0y) / 2);
        ctx.beginPath();
        ctx.ellipse(cx, cy, rx, ry, 0, 0, Math.PI * 2);
        ctx.stroke();
      } else if (stroke.tool === "triangle") {
        // Right triangle with right-angle mark at bottom-left
        ctx.beginPath();
        ctx.moveTo(x, y);
        ctx.lineTo(x, y + h);
        ctx.lineTo(x + w, y + h);
        ctx.closePath();
        ctx.stroke();
        const sq = Math.min(18 * ws, w * 0.2, h * 0.2);
        ctx.save();
        ctx.lineWidth = lw * 0.8;
        ctx.beginPath();
        ctx.moveTo(x, y + h - sq);
        ctx.lineTo(x + sq, y + h - sq);
        ctx.lineTo(x + sq, y + h);
        ctx.stroke();
        ctx.restore();
      } else if (stroke.tool === "axes") {
        // Unified Math Diagram Suite: 4-quadrant centered coordinate axes locked to 32px Scratchpad grid
        const ox = x + w / 2;
        const oy = y + h / 2;
        const stepX = 32 * sx;
        const stepY = 32 * sy;
        const pad = 8 * ws;
        const maxKx = Math.max(0, Math.floor((w / 2 - pad) / stepX));
        const maxKy = Math.max(0, Math.floor((h / 2 - pad) / stepY));

        // 4-quadrant symmetric grid lines
        for (let k = -maxKx; k <= maxKx; k++) {
          if (k === 0) continue;
          const gx = ox + k * stepX;
          const isMajor = Math.abs(k) % 5 === 0;
          ctx.save();
          ctx.globalAlpha = isMajor ? 0.32 : 0.18;
          ctx.lineWidth = (isMajor ? 1.3 : 1.0) * ws;
          ctx.beginPath();
          ctx.moveTo(gx, y + 6 * ws);
          ctx.lineTo(gx, y + h - 6 * ws);
          ctx.stroke();
          ctx.restore();
        }
        for (let k = -maxKy; k <= maxKy; k++) {
          if (k === 0) continue;
          const gy = oy + k * stepY;
          const isMajor = Math.abs(k) % 5 === 0;
          ctx.save();
          ctx.globalAlpha = isMajor ? 0.32 : 0.18;
          ctx.lineWidth = (isMajor ? 1.3 : 1.0) * ws;
          ctx.beginPath();
          ctx.moveTo(x + 6 * ws, gy);
          ctx.lineTo(x + w - 6 * ws, gy);
          ctx.stroke();
          ctx.restore();
        }

        // Main axes lines
        ctx.beginPath();
        ctx.moveTo(x, oy);
        ctx.lineTo(x + w, oy);
        ctx.moveTo(ox, y + h);
        ctx.lineTo(ox, y);
        ctx.stroke();

        // Perpendicular axis ticks along x and y axes
        ctx.save();
        ctx.lineWidth = Math.max(1.2 * ws, lw * 0.8);
        for (let k = -maxKx; k <= maxKx; k++) {
          if (k === 0) continue;
          const gx = ox + k * stepX;
          const tick = (Math.abs(k) % 5 === 0 ? 5.5 : 3.5) * ws;
          ctx.beginPath();
          ctx.moveTo(gx, oy - tick);
          ctx.lineTo(gx, oy + tick);
          ctx.stroke();
        }
        for (let k = -maxKy; k <= maxKy; k++) {
          if (k === 0) continue;
          const gy = oy + k * stepY;
          const tick = (Math.abs(k) % 5 === 0 ? 5.5 : 3.5) * ws;
          ctx.beginPath();
          ctx.moveTo(ox - tick, gy);
          ctx.lineTo(ox + tick, gy);
          ctx.stroke();
        }
        ctx.restore();

        // Arrowheads at +x and +y
        ctx.beginPath();
        ctx.moveTo(x + w, oy);
        ctx.lineTo(x + w - 11 * ws, oy - 5 * ws);
        ctx.lineTo(x + w - 11 * ws, oy + 5 * ws);
        ctx.closePath();
        ctx.fill();
        ctx.beginPath();
        ctx.moveTo(ox, y);
        ctx.lineTo(ox - 5 * ws, y + 11 * ws);
        ctx.lineTo(ox + 5 * ws, y + 11 * ws);
        ctx.closePath();
        ctx.fill();

        // Bold serif labels: x, y, O + subtle unit "1"
        ctx.textAlign = "left";
        ctx.font = `bold ${(15 * ws).toFixed(1)}px Georgia, serif`;
        ctx.fillText("x", x + w - 11 * ws, oy + 16 * ws);
        ctx.fillText("y", ox + 13 * ws, y + 11 * ws);
        ctx.fillText("O", ox - 13 * ws, oy + 14 * ws);
        if (maxKx >= 1 && ox + stepX < x + w - 18 * ws) {
          ctx.save();
          ctx.globalAlpha = 0.72;
          ctx.textAlign = "center";
          ctx.font = `bold ${(11 * ws).toFixed(1)}px ui-monospace, 'SF Mono', Menlo, monospace`;
          ctx.fillText("1", ox + stepX, oy + 13 * ws);
          ctx.restore();
        }
      } else if (stroke.tool === "number_line") {
        // Unified Math Diagram Suite: Centered directed number line locked to 32px unit ticks
        const oy = (p0y + p1y) / 2;
        const midX = (p0x + p1x) / 2;
        const spanW = Math.max(128 * sx, Math.abs(p1x - p0x));
        const xMin = midX - spanW / 2;
        const xMax = midX + spanW / 2;
        const ox = (xMin + xMax) / 2;
        const stepX = 32 * sx;
        const maxK = Math.max(1, Math.floor((xMax - 18 * ws - ox) / stepX));
        const totalUnits = 2 * maxK;

        // Directed baseline
        ctx.beginPath();
        ctx.moveTo(xMin, oy);
        ctx.lineTo(xMax, oy);
        ctx.stroke();

        // Right arrowhead (12*ws x 5.5*ws)
        ctx.beginPath();
        ctx.moveTo(xMax, oy);
        ctx.lineTo(xMax - 12 * ws, oy - 5.5 * ws);
        ctx.lineTo(xMax - 12 * ws, oy + 5.5 * ws);
        ctx.closePath();
        ctx.fill();

        // Subtle half-unit ticks when total visible units <= 8
        if (totalUnits <= 8) {
          ctx.save();
          ctx.globalAlpha = 0.45;
          ctx.lineWidth = Math.max(1.0 * ws, lw * 0.72);
          for (let k = -maxK; k < maxK; k++) {
            const hx = ox + (k + 0.5) * stepX;
            if (hx > xMin + 6 * ws && hx < xMax - 16 * ws) {
              ctx.beginPath();
              ctx.moveTo(hx, oy - 2.4 * ws);
              ctx.lineTo(hx, oy + 2.4 * ws);
              ctx.stroke();
            }
          }
          ctx.restore();
        }

        // Integer ticks + tall 0 tick + solid origin dot
        ctx.save();
        ctx.lineWidth = Math.max(1.3 * ws, lw * 0.85);
        for (let k = -maxK; k <= maxK; k++) {
          const tx = ox + k * stepX;
          const halfH = k === 0 ? 8.5 * ws : (Math.abs(k) % 5 === 0 ? 8.0 : 5.0) * ws;
          ctx.beginPath();
          ctx.moveTo(tx, oy - halfH);
          ctx.lineTo(tx, oy + halfH);
          ctx.stroke();
        }
        ctx.restore();

        ctx.beginPath();
        ctx.arc(ox, oy, 2.6 * ws, 0, Math.PI * 2);
        ctx.fill();

        // Monospaced bold integer labels below baseline
        const labelStep = totalUnits <= 14 ? 1 : 2;
        ctx.textAlign = "center";
        ctx.font = `bold ${(12 * ws).toFixed(1)}px ui-monospace, 'SF Mono', Menlo, monospace`;
        for (let k = -maxK; k <= maxK; k++) {
          if (k !== 0 && Math.abs(k) % labelStep !== 0) continue;
          const tx = ox + k * stepX;
          ctx.fillText(String(k), tx, oy + 17 * ws);
        }
      } else if (stroke.tool === "polar") {
        // Unified Math Diagram Suite: Strictly circular polar grid locked to 32px unit radius
        const ox = x + w / 2;
        const oy = y + h / 2;
        const unitR = 32 * Math.min(sx, sy);
        const maxR = Math.max(12 * ws, Math.min(w, h) / 2 - 10 * ws);
        const numCircles = Math.floor(maxR / unitR);

        // Concentric circles
        if (numCircles >= 1) {
          for (let k = 1; k <= numCircles; k++) {
            const r = k * unitR;
            const isMajor = k % 5 === 0 || k === numCircles;
            ctx.save();
            ctx.globalAlpha = isMajor ? 0.40 : 0.24;
            ctx.lineWidth = (isMajor ? 1.25 : 1.0) * ws;
            ctx.beginPath();
            ctx.arc(ox, oy, r, 0, Math.PI * 2);
            ctx.stroke();
            ctx.restore();
          }
        } else {
          ctx.save();
          ctx.globalAlpha = 0.36;
          ctx.lineWidth = 1.1 * ws;
          ctx.beginPath();
          ctx.arc(ox, oy, maxR, 0, Math.PI * 2);
          ctx.stroke();
          ctx.restore();
        }

        // 11 secondary 30-deg rays starting at r = 0.35 * unitR (clean pole center, no ink blob!)
        const rayStartR = Math.min(0.35 * unitR, maxR * 0.45);
        for (let deg = 30; deg < 360; deg += 30) {
          const rad = (-deg * Math.PI) / 180;
          const cosA = Math.cos(rad);
          const sinA = Math.sin(rad);
          const isCardinal = deg % 90 === 0;
          ctx.save();
          ctx.globalAlpha = isCardinal ? 0.34 : 0.18;
          ctx.lineWidth = (isCardinal ? 1.15 : 0.95) * ws;
          ctx.beginPath();
          ctx.moveTo(ox + rayStartR * cosA, oy + rayStartR * sinA);
          ctx.lineTo(ox + maxR * cosA, oy + maxR * sinA);
          ctx.stroke();
          ctx.restore();
        }

        // 45-deg outer-rim ticks
        ctx.save();
        ctx.globalAlpha = 0.38;
        ctx.lineWidth = 1.1 * ws;
        const rIn = Math.max(0, maxR - 6 * ws);
        const rOut = maxR + 3 * ws;
        for (const deg of [45, 135, 225, 315]) {
          const rad = (-deg * Math.PI) / 180;
          const cosA = Math.cos(rad);
          const sinA = Math.sin(rad);
          ctx.beginPath();
          ctx.moveTo(ox + rIn * cosA, oy + rIn * sinA);
          ctx.lineTo(ox + rOut * cosA, oy + rOut * sinA);
          ctx.stroke();
        }
        ctx.restore();

        // Primary polar axis Ox (theta = 0) at 100% opacity + filled arrowhead + pole dot
        const axisEndX = ox + maxR + 10 * ws;
        ctx.beginPath();
        ctx.moveTo(ox, oy);
        ctx.lineTo(axisEndX, oy);
        ctx.stroke();

        ctx.beginPath();
        ctx.moveTo(axisEndX, oy);
        ctx.lineTo(axisEndX - 11 * ws, oy - 4.8 * ws);
        ctx.lineTo(axisEndX - 11 * ws, oy + 4.8 * ws);
        ctx.closePath();
        ctx.fill();

        ctx.beginPath();
        ctx.arc(ox, oy, 2.8 * ws, 0, Math.PI * 2);
        ctx.fill();

        // Labels: O, x, subtle radius markers "1", "2"
        ctx.textAlign = "left";
        ctx.font = `bold ${(15 * ws).toFixed(1)}px Georgia, serif`;
        ctx.fillText("O", ox - 13 * ws, oy + 14 * ws);
        ctx.fillText("x", ox + maxR + 6 * ws, oy + 16 * ws);
        ctx.save();
        ctx.globalAlpha = 0.72;
        ctx.textAlign = "center";
        ctx.font = `bold ${(11 * ws).toFixed(1)}px ui-monospace, 'SF Mono', Menlo, monospace`;
        for (const k of [1, 2]) {
          if (k <= numCircles && ox + k * unitR < axisEndX - 14 * ws) {
            ctx.fillText(String(k), ox + k * unitR, oy + 13 * ws);
          }
        }
        ctx.restore();
      } else if (stroke.tool === "bits8" || stroke.tool === "array") {
        const cols = 8;
        const cw = w / cols;
        const labels = stroke.tool === "bits8"
          ? ["128", "64", "32", "16", "8", "4", "2", "1"]
          : ["0", "1", "2", "3", "4", "5", "6", "7"];
        const headerH = 22 * ws;
        const boxTop = y + headerH;
        const boxH = Math.max(24 * ws, h - headerH);
        // Subtle header fill
        ctx.save();
        ctx.globalAlpha = 0.1;
        ctx.fillRect(x, y, w, headerH);
        ctx.restore();
        ctx.strokeRect(x, boxTop, w, boxH);
        ctx.font = `bold ${(13 * ws).toFixed(1)}px ui-monospace, 'SF Mono', 'Courier New', monospace`;
        ctx.textAlign = "center";
        for (let i = 0; i < cols; i++) {
          const cx = x + i * cw;
          if (i > 0) {
            ctx.beginPath(); ctx.moveTo(cx, boxTop); ctx.lineTo(cx, boxTop + boxH); ctx.stroke();
          }
          ctx.fillText(labels[i], cx + cw / 2, boxTop - 6 * ws);
        }
      } else if (stroke.tool === "truthtable") {
        const cols = 4, rows = 5;
        const cw = w / cols, rh = h / rows;
        // Subtle header row fill
        ctx.save();
        ctx.globalAlpha = 0.12;
        ctx.fillRect(x, y, w, rh);
        ctx.restore();
        ctx.strokeRect(x, y, w, h);
        for (let c = 1; c < cols; c++) {
          ctx.beginPath(); ctx.moveTo(x + c * cw, y); ctx.lineTo(x + c * cw, y + h); ctx.stroke();
        }
        for (let r = 1; r < rows; r++) {
          ctx.save();
          ctx.lineWidth = r === 1 ? lw * 1.7 : lw * 0.85;
          ctx.beginPath(); ctx.moveTo(x, y + r * rh); ctx.lineTo(x + w, y + r * rh); ctx.stroke();
          ctx.restore();
        }
      } else if (stroke.tool === "node_circle") {
        const cx = (p0x + p1x) / 2;
        const cy = (p0y + p1y) / 2;
        const rad = Math.max(16 * ws, Math.min(w, h) / 2);
        ctx.save();
        ctx.globalAlpha = 0.1;
        ctx.beginPath();
        ctx.arc(cx, cy, rad, 0, Math.PI * 2);
        ctx.fill();
        ctx.restore();
        ctx.beginPath();
        ctx.arc(cx, cy, rad, 0, Math.PI * 2);
        ctx.stroke();
      } else if (stroke.tool === "node_linked") {
        const splitX = x + w * 0.65;
        ctx.save();
        ctx.globalAlpha = 0.08;
        ctx.fillRect(x, y, w * 0.65, h);
        ctx.globalAlpha = 0.15;
        ctx.fillRect(splitX, y, w * 0.35, h);
        ctx.restore();
        ctx.strokeRect(x, y, w, h);
        ctx.beginPath(); ctx.moveTo(splitX, y); ctx.lineTo(splitX, y + h); ctx.stroke();
        ctx.beginPath(); ctx.arc(splitX + (w * 0.35) / 2, y + h / 2, 4 * ws, 0, Math.PI * 2); ctx.fill();
      }
      ctx.restore();
      return;
    }

    if (stroke.tool === "line" || stroke.tool === "arrow" || stroke.tool === "rect") {
      const p0 = pts[0];
      const p1 = pts[pts.length - 1];
      const p0x = p0[0] * sx;
      const p0y = p0[1] * sy;
      const p1x = p1[0] * sx;
      const p1y = p1[1] * sy;
      const lw = (stroke.size || 3.4) * ws;
      ctx.strokeStyle = stroke.color;
      ctx.fillStyle = stroke.color;
      ctx.lineWidth = lw;

      if (stroke.tool === "rect") {
        const x = Math.min(p0x, p1x);
        const y = Math.min(p0y, p1y);
        const w = Math.max(12 * ws, Math.abs(p1x - p0x));
        const h = Math.max(12 * ws, Math.abs(p1y - p0y));
        const rad = Math.min(8 * ws, w / 4, h / 4);
        ctx.beginPath();
        if (ctx.roundRect) ctx.roundRect(x, y, w, h, rad);
        else ctx.rect(x, y, w, h);
        ctx.stroke();
      } else {
        ctx.beginPath();
        ctx.moveTo(p0x, p0y);
        ctx.lineTo(p1x, p1y);
        ctx.stroke();

        if (stroke.tool === "arrow") {
          const dx = p1x - p0x;
          const dy = p1y - p0y;
          const len = Math.hypot(dx, dy);
          if (len > 4 * ws) {
            const angle = Math.atan2(dy, dx);
            const headLen = Math.max(12 * ws, lw * 4.2);
            ctx.beginPath();
            ctx.moveTo(p1x, p1y);
            ctx.lineTo(
              p1x - headLen * Math.cos(angle - Math.PI / 6),
              p1y - headLen * Math.sin(angle - Math.PI / 6)
            );
            ctx.lineTo(
              p1x - headLen * Math.cos(angle + Math.PI / 6),
              p1y - headLen * Math.sin(angle + Math.PI / 6)
            );
            ctx.closePath();
            ctx.fill();
          }
        }
      }
      ctx.restore();
      return;
    }

    // Pen: smooth variable-pressure handwriting (calibrated ~0.85x..1.16x centered at 1.0x)
    const baseSize = (stroke.size || 3.4) * ws;
    ctx.strokeStyle = stroke.color;
    ctx.fillStyle = stroke.color;

    if (pts.length === 1) {
      const p = pts[0][2] != null ? pts[0][2] : 0.5;
      const r = (baseSize * (0.78 + p * 0.38)) / 2;
      ctx.beginPath();
      ctx.arc(pts[0][0] * sx, pts[0][1] * sy, r, 0, Math.PI * 2);
      ctx.fill();
      ctx.restore();
      return;
    }

    // Check if stroke actually has varying pressure (Apple Pencil)
    let hasPressure = false;
    const pFirst = pts[0][2];
    for (let i = 1; i < pts.length; i++) {
      if (Math.abs((pts[i][2] ?? 0.5) - (pFirst ?? 0.5)) > 0.03) {
        hasPressure = true;
        break;
      }
    }

    if (!hasPressure) {
      ctx.lineWidth = baseSize;
      ctx.beginPath();
      ctx.moveTo(pts[0][0] * sx, pts[0][1] * sy);
      for (let i = 1; i < pts.length - 1; i++) {
        const mx = ((pts[i][0] + pts[i + 1][0]) * sx) / 2;
        const my = ((pts[i][1] + pts[i + 1][1]) * sy) / 2;
        ctx.quadraticCurveTo(pts[i][0] * sx, pts[i][1] * sy, mx, my);
      }
      const last = pts[pts.length - 1];
      ctx.lineTo(last[0] * sx, last[1] * sy);
      ctx.stroke();
    } else {
      // Smooth per-segment pressure-modulated quadratic curves
      let prevMidX = pts[0][0] * sx;
      let prevMidY = pts[0][1] * sy;
      for (let i = 1; i < pts.length; i++) {
        const curr = pts[i];
        const prev = pts[i - 1];
        const prevX = prev[0] * sx;
        const prevY = prev[1] * sy;
        const currX = curr[0] * sx;
        const currY = curr[1] * sy;
        const midX = i === pts.length - 1 ? currX : (prevX + currX) / 2;
        const midY = i === pts.length - 1 ? currY : (prevY + currY) / 2;
        const pressure = curr[2] != null ? curr[2] : 0.5;
        ctx.lineWidth = Math.max(1.0 * ws, baseSize * (0.78 + pressure * 0.38));
        ctx.beginPath();
        ctx.moveTo(prevMidX, prevMidY);
        ctx.quadraticCurveTo(prevX, prevY, midX, midY);
        ctx.stroke();
        prevMidX = midX;
        prevMidY = midY;
      }
    }
    ctx.restore();
  }

  function applyCanvasViewportMatrix(ctx) {
    const rect = state.stageRect;
    const dpr = state.canvasDpr || Math.min(window.devicePixelRatio || 1, 3);
    const vp = state.viewport || { scale: 1, offsetX: 0, offsetY: 0 };
    const scale = vp.scale || 1;
    let originX = rect.left * dpr;
    let originY = rect.top * dpr;

    if (scale !== 1 || vp.offsetX !== 0 || vp.offsetY !== 0) {
      const V = computeFullStageRect();
      const fullCx = V.left + V.width / 2;
      const fullCy = V.top + V.height / 2;
      const tx = vp.offsetX * V.width;
      const ty = vp.offsetY * V.height;
      originX = (fullCx + tx + (rect.left - fullCx) * scale) * dpr;
      originY = (fullCy + ty + (rect.top - fullCy) * scale) * dpr;
    }

    ctx.setTransform(scale * dpr, 0, 0, scale * dpr, originX, originY);
    return {
      sx: rect.width / LOGICAL_W,
      sy: rect.height / LOGICAL_H,
      wScale: rect.height / LOGICAL_H,
    };
  }

  const MAX_LIVE_STROKE_POINTS = 6000;

  function cancelLiveInkRedraw() {
    if (state.liveInkRaf) {
      cancelAnimationFrame(state.liveInkRaf);
      state.liveInkRaf = null;
    }
  }

  function scheduleLiveInkRedraw() {
    if (state.liveInkRaf) return;
    state.liveInkRaf = requestAnimationFrame(() => {
      state.liveInkRaf = null;
      redrawInk();
    });
  }

  function redrawInk() {
    cancelLiveInkRedraw();
    inkCtx.setTransform(1, 0, 0, 1, 0, 0);
    inkCtx.clearRect(0, 0, inkCanvas.width, inkCanvas.height);

    // Avoid flashing new-page strokes over the previous page image while the new PDF page loads
    if (
      IS_PDF_STAGE &&
      !state.board.active &&
      typeof window.__spPdfLoadedPage === "number" &&
      window.__spPdfLoadedPage !== state.pdfPage
    ) {
      return;
    }

    const scaleOpts = applyCanvasViewportMatrix(inkCtx);

    // Subtle projector boundary guide when on iPad in Scratchpad mode
    if (IS_PAD && state.board.active) {
      inkCtx.save();
      inkCtx.strokeStyle =
        state.board.bg === "dark" ? "rgba(255,255,255,0.14)" : "rgba(34,43,90,0.12)";
      inkCtx.lineWidth = 2 * scaleOpts.wScale;
      inkCtx.strokeRect(
        1 * scaleOpts.sx,
        1 * scaleOpts.sy,
        (LOGICAL_W - 2) * scaleOpts.sx,
        (LOGICAL_H - 2) * scaleOpts.sy
      );
      inkCtx.restore();
    }

    const strokes = getActiveStrokes();
    for (const s of strokes) drawStroke(inkCtx, s, scaleOpts);
    if (state.activeRemoteStroke) drawStroke(inkCtx, state.activeRemoteStroke, scaleOpts);
    if (state.activeLocalStroke) drawStroke(inkCtx, state.activeLocalStroke, scaleOpts);
  }

  // ==================== Real-Time Injected AI Cards ====================
  const AI_SPARKLE_SVG =
    '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M12 2l2.1 6.2L20.5 10l-6.4 1.8L12 18l-2.1-6.2L3.5 10l6.4-1.8L12 2zm7 13l1.05 3.05L23 19l-2.95.95L19 23l-1.05-3.05L15 19l2.95-.95L19 15z"/></svg>';

  const SVG_FORBIDDEN_TAGS = new Set([
    "script",
    "foreignobject",
    "iframe",
    "object",
    "embed",
    "applet",
    "meta",
    "link",
    "base",
    "form",
    "input",
    "button",
    "textarea",
    "select",
    "audio",
    "video",
    "handler",
    "listener",
    "animate",
    "set",
    "animatemotion",
    "animatetransform",
    "animatecolor",
  ]);

  let katexLoadPromise = null;
  let lastRenderedCardsSignature = "";

  function ensureKatexLoaded() {
    if (window.katex && typeof window.katex.render === "function") {
      return Promise.resolve(window.katex);
    }
    if (katexLoadPromise) return katexLoadPromise;

    katexLoadPromise = new Promise((resolve) => {
      try {
        const existingCss = document.querySelector('link[href*="/__slidepad__/vendor/katex/katex.min.css"]');
        if (!existingCss) {
          const link = document.createElement("link");
          link.rel = "stylesheet";
          link.href = "/__slidepad__/vendor/katex/katex.min.css";
          (document.head || document.documentElement).appendChild(link);
        }
        const existingScript = document.querySelector('script[src*="/__slidepad__/vendor/katex/katex.min.js"]');
        if (existingScript) {
          existingScript.addEventListener("load", () => resolve(window.katex || null), { once: true });
          existingScript.addEventListener("error", () => resolve(null), { once: true });
          if (window.katex && typeof window.katex.render === "function") {
            resolve(window.katex);
          }
          return;
        }
        const script = document.createElement("script");
        script.src = "/__slidepad__/vendor/katex/katex.min.js";
        script.async = true;
        script.onload = () => resolve(window.katex || null);
        script.onerror = () => resolve(null);
        (document.head || document.documentElement).appendChild(script);
      } catch (_e) {
        resolve(null);
      }
    });
    return katexLoadPromise;
  }

  function getEffectiveCardSlideKey() {
    if (state.board.active) {
      return `board:${state.board.pageIndex || 0}`;
    }
    if (IS_PDF_STAGE) {
      return `pdf:page-${state.pdfPage || 0}`;
    }
    return getCurrentSlideKey();
  }

  function normalizeCardSlideKey(raw) {
    if (raw == null) return getEffectiveCardSlideKey();
    let s = String(raw).trim();
    if (!s) return getEffectiveCardSlideKey();
    const boardIdx = s.lastIndexOf("::board::");
    if (boardIdx !== -1) {
      const n = parseInt(s.slice(boardIdx + "::board::".length).trim(), 10);
      return `board:${Number.isFinite(n) && n >= 0 ? n : 0}`;
    }
    const pdfIdx = s.lastIndexOf("::pdf::");
    if (pdfIdx !== -1) {
      const n = parseInt(s.slice(pdfIdx + "::pdf::".length).trim(), 10);
      return `pdf:page-${Number.isFinite(n) && n >= 0 ? n : 0}`;
    }
    const slideIdx = s.lastIndexOf("slide::");
    if (slideIdx !== -1) s = s.slice(slideIdx + "slide::".length).trim();
    const mBoard = s.match(/^board[:\-](\d+)$/i);
    if (mBoard) return `board:${parseInt(mBoard[1], 10)}`;
    const mPdf = s.match(/^pdf(?::page-|[:\-])(\d+)$/i);
    if (mPdf) return `pdf:page-${parseInt(mPdf[1], 10)}`;
    if (/^\d+$/.test(s)) return `${parseInt(s, 10)}-0`;
    return s;
  }

  function escapeHtml(str) {
    return String(str == null ? "" : str)
      .replace(/&/g, "&amp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;")
      .replace(/'/g, "&#39;");
  }

  function isUnsafeSvgUri(rawVal, tagName) {
    const cleaned = String(rawVal || "").replace(/[\u0000-\u0020]+/g, "").toLowerCase();
    if (!cleaned) return false;
    if (
      cleaned.startsWith("javascript:") ||
      cleaned.startsWith("vbscript:") ||
      cleaned.startsWith("data:text/html") ||
      cleaned.startsWith("data:image/svg+xml") ||
      cleaned.startsWith("http:") ||
      cleaned.startsWith("https:") ||
      cleaned.startsWith("//")
    ) {
      return true;
    }
    if (tagName === "use" && !cleaned.startsWith("#")) {
      return true;
    }
    if (cleaned.startsWith("data:")) {
      const okData =
        cleaned.startsWith("data:image/png;") ||
        cleaned.startsWith("data:image/jpeg;") ||
        cleaned.startsWith("data:image/webp;") ||
        cleaned.startsWith("data:image/gif;");
      if (!okData) return true;
    }
    return false;
  }

  function svgStringToBase64(svgStr) {
    const bytes = new TextEncoder().encode(svgStr);
    let bin = "";
    for (let i = 0; i < bytes.length; i++) {
      bin += String.fromCharCode(bytes[i]);
    }
    return btoa(bin);
  }

  function buildSandboxedSvgImg(rawSvg) {
    try {
      const parser = new DOMParser();
      const doc = parser.parseFromString(String(rawSvg || ""), "image/svg+xml");
      if (!doc || !doc.documentElement) return null;
      if (doc.querySelector("parsererror")) return null;
      const root = doc.documentElement;
      if (String(root.localName || root.tagName || "").toLowerCase() !== "svg") return null;

      const walk = (node) => {
        const children = Array.from(node.childNodes || []);
        for (const child of children) {
          if (child.nodeType === 1) {
            const tag = String(child.localName || child.tagName || "").toLowerCase();
            if (SVG_FORBIDDEN_TAGS.has(tag)) {
              child.parentNode && child.parentNode.removeChild(child);
              continue;
            }
            if (tag === "style") {
              const cssText = String(child.textContent || "").toLowerCase();
              if (
                cssText.includes("javascript:") ||
                cssText.includes("expression(") ||
                cssText.includes("@import") ||
                cssText.includes("url(http") ||
                cssText.includes("url('http") ||
                cssText.includes('url("http')
              ) {
                child.parentNode && child.parentNode.removeChild(child);
                continue;
              }
            }
            const attrs = Array.from(child.attributes || []);
            for (const attr of attrs) {
              const name = String(attr.name || "").toLowerCase();
              const val = String(attr.value || "");
              if (name.startsWith("on")) {
                child.removeAttribute(attr.name);
                continue;
              }
              if (
                name === "href" ||
                name === "xlink:href" ||
                name.endsWith(":href") ||
                name === "src" ||
                name === "action" ||
                name === "formaction"
              ) {
                if (isUnsafeSvgUri(val, tag)) {
                  child.removeAttribute(attr.name);
                }
                continue;
              }
              if (name === "style") {
                const low = val.replace(/[\u0000-\u0020]+/g, "").toLowerCase();
                if (
                  low.includes("javascript:") ||
                  low.includes("expression(") ||
                  low.includes("@import") ||
                  low.includes("url(http")
                ) {
                  child.removeAttribute(attr.name);
                }
              }
            }
            walk(child);
          }
        }
      };

      // Sanitize root attributes as well
      for (const attr of Array.from(root.attributes || [])) {
        const name = String(attr.name || "").toLowerCase();
        if (name.startsWith("on") || ((name === "href" || name === "xlink:href") && isUnsafeSvgUri(attr.value, "svg"))) {
          root.removeAttribute(attr.name);
        }
      }
      walk(root);
      if (!root.getAttribute("xmlns")) {
        root.setAttribute("xmlns", "http://www.w3.org/2000/svg");
      }
      const serialized = new XMLSerializer().serializeToString(root);
      const img = document.createElement("img");
      img.alt = "SVG diagram";
      img.draggable = false;
      img.src = `data:image/svg+xml;base64,${svgStringToBase64(serialized)}`;
      return img;
    } catch (_e) {
      return null;
    }
  }

  function renderInlineMarkdownEscaped(escapedText, codeTokens, mathTokens) {
    // 1. Bold **text** (code & math are already protected by sentinel tokens!)
    let out = escapedText.replace(/\*\*([^*\n]+)\*\*/g, "<strong>$1</strong>");
    // 2. Restore inline code
    out = out.replace(/\u0002CODE_(\d+)\u0003/g, (_m, idx) => {
      const code = codeTokens[Number(idx)];
      return code !== undefined ? `<code>${escapeHtml(code)}</code>` : "";
    });
    // 3. Replace math placeholders with span hooks
    out = out.replace(/\u0002MATH_(\d+)\u0003/g, (_m, idx) => {
      const tok = mathTokens[Number(idx)];
      if (!tok) return "";
      const cls = tok.display ? "sp-card-math sp-card-math-display" : "sp-card-math";
      return `<span class="${cls}" data-math-idx="${idx}">${escapeHtml(tok.expr)}</span>`;
    });
    return out;
  }

  function renderMarkdownLite(bodyEl, rawText) {
    const codeTokens = [];
    const mathTokens = [];
    // 1. Extract inline `code` spans FIRST so `$x$` renders as code, never math!
    let tokenized = String(rawText || "").replace(/`([^`\n]+)`/g, (_m, code) => {
      const idx = codeTokens.length;
      codeTokens.push(code);
      return `\u0002CODE_${idx}\u0003`;
    });
    // 2. Extract $$...$$ display math, then $...$ inline math
    tokenized = tokenized.replace(/\$\$([\s\S]+?)\$\$/g, (_m, expr) => {
      const idx = mathTokens.length;
      mathTokens.push({ expr: expr.trim(), display: true });
      return `\u0002MATH_${idx}\u0003`;
    });
    tokenized = tokenized.replace(/(^|[^\\])\$([^$\n]+?)\$/g, (_m, prefix, expr) => {
      const idx = mathTokens.length;
      mathTokens.push({ expr: expr.trim(), display: false });
      return `${prefix}\u0002MATH_${idx}\u0003`;
    });

    const lines = tokenized.split(/\r?\n/);
    const htmlParts = [];
    let paraLines = [];

    const flushPara = () => {
      if (paraLines.length === 0) return;
      const joined = paraLines
        .map((ln) => renderInlineMarkdownEscaped(escapeHtml(ln), codeTokens, mathTokens))
        .join("<br>");
      htmlParts.push(`<p class="sp-card-p">${joined}</p>`);
      paraLines = [];
    };

    for (const line of lines) {
      const trimmed = line.trim();
      if (!trimmed) {
        flushPara();
        continue;
      }
      const bulletMatch = line.match(/^\s*([-*•])\s+(.+)$/);
      if (bulletMatch) {
        flushPara();
        const bodyHtml = renderInlineMarkdownEscaped(escapeHtml(bulletMatch[2]), codeTokens, mathTokens);
        htmlParts.push(`<div class="sp-card-li"><span class="sp-card-li-mark">•</span><span>${bodyHtml}</span></div>`);
        continue;
      }
      const numMatch = line.match(/^\s*(\d+\.)\s+(.+)$/);
      if (numMatch) {
        flushPara();
        const bodyHtml = renderInlineMarkdownEscaped(escapeHtml(numMatch[2]), codeTokens, mathTokens);
        htmlParts.push(`<div class="sp-card-li"><span class="sp-card-li-mark">${escapeHtml(numMatch[1])}</span><span>${bodyHtml}</span></div>`);
        continue;
      }
      paraLines.push(line);
    }
    flushPara();

    bodyEl.innerHTML = htmlParts.join("");

    if (mathTokens.length > 0) {
      ensureKatexLoaded().then((katex) => {
        if (!katex || typeof katex.render !== "function") return;
        const spans = bodyEl.querySelectorAll(".sp-card-math[data-math-idx]");
        spans.forEach((span) => {
          const idx = Number(span.getAttribute("data-math-idx"));
          const tok = mathTokens[idx];
          if (!tok) return;
          try {
            katex.render(tok.expr, span, { displayMode: !!tok.display, throwOnError: false });
          } catch (_e) {}
        });
      });
    }
  }

  function renderCards(forceRebuild) {
    if (
      IS_PDF_STAGE &&
      !state.board.active &&
      typeof window.__spPdfLoadedPage === "number" &&
      window.__spPdfLoadedPage !== state.pdfPage
    ) {
      cardsLayerEl.innerHTML = "";
      lastRenderedCardsSignature = "__pdf_loading__";
      return;
    }

    const activeKey = getEffectiveCardSlideKey();
    const rawList = Array.isArray(state.cardsBySlide[activeKey]) ? state.cardsBySlide[activeKey] : [];
    const visibleCards = IS_STAGE
      ? rawList.filter((c) => c && c.published !== false)
      : rawList.filter((c) => c && typeof c === "object");

    const sig = activeKey + "::" + JSON.stringify(visibleCards);
    if (!forceRebuild && sig === lastRenderedCardsSignature) {
      return;
    }
    lastRenderedCardsSignature = sig;
    cardsLayerEl.innerHTML = "";

    for (const card of visibleCards) {
      const kind = String(card.kind || "text").toLowerCase();
      const theme = card.theme === "dark" || card.theme === "accent" ? card.theme : "light";
      const w = Math.max(0.18, Math.min(0.90, Number.isFinite(card.w) ? card.w : 0.38));
      const maxX = Math.max(0.015, 0.985 - w);
      const x = Math.max(0.015, Math.min(maxX, Number.isFinite(card.x) ? card.x : 0.58));
      const y = Math.max(0.015, Math.min(0.85, Number.isFinite(card.y) ? card.y : 0.08));

      const cardEl = document.createElement("div");
      cardEl.className = `sp-card sp-card-${theme}${card.published === false ? " sp-card-unpublished" : ""}`;
      cardEl.dataset.cardId = String(card.id || "");
      cardEl.style.left = `${(x * 100).toFixed(3)}%`;
      cardEl.style.top = `${(y * 100).toFixed(3)}%`;
      cardEl.style.width = `${(w * 100).toFixed(3)}%`;

      const titleStr = String(card.title || "").trim();
      const headerEl = document.createElement("div");
      headerEl.className = "sp-card-header";
      headerEl.innerHTML =
        `<span class="sp-card-sparkle">${AI_SPARKLE_SVG}</span>` +
        `<span class="sp-card-title">${escapeHtml(titleStr || (kind === "latex" ? "AI 公式" : kind === "svg" ? "AI 图示" : "AI 卡片"))}</span>` +
        (card.published === false ? '<span class="sp-card-preview-badge">仅教师预览</span>' : "");
      cardEl.appendChild(headerEl);

      const bodyEl = document.createElement("div");
      bodyEl.className = `sp-card-body sp-card-body-${kind}`;
      const contentStr = String(card.content || "");

      if (kind === "latex") {
        bodyEl.textContent = contentStr;
        ensureKatexLoaded().then((katex) => {
          if (!katex || typeof katex.render !== "function") return;
          if (!cardEl.isConnected) return;
          try {
            katex.render(contentStr, bodyEl, { displayMode: true, throwOnError: false });
          } catch (_e) {}
        });
      } else if (kind === "svg") {
        const sandboxedImg = buildSandboxedSvgImg(contentStr);
        if (sandboxedImg) {
          bodyEl.appendChild(sandboxedImg);
        } else {
          bodyEl.textContent = "[SVG 内容无法解析]";
        }
      } else {
        renderMarkdownLite(bodyEl, contentStr);
      }

      cardEl.appendChild(bodyEl);
      cardsLayerEl.appendChild(cardEl);
    }
  }

  // ==================== Laser Pointer Renderer ====================
  function renderLaserLoop() {
    const now = performance.now();
    state.laserTrail = state.laserTrail.filter((pt) => now - pt.t < 320);

    laserCtx.setTransform(1, 0, 0, 1, 0, 0);
    laserCtx.clearRect(0, 0, laserCanvas.width, laserCanvas.height);

    if (state.laserTrail.length === 0 && !state.laserActive) {
      state.laserRaf = null;
      return;
    }

    const scaleOpts = applyCanvasViewportMatrix(laserCtx);
    const pxScaleX = scaleOpts.sx;
    const pxScaleY = scaleOpts.sy;
    const wScale = scaleOpts.wScale;

    // Subtle fading tail
    for (let i = 1; i < state.laserTrail.length; i++) {
      const a = state.laserTrail[i - 1];
      const b = state.laserTrail[i];
      const age = (now - b.t) / 320;
      const alpha = Math.max(0, 1 - age) * 0.55;
      laserCtx.strokeStyle = `rgba(255, 45, 45, ${alpha.toFixed(3)})`;
      laserCtx.lineWidth = Math.max(2 * wScale, (1 - age) * 9 * wScale);
      laserCtx.lineCap = "round";
      laserCtx.beginPath();
      laserCtx.moveTo(a.x * pxScaleX, a.y * pxScaleY);
      laserCtx.lineTo(b.x * pxScaleX, b.y * pxScaleY);
      laserCtx.stroke();
    }

    if (state.laserTrail.length > 0) {
      const head = state.laserTrail[state.laserTrail.length - 1];
      const hx = head.x * pxScaleX;
      const hy = head.y * pxScaleY;
      const age = (now - head.t) / 320;
      const alpha = state.laserActive ? 1 : Math.max(0, 1 - age);
      const outerR = 20 * wScale;
      const grad = laserCtx.createRadialGradient(hx, hy, 1 * wScale, hx, hy, outerR);
      grad.addColorStop(0, `rgba(255, 255, 255, ${alpha})`);
      grad.addColorStop(0.28, `rgba(255, 45, 45, ${alpha})`);
      grad.addColorStop(1, "rgba(255, 45, 45, 0)");
      laserCtx.fillStyle = grad;
      laserCtx.beginPath();
      laserCtx.arc(hx, hy, outerR, 0, Math.PI * 2);
      laserCtx.fill();
    }

    state.laserRaf = requestAnimationFrame(renderLaserLoop);
  }

  function updateLaserPoint(x, y, active) {
    state.laserActive = active;
    if (active && x != null && y != null) {
      state.laserTrail.push({ x, y, t: performance.now() });
      if (state.laserTrail.length > 24) state.laserTrail.shift();
    }
    if (!state.laserRaf) {
      state.laserRaf = requestAnimationFrame(renderLaserLoop);
    }
  }

  // ==================== Stroke Hit Testing (Whole-Stroke Eraser) ====================
  function distPointToSeg(px, py, x1, y1, x2, y2) {
    const dx = x2 - x1;
    const dy = y2 - y1;
    const lenSq = dx * dx + dy * dy;
    if (lenSq === 0) return Math.hypot(px - x1, py - y1);
    let t = ((px - x1) * dx + (py - y1) * dy) / lenSq;
    t = Math.max(0, Math.min(1, t));
    return Math.hypot(px - (x1 + t * dx), py - (y1 + t * dy));
  }

  function strokeHitByPoint(stroke, x, y, threshold = 15) {
    const pts = stroke.points;
    if (!pts || pts.length === 0) return false;
    const tol = threshold + (stroke.size || 4) * 0.5;

    if (BOX_DIAGRAM_TOOLS.has(stroke.tool) && pts.length >= 2) {
      const p0 = pts[0];
      const p1 = pts[pts.length - 1];
      let x1 = Math.min(p0[0], p1[0]);
      let y1 = Math.min(p0[1], p1[1]);
      const w = Math.max(12, Math.abs(p1[0] - p0[0]));
      const h = Math.max(12, Math.abs(p1[1] - p0[1]));
      let x2 = x1 + w;
      let y2 = y1 + h;

      if (stroke.tool === "bits8" || stroke.tool === "array") {
        y2 = Math.max(y2, y1 + 22 + 24);
      } else if (stroke.tool === "node_circle") {
        const cx = (p0[0] + p1[0]) / 2;
        const cy = (p0[1] + p1[1]) / 2;
        const rad = Math.max(16, Math.min(w, h) / 2);
        if (Math.abs(Math.hypot(x - cx, y - cy) - rad) <= tol) return true;
        x1 = Math.min(x1, cx - rad);
        y1 = Math.min(y1, cy - rad);
        x2 = Math.max(x2, cx + rad);
        y2 = Math.max(y2, cy + rad);
      } else if (stroke.tool === "triangle") {
        if (
          distPointToSeg(x, y, x1, y1, x1, y2) <= tol ||
          distPointToSeg(x, y, x1, y2, x2, y2) <= tol ||
          distPointToSeg(x, y, x2, y2, x1, y1) <= tol
        ) {
          return true;
        }
      } else if (stroke.tool === "axes") {
        const ox = x1 + w * 0.5;
        const oy = y1 + h * 0.5;
        if (
          distPointToSeg(x, y, x1, oy, x2, oy) <= tol ||
          distPointToSeg(x, y, ox, y1, ox, y2) <= tol
        ) {
          return true;
        }
      } else if (stroke.tool === "number_line") {
        const oy = (p0[1] + p1[1]) / 2;
        const midX = (p0[0] + p1[0]) / 2;
        const spanW = Math.max(128, Math.abs(p1[0] - p0[0]));
        const nx1 = midX - spanW / 2;
        const nx2 = midX + spanW / 2;
        return x >= nx1 - tol && x <= nx2 + tol && Math.abs(y - oy) <= Math.max(28, tol);
      } else if (stroke.tool === "polar") {
        const ox = x1 + w * 0.5;
        const oy = y1 + h * 0.5;
        const maxR = Math.max(12, Math.min(w, h) / 2 - 10);
        const distO = Math.hypot(x - ox, y - oy);
        if (
          Math.abs(distO - maxR) <= tol ||
          distO <= tol ||
          distPointToSeg(x, y, ox, oy, ox + maxR + 10, oy) <= tol
        ) {
          return true;
        }
      }

      return (
        distPointToSeg(x, y, x1, y1, x2, y1) <= tol ||
        distPointToSeg(x, y, x2, y1, x2, y2) <= tol ||
        distPointToSeg(x, y, x2, y2, x1, y2) <= tol ||
        distPointToSeg(x, y, x1, y2, x1, y1) <= tol
      );
    }

    if (pts.length === 1) {
      return Math.hypot(x - pts[0][0], y - pts[0][1]) <= tol;
    }
    for (let i = 1; i < pts.length; i++) {
      if (distPointToSeg(x, y, pts[i - 1][0], pts[i - 1][1], pts[i][0], pts[i][1]) <= tol) {
        return true;
      }
    }
    return false;
  }

  // ==================== WebSocket Sync ====================
  function sendWs(payload) {
    if (state.ws && state.ws.readyState === WebSocket.OPEN) {
      payload.deck = stateKey;
      state.ws.send(JSON.stringify(payload));
    }
  }

  function broadcastCurrentStrokes() {
    const info = getActiveTarget();
    sendWs({
      type: "set_strokes",
      target: info.target,
      slideKey: info.slideKey,
      pageIndex: info.pageIndex,
      strokes: getActiveStrokes(),
    });
  }

  function connectWs() {
    const proto = window.location.protocol === "https:" ? "wss:" : "ws:";
    const tokenSuffix = TOKEN_PARAM ? `&token=${encodeURIComponent(TOKEN_PARAM)}` : "";
    const wsUrl = `${proto}//${window.location.host}/__slidepad__/ws?role=${encodeURIComponent(ROLE)}&deck=${encodeURIComponent(deckPath)}&query=${encodeURIComponent(deckQuery)}${tokenSuffix}`;
    const ws = new WebSocket(wsUrl);
    state.ws = ws;

    ws.onopen = () => {
      state.connected = true;
      updateConnectionUI();
    };

    ws.onclose = () => {
      state.connected = false;
      if (state.activeRemoteStroke) {
        cancelLiveInkRedraw();
        state.activeRemoteStroke = null;
        redrawInk();
      }
      updateConnectionUI();
      setTimeout(connectWs, 1200);
    };

    ws.onerror = () => {
      try {
        ws.close();
      } catch (_e) {}
    };

    ws.onmessage = (ev) => {
      let msg;
      try {
        msg = JSON.parse(ev.data);
      } catch (_e) {
        return;
      }
      handleWsMessage(msg);
    };
  }

  function applyPdfPage(pageIndex) {
    if (!IS_PDF_STAGE) return;
    const parsed = Number(pageIndex);
    let next = Math.max(0, Number.isFinite(parsed) ? Math.floor(parsed) : 0);
    const meta = window.__SLIDEPAD_PDF_META__;
    if (meta && typeof meta.pageCount === "number" && meta.pageCount > 0) {
      next = Math.min(next, meta.pageCount - 1);
    }
    if (state.pdfPage !== next) {
      state.activeRemoteStroke = null;
    }
    state.pdfPage = next;
    if (typeof window.__spSetPdfPage === "function") {
      const applied = window.__spSetPdfPage(next);
      if (typeof applied === "number" && Number.isFinite(applied)) {
        state.pdfPage = applied;
      }
    }
    resizeCanvases();
    redrawInk();
    renderCards();
  }

  function handleWsMessage(msg) {
    switch (msg.type) {
      case "presence": {
        state.clients = msg.clients || state.clients;
        updateConnectionUI();
        break;
      }
      case "navigate_deck": {
        const newDeck = msg.deck;
        const newQuery = msg.query || "";
        if (!newDeck) return;
        const hostSuffix = HOST_PARAM ? `&host=${encodeURIComponent(HOST_PARAM)}` : "";
        let targetUrl;
        if (IS_STAGE && newDeck.toLowerCase().endsWith(".pdf")) {
          const extra = new URLSearchParams(newQuery);
          extra.delete("role");
          extra.delete("host");
          extra.delete("file");
          extra.sort();
          const extraStr = extra.toString();
          targetUrl = `/__slidepad__/pdf-stage?file=${encodeURIComponent(newDeck)}&role=stage${hostSuffix}${extraStr ? "&" + extraStr : ""}`;
        } else {
          const targetParams = new URLSearchParams(newQuery);
          targetParams.delete("role");
          targetParams.delete("host");
          targetParams.delete("token");
          targetParams.sort();
          targetParams.set("role", ROLE);
          if (HOST_PARAM) targetParams.set("host", HOST_PARAM);
          if (IS_PAD && TOKEN_PARAM) targetParams.set("token", TOKEN_PARAM);
          targetUrl = `/slides/${encodeDeckPath(newDeck)}?${targetParams.toString()}`;
        }

        let curUrl;
        if (IS_PDF_STAGE) {
          const curExtra = new URLSearchParams(window.location.search);
          curExtra.delete("role");
          curExtra.delete("host");
          curExtra.delete("token");
          curExtra.delete("file");
          curExtra.sort();
          const curExtraStr = curExtra.toString();
          curUrl = `/__slidepad__/pdf-stage?file=${encodeURIComponent(deckPath)}&role=${encodeURIComponent(ROLE)}${hostSuffix}${curExtraStr ? "&" + curExtraStr : ""}`;
        } else {
          const curParams = new URLSearchParams(window.location.search);
          curParams.delete("role");
          curParams.delete("host");
          curParams.delete("token");
          curParams.sort();
          curParams.set("role", ROLE);
          if (HOST_PARAM) curParams.set("host", HOST_PARAM);
          if (IS_PAD && TOKEN_PARAM) curParams.set("token", TOKEN_PARAM);
          curUrl = `/slides/${encodeDeckPath(deckPath)}?${curParams.toString()}`;
        }

        if (targetUrl !== curUrl) {
          window.location.href = targetUrl;
        }
        break;
      }
      case "sync_full": {
        state.activeRemoteStroke = null;
        state.activeLocalStroke = null;
        const normalizedStrokes = {};
        if (msg.strokes && typeof msg.strokes === "object") {
          for (const [rawKey, list] of Object.entries(msg.strokes)) {
            if (Array.isArray(list)) {
              normalizedStrokes[normalizeSlideKey(rawKey)] = list;
            }
          }
        }
        state.strokesBySlide = normalizedStrokes;
        const normalizedCards = {};
        if (msg.cards && typeof msg.cards === "object") {
          for (const [rawKey, clist] of Object.entries(msg.cards)) {
            if (Array.isArray(clist)) {
              const sk = normalizeCardSlideKey(rawKey);
              const clean = IS_STAGE
                ? clist.filter((c) => c && typeof c === "object" && c.published !== false)
                : clist.filter((c) => c && typeof c === "object");
              if (clean.length > 0) normalizedCards[sk] = clean;
            }
          }
        }
        state.cardsBySlide = normalizedCards;
        state.undoStacks = {};
        state.redoStacks = {};
        if (msg.board) state.board = msg.board;
        if (msg.curtain && typeof msg.curtain === "object") {
          state.curtain.enabled = !!msg.curtain.enabled;
          if (typeof msg.curtain.fraction === "number" && Number.isFinite(msg.curtain.fraction)) {
            state.curtain.fraction = Math.max(0.08, Math.min(0.88, msg.curtain.fraction));
          }
        }
        state.viewport = msg.viewport && typeof msg.viewport === "object"
          ? clampViewport(msg.viewport)
          : { scale: 1, offsetX: 0, offsetY: 0 };
        const blankSrc = msg.blank && typeof msg.blank === "object" ? msg.blank : null;
        state.blank.mode = blankSrc && (blankSrc.mode === "black" || blankSrc.mode === "white")
          ? blankSrc.mode
          : "none";
        applyRemoteTimerState(msg.timer);
        if (msg.clients) state.clients = msg.clients;
        applyBoardUI();
        applyCurtainUI();
        applyViewportTransform();
        applyBlankUI();
        if (IS_PDF_STAGE && msg.pdfPage !== undefined) {
          applyPdfPage(msg.pdfPage);
        } else if (msg.reveal) {
          applyRemoteRevealState(msg.reveal);
        }
        resizeCanvases();
        redrawInk();
        renderCards(true);
        updateConnectionUI();
        break;
      }
      case "reveal_state": {
        if (msg.state) applyRemoteRevealState(msg.state);
        break;
      }
      case "pdf_state": {
        const rawPage = msg.pageIndex !== undefined ? msg.pageIndex : msg.page;
        if (rawPage !== undefined) {
          applyPdfPage(rawPage);
        }
        break;
      }
      case "nav_command": {
        const act = String(msg.action || "").toLowerCase();
        if (state.board.active) {
          if (act === "next" || act === "down") {
            const maxIdx = Math.max(0, (state.board.pages ? state.board.pages.length : 1) - 1);
            const nextIdx = Math.min(maxIdx, (state.board.pageIndex || 0) + 1);
            if (nextIdx !== state.board.pageIndex) {
              state.board.pageIndex = nextIdx;
              applyBoardUI();
              redrawInk();
              sendWs({ type: "board_state", pageIndex: state.board.pageIndex });
            }
          } else if (act === "prev" || act === "up") {
            const prevIdx = Math.max(0, (state.board.pageIndex || 0) - 1);
            if (prevIdx !== state.board.pageIndex) {
              state.board.pageIndex = prevIdx;
              applyBoardUI();
              redrawInk();
              sendWs({ type: "board_state", pageIndex: state.board.pageIndex });
            }
          }
          break;
        }
        if (IS_PDF_STAGE) {
          if (act === "next" || act === "down") {
            const meta = window.__SLIDEPAD_PDF_META__;
            const maxPage = meta && meta.pageCount > 0 ? meta.pageCount - 1 : 0;
            const next = Math.min(maxPage, (state.pdfPage || 0) + 1);
            if (next !== state.pdfPage) {
              applyPdfPage(next);
              sendWs({ type: "pdf_state", pageIndex: state.pdfPage });
            }
          } else if (act === "prev" || act === "up") {
            const prev = Math.max(0, (state.pdfPage || 0) - 1);
            if (prev !== state.pdfPage) {
              applyPdfPage(prev);
              sendWs({ type: "pdf_state", pageIndex: state.pdfPage });
            }
          }
          break;
        }
        const rev = getReveal();
        if (!rev) break;
        try {
          if (act === "next" && typeof rev.next === "function") rev.next();
          else if (act === "prev" && typeof rev.prev === "function") rev.prev();
          else if (act === "up" && typeof rev.up === "function") rev.up();
          else if (act === "down" && typeof rev.down === "function") rev.down();
        } catch (_e) {}
        break;
      }
      case "stroke_start": {
        if (!msg.stroke || typeof msg.stroke !== "object") break;
        if (msg.target) {
          const isBoardTarget = msg.target === "board";
          if (isBoardTarget !== !!state.board.active) break;
          if (isBoardTarget) {
            if (typeof msg.pageIndex === "number" && msg.pageIndex !== state.board.pageIndex) {
              break;
            }
          } else if (
            msg.slideKey &&
            normalizeSlideKey(msg.slideKey) !== normalizeSlideKey(getCurrentSlideKey())
          ) {
            break;
          }
        }
        const incomingPts = Array.isArray(msg.stroke.points)
          ? msg.stroke.points.slice(0, MAX_LIVE_STROKE_POINTS)
          : [];
        state.activeRemoteStroke = Object.assign({}, msg.stroke, { points: incomingPts });
        scheduleLiveInkRedraw();
        break;
      }
      case "stroke_points": {
        if (
          state.activeRemoteStroke &&
          msg.strokeId === state.activeRemoteStroke.id &&
          Array.isArray(msg.points) &&
          msg.points.length > 0
        ) {
          if (TWO_PT_TOOLS.has(state.activeRemoteStroke.tool)) {
            const startPt = state.activeRemoteStroke.points[0];
            const endPt = msg.points[msg.points.length - 1];
            if (startPt && endPt) {
              state.activeRemoteStroke.points = [startPt, endPt];
            }
          } else {
            const pts = state.activeRemoteStroke.points;
            const remaining = MAX_LIVE_STROKE_POINTS - pts.length;
            if (remaining > 0) {
              if (msg.points.length <= remaining) {
                pts.push(...msg.points);
              } else {
                pts.push(...msg.points.slice(0, remaining));
              }
            }
          }
          scheduleLiveInkRedraw();
        }
        break;
      }
      case "stroke_cancel": {
        if (
          state.activeRemoteStroke &&
          (!msg.strokeId || state.activeRemoteStroke.id === msg.strokeId)
        ) {
          cancelLiveInkRedraw();
          state.activeRemoteStroke = null;
          redrawInk();
        }
        break;
      }
      case "stroke_end": {
        cancelLiveInkRedraw();
        state.activeRemoteStroke = null;
        if (msg.stroke) {
          if (msg.target === "board") {
            const idx = msg.pageIndex ?? state.board.pageIndex;
            while (state.board.pages.length <= idx) state.board.pages.push([]);
            state.board.pages[idx].push(msg.stroke);
          } else {
            const sk = normalizeSlideKey(msg.slideKey);
            state.strokesBySlide[sk] = state.strokesBySlide[sk] || [];
            state.strokesBySlide[sk].push(msg.stroke);
          }
          redrawInk();
        }
        break;
      }
      case "set_strokes": {
        cancelLiveInkRedraw();
        state.activeRemoteStroke = null;
        const nextStrokes = Array.isArray(msg.strokes) ? msg.strokes : [];
        if (msg.target === "board") {
          const idx = msg.pageIndex ?? state.board.pageIndex;
          while (state.board.pages.length <= idx) state.board.pages.push([]);
          state.board.pages[idx] = nextStrokes;
        } else {
          const sk = normalizeSlideKey(msg.slideKey);
          state.strokesBySlide[sk] = nextStrokes;
        }
        redrawInk();
        break;
      }
      case "board_state": {
        state.activeRemoteStroke = null;
        if (msg.board) {
          state.board = msg.board;
          applyBoardUI();
          resizeCanvases();
        }
        break;
      }
      case "curtain_state": {
        const src = msg.curtain && typeof msg.curtain === "object" ? msg.curtain : msg;
        if (src.enabled !== undefined) state.curtain.enabled = !!src.enabled;
        if (typeof src.fraction === "number" && Number.isFinite(src.fraction)) {
          state.curtain.fraction = Math.max(0.08, Math.min(0.88, src.fraction));
        }
        applyCurtainUI();
        break;
      }
      case "viewport_state": {
        const baseSrc = msg.viewport && typeof msg.viewport === "object" ? Object.assign({}, msg.viewport) : Object.assign({}, msg);
        if ("slideRect" in msg && !("slideRect" in baseSrc)) {
          baseSrc.slideRect = msg.slideRect;
        }
        state.viewport = clampViewport(baseSrc, state.viewport);
        scheduleViewportTransform();
        break;
      }
      case "blank_state": {
        const src = msg.blank && typeof msg.blank === "object" ? msg.blank : msg;
        setBlankMode(src.mode, false);
        break;
      }
      case "timer_state": {
        const src = msg.timer && typeof msg.timer === "object" ? msg.timer : msg;
        applyRemoteTimerState(src);
        break;
      }
      case "laser": {
        updateLaserPoint(msg.x, msg.y, !!msg.active);
        break;
      }
      case "dom_event": {
        applyRemoteDomEvent(msg);
        break;
      }
      case "card_upsert": {
        if (msg.card && typeof msg.card === "object") {
          const sk = normalizeCardSlideKey(msg.slideKey);
          const card = msg.card;
          if (IS_STAGE && card.published === false) {
            if (Array.isArray(state.cardsBySlide[sk])) {
              state.cardsBySlide[sk] = state.cardsBySlide[sk].filter((c) => c && c.id !== card.id);
            }
            renderCards();
            break;
          }
          const list = Array.isArray(state.cardsBySlide[sk]) ? state.cardsBySlide[sk].slice() : [];
          const idx = list.findIndex((c) => c && c.id === card.id);
          if (idx >= 0) list[idx] = card;
          else list.push(card);
          state.cardsBySlide[sk] = list;
          renderCards();
        }
        break;
      }
      case "card_remove": {
        const cid = String(msg.cardId || msg.id || "").trim();
        if (cid) {
          if (msg.slideKey) {
            const sk = normalizeCardSlideKey(msg.slideKey);
            if (Array.isArray(state.cardsBySlide[sk])) {
              state.cardsBySlide[sk] = state.cardsBySlide[sk].filter((c) => c && c.id !== cid);
              if (state.cardsBySlide[sk].length === 0) delete state.cardsBySlide[sk];
            }
          } else {
            for (const sk of Object.keys(state.cardsBySlide)) {
              state.cardsBySlide[sk] = (state.cardsBySlide[sk] || []).filter((c) => c && c.id !== cid);
              if (state.cardsBySlide[sk].length === 0) delete state.cardsBySlide[sk];
            }
          }
          renderCards();
        }
        break;
      }
      case "card_clear": {
        const rawSk = String(msg.slideKey || "").trim();
        if (rawSk) {
          const sk = normalizeCardSlideKey(rawSk);
          delete state.cardsBySlide[sk];
        } else {
          state.cardsBySlide = {};
        }
        renderCards();
        break;
      }
    }
  }

  // ==================== Reveal.js Sync ====================
  function applyRemoteRevealState(revState) {
    const rev = getReveal();
    if (!rev || (rev.isReady && !rev.isReady())) {
      state.pendingRevealState = revState;
      return;
    }
    let changed = false;
    state.suppressRevealSync = true;
    clearTimeout(state.suppressRevealTimer);
    try {
      const cur = rev.getState();
      if (cur.indexh !== revState.indexh || cur.indexv !== revState.indexv) {
        state.activeRemoteStroke = null;
      }
      if (
        cur.indexh !== revState.indexh ||
        cur.indexv !== revState.indexv ||
        cur.indexf !== revState.indexf ||
        !!cur.overview !== !!revState.overview
      ) {
        changed = true;
        rev.setState(revState);
      }
    } catch (_e) {}
    if (!changed) {
      state.suppressRevealSync = false;
      updateNavButtons();
      return;
    }
    state.suppressRevealTimer = setTimeout(() => {
      state.suppressRevealTimer = null;
      state.suppressRevealSync = false;
      resizeCanvases();
      updateNavButtons();
    }, 60);
  }

  function bindRevealEvents() {
    const rev = getReveal();
    if (!rev) {
      setTimeout(bindRevealEvents, 150);
      return;
    }

    const onRevealChange = () => {
      resizeCanvases();
      updateNavButtons();
      if (state.suppressRevealSync) return;
      try {
        const s = rev.getState();
        sendWs({
          type: "reveal_state",
          state: {
            indexh: s.indexh || 0,
            indexv: s.indexv || 0,
            indexf: s.indexf ?? -1,
            overview: !!s.overview,
          },
        });
      } catch (_e) {}
    };

    rev.on("ready", () => {
      if (state.pendingRevealState) {
        const p = state.pendingRevealState;
        state.pendingRevealState = null;
        applyRemoteRevealState(p);
      }
      resizeCanvases();
      updateNavButtons();
    });
    rev.on("slidechanged", () => {
      state.activeRemoteStroke = null;
      onRevealChange();
    });
    rev.on("fragmentshown", onRevealChange);
    rev.on("fragmenthidden", onRevealChange);
    rev.on("overviewshown", onRevealChange);
    rev.on("overviewhidden", onRevealChange);
    rev.on("resize", () => resizeCanvases());

    if (rev.isReady && rev.isReady()) {
      if (state.pendingRevealState) {
        const p = state.pendingRevealState;
        state.pendingRevealState = null;
        applyRemoteRevealState(p);
      }
      resizeCanvases();
      updateNavButtons();
    }
  }

  // ==================== Interactive DOM Event Sync ====================
  function buildDomSelector(el) {
    if (!el || el === document.body || el === document.documentElement) return null;
    if (el.id && document.querySelectorAll(`#${CSS.escape(el.id)}`).length === 1) {
      return `#${CSS.escape(el.id)}`;
    }
    const parts = [];
    let node = el;
    while (node && node.nodeType === 1 && node !== document.body) {
      if (node.id && document.querySelectorAll(`#${CSS.escape(node.id)}`).length === 1) {
        parts.unshift(`#${CSS.escape(node.id)}`);
        break;
      }
      const tag = node.tagName.toLowerCase();
      let idx = 1;
      let sib = node.previousElementSibling;
      while (sib) {
        if (sib.tagName === node.tagName) idx++;
        sib = sib.previousElementSibling;
      }
      parts.unshift(`${tag}:nth-of-type(${idx})`);
      node = node.parentElement;
    }
    return parts.join(" > ");
  }

  function isSlidePadOwnUI(el) {
    return !!(
      el &&
      el.closest &&
      (el.closest("#sp-toolbar") ||
        el.closest("#sp-board-header") ||
        el.closest("#sp-stage-badge") ||
        el.closest("#sp-curtain") ||
        el.closest("#sp-cards-layer") ||
        el.closest("#sp-blank-overlay") ||
        el.closest("#sp-timer-pill"))
    );
  }

  function bindDomSync() {
    if (!IS_PAD) return;

    document.addEventListener(
      "click",
      (ev) => {
        if (state.suppressDomEcho || state.board.active) return;
        const target = ev.target;
        if (!target || isSlidePadOwnUI(target)) return;
        // Skip Reveal's built-in arrows/progress bar (already synced via Reveal.setState)
        if (target.closest(".reveal .controls, .reveal .progress, #fs-btn")) return;

        const interactive =
          target.closest(
            "button, a, summary, input, label, select, [onclick], .click, .run, .fd-btn, .g-b, .g-skip, .g-sub, .pyrun, .pylock, .pbtn, .hot, .lamp, .pane, .no, .fold, .fix, .sq, .pop div"
          ) || target;

        if (!interactive.closest(".reveal") && !interactive.id) return;
        const sel = buildDomSelector(interactive);
        if (!sel) return;
        sendWs({
          type: "dom_event",
          event: "click",
          selector: sel,
          slideKey: getCurrentSlideKey(),
        });
      },
      true
    );

    let inputTimer = null;
    const syncInput = (ev) => {
      if (state.suppressDomEcho) return;
      const el = ev.target;
      if (!el || isSlidePadOwnUI(el)) return;
      if (!el.matches("input, textarea, select")) return;
      const sel = buildDomSelector(el);
      if (!sel) return;
      clearTimeout(inputTimer);
      inputTimer = setTimeout(() => {
        sendWs({
          type: "dom_event",
          event: "input",
          selector: sel,
          value: el.value,
          checked: el.type === "checkbox" || el.type === "radio" ? el.checked : undefined,
        });
      }, 70);
    };
    document.addEventListener("input", syncInput, true);
    document.addEventListener("change", syncInput, true);

    for (const evtName of ["play", "pause", "seeked"]) {
      document.addEventListener(
        evtName,
        (ev) => {
          if (state.suppressDomEcho) return;
          const el = ev.target;
          if (!el || !el.matches || !el.matches("video, audio")) return;
          const sel = buildDomSelector(el);
          if (!sel) return;
          sendWs({
            type: "dom_event",
            event: "media",
            action: evtName,
            selector: sel,
            currentTime: el.currentTime || 0,
          });
        },
        true
      );
    }
  }

  function applyRemoteDomEvent(msg) {
    if (!msg.selector) return;
    let el = null;
    try {
      el = document.querySelector(msg.selector);
    } catch (_e) {
      return;
    }
    if (!el) return;

    state.suppressDomEcho = true;
    clearTimeout(state.suppressDomEchoTimer);
    try {
      if (msg.event === "click") {
        el.click();
      } else if (msg.event === "input") {
        if (msg.checked !== undefined) el.checked = !!msg.checked;
        if (msg.value !== undefined) el.value = msg.value;
        el.dispatchEvent(new Event("input", { bubbles: true }));
        el.dispatchEvent(new Event("change", { bubbles: true }));
      } else if (msg.event === "media" && typeof el.play === "function") {
        if (typeof msg.currentTime === "number" && Math.abs(el.currentTime - msg.currentTime) > 0.35) {
          el.currentTime = msg.currentTime;
        }
        if (msg.action === "play") {
          const p = el.play();
          if (p && typeof p.catch === "function") {
            p.catch(() => {
              // Browser blocked unmuted autoplay before user interaction; fallback to muted play
              el.muted = true;
              el.play().catch(() => {});
              showToast("浏览器限制自动播放声音，已静音播放（点击大屏任意处即可恢复声音）", 3000);
            });
          }
        } else if (msg.action === "pause") {
          el.pause();
        }
      }
    } catch (_e) {}
    state.suppressDomEchoTimer = setTimeout(() => {
      state.suppressDomEchoTimer = null;
      state.suppressDomEcho = false;
    }, 80);
  }

  // ==================== Drawing & Apple Pencil Separation ====================
  let pendingPointsBatch = [];
  let batchRaf = null;
  let lastLaserSent = 0;

  function flushPointsBatch() {
    batchRaf = null;
    if (!state.activeLocalStroke || pendingPointsBatch.length === 0) return;
    sendWs({
      type: "stroke_points",
      strokeId: state.activeLocalStroke.id,
      points: pendingPointsBatch,
    });
    pendingPointsBatch = [];
  }

  function shouldCapturePointer(ev) {
    if (!IS_PAD) return false;
    if (isSlidePadOwnUI(ev.target)) return false;

    // Laser & Scratchpad Board capture any pointer (pencil, touch, mouse)
    if (state.tool === "laser" || state.board.active) return true;

    // Pen-only mode: Apple Pencil ('pen') always draws; finger ('touch') passes through natively!
    if (state.penOnly) {
      return ev.pointerType === "pen";
    }
    // Full-touch draw mode: pen, touch, and primary mouse button all draw
    return ev.pointerType === "pen" || ev.pointerType === "touch" || (ev.pointerType === "mouse" && ev.button === 0);
  }

  function updateCaptureModeClass() {
    if (!IS_PAD) return;
    const captureAll = !state.penOnly || state.board.active || state.tool === "laser";
    document.body.classList.toggle("sp-capture-all", captureAll);
  }

  function bindDrawingEvents() {
    if (!IS_PAD) return;

    // Crucial for iPadOS Safari: stop page scroll/zoom/Scribble ONLY for Apple Pencil touches!
    const preventStylusTouch = (ev) => {
      if (isSlidePadOwnUI(ev.target)) return;
      const touches = ev.changedTouches || ev.touches;
      let isStylus = false;
      for (let i = 0; i < touches.length; i++) {
        if (touches[i].touchType === "stylus") {
          isStylus = true;
          break;
        }
      }
      if (isStylus || !state.penOnly || state.board.active || state.tool === "laser") {
        ev.preventDefault();
      }
    };
    window.addEventListener("touchstart", preventStylusTouch, { passive: false, capture: true });
    window.addEventListener("touchmove", preventStylusTouch, { passive: false, capture: true });

    window.addEventListener(
      "pointerdown",
      (ev) => {
        if (!shouldCapturePointer(ev)) return;
        if (state.activePointerId !== null) return;

        ev.preventDefault();
        ev.stopPropagation();

        state.activePointerId = ev.pointerId;
        document.body.classList.add("sp-drawing-pencil");
        try {
          inkCanvas.setPointerCapture(ev.pointerId);
        } catch (_e) {}

        const [x, y] = clientToLogical(ev.clientX, ev.clientY);

        if (state.tool === "laser") {
          updateLaserPoint(x, y, true);
          sendWs({ type: "laser", x, y, active: true });
          return;
        }

        if (state.tool === "eraser") {
          state.erasedInDrag = false;
          eraseAt(x, y);
          return;
        }

        const rawP = ev.pointerType === "pen" && ev.pressure > 0 ? ev.pressure : 0.5;
        state.lastPressure = rawP;
        const stroke = {
          id: `${Date.now().toString(36)}_${Math.random().toString(36).slice(2, 7)}`,
          tool: state.tool,
          color: state.color,
          size: state.tool === "highlighter" ? 26 : state.size,
          points: [[round1(x), round1(y), round2(rawP)]],
        };
        state.activeLocalStroke = stroke;
        pendingPointsBatch = [];

        const info = getActiveTarget();
        sendWs({
          type: "stroke_start",
          target: info.target,
          slideKey: info.slideKey,
          pageIndex: info.pageIndex,
          stroke,
        });
        redrawInk();
      },
      true
    );

    window.addEventListener(
      "pointermove",
      (ev) => {
        if (state.activePointerId !== ev.pointerId) return;
        ev.preventDefault();
        ev.stopPropagation();

        const events = typeof ev.getCoalescedEvents === "function" ? ev.getCoalescedEvents() : [ev];
        const sampleEvents = events.length > 0 ? events : [ev];

        if (state.tool === "laser") {
          const lastEv = sampleEvents[sampleEvents.length - 1];
          const [x, y] = clientToLogical(lastEv.clientX, lastEv.clientY);
          updateLaserPoint(x, y, true);
          const now = performance.now();
          if (now - lastLaserSent >= 16) {
            lastLaserSent = now;
            sendWs({ type: "laser", x: round1(x), y: round1(y), active: true });
          }
          return;
        }

        if (state.tool === "eraser") {
          for (const ce of sampleEvents) {
            const [x, y] = clientToLogical(ce.clientX, ce.clientY);
            eraseAt(x, y);
          }
          return;
        }

        const stroke = state.activeLocalStroke;
        if (!stroke) return;

        if (TWO_PT_TOOLS.has(stroke.tool)) {
          const lastEv = sampleEvents[sampleEvents.length - 1];
          const [x, y] = clientToLogical(lastEv.clientX, lastEv.clientY);
          const pt = [round1(x), round1(y), 0.5];
          stroke.points = [stroke.points[0], pt];
          pendingPointsBatch = [pt];
        } else {
          for (const ce of sampleEvents) {
            const [x, y] = clientToLogical(ce.clientX, ce.clientY);
            const prev = stroke.points[stroke.points.length - 1];
            if (Math.hypot(x - prev[0], y - prev[1]) < 0.9) continue;
            const rawP = ce.pointerType === "pen" && ce.pressure > 0 ? ce.pressure : 0.5;
            const smoothP = state.lastPressure * 0.65 + rawP * 0.35;
            state.lastPressure = smoothP;
            const pt = [round1(x), round1(y), round2(smoothP)];
            stroke.points.push(pt);
            pendingPointsBatch.push(pt);
          }
        }

        if (pendingPointsBatch.length > 0 && !batchRaf) {
          batchRaf = requestAnimationFrame(flushPointsBatch);
        }
        redrawInk();
      },
      true
    );

    const finishPointer = (ev) => {
      if (state.activePointerId !== ev.pointerId) return;
      ev.preventDefault();
      ev.stopPropagation();

      state.activePointerId = null;
      document.body.classList.remove("sp-drawing-pencil");
      try {
        inkCanvas.releasePointerCapture(ev.pointerId);
      } catch (_e) {}

      if (state.tool === "laser") {
        updateLaserPoint(null, null, false);
        sendWs({ type: "laser", active: false });
        return;
      }

      if (state.tool === "eraser") {
        state.erasedInDrag = false;
        return;
      }

      const stroke = state.activeLocalStroke;
      state.activeLocalStroke = null;
      if (batchRaf) {
        cancelAnimationFrame(batchRaf);
        batchRaf = null;
      }
      pendingPointsBatch = [];

      if (stroke) {
        pushUndoSnapshot();
        getActiveStrokes().push(stroke);
        const info = getActiveTarget();
        sendWs({
          type: "stroke_end",
          target: info.target,
          slideKey: info.slideKey,
          pageIndex: info.pageIndex,
          stroke,
        });
        redrawInk();
      }
    };

    window.addEventListener("pointerup", finishPointer, true);
    window.addEventListener("pointercancel", finishPointer, true);
  }

  function eraseAt(x, y) {
    const strokes = getActiveStrokes();
    const kept = [];
    let removedAny = false;
    for (const s of strokes) {
      if (strokeHitByPoint(s, x, y)) removedAny = true;
      else kept.push(s);
    }
    if (removedAny) {
      if (!state.erasedInDrag) {
        pushUndoSnapshot();
        state.erasedInDrag = true;
      }
      setActiveStrokes(kept);
      redrawInk();
      broadcastCurrentStrokes();
    }
  }

  function round1(v) {
    return Math.round(v * 10) / 10;
  }
  function round2(v) {
    return Math.round(v * 100) / 100;
  }

  // ==================== Undo / Redo / Clear / Export ====================
  function doUndo() {
    const { stackKey } = getActiveTarget();
    const u = state.undoStacks[stackKey];
    if (!u || u.length === 0) return;
    if (!state.redoStacks[stackKey]) state.redoStacks[stackKey] = [];
    state.redoStacks[stackKey].push(JSON.parse(JSON.stringify(getActiveStrokes())));
    setActiveStrokes(u.pop());
    redrawInk();
    broadcastCurrentStrokes();
  }

  function doRedo() {
    const { stackKey } = getActiveTarget();
    const r = state.redoStacks[stackKey];
    if (!r || r.length === 0) return;
    if (!state.undoStacks[stackKey]) state.undoStacks[stackKey] = [];
    state.undoStacks[stackKey].push(JSON.parse(JSON.stringify(getActiveStrokes())));
    setActiveStrokes(r.pop());
    redrawInk();
    broadcastCurrentStrokes();
  }

  function doClearPage() {
    const hadStrokes = getActiveStrokes().length > 0;
    if (hadStrokes) {
      pushUndoSnapshot();
    }
    state.activeRemoteStroke = null;
    state.activeLocalStroke = null;
    setActiveStrokes([]);
    redrawInk();
    broadcastCurrentStrokes();
    showToast("已清空本页板书");
  }

  function exportCurrentBoardPng() {
    const out = document.createElement("canvas");
    out.width = 2560;
    out.height = 1440;
    const ctx = out.getContext("2d");
    if (state.board.active) {
      ctx.fillStyle = state.board.bg === "dark" ? "#151B3C" : "#FBFCFE";
      ctx.fillRect(0, 0, out.width, out.height);
    }
    ctx.setTransform(out.width / LOGICAL_W, 0, 0, out.height / LOGICAL_H, 0, 0);
    for (const s of getActiveStrokes()) drawStroke(ctx, s);
    const link = document.createElement("a");
    const tag = state.board.active
      ? `board_p${state.board.pageIndex + 1}`
      : `slide_${getCurrentSlideKey()}`;
    link.download = `${deckPath.replace(/\.html$/i, "")}_${tag}.png`;
    link.href = out.toDataURL("image/png");
    link.click();
    showToast("已导出高清板书 PNG");
  }

  // ==================== Scratchpad Board UI ====================
  let boardHeaderEl = null;
  function buildBoardHeader() {
    if (!IS_PAD) return;
    boardHeaderEl = document.createElement("div");
    boardHeaderEl.id = "sp-board-header";
    boardHeaderEl.innerHTML = `
      <span style="font-weight:700;color:#F2B53C;">草稿白板</span>
      <span class="sp-b-sep"></span>
      <button data-bg="grid">方格</button>
      <button data-bg="white">白板</button>
      <button data-bg="dark">黑板</button>
      <span class="sp-b-sep"></span>
      <button id="sp-bp-prev">‹</button>
      <span id="sp-bp-label" style="min-width:34px;text-align:center;font-variant-numeric:tabular-nums;">1/1</span>
      <button id="sp-bp-next">›</button>
      <button id="sp-bp-add">+ 新页</button>
      <span class="sp-b-sep"></span>
      <button class="exit-btn" id="sp-bp-exit">回课件</button>
    `;
    document.body.appendChild(boardHeaderEl);

    boardHeaderEl.querySelectorAll("button[data-bg]").forEach((btn) => {
      btn.addEventListener("click", () => {
        const bg = btn.getAttribute("data-bg");
        state.board.bg = bg;
        // Auto switch ink color if invisible on new background
        if (bg === "dark" && state.color === "#151B3C") selectColor("#FFFFFF");
        if (bg !== "dark" && state.color === "#FFFFFF") selectColor("#151B3C");
        applyBoardUI();
        sendWs({ type: "board_state", bg });
      });
    });

    boardHeaderEl.querySelector("#sp-bp-prev").addEventListener("click", () => {
      if (state.board.pageIndex > 0) {
        state.board.pageIndex--;
        applyBoardUI();
        redrawInk();
        sendWs({ type: "board_state", pageIndex: state.board.pageIndex });
      }
    });

    boardHeaderEl.querySelector("#sp-bp-next").addEventListener("click", () => {
      if (state.board.pageIndex < state.board.pages.length - 1) {
        state.board.pageIndex++;
        applyBoardUI();
        redrawInk();
        sendWs({ type: "board_state", pageIndex: state.board.pageIndex });
      }
    });

    boardHeaderEl.querySelector("#sp-bp-add").addEventListener("click", () => {
      state.board.pages.push([]);
      state.board.pageIndex = state.board.pages.length - 1;
      applyBoardUI();
      redrawInk();
      sendWs({ type: "board_state", addPage: true });
    });

    boardHeaderEl.querySelector("#sp-bp-exit").addEventListener("click", () => {
      toggleBoard(false);
    });
  }

  function toggleBoard(force) {
    state.board.active = typeof force === "boolean" ? force : !state.board.active;
    if (state.board.active && state.board.bg === "dark" && state.color === "#151B3C") {
      selectColor("#FFFFFF");
    }
    applyBoardUI();
    resizeCanvases();
    sendWs({
      type: "board_state",
      active: state.board.active,
      bg: state.board.bg,
      pageIndex: state.board.pageIndex,
    });
  }

  function applyBoardUI() {
    boardBg.className = `bg-${state.board.bg || "grid"}${state.board.active ? " active" : ""}`;
    if (boardHeaderEl) {
      boardHeaderEl.classList.toggle("active", state.board.active);
      boardHeaderEl.querySelectorAll("button[data-bg]").forEach((b) => {
        b.classList.toggle("on", b.getAttribute("data-bg") === state.board.bg);
      });
      const lbl = boardHeaderEl.querySelector("#sp-bp-label");
      if (lbl) lbl.textContent = `${state.board.pageIndex + 1}/${state.board.pages.length}`;
    }
    const boardBtn = document.getElementById("sp-tool-board");
    if (boardBtn) boardBtn.classList.toggle("board-on", state.board.active);
    updateCaptureModeClass();
    renderCards();
  }

  // ==================== Stage UI (Ultra-Clean HDMI / Screen-Share Mode) ====================
  let stageBadgeEl = null;
  let stageFadeTimer = null;

  function buildStageUI() {
    if (!IS_STAGE) return;
    stageBadgeEl = document.createElement("div");
    stageBadgeEl.id = "sp-stage-badge";
    stageBadgeEl.innerHTML = `<span class="dot"></span><span class="txt">连接同步中…</span>`;
    if (IS_MAC_APP) {
      stageBadgeEl.style.cursor = "default";
    } else {
      stageBadgeEl.title = "点击全屏显示 (F)";
      stageBadgeEl.addEventListener("click", () => {
        if (!document.fullscreenElement && document.documentElement.requestFullscreen) {
          document.documentElement.requestFullscreen().catch(() => {});
        }
      });
    }
    document.body.appendChild(stageBadgeEl);

    window.addEventListener(
      "keydown",
      (ev) => {
        if (ev.metaKey || ev.ctrlKey || ev.altKey) return;
        const t = ev.target;
        if (
          t &&
          (t.tagName === "INPUT" ||
            t.tagName === "TEXTAREA" ||
            t.tagName === "SELECT" ||
            t.isContentEditable)
        ) {
          return;
        }

        if (ev.key === "f" || ev.key === "F") {
          if (IS_MAC_APP) {
            // Block Reveal.js HTML5 requestFullscreen() inside native Mac StageWindow;
            // let native StageWindow handle F / Esc cleanly.
            ev.stopImmediatePropagation();
            return;
          }
          if (IS_PDF_STAGE) {
            ev.preventDefault();
            if (!document.fullscreenElement && document.documentElement.requestFullscreen) {
              document.documentElement.requestFullscreen().catch(() => {});
            } else if (document.fullscreenElement && document.exitFullscreen) {
              document.exitFullscreen().catch(() => {});
            }
          }
          return;
        }

        if (IS_PDF_STAGE) {
          if (
            ev.key === "ArrowRight" ||
            ev.key === "ArrowDown" ||
            ev.key === "PageDown" ||
            ev.key === " "
          ) {
            ev.preventDefault();
            if (state.board.active) {
              const maxIdx = Math.max(0, (state.board.pages ? state.board.pages.length : 1) - 1);
              const nextIdx = Math.min(maxIdx, (state.board.pageIndex || 0) + 1);
              if (nextIdx !== state.board.pageIndex) {
                state.board.pageIndex = nextIdx;
                applyBoardUI();
                redrawInk();
                sendWs({ type: "board_state", pageIndex: state.board.pageIndex });
              }
            } else {
              const meta = window.__SLIDEPAD_PDF_META__;
              const maxPage = meta && meta.pageCount > 0 ? meta.pageCount - 1 : 0;
              const next = Math.min(maxPage, (state.pdfPage || 0) + 1);
              if (next !== state.pdfPage) {
                applyPdfPage(next);
                sendWs({ type: "pdf_state", pageIndex: state.pdfPage });
              }
            }
            return;
          }
          if (
            ev.key === "ArrowLeft" ||
            ev.key === "ArrowUp" ||
            ev.key === "PageUp"
          ) {
            ev.preventDefault();
            if (state.board.active) {
              const prevIdx = Math.max(0, (state.board.pageIndex || 0) - 1);
              if (prevIdx !== state.board.pageIndex) {
                state.board.pageIndex = prevIdx;
                applyBoardUI();
                redrawInk();
                sendWs({ type: "board_state", pageIndex: state.board.pageIndex });
              }
            } else {
              const prev = Math.max(0, (state.pdfPage || 0) - 1);
              if (prev !== state.pdfPage) {
                applyPdfPage(prev);
                sendWs({ type: "pdf_state", pageIndex: state.pdfPage });
              }
            }
            return;
          }
        }

        if (!IS_MAC_APP) {
          if (ev.key === "b" || ev.key === "B") {
            ev.preventDefault();
            ev.stopImmediatePropagation();
            setBlankMode(state.blank.mode === "black" ? "none" : "black", true);
            return;
          }
          if (ev.key === "w" || ev.key === "W") {
            ev.preventDefault();
            ev.stopImmediatePropagation();
            setBlankMode(state.blank.mode === "white" ? "none" : "white", true);
            return;
          }
          if (ev.key === "Escape" && state.blank.mode !== "none") {
            ev.preventDefault();
            ev.stopImmediatePropagation();
            setBlankMode("none", true);
          }
        }
      },
      true
    );
  }

  // ==================== iPad Pad Floating Toolbar ====================
  const COLORS = [
    { hex: "#F0655B", name: "珊瑚红" },
    { hex: "#F2B53C", name: "高亮黄" },
    { hex: "#17B3A3", name: "青碧" },
    { hex: "#FFFFFF", name: "粉笔白" },
    { hex: "#151B3C", name: "墨蓝黑" },
  ];
  const SIZES = [
    { val: 2.2, dot: 5, label: "细笔（公式/批注）" },
    { val: 3.6, dot: 8, label: "中笔（常规板书）" },
    { val: 6.5, dot: 12, label: "粗笔（圈重点）" },
  ];

  let toolbarEl = null;
  let statusPillEl = null;
  let navBtns = {};

  function selectTool(tool) {
    state.tool = tool;
    if (toolbarEl) {
      toolbarEl.querySelectorAll("[data-tool]").forEach((b) => {
        const t = b.getAttribute("data-tool");
        b.classList.toggle("active", t === tool && tool !== "laser");
        b.classList.toggle("laser-on", t === "laser" && tool === "laser");
      });
    }
    updateCaptureModeClass();
  }

  function selectColor(hex) {
    state.color = hex;
    if (toolbarEl) {
      toolbarEl.querySelectorAll(".sp-swatch").forEach((s) => {
        s.classList.toggle("active", s.getAttribute("data-color") === hex);
      });
    }
    if (state.tool === "eraser" || state.tool === "laser") selectTool("pen");
  }

  function selectSize(val) {
    state.size = val;
    if (toolbarEl) {
      toolbarEl.querySelectorAll(".sp-size-btn").forEach((s) => {
        s.classList.toggle("active", Number(s.getAttribute("data-size")) === val);
      });
    }
  }

  function buildPadToolbar() {
    if (!IS_PAD) return;
    toolbarEl = document.createElement("div");
    toolbarEl.id = "sp-toolbar";
    toolbarEl.innerHTML = `
      <div class="sp-group sp-hide-when-min">
        <button class="sp-btn" id="sp-nav-l" title="上一节">←</button>
        <button class="sp-btn" id="sp-nav-u" title="上层">↑</button>
        <button class="sp-btn" id="sp-nav-d" title="下钻子页">↓</button>
        <button class="sp-btn" id="sp-nav-r" title="下一节/下一步">→</button>
      </div>
      <div class="sp-div sp-hide-when-min"></div>

      <div class="sp-group sp-hide-when-min">
        <button class="sp-btn active" data-tool="pen" title="钢笔写板书">
          <svg viewBox="0 0 24 24"><path d="M12 19l7-7 3 3-7 7-3-3z"/><path d="M18 13l-1.5-7.5L2 2l3.5 14.5L13 18l5-5z"/></svg>
        </button>
        <button class="sp-btn" data-tool="highlighter" title="荧光笔划重点">
          <svg viewBox="0 0 24 24"><path d="M9 11l-6 6v3h9l3-3"/><path d="M22 12l-4.6 4.6a2 2 0 0 1-2.8 0l-5.2-5.2a2 2 0 0 1 0-2.8L14 4"/></svg>
        </button>
        <button class="sp-btn" data-tool="arrow" title="直线箭头（画指针/流向）">
          <svg viewBox="0 0 24 24"><line x1="5" y1="19" x2="19" y2="5"/><polyline points="9 5 19 5 19 15"/></svg>
        </button>
        <button class="sp-btn" data-tool="rect" title="方框（重点/表格）">
          <svg viewBox="0 0 24 24"><rect x="4" y="5" width="16" height="14" rx="2"/></svg>
        </button>
        <button class="sp-btn" data-tool="laser" title="激光笔（不留痕）">
          <svg viewBox="0 0 24 24"><circle cx="12" cy="12" r="4"/><path d="M12 2v3M12 19v3M2 12h3M19 12h3"/></svg>
        </button>
        <button class="sp-btn" data-tool="eraser" title="整笔橡皮擦">
          <svg viewBox="0 0 24 24"><path d="M20 20H7L3 16c-.8-.8-.8-2 0-2.8L13.4 2.8c.8-.8 2-.8 2.8 0L21 7.6c.8.8.8 2 0 2.8L11.4 20"/></svg>
        </button>
      </div>

      <div class="sp-div sp-hide-when-min"></div>

      <div class="sp-group sp-hide-when-min" id="sp-colors"></div>
      <div class="sp-group sp-hide-when-min" id="sp-sizes"></div>

      <div class="sp-div sp-hide-when-min"></div>

      <div class="sp-group sp-hide-when-min">
        <button class="sp-btn" id="sp-undo" title="撤销">↶</button>
        <button class="sp-btn" id="sp-redo" title="重做">↷</button>
        <button class="sp-btn danger" id="sp-clear" title="清空本页板书">清页</button>
      </div>

      <div class="sp-div sp-hide-when-min"></div>

      <div class="sp-group sp-hide-when-min">
        <button class="sp-btn" id="sp-tool-board" title="切换临时草稿白板">白板</button>
        <button class="sp-btn active" id="sp-mode-penonly" title="笔专画：Apple Pencil 写画，手指点击交互/翻页">笔专画</button>
        <button class="sp-btn" id="sp-export" title="导出高清板书 PNG">存图</button>
        <button class="sp-btn" id="sp-decks" title="切换其他课件">目录</button>
      </div>

      <div class="sp-div sp-hide-when-min"></div>

      <span class="sp-pill-status sp-hide-when-min" id="sp-status"><span class="dot"></span><span class="txt">连接中</span></span>
      <button class="sp-btn" id="sp-toggle-min" title="收起/展开工具栏">▾</button>
    `;
    document.body.appendChild(toolbarEl);

    statusPillEl = toolbarEl.querySelector("#sp-status");

    // Color swatches
    const colorBox = toolbarEl.querySelector("#sp-colors");
    for (const c of COLORS) {
      const b = document.createElement("button");
      b.className = "sp-swatch" + (c.hex === state.color ? " active" : "");
      b.style.background = c.hex;
      b.title = c.name;
      b.setAttribute("data-color", c.hex);
      b.addEventListener("click", () => selectColor(c.hex));
      colorBox.appendChild(b);
    }

    // Size presets
    const sizeBox = toolbarEl.querySelector("#sp-sizes");
    for (const s of SIZES) {
      const b = document.createElement("button");
      b.className = "sp-size-btn" + (s.val === state.size ? " active" : "");
      b.title = s.label;
      b.setAttribute("data-size", String(s.val));
      b.innerHTML = `<i style="width:${s.dot}px;height:${s.dot}px;"></i>`;
      b.addEventListener("click", () => selectSize(s.val));
      sizeBox.appendChild(b);
    }
    // Set default size to middle
    selectSize(3.6);

    // Tool buttons
    toolbarEl.querySelectorAll("[data-tool]").forEach((btn) => {
      btn.addEventListener("click", () => selectTool(btn.getAttribute("data-tool")));
    });

    // Navigation buttons
    navBtns = {
      l: toolbarEl.querySelector("#sp-nav-l"),
      r: toolbarEl.querySelector("#sp-nav-r"),
      u: toolbarEl.querySelector("#sp-nav-u"),
      d: toolbarEl.querySelector("#sp-nav-d"),
    };
    navBtns.l.addEventListener("click", () => {
      if (state.board.active) toggleBoard(false);
      getReveal()?.prev();
    });
    navBtns.r.addEventListener("click", () => {
      if (state.board.active) toggleBoard(false);
      getReveal()?.next();
    });
    navBtns.u.addEventListener("click", () => {
      if (state.board.active) toggleBoard(false);
      getReveal()?.up();
    });
    navBtns.d.addEventListener("click", () => {
      if (state.board.active) toggleBoard(false);
      getReveal()?.down();
    });

    toolbarEl.querySelector("#sp-undo").addEventListener("click", doUndo);
    toolbarEl.querySelector("#sp-redo").addEventListener("click", doRedo);
    toolbarEl.querySelector("#sp-clear").addEventListener("click", doClearPage);
    toolbarEl.querySelector("#sp-tool-board").addEventListener("click", () => toggleBoard());
    toolbarEl.querySelector("#sp-export").addEventListener("click", exportCurrentBoardPng);
    toolbarEl.querySelector("#sp-decks").addEventListener("click", () => {
      window.location.href = "/__slidepad__/pad-picker.html";
    });

    const penOnlyBtn = toolbarEl.querySelector("#sp-mode-penonly");
    penOnlyBtn.addEventListener("click", () => {
      state.penOnly = !state.penOnly;
      penOnlyBtn.textContent = state.penOnly ? "笔专画" : "全触画";
      penOnlyBtn.classList.toggle("active", state.penOnly);
      updateCaptureModeClass();
      showToast(
        state.penOnly
          ? "笔专画：Apple Pencil 写板书，手指操作课件"
          : "全触画：手指/鼠标/任意笔均可直接书写"
      );
    });

    const minBtn = toolbarEl.querySelector("#sp-toggle-min");
    minBtn.addEventListener("click", () => {
      const collapsed = toolbarEl.classList.toggle("collapsed");
      minBtn.textContent = collapsed ? "✎" : "▾";
    });
  }

  function updateNavButtons() {
    if (!IS_PAD || !navBtns.l) return;
    const rev = getReveal();
    if (!rev || typeof rev.availableRoutes !== "function") return;
    try {
      const r = rev.availableRoutes();
      navBtns.l.classList.toggle("nav-off", !r.left && !r.up);
      navBtns.r.classList.toggle("nav-off", !r.right && !r.down);
      navBtns.u.classList.toggle("nav-has", !!r.up);
      navBtns.u.classList.toggle("nav-off", !r.up);
      navBtns.d.classList.toggle("nav-has", !!r.down);
      navBtns.d.classList.toggle("nav-off", !r.down);
    } catch (_e) {}
  }

  function updateConnectionUI() {
    if (IS_PAD && statusPillEl) {
      const stageCount = state.clients.stage || 0;
      const ok = state.connected && stageCount > 0;
      statusPillEl.classList.toggle("ok", ok);
      const txt = statusPillEl.querySelector(".txt");
      if (!state.connected) txt.textContent = "重连中";
      else if (stageCount > 0) txt.textContent = `大屏已连(${stageCount})`;
      else txt.textContent = "等待大屏";
    }
    if (IS_STAGE && stageBadgeEl) {
      const padCount = state.clients.pad || 0;
      stageBadgeEl.classList.toggle("connected", state.connected && padCount > 0);
      const txt = stageBadgeEl.querySelector(".txt");
      if (!state.connected) {
        txt.textContent = "SlidePad 重连中…";
        stageBadgeEl.classList.remove("quiet");
      } else if (padCount > 0) {
        txt.textContent = IS_MAC_APP ? "iPad 已同步" : "iPad 已同步 · 按 F 全屏";
        stageBadgeEl.classList.remove("quiet");
        clearTimeout(stageFadeTimer);
        stageFadeTimer = setTimeout(() => stageBadgeEl.classList.add("quiet"), 2400);
      } else {
        txt.textContent = IS_MAC_APP ? "等待 iPad 连接" : "等待 iPad 连接 · 按 F 全屏";
        stageBadgeEl.classList.remove("quiet");
        clearTimeout(stageFadeTimer);
        stageFadeTimer = setTimeout(() => stageBadgeEl.classList.add("quiet"), 4500);
      }
    }
  }

  // ==================== Init ====================
  buildStageUI();
  buildBoardHeader();
  buildPadToolbar();
  bindDrawingEvents();
  bindDomSync();
  if (!IS_PDF_STAGE) {
    bindRevealEvents();
  }
  connectWs();
  resizeCanvases();

  window.addEventListener("resize", resizeCanvases);
  document.addEventListener("fullscreenchange", () => setTimeout(resizeCanvases, 120));

  const observedStageEl = IS_PDF_STAGE
    ? document.getElementById("sp-pdf-page-box")
    : document.querySelector(".reveal .slides");
  if (observedStageEl && typeof ResizeObserver !== "undefined") {
    let lastObsW = -1;
    let lastObsH = -1;
    new ResizeObserver((entries) => {
      if (isMeasuringStage || isApplyingViewport) return;
      const entry = entries && entries[entries.length - 1];
      if (entry && entry.contentRect) {
        const w = entry.contentRect.width;
        const h = entry.contentRect.height;
        if (lastObsW >= 0 && Math.abs(w - lastObsW) < 0.5 && Math.abs(h - lastObsH) < 0.5) {
          return;
        }
        lastObsW = w;
        lastObsH = h;
      }
      resizeCanvases();
    }).observe(observedStageEl);
  }
  setTimeout(resizeCanvases, 250);
  setTimeout(resizeCanvases, 800);
})();
