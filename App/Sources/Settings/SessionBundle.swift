import Diagnostics
import Foundation
import GameImport
import UIKit

/// One session directory (host.log, engine logs, web-console.log, memory.jsonl, termination.json,
/// metrickit-*.json, crash.txt) plus game detection/media metadata zipped for the share sheet.
enum SessionBundle {
    static func export(sessionDirectory: URL, gameDirectory: URL? = nil) async throws -> URL {
        if let uuid = UUID(uuidString: sessionDirectory.lastPathComponent), let sink = OPLog.sink(for: SessionID(rawValue: uuid)) {
            await sink.flush()
        }
        let out = FileManager.default.temporaryDirectory.appending(path: "OmniPlay-session-\(sessionDirectory.lastPathComponent).zip")
        try? FileManager.default.removeItem(at: out)
        let present = ((try? FileManager.default.contentsOfDirectory(atPath: sessionDirectory.path(percentEncoded: false))) ?? []).sorted()
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        let ramGiB = String(format: "%.1f GiB", Double(ProcessInfo.processInfo.physicalMemory) / Double(1 << 30))
        let note = """
        OmniPlay session bundle
        session: \(sessionDirectory.lastPathComponent)
        exported: \(Date.now.formatted(.iso8601))
        app: \(appVersion) (\(build))
        os: \(osVersion)
        ram: \(ramGiB)
        files: \(present.joined(separator: ", "))

        """
        var extras: [(String, Data)] = [("README.txt", Data(note.utf8))]
        if let gameDirectory {
            let detection = sessionDirectory.deletingLastPathComponent().appending(path: "detection.json")
            if let data = try? Data(contentsOf: detection) {
                extras.append(("detection.json", data))
            }
            let media = gameDirectory.appending(path: "Generated/.omniplay-media.json")
            if let data = try? Data(contentsOf: media) {
                extras.append(("media-manifest.json", data))
            }
        }
        try ArchiveWriter().zip(
            directory: sessionDirectory,
            to: out,
            prefix: sessionDirectory.lastPathComponent,
            extras: extras
        )
        // Exported sessions are pinned by log retention so the bundle's source outlives the usual rotation.
        try? Data().write(to: sessionDirectory.appending(path: ".exported"))
        return out
    }

    /// Zips all recent session logs across `logsRoot` into one shareable archive so phone logs can be AirDropped.
    static func exportAll(logsRoot: URL) async throws -> URL {
        if let active = OPLog.activeSession, let sink = OPLog.sink(for: active) {
            await sink.flush()
        }
        if let host = OPLog.defaultSession, let sink = OPLog.sink(for: host) {
            await sink.flush()
        }
        let stamp = Date.now.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false))
            .replacingOccurrences(of: ":", with: "")
        let out = FileManager.default.temporaryDirectory.appending(path: "OmniPlay-logs-\(stamp).zip")
        try? FileManager.default.removeItem(at: out)
        let readme = "OmniPlay recent logs exported \(Date.now.formatted(.iso8601))\n"
        try ArchiveWriter().zip(directory: logsRoot, to: out, prefix: "OmniPlay-Logs", extras: [("README.txt", Data(readme.utf8))])
        return out
    }
}
