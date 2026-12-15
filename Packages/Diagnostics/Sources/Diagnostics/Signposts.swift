import Foundation
import OSLog

/// Named intervals for Instruments (Time Profiler, Hangs): unified under `OPLog.subsystem`.
/// Callers keep the returned state and end it when the phase changes.
public enum Signposts {
    public static let importer = OSSignposter(subsystem: OPLog.subsystem, category: "import")
    public static let runtime = OSSignposter(subsystem: OPLog.subsystem, category: "runtime")
}

/// Holds at most one open interval and closes it when the next one begins, mirroring elapsed ms into `OPLog`.
public struct SignpostPhase: Sendable {
    private let signposter: OSSignposter
    private let category: LogCategory
    private var open: (name: StaticString, detail: String, started: ContinuousClock.Instant, state: OSSignpostIntervalState?)?

    public init(_ signposter: OSSignposter, category: LogCategory = .runtime) {
        self.signposter = signposter
        self.category = category
    }

    public mutating func enter(_ name: StaticString, _ detail: String = "") {
        end()
        let state: OSSignpostIntervalState?
        if signposter.isEnabled {
            let id = signposter.makeSignpostID()
            state = signposter.beginInterval(name, id: id, "\(detail, privacy: .public)")
        } else {
            state = nil
        }
        open = (name, detail, .now, state)
    }

    public mutating func end() {
        if let active = open {
            if let state = active.state {
                signposter.endInterval(active.name, state)
            }
            let ms = Int((ContinuousClock.now - active.started) / .milliseconds(1))
            if ms >= 10 {
                let suffix = active.detail.isEmpty ? "" : " detail=\(active.detail)"
                OPLog.log(category, .debug, "phase=\(active.name)\(suffix) elapsed_ms=\(ms)")
            }
        }
        open = nil
    }
}
