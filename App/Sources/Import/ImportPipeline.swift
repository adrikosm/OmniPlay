import Diagnostics
import Foundation
import GameCore
import GameDetection
import GameImport
import GameStore
import OverlayVFS
import RuntimeCore
import Synchronization

/// One import from a folder or archive to a registered, sealed, indexed, detected game. Every step that
/// touches bytes is bounded; every failure rolls back to nothing.
struct ImportPipeline: Sendable {
    let paths: AppPaths
    let store: GameStore
    let session: SessionID
    let registry: RuntimeRegistry
    let limits = SafetyLimits.default

    /// What to do when the same source was imported before.
    enum DuplicatePolicy: Sendable { case ask, keepBoth, replace(GameID) }

    /// Answers the user gave to earlier failures of the same source; a re-run carries them all.
    struct Options: Sendable {
        var duplicates: DuplicatePolicy = .ask
        var passphrase: String?
        var chosenRoot: String?
        /// Set by the Import screen: same file, same game in other files and several game folders pause the import
        /// on a question instead of failing it. Unset, they fail as before.
        var ask: (@Sendable (ImportQuestion) async -> ImportAnswer)?
    }

    struct Materialized { let root: URL, totals: RunningTotals, sourceBytes: Int64? }

    func run(_ txn: ImportTransaction, options: Options = Options()) async throws -> GameID {
        var duplicates = options.duplicates
        let source = txn.source
        let staging = txn.stagingURL
        let accessed = source.url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                source.url.stopAccessingSecurityScopedResource()
            }
        }

        let resolvedURL = try Self.coordinateRead(of: source.url)
        let activeSource: ImportSource = switch source {
        case .file: .file(resolvedURL)
        case .folder: .folder(resolvedURL)
        }

        let kind: ContainerKind
        do {
            kind = try ContainerSniffer.identify(activeSource.url)
        } catch {
            throw ImportFailure.unreadableSource(error.localizedDescription)
        }
        if kind == .unknown {
            throw ImportFailure.unsupportedContainer(firstBytesHex: ContainerSniffer.firstBytesHex(activeSource.url))
        }
        await txn.transition(to: .inspecting)
        let fingerprint: String
        do {
            fingerprint = try SourceFingerprint.compute(activeSource.url)
        } catch {
            throw ImportFailure.unreadableSource(error.localizedDescription)
        }
        if case .ask = duplicates, let previous = try store.imports.find(sha256: fingerprint).compactMap(\.gameId).first,
           let existing = try store.games.fetch(id: previous) {
            guard let ask = options.ask else { throw ImportFailure.duplicate(existing: existing.id, title: existing.title) }
            let answer = try await pause(on: .sameFile(existing: existing.id, title: existing.title), ask, txn, then: .inspecting)
            duplicates = if case let .replace(id) = answer { .replace(id) } else { .keepBoth }
        }
        let staged = try await materialize(kind: kind, source: activeSource, staging: staging, txn: txn, passphrase: options.passphrase)

        await txn.transition(to: .normalizing)
        let audited: RunningTotals
        do {
            audited = try PostExtractionAudit.run(root: staged.root, totals: staged.totals, sourceBytes: staged.sourceBytes, limits: limits)
        } catch let v as SafetyViolation {
            throw ImportFailure.safetyViolation(v)
        }
        let located: LocatedRoot
        do {
            located = try GameRootLocator.locate(stagingRoot: staged.root, chosen: options.chosenRoot)
        } catch let ImportFailure.multipleRoots(candidates) {
            guard let ask = options.ask,
                  case let .root(chosen) = try await pause(on: .severalRoots(candidates), ask, txn, then: .normalizing)
            else { throw ImportFailure.multipleRoots(candidates) }
            located = try GameRootLocator.locate(stagingRoot: staged.root, chosen: chosen)
        }
        let gameRoot = located.relativePath.isEmpty ? staged.root : staged.root.appending(
            path: located.relativePath,
            directoryHint: .isDirectory
        )

        // Detection and the commit cannot stop half-way and take seconds on a big game: a Cancel tapped before them
        // lands here instead of after them.
        try Task.checkCancellation()
        await txn.transition(to: .detecting)
        // A picked or uploaded folder (`wifi-<uuid>/MyGame/…`) is named by its game folder when the game sits inside one.
        let firstFolder = located.relativePath.split(separator: "/").first.map(String.init)
        let title = Self.title(from: kind == .folder ? firstFolder.map { URL(filePath: $0) } ?? source.url : source.url)
        // Only a Windows program carries a payload worth reading; other sources skip the probe.
        let payload = kind == .pe ? try? PEOverlayScanner.scan(activeSource.url) : nil
        let scanIndex = staging.appending(path: "scan.sqlite")
        let report = try detect(
            root: gameRoot,
            located: located,
            pePayload: payload,
            title: title,
            fingerprint: fingerprint,
            indexFile: scanIndex
        )
        await txn.transition(to: .resolvingRuntime)
        let resolution = await RuntimeResolver(registry: registry).resolve(report)

        try Task.checkCancellation()
        let planTitle = report.descriptor.title.isEmpty ? title : report.descriptor.title
        if case .ask = duplicates, let ask = options.ask,
           let match = try sameGame(engine: report.descriptor.engine, title: planTitle, root: gameRoot) {
            let incoming = GameRelease.version(
                root: gameRoot,
                engine: report.descriptor.engine,
                names: [source.url.deletingPathExtension().lastPathComponent, firstFolder ?? ""]
            )
            let installed = installedVersion(of: match)
            let question = ImportQuestion.otherVersion(
                existing: match.id,
                title: match.title,
                installed: installed,
                incoming: incoming,
                order: GameRelease.order(incoming, installed),
                incomingBytes: audited.writtenBytes
            )
            if case let .replace(id) = try await pause(on: question, ask, txn, then: .resolvingRuntime) {
                duplicates = .replace(id)
            }
        }
        await txn.transition(to: .registering)
        let plan = CommitPlan(
            stagedRoot: staged.root,
            located: located,
            title: planTitle,
            report: report,
            resolution: resolution,
            bytes: audited.writtenBytes,
            source: source,
            kind: kind,
            fingerprint: fingerprint,
            scanIndex: scanIndex
        )
        if case let .replace(existing) = duplicates {
            return try await replace(existing, with: plan)
        }
        return try await commit(plan)
    }

    /// Waits for the player's answer with staging kept; Cancel ends the import through the usual rollback.
    func pause(
        on question: ImportQuestion,
        _ ask: @Sendable (ImportQuestion) async -> ImportAnswer,
        _ txn: ImportTransaction,
        then resume: ImportState
    ) async throws -> ImportAnswer {
        await txn.transition(to: .waiting(question))
        let answer = await ask(question)
        guard answer != .cancel else { throw CancellationError() }
        await txn.transition(to: resume)
        return answer
    }

    /// A game in the library with this engine and the same title once versions and platforms are taken out, or (Ren'Py)
    /// the same save folder. A personal library is hundreds of rows at most, so they are compared in memory.
    func sameGame(engine: EngineFamily, title: String, root: URL) throws -> GameRecord? {
        let name = GameRelease.normalisedTitle(title)
        let saves = engine == .renpy ? GameRelease.renpyDefine("save_directory", root: root) : nil
        return try store.games.fetchAll(limit: 10000).first { game in
            guard game.engine == engine else { return false }
            if let saves, saves == GameRelease.renpyDefine("save_directory", root: installedRoot(of: game)) {
                return true
            }
            return !name.isEmpty && GameRelease.normalisedTitle(game.title) == name
        }
    }

    func installedRoot(of game: GameRecord) -> URL {
        let original = paths.tier(.original, for: game.id)
        return game.rootRelPath.isEmpty ? original : original.appending(path: game.rootRelPath, directoryHint: .isDirectory)
    }

    /// Read the way a new release's version is: its files, then the file it was last imported from, then its folder.
    func installedVersion(of game: GameRecord) -> String? {
        let source = (try? store.imports.recent(game: game.id, limit: 1))?.first.map { URL(filePath: $0.sourceName).deletingPathExtension().lastPathComponent }
        return GameRelease.version(
            root: installedRoot(of: game),
            engine: game.engine,
            names: [source ?? "", game.rootRelPath.split(separator: "/").last.map(String.init) ?? ""]
        )
    }

    // MARK: Materialize

    /// Copies a folder or extracts an archive (unwrapping one nested level) into staging.
    func materialize(
        kind: ContainerKind,
        source: ImportSource,
        staging: URL,
        txn: ImportTransaction,
        passphrase: String?
    ) async throws -> Materialized {
        var stagedRoot = staging.appending(path: "Original", directoryHint: .isDirectory)
        var totals: RunningTotals
        var sourceBytes: Int64?
        switch kind {
        case .folder:
            totals = try await stage(from: source.url, to: stagedRoot, txn: txn)
            (stagedRoot, totals, sourceBytes) = try await unwrapNested(
                stagedRoot: stagedRoot,
                totals: totals,
                sourceBytes: sourceBytes,
                staging: staging,
                txn: txn,
                passphrase: passphrase
            )
        case .cab:
            totals = try await extractCab(source.url, to: stagedRoot, txn: txn)
            sourceBytes = fileSize(source.url)
        case .zip, .sevenZip, .tar, .gzip, .xz, .zstd, .rar4, .rar5:
            totals = try await extractArchive(source.url, to: stagedRoot, txn: txn, passphrase: passphrase)
            sourceBytes = (kind == .rar4 || kind == .rar5) ? try RarExtractor.sourceBytes(source.url) : fileSize(source.url)
            (stagedRoot, totals, sourceBytes) = try await unwrapNested(
                stagedRoot: stagedRoot,
                totals: totals,
                sourceBytes: sourceBytes,
                staging: staging,
                txn: txn,
                passphrase: passphrase
            )
        case .pe:
            (totals, sourceBytes) = try await extractInstaller(source.url, to: stagedRoot, txn: txn, passphrase: passphrase)
        case .asar:
            totals = try await extractAsar(source.url, to: stagedRoot, txn: txn)
            sourceBytes = fileSize(source.url)
        case .godotPack, .swf:
            (totals, sourceBytes) = try await stageWhole(source.url, to: stagedRoot, txn: txn)
        case .unknown:
            throw ImportFailure.unsupportedContainer(firstBytesHex: ContainerSniffer.firstBytesHex(source.url))
        }
        if let asar = Self.electronArchive(in: stagedRoot) {
            // Electron layout: resources/app.asar (+ app.asar.unpacked) becomes resources/app/ so the locator sees files.
            let unpackedSibling = asar.deletingLastPathComponent().appending(
                path: asar.lastPathComponent + ".unpacked",
                directoryHint: .isDirectory
            )
            var removedBytes = fileSize(asar) ?? 0
            // Hidden files too: the whole sibling goes, and the audit counts every byte on disk.
            try? LazyDirectoryWalker.walk(root: unpackedSibling, skipHidden: false) { removedBytes += $0.fileSize; return .continue }
            let more = try await extractAsar(
                asar,
                to: asar.deletingLastPathComponent().appending(path: "app", directoryHint: .isDirectory),
                txn: txn
            )
            try? FileManager.default.removeItem(at: asar)
            try? FileManager.default.removeItem(at: unpackedSibling)
            // The audit compares declared bytes with what is on disk; the archive left, its contents arrived.
            totals.writtenBytes += more.writtenBytes - removedBytes
            if totals.declaredBytes > 0 {
                totals.declaredBytes += more.writtenBytes - removedBytes
            }
            totals.entries += more.entries
        }
        // Tauri keeps the web frontend inside the program; it lands beside it, next to the assets the game reads.
        if let more = try ProgramFrontends.unpack(in: stagedRoot, limits: limits) {
            totals.writtenBytes += more.writtenBytes
            if totals.declaredBytes > 0 {
                totals.declaredBytes += more.writtenBytes
            }
            totals.entries += more.entries
        }
        return Materialized(root: stagedRoot, totals: totals, sourceBytes: sourceBytes)
    }

    /// A Windows installer or self-extractor: the game data inside it, never the program itself (Godot packs excepted).
    func extractInstaller(
        _ url: URL,
        to stagedRoot: URL,
        txn: ImportTransaction,
        passphrase: String?
    ) async throws -> (RunningTotals, Int64?) {
        var totals: RunningTotals
        var sourceBytes: Int64?
        guard let payload = try PEOverlayScanner.scan(url)
        else { throw ImportFailure.unsupportedContainer(firstBytesHex: "malformed executable") }
        switch payload.kind {
        case .cab:
            // libmspack finds the cabinet inside the installer itself.
            totals = try await extractCab(url, to: stagedRoot, txn: txn)
            sourceBytes = fileSize(url)
        case let .appendedZip(offset), let .appendedSevenZip(offset):
            totals = try await extractArchive(url, to: stagedRoot, txn: txn, offset: offset, passphrase: passphrase)
            sourceBytes = fileSize(url).map { $0 - offset }
        case .godotPCK:
            // Godot opens its own self-contained executables (`--main-pack Game.exe` finds the pack from the tail),
            // and a pack's offsets can be absolute within the .exe, so the file is kept whole rather than cut out.
            (totals, sourceBytes) = try await stageWhole(url, to: stagedRoot, txn: txn)
        case let .flashSWF(offset, swfSize):
            (totals, sourceBytes) = try await extractFlashProjector(
                url,
                offset: offset,
                swfSize: swfSize,
                to: stagedRoot,
                txn: txn
            )
        case let .enigmaVB(offset):
            // The virtual files are the game; the packed program stays behind like any installer's.
            let size = fileSize(url) ?? 0
            try StorageBudget.require(.forArchive(uncompressedSizeHint: size * 4), at: paths.root)
            await txn.transition(to: .extracting(.init(completedBytes: 0, totalBytes: nil)))
            let reporter = ProgressReporter(txn: txn, total: nil)
            do {
                totals = try EnigmaVBExtractor(limits: limits)
                    .extract(url, sectionOffset: offset, to: stagedRoot) { reporter.report($0, $1) }
            } catch let v as SafetyViolation {
                throw ImportFailure.safetyViolation(v)
            } catch let e as ExtractionError {
                throw Self.failure(e)
            }
            sourceBytes = size
        case .appendedRar:
            totals = try await extractRar(url, to: stagedRoot, txn: txn, passphrase: passphrase)
            sourceBytes = fileSize(url)
        case .none: throw ImportFailure.unsupportedContainer(firstBytesHex: "a Windows program with no game data inside")
        }
        return (totals, sourceBytes)
    }

    /// Copies a file the game runs as it is (a Godot pack or a self-contained Godot executable) into the staged tree.
    func stageWhole(_ url: URL, to stagedRoot: URL, txn: ImportTransaction) async throws -> (RunningTotals, Int64?) {
        let size = fileSize(url) ?? 0
        try StorageBudget.require(.forCopy(bytes: size), at: paths.root)
        await txn.transition(to: .staging(.init(completedBytes: 0, totalBytes: size)))
        try FileManager.default.createDirectory(at: stagedRoot, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: url, to: stagedRoot.appending(path: url.lastPathComponent))
        var totals = RunningTotals()
        totals.entries = 1
        totals.declaredBytes = size
        totals.writtenBytes = size
        return (totals, size)
    }

    /// The staged tree is one Windows installer and nothing else (macOS resource forks aside), as when a site zips up
    /// `Game.exe`. Only installers with an embedded archive count; a bare game program is left alone.
    static func loneInstaller(in root: URL) -> URL? {
        var files: [URL] = []
        try? LazyDirectoryWalker.walk(root: root) { entry in
            if entry.isDirectory {
                return entry.url.lastPathComponent == "__MACOSX" ? .skipDescendants : .continue
            }
            if !entry.url.lastPathComponent.hasPrefix(".") {
                files.append(entry.url)
            }
            return files.count > 1 ? .stop : .continue
        }
        guard files.count == 1, (try? ContainerSniffer.identify(files[0])) == .pe,
              let payload = try? PEOverlayScanner.scan(files[0]) else { return nil }
        switch payload.kind {
        case .cab, .appendedZip, .appendedSevenZip, .appendedRar, .enigmaVB, .flashSWF: return files[0]
        default: return nil
        }
    }

    /// `resources/app.asar` up to two levels below the staged root.
    static func electronArchive(in root: URL) -> URL? {
        var found: URL?
        try? LazyDirectoryWalker.walk(root: root) { entry in
            if entry.relativePath.split(separator: "/").count > 3 {
                return .skipDescendants
            }
            if !entry.isDirectory, entry.url.lastPathComponent == "app.asar",
               entry.url.deletingLastPathComponent().lastPathComponent == "resources" {
                found = entry.url
                return .stop
            }
            return .continue
        }
        return found
    }

    /// Windows programs up to two levels below the staged root that could carry a Tauri frontend: only when the tree has
    /// no web page of its own, and never one with a payload appended (a Godot pack can be gigabytes to search).
    static func tauriCandidates(in root: URL) -> [URL] {
        var programs: [URL] = []
        var hasPage = false
        try? LazyDirectoryWalker.walk(root: root) { entry in
            if entry.relativePath.split(separator: "/").count > 3 {
                return .skipDescendants
            }
            let name = entry.url.lastPathComponent.lowercased()
            if !entry.isDirectory, name == "index.html" {
                hasPage = true
                return .stop
            }
            if !entry.isDirectory, name.hasSuffix(".exe"), entry.relativePath.split(separator: "/").count <= 2 {
                programs.append(entry.url)
            }
            return .continue
        }
        guard !hasPage else { return [] }
        return programs.filter { (try? PEOverlayScanner.scan($0))?.kind == PEPayload.Kind.none }
    }

    func extractAsar(_ url: URL, to stagedRoot: URL, txn: ImportTransaction) async throws -> RunningTotals {
        // Every body declares its size and lies inside the file or its `.unpacked` sibling: together they bound the output.
        var bound = fileSize(url) ?? 0
        let unpacked = url.deletingLastPathComponent().appending(path: url.lastPathComponent + ".unpacked", directoryHint: .isDirectory)
        try? LazyDirectoryWalker.walk(root: unpacked, skipHidden: false) { bound += $0.fileSize; return .continue }
        try StorageBudget.require(.forArchive(uncompressedSizeHint: bound), at: paths.root)
        await txn.transition(to: .extracting(.init(completedBytes: 0, totalBytes: fileSize(url))))
        do {
            return try AsarExtractor(limits: limits).extract(url, to: stagedRoot)
        } catch let v as SafetyViolation {
            throw ImportFailure.safetyViolation(v)
        } catch let e as ExtractionError {
            throw Self.failure(e)
        }
    }

    /// Coordinates reading a source URL so iCloud Drive / FileProvider files finish downloading before POSIX reads.
    private static func coordinateRead(of url: URL) throws -> URL {
        var coordinationError: NSError?
        var resolved = url
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { coordinated in
            resolved = coordinated
        }
        if let coordinationError {
            throw ImportFailure.unreadableSource(coordinationError.localizedDescription)
        }
        return resolved
    }

    private func unwrapNested(
        stagedRoot initialRoot: URL,
        totals initialTotals: RunningTotals,
        sourceBytes initialSourceBytes: Int64?,
        staging: URL,
        txn: ImportTransaction,
        passphrase: String?
    ) async throws -> (URL, RunningTotals, Int64?) {
        var stagedRoot = initialRoot
        var totals = initialTotals
        var sourceBytes = initialSourceBytes
        var depth = 1
        while let inner = GameRootLocator.nestedArchive(in: stagedRoot) {
            depth += 1
            if let v = EntryValidator(limits: limits).checkNesting(depth: depth) {
                throw ImportFailure.safetyViolation(v)
            }
            let next = staging.appending(path: "Original-\(depth)", directoryHint: .isDirectory)
            totals = try await extractArchive(inner, to: next, txn: txn, passphrase: passphrase)
            let innerKind = try ContainerSniffer.identify(inner)
            sourceBytes = (innerKind == .rar4 || innerKind == .rar5) ? try RarExtractor.sourceBytes(inner) : fileSize(inner)
            try FileManager.default.removeItem(at: stagedRoot)
            stagedRoot = next
        }
        if let installer = Self.loneInstaller(in: stagedRoot) {
            let next = staging.appending(path: "Original-installer", directoryHint: .isDirectory)
            (totals, sourceBytes) = try await extractInstaller(installer, to: next, txn: txn, passphrase: passphrase)
            try FileManager.default.removeItem(at: stagedRoot)
            stagedRoot = next
        }
        return (stagedRoot, totals, sourceBytes)
    }

    /// Carves the embedded SWF out of a Windows Flash Projector executable so the Windows stub is left behind.
    private func extractFlashProjector(
        _ url: URL,
        offset: Int64,
        swfSize: Int64,
        to stagedRoot: URL,
        txn: ImportTransaction
    ) async throws -> (RunningTotals, Int64?) {
        try StorageBudget.require(.forCopy(bytes: swfSize), at: paths.root)
        await txn.transition(to: .extracting(.init(completedBytes: 0, totalBytes: swfSize)))
        try FileManager.default.createDirectory(at: stagedRoot, withIntermediateDirectories: true)
        let base = url.deletingPathExtension().lastPathComponent
        let swfName = (base.isEmpty ? "game" : base) + ".swf"
        let dst = stagedRoot.appending(path: swfName)
        let inFD = Darwin.open(url.path(percentEncoded: false), O_RDONLY)
        guard inFD >= 0 else { throw ImportFailure.unreadableSource(String(cString: strerror(errno))) }
        defer { Darwin.close(inFD) }
        let outFD = Darwin.open(dst.path(percentEncoded: false), O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
        guard outFD >= 0 else { throw ImportFailure.extractionFailed(entry: swfName, underlying: String(cString: strerror(errno))) }
        defer { Darwin.close(outFD) }

        let chunkSize = 256 << 10
        let buf = UnsafeMutableRawPointer.allocate(byteCount: chunkSize, alignment: 16)
        defer { buf.deallocate() }
        let reporter = ProgressReporter(txn: txn, total: swfSize)
        var pos = offset
        var remaining = swfSize
        var written: Int64 = 0
        while remaining > 0 {
            try Task.checkCancellation()
            let want = Int(min(Int64(chunkSize), remaining))
            let n = Darwin.pread(inFD, buf, want, off_t(pos))
            if n < 0 {
                if errno == EINTR { continue }
                throw ImportFailure.extractionFailed(entry: swfName, underlying: String(cString: strerror(errno)))
            }
            if n == 0 {
                throw ImportFailure.extractionFailed(entry: swfName, underlying: "truncated Flash projector")
            }
            var sent = 0
            while sent < n {
                let w = Darwin.write(outFD, buf.advanced(by: sent), n - sent)
                if w < 0 {
                    if errno == EINTR { continue }
                    throw ImportFailure.extractionFailed(entry: swfName, underlying: String(cString: strerror(errno)))
                }
                sent += w
            }
            pos += Int64(n)
            remaining -= Int64(n)
            written += Int64(n)
            reporter.report(written, swfName)
        }
        var totals = RunningTotals()
        totals.entries = 1
        totals.declaredBytes = swfSize
        totals.writtenBytes = written
        return (totals, swfSize)
    }
}

/// Throttles extraction progress into transaction states (at most five updates a second).
final class ProgressReporter: Sendable {
    private let txn: ImportTransaction
    private let total: Int64?
    private let last = Mutex<Date>(.distantPast)

    init(txn: ImportTransaction, total: Int64?) {
        self.txn = txn
        self.total = total
    }

    func report(_ done: Int64, _ item: String) {
        let due = last.withLock { l in
            guard Date.now.timeIntervalSince(l) > 0.2 else { return false }
            l = .now
            return true
        }
        guard due else { return }
        let txn = txn, total = total
        Task { await txn.progress(.init(completedBytes: done, totalBytes: total, currentItem: item)) }
    }
}
