import Foundation
import Network

/// Lightweight embedded localhost (`127.0.0.1`) HTTP/1.1 static file server using Apple's
/// Network.framework (`NWListener`). Binds strictly to IPv4 loopback so local `*_ANSWERS.pdf`
/// files are NEVER exposed on classroom Wi-Fi, streams files in 128KB chunks, and supports
/// HTTP Range scrubbing for MP4 videos without blocking `@MainActor`.
final class LocalHTTPServer: @unchecked Sendable {
    private var listener: NWListener?
    private var isListenerReady = false
    private let queue = DispatchQueue(label: "slidepad.local.http", qos: .userInitiated)
    private var rootURL: URL?
    private var securityScoped = false
    private(set) var port: UInt16 = 0

    private static let chunkSize = 131_072 // 128 KB streaming chunks

    var baseURL: URL? {
        guard port > 0 else { return nil }
        return URL(string: "http://127.0.0.1:\(port)")
    }

    func start(serving folderURL: URL) async throws -> URL {
        stop()
        let scoped = folderURL.startAccessingSecurityScopedResource()
        securityScoped = scoped
        rootURL = folderURL
        do {
            return try await startListener()
        } catch {
            stop()
            throw error
        }
    }

    /// Restarts the loopback HTTP listener if iPadOS suspended or cancelled it while `rootURL` is active.
    func ensureRunning() async -> URL? {
        guard rootURL != nil else { return nil }
        let existingURL: URL? = await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self,
                      let listener = self.listener,
                      case .ready = listener.state,
                      self.isListenerReady,
                      self.port > 0,
                      let url = URL(string: "http://127.0.0.1:\(self.port)") else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: url)
            }
        }
        if let existingURL {
            return existingURL
        }
        return try? await startListener()
    }

    private func startListener() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [weak self] in
                guard let self, self.rootURL != nil else {
                    continuation.resume(throwing: NSError(
                        domain: "LocalHTTPServer",
                        code: -4,
                        userInfo: [NSLocalizedDescriptionKey: "未设置本地目录"]
                    ))
                    return
                }

                self.cancelListenerOnQueue()

                let params = NWParameters.tcp
                params.allowLocalEndpointReuse = true
                params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)

                let newListener: NWListener
                do {
                    newListener = try NWListener(using: params)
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
                    guard let self, let current = newListener, self.listener === current else { return }
                    switch state {
                    case .ready:
                        let boundPort = current.port?.rawValue ?? 0
                        self.port = boundPort
                        if boundPort > 0, let url = URL(string: "http://127.0.0.1:\(boundPort)") {
                            self.isListenerReady = true
                            finish(.success(url))
                        } else {
                            self.cancelListenerOnQueue()
                            finish(.failure(NSError(domain: "LocalHTTPServer", code: -1, userInfo: [NSLocalizedDescriptionKey: "本地回环端口分配失败"])))
                        }
                    case .failed(let err):
                        self.cancelListenerOnQueue()
                        finish(.failure(err))
                    case .cancelled:
                        self.cancelListenerOnQueue()
                        finish(.failure(NSError(domain: "LocalHTTPServer", code: -2, userInfo: [NSLocalizedDescriptionKey: "本地服务已取消"])))
                    default:
                        break
                    }
                }

                newListener.newConnectionHandler = { [weak self] conn in
                    self?.handleConnection(conn)
                }
                newListener.start(queue: self.queue)

                self.queue.asyncAfter(deadline: .now() + 3.0) { [weak self, weak newListener] in
                    guard !resumed else { return }
                    if let self, let current = newListener, self.listener === current {
                        self.cancelListenerOnQueue()
                    }
                    finish(.failure(NSError(domain: "LocalHTTPServer", code: -3, userInfo: [NSLocalizedDescriptionKey: "本地回环服务启动超时"])))
                }
            }
        }
    }

    private func cancelListenerOnQueue() {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        isListenerReady = false
        port = 0
    }

    func stop() {
        let oldListener = listener
        listener = nil
        isListenerReady = false
        port = 0
        oldListener?.stateUpdateHandler = nil
        oldListener?.newConnectionHandler = nil
        oldListener?.cancel()
        if securityScoped, let url = rootURL {
            url.stopAccessingSecurityScopedResource()
        }
        securityScoped = false
        rootURL = nil
    }

    deinit {
        stop()
    }

    private func handleConnection(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
            guard let self, let data, let reqStr = String(data: data, encoding: .utf8) else {
                conn.cancel()
                return
            }
            self.respond(to: reqStr, on: conn)
        }
    }

    private func respond(to request: String, on conn: NWConnection) {
        let lines = request.components(separatedBy: "\r\n")
        guard let firstLine = lines.first else {
            sendSimple(conn, status: "400 Bad Request", body: Data())
            return
        }
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else {
            sendSimple(conn, status: "400 Bad Request", body: Data())
            return
        }
        let method = String(parts[0]).uppercased()
        let isHead = (method == "HEAD")

        let rawPath = String(parts[1]).split(separator: "?").first.map(String.init) ?? "/"
        var decodedPath = rawPath.removingPercentEncoding ?? rawPath
        if decodedPath.hasPrefix("/slides/") {
            decodedPath = String(decodedPath.dropFirst("/slides/".count))
        } else {
            decodedPath = decodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }

        guard let root = rootURL else {
            sendSimple(conn, status: "404 Not Found", body: Data())
            return
        }

        let rootStdPath = root.standardizedFileURL.path
        let rootPrefix = rootStdPath.hasSuffix("/") ? rootStdPath : rootStdPath + "/"
        let target = root.appendingPathComponent(decodedPath).standardizedFileURL
        let targetPath = target.path

        var isDir: ObjCBool = false
        guard targetPath.hasPrefix(rootPrefix),
              FileManager.default.fileExists(atPath: targetPath, isDirectory: &isDir),
              !isDir.boolValue,
              let attrs = try? FileManager.default.attributesOfItem(atPath: targetPath),
              let fileSize = attrs[.size] as? Int64 else {
            sendSimple(conn, status: "404 Not Found", body: Data("Not Found".utf8))
            return
        }

        let mime = mimeType(for: target.pathExtension.lowercased())

        var rangeHeader: String?
        for line in lines.dropFirst() {
            if line.lowercased().hasPrefix("range:") {
                rangeHeader = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                break
            }
        }

        guard let handle = try? FileHandle(forReadingFrom: target) else {
            sendSimple(conn, status: "500 Internal Server Error", body: Data())
            return
        }

        if let range = rangeHeader, range.hasPrefix("bytes="), fileSize > 0 {
            let firstRange = range.dropFirst(6).split(separator: ",").first ?? ""
            let spec = firstRange.split(separator: "-", omittingEmptySubsequences: false)
            let startToken = spec.first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            let endToken = spec.count > 1 ? spec[1].trimmingCharacters(in: .whitespaces) : ""

            let start: Int64
            let end: Int64
            if startToken.isEmpty {
                // Suffix byte range: `Range: bytes=-N`
                guard let suffixLength = Int64(endToken), suffixLength > 0 else {
                    try? handle.close()
                    sendSimple(conn, status: "416 Range Not Satisfiable", body: Data())
                    return
                }
                start = max(0, fileSize - suffixLength)
                end = fileSize - 1
            } else {
                guard let parsedStart = Int64(startToken), parsedStart >= 0, parsedStart < fileSize else {
                    try? handle.close()
                    sendSimple(conn, status: "416 Range Not Satisfiable", body: Data())
                    return
                }
                start = parsedStart
                let endReq = !endToken.isEmpty
                    ? (Int64(endToken) ?? (fileSize - 1))
                    : min(start + 2 * 1024 * 1024 - 1, fileSize - 1)
                end = min(max(start, endReq), fileSize - 1)
            }
            let length = max(0, end - start + 1)

            let header =
                "HTTP/1.1 206 Partial Content\r\n" +
                "Content-Type: \(mime)\r\n" +
                "Accept-Ranges: bytes\r\n" +
                "Content-Range: bytes \(start)-\(end)/\(fileSize)\r\n" +
                "Content-Length: \(length)\r\n" +
                "Cache-Control: no-store\r\n" +
                "Connection: close\r\n\r\n"

            if isHead {
                try? handle.close()
                conn.send(content: Data(header.utf8), isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
                return
            }

            try? handle.seek(toOffset: UInt64(start))
            conn.send(content: Data(header.utf8), isComplete: false, completion: .contentProcessed { [weak self] err in
                if err != nil {
                    try? handle.close()
                    conn.cancel()
                    return
                }
                self?.streamChunks(handle: handle, remaining: length, on: conn)
            })
        } else {
            let header =
                "HTTP/1.1 200 OK\r\n" +
                "Content-Type: \(mime)\r\n" +
                "Accept-Ranges: bytes\r\n" +
                "Content-Length: \(fileSize)\r\n" +
                "Cache-Control: no-store\r\n" +
                "Connection: close\r\n\r\n"

            if isHead || fileSize == 0 {
                try? handle.close()
                conn.send(content: Data(header.utf8), isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
                return
            }

            conn.send(content: Data(header.utf8), isComplete: false, completion: .contentProcessed { [weak self] err in
                if err != nil {
                    try? handle.close()
                    conn.cancel()
                    return
                }
                self?.streamChunks(handle: handle, remaining: fileSize, on: conn)
            })
        }
    }

    private func streamChunks(handle: FileHandle, remaining: Int64, on conn: NWConnection) {
        guard remaining > 0 else {
            try? handle.close()
            conn.send(content: nil, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
            return
        }
        let toRead = Int(min(Int64(Self.chunkSize), remaining))
        let chunk: Data
        do {
            chunk = try handle.read(upToCount: toRead) ?? Data()
        } catch {
            try? handle.close()
            conn.cancel()
            return
        }
        if chunk.isEmpty {
            try? handle.close()
            conn.send(content: nil, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
            return
        }
        let nextRemaining = remaining - Int64(chunk.count)
        let isLast = nextRemaining <= 0
        conn.send(content: chunk, isComplete: isLast, completion: .contentProcessed { [weak self] err in
            if err != nil || isLast {
                try? handle.close()
                conn.cancel()
                return
            }
            self?.streamChunks(handle: handle, remaining: nextRemaining, on: conn)
        })
    }

    private func sendSimple(_ conn: NWConnection, status: String, body: Data) {
        let header =
            "HTTP/1.1 \(status)\r\n" +
            "Content-Length: \(body.count)\r\n" +
            "Connection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(body)
        conn.send(content: payload, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
    }

    private func mimeType(for ext: String) -> String {
        switch ext {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js", "mjs": return "application/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "mp4": return "video/mp4"
        case "webm": return "video/webm"
        case "mp3": return "audio/mpeg"
        case "wav": return "audio/wav"
        case "pdf": return "application/pdf"
        case "wasm": return "application/wasm"
        default: return "application/octet-stream"
        }
    }
}
