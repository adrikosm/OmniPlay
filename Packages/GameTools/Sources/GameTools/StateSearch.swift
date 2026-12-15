import Foundation
import RuntimeCore

/// Pure-Swift recursive search, container grouping, and relevance ranking for Cheats & Variables across all engines.
///
/// Surfaces nested container matches right at the top: searching `"money"` when `money = 500` lives inside
/// `player.bank` puts `player` (or `player.bank`) at the top with a `StateMatchHint` carrying the path to open
/// straight to `money`.
public enum StateSearch {
    public static let maxDepth = 8

    /// Filters and ranks in-memory entries (recursing into `.dict` and `.list` containers) for both names and values.
    public static func filterAndRank(
        _ entries: [StateEntry],
        query: String,
        names: Bool = true,
        values: Bool = true
    ) -> [StateEntry] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return entries }
        let qNum = q.replacingOccurrences(of: ",", with: "")

        var scored: [(rank: Int, order: Int, entry: StateEntry)] = []
        scored.reserveCapacity(entries.count)

        for (index, entry) in entries.enumerated() {
            var bestRank: Int?
            var bestHint: StateMatchHint?

            if names {
                let lowerName = entry.name.lowercased()
                let idMatch = entry.target.numericID.map { String($0) == qNum } == true
                if lowerName == q || idMatch {
                    bestRank = 0
                } else if lowerName.contains(q) {
                    bestRank = min(bestRank ?? Int.max, 2)
                }
            }

            if values, let leafRank = matchLeafValue(entry.value, q: q, qNum: qNum) {
                bestRank = min(bestRank ?? Int.max, leafRank)
            }

            // Recurse into containers (.dict / .list) for both nested keys and nested leaf values.
            if case .dict = entry.value {
                if let nested = searchNested(value: entry.value, q: q, qNum: qNum, names: names, values: values) {
                    bestRank = min(bestRank ?? Int.max, nested.rank)
                    bestHint = nested.hint
                }
            } else if case .list = entry.value {
                if let nested = searchNested(value: entry.value, q: q, qNum: qNum, names: names, values: values) {
                    bestRank = min(bestRank ?? Int.max, nested.rank)
                    bestHint = nested.hint
                }
            }

            if let rank = bestRank {
                var enriched = entry
                enriched.matchHint = bestHint
                scored.append((rank, index, enriched))
            }
        }

        scored.sort { lhs, rhs in
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            return lhs.order < rhs.order
        }
        return scored.map(\.entry)
    }

    /// Groups deep `.search` hits returned by `.nested` bridges (Ren'Py, Godot, HTML5) under their top-level
    /// containers so searching `"money"` surfaces `player` / `player.bank` at the top with a `StateMatchHint`
    /// pointing directly to `money`, while preserving direct top-level matches as editable rows.
    public static func groupNestedResults(
        hits: [StateEntry],
        query: String,
        names: Bool = true,
        values: Bool = true
    ) -> [StateEntry] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return hits }
        let qNum = q.replacingOccurrences(of: ",", with: "")

        struct Group {
            var rootTarget: StateTarget
            var rootName: String
            var category: StateCategory
            var persistent: Bool
            var directEntry: StateEntry?
            var bestRank: Int
            var bestRelativePath: [String]
            var bestPreview: String
            var nestedMatchCount: Int
            var firstSeen: Int
        }

        var groups: [StateTarget: Group] = [:]
        var standalone: [(rank: Int, order: Int, entry: StateEntry)] = []

        for (index, hit) in hits.enumerated() {
            guard let (rootTarget, rootName, relPath) = splitRoot(for: hit) else {
                let rank = scoreDirect(entry: hit, q: q, qNum: qNum, names: names, values: values)
                standalone.append((rank, index, hit))
                continue
            }

            if relPath.isEmpty {
                let rank = scoreDirect(entry: hit, q: q, qNum: qNum, names: names, values: values)
                if var g = groups[rootTarget] {
                    g.directEntry = hit
                    g.bestRank = min(g.bestRank, rank)
                    groups[rootTarget] = g
                } else {
                    groups[rootTarget] = Group(
                        rootTarget: rootTarget,
                        rootName: rootName,
                        category: hit.category,
                        persistent: hit.persistent,
                        directEntry: hit,
                        bestRank: rank,
                        bestRelativePath: [],
                        bestPreview: "",
                        nestedMatchCount: 0,
                        firstSeen: index
                    )
                }
            } else {
                let leafKey = relPath.last ?? ""
                let rank = scoreNested(leafKey: leafKey, value: hit.value, q: q, qNum: qNum, names: names, values: values)
                let preview = "\(relPath.joined(separator: ".")) = \(shortPreview(hit.value))"
                if var g = groups[rootTarget] {
                    g.nestedMatchCount += 1
                    if g.bestRelativePath.isEmpty || rank < g.bestRank {
                        g.bestRank = min(g.bestRank, rank)
                        g.bestRelativePath = relPath
                        g.bestPreview = preview
                    }
                    groups[rootTarget] = g
                } else {
                    groups[rootTarget] = Group(
                        rootTarget: rootTarget,
                        rootName: rootName,
                        category: hit.category,
                        persistent: hit.persistent,
                        directEntry: nil,
                        bestRank: rank,
                        bestRelativePath: relPath,
                        bestPreview: preview,
                        nestedMatchCount: 1,
                        firstSeen: index
                    )
                }
            }
        }

        var ranked: [(rank: Int, order: Int, entry: StateEntry)] = standalone
        for g in groups.values {
            let hint: StateMatchHint? = g.nestedMatchCount > 0
                ? StateMatchHint(relativePath: g.bestRelativePath, preview: g.bestPreview, matchCount: g.nestedMatchCount)
                : nil
            if var direct = g.directEntry {
                direct.matchHint = hint
                ranked.append((g.bestRank, g.firstSeen, direct))
            } else {
                let container = StateEntry(
                    target: g.rootTarget,
                    name: g.rootName,
                    category: g.category,
                    value: .engineObject(
                        typeName: "Container",
                        summary: g.nestedMatchCount == 1 ? "1 match inside" : "\(g.nestedMatchCount) matches inside"
                    ),
                    editable: false,
                    persistent: g.persistent,
                    matchHint: hint
                )
                ranked.append((g.bestRank, g.firstSeen, container))
            }
        }

        ranked.sort { lhs, rhs in
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            return lhs.order < rhs.order
        }
        return ranked.map(\.entry)
    }

    // MARK: - Helpers

    private static func splitRoot(for entry: StateEntry) -> (StateTarget, String, [String])? {
        switch entry.target {
        case let .renpyStore(store, path) where !path.isEmpty:
            let first = path[0]
            let prefix = store == "store" ? "" : store.replacingOccurrences(of: "store.", with: "") + "."
            return (.renpyStore(name: store, path: [first]), prefix + first, Array(path.dropFirst()))
        case let .renpyPersistent(path) where !path.isEmpty:
            let first = path[0]
            return (.renpyPersistent(path: [first]), "persistent.\(first)", Array(path.dropFirst()))
        case let .scriptVariable(root, path) where !path.isEmpty:
            let first = path[0]
            let rootName = root == "$" || root == "_" ? "\(root)\(first)"
                : root == "window" ? first : "\(root).\(first)"
            return (.scriptVariable(root: root, path: [first]), rootName, Array(path.dropFirst()))
        default:
            return nil
        }
    }

    private static func scoreDirect(entry: StateEntry, q: String, qNum: String, names: Bool, values: Bool) -> Int {
        var best = 6
        if names {
            let lower = entry.name.lowercased()
            if lower == q || entry.target.numericID.map({ String($0) == qNum }) == true {
                best = min(best, 0)
            } else if lower.contains(q) {
                best = min(best, 2)
            }
        }
        if values, let vr = matchLeafValue(entry.value, q: q, qNum: qNum) {
            best = min(best, vr)
        }
        return best
    }

    private static func scoreNested(leafKey: String, value: StateValue, q: String, qNum: String, names: Bool, values: Bool) -> Int {
        var best = 6
        if names {
            let lower = leafKey.lowercased()
            if lower == q {
                best = min(best, 1)
            } else if lower.contains(q) {
                best = min(best, 3)
            }
        }
        if values, let vr = matchLeafValue(value, q: q, qNum: qNum) {
            best = min(best, vr)
        }
        return best
    }

    private static func matchLeafValue(_ value: StateValue, q: String, qNum: String) -> Int? {
        switch value {
        case let .string(text):
            let lower = text.lowercased()
            if lower == q { return 4 }
            if lower.contains(q) { return 5 }
            return nil
        case let .int(n):
            let s = String(n)
            if s == qNum { return 4 }
            if qNum.count >= 2, s.hasPrefix(qNum) { return 5 }
            return nil
        case let .double(d):
            if let num = Double(qNum), num == d { return 4 }
            let s = String(d)
            if qNum.count >= 2, s.hasPrefix(qNum) { return 5 }
            return nil
        case let .bool(on):
            if on, q == "on" || q == "true" { return 4 }
            if !on, q == "off" || q == "false" { return 4 }
            return nil
        default:
            return nil
        }
    }

    private static func searchNested(
        value: StateValue,
        q: String,
        qNum: String,
        names: Bool,
        values: Bool
    ) -> (rank: Int, hint: StateMatchHint)? {
        var bestRank: Int?
        var bestPath: [String] = []
        var bestPreview = ""
        var count = 0

        func walk(_ current: StateValue, path: [String], depth: Int) {
            guard depth < maxDepth else { return }
            switch current {
            case let .dict(map):
                for key in map.keys.sorted() {
                    guard let child = map[key] else { continue }
                    let childPath = path + [key]
                    let keyLower = key.lowercased()
                    var hitRank: Int?
                    if names {
                        if keyLower == q { hitRank = 1 }
                        else if keyLower.contains(q) { hitRank = 3 }
                    }
                    if values, let vr = matchLeafValue(child, q: q, qNum: qNum) {
                        hitRank = min(hitRank ?? Int.max, vr)
                    }
                    if let r = hitRank {
                        count += 1
                        if bestRank == nil || r < bestRank! {
                            bestRank = r
                            bestPath = childPath
                            bestPreview = "\(childPath.joined(separator: ".")) = \(shortPreview(child))"
                        }
                    }
                    walk(child, path: childPath, depth: depth + 1)
                }
            case let .list(items):
                for (i, child) in items.enumerated() {
                    let childPath = path + [String(i)]
                    if values, let vr = matchLeafValue(child, q: q, qNum: qNum) {
                        count += 1
                        if bestRank == nil || vr < bestRank! {
                            bestRank = vr
                            bestPath = childPath
                            bestPreview = "[\(i)] = \(shortPreview(child))"
                        }
                    }
                    walk(child, path: childPath, depth: depth + 1)
                }
            default:
                break
            }
        }

        walk(value, path: [], depth: 0)
        guard let rank = bestRank, count > 0 else { return nil }
        return (rank, StateMatchHint(relativePath: bestPath, preview: bestPreview, matchCount: count))
    }

    private static func shortPreview(_ value: StateValue) -> String {
        switch value {
        case let .bool(b): b ? "On" : "Off"
        case let .int(i): i.formatted()
        case let .double(d): d.formatted()
        case let .string(s): s.count > 28 ? "\"\(s.prefix(27))…\"" : "\"\(s)\""
        case let .list(l): "\(l.count) items"
        case let .dict(d): "\(d.count) values"
        case let .engineObject(type, _): type
        case .unsupported: "Unsupported"
        case .null: "null"
        }
    }
}

private extension StateTarget {
    var numericID: Int? {
        switch self {
        case let .variable(id), let .switch(id), let .item(_, id), let .partyMember(id): id
        case let .actorProperty(id, _): id
        default: nil
        }
    }
}
