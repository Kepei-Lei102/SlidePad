import Foundation

struct SyncFullPayload {
    let deck: String
    let reveal: RevealStateModel?
    let pdfPage: Int?
    let strokesBySlide: [String: [VectorStroke]]
    let cardsBySlide: [String: [InjectedCard]]
    let board: BoardStateModel?
    let curtain: CurtainStateModel?
    let viewport: ViewportStateModel?
    let blank: BlankScreenMode?
    let timer: ClassroomTimerModel?
    let clients: ClientCounts?
}

/// Real-time WebSocket + REST client connecting the native iPad SlidePad app
/// to the Mac `slidepad/server.py` Stage presenter server.
@MainActor
final class SyncClient: ObservableObject {
    @Published private(set) var isConnected: Bool = false
    @Published private(set) var clients: ClientCounts = ClientCounts()
    @Published private(set) var serverInfo: ServerInfoResponse?
    @Published private(set) var serverBaseURL: URL?
    @Published private(set) var lastError: String?

    var onRevealStateReceived: ((RevealStateModel) -> Void)?
    var onPDFStateReceived: ((Int) -> Void)?
    var onBoardStateReceived: ((BoardStateModel) -> Void)?
    var onCurtainStateReceived: ((CurtainStateModel) -> Void)?
    var onViewportStateReceived: ((ViewportStateModel) -> Void)?
    var onBlankStateReceived: ((BlankScreenMode) -> Void)?
    var onTimerStateReceived: ((ClassroomTimerModel) -> Void)?
    var onNavigateDeckReceived: ((String, String) -> Void)?
    var onSyncFullReceived: ((SyncFullPayload) -> Void)?
    var onSetStrokesReceived: ((String, String?, Int?, [VectorStroke]) -> Void)?
    var onCardUpsertReceived: ((String, InjectedCard) -> Void)?
    var onCardRemoveReceived: ((String, String) -> Void)?
    var onCardClearReceived: ((String?) -> Void)?
    var onPresenceUpdated: ((ClientCounts, Bool) -> Void)?
    var onLibraryUpdatedReceived: (() -> Void)?
    var onNavCommandReceived: ((String) -> Void)?

    /// True only when connected to a specific remote deck (not wildcard `"*"` HomeView presence mode).
    var isDeckSyncActive: Bool {
        isConnected && activeDeck != "*"
    }

    private var wsTask: URLSessionWebSocketTask?
    private var activeDeck: String = "*"
    private var activeQuery: String = ""
    private var padToken: String?
    private var reconnectTask: Task<Void, Never>?
    private var reconnectAttempt: Int = 0
    private static let reconnectDelays: [Double] = [1.5, 3.0, 6.0, 10.0]

    /// Dedicated proxy-free URLSession so campus Wi-Fi PAC/HTTP proxies or VPN profiles
    /// can never intercept loopback (`127.0.0.1` AWDL tunnel) or local LAN HTTP/WebSocket traffic.
    private let directSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.connectionProxyDictionary = [:]
        cfg.waitsForConnectivity = false
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.timeoutIntervalForRequest = 10
        return URLSession(configuration: cfg)
    }()

    private static func extractToken(from urlString: String?) -> String? {
        guard let urlString, !urlString.isEmpty,
              let comps = URLComponents(string: urlString),
              let raw = comps.queryItems?.first(where: { $0.name == "token" })?.value else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func fetchServerInfo(baseURL: URL) async throws -> ServerInfoResponse {
        let baseToken = Self.extractToken(from: baseURL.absoluteString)
        var cleanBase = baseURL
        if var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false), comps.queryItems != nil {
            comps.queryItems = nil
            if let stripped = comps.url {
                cleanBase = stripped
            }
        }
        let infoURL = cleanBase.appendingPathComponent("__slidepad__/api/info")
        var req = URLRequest(url: infoURL)
        req.timeoutInterval = 5.0
        let (data, response) = try await directSession.data(for: req)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw NSError(domain: "SyncClient", code: -1, userInfo: [NSLocalizedDescriptionKey: "无法连接到 SlidePad 服务端"])
        }
        let info = try JSONDecoder().decode(ServerInfoResponse.self, from: data)
        let hostChanged = (self.serverBaseURL?.host != cleanBase.host) || (self.serverBaseURL?.port != cleanBase.port)
        self.serverBaseURL = cleanBase
        self.serverInfo = info
        if let padUrlToken = Self.extractToken(from: info.padUrl) {
            self.padToken = padUrlToken
        } else if let baseToken {
            self.padToken = baseToken
        } else if hostChanged {
            self.padToken = nil
        }
        self.clients = info.clients
        self.lastError = nil
        onPresenceUpdated?(info.clients, isConnected)
        return info
    }

    func openDeckOnServer(deck: String, query: String) async {
        guard let baseURL = serverBaseURL else { return }
        let url = baseURL.appendingPathComponent("__slidepad__/api/open")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 5.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: String] = ["deck": deck, "query": query]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        _ = try? await directSession.data(for: req)
    }

    func updateServerBaseURL(_ baseURL: URL) {
        serverBaseURL = baseURL
    }

    func connectWebSocket(deck: String, query: String) {
        connectWebSocketInternal(deck: deck, query: query, resetBackoff: true)
    }

    private func connectWebSocketInternal(deck: String, query: String, resetBackoff: Bool) {
        guard let baseURL = serverBaseURL else { return }
        disconnectWebSocketInternal(resetBackoff: resetBackoff)
        activeDeck = deck
        activeQuery = query

        guard var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { return }
        comps.scheme = (baseURL.scheme == "https") ? "wss" : "ws"
        comps.path = "/__slidepad__/ws"
        var queryItems = [
            URLQueryItem(name: "role", value: "pad"),
            URLQueryItem(name: "deck", value: deck),
            URLQueryItem(name: "query", value: query),
        ]
        let effectiveToken = padToken ?? Self.extractToken(from: serverInfo?.padUrl)
        if let effectiveToken, !effectiveToken.isEmpty {
            queryItems.append(URLQueryItem(name: "token", value: effectiveToken))
        }
        comps.queryItems = queryItems
        guard let wsURL = comps.url else { return }

        let task = directSession.webSocketTask(with: wsURL)
        task.maximumMessageSize = 16 * 1024 * 1024
        wsTask = task
        task.resume()
        isConnected = true
        lastError = nil
        onPresenceUpdated?(clients, true)
        listenLoop(task: task)
    }

    func disconnectWebSocket() {
        disconnectWebSocketInternal(resetBackoff: true)
    }

    private func disconnectWebSocketInternal(resetBackoff: Bool) {
        reconnectTask?.cancel()
        reconnectTask = nil
        if resetBackoff {
            reconnectAttempt = 0
        }
        wsTask?.cancel(with: .goingAway, reason: nil)
        wsTask = nil
        isConnected = false
        onPresenceUpdated?(clients, false)
    }

    func sendJSON(_ dict: [String: Any]) {
        guard let wsTask, isConnected, activeDeck != "*" else { return }
        var payload = dict
        let key = activeQuery.isEmpty ? activeDeck : "\(activeDeck)?\(activeQuery)"
        if payload["deck"] == nil {
            payload["deck"] = key
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: data, encoding: .utf8) else { return }
        wsTask.send(.string(text)) { _ in }
    }

    func sendRevealState(_ rev: RevealStateModel) {
        sendJSON([
            "type": "reveal_state",
            "state": [
                "indexh": rev.indexh,
                "indexv": rev.indexv,
                "indexf": rev.indexf,
                "overview": rev.overview,
            ],
        ])
    }

    func sendPDFState(pageIndex: Int) {
        sendJSON([
            "type": "pdf_state",
            "pageIndex": max(0, pageIndex),
        ])
    }

    func sendStrokes(target: String, slideKey: String?, pageIndex: Int?, strokes: [VectorStroke]) {
        guard let encoded = try? JSONEncoder().encode(strokes),
              let jsonArr = try? JSONSerialization.jsonObject(with: encoded) else { return }
        var msg: [String: Any] = [
            "type": "set_strokes",
            "target": target,
            "strokes": jsonArr,
        ]
        if let slideKey { msg["slideKey"] = slideKey }
        if let pageIndex { msg["pageIndex"] = pageIndex }
        sendJSON(msg)
    }

    func sendClearDeck() {
        sendJSON(["type": "clear_deck"])
    }

    func sendStrokePreview(type: String, stroke: VectorStroke) {
        guard let encoded = try? JSONEncoder().encode(stroke),
              let obj = try? JSONSerialization.jsonObject(with: encoded) else { return }
        if type == "stroke_start" {
            sendJSON(["type": "stroke_start", "stroke": obj])
        } else {
            sendJSON(["type": "stroke_points", "strokeId": stroke.id, "points": stroke.points])
        }
    }

    /// Sends `stroke_end` so Mac Stage clears `activeRemoteStroke` cleanly (no ghost diagram!).
    func sendStrokeEnd(target: String, slideKey: String?, pageIndex: Int?, stroke: VectorStroke) {
        guard let encoded = try? JSONEncoder().encode(stroke),
              let obj = try? JSONSerialization.jsonObject(with: encoded) else { return }
        var msg: [String: Any] = [
            "type": "stroke_end",
            "target": target,
            "stroke": obj,
        ]
        if let slideKey { msg["slideKey"] = slideKey }
        if let pageIndex { msg["pageIndex"] = pageIndex }
        sendJSON(msg)
    }

    func sendLiveStrokeStart(target: String, slideKey: String?, pageIndex: Int?, stroke: VectorStroke) {
        guard let encoded = try? JSONEncoder().encode(stroke),
              let obj = try? JSONSerialization.jsonObject(with: encoded) else { return }
        var msg: [String: Any] = [
            "type": "stroke_start",
            "target": target,
            "stroke": obj,
        ]
        if let slideKey { msg["slideKey"] = slideKey }
        if let pageIndex { msg["pageIndex"] = pageIndex }
        sendJSON(msg)
    }

    func sendLiveStrokePoints(strokeId: String, points: [[Double]]) {
        guard !points.isEmpty else { return }
        sendJSON([
            "type": "stroke_points",
            "strokeId": strokeId,
            "points": points,
        ])
    }

    func sendLiveStrokeCancel(strokeId: String) {
        guard !strokeId.isEmpty else { return }
        sendJSON([
            "type": "stroke_cancel",
            "strokeId": strokeId,
        ])
    }

    func sendBoardState(_ board: BoardStateModel, addPage: Bool = false) {
        var msg: [String: Any] = [
            "type": "board_state",
            "active": board.active,
            "bg": board.bg.rawValue,
            "pageIndex": board.pageIndex,
        ]
        if addPage { msg["addPage"] = true }
        sendJSON(msg)
    }

    func sendCurtainState(enabled: Bool, fraction: Double) {
        sendJSON([
            "type": "curtain_state",
            "enabled": enabled,
            "fraction": fraction,
            "curtain": [
                "enabled": enabled,
                "fraction": fraction,
            ],
        ])
    }

    func sendViewportState(
        scale: Double,
        offsetX: Double,
        offsetY: Double,
        slideRect: NormalizedSlideRect? = nil
    ) {
        let safeScale = scale.isFinite ? scale : 1.0
        let safeX = offsetX.isFinite ? offsetX : 0.0
        let safeY = offsetY.isFinite ? offsetY : 0.0
        var vp: [String: Any] = [
            "scale": safeScale,
            "offsetX": safeX,
            "offsetY": safeY,
        ]
        var payload: [String: Any] = [
            "type": "viewport_state",
            "scale": safeScale,
            "offsetX": safeX,
            "offsetY": safeY,
        ]
        if let sr = slideRect, sr.isValid {
            let srDict: [String: Double] = [
                "left": Double(sr.left),
                "top": Double(sr.top),
                "width": Double(sr.width),
                "height": Double(sr.height),
            ]
            vp["slideRect"] = srDict
            payload["slideRect"] = srDict
        }
        payload["viewport"] = vp
        sendJSON(payload)
    }

    func sendBlankState(_ mode: BlankScreenMode) {
        sendJSON([
            "type": "blank_state",
            "mode": mode.rawValue,
            "blank": [
                "mode": mode.rawValue,
            ],
        ])
    }

    func sendTimerState(_ timer: ClassroomTimerModel) {
        sendJSON([
            "type": "timer_state",
            "timer": [
                "active": timer.active,
                "running": timer.running,
                "endsAt": timer.endsAt.isFinite ? timer.endsAt : 0.0,
                "remainingSec": timer.remainingSec.isFinite ? timer.remainingSec : 0.0,
                "totalSec": timer.totalSec.isFinite ? timer.totalSec : 0.0,
                "label": timer.label,
            ],
        ])
    }

    func sendLaser(x: Double?, y: Double?, active: Bool) {
        var msg: [String: Any] = ["type": "laser", "active": active]
        if let x, let y {
            msg["x"] = x
            msg["y"] = y
        }
        sendJSON(msg)
    }

    func sendDomEvent(event: String, selector: String, value: String? = nil, action: String? = nil, currentTime: Double? = nil) {
        var msg: [String: Any] = [
            "type": "dom_event",
            "event": event,
            "selector": selector,
        ]
        if let value { msg["value"] = value }
        if let action { msg["action"] = action }
        if let currentTime { msg["currentTime"] = currentTime }
        sendJSON(msg)
    }

    func sendCardUpsert(slideKey: String, card: InjectedCard) {
        guard let encoded = try? JSONEncoder().encode(card),
              let cardObj = try? JSONSerialization.jsonObject(with: encoded) else { return }
        sendJSON([
            "type": "card_upsert",
            "slideKey": slideKey,
            "card": cardObj,
        ])
    }

    func sendCardRemove(slideKey: String, cardId: String) {
        sendJSON([
            "type": "card_remove",
            "slideKey": slideKey,
            "cardId": cardId,
        ])
    }

    func sendCardClear(slideKey: String?) {
        sendJSON([
            "type": "card_clear",
            "slideKey": slideKey ?? "",
        ])
    }

    private func listenLoop(task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            Task { @MainActor in
                guard let self, self.wsTask === task else { return }
                switch result {
                case .success(let message):
                    self.reconnectAttempt = 0
                    if case .string(let text) = message {
                        self.handleIncoming(text)
                    }
                    self.listenLoop(task: task)
                case .failure(let error):
                    self.isConnected = false
                    self.lastError = error.localizedDescription
                    self.onPresenceUpdated?(self.clients, false)
                    self.scheduleReconnect()
                }
            }
        }
    }

    private func scheduleReconnect() {
        reconnectTask?.cancel()
        let delayIndex = min(reconnectAttempt, Self.reconnectDelays.count - 1)
        let delaySeconds = Self.reconnectDelays[delayIndex]
        reconnectAttempt = min(reconnectAttempt + 1, Self.reconnectDelays.count)
        let delayNanos = UInt64(delaySeconds * 1_000_000_000)
        reconnectTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: delayNanos)
            guard !Task.isCancelled, self.serverBaseURL != nil else { return }
            self.connectWebSocketInternal(deck: self.activeDeck, query: self.activeQuery, resetBackoff: false)
        }
    }

    private func parseClients(from obj: Any?) -> ClientCounts? {
        guard let c = obj as? [String: Int] else { return nil }
        return ClientCounts(
            stage: c["stage"] ?? 0,
            pad: c["pad"] ?? 0,
            launcher: c["launcher"] ?? 0
        )
    }

    private func parseCurtain(from obj: [String: Any]) -> CurtainStateModel? {
        if let c = obj["curtain"] as? [String: Any] {
            let enabled = c["enabled"] as? Bool ?? false
            let fraction = (c["fraction"] as? NSNumber)?.doubleValue ?? 0
            return CurtainStateModel(enabled: enabled, fraction: fraction > 0 ? fraction : 0.55)
        }
        if obj["enabled"] != nil || obj["fraction"] != nil {
            let enabled = obj["enabled"] as? Bool ?? false
            let fraction = (obj["fraction"] as? NSNumber)?.doubleValue ?? 0.55
            return CurtainStateModel(enabled: enabled, fraction: fraction)
        }
        return nil
    }

    private func parseViewport(from obj: [String: Any]) -> ViewportStateModel? {
        let src: [String: Any]
        if let vp = obj["viewport"] as? [String: Any] {
            src = vp
        } else if obj["scale"] != nil || obj["offsetX"] != nil || obj["offsetY"] != nil {
            src = obj
        } else {
            return nil
        }
        let scale = (src["scale"] as? NSNumber)?.doubleValue ?? 1.0
        let offsetX = (src["offsetX"] as? NSNumber)?.doubleValue ?? 0.0
        let offsetY = (src["offsetY"] as? NSNumber)?.doubleValue ?? 0.0
        guard scale.isFinite, offsetX.isFinite, offsetY.isFinite else {
            return ViewportStateModel()
        }
        return ViewportStateModel(scale: scale, offsetX: offsetX, offsetY: offsetY)
    }

    private func parseBlank(from obj: [String: Any]) -> BlankScreenMode? {
        if let nested = obj["blank"] as? [String: Any],
           let raw = nested["mode"] as? String,
           let mode = BlankScreenMode(rawValue: raw.lowercased()) {
            return mode
        }
        if let raw = obj["mode"] as? String,
           let mode = BlankScreenMode(rawValue: raw.lowercased()) {
            return mode
        }
        if let raw = obj["blank"] as? String,
           let mode = BlankScreenMode(rawValue: raw.lowercased()) {
            return mode
        }
        return nil
    }

    private func parseTimer(from obj: [String: Any]) -> ClassroomTimerModel? {
        let src: [String: Any]
        if let nested = obj["timer"] as? [String: Any] {
            src = nested
        } else if obj["active"] != nil || obj["running"] != nil || obj["endsAt"] != nil || obj["remainingSec"] != nil {
            src = obj
        } else {
            return nil
        }
        let active = (src["active"] as? Bool) ?? false
        let running = (src["running"] as? Bool) ?? false
        let endsAtRaw = (src["endsAt"] as? NSNumber)?.doubleValue ?? 0.0
        let remainingRaw = (src["remainingSec"] as? NSNumber)?.doubleValue ?? 0.0
        let totalRaw = (src["totalSec"] as? NSNumber)?.doubleValue ?? 0.0
        let label = (src["label"] as? String) ?? ""
        return ClassroomTimerModel(
            active: active,
            running: running,
            endsAt: endsAtRaw.isFinite ? max(0, endsAtRaw) : 0.0,
            remainingSec: remainingRaw.isFinite ? max(0, remainingRaw) : 0.0,
            totalSec: totalRaw.isFinite ? max(0, totalRaw) : 0.0,
            label: label
        )
    }

    private func handleIncoming(_ text: String) {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else { return }

        switch type {
        case "presence":
            if let parsed = parseClients(from: obj["clients"]) {
                clients = parsed
                onPresenceUpdated?(parsed, isConnected)
            }
        case "sync_full":
            let deck = obj["deck"] as? String ?? activeDeck
            var rev: RevealStateModel?
            if let st = obj["reveal"], let d = try? JSONSerialization.data(withJSONObject: st) {
                rev = try? JSONDecoder().decode(RevealStateModel.self, from: d)
            }
            var board: BoardStateModel?
            if let bd = obj["board"], let d = try? JSONSerialization.data(withJSONObject: bd) {
                board = try? JSONDecoder().decode(BoardStateModel.self, from: d)
            }
            var strokesBySlide: [String: [VectorStroke]] = [:]
            if let stMap = obj["strokes"], let d = try? JSONSerialization.data(withJSONObject: stMap) {
                strokesBySlide = (try? JSONDecoder().decode([String: [VectorStroke]].self, from: d)) ?? [:]
            }
            var cardsBySlide: [String: [InjectedCard]] = [:]
            if let cardMap = obj["cards"], let d = try? JSONSerialization.data(withJSONObject: cardMap) {
                cardsBySlide = (try? JSONDecoder().decode([String: [InjectedCard]].self, from: d)) ?? [:]
            }
            let curtain = parseCurtain(from: obj)
            let viewport = parseViewport(from: obj)
            let blank = parseBlank(from: obj)
            let timer = parseTimer(from: obj)
            let parsedClients = parseClients(from: obj["clients"])
            if let parsedClients {
                clients = parsedClients
                onPresenceUpdated?(parsedClients, isConnected)
            }
            let pdfPage = obj["pdfPage"] as? Int
            let payload = SyncFullPayload(
                deck: deck,
                reveal: rev,
                pdfPage: pdfPage,
                strokesBySlide: strokesBySlide,
                cardsBySlide: cardsBySlide,
                board: board,
                curtain: curtain,
                viewport: viewport,
                blank: blank,
                timer: timer,
                clients: parsedClients
            )
            onSyncFullReceived?(payload)

        case "reveal_state":
            if let st = obj["state"], let d = try? JSONSerialization.data(withJSONObject: st),
               let rev = try? JSONDecoder().decode(RevealStateModel.self, from: d) {
                onRevealStateReceived?(rev)
            }
        case "pdf_state":
            if let pageIndex = (obj["pageIndex"] as? Int) ?? (obj["page"] as? Int) {
                onPDFStateReceived?(max(0, pageIndex))
            }
        case "board_state":
            if let bd = obj["board"], let d = try? JSONSerialization.data(withJSONObject: bd),
               let board = try? JSONDecoder().decode(BoardStateModel.self, from: d) {
                onBoardStateReceived?(board)
            }
        case "curtain_state":
            if let curtain = parseCurtain(from: obj) {
                onCurtainStateReceived?(curtain)
            }
        case "viewport_state":
            if let viewport = parseViewport(from: obj) {
                onViewportStateReceived?(viewport)
            }
        case "blank_state":
            if let blank = parseBlank(from: obj) {
                onBlankStateReceived?(blank)
            }
        case "timer_state":
            if let timer = parseTimer(from: obj) {
                onTimerStateReceived?(timer)
            }
        case "set_strokes":
            let target = obj["target"] as? String ?? "slide"
            let slideKey = obj["slideKey"] as? String
            let pageIndex = obj["pageIndex"] as? Int
            var strokes: [VectorStroke] = []
            if let arr = obj["strokes"], let d = try? JSONSerialization.data(withJSONObject: arr) {
                strokes = (try? JSONDecoder().decode([VectorStroke].self, from: d)) ?? []
            }
            onSetStrokesReceived?(target, slideKey, pageIndex, strokes)
        case "card_upsert":
            if let slideKey = obj["slideKey"] as? String,
               let cardObj = obj["card"],
               let d = try? JSONSerialization.data(withJSONObject: cardObj),
               let card = try? JSONDecoder().decode(InjectedCard.self, from: d) {
                onCardUpsertReceived?(slideKey, card)
            }
        case "card_remove":
            if let slideKey = obj["slideKey"] as? String,
               let cardId = (obj["cardId"] as? String) ?? (obj["id"] as? String),
               !cardId.isEmpty {
                onCardRemoveReceived?(slideKey, cardId)
            }
        case "card_clear":
            let rawKey = (obj["slideKey"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let slideKey = (rawKey?.isEmpty == false) ? rawKey : nil
            onCardClearReceived?(slideKey)
        case "navigate_deck":
            if let deck = obj["deck"] as? String {
                let q = obj["query"] as? String ?? ""
                onNavigateDeckReceived?(deck, q)
            }
        case "library_updated":
            onLibraryUpdatedReceived?()
        case "nav_command":
            if let act = obj["action"] as? String {
                onNavCommandReceived?(act)
            }
        default:
            break
        }
    }
}
