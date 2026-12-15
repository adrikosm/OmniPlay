import Diagnostics
import Foundation
import GameCore
import GameDetection
import GameImport
import GameStore
import OverlayVFS
import RuntimeCore
import Synchronization

extension ImportPipeline {
    // MARK: Archives

    func extractArchive(
        _ url: URL,
        to stagedRoot: URL,
        txn: ImportTransaction,
        offset: Int64 = 0,
        passphrase: String? = nil
    ) async throws -> RunningTotals {
        if offset == 0 {
            let kind = try ContainerSniffer.identify(url)
            if kind == .rar4 || kind == .rar5 {
                return try await extractRar(url, to: stagedRoot, txn: txn, passphrase: passphrase)
            }
            if kind == .cab {
                return try await extractCab(url, to: stagedRoot, txn: txn)
            }
        }
        let extractor = LibArchiveExtractor(limits: limits)
        let hdrcharset: String?, pre: ArchivePreflight
        do {
            if offset == 0 {
                (hdrcharset, pre) = try NameDecoder.preflight(url, extractor: extractor, passphrase: passphrase)
            } else {
                hdrcharset = nil
                pre = try extractor.preflight(url, offset: offset, passphrase: passphrase)
            }
        } catch let v as SafetyViolation {
            throw ImportFailure.safetyViolation(v)
        } catch let ExtractionError.entry(_, m) where m.localizedCaseInsensitiveContains("passphrase") {
            // A 7z with encrypted file names cannot even be listed without the password.
            throw passphrase == nil ? ImportFailure.passwordRequired : ImportFailure.passwordIncorrect
        } catch let e as ExtractionError {
            throw Self.failure(e)
        }
        if pre.encrypted, passphrase == nil {
            throw ImportFailure.passwordRequired
        }
        let hint = pre.sizesKnown ? pre.declaredBytes : (fileSize(url) ?? 0) * 4
        try StorageBudget.require(.forArchive(uncompressedSizeHint: hint), at: paths.root)
        let total: Int64? = pre.sizesKnown ? pre.declaredBytes : nil
        await txn.transition(to: .extracting(.init(completedBytes: 0, totalBytes: total)))
        let reporter = ProgressReporter(txn: txn, total: total)
        do {
            return try extractor
                .extract(url, to: stagedRoot, passphrase: passphrase, hdrcharset: hdrcharset, offset: offset) { done, item in
                    reporter.report(
                        done,
                        item
                    )
                }
        } catch let v as SafetyViolation {
            throw ImportFailure.safetyViolation(v)
        } catch let e as ExtractionError {
            // libarchive reports a wrong password per entry ("Incorrect passphrase"); the player gets to try again.
            if case let .entry(_, m) = e, pre.encrypted, m.localizedCaseInsensitiveContains("passphrase") {
                throw ImportFailure.passwordIncorrect
            }
            throw Self.failure(e)
        }
    }

    /// An extractor's error as the row shows it: the entry and a plain reason, not the enum's debug form.
    static func failure(_ e: ExtractionError) -> ImportFailure {
        switch e {
        case let .open(m): .unreadableSource(m)
        case let .entry(path, m), let .unsupportedCompression(path, m): .extractionFailed(entry: path, underlying: m)
        case let .write(path, errno): .extractionFailed(entry: path, underlying: String(cString: strerror(errno)))
        }
    }

    // MARK: Folders

    func extractCab(_ url: URL, to destination: URL, txn: ImportTransaction) async throws -> RunningTotals {
        let extractor = CabExtractor(limits: limits)
        do {
            let pre = try extractor.preflight(url)
            try StorageBudget.require(.forArchive(uncompressedSizeHint: pre.declaredBytes), at: paths.root)
            await txn.transition(to: .extracting(.init(completedBytes: 0, totalBytes: pre.declaredBytes)))
            let reporter = ProgressReporter(txn: txn, total: pre.declaredBytes)
            return try extractor.extract(url, to: destination) { done, item in reporter.report(done, item) }
        } catch let error as SafetyViolation {
            throw ImportFailure.safetyViolation(error)
        } catch let error as ExtractionError {
            throw Self.failure(error)
        }
    }

    func extractRar(_ url: URL, to destination: URL, txn: ImportTransaction, passphrase: String?) async throws -> RunningTotals {
        let extractor = RarExtractor(limits: limits)
        do {
            let pre = try extractor.preflight(url, passphrase: passphrase)
            if pre.encrypted, passphrase == nil {
                throw ImportFailure.passwordRequired
            }
            try StorageBudget.require(.forArchive(uncompressedSizeHint: pre.declaredBytes), at: paths.root)
            await txn.transition(to: .extracting(.init(completedBytes: 0, totalBytes: pre.declaredBytes)))
            let reporter = ProgressReporter(txn: txn, total: pre.declaredBytes)
            return try extractor.extract(url, to: destination, passphrase: passphrase) { done, item in reporter.report(done, item) }
        } catch let error as SafetyViolation {
            throw ImportFailure.safetyViolation(error)
        } catch let error as ExtractionError {
            throw Self.failure(error)
        }
    }

    func stage(from source: URL, to stagedRoot: URL, txn: ImportTransaction) async throws -> RunningTotals {
        var totalBytes: Int64 = 0
        try LazyDirectoryWalker.walk(root: source, skipHidden: false) { totalBytes += $0.fileSize; return .continue }
        try StorageBudget.require(.forCopy(bytes: totalBytes), at: paths.root)
        await txn.transition(to: .staging(.init(completedBytes: 0, totalBytes: totalBytes)))
        let validator = EntryValidator(limits: limits)
        var totals = RunningTotals()
        var copied: Int64 = 0
        var lastReport = Date.distantPast
        var pending: [(URL, String, Int64)] = []
        let cursor = try LazyDirectoryWalker.Cursor(root: source, skipHidden: false)
        repeat {
            let more = try walkSlice(cursor: cursor, stagedRoot: stagedRoot, validator: validator, totals: &totals, pending: &pending)
            for (url, rel, size) in pending {
                try Task.checkCancellation()
                try await APFSClone.clone(from: url, to: stagedRoot.appending(path: rel), sync: false)
                copied += size
                if Date.now.timeIntervalSince(lastReport) > 0.2 {
                    lastReport = .now
                    await txn.transition(to: .staging(.init(completedBytes: copied, totalBytes: totalBytes, currentItem: rel)))
                }
            }
            pending.removeAll(keepingCapacity: true)
            if !more {
                break
            }
        } while true
        totals.writtenBytes = copied
        return totals
    }

    /// Takes up to 64 files from the one walk over the source, validating each; returns true when more may follow.
    func walkSlice(
        cursor: LazyDirectoryWalker.Cursor,
        stagedRoot: URL,
        validator: EntryValidator,
        totals: inout RunningTotals,
        pending: inout [(URL, String, Int64)]
    ) throws -> Bool {
        while pending.count < 64 {
            let next = try autoreleasepool { try cursor.next() }
            guard let entry = next else { return false }
            let kind: ArchiveEntryHeader.Kind = entry.isSymbolicLink ? .symlink : entry.isDirectory ? .directory : .file
            switch validator.validate(.init(path: entry.relativePath, kind: kind, declaredSize: entry.fileSize), running: &totals) {
            case let .reject(v): throw ImportFailure.safetyViolation(v)
            case .skip: continue
            case let .extract(rel):
                if entry.isDirectory {
                    try FileManager.default.createDirectory(at: stagedRoot.appending(path: rel), withIntermediateDirectories: true)
                } else {
                    pending.append((entry.url, rel, entry.fileSize))
                }
            }
        }
        return true
    }

    // MARK: Detection

    func detect(
        root: URL,
        located: LocatedRoot,
        pePayload: PEPayload?,
        title: String,
        fingerprint: String,
        indexFile: URL
    ) throws -> DetectionReport {
        // Kept in staging: the commit copies it in as the game's `original` layer instead of walking the tree again.
        let ctx = try ScanContext(root: root, sidecars: located.sidecars, pePayload: pePayload, indexFile: indexFile)
        var report = DetectionPipeline.standard.run(ctx, title: title, identityHash: fingerprint, rootRelativePath: located.relativePath)
        report.detectorVersions["prep"] = ProgramFrontends.prepVersion
        return report
    }

    func fileSize(_ url: URL) -> Int64? { (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) }

    static func title(from url: URL) -> String {
        let raw = url.deletingPathExtension().lastPathComponent
        let cleaned = raw.replacingOccurrences(of: "[_\\.]+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? "Untitled game" : cleaned
    }
}
