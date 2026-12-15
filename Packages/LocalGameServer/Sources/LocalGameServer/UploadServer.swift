import Darwin
import Diagnostics
import Foundation
import GameCore
import Network
import Synchronization

/// Opt-in LAN upload for multi-GB folders: the phone serves one page on the local network, the browser posts
/// each file raw with its relative path, and bodies stream straight to staging over HTTP/1.1 keep-alive via
/// off-actor POSIX writes. A 12-char random token + rate limiter + Origin check guard the URL; the listener
/// lives only while the user has explicitly started it.
public actor UploadServer {
    public enum Event: Sendable, Equatable {
        /// A browser opened the upload page.
        case browserConnected
        /// The size of the whole upload, as the browser states it before the first file. Display only.
        case expecting(bytes: Int64)
        case fileReceived(relativePath: String, bytes: Int64)
        case sessionCompleted(directory: URL, files: Int, bytes: Int64)
        case failed(String)
    }

    public static let chunk = 1 << 20
    public static let maxFileBytes: Int64 = 64 << 30
    public static let maxPathLength = 512
    public static let maxConnections = 8
    public static let idleTimeout: Duration = .seconds(60)
    public static let headTimeout: Duration = .seconds(10)
    public static let transferTimeout: Duration = .seconds(900)
    private static let maxBadTokenGuesses = 5
    private static let lockoutDuration: Duration = .seconds(30)

    public nonisolated let stagingRoot: URL
    public nonisolated let token: String
    public private(set) var port: UInt16 = 0
    public nonisolated let events: AsyncStream<Event>
    private let continuation: AsyncStream<Event>.Continuation
    private var listener: NWListener?
    private var busy = false
    private var sessionDirectory: URL
    private var files = 0
    private var bytes: Int64 = 0
    private var badTokenGuesses = 0
    private var lockedUntil: ContinuousClock.Instant?
    private var connections: [ObjectIdentifier: NWConnection] = [:]

    public init(stagingRoot: URL) {
        self.stagingRoot = stagingRoot
        let alphabet = Array("abcdefghjkmnpqrstuvwxyz23456789")
        token = String((0 ..< 12).map { _ in alphabet.randomElement()! })
        sessionDirectory = stagingRoot.appending(path: "wifi-\(UUID().uuidString)", directoryHint: .isDirectory)
        (events, continuation) = AsyncStream.makeStream(of: Event.self, bufferingPolicy: .bufferingNewest(64))
    }

    /// Binds any interface on a random high port and advertises `_omniplay._tcp` over Bonjour.
    @discardableResult
    public func start() async throws -> UInt16 {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true
        let listener = try NWListener(using: params)
        listener.service = NWListener.Service(name: "OmniPlay", type: "_omniplay._tcp")
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            Task { await self.accept(connection) }
        }
        self.listener = listener
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let resumed = Mutex(false)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if !resumed.withLock({ let r = $0; $0 = true; return r }) {
                        cont.resume()
                    }
                case let .failed(error):
                    if !resumed.withLock({ let r = $0; $0 = true; return r }) {
                        cont.resume(throwing: error)
                    }
                case .cancelled:
                    if !resumed.withLock({ let r = $0; $0 = true; return r }) {
                        cont.resume(throwing: CancellationError())
                    }
                default: break
                }
            }
            listener.start(queue: .global(qos: .userInitiated))
        }
        port = listener.port?.rawValue ?? 0
        OPLog.log(.importer, .info, "wifi upload listening on port \(port)")
        return port
    }

    public func stop() {
        listener?.cancel()
        listener = nil
        for c in connections.values {
            c.cancel()
        }
        connections.removeAll()
        try? FileManager.default.removeItem(at: sessionDirectory)
        continuation.finish()
        OPLog.log(.importer, .info, "wifi upload stopped")
    }

    // MARK: Connections

    private func accept(_ nw: NWConnection) {
        guard listener != nil, connections.count < Self.maxConnections else {
            nw.cancel()
            return
        }
        connections[ObjectIdentifier(nw)] = nw
        Task { [weak self] in
            await self?.serve(nw)
            await self?.forget(nw)
        }
    }

    private func forget(_ nw: NWConnection) { connections[ObjectIdentifier(nw)] = nil }

    private func checkToken(_ supplied: String?) -> Int? {
        if let lockedUntil, ContinuousClock.now < lockedUntil {
            return 429
        }
        if supplied == token {
            badTokenGuesses = 0
            lockedUntil = nil
            return nil
        }
        badTokenGuesses += 1
        if badTokenGuesses >= Self.maxBadTokenGuesses {
            badTokenGuesses = 0
            lockedUntil = ContinuousClock.now + Self.lockoutDuration
            OPLog.log(.importer, .error, "wifi upload locked out for 30 s after repeated bad tokens")
            return 429
        }
        return 404
    }

    private static func originMatchesHost(_ request: HTTPRequest) -> Bool {
        guard let origin = request.headers["origin"] else { return true }
        guard let host = request.headers["host"]?.lowercased(),
              let originURL = URL(string: origin),
              let originHost = originURL.host?.lowercased() else { return false }
        let originAuthority = originURL.port.map { "\(originHost):\($0)" } ?? originHost
        return originAuthority == host
    }

    private func serve(_ nw: NWConnection) async {
        nw.start(queue: .global(qos: .userInitiated))
        defer { nw.cancel() }
        var buffer = Data()
        do {
            while !Task.isCancelled {
                var request: HTTPRequest
                let consumed: Int
                var headDeadline: ContinuousClock.Instant?
                while true {
                    do {
                        (request, consumed) = try HTTPRequestParser.parse(buffer, maxBody: Self.maxFileBytes)
                        break
                    } catch HTTPParseError.incomplete {
                        let timeout: Duration
                        if let headDeadline {
                            let left = headDeadline - .now
                            guard left > .zero else { return }
                            timeout = left
                        } else {
                            timeout = Self.idleTimeout
                        }
                        guard let more = try await Self.receive(nw, timeout: timeout) else { return }
                        if headDeadline == nil {
                            headDeadline = ContinuousClock.now + Self.headTimeout
                        }
                        buffer.append(more)
                        if buffer.count > 16 << 10 {
                            try await Self.write(nw, 431, "text/plain", Data("request header too large".utf8), keepAlive: false)
                            return
                        }
                    } catch HTTPParseError.headersTooLarge {
                        try await Self.write(nw, 431, "text/plain", Data("request header too large".utf8), keepAlive: false)
                        return
                    } catch HTTPParseError.bodyTooLarge {
                        try await Self.write(nw, 413, "text/plain", Data("file too large".utf8), keepAlive: false)
                        return
                    } catch {
                        try await Self.write(nw, 400, "text/plain", Data("bad request".utf8), keepAlive: false)
                        return
                    }
                }
                buffer.removeFirst(consumed)

                guard Self.originMatchesHost(request) else {
                    try await Self.write(nw, 403, "text/plain", Data("forbidden origin".utf8), keepAlive: false)
                    return
                }

                let parts = request.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
                if let failureStatus = checkToken(parts.first) {
                    let msg = failureStatus == 429 ? "too many attempts" : "not found"
                    try await Self.write(nw, failureStatus, "text/plain", Data(msg.utf8), keepAlive: false)
                    return
                }

                let keepAlive = request.keepAlive
                switch (request.method, parts.dropFirst().first ?? "") {
                case ("GET", ""):
                    continuation.yield(.browserConnected)
                    try await Self.write(nw, 200, "text/html; charset=utf-8", Data(Self.page(token: token).utf8), keepAlive: keepAlive)
                case ("POST", "file"):
                    let length = Int64(request.headers["content-length"] ?? "") ?? 0
                    let canContinue = try await receiveFile(request: request, contentLength: length, buffer: &buffer, nw: nw, keepAlive: keepAlive)
                    if !canContinue { return }
                case ("POST", "done"):
                    guard !busy else {
                        try await Self.write(nw, 409, "text/plain", Data("an upload is still in progress".utf8), keepAlive: keepAlive)
                        if !keepAlive { return }
                        continue
                    }
                    let (dir, n, total) = (sessionDirectory, files, bytes)
                    guard n > 0 else {
                        try await Self.write(nw, 400, "text/plain", Data("nothing uploaded".utf8), keepAlive: keepAlive)
                        if !keepAlive { return }
                        continue
                    }
                    sessionDirectory = stagingRoot.appending(path: "wifi-\(UUID().uuidString)", directoryHint: .isDirectory)
                    files = 0
                    bytes = 0
                    continuation.yield(.sessionCompleted(directory: dir, files: n, bytes: total))
                    try await Self.write(nw, 200, "text/plain", Data("ok".utf8), keepAlive: keepAlive)
                default:
                    try await Self.write(nw, 404, "text/plain", Data("not found".utf8), keepAlive: false)
                    return
                }
                if !keepAlive { return }
            }
        } catch {
            OPLog.log(.importer, .debug, "wifi connection closed: \(error)")
        }
    }

    private func receiveFile(
        request: HTTPRequest,
        contentLength: Int64,
        buffer: inout Data,
        nw: NWConnection,
        keepAlive: Bool
    ) async throws -> Bool {
        guard !busy else {
            try await Self.write(nw, 409, "text/plain", Data("one upload at a time".utf8), keepAlive: false)
            return false
        }
        guard let rel = request.query["path"], let safe = Self.safeRelativePath(rel) else {
            try await Self.write(nw, 400, "text/plain", Data("bad path".utf8), keepAlive: false)
            return false
        }
        guard contentLength >= 0, contentLength <= Self.maxFileBytes else {
            try await Self.write(nw, 413, "text/plain", Data("file too large".utf8), keepAlive: false)
            return false
        }
        if case let .insufficient(required, available, _) = StorageBudget.check(.forCopy(bytes: contentLength), at: stagingRoot) {
            continuation.yield(.failed("\(safe): not enough free space (\(available >> 20) MB free, \(required >> 20) MB needed)"))
            try await Self.write(nw, 413, "text/plain", Data("not enough free space on the phone".utf8), keepAlive: false)
            return false
        }
        busy = true
        defer { busy = false }
        if files == 0, let total = request.query["total"].flatMap(Int64.init), total > 0 {
            continuation.yield(.expecting(bytes: total))
        }

        let target = sessionDirectory.appending(path: safe)
        let targetPath = target.path(percentEncoded: false)
        let fd: Int32
        do {
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            let opened = Darwin.open(targetPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
            guard opened >= 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EEXIST)
            }
            fd = opened
        } catch {
            try await Self.write(nw, 409, "text/plain", Data("file already exists or cannot be created".utf8), keepAlive: false)
            return false
        }

        var written: Int64 = 0
        let deadline = ContinuousClock.now + Self.transferTimeout
        do {
            if !buffer.isEmpty, contentLength > 0 {
                let take = Int(min(Int64(buffer.count), contentLength))
                let slice = Data(buffer.prefix(take))
                buffer.removeFirst(take)
                try await Self.writeAll(fd: fd, data: slice)
                written += Int64(take)
            }
            while written < contentLength {
                let remainingTime = deadline - .now
                guard remainingTime > .zero else { throw CancellationError() }
                guard let more = try await Self.receive(nw, timeout: min(Self.idleTimeout, remainingTime)) else { break }
                let take = Int(min(Int64(more.count), contentLength - written))
                let slice = take == more.count ? more : Data(more.prefix(take))
                if take < more.count {
                    buffer.append(more.dropFirst(take))
                }
                try await Self.writeAll(fd: fd, data: slice)
                written += Int64(take)
            }
            Darwin.close(fd)
        } catch {
            Darwin.close(fd)
            try? FileManager.default.removeItem(at: target)
            continuation.yield(.failed("\(safe): connection dropped"))
            throw error
        }
        guard written == contentLength else {
            try? FileManager.default.removeItem(at: target)
            continuation.yield(.failed("\(safe): incomplete (\(written) of \(contentLength) bytes)"))
            try await Self.write(nw, 400, "text/plain", Data("incomplete".utf8), keepAlive: false)
            return false
        }
        files += 1
        bytes += written
        continuation.yield(.fileReceived(relativePath: safe, bytes: written))
        try await Self.write(nw, 200, "text/plain", Data("ok".utf8), keepAlive: keepAlive)
        return keepAlive
    }

    // MARK: Helpers

    private static let writeQueue = DispatchQueue(label: "com.omniplay.upload.write", qos: .userInitiated)

    private static func writeAll(fd: Int32, data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            writeQueue.async {
                do {
                    try data.withUnsafeBytes { raw in
                        guard let base = raw.baseAddress else { return }
                        var offset = 0
                        while offset < raw.count {
                            let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                            if n < 0 {
                                if errno == EINTR { continue }
                                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                            }
                            offset += n
                        }
                    }
                    cont.resume()
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    public static func safeRelativePath(_ raw: String) -> String? {
        let decoded = raw.removingPercentEncoding ?? raw
        guard !decoded.isEmpty, decoded.count <= maxPathLength, !decoded.hasPrefix("/"), !decoded.contains("\\"),
              decoded.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }) else { return nil }
        let parts = decoded.split(separator: "/", omittingEmptySubsequences: true)
        guard !parts.isEmpty, !parts.contains(".."), !parts.contains(".") else { return nil }
        return parts.joined(separator: "/")
    }

    private static func receive(_ nw: NWConnection, timeout: Duration = idleTimeout) async throws -> Data? {
        try await nw.receiveChunk(max: chunk, timeout: timeout)
    }

    private static func write(_ nw: NWConnection, _ status: Int, _ type: String, _ body: Data, keepAlive: Bool) async throws {
        var head = "HTTP/1.1 \(status) \(HTTPResponse.reason(status))\r\nContent-Type: \(type)\r\n"
        head += "Content-Length: \(body.count)\r\nConnection: \(keepAlive ? "keep-alive" : "close")\r\n"
        head += "Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\n\r\n"
        try await nw.sendAll(Data(head.utf8) + body)
    }

    /// Accessible uploader page matching Midnight Obsidian tokens (`lang="en"`, explicit labels, progressbar ARIA, live region).
    static func page(token: String) -> String {
        """
        <!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
        <title>OmniPlay upload</title>
        <style>body{font:16px -apple-system,system-ui,sans-serif;background:#07080D;color:#F2F5FA;margin:0;padding:24px;max-width:640px}
        h1{font-weight:700;letter-spacing:-0.02em}button,input{font:inherit}
        label{display:block;margin:12px 0 4px;color:#A5B2C8;font-size:14px}
        button{background:#FFFFFF;color:#07080D;border:0;border-radius:999px;padding:12px 24px;font-weight:600;cursor:pointer;min-height:44px}
        button:focus-visible,input:focus-visible{outline:2px solid #38BDF8;outline-offset:2px}
        .bar{height:8px;background:#121726;border-radius:4px;overflow:hidden;margin:16px 0}
        .bar i{display:block;height:100%;background:#38BDF8;width:0}
        p{color:#A5B2C8}#log{font:12px ui-monospace,monospace;white-space:pre-wrap;color:#A5B2C8}</style></head>
        <body><h1>Send a game to OmniPlay</h1>
        <p>Pick a game folder or archive. Files stay on your local Wi-Fi and go straight to this iPhone.</p>
        <div><label for="dir">Game folder</label><input type="file" id="dir" webkitdirectory multiple></div>
        <div><label for="files">Archive or individual files</label><input type="file" id="files" multiple></div>
        <p><button id="go" type="button">Upload</button></p>
        <div class="bar" role="progressbar" aria-label="Upload progress" aria-valuemin="0" aria-valuemax="100" aria-valuenow="0" id="bar"><i id="fill"></i></div>
        <div id="log" role="status" aria-live="polite"></div>
        <script>
        const base = location.pathname.replace(/\\/$/, "");
        const logEl = document.getElementById("log");
        const barEl = document.getElementById("bar");
        const fillEl = document.getElementById("fill");
        const log = (t) => { logEl.textContent += t + "\\n"; };
        document.getElementById("go").onclick = async () => {
          const list = [...document.getElementById("dir").files, ...document.getElementById("files").files];
          if (!list.length) { log("Choose a folder or files first."); return; }
          const total = list.reduce((n, f) => n + f.size, 0); let done = 0;
          for (const f of list) {
            const rel = f.webkitRelativePath || f.name;
            const url = base + "/file?path=" + encodeURIComponent(rel) + "&total=" + total;
            const r = await fetch(url, { method: "POST", body: f, headers: { "Content-Type": "application/octet-stream" } });
            if (!r.ok) { log("Failed: " + rel + " (" + r.status + ")"); return; }
            done += f.size;
            const pct = total > 0 ? Math.round(100 * done / total) : 100;
            fillEl.style.width = pct + "%";
            barEl.setAttribute("aria-valuenow", String(pct));
            log(rel);
          }
          const d = await fetch(base + "/done", { method: "POST" });
          log(d.ok ? "Done. OmniPlay is importing the game now." : "Finish failed (" + d.status + ")");
        };
        </script></body></html>
        """
    }
}
