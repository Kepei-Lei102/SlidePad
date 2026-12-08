import Foundation
import Network

/// A nearby Mac running SlidePad Mac discovered over Apple Peer-to-Peer Wi-Fi (AWDL).
struct DiscoveredP2PMac: Identifiable, Hashable {
    let id: String
    let name: String
    let endpoint: NWEndpoint

    static func == (lhs: DiscoveredP2PMac, rhs: DiscoveredP2PMac) -> Bool {
        lhs.id == rhs.id && lhs.name == rhs.name
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(name)
    }
}

/// Manages a single bidirectional TCP relay between a loopback iPad client connection
/// (`WKWebView`, `URLSession`, `SyncClient`, `PDFExamView`) and the remote Mac AWDL endpoint.
/// All socket callbacks and state mutations run strictly on a single serial `DispatchQueue`.
private final class P2PRelayPair: @unchecked Sendable {
    let id = UUID()

    private let local: NWConnection
    private let remote: NWConnection
    private let queue: DispatchQueue
    private let onError: (String) -> Void
    private let onClose: (UUID) -> Void

    private var localReady = false
    private var remoteReady = false
    private var pumpsStarted = false
    private var isClosed = false
    private var localToRemoteEOF = false
    private var remoteToLocalEOF = false
    private var connectTimeoutItem: DispatchWorkItem?
    private var halfCloseTimeoutItem: DispatchWorkItem?

    private static let maxChunkSize = 65_536
    private static let remoteConnectTimeout: TimeInterval = 15.0
    private static let halfCloseGraceTimeout: TimeInterval = 5.0

    init(
        local: NWConnection,
        remote: NWConnection,
        queue: DispatchQueue,
        onError: @escaping (String) -> Void,
        onClose: @escaping (UUID) -> Void
    ) {
        self.local = local
        self.remote = remote
        self.queue = queue
        self.onError = onError
        self.onClose = onClose
    }

    func start() {
        local.stateUpdateHandler = { [weak self] state in
            guard let self, !self.isClosed else { return }
            switch state {
            case .ready:
                self.localReady = true
                self.startPumpsIfReady()
            case .failed, .cancelled:
                self.closeBoth()
            default:
                break
            }
        }

        remote.stateUpdateHandler = { [weak self] state in
            guard let self, !self.isClosed else { return }
            switch state {
            case .ready:
                self.remoteReady = true
                self.connectTimeoutItem?.cancel()
                self.connectTimeoutItem = nil
                self.startPumpsIfReady()
            case .waiting(let err):
                // .waiting is normal briefly during AWDL bring-up; let connect timeout decide failure.
                self.onError("等待点对点链路就绪：\(err.localizedDescription)")
            case .failed(let err):
                self.onError("点对点链路中断：\(err.localizedDescription)")
                self.closeBoth()
            case .cancelled:
                self.closeBoth()
            default:
                break
            }
        }

        let timeout = DispatchWorkItem { [weak self] in
            guard let self, !self.isClosed, !self.remoteReady else { return }
            self.onError("点对点直连 Mac 超时，请确认 Mac 端 SlidePad Mac 正在运行且蓝牙/Wi-Fi 已开启")
            self.closeBoth()
        }
        connectTimeoutItem = timeout
        queue.asyncAfter(deadline: .now() + Self.remoteConnectTimeout, execute: timeout)

        local.start(queue: queue)
        remote.start(queue: queue)
    }

    func cancel() {
        closeBoth()
    }

    private func startPumpsIfReady() {
        guard !isClosed, !pumpsStarted, localReady, remoteReady else { return }
        pumpsStarted = true
        pump(from: local, to: remote, isLocalToRemote: true)
        pump(from: remote, to: local, isLocalToRemote: false)
    }

    private func pump(from source: NWConnection, to destination: NWConnection, isLocalToRemote: Bool) {
        guard !isClosed else { return }
        source.receive(minimumIncompleteLength: 1, maximumLength: Self.maxChunkSize) { [weak self] data, _, isComplete, error in
            guard let self, !self.isClosed else { return }

            if error != nil {
                self.closeBoth()
                return
            }

            let hasData = (data != nil && !(data?.isEmpty ?? true))

            if hasData {
                if isComplete {
                    destination.send(
                        content: data,
                        contentContext: .finalMessage,
                        isComplete: true,
                        completion: .contentProcessed { [weak self] sendError in
                            guard let self else { return }
                            if sendError != nil {
                                self.closeBoth()
                                return
                            }
                            self.markHalfClosed(isLocalToRemote: isLocalToRemote)
                        }
                    )
                } else {
                    destination.send(
                        content: data,
                        contentContext: .defaultMessage,
                        isComplete: false,
                        completion: .contentProcessed { [weak self] sendError in
                            guard let self else { return }
                            if sendError != nil {
                                self.closeBoth()
                                return
                            }
                            self.pump(from: source, to: destination, isLocalToRemote: isLocalToRemote)
                        }
                    )
                }
                return
            }

            if isComplete {
                destination.send(
                    content: nil,
                    contentContext: .finalMessage,
                    isComplete: true,
                    completion: .contentProcessed { [weak self] sendError in
                        guard let self else { return }
                        if sendError != nil {
                            self.closeBoth()
                            return
                        }
                        self.markHalfClosed(isLocalToRemote: isLocalToRemote)
                    }
                )
                return
            }

            // Guard against empty non-complete receive spinning
            self.closeBoth()
        }
    }

    private func markHalfClosed(isLocalToRemote: Bool) {
        guard !isClosed else { return }
        if isLocalToRemote {
            localToRemoteEOF = true
        } else {
            remoteToLocalEOF = true
        }
        if localToRemoteEOF && remoteToLocalEOF {
            closeBoth()
        } else if halfCloseTimeoutItem == nil {
            let grace = DispatchWorkItem { [weak self] in
                self?.closeBoth()
            }
            halfCloseTimeoutItem = grace
            queue.asyncAfter(deadline: .now() + Self.halfCloseGraceTimeout, execute: grace)
        }
    }

    private func closeBoth() {
        guard !isClosed else { return }
        isClosed = true

        connectTimeoutItem?.cancel()
        connectTimeoutItem = nil
        halfCloseTimeoutItem?.cancel()
        halfCloseTimeoutItem = nil

        local.stateUpdateHandler = nil
        remote.stateUpdateHandler = nil
        local.cancel()
        remote.cancel()

        onClose(id)
    }
}

/// Owns the loopback `NWListener` and all active relay pairs strictly on `queue`
/// so tunnel lifecycle operations never block `@MainActor` and never race.
private final class P2PTunnelEngine: @unchecked Sendable {
    private let queue = DispatchQueue(label: "slidepad.p2p.tunnel", qos: .userInitiated)
    private var listener: NWListener?
    private var isListenerReady = false
    private var activePairs: [UUID: P2PRelayPair] = [:]
    private var onRelayCountChange: (@Sendable (Int) -> Void)?
    private var onRelayError: (@Sendable (String) -> Void)?
    private var onListenerInterrupted: (@Sendable (String) -> Void)?

    func start(
        forwardingTo remoteEndpoint: NWEndpoint,
        onRelayCountChange: @escaping @Sendable (Int) -> Void,
        onRelayError: @escaping @Sendable (String) -> Void,
        onListenerInterrupted: @escaping @Sendable (String) -> Void
    ) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: NSError(
                        domain: "P2PTunnelClient",
                        code: -10,
                        userInfo: [NSLocalizedDescriptionKey: "点对点隧道已释放"]
                    ))
                    return
                }

                self.stopOnQueue()
                self.onRelayCountChange = onRelayCountChange
                self.onRelayError = onRelayError
                self.onListenerInterrupted = onListenerInterrupted

                let localParams = NWParameters.tcp
                localParams.allowLocalEndpointReuse = true
                localParams.preferNoProxies = true
                localParams.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
                if let tcpOptions = localParams.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
                    tcpOptions.noDelay = true
                }

                let newListener: NWListener
                do {
                    newListener = try NWListener(using: localParams)
                } catch {
                    continuation.resume(throwing: error)
                    return
                }

                self.listener = newListener

                var resumed = false
                let finish: (Result<URL, Error>) -> Void = { result in
                    guard !resumed else { return }
                    resumed = true
                    continuation.resume(with: result)
                }

                newListener.stateUpdateHandler = { [weak self, weak newListener] state in
                    guard let self, let currentListener = newListener, self.listener === currentListener else { return }
                    switch state {
                    case .ready:
                        let boundPort = currentListener.port?.rawValue ?? 0
                        if boundPort > 0, let url = URL(string: "http://127.0.0.1:\(boundPort)") {
                            self.isListenerReady = true
                            finish(.success(url))
                        } else {
                            self.stopOnQueue()
                            finish(.failure(NSError(
                                domain: "P2PTunnelClient",
                                code: -1,
                                userInfo: [NSLocalizedDescriptionKey: "本地回环隧道端口分配失败"]
                            )))
                        }
                    case .failed(let err):
                        let wasReady = self.isListenerReady
                        let interruptHandler = self.onListenerInterrupted
                        self.stopOnQueue()
                        finish(.failure(err))
                        if wasReady {
                            interruptHandler?("本地点对点隧道中断：\(err.localizedDescription)")
                        }
                    case .cancelled:
                        let wasReady = self.isListenerReady
                        let interruptHandler = self.onListenerInterrupted
                        self.stopOnQueue()
                        finish(.failure(NSError(
                            domain: "P2PTunnelClient",
                            code: -2,
                            userInfo: [NSLocalizedDescriptionKey: "点对点隧道已取消"]
                        )))
                        if wasReady {
                            interruptHandler?("本地点对点隧道已中断")
                        }
                    default:
                        break
                    }
                }

                newListener.newConnectionHandler = { [weak self] localConn in
                    self?.acceptLocalConnection(localConn, remoteEndpoint: remoteEndpoint)
                }

                newListener.start(queue: self.queue)

                self.queue.asyncAfter(deadline: .now() + 4.0) { [weak self, weak newListener] in
                    guard !resumed else { return }
                    if let self, let currentListener = newListener, self.listener === currentListener {
                        self.stopOnQueue()
                    }
                    finish(.failure(NSError(
                        domain: "P2PTunnelClient",
                        code: -3,
                        userInfo: [NSLocalizedDescriptionKey: "本地点对点隧道启动超时"]
                    )))
                }
            }
        }
    }

    func isHealthy() async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self, let listener = self.listener else {
                    continuation.resume(returning: false)
                    return
                }
                if case .ready = listener.state, self.isListenerReady {
                    continuation.resume(returning: true)
                } else {
                    continuation.resume(returning: false)
                }
            }
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.stopOnQueue()
        }
    }

    deinit {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        let pairs = Array(activePairs.values)
        activePairs.removeAll()
        for pair in pairs {
            pair.cancel()
        }
    }

    private func stopOnQueue() {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        isListenerReady = false
        onListenerInterrupted = nil

        let pairs = Array(activePairs.values)
        activePairs.removeAll()
        for pair in pairs {
            pair.cancel()
        }
        onRelayCountChange?(0)
    }

    private func acceptLocalConnection(_ localConn: NWConnection, remoteEndpoint: NWEndpoint) {
        let p2pTcpParams = NWParameters.tcp
        p2pTcpParams.includePeerToPeer = true
        p2pTcpParams.preferNoProxies = true
        if let tcpOptions = p2pTcpParams.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcpOptions.noDelay = true
            tcpOptions.enableKeepalive = true
            tcpOptions.keepaliveIdle = 15
            tcpOptions.connectionTimeout = 10
        }

        let remoteConn = NWConnection(to: remoteEndpoint, using: p2pTcpParams)
        let pair = P2PRelayPair(
            local: localConn,
            remote: remoteConn,
            queue: queue,
            onError: { [weak self] msg in
                self?.onRelayError?(msg)
            },
            onClose: { [weak self] closedID in
                guard let self else { return }
                self.activePairs.removeValue(forKey: closedID)
                self.onRelayCountChange?(self.activePairs.count)
            }
        )
        activePairs[pair.id] = pair
        onRelayCountChange?(activePairs.count)
        pair.start()
    }
}

/// Discovers nearby `SlidePad Mac` instances over Apple Peer-to-Peer Wi-Fi (AWDL, `_slidepad-p2p._tcp`)
/// and exposes a strictly loopback-only (`127.0.0.1:<ephemeralPort>`) transparent TCP tunnel so
/// `WKWebView`, `URLSession`, `SyncClient`, and `PDFExamView` work seamlessly even under school Wi-Fi AP Isolation.
@MainActor
final class P2PTunnelClient: ObservableObject {
    @Published private(set) var discoveredP2PMacs: [DiscoveredP2PMac] = []
    @Published private(set) var activeP2PName: String?
    @Published private(set) var localTunnelURL: URL?
    @Published private(set) var isBrowsing: Bool = false
    @Published private(set) var activeRelayCount: Int = 0
    @Published private(set) var lastRelayError: String?

    var onTunnelInterrupted: (() -> Void)?

    private let browseQueue = DispatchQueue(label: "slidepad.p2p.browser", qos: .userInitiated)
    private var browser: NWBrowser?
    private let engine = P2PTunnelEngine()
    private var tunnelGeneration: UInt64 = 0
    private var activeEndpoint: NWEndpoint?

    func startBrowsing() {
        stopBrowsing(force: true)

        let browseParams = NWParameters()
        browseParams.includePeerToPeer = true
        browseParams.preferNoProxies = true

        let newBrowser = NWBrowser(
            for: .bonjour(type: "_slidepad-p2p._tcp", domain: nil),
            using: browseParams
        )
        browser = newBrowser
        isBrowsing = true

        newBrowser.stateUpdateHandler = { [weak self, weak newBrowser] state in
            Task { @MainActor in
                guard let self, let current = newBrowser, self.browser === current else { return }
                switch state {
                case .failed, .cancelled:
                    self.isBrowsing = false
                default:
                    break
                }
            }
        }

        newBrowser.browseResultsChangedHandler = { [weak self, weak newBrowser] results, _ in
            var dedupedByName: [String: (mac: DiscoveredP2PMac, score: Int)] = [:]
            for result in results {
                guard case .service(let name, let type, let domain, _) = result.endpoint else { continue }
                let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedName.isEmpty else { continue }
                // Strip any specific interface (such as AP-isolated infrastructure Wi-Fi `en0`) so
                // `NWConnection` with `includePeerToPeer = true` can always race/failover to AWDL (`awdl0`).
                let normalizedEndpoint = NWEndpoint.service(name: name, type: type, domain: domain, interface: nil)
                let hasPeerInterface = result.interfaces.contains { iface in
                    iface.name.hasPrefix("awdl") || iface.type == .other
                }
                let score = (hasPeerInterface ? 2 : 0) + (domain == "local." ? 1 : 0)
                let candidate = DiscoveredP2PMac(id: trimmedName, name: trimmedName, endpoint: normalizedEndpoint)
                if let existing = dedupedByName[trimmedName] {
                    if score > existing.score {
                        dedupedByName[trimmedName] = (candidate, score)
                    }
                } else {
                    dedupedByName[trimmedName] = (candidate, score)
                }
            }
            let sorted = dedupedByName.values.map(\.mac).sorted {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
            Task { @MainActor in
                guard let self, let current = newBrowser, self.browser === current else { return }
                self.discoveredP2PMacs = sorted
            }
        }

        newBrowser.start(queue: browseQueue)
    }

    /// Keeps AWDL browse discovery warm while a P2P tunnel is active unless `force == true`,
    /// preventing `mDNSResponder` from dropping AWDL service resolution right as `WKWebView`
    /// opens new loopback-to-P2P connections for HTML slides and assets.
    func stopBrowsing(force: Bool = false) {
        if !force && localTunnelURL != nil {
            return
        }
        browser?.stateUpdateHandler = nil
        browser?.browseResultsChangedHandler = nil
        browser?.cancel()
        browser = nil
        isBrowsing = false
    }

    func startTunnel(to mac: DiscoveredP2PMac) async throws -> URL {
        stopTunnel()
        activeEndpoint = mac.endpoint
        activeP2PName = mac.name
        do {
            return try await startListener(for: mac.endpoint, name: mac.name)
        } catch {
            activeEndpoint = nil
            activeP2PName = nil
            localTunnelURL = nil
            throw error
        }
    }

    /// Verifies the loopback listener is still `.ready` after iPadOS sleep/backgrounding.
    /// If it failed or was reclaimed, transparently rebuilds it on `127.0.0.1:0` pointing at `activeEndpoint`.
    @MainActor
    func ensureTunnelHealthy() async -> URL? {
        guard let endpoint = activeEndpoint, let name = activeP2PName else {
            return nil
        }
        if let existingURL = localTunnelURL, await engine.isHealthy() {
            return existingURL
        }
        if !isBrowsing {
            startBrowsing()
        }
        do {
            return try await startListener(for: endpoint, name: name)
        } catch {
            localTunnelURL = nil
            lastRelayError = error.localizedDescription
            return nil
        }
    }

    private func startListener(for endpoint: NWEndpoint, name: String) async throws -> URL {
        tunnelGeneration &+= 1
        let expectedGeneration = tunnelGeneration
        lastRelayError = nil

        let url = try await engine.start(
            forwardingTo: endpoint,
            onRelayCountChange: { [weak self] count in
                Task { @MainActor [weak self] in
                    guard let self, self.tunnelGeneration == expectedGeneration else { return }
                    self.activeRelayCount = count
                }
            },
            onRelayError: { [weak self] msg in
                Task { @MainActor [weak self] in
                    guard let self, self.tunnelGeneration == expectedGeneration else { return }
                    self.lastRelayError = msg
                }
            },
            onListenerInterrupted: { [weak self] reason in
                Task { @MainActor [weak self] in
                    guard let self,
                          self.tunnelGeneration == expectedGeneration,
                          self.activeP2PName != nil else { return }
                    self.localTunnelURL = nil
                    self.activeRelayCount = 0
                    self.lastRelayError = reason
                    self.onTunnelInterrupted?()
                }
            }
        )
        guard tunnelGeneration == expectedGeneration else {
            engine.stop()
            throw NSError(
                domain: "P2PTunnelClient",
                code: -4,
                userInfo: [NSLocalizedDescriptionKey: "点对点隧道已被新连接取代"]
            )
        }

        activeEndpoint = endpoint
        activeP2PName = name
        localTunnelURL = url
        return url
    }

    func stopTunnel() {
        tunnelGeneration &+= 1
        engine.stop()
        activeEndpoint = nil
        activeP2PName = nil
        localTunnelURL = nil
        activeRelayCount = 0
        lastRelayError = nil
    }
}
