import Diagnostics
import Foundation
import SwiftUI
import UIKit

/// The last 128 KiB of any log file in a session directory as a searchable, filterable readout.
/// Switches across `host.log`, engine logs (`python.log`, `godot.log`, `engine.log`, `easyrpg.log`,
/// `scummvm.log`, `web-console.log`), `crash.txt`, and `metrickit-*.json`.
struct LogTailView: View {
    let url: URL?
    var gameDirectory: URL?
    @State private var files: [URL] = []
    @State private var selectedFile: URL?
    @State private var lines: [Line] = []
    @State private var level: Level = .all
    @State private var search = ""
    @State private var bundleURL: URL?
    @State private var exportError: String?
    @State private var copied = false

    enum Level: Hashable { case all, info, debug, errors }

    struct Line: Identifiable {
        let id: Int
        let time: String
        let level: String
        let source: String
        let message: String
        var isError: Bool { level == "error" || level == "fault" }

        func matches(_ filter: Level, query: String = "") -> Bool {
            let levelOK = switch filter {
            case .all: true
            case .info: level == "info" || level == "notice" || level == "default"
            case .debug: level == "debug"
            case .errors: isError
            }
            guard levelOK else { return false }
            let q = query.trimmingCharacters(in: .whitespaces)
            guard !q.isEmpty else { return true }
            return message.localizedCaseInsensitiveContains(q)
                || source.localizedCaseInsensitiveContains(q)
                || level.localizedCaseInsensitiveContains(q)
        }

        /// `2026-09-25T06:27:00.782Z<TAB>info<TAB>runtime<TAB>message`; anything else is kept whole as the message.
        init(id: Int, raw: String) {
            self.id = id
            let parts = raw.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 4 else {
                (time, level, source, message) = ("", "", "", raw)
                return
            }
            let stamp = parts[0]
            time = stamp.firstIndex(of: "T").map { String(stamp[stamp.index(after: $0)...].prefix(12)) } ?? stamp
            (level, source, message) = (parts[1], parts[2], parts[3])
        }
    }

    private var activeURL: URL? { selectedFile ?? url }
    private var visibleLines: [Line] { lines.filter { $0.matches(level, query: search) } }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.s3) {
            if files.count > 1 {
                ScrollView(.horizontal) {
                    GlassSegmentBar(
                        items: files.map { ($0, $0.lastPathComponent) },
                        selection: Binding(get: { activeURL ?? files[0] }, set: { selectedFile = $0 })
                    )
                    .fixedSize()
                }
                .scrollIndicators(.hidden)
                .scrollClipDisabled()
            }
            HStack(spacing: Theme.s2) {
                SearchField(text: $search, prompt: "Filter log lines")
                GlassSegmentBar(
                    items: [(Level.all, "All"), (.info, "Info"), (.debug, "Debug"), (.errors, "Errors")],
                    selection: $level,
                    counts: Dictionary(uniqueKeysWithValues: [Level.all, .info, .debug, .errors].map { filter in
                        (filter, lines.count { $0.matches(filter, query: search) })
                    })
                )
                .fixedSize()
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(visibleLines) { line in row(line) }
                    Text(lines.isEmpty ? "Nothing logged yet." : visibleLines.isEmpty ? "No matching lines." : "End of log")
                        .foregroundStyle(Theme.textTertiary)
                        .padding(.horizontal, Theme.s4).padding(.vertical, 10)
                }
                .font(Theme.mono)
                .textSelection(.enabled)
                .padding(.vertical, Theme.s2)
            }
            .defaultScrollAnchor(.bottom)
            .scrollDismissesKeyboard(.interactively)
            .glass(radius: Theme.listRadius)
            if let exportError {
                Text(exportError).font(.footnote).foregroundStyle(Theme.danger)
            }
        }
        .padding(.horizontal, Theme.s4)
        .padding(.vertical, Theme.s3)
        .task {
            discoverFiles()
            await reload()
        }
        .task(id: selectedFile) { await reload() }
        .navigationTitle(activeURL?.lastPathComponent ?? "Session log")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button { Task { await reload() } } label: { Image(systemName: "arrow.clockwise") }
                    .tint(Theme.textPrimary)
                    .accessibilityLabel("Refresh log")
                Button {
                    UIPasteboard.general.string = visibleLines.map { line in
                        line.time.isEmpty ? line.message : "\(line.time)\t\(line.level)\t\(line.source)\t\(line.message)"
                    }.joined(separator: "\n")
                    copied = true
                } label: { Image(systemName: copied ? "checkmark" : "doc.on.doc") }
                    .tint(Theme.textPrimary)
                    .accessibilityLabel(copied ? "Copied" : "Copy visible log")
                if let bundleURL {
                    ShareLink(item: bundleURL) { Image(systemName: "square.and.arrow.up") }
                        .tint(Theme.textPrimary)
                        .accessibilityLabel("Share session bundle")
                } else if let dir = activeURL?.deletingLastPathComponent() {
                    Button {
                        Task {
                            do {
                                bundleURL = try await SessionBundle.export(sessionDirectory: dir, gameDirectory: gameDirectory)
                            } catch {
                                exportError = error.localizedDescription
                            }
                        }
                    } label: { Image(systemName: "square.and.arrow.up") }
                        .tint(Theme.textPrimary)
                        .accessibilityLabel("Export session bundle")
                }
            }
        }
        .canvas()
    }

    private func discoverFiles() {
        guard let dir = url?.deletingLastPathComponent() else { return }
        let items = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        let wanted = items.filter {
            let name = $0.lastPathComponent
            return name.hasSuffix(".log") || name == "crash.txt" || name == "termination.json" || name.hasPrefix("metrickit-")
        }
        let order = ["host.log", "python.log", "godot.log", "engine.log", "easyrpg.log", "scummvm.log", "web-console.log", "crash.txt"]
        files = wanted.sorted { a, b in
            let ia = order.firstIndex(of: a.lastPathComponent) ?? Int.max
            let ib = order.firstIndex(of: b.lastPathComponent) ?? Int.max
            return ia != ib ? ia < ib : a.lastPathComponent < b.lastPathComponent
        }
        if selectedFile == nil {
            selectedFile = url ?? files.first
        }
    }

    private func reload() async {
        copied = false
        lines = await Self.tail(activeURL).enumerated().map { Line(id: $0.offset, raw: $0.element) }
    }

    private func row(_ line: Line) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            if !line.time.isEmpty {
                Text(line.time).foregroundStyle(Theme.textTertiary).lineLimit(1).fixedSize().frame(minWidth: 96, alignment: .leading)
                Text(line.level).foregroundStyle(line.isError ? Theme.danger : Theme.textPrimary).frame(width: 48, alignment: .leading)
                Text(line.source).foregroundStyle(Theme.textSecondary).frame(width: 76, alignment: .leading).lineLimit(1)
            }
            Text(line.message).foregroundStyle(line.isError ? Theme.dangerText : Theme.textPrimary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, Theme.s4)
        .padding(.vertical, 5)
        .background(line.isError ? Theme.danger.opacity(0.14) : .clear)
        .accessibilityElement(children: .combine)
    }

    nonisolated static let tailBytes = 128 << 10

    nonisolated static func tail(_ url: URL?) async -> [String] {
        guard let url else { return [] }
        return await Task.detached {
            guard let handle = try? FileHandle(forReadingFrom: url), let size = try? handle.seekToEnd() else { return [] }
            defer { try? handle.close() }
            let start = max(0, Int(size) - tailBytes)
            try? handle.seek(toOffset: UInt64(start))
            // A tail can start inside a multibyte character: its continuation bytes are skipped (that partial first
            // line is dropped below anyway), or the whole tail would fail to decode.
            guard let data = try? handle.readToEnd(), let text = String(bytes: data.drop { $0 & 0xC0 == 0x80 }, encoding: .utf8)
            else { return [] }
            var lines = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            if start > 0, !lines.isEmpty {
                lines.removeFirst()
            }
            return lines.suffix(1000).map(\.self)
        }.value
    }
}
