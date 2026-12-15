import Foundation
@testable import GameCore
import GameImport
import Testing
import TestSupport

@Suite("Archive extraction and safety", .serialized)
struct SafetyTests {
    let extractor = LibArchiveExtractor()

    private struct Extracted { let out: URL, totals: RunningTotals, root: TemporaryGameRoot }
    private func extract(_ fixture: String, hdrcharset: String? = nil) throws -> Extracted {
        let root = try TemporaryGameRoot(name: "x")
        let out = root.url.appending(path: "out")
        let totals = try extractor.extract(Fixtures.url(fixture), to: out, hdrcharset: hdrcharset)
        return Extracted(out: out, totals: totals, root: root)
    }

    /// The extraction trust boundary: anything an untrusted archive could use to write outside the
    /// staging tree, or to fill the disk, fails here before a byte lands.
    @Test("Traversal, absolute paths and symlinks never escape staging; a bomb stops on ratio")
    func safety() async throws {
        for fixture in ["traversal.zip", "absolute.zip"] {
            do {
                _ = try extract(fixture)
                Issue.record("\(fixture) extracted")
            } catch let v as SafetyViolation {
                #expect(v.rule == .invalidPath, Comment(rawValue: fixture))
            } catch { Issue.record("\(fixture): \(error)") }
        }
        // A file name with NEL or LINE SEPARATOR would split the seal manifest's lines.
        for name in ["a\u{2028}b.txt", "c\u{85}d.txt"] {
            #expect(throws: ImportPathError.controlCharacter) { try ImportPathValidator().validate(name) }
        }

        // ZIP64 sizes near 2^62 (153 bytes on disk) are refused at the header, before the disk budget's sums overflow.
        let zip64Root = try TemporaryGameRoot(name: "zip64")
        defer { zip64Root.remove() }
        let zip64 = try zip64Root.file("huge.zip", #require(Data(base64Encoded: Self.zip64Huge)))
        #expect { try extractor.preflight(zip64) } throws: { ($0 as? SafetyViolation)?.rule == .declaredSize }
        #expect { try extractor.extract(zip64, to: zip64Root.url.appending(path: "out")) } throws: {
            ($0 as? SafetyViolation)?.rule == .declaredSize
        }
        #expect(StorageBudget.needed(for: .forArchive(uncompressedSizeHint: 1 << 62)) == .max)

        try sealedSevenZip()

        // Enigma Virtual Box tables are read from the program itself: names, offsets, the format word and aPLib
        // chunks are all the file's claims.
        let evbOut = zip64Root.url.appending(path: "evb")
        func evbRefused(_ data: Data, _ name: String) throws -> Error? {
            do { _ = try EnigmaVBExtractor().extract(zip64Root.file(name, data), sectionOffset: 0, to: evbOut) } catch { return error }
            return nil
        }
        for name in ["..", "..\\escape.txt"] {
            #expect(try (evbRefused(evb(name: name, body: Data("x".utf8)), "t.evb") as? SafetyViolation)?.rule == .invalidPath)
        }
        #expect(try evbRefused(evb(name: "a", body: Data("hello".utf8)).dropLast(3), "short.evb") is ImportFailure)
        #expect(try evbRefused(evb(name: "a", body: Data("x".utf8), format: 2), "v2.evb") is ImportFailure)
        // A chunk table (20 bytes, one 4-byte chunk), then aPLib that keeps copying past the four bytes declared.
        let bomb = Data([20, 0, 0, 0, 0, 0, 0, 0, 4] + [UInt8](repeating: 0, count: 11) + [0x41, 0xD8, 0x03, 0x03])
        #expect(try evbRefused(evb(name: "a", body: bomb, original: 4), "bomb.evb") is ImportFailure)

        try programFrontends(in: zip64Root)

        // RPG Maker installers carry cabinets, which libmspack decodes; their names go through the same validator.
        let cabRoot = try TemporaryGameRoot(name: "cab")
        defer { cabRoot.remove() }
        let cab = cabRoot.url.appending(path: "traversal.cab")
        try cabinet(name: "../escape.txt", payload: Data("out".utf8)).write(to: cab)
        #expect { try CabExtractor().extract(cab, to: cabRoot.url.appending(path: "out")) } throws: {
            ($0 as? SafetyViolation)?.rule == .invalidPath
        }
        #expect(!FileManager.default.fileExists(atPath: cabRoot.url.appending(path: "escape.txt").path(percentEncoded: false)))

        let x = try extract("symlink.tar")
        defer { x.root.remove() }
        let link = x.out.appending(path: "link")
        #expect((try? link.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true)
        #expect(try Data(contentsOf: link.appending(path: "inner.txt")) == Data("trap\n".utf8))
        #expect(x.totals.skipped == 1)
        _ = try PostExtractionAudit.run(root: x.out, totals: x.totals, sourceBytes: nil)

        let bombRoot = try TemporaryGameRoot(name: "bomb")
        defer { bombRoot.remove() }
        let start = Date.now
        var caught: SafetyViolation?
        let growth = try await MemoryAssert.footprintGrowth {
            do { _ = try extractor.extract(Fixtures.url("bomb-ratio.zip"), to: bombRoot.url.appending(path: "out"))
            } catch let v as SafetyViolation { caught = v }
        }
        #expect(caught?.rule == .overallRatio)
        #expect(Date.now.timeIntervalSince(start) < 5)
        #expect(growth < 64 << 20, "footprint grew by \(growth >> 20) MiB")

        // RGSS archives are parsed by the engine in process; a damaged one is refused before it mounts. The XP stub
        // is a truncated download: a valid header, then a name length far past mkxp-z's 512-byte buffer.
        for fixture in ["rgss-xp/Game.rgssad", "rgss-vxace/Game.rgss3a"] {
            #expect(throws: RGSSArchive.Invalid.self, Comment(rawValue: fixture)) { try RGSSArchive.validate(Fixtures.url(fixture)) }
        }
        let good = bombRoot.url.appending(path: "Game.rgssad")
        try rgssad([("Data\\Scripts.rxdata", Data(count: 40)), ("Graphics\\Titles\\Title.png", Data(count: 7))]).write(to: good)
        #expect(try RGSSArchive.validate(good) == 2)

        // Shipped bug: a wrapper with loose files (the official MZ sample: launcher, readme, `gamedata/`) got its root
        // reported relative to the wrapper, so the import pointed at a folder that did not exist.
        let wrapped = bombRoot.url.appending(path: "staged")
        let game = wrapped.appending(path: "Wrapper/gamedata")
        try FileManager.default.createDirectory(at: game, withIntermediateDirectories: true)
        for file in [
            game.appending(path: "index.html"),
            wrapped.appending(path: "Wrapper/Game.exe"),
            wrapped.appending(path: "Wrapper/readme.txt"),
        ] {
            try Data().write(to: file)
        }
        #expect(try GameRootLocator.locate(stagingRoot: wrapped).relativePath == "Wrapper/gamedata")
    }

    /// One stored entry `a.bin` whose ZIP64 extra field declares 2^62 bytes (it holds five).
    private static let zip64Huge = "UEsDBC0AAAAAAAAAAACGphA2//////////8FABQAYS5iaW4BABAAAAAAAAAAAEAFAAAAAAAAAGhlbGxv"
        + "UEsBAi0ALQAAAAAAAAAAAIamEDb//////////wUAFAAAAAAAAAAAAAAAAAAAAGEuYmluAQAQAAAAAAAAAABABQAAAAAAAABQSwUGAAAAAAEAAQBH"
        + "AAAAPAAAAAAA"

    /// Web frontends packed into desktop programs: Electron's ASAR archive and Tauri's table inside the executable.
    private func programFrontends(in root: TemporaryGameRoot) throws {
        /// ASAR headers are parsed whole by Foundation: one over 16 MiB is refused unread, and a tree past the entry cap
        /// stops at the cap instead of being copied out first.
        func asar(_ json: String, declared: Int? = nil) -> Data {
            let n = json.utf8.count, header = declared ?? n
            return [4, header + 8, header + 4, header].reduce(into: Data()) { out, word in
                withUnsafeBytes(of: UInt32(word).littleEndian) { out.append(contentsOf: $0) }
            } + Data(json.utf8)
        }
        let bigHeader = try root.file("big.asar", asar("{}", declared: 17 << 20))
        #expect(throws: ImportFailure.self) { try AsarExtractor.header(of: bigHeader) }
        let nodes = (0 ..< 5).map { "\"f\($0)\":{\"size\":0,\"offset\":\"0\"}" }.joined(separator: ",")
        let crowded = try root.file("crowded.asar", asar("{\"files\":{\(nodes)}}"))
        var fewEntries = SafetyLimits.default
        fewEntries.maxEntries = 2
        #expect { try AsarExtractor(limits: fewEntries).extract(crowded, to: root.url.appending(path: "asar")) } throws: {
            ($0 as? SafetyViolation)?.rule == .entryCount
        }

        // Tauri frontends are read out of the program by its own pointers: a path still goes through the validator, a
        // pointer past its section ends the table, and a few bytes of brotli cannot fill the disk.
        let page = Data("<html></html>".utf8)
        func unpack(
            _ name: String,
            _ files: [(String, Data)],
            badLast: Bool = false,
            limits: SafetyLimits = .default
        ) throws -> RunningTotals? {
            try TauriExtractor(limits: limits).extract(
                root.file(name, tauri(files, badLast: badLast)),
                to: root.url.appending(path: name + ".out")
            )
        }
        #expect { try unpack("escape.exe", [("/index.html", page), ("/../escape.txt", page)]) } throws: {
            ($0 as? SafetyViolation)?.rule == .invalidPath
        }
        #expect(!FileManager.default.fileExists(atPath: root.url.appending(path: "escape.txt").path(percentEncoded: false)))
        #expect(try unpack("bounds.exe", [("/index.html", page), ("/far.js", page)], badLast: true)?.entries == 1)
        var ratioFloor = SafetyLimits.default
        ratioFloor.minBytesForRatioCheck = 1 << 20
        let zeros = try #require(Data(base64Encoded: "n///f/gnAOKxQCD3/g8=")) // 14 bytes of brotli, 8 MiB of zeros
        #expect { try unpack("bomb.exe", [("/index.html", zeros)], limits: ratioFloor) } throws: {
            ($0 as? SafetyViolation)?.rule == .overallRatio
        }
    }

    /// 7-Zip AES with encrypted names (OmniPlay's libarchive patch): the header itself needs the password, a wrong
    /// one says so rather than reading as damage, and the right one gives the file back byte for byte.
    private func sealedSevenZip() throws {
        let sealed = Fixtures.url("encrypted-names.7z")
        // What the synthetic fixture was sealed with: a throwaway test value, never a credential.
        let sealedWith = "omni123"
        for (passphrase, message) in [(nil, "Passphrase required"), ("wrong", "Incorrect passphrase")] {
            #expect { try extractor.preflight(sealed, passphrase: passphrase) } throws: {
                guard case let .entry(_, m)? = $0 as? ExtractionError else { return false }
                return m.contains(message)
            }
        }
        let opened = try TemporaryGameRoot(name: "aes")
        defer { opened.remove() }
        #expect(try extractor.preflight(sealed, passphrase: sealedWith).encrypted)
        _ = try extractor.extract(sealed, to: opened.url, passphrase: sealedWith)
        #expect(try String(contentsOf: opened.url.appending(path: "hello.txt"), encoding: .utf8) == "OmniPlay 7z AES\n")
    }

    /// An Enigma Virtual Box table (format 3, as EVB 9.70 to 11.00 write it) with one file in the default folder.
    private func evb(name: String, body: Data, original: Int? = nil, format: Int = 3) -> Data {
        func u32(_ v: Int) -> Data {
            withUnsafeBytes(of: UInt32(v).littleEndian) { Data($0) }
        }
        func node(_ name: String, count: Int, type: UInt8, tail: Data) -> Data {
            u32(0) + Data(count: 8) + u32(count) + Data(name.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }) + [0, 0, type] + tail
        }
        let nodes = node("%DEFAULT FOLDER%", count: 1, type: 3, tail: Data(count: 25))
            + node(name, count: 0, type: 2, tail: Data(count: 2) + u32(original ?? body.count) + Data(count: 43) + u32(body.count))
        // The table begins on the last byte of the root node, so the root's count is written one byte short.
        let root = u32(nodes.count - 1 + 12) + Data(count: 8) + u32(1)
        return Data("EVB\0".utf8) + Data(count: 12) + u32(1) + u32(format) + Data(count: 40) + root.dropLast() + nodes + body
    }

    /// A PE32+ image with one section holding the paths, the bodies and tauri-codegen's table of (path, bytes) slices.
    /// `badLast` points the last body past the section.
    private func tauri(_ files: [(String, Data)], badLast: Bool = false) -> Data {
        let base: UInt64 = 0x1_4000_0000, rva: UInt64 = 0x1000, headers = 0x200
        var section = Data(), table: [[UInt64]] = []
        for (path, body) in files {
            let key = base + rva + UInt64(section.count)
            section += Data(path.utf8)
            let value = base + rva + UInt64(section.count)
            section += body
            table.append([key, UInt64(path.utf8.count), value, UInt64(body.count)])
        }
        if badLast {
            table[table.count - 1][2] = base + rva + 0x100000
        }
        for word in table.joined() {
            withUnsafeBytes(of: word.littleEndian) { section.append(contentsOf: $0) }
        }
        var pe = Data(count: headers)
        func put(_ value: some FixedWidthInteger, at offset: Int) {
            withUnsafeBytes(of: value.littleEndian) { pe.replaceSubrange(offset ..< offset + $0.count, with: $0) }
        }
        put(UInt16(0x5A4D), at: 0); put(UInt32(64), at: 0x3C); put(UInt32(0x4550), at: 64)
        put(UInt16(0x8664), at: 68); put(UInt16(1), at: 70); put(UInt16(240), at: 84) // machine, one section, optional size
        put(UInt16(0x20B), at: 88); put(base, at: 112) // PE32+, image base
        for (field, value) in [(8, section.count), (12, Int(rva)), (16, section.count), (20, headers)] {
            put(UInt32(value), at: 328 + field) // virtual size, address, raw size, raw offset
        }
        return pe + section
    }

    /// A one-file, uncompressed Microsoft cabinet (MS-CAB: header, folder, file, one data block without checksum).
    private func cabinet(name: String, payload: Data) -> Data {
        var out = Data()
        func u32(_ v: Int) {
            withUnsafeBytes(of: UInt32(v).littleEndian) { out.append(contentsOf: $0) }
        }
        func u16(_ v: Int) {
            withUnsafeBytes(of: UInt16(v).littleEndian) { out.append(contentsOf: $0) }
        }
        let fileEntry = 16 + name.utf8.count + 1
        let dataStart = 36 + 8 + fileEntry
        out.append(contentsOf: "MSCF".utf8)
        u32(0); u32(dataStart + 8 + payload.count); u32(0); u32(36 + 8); u32(0)
        out.append(contentsOf: [3, 1]) // version 1.3
        u16(1); u16(1); u16(0); u16(0); u16(0) // folders, files, flags, set id, cabinet index
        u32(dataStart); u16(1); u16(0) // folder: first data block, one block, no compression
        u32(payload.count); u32(0); u16(0); u16(0x5821); u16(0); u16(0x20) // file: size, offset, folder, date, time, attribs
        out.append(contentsOf: name.utf8); out.append(0)
        u32(0); u16(payload.count); u16(payload.count) // data block: no checksum
        out.append(payload)
        return out
    }

    /// A version 1 archive as RPG Maker XP writes it (the payload stays unencrypted; only the table matters here).
    private func rgssad(_ files: [(String, Data)]) -> Data {
        var out = Data("RGSSAD\0\u{1}".utf8)
        var key: UInt32 = 0xDEAD_CAFE
        func next() -> UInt32 {
            defer { key = key &* 7 &+ 3 }
            return key
        }
        func word(_ value: UInt32) {
            withUnsafeBytes(of: value.littleEndian) { out.append(contentsOf: $0) }
        }
        for (name, payload) in files {
            word(UInt32(name.utf8.count) ^ next())
            for byte in name.utf8 {
                out.append(byte ^ UInt8(truncatingIfNeeded: next()))
            }
            word(UInt32(payload.count) ^ next())
            out.append(payload)
        }
        return out
    }

    @Test("SWF sniffing, Flash Projector PE tail, long-comment ZIP preflight, and truncated ZIP rejection")
    func flashAndZipFixes() throws {
        // 1. SWF magic bytes (FWS, CWS, ZWS) and invalid rejections.
        #expect(ContainerSniffer.identify(header: Data([0x46, 0x57, 0x53, 15, 0x20, 0, 0, 0])) == .swf)
        #expect(ContainerSniffer.identify(header: Data([0x43, 0x57, 0x53, 15, 0x9F, 0xA8, 0x28, 0x02])) == .swf)
        #expect(ContainerSniffer.identify(header: Data([0x5A, 0x57, 0x53, 14, 0x10, 0, 0, 0])) == .swf)
        #expect(ContainerSniffer.identify(header: Data([0x43, 0x57, 0x53, 0, 0x10, 0, 0, 0])) == .unknown)
        #expect(ContainerSniffer.identify(header: Data([0x43, 0x57, 0x53, 15, 0x04, 0, 0, 0])) == .unknown)

        // 2. GameRootLocator locates a folder holding an .swf.
        let swfRoot = try TemporaryGameRoot(name: "swf-root")
        defer { swfRoot.remove() }
        _ = try swfRoot.file("sub/game.swf", Data([0x46, 0x57, 0x53, 10, 0x10, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]))
        let located = try GameRootLocator.locate(stagingRoot: swfRoot.url)
        #expect(located.relativePath == "sub")

        // 3. PEOverlayScanner unwraps Flash Projector .exe (56 34 12 FA + u32 LE size).
        let projRoot = try TemporaryGameRoot(name: "flash-proj")
        defer { projRoot.remove() }
        var exe = Data(repeating: 0, count: 0x200)
        exe[0] = 0x4D; exe[1] = 0x5A // MZ
        exe[0x3C] = 0x80 // e_lfanew = 0x80
        exe[0x80] = 0x50; exe[0x81] = 0x45 // PE\0\0
        exe[0x84] = 0x4C; exe[0x85] = 0x01 // x86
        exe[0x80 + 24 + 60] = 0x00; exe[0x80 + 24 + 61] = 0x02 // sizeOfHeaders = 0x200
        let swfPayload = Data([0x43, 0x57, 0x53, 15, 0x40, 0, 0, 0, 0x78, 0x9C, 0x03, 0x00, 0x00, 0x00, 0x00, 0x01])
        exe.append(swfPayload)
        exe.append(contentsOf: [0x56, 0x34, 0x12, 0xFA])
        withUnsafeBytes(of: UInt32(swfPayload.count).littleEndian) { exe.append(contentsOf: $0) }
        let exeURL = try projRoot.file("projector.exe", exe)
        let scanned = try PEOverlayScanner.scan(exeURL)
        #expect(scanned?.kind == .flashSWF(offset: 0x200, size: Int64(swfPayload.count)))

        // 4. Valid ZIP with a 20 KiB EOCD comment (> libarchive's 16 KiB seekable window) succeeds via ParallelZipExtractor.
        let zipRoot = try TemporaryGameRoot(name: "long-comment-zip")
        defer { zipRoot.remove() }
        let body = Data("hello flash".utf8)
        let crc = UInt32(0x98F3_5FC5) // crc32("hello flash")
        let name = Data("hello.txt".utf8)
        var zip = Data()
        func append16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { zip.append(contentsOf: $0) } }
        func append32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { zip.append(contentsOf: $0) } }
        // Local file header (stored)
        append32(0x0403_4B50); append16(20); append16(0x0800); append16(0); append16(0); append16(0)
        append32(crc); append32(UInt32(body.count)); append32(UInt32(body.count))
        append16(UInt16(name.count)); append16(0); zip.append(name); zip.append(body)
        let cdOffset = UInt32(zip.count)
        // Central directory entry
        append32(0x0201_4B50); append16(20); append16(20); append16(0x0800); append16(0); append16(0); append16(0)
        append32(crc); append32(UInt32(body.count)); append32(UInt32(body.count))
        append16(UInt16(name.count)); append16(0); append16(0); append16(0); append16(0); append32(0); append32(0)
        zip.append(name)
        let cdSize = UInt32(zip.count) - cdOffset
        let comment = Data(repeating: 0x20, count: 20_000)
        // EOCD with 20 KiB comment
        append32(0x0605_4B50); append16(0); append16(0); append16(1); append16(1)
        append32(cdSize); append32(cdOffset); append16(UInt16(comment.count)); zip.append(comment)

        let longCommentURL = try zipRoot.file("long-comment.zip", zip)
        let pre = try extractor.preflight(longCommentURL)
        #expect(pre.entries == 1)
        #expect(pre.declaredBytes == Int64(body.count))
        let outDir = zipRoot.url.appending(path: "out")
        let totals = try extractor.extract(longCommentURL, to: outDir)
        #expect(totals.writtenBytes == Int64(body.count))

        // 5. Truncated ZIP (cut off before entry body completes) throws ExtractionError.entry cleanly.
        let truncatedURL = try zipRoot.file("truncated.zip", zip.prefix(35))
        #expect { try extractor.preflight(truncatedURL) } throws: { error in
            if case .entry = error as? ExtractionError { return true }
            return false
        }
    }
}
