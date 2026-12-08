import AppKit
import Combine
import Darwin
import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct MacCategoryItem: Identifiable, Codable, Hashable {
    let id: String
    let name: String
    let color: String
}

struct MacDeckItem: Identifiable, Codable, Hashable {
    var id: String { file }
    let file: String
    let lane: String
    let code: String
    let topic: String
    let both: String
    let source: String?
    let category: String?
    var isBothRoute: Bool { both == "1" }
    var isAddedExternal: Bool { source == "added" }
    var effectiveCategory: String {
        (category?.isEmpty == false ? category! : lane)
    }
}

struct MacPDFItem: Identifiable, Codable, Hashable {
    var id: String { file }
    let file: String
    let kind: String
    let lane: String
    let code: String
    let topic: String
    let answerFile: String
    let source: String?
    let category: String?
    var isAddedExternal: Bool { source == "added" }
    var displayFileName: String {
        URL(fileURLWithPath: file).lastPathComponent
    }
    var displayTitle: String {
        topic.isEmpty ? displayFileName : topic
    }
    var effectiveCategory: String {
        (category?.isEmpty == false ? category! : lane)
    }
}

struct MacLanIP: Identifiable, Codable, Hashable {
    var id: String { "\(iface)-\(ip)" }
    let iface: String
    let label: String
    let ip: String
}

struct MacClientCounts: Codable, Hashable {
    var stage: Int = 0
    var pad: Int = 0
    var launcher: Int = 0
}

struct MacBlankState: Codable, Hashable {
    let mode: String

    init(mode: String = "none") {
        self.mode = mode
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.mode = try container.decodeIfPresent(String.self, forKey: .mode) ?? "none"
    }
}

struct MacTimerState: Codable, Hashable {
    let active: Bool
    let running: Bool
    let endsAt: Double
    let remainingSec: Double
    let totalSec: Double
    let label: String

    init(
        active: Bool = false,
        running: Bool = false,
        endsAt: Double = 0,
        remainingSec: Double = 0,
        totalSec: Double = 0,
        label: String = ""
    ) {
        self.active = active
        self.running = running
        self.endsAt = endsAt
        self.remainingSec = remainingSec
        self.totalSec = totalSec
        self.label = label
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.active = try container.decodeIfPresent(Bool.self, forKey: .active) ?? false
        self.running = try container.decodeIfPresent(Bool.self, forKey: .running) ?? false
        self.endsAt = try container.decodeIfPresent(Double.self, forKey: .endsAt) ?? 0
        self.remainingSec = try container.decodeIfPresent(Double.self, forKey: .remainingSec) ?? 0
        self.totalSec = try container.decodeIfPresent(Double.self, forKey: .totalSec) ?? 0
        self.label = try container.decodeIfPresent(String.self, forKey: .label) ?? ""
    }
}

struct MacServerInfo: Codable {
    let serverPid: Int?
    let slidesDir: String
    let port: Int
    let p2pRelayPort: Int?
    let lanIps: [MacLanIP]
    let padUrl: String
    let stageUrl: String
    let currentDeck: String
    let currentQuery: String
    let clients: MacClientCounts
    let decks: [MacDeckItem]
    let pdfs: [MacPDFItem]?
    let categories: [MacCategoryItem]?
    let blank: MacBlankState?
    let timer: MacTimerState?
    let cardsCount: Int?
    let currentSlideKey: String?
}

/// Thread-safe UTF-8 stream line buffer that retains incomplete trailing UTF-8 byte sequences
/// and partial lines across `FileHandle.readabilityHandler` chunks so split Chinese characters
/// or split port announcements are never dropped.
private final class PendingUTF8LogBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var pendingLogData = Data()
    private let maxUnframedBytes = 4096

    func append(_ chunk: Data) -> [String] {
        lock.lock()
        defer { lock.unlock() }

        pendingLogData.append(chunk)
        var lines: [String] = []

        while let newlineIdx = pendingLogData.firstIndex(of: 0x0A) {
            var lineSlice = pendingLogData[pendingLogData.startIndex..<newlineIdx]
            if lineSlice.last == 0x0D {
                lineSlice = lineSlice.dropLast()
            }
            pendingLogData.removeSubrange(pendingLogData.startIndex...newlineIdx)
            if !lineSlice.isEmpty {
                lines.append(String(decoding: lineSlice, as: UTF8.self))
            }
        }

        if pendingLogData.count > maxUnframedBytes {
            let incompleteCount = Self.incompleteTrailingUTF8ByteCount(in: pendingLogData)
            let safeCount = pendingLogData.count - incompleteCount
            if safeCount > 0 {
                let prefix = pendingLogData.prefix(safeCount)
                pendingLogData.removeFirst(safeCount)
                let text = String(decoding: prefix, as: UTF8.self)
                if !text.isEmpty {
                    lines.append(text)
                }
            }
        }

        return lines
    }

    func flush() -> [String] {
        lock.lock()
        defer { lock.unlock() }

        guard !pendingLogData.isEmpty else { return [] }
        var remaining = pendingLogData
        pendingLogData.removeAll(keepingCapacity: false)
        if remaining.last == 0x0D {
            remaining.removeLast()
        }
        let text = String(decoding: remaining, as: UTF8.self)
        return text.isEmpty ? [] : [text]
    }

    private static func incompleteTrailingUTF8ByteCount(in data: Data) -> Int {
        guard !data.isEmpty else { return 0 }
        let maxLookback = min(data.count, 3)
        for back in 1...maxLookback {
            let idx = data.index(data.endIndex, offsetBy: -back)
            let byte = data[idx]
            if (byte & 0x80) == 0x00 {
                return 0
            }
            if (byte & 0xC0) == 0x80 {
                continue
            }
            let expectedLength: Int
            if (byte & 0xE0) == 0xC0 {
                expectedLength = 2
            } else if (byte & 0xF0) == 0xE0 {
                expectedLength = 3
            } else if (byte & 0xF8) == 0xF0 {
                expectedLength = 4
            } else {
                return 0
            }
            return back < expectedLength ? back : 0
        }
        return 0
    }
}

@MainActor
final class ServerManager: ObservableObject {
    static let shared = ServerManager()

    @Published var isRunning: Bool = false
    @Published var isRefreshingDirectory: Bool = false
    @Published var isClearingDeck: Bool = false
    @Published var clearDeckDone: Bool = false
    @Published var isExportingPDF: Bool = false
    @Published var isClearingCards: Bool = false
    @Published var lastExportedPDFURL: URL? = nil
    @Published var lastLibraryNotice: String? = nil
    @Published var lastLibraryNoticeIsError: Bool = false
    @Published var statusMessage: String = "准备启动…"
    @Published var slidesDirectory: String
    @Published var recentDirectories: [String]
    @Published var serverInfo: MacServerInfo?
    @Published var selectedIP: String = ""
    @Published var clients = MacClientCounts()
    @Published var activeDeck: String = ""
    @Published var activeCardsCount: Int = 0
    @Published var blankMode: String = "none"
    @Published var timerActive: Bool = false
    @Published var timerRunning: Bool = false
    @Published var timerEndsAt: Double = 0
    @Published var timerRemainingSec: Double = 0
    @Published var timerTotalSec: Double = 0
    @Published var timerLabel: String = ""
    @Published var logs: [String] = []
    @Published var port: Int = 8765 {
        didSet {
            if isRunning && port != oldValue {
                startP2PTunnelIfRunning()
            }
        }
    }
    @Published var autoOpenStageOnRemoteDeck: Bool {
        didSet {
            UserDefaults.standard.set(autoOpenStageOnRemoteDeck, forKey: defaultsAutoOpenStageKey)
        }
    }

    let p2pTunnel = P2PTunnelServer()

    private let directSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.connectionProxyDictionary = [:]
        cfg.waitsForConnectivity = false
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.timeoutIntervalForRequest = 10
        return URLSession(configuration: cfg)
    }()

    private var p2pCancellable: AnyCancellable?
    private var process: Process?
    private var outputPipe: Pipe?
    private var wsTask: URLSessionWebSocketTask?
    private var wsReconnectTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?
    private var startTask: Task<Void, Never>?
    private var noticeClearTask: Task<Void, Never>?
    private var cardsRefreshTask: Task<Void, Never>?
    private var startGeneration: UInt64 = 0
    private var announcedPort: Int?
    private var p2pRelayPort: Int = 0
    private var loggedForeignPidForGeneration: Bool = false
    private var cachedPythonPath: String?

    /// Routes external P2P tunnel traffic to the backend's non-privileged loopback relay port
    /// whenever available, falling back to `port` only for older backends that do not report one.
    private var effectiveP2PTargetPort: Int {
        (1...65535).contains(p2pRelayPort) ? p2pRelayPort : port
    }

    private func startP2PTunnelIfRunning() {
        guard isRunning else { return }
        p2pTunnel.start(forwardingToPort: effectiveP2PTargetPort)
    }

    private func updateP2PRelayPort(_ newPort: Int) {
        guard (1...65535).contains(newPort) else { return }
        if p2pRelayPort != newPort {
            p2pRelayPort = newPort
            appendLog("点对点直连已绑定非特权中继端口：127.0.0.1:\(newPort)")
        }
        if isRunning {
            p2pTunnel.start(forwardingToPort: newPort)
        }
    }

    private static var defaultDir: String {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/SlidePad/Slides", isDirectory: true)
            .path
        if !FileManager.default.fileExists(atPath: dir) {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private let defaultsDirKey = "SlidePadMac.slidesDir"
    private let defaultsRecentKey = "SlidePadMac.recentDirs"
    private let defaultsAutoOpenStageKey = "SlidePadMac.autoOpenStageOnRemoteDeck"

    var localBaseURL: URL {
        URL(string: "http://127.0.0.1:\(port)")!
    }

    var stageURL: URL {
        URL(string: "http://127.0.0.1:\(port)/__slidepad__/stage?host=macapp")!
    }

    var padConnectURL: String {
        let ip = selectedIP.isEmpty ? (serverInfo?.lanIps.first?.ip ?? "127.0.0.1") : selectedIP
        return "http://\(ip):\(port)/__slidepad__/pad"
    }

    var isActiveDeckPDF: Bool {
        activeDeck.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasSuffix(".pdf")
    }

    private init() {
        let fallbackDir = Self.defaultDir
        let saved = UserDefaults.standard.string(forKey: defaultsDirKey) ?? fallbackDir
        let initial = FileManager.default.fileExists(atPath: saved) ? saved : fallbackDir
        self.slidesDirectory = initial

        var recents = UserDefaults.standard.stringArray(forKey: defaultsRecentKey) ?? [initial]
        if !recents.contains(initial) { recents.insert(initial, at: 0) }
        self.recentDirectories = recents

        if UserDefaults.standard.object(forKey: defaultsAutoOpenStageKey) == nil {
            self.autoOpenStageOnRemoteDeck = true
        } else {
            self.autoOpenStageOnRemoteDeck = UserDefaults.standard.bool(forKey: defaultsAutoOpenStageKey)
        }

        self.p2pCancellable = p2pTunnel.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }

    func startServer() {
        startGeneration &+= 1
        let generation = startGeneration

        startTask?.cancel()
        startTask = nil
        cancelBackgroundTasksAndWS()
        p2pTunnel.stop()

        let previousProcess = detachCurrentProcess()
        isRunning = false
        resetPresentationOverlayState()

        let targetDir = slidesDirectory
        guard FileManager.default.fileExists(atPath: targetDir) else {
            if let old = previousProcess {
                Task.detached(priority: .utility) {
                    Self.terminateProcessTreeSynchronously(old)
                }
            }
            statusMessage = "找不到课件目录：\(targetDir)"
            appendLog("错误：目录不存在 \(targetDir)")
            return
        }

        guard let serverScript = locateServerScript() else {
            if let old = previousProcess {
                Task.detached(priority: .utility) {
                    Self.terminateProcessTreeSynchronously(old)
                }
            }
            statusMessage = "未找到内置 server.py"
            appendLog("错误：Bundle 或工作区中未找到 slidepad/server.py")
            return
        }

        statusMessage = previousProcess != nil ? "正在重启同步服务…" : "正在查找 Python 环境…"
        let cachedPython = cachedPythonPath

        startTask = Task { @MainActor [weak self] in
            let pythonPath: String? = await Task.detached(priority: .userInitiated) {
                // Ensure the previous server & its grandchild dns-sd exit cleanly BEFORE binding port 8765
                if let old = previousProcess {
                    Self.terminateProcessTreeSynchronously(old)
                }
                if let cached = cachedPython, FileManager.default.isExecutableFile(atPath: cached) {
                    return cached
                }
                return Self.locatePythonWithAiohttp()
            }.value

            guard let self, self.startGeneration == generation, !Task.isCancelled else { return }

            guard let pythonPath else {
                self.statusMessage = "未找到包含 aiohttp 的 Python 3"
                self.appendLog("错误：请确认已安装 Python 3 及 aiohttp")
                return
            }

            self.cachedPythonPath = pythonPath
            self.launchPythonProcess(
                pythonPath: pythonPath,
                serverScript: serverScript,
                slidesDir: targetDir,
                generation: generation
            )
        }
    }

    private func launchPythonProcess(
        pythonPath: String,
        serverScript: URL,
        slidesDir: String,
        generation: UInt64
    ) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: pythonPath)
        // Put python3 in its own process group (os.setpgrp) before server.py spawns dns-sd,
        // so killing -pgid reliably terminates both python3 and its grandchild dns-sd.
        let pgrpBootstrap = """
        import os, runpy, sys
        try:
            os.setpgrp()
        except OSError:
            pass
        sys.argv = sys.argv[1:]
        sys.path.insert(0, os.path.dirname(os.path.abspath(sys.argv[0])))
        runpy.run_path(sys.argv[0], run_name="__main__")
        """
        proc.arguments = [
            "-u",
            "-c", pgrpBootstrap,
            serverScript.path,
            "--dir", slidesDir,
            "--port", "8765",
            "--no-open",
        ]
        proc.currentDirectoryURL = serverScript.deletingLastPathComponent()

        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        self.outputPipe = pipe
        self.announcedPort = nil
        self.p2pRelayPort = 0
        self.loggedForeignPidForGeneration = false

        let logBuffer = PendingUTF8LogBuffer()
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                // Critical: clear handler on EOF to prevent 100% CPU busy-spin
                handle.readabilityHandler = nil
                let remaining = logBuffer.flush()
                if !remaining.isEmpty {
                    Task { @MainActor in
                        guard let self, self.startGeneration == generation else { return }
                        self.handleServerLogLines(remaining)
                    }
                }
                return
            }
            let lines = logBuffer.append(data)
            guard !lines.isEmpty else { return }
            Task { @MainActor in
                guard let self, self.startGeneration == generation else { return }
                self.handleServerLogLines(lines)
            }
        }

        proc.terminationHandler = { [weak self] terminatedProc in
            pipe.fileHandleForReading.readabilityHandler = nil
            Task { @MainActor in
                guard let self, self.process === terminatedProc else { return }
                self.outputPipe = nil
                self.process = nil
                self.announcedPort = nil
                self.p2pRelayPort = 0
                self.isRunning = false
                self.resetPresentationOverlayState()
                self.p2pTunnel.stop()
                self.wsReconnectTask?.cancel()
                self.wsReconnectTask = nil
                self.wsTask?.cancel(with: .goingAway, reason: nil)
                self.wsTask = nil
                self.statusMessage = "服务已停止 (退出码 \(terminatedProc.terminationStatus))"
            }
        }

        do {
            try proc.run()
            self.process = proc
            self.port = 8765
            self.statusMessage = "正在启动同步服务…"
            waitUntilReady(generation: generation, expectedProc: proc)
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            self.outputPipe = nil
            self.statusMessage = "启动失败：\(error.localizedDescription)"
            appendLog("启动失败：\(error.localizedDescription)")
        }
    }

    private func handleServerLogLines(_ lines: [String]) {
        for line in lines {
            appendLog(line)
            if let parsedPort = Self.extractBoundPort(from: line) {
                announcedPort = parsedPort
                if port != parsedPort {
                    port = parsedPort
                }
            }
            if let relayPort = Self.extractP2PRelayPort(from: line) {
                updateP2PRelayPort(relayPort)
            }
        }
    }

    private nonisolated static func extractBoundPort(from line: String) -> Int? {
        for prefix in ["http://localhost:", "http://127.0.0.1:"] {
            if let range = line.range(of: prefix) {
                let tail = line[range.upperBound...]
                let digits = tail.prefix { $0.isNumber }
                if let parsed = Int(digits), (1...65535).contains(parsed) {
                    return parsed
                }
            }
        }
        return nil
    }

    private nonisolated static func extractP2PRelayPort(from line: String) -> Int? {
        guard let range = line.range(of: "P2P_RELAY_PORT=") else { return nil }
        let tail = line[range.upperBound...]
        let digits = tail.prefix { $0.isNumber }
        guard !digits.isEmpty, let parsed = Int(digits), (1...65535).contains(parsed) else {
            return nil
        }
        return parsed
    }

    /// Synchronously stops the running Python server and its entire process group (including dns-sd).
    /// Safe and required to call directly from `applicationWillTerminate`.
    func stopServerSynchronously() {
        startGeneration &+= 1
        startTask?.cancel()
        startTask = nil
        cancelBackgroundTasksAndWS()
        p2pTunnel.stop()

        if let proc = detachCurrentProcess() {
            Self.terminateProcessTreeSynchronously(proc, timeout: 1.5)
        }
        isRunning = false
        resetPresentationOverlayState()
        statusMessage = "服务已停止"
    }

    private func resetPresentationOverlayState() {
        activeCardsCount = 0
        blankMode = "none"
        timerActive = false
        timerRunning = false
        timerEndsAt = 0
        timerRemainingSec = 0
        timerTotalSec = 0
        timerLabel = ""
    }

    func stopServer() {
        stopServerSynchronously()
    }

    private func cancelBackgroundTasksAndWS() {
        pollTask?.cancel()
        pollTask = nil
        cardsRefreshTask?.cancel()
        cardsRefreshTask = nil
        wsReconnectTask?.cancel()
        wsReconnectTask = nil
        wsTask?.cancel(with: .goingAway, reason: nil)
        wsTask = nil
    }

    private func detachCurrentProcess() -> Process? {
        outputPipe?.fileHandleForReading.readabilityHandler = nil
        outputPipe = nil
        announcedPort = nil
        p2pRelayPort = 0
        let old = process
        process = nil
        return old
    }

    private nonisolated static func terminateProcessTreeSynchronously(_ proc: Process, timeout: TimeInterval = 1.5) {
        let pid = proc.processIdentifier
        guard pid > 0 else { return }

        let selfPgid = getpgrp()
        let childPgid = getpgid(pid)
        let ownsProcessGroup = (childPgid == pid && childPgid > 0 && childPgid != selfPgid)

        if proc.isRunning {
            if ownsProcessGroup {
                _ = Darwin.kill(-childPgid, SIGTERM)
            } else {
                proc.terminate()
            }

            let deadline = Date().addingTimeInterval(timeout)
            while proc.isRunning && Date() < deadline {
                usleep(25_000)
            }

            if proc.isRunning {
                if ownsProcessGroup {
                    _ = Darwin.kill(-childPgid, SIGKILL)
                } else {
                    _ = Darwin.kill(pid, SIGKILL)
                }
                let killDeadline = Date().addingTimeInterval(0.35)
                while proc.isRunning && Date() < killDeadline {
                    usleep(15_000)
                }
            }
        } else if ownsProcessGroup {
            // Reap any lingering grandchild (e.g. dns-sd) even if python already exited
            _ = Darwin.kill(-childPgid, SIGTERM)
        }
    }

    func changeDirectory(to path: String) {
        slidesDirectory = path
        UserDefaults.standard.set(path, forKey: defaultsDirKey)
        recentDirectories.removeAll { $0 == path }
        recentDirectories.insert(path, at: 0)
        if recentDirectories.count > 6 { recentDirectories = Array(recentDirectories.prefix(6)) }
        UserDefaults.standard.set(recentDirectories, forKey: defaultsRecentKey)
        startServer()
    }

    func pickDirectoryPanel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "设为课件目录"
        panel.message = "选择包含 HTML 课件或 PDF 的文件夹"
        if panel.runModal() == .OK, let url = panel.url {
            changeDirectory(to: url.path)
        }
    }

    func dismissLibraryNotice() {
        noticeClearTask?.cancel()
        noticeClearTask = nil
        lastLibraryNotice = nil
        lastLibraryNoticeIsError = false
        lastExportedPDFURL = nil
    }

    func revealLastExportedPDF() {
        guard let url = lastExportedPDFURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func showLibraryNotice(
        _ message: String,
        isError: Bool = false,
        durationSeconds: Double = 3.2,
        exportedPDFURL: URL? = nil
    ) {
        noticeClearTask?.cancel()
        lastLibraryNotice = message
        lastLibraryNoticeIsError = isError
        lastExportedPDFURL = exportedPDFURL
        let clampedSeconds = max(1.0, durationSeconds)
        noticeClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(clampedSeconds * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.lastLibraryNotice = nil
            self.lastLibraryNoticeIsError = false
            self.lastExportedPDFURL = nil
            self.noticeClearTask = nil
        }
    }

    private nonisolated static func parseErrorMessage(data: Data, response: URLResponse?) -> String {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let err = obj["error"] as? String, !err.isEmpty {
            return err
        }
        if let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !text.isEmpty, text.count <= 160 {
            return text
        }
        if let http = response as? HTTPURLResponse {
            return "HTTP \(http.statusCode)"
        }
        return "服务器返回异常响应"
    }

    func pdfURL(for file: String) -> URL {
        var url = localBaseURL.appendingPathComponent("slides")
        let trimmed = file.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        for segment in trimmed.split(separator: "/") {
            url.appendPathComponent(String(segment))
        }
        return url
    }

    func addFileFromPanel(category: String = "") {
        guard isRunning else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.html, .pdf]
        panel.prompt = "添加到课件列表"
        panel.message = "选择一个或多个独立 HTML 课件或 PDF 文件添加到 SlidePad"
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }

        let urls = panel.urls
        let targetCategory = Self.sanitizeTargetCategory(category)
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.uploadLibraryFiles(urls, category: targetCategory)
        }
    }

    func addDroppedURLs(_ urls: [URL], category: String = "") {
        guard isRunning, !urls.isEmpty else { return }
        let targetCategory = Self.sanitizeTargetCategory(category)
        Task { @MainActor [weak self] in
            guard let self else { return }
            let resolvedURLs = await Task.detached(priority: .userInitiated) {
                Self.resolveDroppedSlideURLs(urls)
            }.value
            guard !resolvedURLs.isEmpty else {
                self.showLibraryNotice("未找到可添加的 HTML 或 PDF 文件", isError: true)
                return
            }
            await self.uploadLibraryFiles(resolvedURLs, category: targetCategory)
        }
    }

    private nonisolated static func sanitizeTargetCategory(_ category: String) -> String {
        let trimmed = category.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "__uncategorized__" { return "" }
        return trimmed
    }

    private nonisolated static func resolveDroppedSlideURLs(_ urls: [URL]) -> [URL] {
        let supportedExtensions: Set<String> = ["html", "htm", "pdf"]
        let fm = FileManager.default
        var candidates: [URL] = []
        var seenPaths: Set<String> = []

        func appendCandidate(_ fileURL: URL) {
            let std = fileURL.standardizedFileURL
            let name = std.lastPathComponent
            guard !name.hasPrefix(".") else { return }
            guard supportedExtensions.contains(std.pathExtension.lowercased()) else { return }
            if seenPaths.insert(std.path).inserted {
                candidates.append(std)
            }
        }

        for rawURL in urls where rawURL.isFileURL {
            let url = rawURL.standardizedFileURL
            let resourceValues = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
            let isDir = (resourceValues?.isDirectory == true) && (resourceValues?.isPackage != true)
            if isDir {
                if let entries = try? fm.contentsOfDirectory(
                    at: url,
                    includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
                    options: [.skipsHiddenFiles]
                ) {
                    let sorted = entries.sorted {
                        $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
                    }
                    for entry in sorted {
                        let vals = try? entry.resourceValues(forKeys: [.isDirectoryKey])
                        if vals?.isDirectory == true { continue }
                        appendCandidate(entry)
                    }
                }
            } else {
                appendCandidate(url)
            }
        }

        // Skip *_ANSWERS.pdf when its paired question PDF is also in the batch so the server auto-pairs cleanly.
        var nonAnswerPDFKeys: Set<String> = []
        for url in candidates where url.pathExtension.lowercased() == "pdf" {
            let stemLower = url.deletingPathExtension().lastPathComponent.lowercased()
            if !stemLower.hasSuffix("_answers") {
                let dirLower = url.deletingLastPathComponent().path.lowercased()
                nonAnswerPDFKeys.insert("\(dirLower)|\(stemLower)")
            }
        }

        return candidates.filter { url in
            guard url.pathExtension.lowercased() == "pdf" else { return true }
            let stemLower = url.deletingPathExtension().lastPathComponent.lowercased()
            guard stemLower.hasSuffix("_answers") else { return true }
            let baseStem = String(stemLower.dropLast("_answers".count))
            let dirLower = url.deletingLastPathComponent().path.lowercased()
            return !nonAnswerPDFKeys.contains("\(dirLower)|\(baseStem)")
        }
    }

    private func uploadLibraryFiles(_ urls: [URL], category: String) async {
        let endpoint = localBaseURL.appendingPathComponent("__slidepad__/api/library/add")
        var addedCount = 0
        var failedCount = 0
        var lastAddedName = ""
        var firstError = ""

        for fileURL in urls {
            var req = URLRequest(url: endpoint)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(
                withJSONObject: ["path": fileURL.path, "category": category]
            )
            do {
                let (data, resp) = try await directSession.data(for: req)
                if let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                    addedCount += 1
                    lastAddedName = fileURL.lastPathComponent
                    appendLog("已添加外部文件：\(fileURL.lastPathComponent)")
                } else {
                    failedCount += 1
                    let errMsg = Self.parseErrorMessage(data: data, response: resp)
                    if firstError.isEmpty { firstError = errMsg }
                    appendLog("添加文件失败（\(fileURL.lastPathComponent)）：\(errMsg)")
                }
            } catch {
                failedCount += 1
                let errMsg = error.localizedDescription
                if firstError.isEmpty { firstError = errMsg }
                appendLog("添加文件失败（\(fileURL.lastPathComponent)）：\(errMsg)")
            }
        }
        await refreshInfo()

        if addedCount > 0 && failedCount == 0 {
            if addedCount == 1 {
                showLibraryNotice("已添加 \(lastAddedName)")
            } else {
                showLibraryNotice("已添加 \(addedCount) 个文件")
            }
        } else if addedCount > 0 && failedCount > 0 {
            showLibraryNotice("已添加 \(addedCount) 个文件，\(failedCount) 个失败：\(firstError)", isError: true)
        } else if failedCount > 0 {
            showLibraryNotice("添加失败：\(firstError)", isError: true)
        }
    }

    func removeLibraryItem(target: String) {
        guard isRunning, !target.isEmpty else { return }
        let displayName = URL(fileURLWithPath: target).lastPathComponent
        Task { @MainActor [weak self] in
            guard let self else { return }
            let ok = await self.postLibraryJSON(
                endpointPath: "__slidepad__/api/library/remove",
                payload: ["target": target],
                successLog: "已从列表移除：\(target)",
                failureLabel: "从列表移除失败（\(displayName)）"
            )
            if ok {
                self.showLibraryNotice("已移除 \(displayName)")
            }
            await self.refreshInfo()
        }
    }

    func addCategory(name: String, color: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isRunning, !trimmed.isEmpty else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.postLibraryJSON(
                endpointPath: "__slidepad__/api/categories/add",
                payload: ["name": trimmed, "color": color],
                successLog: "已创建分类：\(trimmed)",
                failureLabel: "创建分类失败（\(trimmed)）"
            )
            await self.refreshInfo()
        }
    }

    func renameCategory(target: String, name: String, color: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isRunning, !target.isEmpty, !trimmed.isEmpty else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.postLibraryJSON(
                endpointPath: "__slidepad__/api/categories/rename",
                payload: ["target": target, "name": trimmed, "color": color],
                successLog: "已更新分类：\(trimmed)",
                failureLabel: "更新分类失败（\(target)）"
            )
            await self.refreshInfo()
        }
    }

    func removeCategory(target: String) {
        guard isRunning, !target.isEmpty else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.postLibraryJSON(
                endpointPath: "__slidepad__/api/categories/remove",
                payload: ["target": target],
                successLog: "已删除分类：\(target)",
                failureLabel: "删除分类失败（\(target)）"
            )
            await self.refreshInfo()
        }
    }

    func reorderCategories(ids: [String]) {
        guard isRunning, !ids.isEmpty else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.postLibraryJSON(
                endpointPath: "__slidepad__/api/categories/reorder",
                payload: ["ids": ids],
                successLog: "已调整分类顺序",
                failureLabel: "调整分类顺序失败"
            )
            await self.refreshInfo()
        }
    }

    func assignCategory(target: String, category: String) {
        guard isRunning, !target.isEmpty else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.postLibraryJSON(
                endpointPath: "__slidepad__/api/library/set_category",
                payload: ["target": target, "category": category],
                successLog: category.isEmpty ? "已取消分类：\(target)" : "已移动到分类 \(category)：\(target)",
                failureLabel: "设置分类失败（\(target)）"
            )
            await self.refreshInfo()
        }
    }

    func clearLibrary(clearCategories: Bool = false) {
        guard isRunning else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let ok = await self.postLibraryJSON(
                endpointPath: "__slidepad__/api/library/clear",
                payload: ["clearCategories": clearCategories],
                successLog: clearCategories ? "已清空课件列表与自定义分类" : "已清空课件列表",
                failureLabel: "清空课件列表失败"
            )
            if ok {
                self.showLibraryNotice(clearCategories ? "已清空课件列表与分类" : "已清空课件列表")
            }
            await self.refreshInfo()
        }
    }

    @discardableResult
    private func postLibraryJSON(
        endpointPath: String,
        payload: [String: Any],
        successLog: String,
        failureLabel: String
    ) async -> Bool {
        let endpoint = localBaseURL.appendingPathComponent(endpointPath)
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        do {
            let (data, resp) = try await directSession.data(for: req)
            if let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                appendLog(successLog)
                return true
            } else {
                let errMsg = Self.parseErrorMessage(data: data, response: resp)
                appendLog("\(failureLabel)：\(errMsg)")
                showLibraryNotice("\(failureLabel)：\(errMsg)", isError: true)
                return false
            }
        } catch {
            appendLog("\(failureLabel)：\(error.localizedDescription)")
            showLibraryNotice("\(failureLabel)：\(error.localizedDescription)", isError: true)
            return false
        }
    }

    func refreshDirectory() {
        guard isRunning else {
            startServer()
            return
        }
        Task { @MainActor in
            isRefreshingDirectory = true
            await refreshInfo()
            isRefreshingDirectory = false
        }
    }

    func clearCurrentDeckInk() {
        guard isRunning, !isClearingDeck else { return }
        isClearingDeck = true
        clearDeckDone = false
        Task { @MainActor in
            defer { self.isClearingDeck = false }
            let url = localBaseURL.appendingPathComponent("__slidepad__/api/clear_deck")
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = Data("{}".utf8)
            do {
                let (data, resp) = try await directSession.data(for: req)
                if let http = resp as? HTTPURLResponse, http.statusCode == 200 {
                    self.activeCardsCount = 0
                    self.appendLog("已清空当前课件板书")
                    self.clearDeckDone = true
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    self.clearDeckDone = false
                } else {
                    let errMsg = Self.parseErrorMessage(data: data, response: resp)
                    self.appendLog("清空板书失败：\(errMsg)")
                }
            } catch {
                self.appendLog("清空板书失败：\(error.localizedDescription)")
            }
        }
    }

    func exportAnnotatedPDF(scope: String = "annotated") {
        guard isRunning else { return }
        guard !activeDeck.isEmpty else {
            showLibraryNotice("请先打开一个课件或 PDF 再导出板书", isError: true)
            return
        }
        guard !isExportingPDF else { return }

        let cleanScope = (scope.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "all") ? "all" : "annotated"
        isExportingPDF = true

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isExportingPDF = false }

            let endpoint = self.localBaseURL.appendingPathComponent("__slidepad__/api/export_pdf")
            var req = URLRequest(url: endpoint)
            req.httpMethod = "POST"
            req.timeoutInterval = 120
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: ["scope": cleanScope])

            do {
                let (data, resp) = try await self.directSession.data(for: req)
                guard let http = resp as? HTTPURLResponse else {
                    self.appendLog("导出板书失败：服务器返回异常响应")
                    self.showLibraryNotice("导出板书失败：服务器返回异常响应", isError: true)
                    return
                }

                if http.statusCode == 200, !data.isEmpty {
                    let pageCount = http.value(forHTTPHeaderField: "X-SlidePad-Page-Count")
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .flatMap { Int($0) }

                    let panel = NSSavePanel()
                    panel.allowedContentTypes = [.pdf]
                    panel.canCreateDirectories = true
                    panel.isExtensionHidden = false
                    panel.title = "导出板书 PDF"
                    panel.prompt = "导出 PDF"
                    panel.nameFieldStringValue = self.defaultExportPDFFileName()
                    if let desktopURL = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first {
                        panel.directoryURL = desktopURL
                    }

                    NSApp.activate(ignoringOtherApps: true)
                    guard panel.runModal() == .OK, let targetURL = panel.url else {
                        return
                    }

                    do {
                        try data.write(to: targetURL, options: .atomic)
                        let countSuffix = pageCount.map { "（\($0) 页）" } ?? ""
                        self.appendLog("已导出板书 PDF\(countSuffix)：\(targetURL.path)")
                        self.showLibraryNotice(
                            "已导出板书 PDF\(countSuffix)",
                            isError: false,
                            durationSeconds: 8.0,
                            exportedPDFURL: targetURL
                        )
                    } catch {
                        let errMsg = error.localizedDescription
                        self.appendLog("保存板书 PDF 失败：\(errMsg)")
                        self.showLibraryNotice("保存 PDF 失败：\(errMsg)", isError: true)
                    }
                } else if http.statusCode == 400 {
                    let errMsg = Self.parseErrorMessage(data: data, response: resp)
                    self.appendLog("导出板书提示：\(errMsg)")
                    self.showLibraryNotice(errMsg, isError: true)
                } else {
                    let errMsg = Self.parseErrorMessage(data: data, response: resp)
                    self.appendLog("导出板书失败：\(errMsg)")
                    self.showLibraryNotice("导出板书失败：\(errMsg)", isError: true)
                }
            } catch {
                let errMsg = error.localizedDescription
                self.appendLog("导出板书失败：\(errMsg)")
                self.showLibraryNotice("导出板书失败：\(errMsg)", isError: true)
            }
        }
    }

    func clearInjectedCards() {
        guard isRunning, !isClearingCards else { return }
        isClearingCards = true

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isClearingCards = false }

            let endpoint = self.localBaseURL.appendingPathComponent("__slidepad__/api/inject")
            var req = URLRequest(url: endpoint)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: ["action": "clear"])

            do {
                let (data, resp) = try await self.directSession.data(for: req)
                if let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                    self.activeCardsCount = 0
                    self.appendLog("已清除当前课件 AI 卡片")
                    self.showLibraryNotice("已清除 AI 卡片")
                } else {
                    let errMsg = Self.parseErrorMessage(data: data, response: resp)
                    self.appendLog("清除 AI 卡片失败：\(errMsg)")
                    self.showLibraryNotice("清除 AI 卡片失败：\(errMsg)", isError: true)
                }
            } catch {
                let errMsg = error.localizedDescription
                self.appendLog("清除 AI 卡片失败：\(errMsg)")
                self.showLibraryNotice("清除 AI 卡片失败：\(errMsg)", isError: true)
            }
        }
    }

    private func defaultExportPDFFileName() -> String {
        let rawTitle: String = {
            if let match = serverInfo?.decks.first(where: { $0.file == activeDeck }), !match.topic.isEmpty {
                return match.topic
            }
            if let match = serverInfo?.pdfs?.first(where: { $0.file == activeDeck }), !match.displayTitle.isEmpty {
                return match.displayTitle
            }
            return URL(fileURLWithPath: activeDeck).deletingPathExtension().lastPathComponent
        }()
        let safeDeckName = Self.sanitizeExportFileName(rawTitle)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmm"
        let timestamp = formatter.string(from: Date())
        return "\(safeDeckName)-板书-\(timestamp).pdf"
    }

    private nonisolated static func sanitizeExportFileName(_ raw: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/:\\?*\"<>|\r\n\t")
        let replaced = raw.components(separatedBy: forbidden).joined(separator: "_")
        let collapsed = replaced
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        guard !collapsed.isEmpty else { return "SlidePad" }
        if collapsed.count > 60 {
            return String(collapsed.prefix(60)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return collapsed
    }

    private func scheduleCardsInfoRefresh() {
        cardsRefreshTask?.cancel()
        cardsRefreshTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, self.isRunning else { return }
            _ = await self.refreshInfo()
        }
    }

    func openDeck(_ deck: MacDeckItem, audience: String?) {
        let query = audience.map { "aud=\($0)" } ?? ""
        Task { @MainActor [weak self] in
            guard let self else { return }
            let url = self.localBaseURL.appendingPathComponent("__slidepad__/api/open")
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: ["deck": deck.file, "query": query])
            do {
                let (data, resp) = try await self.directSession.data(for: req)
                if let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                    self.activeDeck = deck.file
                    self.scheduleCardsInfoRefresh()
                    if !StageWindowController.shared.isWindowVisible && self.clients.stage == 0 {
                        StageWindowController.shared.openStage(url: self.stageURL)
                    } else if self.wsTask == nil && StageWindowController.shared.isWindowVisible && self.clients.stage == 0 {
                        StageWindowController.shared.reloadIfOpen(url: self.stageURL)
                    }
                } else {
                    let errMsg = Self.parseErrorMessage(data: data, response: resp)
                    self.appendLog("打开课件失败（\(deck.file)）：\(errMsg)")
                    self.showLibraryNotice("打开课件失败：\(errMsg)", isError: true)
                }
            } catch {
                self.appendLog("打开课件失败（\(deck.file)）：\(error.localizedDescription)")
                self.showLibraryNotice("打开课件失败：\(error.localizedDescription)", isError: true)
            }
        }
    }

    func openPDF(_ pdf: MacPDFItem) {
        guard isRunning else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let url = self.localBaseURL.appendingPathComponent("__slidepad__/api/open")
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: ["deck": pdf.file, "query": ""])
            do {
                let (data, resp) = try await self.directSession.data(for: req)
                if let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                    self.activeDeck = pdf.file
                    self.scheduleCardsInfoRefresh()
                    self.appendLog("已打开 PDF：\(pdf.displayTitle)")
                    self.showLibraryNotice("已同步打开 PDF：\(pdf.displayTitle)")
                    if !StageWindowController.shared.isWindowVisible && self.clients.stage == 0 {
                        StageWindowController.shared.openStage(url: self.stageURL)
                    } else if self.wsTask == nil && StageWindowController.shared.isWindowVisible && self.clients.stage == 0 {
                        StageWindowController.shared.reloadIfOpen(url: self.stageURL)
                    }
                } else {
                    let errMsg = Self.parseErrorMessage(data: data, response: resp)
                    self.appendLog("打开 PDF 失败（\(pdf.displayFileName)）：\(errMsg)")
                    self.showLibraryNotice("打开 PDF 失败：\(errMsg)", isError: true)
                }
            } catch {
                self.appendLog("打开 PDF 失败（\(pdf.displayFileName)）：\(error.localizedDescription)")
                self.showLibraryNotice("打开 PDF 失败：\(error.localizedDescription)", isError: true)
            }
        }
    }

    func previewPDFInBrowser(_ pdf: MacPDFItem) {
        guard isRunning else { return }
        NSWorkspace.shared.open(pdfURL(for: pdf.file))
    }

    func previewPDFAnswerInBrowser(_ pdf: MacPDFItem) {
        guard isRunning, !pdf.answerFile.isEmpty else { return }
        NSWorkspace.shared.open(pdfURL(for: pdf.answerFile))
    }

    // MARK: - Classroom Blank Screen & Countdown Timer

    func setBlankMode(_ mode: String) {
        guard isRunning else { return }
        let normalized: String
        switch mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "black", "white", "none", "toggle":
            normalized = mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        default:
            normalized = "none"
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            let endpoint = self.localBaseURL.appendingPathComponent("__slidepad__/api/blank")
            var req = URLRequest(url: endpoint)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: ["mode": normalized])
            do {
                let (data, resp) = try await self.directSession.data(for: req)
                if let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                    if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        self.applyBlankState(from: obj)
                    } else if normalized != "toggle" {
                        self.blankMode = normalized
                    }
                } else {
                    let errMsg = Self.parseErrorMessage(data: data, response: resp)
                    self.appendLog("切换大屏黑/白屏失败：\(errMsg)")
                }
            } catch {
                self.appendLog("切换大屏黑/白屏失败：\(error.localizedDescription)")
            }
        }
    }

    func toggleBlankMode(_ targetMode: String = "black") {
        let lower = targetMode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower == "toggle" {
            setBlankMode("toggle")
            return
        }
        let target = (lower == "white") ? "white" : "black"
        setBlankMode(blankMode == target ? "none" : target)
    }

    func controlTimer(action: String, seconds: Int? = nil, label: String? = nil) {
        guard isRunning else { return }
        let cleanAction = action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var payload: [String: Any] = ["action": cleanAction]
        if let seconds {
            payload["seconds"] = seconds
        }
        if let label {
            payload["label"] = label
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            let endpoint = self.localBaseURL.appendingPathComponent("__slidepad__/api/timer")
            var req = URLRequest(url: endpoint)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
            do {
                let (data, resp) = try await self.directSession.data(for: req)
                if let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                    if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        self.applyTimerState(from: obj)
                    }
                } else {
                    let errMsg = Self.parseErrorMessage(data: data, response: resp)
                    self.appendLog("倒计时控制失败：\(errMsg)")
                }
            } catch {
                self.appendLog("倒计时控制失败：\(error.localizedDescription)")
            }
        }
    }

    func effectiveTimerRemaining(at now: Date = Date()) -> Double {
        guard timerActive else { return 0 }
        if timerRunning && timerEndsAt > 0 {
            return max(0, timerEndsAt - now.timeIntervalSince1970)
        }
        return max(0, timerRemainingSec)
    }

    func formattedTimerText(at now: Date = Date()) -> String {
        let secs = max(0, Int(ceil(effectiveTimerRemaining(at: now))))
        return String(format: "%02d:%02d", secs / 60, secs % 60)
    }

    private func applyBlankState(_ state: MacBlankState) {
        switch state.mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "black":
            blankMode = "black"
        case "white":
            blankMode = "white"
        default:
            blankMode = "none"
        }
    }

    private func applyBlankState(from payload: [String: Any]) {
        let rawMode = (payload["blank"] as? [String: Any])?["mode"] as? String
            ?? payload["mode"] as? String
            ?? "none"
        applyBlankState(MacBlankState(mode: rawMode))
    }

    private func applyTimerState(_ state: MacTimerState) {
        let active = state.active
        timerActive = active
        timerRunning = active && state.running
        timerEndsAt = active ? state.endsAt : 0
        timerRemainingSec = active ? max(0, state.remainingSec) : 0
        timerTotalSec = active ? max(0, state.totalSec) : 0
        timerLabel = active ? state.label : ""
    }

    private func applyTimerState(from payload: [String: Any]) {
        let timerDict = (payload["timer"] as? [String: Any]) ?? payload
        let state = MacTimerState(
            active: (timerDict["active"] as? Bool) ?? false,
            running: (timerDict["running"] as? Bool) ?? false,
            endsAt: Self.parseDouble(timerDict["endsAt"]) ?? 0,
            remainingSec: Self.parseDouble(timerDict["remainingSec"]) ?? 0,
            totalSec: Self.parseDouble(timerDict["totalSec"]) ?? 0,
            label: (timerDict["label"] as? String) ?? ""
        )
        applyTimerState(state)
    }

    private nonisolated static func parseDouble(_ value: Any?) -> Double? {
        if let num = value as? NSNumber {
            return num.doubleValue
        }
        if let str = value as? String {
            return Double(str)
        }
        return nil
    }

    @discardableResult
    func refreshInfo(
        expectedPid: Int? = nil,
        requireAnnouncedPortIfPidMissing: Bool = false
    ) async -> Bool {
        let requestGen = self.startGeneration
        let queryPort = self.port
        let infoURL = URL(string: "http://127.0.0.1:\(queryPort)/__slidepad__/api/info")!
        do {
            var req = URLRequest(url: infoURL)
            req.cachePolicy = .reloadIgnoringLocalCacheData
            let (data, resp) = try await directSession.data(for: req)
            guard self.startGeneration == requestGen else { return false }
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return false }
            let info = try JSONDecoder().decode(MacServerInfo.self, from: data)

            // Orphan Python port protection: verify the responder matches our own child server PID
            // before accepting readiness or forwarding P2P traffic to it.
            let targetPid = expectedPid ?? self.process.map { Int($0.processIdentifier) }
            if let serverPid = info.serverPid, let targetPid, serverPid != targetPid {
                if !self.loggedForeignPidForGeneration {
                    self.loggedForeignPidForGeneration = true
                    self.appendLog("检测到端口 \(queryPort) 被其他进程 (PID \(serverPid)) 占用，等待子进程 (PID \(targetPid)) 分配可用端口…")
                }
                return false
            }
            if info.serverPid == nil && requireAnnouncedPortIfPidMissing && self.announcedPort == nil {
                return false
            }
            if let announced = self.announcedPort, info.port != announced {
                return false
            }

            // Capture non-privileged internal P2P relay port BEFORE updating `port` or starting `p2pTunnel`
            // so external peers are never temporarily forwarded to the privileged primary port.
            if let relayPort = info.p2pRelayPort, (1...65535).contains(relayPort) {
                if self.p2pRelayPort != relayPort {
                    self.p2pRelayPort = relayPort
                    self.appendLog("点对点直连已绑定非特权中继端口：127.0.0.1:\(relayPort)")
                }
            }

            self.serverInfo = info
            self.port = info.port
            self.clients = info.clients
            self.activeDeck = info.currentDeck
            self.activeCardsCount = max(0, info.cardsCount ?? 0)
            if let blank = info.blank {
                self.applyBlankState(blank)
            }
            if let timer = info.timer {
                self.applyTimerState(timer)
            }
            if !info.slidesDir.isEmpty && self.slidesDirectory != info.slidesDir {
                self.slidesDirectory = info.slidesDir
                UserDefaults.standard.set(info.slidesDir, forKey: defaultsDirKey)
                self.recentDirectories.removeAll { $0 == info.slidesDir }
                self.recentDirectories.insert(info.slidesDir, at: 0)
                if self.recentDirectories.count > 6 {
                    self.recentDirectories = Array(self.recentDirectories.prefix(6))
                }
                UserDefaults.standard.set(self.recentDirectories, forKey: defaultsRecentKey)
            }
            if self.selectedIP.isEmpty || !info.lanIps.contains(where: { $0.ip == self.selectedIP }) {
                self.selectedIP = info.lanIps.first?.ip ?? "127.0.0.1"
            }
            self.isRunning = true
            self.startP2PTunnelIfRunning()
            self.statusMessage = "运行中 · 点对点直连 & Bonjour 广播中"
            return true
        } catch {
            return false
        }
    }

    private func waitUntilReady(generation: UInt64, expectedProc: Process) {
        pollTask?.cancel()
        let expectedPid = Int(expectedProc.processIdentifier)
        pollTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for attempt in 0..<40 {
                if Task.isCancelled || self.startGeneration != generation { return }
                if self.process !== expectedProc || !expectedProc.isRunning { return }
                let ok = await self.refreshInfo(
                    expectedPid: expectedPid,
                    requireAnnouncedPortIfPidMissing: attempt < 8
                )
                if ok && self.startGeneration == generation {
                    self.connectPresenceWS()
                    // Reload any already-open Stage window if server restarted on a new port or directory
                    StageWindowController.shared.reloadIfOpen(url: self.stageURL)
                    return
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            if !self.isRunning && self.startGeneration == generation {
                self.statusMessage = "服务未能就绪，请检查日志"
            }
        }
    }

    private func connectPresenceWS() {
        wsReconnectTask?.cancel()
        wsReconnectTask = nil
        wsTask?.cancel(with: .goingAway, reason: nil)
        wsTask = nil

        guard isRunning,
              let url = URL(string: "ws://127.0.0.1:\(port)/__slidepad__/ws?role=launcher&deck=*") else {
            return
        }
        var wsReq = URLRequest(url: url)
        wsReq.timeoutInterval = 60
        let task = directSession.webSocketTask(with: wsReq)
        wsTask = task
        task.resume()
        listenWS(task: task)
    }

    private func scheduleWSReconnect() {
        guard isRunning else { return }
        wsReconnectTask?.cancel()
        wsReconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self, !Task.isCancelled, self.isRunning else { return }
            self.connectPresenceWS()
            _ = await self.refreshInfo()
        }
    }

    private func listenWS(task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            Task { @MainActor in
                guard let self, self.wsTask === task else { return }
                switch result {
                case .success(let message):
                    let rawData: Data?
                    switch message {
                    case .string(let text):
                        rawData = text.data(using: .utf8)
                    case .data(let data):
                        rawData = data
                    @unknown default:
                        rawData = nil
                    }

                    if let data = rawData,
                       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let type = obj["type"] as? String {
                        self.handleWSMessage(type: type, payload: obj)
                    }
                    self.listenWS(task: task)

                case .failure:
                    self.wsTask = nil
                    self.scheduleWSReconnect()
                }
            }
        }
    }

    private func handleWSMessage(type: String, payload: [String: Any]) {
        if type == "presence" {
            if let c = payload["clients"] as? [String: Int] {
                self.clients = MacClientCounts(
                    stage: c["stage"] ?? 0,
                    pad: c["pad"] ?? 0,
                    launcher: c["launcher"] ?? 0
                )
            }
            if let cur = payload["currentDeck"] as? String {
                let changed = cur != self.activeDeck
                self.activeDeck = cur
                if changed && payload["cardsCount"] == nil {
                    scheduleCardsInfoRefresh()
                }
            }
            if let count = payload["cardsCount"] as? Int {
                self.activeCardsCount = max(0, count)
            }
            if payload["blank"] != nil {
                applyBlankState(from: payload)
            }
            if payload["timer"] != nil {
                applyTimerState(from: payload)
            }
        } else if type == "navigate_deck", let deck = payload["deck"] as? String {
            self.activeDeck = deck
            scheduleCardsInfoRefresh()
            if self.autoOpenStageOnRemoteDeck && !StageWindowController.shared.isWindowVisible {
                StageWindowController.shared.openStage(url: self.stageURL)
            } else if StageWindowController.shared.isWindowVisible && self.clients.stage == 0 {
                // Stage stays WS-connected for both HTML decks and `/__slidepad__/pdf-stage`,
                // so only force a reload if the open Stage window currently has no active WS client.
                StageWindowController.shared.reloadIfOpen(url: self.stageURL)
            }
        } else if type == "library_updated" {
            Task { [weak self] in
                await self?.refreshInfo()
            }
        } else if type == "card_upsert" || type == "card_remove" || type == "card_clear" {
            scheduleCardsInfoRefresh()
        } else if type == "clear_deck" {
            self.activeCardsCount = 0
        } else if type == "blank_state" {
            applyBlankState(from: payload)
        } else if type == "timer_state" {
            applyTimerState(from: payload)
        } else if type == "sync_full" {
            if let cardsBySlide = payload["cards"] as? [String: Any] {
                var total = 0
                for value in cardsBySlide.values {
                    if let arr = value as? [Any] {
                        total += arr.count
                    }
                }
                self.activeCardsCount = total
            }
            if payload["blank"] != nil {
                applyBlankState(from: payload)
            }
            if payload["timer"] != nil {
                applyTimerState(from: payload)
            }
        }
    }

    private func locateServerScript() -> URL? {
        if let res = Bundle.main.resourceURL?.appendingPathComponent("slidepad/server.py"),
           FileManager.default.fileExists(atPath: res.path) {
            return res
        }
        // Development workspace fallback relative to this source file
        let sourceURL = URL(fileURLWithPath: #filePath)
        let workspaceRoot = sourceURL
            .deletingLastPathComponent() // SlidePadMac/SlidePadMac
            .deletingLastPathComponent() // SlidePadMac
            .deletingLastPathComponent() // workspace root
        let devFallback = workspaceRoot.appendingPathComponent("slidepad/server.py")
        if FileManager.default.fileExists(atPath: devFallback.path) {
            return devFallback
        }
        return nil
    }

    private nonisolated static func locatePythonWithAiohttp() -> String? {
        let candidates = [
            "/Library/Frameworks/Python.framework/Versions/3.12/bin/python3",
            "/Library/Frameworks/Python.framework/Versions/3.11/bin/python3",
            "/Library/Frameworks/Python.framework/Versions/3.13/bin/python3",
            "/opt/homebrew/bin/python3",
            "/usr/local/bin/python3",
            "/usr/bin/python3",
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            let check = Process()
            check.executableURL = URL(fileURLWithPath: path)
            check.arguments = ["-c", "import aiohttp"]
            check.standardOutput = Pipe()
            check.standardError = Pipe()
            if (try? check.run()) != nil {
                check.waitUntilExit()
                if check.terminationStatus == 0 { return path }
            }
        }
        return nil
    }

    private func appendLog(_ line: String) {
        logs.append(line)
        if logs.count > 80 { logs.removeFirst(logs.count - 80) }
    }
}
