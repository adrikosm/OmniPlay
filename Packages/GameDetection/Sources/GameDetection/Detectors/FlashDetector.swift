import Compression
import Foundation
import GameCore
import OverlayVFS

/// Adobe Flash (.swf) games — standalone `.swf` files, multi-file SWF folders, or archives with an HTML Flash
/// embed page. Runs offline via Ruffle WebAssembly inside the web runtime.
public struct FlashDetector: Detector {
    public let id = DetectorID.flash
    public let version = 1
    public init() {}

    public struct Header: Sendable, Hashable {
        public let signature: String
        public let version: UInt8
        public let uncompressedLength: UInt32
        public let stageWidth: Int?
        public let stageHeight: Int?
    }

    public func probe(_ ctx: ScanContext, facts: StructureFacts) throws -> DetectorReport {
        var r = DetectorReport()
        let swfs = ctx.glob("*.swf", limit: 64).filter { !$0.isDir }
        guard !swfs.isEmpty else { return r }

        // If an index.html exists, only claim .flash when no other web engine owns it and the page actually embeds Flash.
        var htmlReferencedSWF: String?
        if let indexPath = facts.indexHTMLCandidates.first {
            guard !facts.markers.contains(.rpgCoreJS), !facts.markers.contains(.rmmzCoreJS) else { return r }
            let html = ctx.text(indexPath, max: 512 << 10) ?? ""
            guard Self.looksLikeFlashEmbed(html) else { return r }
            htmlReferencedSWF = Self.referencedSWF(in: html, indexPath: indexPath)
        }

        // Validate SWF magic headers and sort candidates (referenced > root-level > largest).
        let valid: [(entry: IndexedEntry, header: Header)] = swfs.compactMap { entry in
            guard let bytes = ctx.header(entry.realRel, bytes: 128),
                  let header = Self.parseHeader(bytes) else { return nil }
            return (entry, header)
        }
        guard !valid.isEmpty else { return r }

        let chosen: (entry: IndexedEntry, header: Header)
        if let ref = htmlReferencedSWF?.lowercased(),
           let match = valid.first(where: { $0.entry.key == ref || $0.entry.key.hasSuffix("/" + ref) }) {
            chosen = match
        } else {
            let rootLevel = valid.filter { !$0.entry.realRel.contains("/") }
            let pool = rootLevel.isEmpty ? valid : rootLevel
            chosen = pool.max { ($0.entry.size, $1.entry.realRel) < ($1.entry.size, $0.entry.realRel) } ?? valid[0]
            if rootLevel.count > 1 {
                r.partial.warnings.append(.multipleEntryPoints(rootLevel.map(\.entry.realRel).sorted()))
            }
        }

        let swf = chosen.entry
        let header = chosen.header
        r.claimFamily(.flash, 0.95)
        r.add(
            id,
            .magic(path: swf.realRel, bytes: header.signature),
            0.95,
            .fileMagic,
            "Flash movie \(swf.realRel) (\(header.signature) v\(header.version))"
        )
        r.partial.entryPoint = swf.realRel
        r.partial.version = EngineVersion(major: Int(header.version), raw: "SWF \(header.version)")
        r.partial.exportPlatform = .web
        r.partial.saveFamily = .webLocalStorage
        if let w = header.stageWidth, let h = header.stageHeight, w > 0, h > 0, w != h {
            r.partial.profileHints["orientation"] = w > h ? "landscape" : "portrait"
        }
        r.partial.runtimeCandidates = [
            RuntimeCandidate(runtime: .web, confidence: 0.95, reason: "Ruffle (Flash) in the web runtime"),
        ]
        return r
    }

    /// Parses the 8-byte SWF header (`FWS` / `CWS` / `ZWS`) and, for `FWS`/`CWS`, extracts the stage RECT dimensions.
    public static func parseHeader(_ data: Data) -> Header? {
        guard data.count >= 8 else { return nil }
        let b0 = data[data.startIndex]
        let b1 = data[data.startIndex + 1]
        let b2 = data[data.startIndex + 2]
        guard (b0 == 0x46 || b0 == 0x43 || b0 == 0x5A), b1 == 0x57, b2 == 0x53 else { return nil }
        let version = data[data.startIndex + 3]
        guard version >= 1, version <= 64 else { return nil }
        let length = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self) }.littleEndian
        guard length >= 8 else { return nil }
        let sig = String(bytes: [b0, b1, b2], encoding: .ascii) ?? "SWF"

        var rectBytes: Data?
        if b0 == 0x46, data.count > 8 {
            rectBytes = data.subdata(in: data.startIndex + 8 ..< data.endIndex)
        } else if b0 == 0x43, data.count > 10 {
            // CWS: zlib stream starts at byte 8 (2-byte zlib header + raw deflate). Decompress up to 32 bytes for RECT.
            let rawDeflate = data.subdata(in: data.startIndex + 10 ..< data.endIndex)
            rectBytes = inflatePrefix(rawDeflate, maxOutput: 32)
        }

        let dims = rectBytes.flatMap(parseStageRect)
        return Header(
            signature: sig,
            version: version,
            uncompressedLength: length,
            stageWidth: dims?.width,
            stageHeight: dims?.height
        )
    }

    /// Parses SWF bit-packed RECT (`Nbits:5`, `Xmin:Nbits`, `Xmax:Nbits`, `Ymin:Nbits`, `Ymax:Nbits` in twips).
    private static func parseStageRect(_ data: Data) -> (width: Int, height: Int)? {
        guard !data.isEmpty else { return nil }
        let bytes = [UInt8](data)
        var bitPos = 0
        func readUnsigned(_ count: Int) -> Int? {
            guard count >= 0, count <= 31, bitPos + count <= bytes.count * 8 else { return nil }
            var v = 0
            for _ in 0 ..< count {
                let byte = bytes[bitPos >> 3]
                let shift = 7 - (bitPos & 7)
                v = (v << 1) | Int((byte >> shift) & 1)
                bitPos += 1
            }
            return v
        }
        func readSigned(_ count: Int) -> Int? {
            guard count > 0, let raw = readUnsigned(count) else { return count == 0 ? 0 : nil }
            let signBit = 1 << (count - 1)
            return (raw & signBit) != 0 ? raw - (1 << count) : raw
        }
        guard let nbits = readUnsigned(5), nbits > 0, nbits <= 31,
              let xmin = readSigned(nbits), let xmax = readSigned(nbits),
              let ymin = readSigned(nbits), let ymax = readSigned(nbits) else { return nil }
        let w = (xmax - xmin) / 20
        let h = (ymax - ymin) / 20
        guard w > 0, h > 0, w <= 16384, h <= 16384 else { return nil }
        return (w, h)
    }

    /// Inflates the leading bytes of a truncated raw-deflate stream (enough to read the SWF RECT header).
    private static func inflatePrefix(_ deflated: Data, maxOutput: Int) -> Data? {
        guard !deflated.isEmpty, maxOutput > 0 else { return nil }
        var out = Data(count: maxOutput)
        let produced: Int = deflated.withUnsafeBytes { src in
            out.withUnsafeMutableBytes { dst in
                guard let srcBase = src.bindMemory(to: UInt8.self).baseAddress,
                      let dstBase = dst.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                var stream = compression_stream(
                    dst_ptr: dstBase,
                    dst_size: maxOutput,
                    src_ptr: srcBase,
                    src_size: deflated.count,
                    state: nil
                )
                guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
                    return 0
                }
                defer { compression_stream_destroy(&stream) }
                let status = compression_stream_process(&stream, 0)
                guard status == COMPRESSION_STATUS_OK || status == COMPRESSION_STATUS_END else { return 0 }
                return maxOutput - stream.dst_size
            }
        }
        guard produced > 0 else { return nil }
        return out.prefix(produced)
    }

    private static func looksLikeFlashEmbed(_ html: String) -> Bool {
        let low = html.lowercased()
        return low.contains(".swf")
            && (low.contains("<embed") || low.contains("<object") || low.contains("swfobject")
                || low.contains("x-shockwave-flash") || low.contains("ruffle"))
    }

    private static func referencedSWF(in html: String, indexPath: String) -> String? {
        guard let m = html.firstMatch(of: /["']([^"'?#]+\.swf)["']/.ignoresCase()) else { return nil }
        let raw = String(m.1).trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if raw.hasPrefix("./") {
            return String(raw.dropFirst(2))
        }
        if let slash = indexPath.lastIndex(of: "/") {
            return String(indexPath[...slash]) + raw
        }
        return raw
    }
}
