import GameCore
import GameDetection
import GameStore
import OverlayVFS
import PhotosUI
import RuntimeCore
import SaveKit
import SwiftUI

extension GameDetailView {
    // MARK: Technical details

    var technical: some View {
        Split {
            VStack(alignment: .leading, spacing: Theme.s6) {
                if let snapshot {
                    GlassSection("Detection", footer: DetectionExplainer.summary(snapshot.report)) {
                        ListRow(title: "Confidence") {
                            RowValue(text: snapshot.report.confidence.formatted(.percent.precision(.fractionLength(0))))
                        }
                        ListRow(title: "Runtime") {
                            RowValue(text: snapshot.resolution.selectedRuntime.map(DetectionExplainer.name) ?? "None")
                        }
                        if !snapshot.resolution.requiredPreparation.isEmpty {
                            ListRow(
                                title: "Before first launch",
                                subtitle: snapshot.resolution.requiredPreparation.map(Self.describe).joined(separator: ", ")
                            )
                        }
                        if let missingRTP {
                            ListRow(title: "RTP status", subtitle: missingRTP) {
                                RowValue(text: "Missing")
                            }
                        } else if LayerSetBuilder.rtpFamily(for: game.engine) != nil {
                            ListRow(title: "RTP status") { RowValue(text: "Installed") }
                        }
                        if facts.failedMedia > 0 {
                            ListRow(
                                title: "Media preparation",
                                subtitle: "\(facts.failedMedia) file\(facts.failedMedia == 1 ? "" : "s") failed to convert; see Diagnostics"
                            ) {
                                RowValue(text: "\(facts.failedMedia) failed")
                            }
                        }
                        if !facts.activeOverrides.isEmpty {
                            ListRow(
                                title: "Active overrides",
                                subtitle: facts.activeOverrides.joined(separator: ", ")
                            ) {
                                RowValue(text: "\(facts.activeOverrides.count)")
                            }
                        }
                        ListRow(title: "Size") { RowValue(text: game.installBytes.formatted(.byteCount(style: .file))) }
                        ListRow(title: "Added") { RowValue(text: game.importedAt.formatted(date: .abbreviated, time: .omitted)) }
                    }
                } else {
                    Text("Loading what OmniPlay found.").font(.footnote).foregroundStyle(Theme.textSecondary)
                }
                runSettings
            }
        } trailing: {
            if let snapshot {
                VStack(alignment: .leading, spacing: Theme.s6) {
                    ForEach(DetectionExplainer.sections(snapshot.report)) { section in
                        GlassSection(section.title) {
                            ForEach(section.lines, id: \.self) { line in
                                Text(line).font(.footnote).foregroundStyle(Theme.textSecondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, Theme.s4).padding(.vertical, 10)
                            }
                        }
                    }
                }
            }
        }
    }

    /// How the game runs: memory saving for very large web titles, and picking a runtime by hand.
    @ViewBuilder var runSettings: some View {
        let webEngine = [.rpgMakerMV, .rpgMakerMZ, .html5, .unityWeb, .godotWeb, .kirikiri, .flash].contains(game.engine)
        let lowMemoryEngine = game.engine == .rpgMakerMZ || game.engine == .rpgMakerMV || game.engine == .html5
        let canChoose = snapshot.map { snap in
            let r = snap.resolution
            return (!r.fallbacks.isEmpty || r.selectedRuntime == nil)
                && (snap.report.outcome.isPlayableClass || snap.report.outcome == .unknownEngine || snap.report.outcome == .unknownVersion)
        } ?? false
        if lowMemoryEngine || webEngine || canChoose {
            GlassSection("How it runs") {
                if lowMemoryEngine {
                    ListRow(
                        icon: "memorychip",
                        title: "Reduce memory use",
                        subtitle: "Smaller image cache and 1x rendering for very large titles."
                    ) {
                        Toggle("Reduce memory use", isOn: Binding(get: { lowMemory }, set: { on in
                            lowMemory = on
                            model.setLowMemory(on, for: game.id)
                        }))
                        .labelsHidden()
                    }
                }
                if webEngine {
                    ListRow(
                        icon: "network",
                        title: "Allow external network",
                        subtitle: "Off by default. Turn on only if this web game loads scripts from the internet."
                    ) {
                        Toggle("Allow external network", isOn: Binding(get: { allowExternalNetwork }, set: { on in
                            allowExternalNetwork = on
                            model.setAllowExternalNetwork(on, for: game.id)
                        }))
                        .labelsHidden()
                    }
                }
                if canChoose {
                    Button { withTransaction(\.disablesAnimations, true) { showPicker = true } } label: {
                        ListRow(
                            icon: "cpu",
                            title: snapshot?.resolution.manualOverride == true ? "Change runtime" : "Choose a runtime yourself"
                        ) {
                            Chevron()
                        }
                    }
                    .buttonStyle(.row)
                }
            }
        }
    }

    // MARK: Delete

    /// The last thing on the page, in red: deleting the game, after asking whether to keep its saves.
    var deleteSection: some View {
        VStack(alignment: .leading, spacing: Theme.s2) {
            Button(role: .destructive) { confirmDelete = true } label: {
                Label(deleting ? "Deleting…" : "Delete game", systemImage: "trash").frame(maxWidth: .infinity)
            }
            .buttonStyle(.destructive)
            .disabled(deleting || model.playing?.id == game.id)
            .confirmationDialog("Delete \(game.title)?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete game, keep saves", role: .destructive) { Task { await deleteGame(keepSaves: true) } }
                Button("Delete game and all its data", role: .destructive) { Task { await deleteGame(keepSaves: false) } }
            } message: {
                Text(GameDeletion.explanation)
            }
            Text(deleteError ?? "You can keep the saves or remove everything.")
                .font(.footnote)
                .foregroundStyle(deleteError == nil ? Theme.textTertiary : Theme.danger)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, Theme.s1)
        }
        .frame(maxWidth: 480, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Deletes off the main actor, then leaves the page, which no longer has a game behind it.
    func deleteGame(keepSaves: Bool) async {
        guard let store = model.store else { return }
        deleting = true
        deleteError = nil
        let failure = await GameDeletion.run(game, keepSaves: keepSaves, store: store, paths: model.paths)
        // Still `deleting` on success, so the page's row observation leaves the dismiss to this one.
        if let failure {
            deleting = false
            deleteError = "The game could not be deleted: \(failure)"
        } else {
            dismiss()
        }
    }

    /// Cover override: the game's own art stays the default; a user's picture is copied and downsampled.
    var coverMenu: some View {
        Menu { coverMenuItems } label: { Label("Change cover", systemImage: "photo.badge.plus") }
            .tint(Theme.textPrimary)
    }

    @ViewBuilder var coverMenuItems: some View {
        Button("Choose from the game", systemImage: "photo.stack") { showGameArt = true }
        Button("Cover from Photos", systemImage: "photo") { showPhotos = true }
        Button("Cover from Files", systemImage: "folder") { showFiles = true }
        if artworkPath != nil {
            Button("Remove cover", systemImage: "trash", role: .destructive) { Task { await setCover(nil) } }
        }
    }

    /// ImageIO reads the picked file in place and decodes only a thumbnail, off the main actor: a large file picked by
    /// mistake is never loaded whole.
    func importCover(from url: URL) async {
        let (id, paths) = (game.id, model.paths)
        let path = await Task.detached { () -> String? in
            let scoped = url.startAccessingSecurityScopedResource()
            defer {
                if scoped {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            return CoverExtractor.write(source: url, game: id, paths: paths)
        }.value
        if let path {
            await setCover(path)
        }
    }

    func importCover(data: Data) async {
        let (id, paths) = (game.id, model.paths)
        let path = await Task.detached { () -> String? in
            let temp = FileManager.default.temporaryDirectory.appending(path: "cover-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: temp) }
            guard (try? data.write(to: temp)) != nil else { return nil }
            return CoverExtractor.write(source: temp, game: id, paths: paths)
        }.value
        if let path {
            await setCover(path)
        }
    }

    /// Every cover set here is the player's choice, removal included: automatic passes leave such a game alone.
    func setCover(_ path: String?) async {
        guard let store = model.store else { return }
        CoverExtractor.setCover(path, game: game.id, manual: true, store: store, paths: model.paths)
        withAnimation(Theme.quick) { artworkPath = path }
    }

    var slotSpent: Bool {
        if case .slotSpent = preflight {
            return true
        }
        return false
    }

    var canPlay: Bool { snapshot?.resolution.selectedRuntime != nil && snapshot?.report.outcome.isPlayableClass == true }
    var lastPlayedAt: Date? { facts.lastPlayedAt ?? game.lastPlayedAt }
    var playTitle: String { lastPlayedAt == nil ? "Play" : "Continue" }

    /// A one-game-per-process engine is spent once its game ends: the page offers Save & Relaunch instead of Play.
    func refreshAfterPlay() async {
        await loadFacts()
        // The pause menu's Use as cover may have set a new one.
        if let record = try? model.store?.games.fetch(id: game.id), record.artworkPath != artworkPath {
            artworkPath = record.artworkPath
        }
        if let snapshot {
            preflight = await model.preflight(game, snapshot: snapshot)
        }
    }

    var playReason: String {
        guard let snapshot else { return "Loading what OmniPlay found." }
        let r = snapshot.resolution
        switch snapshot.report.outcome {
        case let .refused(reason): return reason.humanMessage
        case let .unsupported(reason): return reason
            .hasPrefix("no bundled runtime") ? "The \(game.engine.displayName) runtime is not part of this build yet." : reason
        case .unknownEngine: return "OmniPlay could not tell which engine this is. You can pick a runtime to try."
        case .unknownVersion: return "The engine version is unclear. You can pick a runtime to try."
        default:
            if let selected = r.selectedRuntime {
                return "Runs on \(DetectionExplainer.name(selected))."
            }
            return r.reason
        }
    }

    static func describe(_ step: PreparationStep) -> String {
        switch step {
        case let .mediaJobs(n): "convert \(n) video\(n == 1 ? "" : "s")"
        case .buildCaseIndex: "index files"
        case .installHostShims: "install web shims"
        case .writeRuntimeConfig: "write settings"
        case let .rtpCheck(name): "check for \(name)"
        case .soundfontCheck: "check for a soundfont"
        }
    }

    func load() async {
        let id = game.id, paths = model.paths
        async let facts: Void = loadFacts()
        guard var loaded = await Task.detached(operation: { AppModel.snapshot(for: id, paths: paths) }).value else { await facts; return }
        loaded.resolution = await model.freshResolution(for: game, snapshot: loaded)
        snapshot = loaded
        checkRTP()
        await facts
        #if DEBUG
            if DebugLaunch.playFirstGame, canPlay {
                play()
            }
        #endif
    }

    /// The source file, the last session's ending and the newest snapshot. Re-read when a session ends.
    func loadFacts() async {
        guard let store = model.store else { return }
        let (id, paths) = (game.id, model.paths)
        facts = await Task.detached { () -> Facts in
            var out = Facts()
            out.lastPlayedAt = try? store.games.fetch(id: id)?.lastPlayedAt
            // Newest first from the database: an unordered page of rows loses the latest once a game has many sessions.
            out.sourceName = (try? store.imports.recent(game: id, limit: 1))?.first?.sourceName
            if let last = (try? store.sessions.recent(game: id, limit: 1))?.first {
                out.sessionFailed = last.crashed
                out.lastSession = last.endingLabel
            }
            out.snapshot = SaveVault.snapshots(location: SaveLocation.forGame(id, paths: paths)).first
                .map { SaveBackupsView.label($0.manifest.provenance.origin) }
            out.activeOverrides = ((try? store.overrides.all(game: id)) ?? [])
                .filter { !$0.key.hasPrefix("hint.") && !$0.valueJson.isEmpty }
                .map(\.key)
                .sorted()
            out.failedMedia = ((try? store.fetchAll(MediaJobRecord.self, game: id)) ?? [])
                .count { $0.state == "failed" }
            return out
        }.value
    }

    /// "Touch and controller" for engines that read the screen themselves, "Touch pad and controller" for the rest.
    var inputLine: String? {
        guard let descriptor = snapshot?.report.descriptor else { return nil }
        let touchNative = [.renpy, .scummvm, .godot].contains(descriptor.engine) || WebProfile.derive(from: descriptor).touchNative
        return touchNative ? "Touch and controller" : "Touch pad and controller"
    }

    func choose(_ runtime: RuntimeIdentifier?) async {
        if let resolution = await model.chooseRuntime(runtime, for: game.id) {
            // The picker looked at the files again first: the report may be new too.
            let (id, paths) = (game.id, model.paths)
            snapshot = await Task.detached { AppModel.snapshot(for: id, paths: paths) }.value ?? snapshot
            snapshot?.resolution = resolution
        }
    }
}
