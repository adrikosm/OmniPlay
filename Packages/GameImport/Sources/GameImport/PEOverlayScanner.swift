import Foundation
import GameCore

/// What sits inside or after a Windows executable. "Unwrap, don't emulate": NW.js appends a ZIP, Godot appends
/// a PCK, self-extractors prepend a stub. Reads headers and a bounded tail only.
public struct PEPayload: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        case none
        case appendedZip(offset: Int64)
        case appendedSevenZip(offset: Int64)
        case appendedRar(offset: Int64)
        case cab(offset: Int64)
        case godotPCK(offset: Int64, size: Int64)
        /// Standalone Flash Projector executable: SWF appended after the PE image with `56 34 12 FA` + u32 size tail.
        case flashSWF(offset: Int64, size: Int64)
        /// Enigma Virtual Box; `offset` is where the `.enigma1` section starts in the file.
        case enigmaVB(offset: Int64)
    }

    public enum Machine: UInt16, Sendable { case x86 = 0x014C, x64 = 0x8664, arm64 = 0xAA64, unknown = 0 }

    public let kind: Kind
    public let machine: Machine
}

public enum PEOverlayScanner {
    static let tailWindow = 128 << 10

    /// Nil when the file is not a well-formed PE (callers treat it as a data file).
    public static func scan(_ url: URL) throws -> PEPayload? {
        let size = try Int64((url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        let head = try BoundedReader.readHeader(url: url, bytes: 64 << 10)
        guard let pe = parseHeaders(head, fileSize: size) else { return nil }
        let tail = try readTail(url, size: size)
        var kind = PEPayload.Kind.none
        if let enigma = pe.enigma1 {
            kind = .enigmaVB(offset: enigma)
        } else if let pckSection = pe.pckSection {
            kind = .godotPCK(offset: pckSection.offset, size: pckSection.size)
        } else if let godot = godotTail(tail, size: size) {
            kind = godot
        } else if let flash = flashProjectorTail(url, tail: tail, overlayOffset: pe.overlayOffset, size: size) {
            kind = flash
        } else if let appended = appendedArchive(url, overlayOffset: pe.overlayOffset, size: size, tail: tail) {
            kind = appended
        }
        return PEPayload(kind: kind, machine: pe.machine)
    }

    struct Headers { let machine: PEPayload.Machine; let overlayOffset: Int64; let enigma1: Int64?; let pckSection: (offset: Int64, size: Int64)? }

    static func parseHeaders(_ h: Data, fileSize: Int64) -> Headers? {
        func u16(_ o: Int) -> UInt16? {
            o + 2 <= h.count ? h.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: UInt16.self) }
                .littleEndian : nil
        }
        func u32(_ o: Int) -> UInt32? {
            o + 4 <= h.count ? h.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: UInt32.self) }
                .littleEndian : nil
        }
        guard h.count >= 0x40, h[h.startIndex] == 0x4D, h[h.startIndex + 1] == 0x5A, let e = u32(0x3C).map(Int.init),
              e + 24 <= h.count, u32(e) == 0x0000_4550 else { return nil }
        let machine = PEPayload.Machine(rawValue: u16(e + 4) ?? 0) ?? .unknown
        guard let sections = u16(e + 6), let optSize = u16(e + 20), let sizeOfHeaders = u32(e + 24 + 60) else { return nil }
        let table = e + 24 + Int(optSize)
        var overlay = Int64(sizeOfHeaders)
        var enigma1: Int64?
        var pckSection: (offset: Int64, size: Int64)?
        for i in 0 ..< Int(min(sections, 96)) {
            let s = table + i * 40
            guard s + 40 <= h.count, let raw = u32(s + 16), let ptr = u32(s + 20) else { break }
            let name = String(bytes: h[h.startIndex + s ..< h.startIndex + s + 8].prefix { $0 != 0 }, encoding: .ascii) ?? ""
            if name == ".enigma1" {
                enigma1 = Int64(ptr)
            } else if name == "pck", raw > 16 {
                pckSection = (Int64(ptr), Int64(raw))
            }
            if raw > 0 {
                overlay = max(overlay, Int64(ptr) + Int64(raw))
            }
        }
        guard overlay <= fileSize else { return nil } // truncated image
        return Headers(machine: machine, overlayOffset: overlay, enigma1: enigma1, pckSection: pckSection)
    }

    private static func readTail(_ url: URL, size: Int64) throws -> Data {
        let want = Int(min(Int64(tailWindow), size))
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        try h.seek(toOffset: UInt64(size - Int64(want)))
        return try h.read(upToCount: want) ?? Data()
    }

    /// Godot embeds the PCK after the image and finishes with `u64 pck size` + `GDPC` (or before an Authenticode
    /// signature appended at the end of the file).
    static func godotTail(_ tail: Data, size: Int64) -> PEPayload.Kind? {
        guard tail.count >= 12 else { return nil }
        let magic = Data("GDPC".utf8)
        let tailBase = size - Int64(tail.count)
        var searchEnd = tail.endIndex
        while let range = tail[tail.startIndex ..< searchEnd].range(of: magic, options: .backwards) {
            let magicRel = range.lowerBound - tail.startIndex
            if magicRel >= 8 {
                let raw = tail.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: magicRel - 8, as: UInt64.self) }.littleEndian
                if let pckSize = Int64(exactly: raw), pckSize > 0 {
                    let magicFileOffset = tailBase + Int64(magicRel)
                    let offset = magicFileOffset - 8 - pckSize
                    if offset >= 0 {
                        return .godotPCK(offset: offset, size: pckSize)
                    }
                }
            }
            searchEnd = range.lowerBound
        }
        return nil
    }

    /// Flash Projector executables append the SWF followed by `[0x56, 0x34, 0x12, 0xFA]` and a little-endian u32 SWF size.
    static func flashProjectorTail(_ url: URL, tail: Data, overlayOffset: Int64, size: Int64) -> PEPayload.Kind? {
        guard tail.count >= 8 else { return nil }
        let footRel = tail.count - 8
        let footer = tail.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: footRel, as: UInt32.self) }.littleEndian
        guard footer == 0xFA12_3456 else { return nil }
        let swfSize = Int64(tail.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: footRel + 4, as: UInt32.self) }.littleEndian)
        let swfOffset = size - 8 - swfSize
        guard swfSize >= 8, swfOffset >= overlayOffset, swfOffset >= 0 else { return nil }
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        do {
            try h.seek(toOffset: UInt64(swfOffset))
            guard let header = try h.read(upToCount: 8), ContainerSniffer.isSWF(header) else { return nil }
            return .flashSWF(offset: swfOffset, size: swfSize)
        } catch {
            return nil
        }
    }

    /// Looks at the first 4 KiB of the overlay for an archive signature, then for a ZIP end record in the tail.
    static func appendedArchive(_ url: URL, overlayOffset: Int64, size: Int64, tail: Data) -> PEPayload.Kind? {
        guard overlayOffset < size else { return nil }
        let h = try? FileHandle(forReadingFrom: url)
        defer { try? h?.close() }
        try? h?.seek(toOffset: UInt64(overlayOffset))
        let window = (try? h?.read(upToCount: 4096)) ?? Data()
        let signatures: [([UInt8], (Int64) -> PEPayload.Kind)] = [
            ([0x50, 0x4B, 0x03, 0x04], { .appendedZip(offset: $0) }),
            ([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C], { .appendedSevenZip(offset: $0) }),
            ([0x52, 0x61, 0x72, 0x21, 0x1A, 0x07], { .appendedRar(offset: $0) }),
            ([0x4D, 0x53, 0x43, 0x46], { .cab(offset: $0) }),
        ]
        for (sig, make) in signatures {
            if let i = window.firstRange(of: Data(sig))?.lowerBound {
                return make(overlayOffset + Int64(i - window.startIndex))
            }
        }
        // A zip whose local headers start later still ends with an EOCD record in the tail.
        if tail.range(of: Data([0x50, 0x4B, 0x05, 0x06]), options: .backwards) != nil {
            return .appendedZip(offset: overlayOffset)
        }
        return nil
    }
}
