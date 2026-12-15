import Darwin
import Diagnostics
import Foundation
import Network
import Synchronization

/// Bounded loopback HTTP/1.1 server: GET/HEAD, POST for registered routes, keep-alive, TCP_NODELAY,
/// dedicated file I/O queue, small-asset LRU cache, Host validation, aggregate POST cap, and `DispatchSourceTimer`
/// read timeouts. Binds `127.0.0.1` literally, never a LAN address.
public actor HTTPServer {
    public static let maxConnections = 64
    public static let idleTimeout: Duration = .seconds(30)
    public static let headTimeout: Duration = .seconds(10)
    public static let chunk = 256 << 10
    /// Aggregate memory cap for all in-flight POST bodies across concurrent connections.
    public static let aggregatePostBodyCap = 64 << 20

    public let router: GameFileRouter
    public private(set) var port: UInt16 = 0
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: HTTPConnection] = [:]
    private let assetCache = SmallAssetCache()
    private let postBudget = PostMemoryBudget(limit: aggregatePostBodyCap)
    /// False once the listener failed or was cancelled (sockets are torn down while the app is suspended).
    public var isListening: Bool { listener != nil }

    public init(router: GameFileRouter) { self.router = router }

    /// Binds the requested port, or a random one in 20000…60000 when nil or taken. Returns the bound port.
    @discardableResult
    public func start(port requested: UInt16? = nil) async throws -> UInt16 {
        var attempts = 0
        var candidate = requested ?? UInt16.random(in: 20000 ... 60000)
        while true {
            do {
                try await bind(candidate)
                port = candidate
                OPLog.log(.web, .info, "loopback server listening on 127.0.0.1:\(candidate)")
                return candidate
            } catch {
                attempts += 1
                if attempts >= 10 || error is CancellationError {
                    throw error
                }
                if requested == candidate, attempts < 5 {
                    try await Task.sleep(for: .milliseconds(100))
                    continue
                }
                OPLog.log(.web, .default, "port \(candidate) unavailable (\(error)); choosing another")
                candidate = UInt16.random(in: 20000 ... 60000)
            }
        }
    }

    /// After the app returns to the foreground: always rebinds the remembered port.
    @discardableResult
    public func rebind() async throws -> UInt16 {
        listener?.stateUpdateHandler = nil
        listener?.cancel()
        listener = nil
        for c in connections.values {
            c.cancel()
        }
        connections.removeAll()
        let oldPort = port
        let restarted = try await start(port: oldPort == 0 ? nil : oldPort)
        if restarted != oldPort {
            OPLog.log(.web, .default, "loopback port changed on restart: \(oldPort) -> \(restarted)")
        }
        return restarted
    }

    private func listenerWentDown(_ listener: NWListener) {
        guard self.listener === listener else { return }
        self.listener = nil
        listener.cancel()
        OPLog.log(.web, .default, "loopback listener went down")
    }

    private func bind(_ port: UInt16) async throws {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        let listener = try NWListener(using: params)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            Task { await self.accept(connection) }
        }
        do {
            try await ready(listener)
        } catch {
            listener.cancel()
            if self.listener === listener {
                self.listener = nil
            }
            throw error
        }
    }

    private func ready(_ listener: NWListener) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let resumed = Mutex(false)
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                switch state {
                case .ready:
                    if !resumed.withLock({ let r = $0; $0 = true; return r }) {
                        cont.resume()
                    }
                case let .failed(error):
                    if !resumed.withLock({ let r = $0; $0 = true; return r }) {
                        cont.resume(throwing: error)
                    } else if let self, let listener {
                        Task { await self.listenerWentDown(listener) }
                    }
                case .cancelled:
                    if !resumed.withLock({ let r = $0; $0 = true; return r }) {
                        cont.resume(throwing: CancellationError())
                    } else if let self, let listener {
                        Task { await self.listenerWentDown(listener) }
                    }
                default: break
                }
            }
            listener.start(queue: .global(qos: .userInitiated))
        }
    }

    public func stop() {
        listener?.cancel()
        listener = nil
        for c in connections.values {
            c.cancel()
        }
        connections.removeAll()
        assetCache.clear()
        OPLog.log(.web, .info, "loopback server stopped")
    }

    private func accept(_ nw: NWConnection) {
        if connections.count >= Self.maxConnections {
            // Evict the oldest idle connection before refusing a fresh browser socket.
            if let oldestIdle = connections.values
                .filter({ $0.isIdle })
                .min(by: { $0.lastActivityNanos < $1.lastActivityNanos }) {
                oldestIdle.cancel()
                connections[ObjectIdentifier(oldestIdle)] = nil
            }
        }
        guard connections.count < Self.maxConnections else {
            let refused = HTTPConnection(nw, router: router, expectedHost: expectedHost, cache: assetCache, postBudget: postBudget) { _ in }
            refused.refuseBusy()
            return
        }
        let connection = HTTPConnection(
            nw,
            router: router,
            expectedHost: expectedHost,
            cache: assetCache,
            postBudget: postBudget
        ) { [weak self] id in
            Task { await self?.forget(id) }
        }
        connections[ObjectIdentifier(connection)] = connection
        connection.run()
    }

    private var expectedHost: String? {
        port == 0 ? nil : "127.0.0.1:\(port)"
    }

    private func forget(_ id: ObjectIdentifier) { connections[id] = nil }
}

/// Dedicated concurrent queue for POSIX file reads so blocking disk I/O never stalls Swift's cooperative pool.
private let fileIOQueue = DispatchQueue(label: "com.omniplay.http.fileio", qos: .userInitiated, attributes: .concurrent)

/// Bounded 16 MiB / 256-entry LRU cache for immutable small game assets (<= 256 KiB).
final class SmallAssetCache: Sendable {
    static let maxBytes = 16 << 20
    static let maxEntries = 256
    static let maxFileBytes = 256 << 10

    private struct State {
        var entries: [String: (data: Data, stamp: UInt64)] = [:]
        var totalBytes = 0
        var tick: UInt64 = 0
    }

    private let state = Mutex(State())

    func get(_ path: String) -> Data? {
        state.withLock { s in
            guard var entry = s.entries[path] else { return nil }
            s.tick &+= 1
            entry.stamp = s.tick
            s.entries[path] = entry
            return entry.data
        }
    }

    func put(_ path: String, data: Data) {
        guard data.count <= Self.maxFileBytes else { return }
        state.withLock { s in
            if let old = s.entries.removeValue(forKey: path) {
                s.totalBytes -= old.data.count
            }
            while s.totalBytes + data.count > Self.maxBytes || s.entries.count >= Self.maxEntries {
                guard let victim = s.entries.min(by: { $0.value.stamp < $1.value.stamp })?.key else { break }
                if let removed = s.entries.removeValue(forKey: victim) {
                    s.totalBytes -= removed.data.count
                }
            }
            s.tick &+= 1
            s.entries[path] = (data, s.tick)
            s.totalBytes += data.count
        }
    }

    func clear() {
        state.withLock { s in
            s.entries.removeAll()
            s.totalBytes = 0
        }
    }
}

/// Enforces an aggregate byte budget across all concurrently buffered POST bodies.
final class PostMemoryBudget: Sendable {
    private let limit: Int
    private let used = Mutex(0)

    init(limit: Int) { self.limit = limit }

    func reserve(_ bytes: Int) -> Bool {
        guard bytes >= 0 else { return false }
        return used.withLock { current in
            guard current + bytes <= limit else { return false }
            current += bytes
            return true
        }
    }

    func release(_ bytes: Int) {
        guard bytes > 0 else { return }
        used.withLock { current in
            current = max(0, current - bytes)
        }
    }
}

/// Cached per-second RFC 9110 HTTP `Date` string using `gmtime_r` (avoids Foundation formatter overhead per asset).
private enum HTTPDateClock {
    private struct Cache {
        var second: time_t = 0
        var formatted = ""
    }

    private static let cache = Mutex(Cache())
    private static let days = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
    private static let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

    static func now() -> String {
        var t = time(nil)
        return cache.withLock { c in
            if t == c.second, !c.formatted.isEmpty {
                return c.formatted
            }
            var tm = Darwin.tm()
            gmtime_r(&t, &tm)
            let wday = days[max(0, min(6, Int(tm.tm_wday)))]
            let mon = months[max(0, min(11, Int(tm.tm_mon)))]
            let formatted = String(
                format: "%@, %02d %@ %04d %02d:%02d:%02d GMT",
                wday,
                tm.tm_mday,
                mon,
                tm.tm_year + 1900,
                tm.tm_hour,
                tm.tm_min,
                tm.tm_sec
            )
            c.second = t
            c.formatted = formatted
            return formatted
        }
    }
}

/// One client connection: parse -> route -> write, repeated while keep-alive holds.
final class HTTPConnection: Sendable {
    private let nw: NWConnection
    private let router: GameFileRouter
    private let expectedHost: String?
    private let cache: SmallAssetCache
    private let postBudget: PostMemoryBudget
    private let onClose: @Sendable (ObjectIdentifier) -> Void
    private let task = Mutex<Task<Void, Never>?>(nil)
    private let activity = Mutex<(idle: Bool, nanos: UInt64)>((true, DispatchTime.now().uptimeNanoseconds))

    var isIdle: Bool { activity.withLock(\.idle) }
    var lastActivityNanos: UInt64 { activity.withLock(\.nanos) }

    init(
        _ nw: NWConnection,
        router: GameFileRouter,
        expectedHost: String?,
        cache: SmallAssetCache,
        postBudget: PostMemoryBudget,
        onClose: @escaping @Sendable (ObjectIdentifier) -> Void
    ) {
        self.nw = nw
        self.router = router
        self.expectedHost = expectedHost
        self.cache = cache
        self.postBudget = postBudget
        self.onClose = onClose
    }

    private func mark(idle: Bool) {
        let now = DispatchTime.now().uptimeNanoseconds
        activity.withLock { $0 = (idle, now) }
    }

    func run() {
        let t = Task { [self] in
            nw.start(queue: .global(qos: .userInitiated))
            defer { nw.cancel(); onClose(ObjectIdentifier(self)) }
            var buffer = Data()
            do {
                while !Task.isCancelled {
                    mark(idle: true)
                    var request: HTTPRequest
                    let consumed: Int
                    var headDeadline: ContinuousClock.Instant?
                    while true {
                        do {
                            (request, consumed) = try HTTPRequestParser.parse(buffer)
                            break
                        } catch HTTPParseError.incomplete {
                            let timeout: Duration
                            if let headDeadline {
                                let left = headDeadline - .now
                                guard left > .zero else { return }
                                timeout = left
                            } else {
                                timeout = HTTPServer.idleTimeout
                            }
                            guard let more = try await nw.receiveChunk(max: 64 << 10, timeout: timeout) else { return }
                            if headDeadline == nil {
                                mark(idle: false)
                                headDeadline = ContinuousClock.now + HTTPServer.headTimeout
                            }
                            buffer.append(more)
                            if buffer.count > 64 << 10 {
                                try await write(.text(431, "request too large"), head: false)
                                return
                            }
                        } catch HTTPParseError.headersTooLarge {
                            try await write(.text(431, "request header fields too large"), head: false)
                            return
                        } catch HTTPParseError.bodyTooLarge {
                            try await write(.text(413, "request body too large"), head: false)
                            return
                        } catch {
                            try await write(.text(400, "bad request"), head: false)
                            return
                        }
                    }
                    mark(idle: false)
                    buffer.removeFirst(consumed)

                    // DNS-rebinding guard: reject requests whose Host header does not match our loopback origin.
                    if let expectedHost, let host = request.headers["host"]?.lowercased(), host != expectedHost {
                        var forbidden = HTTPResponse.text(403, "forbidden host")
                        forbidden.headers.append(("Connection", "close"))
                        try await write(forbidden, head: false)
                        return
                    }

                    var reservedPostBytes = 0
                    defer { postBudget.release(reservedPostBytes) }
                    if request.method == "POST" {
                        guard router.acceptsPost(request.path) else {
                            var refusal = await router.post(request)
                            refusal.headers.append(("Connection", "close"))
                            try await write(refusal, head: false)
                            return
                        }
                        let length = request.contentLength
                        guard postBudget.reserve(length) else {
                            var busy = HTTPResponse.text(503, "server memory busy")
                            busy.headers.append(("Connection", "close"))
                            try await write(busy, head: false)
                            return
                        }
                        reservedPostBytes = length
                        while buffer.count < length {
                            guard let more = try await nw.receiveChunk(max: 64 << 10, timeout: HTTPServer.idleTimeout) else { return }
                            buffer.append(more)
                        }
                        request.body = Data(buffer.prefix(length))
                        buffer.removeFirst(length)
                    }
                    var response: HTTPResponse
                    if request.method == "GET" || request.method == "HEAD" {
                        response = await router.route(request)
                    } else if request.method == "POST" {
                        response = await router.post(request)
                    } else {
                        response = .text(405, "method not allowed")
                        response.headers.append(("Allow", "GET, HEAD"))
                    }
                    let keepAlive = request.keepAlive && response.status != 400
                    response.headers.append(("Connection", keepAlive ? "keep-alive" : "close"))
                    try await write(response, head: request.method == "HEAD")
                    if reservedPostBytes > 0 {
                        postBudget.release(reservedPostBytes)
                        reservedPostBytes = 0
                    }
                    if !keepAlive {
                        return
                    }
                }
            } catch {
                OPLog.log(.web, .debug, "connection closed: \(error)")
            }
        }
        task.withLock { $0 = t }
    }

    func refuseBusy() {
        let reply = Task { [self] in
            nw.start(queue: .global(qos: .userInitiated))
            var r = HTTPResponse.text(503, "too many connections")
            r.headers.append(("Connection", "close"))
            try? await write(r, head: false)
            nw.cancel()
        }
        Task { [nw] in
            try? await Task.sleep(for: .seconds(5))
            reply.cancel()
            nw.cancel()
        }
    }

    func cancel() {
        task.withLock { $0?.cancel() }
        nw.cancel()
    }

    // MARK: I/O

    private func send(_ data: Data) async throws { try await nw.sendAll(data) }

    private func buildHead(_ response: HTTPResponse, contentLength: Int64) -> Data {
        var lines = "HTTP/1.1 \(response.status) \(HTTPResponse.reason(response.status))\r\n"
        lines.reserveCapacity(256)
        for (k, v) in response.headers {
            lines += "\(k): \(v)\r\n"
        }
        lines += "Content-Length: \(contentLength)\r\n"
        lines += "Date: \(HTTPDateClock.now())\r\n\r\n"
        return Data(lines.utf8)
    }

    private func write(_ response: HTTPResponse, head: Bool) async throws {
        if head {
            try await send(buildHead(response, contentLength: response.contentLength))
            return
        }
        switch response.body {
        case .empty:
            try await send(buildHead(response, contentLength: 0))
        case let .data(d):
            var pending = buildHead(response, contentLength: Int64(d.count))
            pending.append(d)
            try await send(pending)
        case let .file(url, range, total):
            let path = url.path(percentEncoded: false)
            if response.isCacheable, range == nil, let cached = cache.get(path) {
                var pending = buildHead(response, contentLength: Int64(cached.count))
                pending.append(cached)
                try await send(pending)
                return
            }

            // Open and fstat on the dedicated file I/O queue BEFORE emitting headers so Content-Length always
            // reflects the real open descriptor (never truncated by stale index sizes).
            let opened: (fd: Int32, fileSize: Int64) = try await runFileIO {
                let fd = Darwin.open(path, O_RDONLY)
                guard fd >= 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
                }
                var st = stat()
                guard Darwin.fstat(fd, &st) == 0 else {
                    let err = errno
                    Darwin.close(fd)
                    throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
                }
                return (fd, Int64(st.st_size))
            }
            let fd = opened.fd
            defer { Darwin.close(fd) }

            let actualSize = opened.fileSize
            let startOffset: Int64
            let length: Int64
            if let range {
                guard actualSize > 0, range.lowerBound < actualSize else {
                    let fail = HTTPResponse.text(416, "range not satisfiable")
                    try await send(buildHead(fail, contentLength: fail.contentLength))
                    return
                }
                startOffset = range.lowerBound
                length = min(range.upperBound, actualSize - 1) - range.lowerBound + 1
            } else {
                startOffset = 0
                length = actualSize
            }

            var pending = buildHead(response, contentLength: length)
            guard length > 0 else {
                try await send(pending)
                return
            }

            // Fast path: cacheable small immutable assets read in one pread and stored in LRU.
            if response.isCacheable, range == nil, length <= Int64(SmallAssetCache.maxFileBytes) {
                let data = try await readSlice(fd: fd, offset: 0, count: Int(length))
                cache.put(path, data: data)
                pending.append(data)
                try await send(pending)
                return
            }

            var offset = startOffset
            var remaining = length
            while remaining > 0 {
                try Task.checkCancellation()
                let want = Int(min(Int64(HTTPServer.chunk), remaining))
                let chunk = try await readSlice(fd: fd, offset: offset, count: want)
                guard !chunk.isEmpty else {
                    throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: url])
                }
                pending.append(chunk)
                try await send(pending)
                pending = Data()
                offset += Int64(chunk.count)
                remaining -= Int64(chunk.count)
            }
            _ = total
        }
    }

    private func readSlice(fd: Int32, offset: Int64, count: Int) async throws -> Data {
        try await runFileIO {
            var data = Data(count: count)
            var totalRead = 0
            try data.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return }
                while totalRead < count {
                    let n = Darwin.pread(fd, base.advanced(by: totalRead), count - totalRead, off_t(offset + Int64(totalRead)))
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    if n == 0 { break }
                    totalRead += n
                }
            }
            if totalRead < count {
                data.removeSubrange(totalRead ..< count)
            }
            return data
        }
    }

    private func runFileIO<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            fileIOQueue.async {
                do {
                    cont.resume(returning: try work())
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }
}

private let timerQueue = DispatchQueue(label: "com.omniplay.http.timeout", qos: .userInitiated)

extension NWConnection {
    /// One read of up to `max` bytes; nil on a clean end of stream. Uses one lightweight `DispatchSourceTimer`
    /// instead of allocating a `TaskGroup` + `Task.sleep` per read.
    func receiveChunk(max: Int, timeout: Duration) async throws -> Data? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data?, Error>) in
                let finished = Mutex(false)
                let timer = DispatchSource.makeTimerSource(queue: timerQueue)
                let nanos = Swift.max(1, timeout.components.seconds * 1_000_000_000 + timeout.components.attoseconds / 1_000_000_000)
                timer.schedule(deadline: .now() + .nanoseconds(Int(min(nanos, Int64(Int.max)))))
                timer.setEventHandler { [weak self] in
                    guard !finished.withLock({ let f = $0; $0 = true; return f }) else { return }
                    timer.cancel()
                    self?.cancel()
                    cont.resume(throwing: CancellationError())
                }
                timer.resume()

                receive(minimumIncompleteLength: 1, maximumLength: max) { data, _, complete, error in
                    guard !finished.withLock({ let f = $0; $0 = true; return f }) else { return }
                    timer.cancel()
                    if let error {
                        cont.resume(throwing: error)
                    } else if complete, data == nil {
                        cont.resume(returning: nil)
                    } else {
                        cont.resume(returning: data ?? Data())
                    }
                }
            }
        } onCancel: {
            cancel()
        }
    }

    func sendAll(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            send(content: data, completion: .contentProcessed { error in
                if let error {
                    cont.resume(throwing: error)
                } else {
                    cont.resume()
                }
            })
        }
    }
}
