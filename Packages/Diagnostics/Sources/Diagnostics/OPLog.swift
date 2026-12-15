import Darwin
import Foundation
import OSLog
import Synchronization

/// The one logging facility. Every line goes to OSLog; when a session is active it also goes to that
/// session's bounded `host.log` family in strict FIFO order with zero per-line Task allocations.
public enum OPLog {
    public static let subsystem = "com.omniplay.app"

    private static let sinks = Mutex<[SessionID: FileLogSink]>([:])
    private static let fallback = Mutex<SessionID?>(nil)
    private static let active = Mutex<SessionID?>(nil)

    /// App-launch host session used when no game session is active and no explicit session is passed.
    public static var defaultSession: SessionID? {
        get { fallback.withLock { $0 } }
        set { fallback.withLock { $0 = newValue } }
    }

    /// Running game session: package-level logs emitted without an explicit `session:` route here automatically.
    public static var activeSession: SessionID? {
        get { active.withLock { $0 } }
        set { active.withLock { $0 = newValue } }
    }

    private static let homePrefix: String = NSHomeDirectory()

    /// `os_log_create` keeps its own cache, so a fresh value per call costs nothing extra.
    public static func logger(_ category: LogCategory) -> Logger { Logger(subsystem: subsystem, category: category.rawValue) }

    /// Scrubs container/home directory prefixes so exported logs never leak local user paths.
    public static func redact(_ message: String) -> String {
        guard !homePrefix.isEmpty, message.contains(homePrefix) else { return message }
        return message.replacingOccurrences(of: homePrefix, with: "<app>")
    }

    /// Fast POSIX UTC ISO-8601 timestamp (`YYYY-MM-DDTHH:MM:SS.mmmZ`), ~20x faster than Foundation formatters.
    public static func isoTimestamp() -> String {
        var tv = timeval()
        gettimeofday(&tv, nil)
        var t = tv.tv_sec
        var tm = Darwin.tm()
        gmtime_r(&t, &tm)
        let ms = Int(tv.tv_usec / 1000)
        return String(
            format: "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ",
            tm.tm_year + 1900,
            tm.tm_mon + 1,
            tm.tm_mday,
            tm.tm_hour,
            tm.tm_min,
            tm.tm_sec,
            ms
        )
    }

    public static func log(_ category: LogCategory, _ level: OSLogType = .default, _ message: String, session: SessionID? = nil) {
        let safe = redact(message)
        #if DEBUG
            logger(category).log(level: level, "\(safe, privacy: .public)")
        #else
            logger(category).log(level: level, "\(safe, privacy: .private)")
        #endif
        let line = "\(isoTimestamp())\t\(level.label)\t\(category.rawValue)\t\(safe)"
        // The sink writes asynchronously; CrashGuard keeps a ring buffer for signal crashes.
        CrashGuard.note(line)
        let activeID = activeSession
        let defaultID = defaultSession
        let resolved = sinks.withLock { sinks in
            session.flatMap { sinks[$0] }
                ?? activeID.flatMap { sinks[$0] }
                ?? defaultID.flatMap { sinks[$0] }
        }
        guard let sink = resolved else { return }
        // Flush error/fault lines immediately to flash so Jetsam or sudden exits never lose fatal context.
        sink.enqueue(line, immediate: level == .error || level == .fault)
    }

    /// Starts writing `host.log` under `directory` for `session`. Returns the sink so tests can flush it.
    @discardableResult
    public static func beginSession(_ session: SessionID, directory: URL) -> FileLogSink {
        let sink = FileLogSink(directory: directory)
        sinks.withLock { $0[session] = sink }
        return sink
    }

    public static func endSession(_ session: SessionID) async {
        active.withLock { if $0 == session { $0 = nil } }
        guard let sink = sinks.withLock({ $0.removeValue(forKey: session) }) else { return }
        await sink.close()
    }

    public static func sink(for session: SessionID) -> FileLogSink? { sinks.withLock { $0[session] } }
}

extension OSLogType {
    var label: String {
        switch self {
        case .debug: "debug"
        case .info: "info"
        case .error: "error"
        case .fault: "fault"
        default: "default"
        }
    }
}
