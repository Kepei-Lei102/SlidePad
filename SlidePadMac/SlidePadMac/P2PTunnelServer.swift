import Foundation
import Network

/// Apple Peer-to-Peer Wi-Fi (AWDL) transparent TCP tunnel server.
///
/// Advertises `_slidepad-p2p._tcp` with `includePeerToPeer = true` so the iPad Pro
/// and Mac connect directly like AirDrop — bypassing school/enterprise Wi-Fi AP Isolation
/// and mDNS blocking while keeping both devices on school Wi-Fi for Internet & Tencent Meeting.
///
/// Security boundary: incoming remote connections are forwarded strictly to the backend's
/// non-privileged internal loopback relay port (`p2pRelayPort`) so remote peers never inherit
/// true-loopback administrative privileges on the primary local port.
@MainActor
final class P2PTunnelServer: ObservableObject {
    @Published private(set) var isAdvertisingP2P: Bool = false
    @Published private(set) var p2pStatusText: String = "未启动"
    @Published private(set) var activeRelayCount: Int = 0
    @Published private(set) var advertisedName: String = ""
    @Published private(set) var activeTargetPort: Int?

    private let engine = TunnelEngine()
    private var generation: UInt64 = 0

    func start(forwardingToPort targetPort: Int) {
        guard (1...65535).contains(targetPort) else {
            stop()
            p2pStatusText = "端口无效：\(targetPort)"
            return
        }

        // Idempotent when already advertising/starting for the same target port
        if activeTargetPort == targetPort && engine.isActiveFor(port: targetPort) {
            return
        }

        generation &+= 1
        let currentGen = generation
        activeTargetPort = targetPort

        let serviceName = Self.makeSafeServiceName()
        advertisedName = serviceName
        isAdvertisingP2P = false
        p2pStatusText = "正在启动点对点直连…"
        activeRelayCount = 0

        engine.start(
            forwardingToPort: UInt16(targetPort),
            serviceName: serviceName,
            onStateChange: { [weak self] advertising, status in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == currentGen else { return }
                    self.isAdvertisingP2P = advertising
                    self.p2pStatusText = status
                }
            },
            onRelayCountChange: { [weak self] count in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == currentGen else { return }
                    self.activeRelayCount = count
                }
            }
        )
    }

    func stop() {
        generation &+= 1
        activeTargetPort = nil
        isAdvertisingP2P = false
        p2pStatusText = "已停止"
        activeRelayCount = 0
        engine.stop()
    }

    /// Builds a short, clean DNS-SD service name `"SlidePad (<hostLabel>)"`
    /// guaranteed to be <= 50 UTF-8 bytes without splitting multi-byte characters.
    nonisolated static func makeSafeServiceName() -> String {
        let rawHost = Host.current().localizedName?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleaned = rawHost
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let hostLabel = cleaned.isEmpty ? "Mac" : cleaned

        let prefix = "SlidePad ("
        let suffix = ")"
        let maxBytes = 50
        let budget = maxBytes - prefix.utf8.count - suffix.utf8.count

        var trimmed = ""
        var usedBytes = 0
        for ch in hostLabel {
            let chBytes = String(ch).utf8.count
            if usedBytes + chBytes > budget {
                break
            }
            trimmed.append(ch)
            usedBytes += chBytes
        }

        let finalLabel = trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(prefix)\(finalLabel.isEmpty ? "Mac" : finalLabel)\(suffix)"
    }
}

// MARK: - Queue-Isolated Network Engine

private final class TunnelEngine: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.example.slidepad.mac.p2p-tunnel", qos: .userInitiated)
    private let stateLock = NSLock()

    // Protected by stateLock for quick synchronous idempotency checks from MainActor
    private var _activePort: Int?
    private var _isRunning: Bool = false

    // Strictly owned by `queue`
    private var listener: NWListener?
    private var activePairs: [UUID: TunnelRelayPair] = [:]
    private var engineGeneration: UInt64 = 0
    private var retryWorkItem: DispatchWorkItem?

    func isActiveFor(port: Int) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isRunning && _activePort == port
    }

    func start(
        forwardingToPort targetPort: UInt16,
        serviceName: String,
        onStateChange: @escaping @Sendable (Bool, String) -> Void,
        onRelayCountChange: @escaping @Sendable (Int) -> Void
    ) {
        stateLock.lock()
        _activePort = Int(targetPort)
        _isRunning = true
        stateLock.unlock()

        queue.async { [weak self] in
            guard let self else { return }
            self.engineGeneration &+= 1
            let gen = self.engineGeneration
            self.tearDownOnQueue()
            self.startListenerOnQueue(
                forwardingToPort: targetPort,
                serviceName: serviceName,
                generation: gen,
                onStateChange: onStateChange,
                onRelayCountChange: onRelayCountChange
            )
        }
    }

    func stop() {
        stateLock.lock()
        _activePort = nil
        _isRunning = false
        stateLock.unlock()

        queue.async { [weak self] in
            guard let self else { return }
            self.engineGeneration &+= 1
            self.tearDownOnQueue()
        }
    }

    private func startListenerOnQueue(
        forwardingToPort targetPort: UInt16,
        serviceName: String,
        generation gen: UInt64,
        onStateChange: @escaping @Sendable (Bool, String) -> Void,
        onRelayCountChange: @escaping @Sendable (Int) -> Void
    ) {
        guard gen == engineGeneration else { return }

        let params = NWParameters.tcp
        params.includePeerToPeer = true
        params.allowLocalEndpointReuse = true
        params.preferNoProxies = true
        if let tcpOptions = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcpOptions.noDelay = true
            tcpOptions.enableKeepalive = true
            tcpOptions.keepaliveIdle = 15
        }

        let newListener: NWListener
        do {
            newListener = try NWListener(using: params)
        } catch {
            markInactive()
            onStateChange(false, "点对点监听创建失败：\(error.localizedDescription)")
            return
        }

        newListener.service = NWListener.Service(name: serviceName, type: "_slidepad-p2p._tcp")

        newListener.stateUpdateHandler = { [weak self] state in
            guard let self, self.engineGeneration == gen else { return }
            switch state {
            case .setup:
                onStateChange(false, "正在启动点对点直连…")
            case .waiting(let error):
                onStateChange(false, "等待无线网卡就绪（\(error.localizedDescription)）")
            case .ready:
                onStateChange(true, "点对点直连已开启（AirDrop 同款，无视学校 Wi-Fi 隔离）")
            case .failed(let error):
                onStateChange(false, "点对点直连中断，正在重连（\(error.localizedDescription)）")
                self.listener?.stateUpdateHandler = nil
                self.listener?.newConnectionHandler = nil
                self.listener?.cancel()
                self.listener = nil
                self.scheduleRetryOnQueue(
                    forwardingToPort: targetPort,
                    serviceName: serviceName,
                    generation: gen,
                    onStateChange: onStateChange,
                    onRelayCountChange: onRelayCountChange
                )
            case .cancelled:
                onStateChange(false, "已停止")
            @unknown default:
                break
            }
        }

        newListener.newConnectionHandler = { [weak self] incomingConnection in
            guard let self, self.engineGeneration == gen else {
                incomingConnection.cancel()
                return
            }
            self.handleIncomingConnectionOnQueue(
                incomingConnection,
                targetPort: targetPort,
                generation: gen,
                onRelayCountChange: onRelayCountChange
            )
        }

        listener = newListener
        newListener.start(queue: queue)
    }

    private func scheduleRetryOnQueue(
        forwardingToPort targetPort: UInt16,
        serviceName: String,
        generation gen: UInt64,
        onStateChange: @escaping @Sendable (Bool, String) -> Void,
        onRelayCountChange: @escaping @Sendable (Int) -> Void
    ) {
        retryWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.engineGeneration == gen else { return }
            self.startListenerOnQueue(
                forwardingToPort: targetPort,
                serviceName: serviceName,
                generation: gen,
                onStateChange: onStateChange,
                onRelayCountChange: onRelayCountChange
            )
        }
        retryWorkItem = item
        queue.asyncAfter(deadline: .now() + 2.0, execute: item)
    }

    private func handleIncomingConnectionOnQueue(
        _ incoming: NWConnection,
        targetPort: UInt16,
        generation gen: UInt64,
        onRelayCountChange: @escaping @Sendable (Int) -> Void
    ) {
        guard let nwPort = NWEndpoint.Port(rawValue: targetPort) else {
            incoming.cancel()
            return
        }

        let localParams = NWParameters.tcp
        localParams.preferNoProxies = true
        if let localTcp = localParams.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            localTcp.noDelay = true
            localTcp.connectionTimeout = 5
        }

        let local = NWConnection(
            host: .ipv4(.loopback),
            port: nwPort,
            using: localParams
        )

        let id = UUID()
        let pair = TunnelRelayPair(
            id: id,
            incoming: incoming,
            local: local,
            queue: queue
        ) { [weak self] closedID in
            guard let self else { return }
            if self.activePairs.removeValue(forKey: closedID) != nil, self.engineGeneration == gen {
                onRelayCountChange(self.activePairs.count)
            }
        }

        activePairs[id] = pair
        onRelayCountChange(activePairs.count)
        pair.start()
    }

    private func tearDownOnQueue() {
        retryWorkItem?.cancel()
        retryWorkItem = nil

        if let currentListener = listener {
            currentListener.stateUpdateHandler = nil
            currentListener.newConnectionHandler = nil
            currentListener.cancel()
            listener = nil
        }

        let pairs = Array(activePairs.values)
        activePairs.removeAll()
        for pair in pairs {
            pair.cancelSilently()
        }
    }

    private func markInactive() {
        stateLock.lock()
        _activePort = nil
        _isRunning = false
        stateLock.unlock()
    }
}

// MARK: - Bidirectional Byte-Relay Pair

/// Manages a single bidirectional TCP relay between an incoming AWDL/P2P connection
/// and a companion loopback connection to the local Python HTTP/WebSocket server.
/// All methods and callbacks execute strictly on the shared serial `queue`.
private final class TunnelRelayPair {
    private enum Direction {
        case incomingToLocal
        case localToIncoming
    }

    let id: UUID
    private let incoming: NWConnection
    private let local: NWConnection
    private let queue: DispatchQueue
    private var onClosed: ((UUID) -> Void)?

    private var incomingReady = false
    private var localReady = false
    private var pumpsStarted = false
    private var incomingToLocalEOF = false
    private var localToIncomingEOF = false
    private var isClosed = false
    private var halfCloseTimeoutItem: DispatchWorkItem?

    private static let halfCloseGraceTimeout: TimeInterval = 5.0

    init(
        id: UUID,
        incoming: NWConnection,
        local: NWConnection,
        queue: DispatchQueue,
        onClosed: @escaping (UUID) -> Void
    ) {
        self.id = id
        self.incoming = incoming
        self.local = local
        self.queue = queue
        self.onClosed = onClosed
    }

    func start() {
        incoming.stateUpdateHandler = { [weak self] state in
            guard let self, !self.isClosed else { return }
            switch state {
            case .ready:
                self.incomingReady = true
                self.startPumpsIfReady()
            case .failed, .cancelled:
                self.teardown()
            default:
                break
            }
        }

        local.stateUpdateHandler = { [weak self] state in
            guard let self, !self.isClosed else { return }
            switch state {
            case .ready:
                self.localReady = true
                self.startPumpsIfReady()
            case .waiting, .failed, .cancelled:
                // Loopback entering .waiting (e.g. ECONNREFUSED) means local server isn't listening;
                // fail fast so the iPad client can retry cleanly instead of hanging.
                self.teardown()
            default:
                break
            }
        }

        incoming.start(queue: queue)
        local.start(queue: queue)
    }

    /// Cancels both endpoints immediately during bulk engine shutdown without firing `onClosed`.
    func cancelSilently() {
        guard !isClosed else { return }
        isClosed = true
        halfCloseTimeoutItem?.cancel()
        halfCloseTimeoutItem = nil
        onClosed = nil
        incoming.stateUpdateHandler = nil
        local.stateUpdateHandler = nil
        incoming.cancel()
        local.cancel()
    }

    private func startPumpsIfReady() {
        guard !isClosed, !pumpsStarted, incomingReady, localReady else { return }
        pumpsStarted = true
        pump(from: incoming, to: local, direction: .incomingToLocal)
        pump(from: local, to: incoming, direction: .localToIncoming)
    }

    private func pump(from source: NWConnection, to destination: NWConnection, direction: Direction) {
        guard !isClosed else { return }
        source.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self, !self.isClosed else { return }

            if error != nil {
                self.teardown()
                return
            }

            if isComplete {
                // Propagate clean half-close EOF (and any final bytes) to the peer.
                let finalPayload = data ?? Data()
                destination.send(
                    content: finalPayload,
                    contentContext: .finalMessage,
                    isComplete: true,
                    completion: .contentProcessed { [weak self] sendError in
                        guard let self, !self.isClosed else { return }
                        if sendError != nil {
                            self.teardown()
                            return
                        }
                        self.markEOF(for: direction)
                    }
                )
                return
            }

            if let chunk = data, !chunk.isEmpty {
                destination.send(
                    content: chunk,
                    contentContext: .defaultMessage,
                    isComplete: false,
                    completion: .contentProcessed { [weak self] sendError in
                        guard let self, !self.isClosed else { return }
                        if sendError != nil {
                            self.teardown()
                            return
                        }
                        // Backpressure: issue next receive only after downstream send completes.
                        self.pump(from: source, to: destination, direction: direction)
                    }
                )
            } else {
                // Guard against empty non-complete receive spinning
                self.teardown()
            }
        }
    }

    private func markEOF(for direction: Direction) {
        switch direction {
        case .incomingToLocal:
            incomingToLocalEOF = true
        case .localToIncoming:
            localToIncomingEOF = true
        }
        if incomingToLocalEOF && localToIncomingEOF {
            teardown()
        } else if halfCloseTimeoutItem == nil {
            let grace = DispatchWorkItem { [weak self] in
                self?.teardown()
            }
            halfCloseTimeoutItem = grace
            queue.asyncAfter(deadline: .now() + Self.halfCloseGraceTimeout, execute: grace)
        }
    }

    private func teardown() {
        guard !isClosed else { return }
        isClosed = true
        halfCloseTimeoutItem?.cancel()
        halfCloseTimeoutItem = nil
        let callback = onClosed
        onClosed = nil
        incoming.stateUpdateHandler = nil
        local.stateUpdateHandler = nil
        incoming.cancel()
        local.cancel()
        callback?(id)
    }
}
