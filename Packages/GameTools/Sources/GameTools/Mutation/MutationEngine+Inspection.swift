import RuntimeCore

public extension MutationEngine {
    func readAll(_ category: StateCategory, limit: Int = .max) async throws -> [StateEntry] {
        guard limit > 0 else { return [] }
        var all: [StateEntry] = []
        var next = StatePage(size: 1000)
        while true {
            let result = try await list(category, query: nil, page: next)
            all += result.entries
            try Task.checkCancellation()
            guard result.hasMore, !result.entries.isEmpty, all.count < limit else { return Array(all.prefix(limit)) }
            next = next.next
        }
    }

    /// One paged read for ordinary values. A search or a bookmark can also point inside an object,
    /// where the category list only reports its parent. Read those targets by their full path.
    func currentValues(in category: StateCategory, for snapshot: [StateTarget: StateValue]) async throws -> [StateEntry] {
        let all = try await readAll(category, limit: Self.rememberLimit)
        let current = all.filter { snapshot[$0.target] != nil }
        let missing = Set(snapshot.keys).subtracting(current.map(\.target))
        var extra: [StateEntry] = []
        for target in missing {
            try Task.checkCancellation()
            switch target {
            case let .renpyStore(_, path), let .renpyPersistent(path), let .scriptVariable(_, path):
                guard path.count > 1 || all.count >= Self.rememberLimit else { continue }
            default:
                guard all.count >= Self.rememberLimit else { continue }
            }
            do {
                if var entry = try await inspector.inspect(.get(target)).entries.first {
                    switch target {
                    case let .renpyStore(store, path):
                        entry.name = (store == "store" ? "" : store + ".") + path.joined(separator: ".")
                    case let .renpyPersistent(path):
                        entry.name = "persistent." + path.joined(separator: ".")
                        entry.persistent = true
                    case let .scriptVariable(root, path):
                        entry.name = ([root] + path).joined(separator: ".")
                    default: break
                    }
                    extra.append(entry)
                }
            } catch StateBridgeError.engine {
                // A child can disappear when a game replaces a container. Keep the rest of the list.
                continue
            }
        }
        return current + extra.sorted { $0.name < $1.name }
    }
}
