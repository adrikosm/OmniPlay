import Foundation
import OSLog

/// Buffered, rotating, strictly FIFO writer for one session's log file.
/// Backed by a dedicated serial `DispatchQueue` so lines are never reordered by Swift's cooperative pool,
/// zero `Task`s are allocated per log call, `.error`/`.fault` lines flush immediately, and `close()`/`flush()`
/// drain every previously enqueued line before returning.
public final class FileLogSink: @unchecked Sendable {
    public static let defaultMaxFileBytes = 8 << 20
    public static let maxFiles = 3
    static let bufferLimit = 64 << 10

    public let directory: URL
    /// `host` → `host.log`, `host.1.log`, `host.2.log`.
    public let stem: String
    let maxFileBytes: Int

    private let queue: DispatchQueue
    private var handle: FileHandle?
    private var buffer = Data()
    private var written = 0
    private var disabled = false
    private var flushTimer: DispatchSourceTimer?

    public init(directory: URL, stem: String = "host", maxFileBytes: Int = FileLogSink.defaultMaxFileBytes) {
        self.directory = directory
        self.stem = stem
        self.maxFileBytes = maxFileBytes
        queue = DispatchQueue(label: "com.omniplay.log.\(stem)", qos: .utility)
    }

    public var currentFile: URL { directory.appending(path: "\(stem).log") }

    /// Enqueues `line` onto the serial FIFO queue without spawning a Swift Task.
    public func enqueue(_ line: String, immediate: Bool = false) {
        queue.async { [self] in
            appendOnQueue(line, immediate: immediate)
        }
    }

    /// Async-compatible append (used by callers like `web-console.log`).
    public func append(_ line: String, immediate: Bool = false) {
        enqueue(line, immediate: immediate)
    }

    /// Drains all previously enqueued lines and writes buffered bytes to disk.
    public func flush() async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                flushOnQueue()
                continuation.resume()
            }
        }
    }

    /// Drains all previously enqueued lines, flushes, and closes the underlying file descriptor.
    public func close() async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                flushOnQueue()
                try? handle?.close()
                handle = nil
                disabled = true
                continuation.resume()
            }
        }
    }

    private func appendOnQueue(_ line: String, immediate: Bool) {
        guard !disabled else { return }
        if written + buffer.count + line.utf8.count + 1 > maxFileBytes, written + buffer.count > 0 {
            flushOnQueue()
            do { try rotateOnQueue() } catch { disableOnQueue(error) }
        }
        buffer.append(contentsOf: line.utf8)
        buffer.append(UInt8(ascii: "\n"))
        if immediate || buffer.count >= Self.bufferLimit {
            flushOnQueue()
        } else if flushTimer == nil {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + .seconds(1))
            timer.setEventHandler { [weak self] in
                self?.flushOnQueue()
            }
            flushTimer = timer
            timer.resume()
        }
    }

    private func flushOnQueue() {
        flushTimer?.cancel()
        flushTimer = nil
        guard !buffer.isEmpty, !disabled else { return }
        do {
            if handle == nil {
                try openOnQueue()
            }
            try handle?.write(contentsOf: buffer)
            written += buffer.count
            buffer.removeAll(keepingCapacity: true)
        } catch {
            disableOnQueue(error)
        }
    }

    private func disableOnQueue(_ error: Error) {
        disabled = true
        flushTimer?.cancel()
        flushTimer = nil
        buffer.removeAll()
        OPLog.logger(.crash).error("file log sink disabled: \(error.localizedDescription, privacy: .public)")
    }

    private func openOnQueue() throws {
        let (h, end) = try FileHandle.appending(to: currentFile)
        written = Int(end)
        handle = h
    }

    private func rotateOnQueue() throws {
        try handle?.close()
        handle = nil
        let fm = FileManager.default
        for i in stride(from: Self.maxFiles - 1, through: 1, by: -1) {
            let from = i == 1 ? currentFile : directory.appending(path: "\(stem).\(i - 1).log")
            let to = directory.appending(path: "\(stem).\(i).log")
            try? fm.removeItem(at: to)
            if fm.fileExists(atPath: from.path(percentEncoded: false)) {
                try fm.moveItem(at: from, to: to)
            }
        }
        written = 0
    }
}

extension FileHandle {
    /// A handle at the end of `url`, creating the file and its folder first; also returns that end offset.
    static func appending(to url: URL) throws -> (FileHandle, UInt64) {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
            try Data().write(to: url)
        }
        let h = try FileHandle(forWritingTo: url)
        return try (h, h.seekToEnd())
    }
}
