import Diagnostics
import Foundation
import GameCore
import GRDB

/// Lookup key for a logical path: `\` → `/`, no leading slash, NFC, lower-cased. iOS APFS is case-sensitive;
/// games authored on Windows are not, so every lookup goes through this key.
public enum PathKey {
    public static func normalize(_ path: String) -> String {
        var p = path.replacingOccurrences(of: "\\", with: "/")
        while p.hasPrefix("/") {
            p.removeFirst()
        }
        while p.hasSuffix("/") {
            p.removeLast()
        }
        return p.precomposedStringWithCanonicalMapping.lowercased()
    }

    /// Parent directory key for a normalized key (`"a/b/c"` -> `"a/b"`, `"a"` -> `""`).
    public static func parent(of key: String) -> String {
        guard let slash = key.lastIndex(of: "/") else { return "" }
        return String(key[..<slash])
    }
}

public struct IndexedEntry: Sendable, Hashable, Codable, FetchableRecord {
    public let layer: String
    public let key: String
    public let realRel: String
    public let isDir: Bool
    public let size: Int64
}

/// Per-game case-insensitive index at `Games/<id>/index.sqlite`, separate from the library database so
/// it can be deleted and rebuilt independently. Layers are named (`original`, `generated`, `overrides/mods/x`).
public final class PathIndex: Sendable {
    public static let schemaVersion = 2
    public static let batchSize = 2000
    public let url: URL
    let queue: DatabaseQueue

    public static func open(at url: URL) throws -> PathIndex {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        do {
            return try PathIndex(url: url)
        } catch {
            // Corrupt or foreign file: start over, the index is derived data.
            OPLog.log(.filesystem, .error, "path index unreadable, rebuilding: \(error)")
            try? FileManager.default.removeItem(at: url)
            return try PathIndex(url: url)
        }
    }

    private init(url: URL) throws {
        self.url = url
        var config = Configuration()
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL; PRAGMA temp_store = MEMORY;")
        }
        queue = try DatabaseQueue(path: url.path(percentEncoded: false), configuration: config)
        try queue.write { db in
            let version = try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
            if version != Self.schemaVersion {
                try db.execute(sql: """
                DROP TABLE IF EXISTS entries; DROP TABLE IF EXISTS collisions;
                CREATE TABLE entries (
                    layer TEXT NOT NULL,
                    key TEXT NOT NULL,
                    parent_key TEXT NOT NULL,
                    real_rel TEXT NOT NULL,
                    is_dir INTEGER NOT NULL,
                    size INTEGER NOT NULL,
                    PRIMARY KEY (layer, key)
                ) WITHOUT ROWID;
                CREATE INDEX idx_entries_parent ON entries (layer, parent_key, key);
                CREATE TABLE collisions (layer TEXT NOT NULL, key TEXT NOT NULL, kept_real TEXT NOT NULL, dropped_real TEXT NOT NULL);
                PRAGMA user_version = \(Self.schemaVersion);
                """)
            }
        }
    }

    public func lookup(layer: String, key: String) throws -> IndexedEntry? {
        try queue.read { db in
            try IndexedEntry.fetchOne(
                db,
                sql: "SELECT layer, key, real_rel AS realRel, is_dir AS isDir, size FROM entries WHERE layer = ? AND key = ?",
                arguments: [layer, key]
            )
        }
    }

    /// `key` in each of `layers` that has it, in one query (one per request instead of one per layer).
    public func lookup(layers: [String], key: String) throws -> [IndexedEntry] {
        try queue.read { db in
            let marks = Array(repeating: "?", count: layers.count).joined(separator: ",")
            return try IndexedEntry.fetchAll(
                db.cachedStatement(sql: """
                SELECT layer, key, real_rel AS realRel, is_dir AS isDir, size FROM entries WHERE key = ? AND layer IN (\(marks))
                """),
                arguments: StatementArguments([key] + layers)
            )
        }
    }

    /// SQLite's backup API includes committed WAL pages and uses bounded page buffers.
    public func backup(to destination: URL) throws {
        try queue.backup(to: DatabaseQueue(path: destination.path(percentEncoded: false)))
    }

    /// All entries for `layers` in a single sequential scan, used to build an immutable in-memory snapshot.
    public func allEntries(layers: [String]) throws -> [IndexedEntry] {
        guard !layers.isEmpty else { return [] }
        return try queue.read { db in
            let marks = Array(repeating: "?", count: layers.count).joined(separator: ",")
            return try IndexedEntry.fetchAll(
                db,
                sql: "SELECT layer, key, real_rel AS realRel, is_dir AS isDir, size FROM entries WHERE layer IN (\(marks))",
                arguments: StatementArguments(layers)
            )
        }
    }

    /// Direct children of `directoryKey` (`""` for the layer root), paged via the `(layer, parent_key, key)` index.
    public func children(layer: String, directoryKey: String, limit: Int = 500, offset: Int = 0) throws -> [IndexedEntry] {
        try queue.read { db in
            try IndexedEntry.fetchAll(db, sql: """
            SELECT layer, key, real_rel AS realRel, is_dir AS isDir, size FROM entries
            WHERE layer = ? AND parent_key = ? ORDER BY key LIMIT ? OFFSET ?
            """, arguments: [layer, directoryKey, limit, offset])
        }
    }

    /// `s` as a GLOB pattern that matches only itself: `*`, `?` and `[` become one-character classes.
    static func globLiteral(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for c in s {
            switch c {
            case "*", "?", "[": out += "[\(c)]"
            default: out.append(c)
            }
        }
        return out
    }

    /// Keys matching a SQLite GLOB pattern (case-sensitive on lower-cased keys), at most `limit`.
    public func glob(layer: String, pattern: String, limit: Int = 64) throws -> [IndexedEntry] {
        try queue.read { db in
            try IndexedEntry.fetchAll(db, sql: """
            SELECT layer, key, real_rel AS realRel, is_dir AS isDir, size FROM entries WHERE layer = ? AND key GLOB ? ORDER BY key LIMIT ?
            """, arguments: [layer, pattern, limit])
        }
    }

    public func count(layer: String) throws -> Int { try queue.read { try Int.fetchOne(
        $0,
        sql: "SELECT COUNT(*) FROM entries WHERE layer = ?",
        arguments: [layer]
    ) ?? 0 } }

    public func upsert(layer: String, relativePath: String, isDirectory: Bool, size: Int64) throws {
        let key = PathKey.normalize(relativePath)
        let parent = PathKey.parent(of: key)
        try queue.write { db in
            try db.execute(
                sql: "INSERT OR REPLACE INTO entries (layer, key, parent_key, real_rel, is_dir, size) VALUES (?, ?, ?, ?, ?, ?)",
                arguments: [layer, key, parent, relativePath, isDirectory, size]
            )
        }
    }

    public func invalidate(layer: String) throws {
        try queue.write { db in
            try db.execute(sql: "DELETE FROM entries WHERE layer = ?", arguments: [layer])
            try db.execute(sql: "DELETE FROM collisions WHERE layer = ?", arguments: [layer])
        }
    }

    public func rebuild(layer: String, root: URL) throws {
        try invalidate(layer: layer)
        try build(layer: layer, root: root)
    }

    /// Replaces `layer` with `source`'s rows (and collisions) from the index at `file`, which was built from the same
    /// tree: the import's detection index becomes the game's `original` layer without walking the tree again.
    public func rebuild(layer: String, copying source: String, from file: URL) throws {
        try queue.writeWithoutTransaction { db in
            try db.execute(sql: "ATTACH DATABASE ? AS source", arguments: [file.path(percentEncoded: false)])
            defer { try? db.execute(sql: "DETACH DATABASE source") }
            try db.inTransaction {
                try db.execute(sql: """
                DELETE FROM main.entries WHERE layer = :layer; DELETE FROM main.collisions WHERE layer = :layer;
                INSERT INTO main.entries (layer, key, parent_key, real_rel, is_dir, size)
                SELECT :layer, key, parent_key, real_rel, is_dir, size FROM source.entries WHERE layer = :source;
                INSERT INTO main.collisions SELECT :layer, key, kept_real, dropped_real FROM source.collisions WHERE layer = :source;
                """, arguments: ["layer": layer, "source": source])
                return .commit
            }
        }
    }

    /// Streams the tree into the index, 500 rows per transaction. Case-only collisions keep the first entry
    /// (walk order) and are recorded. Cancel the surrounding Task to abort between batches.
    public func build(layer: String, root: URL) throws {
        struct Row { let key: String, real: String, isDir: Bool, size: Int64 }
        var batch: [Row] = []
        batch.reserveCapacity(Self.batchSize)
        func flush() throws {
            guard !batch.isEmpty else { return }
            try Task.checkCancellation()
            try queue.write { db in
                let insertStmt = try db.cachedStatement(
                    sql: "INSERT OR IGNORE INTO entries (layer, key, parent_key, real_rel, is_dir, size) VALUES (?, ?, ?, ?, ?, ?)"
                )
                for row in batch {
                    try insertStmt.execute(arguments: [layer, row.key, PathKey.parent(of: row.key), row.real, row.isDir, row.size])
                    if db.changesCount == 0, let kept = try String.fetchOne(
                        db,
                        sql: "SELECT real_rel FROM entries WHERE layer = ? AND key = ?",
                        arguments: [layer, row.key]
                    ), kept != row.real {
                        try db.execute(
                            sql: "INSERT INTO collisions (layer, key, kept_real, dropped_real) VALUES (?, ?, ?, ?)",
                            arguments: [layer, row.key, kept, row.real]
                        )
                        OPLog.log(.filesystem, .default, "case collision in \(layer): kept \(kept), dropped \(row.real)")
                    }
                }
            }
            batch.removeAll(keepingCapacity: true)
        }
        try LazyDirectoryWalker.walk(root: root) { entry in
            // A link could point outside the game; overlays refuse them at staging, and none is ever served.
            if entry.isSymbolicLink {
                return .continue
            }
            batch.append(Row(
                key: PathKey.normalize(entry.relativePath),
                real: entry.relativePath,
                isDir: entry.isDirectory,
                size: entry.fileSize
            ))
            if batch.count >= Self.batchSize {
                try flush()
            }
            return .continue
        }
        try flush()
    }
}
