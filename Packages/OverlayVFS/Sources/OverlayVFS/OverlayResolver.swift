import Diagnostics
import Foundation
import GameCore

/// One directory that participates in the union. Higher priority wins.
public struct OverlayLayer: Sendable, Hashable {
    public let tier: ContentTier
    public let root: URL
    /// Index namespace, e.g. `original`, `generated`, `overrides/mods/<id>`, `rtp`.
    public let name: String
    public let priority: Int

    public init(tier: ContentTier, root: URL, name: String, priority: Int) {
        self.tier = tier
        self.root = root
        self.name = name
        self.priority = priority
    }
}

public struct Resolution: Sendable, Hashable {
    public let url: URL
    public let layer: OverlayLayer
    public let size: Int64
    public let isDirectory: Bool
    /// The logical name as stored on disk (original case).
    public let realRelativePath: String

    init(layer: OverlayLayer, entry: IndexedEntry) {
        url = layer.root.appending(path: entry.realRel)
        self.layer = layer
        size = entry.size
        isDirectory = entry.isDir
        realRelativePath = entry.realRel
    }
}

/// Validation for logical paths coming from engines and the local server.
public enum PathPolicy {
    /// Returns the lookup key, or nil for `..`, absolute, NUL or control-character paths.
    public static func validateLogical(_ path: String) -> String? {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.hasPrefix("\\") else { return nil }
        guard path.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }) else { return nil }
        let parts = path.replacingOccurrences(of: "\\", with: "/").split(separator: "/", omittingEmptySubsequences: true)
        guard !parts.isEmpty, !parts.contains(".."), !parts.contains(".") else { return nil }
        return PathKey.normalize(parts.joined(separator: "/"))
    }
}

public enum OverlayError: Error, Equatable, Sendable {
    case invalidPath(String)
    case readOnlyTier(ContentTier)
    case noLayer(ContentTier)
}

/// The logical union `Overrides/* → Generated/ → Original/ → RTP/`. iOS has no filesystem overlay, so the
/// union is resolved here through an immutable in-memory snapshot loaded once from the case-insensitive index:
/// O(1) lock-free lookup and O(1) directory listing with zero SQLite queries during gameplay.
public struct OverlayResolver: Sendable {
    public let layers: [OverlayLayer]
    public let index: PathIndex
    /// Per-session logical → logical redirects (normalized keys), consulted before any tier. One hop only.
    public let aliases: [String: String]
    private let snapshot: [String: Resolution]
    private let childrenByParent: [String: [Resolution]]

    public init(layers: [OverlayLayer], index: PathIndex, aliases: [String: String] = [:]) {
        let sortedLayers = layers.sorted { $0.priority > $1.priority }
        self.layers = sortedLayers
        self.index = index
        var normalized: [String: String] = [:]
        for (from, to) in aliases {
            if let f = PathPolicy.validateLogical(from), let t = PathPolicy.validateLogical(to), f != t {
                normalized[f] = t
            }
        }
        self.aliases = normalized

        // Build one immutable merged snapshot in priority order (highest priority wins).
        let rankByName = Dictionary(uniqueKeysWithValues: sortedLayers.enumerated().map { ($1.name, ($0, $1)) })
        let allRows = (try? index.allEntries(layers: sortedLayers.map(\.name))) ?? []
        var best: [String: (rank: Int, resolution: Resolution)] = [:]
        best.reserveCapacity(allRows.count)
        for row in allRows {
            guard let (rank, layer) = rankByName[row.layer] else { continue }
            if let existing = best[row.key], existing.rank <= rank {
                continue
            }
            best[row.key] = (rank, Resolution(layer: layer, entry: row))
        }
        var merged: [String: Resolution] = [:]
        merged.reserveCapacity(best.count)
        var children: [String: [(key: String, res: Resolution)]] = [:]
        for (key, pair) in best {
            merged[key] = pair.resolution
            children[PathKey.parent(of: key), default: []].append((key, pair.resolution))
        }
        self.snapshot = merged
        self.childrenByParent = children.mapValues { list in
            list.sorted { $0.key < $1.key }.map(\.res)
        }
    }

    public func resolve(_ logicalPath: String) -> Resolution? {
        guard var key = PathPolicy.validateLogical(logicalPath) else {
            OPLog.log(.filesystem, .debug, "rejected logical path \(logicalPath)")
            return nil
        }
        if let target = aliases[key] {
            key = target
        }
        return snapshot[key]
    }

    /// Direct children of a logical directory merged across layers; a higher-priority layer shadows lower ones.
    public func list(directory: String) -> AsyncStream<Resolution> {
        let key = directory.isEmpty ? "" : PathPolicy.validateLogical(directory)
        let items = key.flatMap { childrenByParent[$0] } ?? []
        return AsyncStream { continuation in
            for item in items {
                continuation.yield(item)
            }
            continuation.finish()
        }
    }

    /// Direct children synchronously from the in-memory snapshot.
    public func listSync(directory: String) -> [Resolution] {
        guard let key = directory.isEmpty ? "" : PathPolicy.validateLogical(directory) else { return [] }
        return childrenByParent[key] ?? []
    }

    /// Every non-directory file in the merged snapshot, optionally excluding named layers (e.g. engine bundles).
    public func allFiles(excludingLayers: Set<String> = []) -> [Resolution] {
        snapshot.values.filter { !$0.isDirectory && !excludingLayers.contains($0.layer.name) }
    }
}

/// An enabled sub-layer under `Overrides/` (a mod or translation pack). Higher priority wins inside Overrides.
public struct OverlaySublayer: Sendable, Hashable {
    public let name: String
    public let relativeDirectory: String
    public let priority: Int

    public init(name: String, relativeDirectory: String, priority: Int) {
        self.name = name
        self.relativeDirectory = relativeDirectory
        self.priority = priority
    }
}

public enum LayerSetBuilder {
    public static let hostShimPriority = 2000
    public static let generatedPriority = 300
    public static let originalPriority = 200
    public static let rtpPriority = 100

    /// Default layers for a game: host shims, enabled overlays by priority, Generated, Original, RTP when the engine uses one.
    public static func forGame(_ descriptor: GameDescriptor, paths: AppPaths, enabledOverlays: [OverlaySublayer] = []) -> [OverlayLayer] {
        let overrides = paths.tier(.overrides, for: descriptor.id)
        var layers = [OverlayLayer(
            tier: .overrides,
            root: paths.path(for: .hostShim, game: descriptor.id),
            name: "overrides/host",
            priority: hostShimPriority
        )]
        layers += enabledOverlays.map {
            OverlayLayer(
                tier: .overrides,
                root: overrides.appending(path: $0.relativeDirectory),
                name: "overrides/\($0.name)",
                priority: 1000 + $0.priority
            )
        }
        layers.append(OverlayLayer(
            tier: .generated,
            root: paths.tier(.generated, for: descriptor.id),
            name: "generated",
            priority: generatedPriority
        ))
        let originalRoot = paths.tier(.original, for: descriptor.id)
        let gameRoot = descriptor.rootRelativePath.isEmpty ? originalRoot : originalRoot.appending(
            path: descriptor.rootRelativePath,
            directoryHint: .isDirectory
        )
        layers.append(OverlayLayer(tier: .original, root: gameRoot, name: "original", priority: originalPriority))
        if let rtp = rtpFamily(for: descriptor.engine) {
            layers.append(OverlayLayer(tier: .rtp, root: paths.rtpRoot(rtp), name: "rtp", priority: rtpPriority))
        }
        return layers
    }

    public static func rtpFamily(for engine: EngineFamily) -> RTPFamily? {
        switch engine {
        case .rpgMakerXP: .xp
        case .rpgMakerVX: .vx
        case .rpgMakerVXAce: .vxAce
        case .rpgMaker2000: .rpg2000
        case .rpgMaker2003: .rpg2003
        default: nil
        }
    }
}
