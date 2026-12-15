import Darwin
import Diagnostics
import Foundation
import GameCore

/// Electron ASAR: a Pickle-framed JSON header followed by concatenated file bodies. The header is the only thing
/// held in memory (bounded); every body is streamed in 1 MiB slices. `unpacked` entries come from the
/// `<name>.asar.unpacked/` sibling. Every path goes through the same validator as archive entries.
public struct AsarExtractor: Sendable {
    /// Real Electron headers are a few MiB; Foundation's tree for 64 MiB of tiny nodes took about 1 GB.
    public static let maxHeaderBytes = 16 << 20
    public static let chunk = 1 << 20
    public let limits: SafetyLimits

    public init(limits: SafetyLimits = .default) { self.limits = limits }

    /// Parsed header; `json` is Foundation's tree, so the value stays on the thread that read it.
    public struct Header {
        public let json: [String: Any]
        public let dataOffset: UInt64
    }

    /// Reads and parses the header without touching the bodies.
    public static func header(of url: URL) throws -> Header {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let prefix = try handle.read(upToCount: 16),
              prefix.count == 16 else { throw ImportFailure.unsupportedContainer(firstBytesHex: "asar: short header") }
        let words = prefix
            .withUnsafeBytes { raw in (0 ..< 4).map { raw.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self).littleEndian } }
        guard words[0] == 4, words[3] <= words[2], Int(words[3]) <= maxHeaderBytes else {
            throw ImportFailure.unsupportedContainer(firstBytesHex: "asar: header \(words[3]) bytes is not plausible")
        }
        guard let jsonData = try handle.read(upToCount: Int(words[3])), jsonData.count == Int(words[3]),
              let object = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any], object["files"] is [String: Any]
        else { throw ImportFailure.unsupportedContainer(firstBytesHex: "asar: header is not a file tree") }
        return Header(json: object, dataOffset: UInt64(8) + UInt64(words[1]))
    }

    /// Unpacks `url` into `destination`; returns the same totals the archive extractor reports.
    public func extract(_ url: URL, to destination: URL, progress: (@Sendable (Int64, String) -> Void)? = nil) throws -> RunningTotals {
        let header = try Self.header(of: url)
        let unpackedRoot = url.deletingLastPathComponent().appending(path: url.lastPathComponent + ".unpacked", directoryHint: .isDirectory)
        let sourceBytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
        let validator = EntryValidator(limits: limits)
        var totals = RunningTotals()
        let srcFD = Darwin.open(url.path(percentEncoded: false), O_RDONLY)
        guard srcFD >= 0 else { throw ExtractionError.open("cannot open \(url.lastPathComponent)") }
        defer { Darwin.close(srcFD) }
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        var createdDirs = Set<String>()
        var entries: [(path: String, node: [String: Any])] = []
        try Self.flatten(
            header.json["files"] as? [String: Any] ?? [:],
            prefix: "",
            depth: 0,
            maxDepth: limits.maxPathComponents,
            limit: limits.maxEntries,
            into: &entries
        )
        let copyBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: Self.chunk)
        defer { copyBuf.deallocate() }
        for (path, node) in entries {
            try Task.checkCancellation()
            let isDirectory = node["files"] != nil
            let size = (node["size"] as? NSNumber).map { Int64(truncating: $0) }
            // Without a size a body would stream to the end of the whole archive.
            guard isDirectory || size != nil else { throw ImportFailure.unsupportedContainer(firstBytesHex: "asar: \(path) has no size") }
            let decision = validator.validate(
                ArchiveEntryHeader(path: path, kind: isDirectory ? .directory : .file, declaredSize: size),
                running: &totals
            )
            switch decision {
            case let .reject(v): throw v
            case .skip: continue
            case let .extract(rel):
                let target = destination.appending(path: rel)
                if isDirectory {
                    if createdDirs.insert(rel).inserted {
                        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
                    }
                    continue
                }
                if let slash = rel.lastIndex(of: "/") {
                    let parent = String(rel[..<slash])
                    if createdDirs.insert(parent).inserted {
                        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    }
                }
                let written: Int64
                if node["unpacked"] as? Bool == true {
                    // Use sanitized `rel`, never raw `path`, and prefer O(1) APFS clonefile.
                    let unpackedSource = unpackedRoot.appending(path: rel)
                    if clonefile(unpackedSource.path(percentEncoded: false), target.path(percentEncoded: false), UInt32(CLONE_NOFOLLOW)) == 0 {
                        let clonedSize = (try? target.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
                        if let size, clonedSize != size {
                            try? FileManager.default.removeItem(at: target)
                            throw ExtractionError.entry(path: rel, message: "asar unpacked body size mismatch")
                        }
                        written = clonedSize
                    } else {
                        let ufd = Darwin.open(unpackedSource.path(percentEncoded: false), O_RDONLY | O_NOFOLLOW)
                        guard ufd >= 0 else { throw ExtractionError.open("missing unpacked file \(rel)") }
                        defer { Darwin.close(ufd) }
                        written = try Self.streamFD(from: ufd, offset: 0, length: size, to: target, buffer: copyBuf)
                    }
                } else {
                    guard let offsetText = node["offset"] as? String, let offset = UInt64(offsetText) else {
                        throw ImportFailure.unsupportedContainer(firstBytesHex: "asar: \(path) has no offset")
                    }
                    // Both numbers come from the archive; an overflowing sum would trap rather than fail the import.
                    let (start, overflow) = header.dataOffset.addingReportingOverflow(offset)
                    guard !overflow, start <= UInt64(Int64.max) else {
                        throw ImportFailure.unsupportedContainer(firstBytesHex: "asar: \(path) offset out of range")
                    }
                    written = try Self.streamFD(from: srcFD, offset: Int64(start), length: size, to: target, buffer: copyBuf)
                }
                totals.writtenBytes += written
                if let v = validator.checkWritten(totals, sourceBytes: sourceBytes) {
                    throw v
                }
                progress?(totals.writtenBytes, rel)
            }
        }
        return totals
    }

    /// Stops one past `limit`, so the validator refuses the count without the whole tree being copied first.
    static func flatten(
        _ files: [String: Any],
        prefix: String,
        depth: Int,
        maxDepth: Int,
        limit: Int,
        into out: inout [(path: String, node: [String: Any])]
    ) throws {
        guard depth <= maxDepth else {
            throw SafetyViolation(rule: .invalidPath, entryPath: prefix, detail: "asar directory nesting exceeds \(maxDepth)")
        }
        for name in files.keys.sorted() {
            guard out.count <= limit else { return }
            guard let node = files[name] as? [String: Any] else { continue }
            let path = prefix.isEmpty ? name : "\(prefix)/\(name)"
            out.append((path, node))
            if let children = node["files"] as? [String: Any] {
                try flatten(children, prefix: path, depth: depth + 1, maxDepth: maxDepth, limit: limit, into: &out)
            }
        }
    }

    /// Copies `length` bytes from `offset` of an open `fd` via `pread` into `target` (`O_NOFOLLOW`).
    static func streamFD(
        from srcFD: Int32,
        offset: Int64,
        length: Int64?,
        to target: URL,
        buffer: UnsafeMutablePointer<UInt8>
    ) throws -> Int64 {
        let outFD = Darwin.open(target.path(percentEncoded: false), O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0o644)
        guard outFD >= 0 else { throw ExtractionError.write(path: target.lastPathComponent, errno: errno) }
        defer { Darwin.close(outFD) }
        var remaining = length ?? Int64.max
        var curOffset = offset
        var written: Int64 = 0
        while remaining > 0 {
            let want = Int(min(Int64(chunk), remaining))
            let n = Darwin.pread(srcFD, buffer, want, off_t(curOffset))
            if n < 0 {
                if errno == EINTR { continue }
                throw ExtractionError.entry(path: target.lastPathComponent, message: "asar read failed")
            }
            if n == 0 { break }
            var done = 0
            while done < n {
                let w = Darwin.write(outFD, buffer.advanced(by: done), n - done)
                if w < 0 {
                    if errno == EINTR { continue }
                    throw ExtractionError.write(path: target.lastPathComponent, errno: errno)
                }
                done += w
            }
            curOffset += Int64(n)
            written += Int64(n)
            remaining -= Int64(n)
        }
        if let length, written != length {
            throw ExtractionError.entry(path: target.lastPathComponent, message: "asar body truncated")
        }
        return written
    }
}
