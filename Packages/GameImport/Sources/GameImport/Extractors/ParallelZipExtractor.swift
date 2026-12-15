import Compression
import Darwin
import Diagnostics
import Foundation
import GameCore
import Synchronization
import zlib

/// Multi-threaded central-directory ZIP extractor using `pread(2)` + Apple hardware-accelerated raw Deflate
/// (`COMPRESSION_ZLIB`) with CRC-32 verification and full `EntryValidator`/`SafetyLimits` parity.
/// Returns `nil` for non-ZIP, encrypted, non-UTF-8/non-ASCII, multi-disk, or unsupported compression methods so
/// `LibArchiveExtractor` handles them cleanly.
enum ParallelZipExtractor {
    private static let eocdSig: UInt32 = 0x0605_4B50
    private static let zip64LocatorSig: UInt32 = 0x0706_4B50
    private static let zip64EocdSig: UInt32 = 0x0606_4B50
    private static let cdSig: UInt32 = 0x0201_4B50
    private static let lfhSig: UInt32 = 0x0403_4B50

    private struct WorkItem: Sendable {
        let relPath: String
        let lfhOffset: Int64
        let compressedSize: Int64
        let uncompressedSize: Int64
        let method: UInt16
        let expectedCRC: UInt32
        let mtime: time_t
    }

    static func tryPreflight(_ url: URL, limits: SafetyLimits) throws -> ArchivePreflight? {
        let fd = Darwin.open(url.path(percentEncoded: false), O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else { return nil }
        let fileSize = Int64(st.st_size)
        guard fileSize >= 22 else { return nil }

        var magic = [UInt8](repeating: 0, count: 4)
        guard readExact(fd: fd, offset: 0, into: &magic, count: 4),
              magic[0] == 0x50, magic[1] == 0x4B,
              (magic[2] == 0x03 && magic[3] == 0x04) || (magic[2] == 0x05 && magic[3] == 0x06) else {
            return nil
        }

        guard let cd = parseCentralDirectoryLocation(fd: fd, fileSize: fileSize) else {
            return nil
        }
        if cd.entryCount == 0, cd.size == 0 {
            return ArchivePreflight()
        }
        guard cd.size > 0, cd.size <= 128 << 20, cd.offset >= 0,
              let cdEnd = checkedAdd(cd.offset, cd.size), cdEnd <= fileSize else {
            return nil
        }

        var cdData = Data(count: Int(cd.size))
        let cdReadOK = cdData.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            return readExactRaw(fd: fd, offset: cd.offset, into: base, count: Int(cd.size))
        }
        guard cdReadOK else { return nil }

        return try cdData.withUnsafeBytes { raw in
            try preflightCentralDirectory(raw: raw, limits: limits)
        }
    }

    static func tryExtract(
        _ url: URL,
        to destination: URL,
        limits: SafetyLimits,
        progress: (@Sendable (Int64, String) -> Void)?
    ) throws -> RunningTotals? {
        let fd = Darwin.open(url.path(percentEncoded: false), O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else { return nil }
        let fileSize = Int64(st.st_size)
        guard fileSize >= 22 else { return nil }

        // Quick magic sniff: standard ZIP starts with PK\x03\x04 (or empty ZIP PK\x05\x06).
        var magic = [UInt8](repeating: 0, count: 4)
        guard readExact(fd: fd, offset: 0, into: &magic, count: 4),
              magic[0] == 0x50, magic[1] == 0x4B,
              (magic[2] == 0x03 && magic[3] == 0x04) else {
            return nil
        }

        guard let cd = parseCentralDirectoryLocation(fd: fd, fileSize: fileSize) else {
            return nil
        }
        // Cap CD read to 128 MiB so an adversarial archive cannot allocate huge memory.
        guard cd.size > 0, cd.size <= 128 << 20, cd.offset >= 0,
              let cdEnd = checkedAdd(cd.offset, cd.size), cdEnd <= fileSize else {
            return nil
        }
        guard cd.entryCount >= 4 else { return nil }

        var cdData = Data(count: Int(cd.size))
        let cdReadOK = cdData.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            return readExactRaw(fd: fd, offset: cd.offset, into: base, count: Int(cd.size))
        }
        guard cdReadOK else { return nil }

        // Parse and validate every CD entry sequentially so EntryValidator rules and first-wins duplicate
        // semantics match LibArchiveExtractor identically.
        guard let plan = try cdData.withUnsafeBytes({ raw in
            try parseCentralDirectory(raw: raw, limits: limits, expectedCount: Int(cd.entryCount))
        }) else {
            return nil
        }
        let dirs = plan.dirs
        let work = plan.work
        let baseTotals = plan.totals
        let validator = EntryValidator(limits: limits)

        // Pre-create all directories once on the coordinator thread so workers never race on mkdir.
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        for dir in dirs.sorted() {
            try fm.createDirectory(at: destination.appending(path: dir), withIntermediateDirectories: true)
        }

        // Extract files in parallel across up to 4 workers using shared pread fd + per-worker buffers.
        let workerCount = min(4, max(1, ProcessInfo.processInfo.activeProcessorCount))
        let state = Mutex<(nextIndex: Int, written: Int64, error: Error?)>((0, 0, nil))
        let sourceBytes = fileSize
        let items = work

        DispatchQueue.concurrentPerform(iterations: min(workerCount, max(1, items.count))) { _ in
            let ioChunk = 256 << 10
            let inBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: ioChunk)
            let outBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: ioChunk)
            defer {
                inBuf.deallocate()
                outBuf.deallocate()
            }

            while true {
                if Task.isCancelled {
                    state.withLock { if $0.error == nil { $0.error = CancellationError() } }
                    return
                }
                let idx: Int? = state.withLock { s in
                    guard s.error == nil, s.nextIndex < items.count else { return nil }
                    let i = s.nextIndex
                    s.nextIndex += 1
                    return i
                }
                guard let idx else { return }
                let item = items[idx]
                do {
                    try extractOne(
                        fd: fd,
                        fileSize: fileSize,
                        item: item,
                        destination: destination,
                        inBuf: inBuf,
                        outBuf: outBuf,
                        bufSize: ioChunk
                    ) { delta in
                        let checkErr: Error? = state.withLock { s in
                            guard s.error == nil else { return s.error }
                            s.written += delta
                            var running = baseTotals
                            running.writtenBytes = s.written
                            if let v = validator.checkWritten(running, sourceBytes: sourceBytes) {
                                s.error = v
                                return v
                            }
                            return nil
                        }
                        if let checkErr { throw checkErr }
                        if let progress {
                            let current = state.withLock(\.written)
                            progress(current, item.relPath)
                        }
                    }
                } catch {
                    state.withLock { if $0.error == nil { $0.error = error } }
                    return
                }
            }
        }

        let finalState = state.withLock { $0 }
        if let err = finalState.error {
            throw err
        }
        var totals = baseTotals
        totals.writtenBytes = finalState.written
        return totals
    }

    private static func extractOne(
        fd: Int32,
        fileSize: Int64,
        item: WorkItem,
        destination: URL,
        inBuf: UnsafeMutablePointer<UInt8>,
        outBuf: UnsafeMutablePointer<UInt8>,
        bufSize: Int,
        onBytes: (Int64) throws -> Void
    ) throws {
        var lfh = [UInt8](repeating: 0, count: 30)
        guard item.lfhOffset + 30 <= fileSize,
              readExact(fd: fd, offset: item.lfhOffset, into: &lfh, count: 30) else {
            throw ExtractionError.entry(path: item.relPath, message: "truncated ZIP local header")
        }
        let sig = lfh.withUnsafeBytes { loadLE32($0, 0) }
        guard sig == lfhSig else {
            throw ExtractionError.entry(path: item.relPath, message: "invalid ZIP local header")
        }
        let nameLen = lfh.withUnsafeBytes { Int(loadLE16($0, 26)) }
        let extraLen = lfh.withUnsafeBytes { Int(loadLE16($0, 28)) }
        guard let dataStart = checkedAdd(item.lfhOffset, 30 + Int64(nameLen) + Int64(extraLen)),
              let dataEnd = checkedAdd(dataStart, item.compressedSize),
              dataEnd <= fileSize else {
            throw ExtractionError.entry(path: item.relPath, message: "truncated ZIP entry body")
        }

        let target = destination.appending(path: item.relPath)
        let targetPath = target.path(percentEncoded: false)
        let outFD = Darwin.open(targetPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
        guard outFD >= 0 else {
            throw ExtractionError.write(path: item.relPath, errno: errno)
        }
        defer { Darwin.close(outFD) }

        var crc: uLong = crc32(0, nil, 0)
        var totalWritten: Int64 = 0

        if item.method == 0 {
            // Stored (uncompressed)
            guard item.compressedSize == item.uncompressedSize else {
                throw SafetyViolation(rule: .sizeMismatch, entryPath: item.relPath, detail: "stored size mismatch")
            }
            var offset = dataStart
            var remaining = item.compressedSize
            while remaining > 0 {
                if Task.isCancelled { throw CancellationError() }
                let want = Int(min(Int64(bufSize), remaining))
                guard readExactRaw(fd: fd, offset: offset, into: inBuf, count: want) else {
                    throw ExtractionError.entry(path: item.relPath, message: "unexpected EOF")
                }
                crc = crc32(crc, inBuf, uInt(want))
                try writeAll(fd: outFD, ptr: inBuf, count: want, path: item.relPath, target: target, declared: item.uncompressedSize)
                offset += Int64(want)
                remaining -= Int64(want)
                totalWritten += Int64(want)
                try onBytes(Int64(want))
            }
        } else {
            // Raw Deflate (method 8) via Apple Compression (COMPRESSION_ZLIB is raw RFC 1951 deflate).
            var stream = compression_stream(
                dst_ptr: outBuf,
                dst_size: bufSize,
                src_ptr: inBuf,
                src_size: 0,
                state: nil
            )
            guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
                throw ExtractionError.entry(path: item.relPath, message: "deflate init failed")
            }
            defer { compression_stream_destroy(&stream) }

            var offset = dataStart
            var remaining = item.compressedSize
            var finished = false

            while !finished {
                if Task.isCancelled { throw CancellationError() }
                if stream.src_size == 0, remaining > 0 {
                    let want = Int(min(Int64(bufSize), remaining))
                    guard readExactRaw(fd: fd, offset: offset, into: inBuf, count: want) else {
                        throw ExtractionError.entry(path: item.relPath, message: "unexpected EOF in deflate stream")
                    }
                    stream.src_ptr = UnsafePointer(inBuf)
                    stream.src_size = want
                    offset += Int64(want)
                    remaining -= Int64(want)
                }

                stream.dst_ptr = outBuf
                stream.dst_size = bufSize
                let flags = remaining == 0 ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
                let status = compression_stream_process(&stream, flags)
                let produced = bufSize - stream.dst_size
                if produced > 0 {
                    if totalWritten + Int64(produced) > item.uncompressedSize {
                        throw SafetyViolation(
                            rule: .sizeMismatch,
                            entryPath: item.relPath,
                            detail: "entry writes past its declared \(item.uncompressedSize) bytes"
                        )
                    }
                    crc = crc32(crc, outBuf, uInt(produced))
                    try writeAll(fd: outFD, ptr: outBuf, count: produced, path: item.relPath, target: target, declared: item.uncompressedSize)
                    totalWritten += Int64(produced)
                    try onBytes(Int64(produced))
                }
                switch status {
                case COMPRESSION_STATUS_END:
                    finished = true
                case COMPRESSION_STATUS_OK:
                    if produced == 0 && stream.src_size == 0 && remaining == 0 {
                        throw ExtractionError.entry(path: item.relPath, message: "truncated deflate stream")
                    }
                default:
                    throw ExtractionError.entry(path: item.relPath, message: "corrupt deflate stream")
                }
            }
        }

        guard totalWritten == item.uncompressedSize else {
            throw SafetyViolation(
                rule: .sizeMismatch,
                entryPath: item.relPath,
                detail: "entry wrote \(totalWritten) of \(item.uncompressedSize) bytes"
            )
        }
        guard UInt32(crc & 0xFFFF_FFFF) == item.expectedCRC else {
            throw ExtractionError.entry(path: item.relPath, message: "CRC-32 mismatch")
        }
        if item.mtime > 0 {
            var tv = [timeval(tv_sec: item.mtime, tv_usec: 0), timeval(tv_sec: item.mtime, tv_usec: 0)]
            futimes(outFD, &tv)
        }
    }

    private static func writeAll(
        fd: Int32,
        ptr: UnsafePointer<UInt8>,
        count: Int,
        path: String,
        target: URL,
        declared: Int64
    ) throws {
        var done = 0
        while done < count {
            let n = Darwin.write(fd, ptr.advanced(by: done), count - done)
            if n < 0 {
                if errno == EINTR { continue }
                throw errno == ENOSPC ? StorageError.insufficientSpace(
                    required: declared,
                    available: (try? VolumeSpace.available(at: target)) ?? 0,
                    reason: "extract \(path)"
                ) : ExtractionError.write(path: path, errno: errno)
            }
            done += n
        }
    }

    private struct CentralDirectory {
        let offset: Int64
        let size: Int64
        let entryCount: UInt64
    }

    private static func parseCentralDirectoryLocation(fd: Int32, fileSize: Int64) -> CentralDirectory? {
        let tailLen = Int(min(fileSize, 65557))
        let tailStart = fileSize - Int64(tailLen)
        var tail = [UInt8](repeating: 0, count: tailLen)
        guard readExact(fd: fd, offset: tailStart, into: &tail, count: tailLen) else { return nil }

        return tail.withUnsafeBytes { raw in
            var eocdPos: Int?
            for i in stride(from: tailLen - 22, through: 0, by: -1) {
                if loadLE32(raw, i) == eocdSig {
                    let commentLen = Int(loadLE16(raw, i + 20))
                    if i + 22 + commentLen == tailLen {
                        eocdPos = i
                        break
                    }
                }
            }
            guard let pos = eocdPos else { return nil }
            let disk = loadLE16(raw, pos + 4)
            let cdDisk = loadLE16(raw, pos + 6)
            guard disk == 0, cdDisk == 0 else { return nil }

            let count16 = loadLE16(raw, pos + 10)
            let cdSize32 = loadLE32(raw, pos + 12)
            let cdOffset32 = loadLE32(raw, pos + 16)

            if count16 == 0xFFFF || cdSize32 == 0xFFFF_FFFF || cdOffset32 == 0xFFFF_FFFF {
                // ZIP64 EOCD locator sits 20 bytes before EOCD.
                let locOffset = tailStart + Int64(pos) - 20
                guard locOffset >= 0 else { return nil }
                var loc = [UInt8](repeating: 0, count: 20)
                guard readExact(fd: fd, offset: locOffset, into: &loc, count: 20) else { return nil }
                let (locSig, z64Offset, totalDisks) = loc.withUnsafeBytes {
                    (loadLE32($0, 0), loadLE64($0, 8), loadLE32($0, 16))
                }
                guard locSig == zip64LocatorSig, totalDisks <= 1, z64Offset <= UInt64(fileSize) else { return nil }
                var z64 = [UInt8](repeating: 0, count: 56)
                guard readExact(fd: fd, offset: Int64(z64Offset), into: &z64, count: 56) else { return nil }
                return z64.withUnsafeBytes { b in
                    guard loadLE32(b, 0) == zip64EocdSig, loadLE32(b, 16) == 0, loadLE32(b, 20) == 0 else { return nil }
                    let entries = loadLE64(b, 32)
                    let size = loadLE64(b, 40)
                    let offset = loadLE64(b, 48)
                    guard size <= UInt64(Int64.max), offset <= UInt64(Int64.max) else { return nil }
                    return CentralDirectory(offset: Int64(offset), size: Int64(size), entryCount: entries)
                }
            }
            return CentralDirectory(offset: Int64(cdOffset32), size: Int64(cdSize32), entryCount: UInt64(count16))
        }
    }

    private static func readExact(fd: Int32, offset: Int64, into buf: inout [UInt8], count: Int) -> Bool {
        buf.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return false }
            return readExactRaw(fd: fd, offset: offset, into: base, count: count)
        }
    }

    private static func readExactRaw(fd: Int32, offset: Int64, into ptr: UnsafeMutableRawPointer, count: Int) -> Bool {
        var done = 0
        while done < count {
            let n = Darwin.pread(fd, ptr.advanced(by: done), count - done, off_t(offset + Int64(done)))
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            if n == 0 { return false }
            done += n
        }
        return true
    }

    @inline(__always)
    private static func loadLE16(_ raw: UnsafeRawBufferPointer, _ offset: Int) -> UInt16 {
        UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
    }

    @inline(__always)
    private static func loadLE32(_ raw: UnsafeRawBufferPointer, _ offset: Int) -> UInt32 {
        UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
    }

    @inline(__always)
    private static func loadLE64(_ raw: UnsafeRawBufferPointer, _ offset: Int) -> UInt64 {
        UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
    }

    private struct ParsedCDEntry {
        let header: ArchiveEntryHeader
        let lfhOffset: Int64
        let compressedSize: Int64
        let uncompressedSize: Int64
        let method: UInt16
        let crc: UInt32
        let mtime: time_t
        let nextPos: Int
    }

    private static func decodeEntryName(_ raw: UnsafeRawBufferPointer, offset: Int, length: Int, isUTF8Flag: Bool) -> String? {
        guard let base = raw.baseAddress else { return nil }
        let bytes = UnsafeBufferPointer(start: base.advanced(by: offset).assumingMemoryBound(to: UInt8.self), count: length)
        if !isUTF8Flag {
            for b in bytes where b >= 0x80 { return nil }
        }
        return String(bytes: bytes, encoding: .utf8)
    }

    private static func parseOneCDEntry(_ raw: UnsafeRawBufferPointer, at pos: Int) throws -> ParsedCDEntry? {
        let len = raw.count
        guard pos + 46 <= len else { return nil }
        let sig = loadLE32(raw, pos)
        guard sig == cdSig else { return nil }

        let versionMadeBy = loadLE16(raw, pos + 4)
        let flags = loadLE16(raw, pos + 8)
        let method = loadLE16(raw, pos + 10)
        let dosTime = loadLE16(raw, pos + 12)
        let dosDate = loadLE16(raw, pos + 14)
        let crc = loadLE32(raw, pos + 16)
        var compSize = UInt64(loadLE32(raw, pos + 20))
        var uncompSize = UInt64(loadLE32(raw, pos + 24))
        let nameLen = Int(loadLE16(raw, pos + 28))
        let extraLen = Int(loadLE16(raw, pos + 30))
        let commentLen = Int(loadLE16(raw, pos + 32))
        let extAttr = loadLE32(raw, pos + 38)
        var lfhOffset = UInt64(loadLE32(raw, pos + 42))

        let headerEnd = pos + 46 + nameLen + extraLen + commentLen
        guard headerEnd <= len else { return nil }

        // Fall back to libarchive for encrypted or non-Store/Deflate entries.
        guard (flags & 1) == 0, method == 0 || method == 8 else { return nil }

        guard let rawPath = decodeEntryName(raw, offset: pos + 46, length: nameLen, isUTF8Flag: (flags & 0x0800) != 0) else {
            return nil
        }

        // Resolve ZIP64 extra fields when any 32-bit field is saturated.
        if uncompSize == 0xFFFF_FFFF || compSize == 0xFFFF_FFFF || lfhOffset == 0xFFFF_FFFF {
            var epos = pos + 46 + nameLen
            let eend = epos + extraLen
            while epos + 4 <= eend {
                let tag = loadLE16(raw, epos)
                let size = Int(loadLE16(raw, epos + 2))
                epos += 4
                guard epos + size <= eend else { return nil }
                if tag == 0x0001 {
                    var cursor = epos
                    if uncompSize == 0xFFFF_FFFF {
                        guard cursor + 8 <= epos + size else { return nil }
                        uncompSize = loadLE64(raw, cursor); cursor += 8
                    }
                    if compSize == 0xFFFF_FFFF {
                        guard cursor + 8 <= epos + size else { return nil }
                        compSize = loadLE64(raw, cursor); cursor += 8
                    }
                    if lfhOffset == 0xFFFF_FFFF {
                        guard cursor + 8 <= epos + size else { return nil }
                        lfhOffset = loadLE64(raw, cursor); cursor += 8
                    }
                    break
                }
                epos += size
            }
            if uncompSize == 0xFFFF_FFFF || compSize == 0xFFFF_FFFF || lfhOffset == 0xFFFF_FFFF {
                return nil
            }
        }

        guard uncompSize <= UInt64(Int64.max), compSize <= UInt64(Int64.max), lfhOffset <= UInt64(Int64.max) else {
            throw SafetyViolation(rule: .declaredSize, entryPath: rawPath, detail: "ZIP64 size out of range")
        }

        let isUnix = (versionMadeBy >> 8) == 3
        let unixMode = mode_t((extAttr >> 16) & 0xFFFF)
        let kind: ArchiveEntryHeader.Kind
        if isUnix, (unixMode & S_IFMT) == S_IFLNK {
            kind = .symlink
        } else if rawPath.hasSuffix("/") || (isUnix && (unixMode & S_IFMT) == S_IFDIR) {
            kind = .directory
        } else if isUnix, (unixMode & S_IFMT) != 0, (unixMode & S_IFMT) != S_IFREG {
            kind = .other
        } else {
            kind = .file
        }

        let header = ArchiveEntryHeader(
            path: rawPath,
            kind: kind,
            declaredSize: kind == .directory ? nil : Int64(uncompSize),
            compressedSize: kind == .directory ? nil : Int64(compSize)
        )
        return ParsedCDEntry(
            header: header,
            lfhOffset: Int64(lfhOffset),
            compressedSize: Int64(compSize),
            uncompressedSize: Int64(uncompSize),
            method: method,
            crc: crc,
            mtime: dosDateTimeToUnix(date: dosDate, time: dosTime),
            nextPos: headerEnd
        )
    }

    private static func checkedAdd(_ lhs: Int64, _ rhs: Int64) -> Int64? {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? nil : sum
    }

    private static func preflightCentralDirectory(
        raw: UnsafeRawBufferPointer,
        limits: SafetyLimits
    ) throws -> ArchivePreflight? {
        var result = ArchivePreflight()
        var pos = 0
        let len = raw.count
        while pos + 46 <= len {
            try Task.checkCancellation()
            guard let parsed = try parseOneCDEntry(raw, at: pos) else { return nil }
            result.entries += 1
            if result.entries > limits.maxEntries {
                throw SafetyViolation(rule: .entryCount, detail: "more than \(limits.maxEntries) entries")
            }
            if let size = parsed.header.declaredSize {
                guard size >= 0, size <= Int64(clamping: limits.maxUncompressedBytes) - result.declaredBytes else {
                    throw SafetyViolation(
                        rule: .declaredSize,
                        detail: "declared total exceeds \(limits.maxUncompressedBytes) bytes"
                    )
                }
                result.declaredBytes += size
            }
            if parsed.header.kind == .symlink || parsed.header.kind == .hardlink, result.links.count < 10 {
                result.links.append(parsed.header.path)
            }
            pos = parsed.nextPos
        }
        guard pos == len else { return nil }
        return result
    }

    private static func parseCentralDirectory(
        raw: UnsafeRawBufferPointer,
        limits: SafetyLimits,
        expectedCount: Int
    ) throws -> (totals: RunningTotals, dirs: Set<String>, work: [WorkItem])? {
        let validator = EntryValidator(limits: limits)
        var totals = RunningTotals()
        var dirs = Set<String>()
        var seenFiles = Set<String>()
        var work: [WorkItem] = []
        work.reserveCapacity(min(expectedCount, limits.maxEntries))

        var pos = 0
        let len = raw.count
        while pos + 46 <= len {
            try Task.checkCancellation()
            guard let parsed = try parseOneCDEntry(raw, at: pos) else { return nil }
            let decision = validator.validate(parsed.header, running: &totals)
            switch decision {
            case let .reject(v): throw v
            case .skip: break
            case let .extract(rel):
                if parsed.header.kind == .directory {
                    dirs.insert(rel)
                } else if !seenFiles.insert(rel).inserted {
                    OPLog.log(.importer, .default, "duplicate entry \(rel): keeping the first")
                    totals.declaredBytes -= parsed.uncompressedSize
                    totals.skipped += 1
                } else {
                    if let slash = rel.lastIndex(of: "/") {
                        dirs.insert(String(rel[..<slash]))
                    }
                    work.append(WorkItem(
                        relPath: rel,
                        lfhOffset: parsed.lfhOffset,
                        compressedSize: parsed.compressedSize,
                        uncompressedSize: parsed.uncompressedSize,
                        method: parsed.method,
                        expectedCRC: parsed.crc,
                        mtime: parsed.mtime
                    ))
                }
            }
            pos = parsed.nextPos
        }
        return (totals, dirs, work)
    }

    private static func dosDateTimeToUnix(date: UInt16, time: UInt16) -> time_t {
        guard date != 0 else { return 0 }
        var tm = Darwin.tm()
        tm.tm_year = Int32(((date >> 9) & 0x7F) + 80)
        tm.tm_mon = Int32(((date >> 5) & 0x0F)) - 1
        tm.tm_mday = Int32(date & 0x1F)
        tm.tm_hour = Int32((time >> 11) & 0x1F)
        tm.tm_min = Int32((time >> 5) & 0x3F)
        tm.tm_sec = Int32((time & 0x1F) * 2)
        return timegm(&tm)
    }
}
