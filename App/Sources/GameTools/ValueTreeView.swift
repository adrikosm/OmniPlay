import GameCore
import GameTools
import RuntimeCore
import SwiftUI

/// A list, a set of values or a game object, one level at a time and a page at a time, in the same layout as
/// Variables. When opened from a recursive search hit (`highlightPath`), the matched child is pinned right at the
/// top in an accent-highlighted section and propagates the remaining path on drill-down.
struct ValueTreeView: View {
    let title: String
    let target: StateTarget
    @State var value: StateValue
    let tools: MutationEngine
    /// Remaining path steps from this container to the search hit (e.g. `["bank", "money"]` -> `["money"]`).
    var highlightPath: [String] = []
    var highlightPreview: String?
    @State private var query = ""
    @State private var error: String?
    @State private var page = StatePage(size: 60)
    /// The bridge's page of children, for `.nested` engines.
    @State private var listed: StateInspectionResult?
    /// Highlighted child fetched directly when it falls outside the current page of a `.nested` container.
    @State private var pinnedEntry: StateEntry?
    @State private var loading = false
    @Wide private var wide

    private var fromBridge: Bool { tools.capabilities.contains(.nested) && target.child("") != nil }

    /// Children read from the value itself, for engines without `.nested`.
    private var derived: [StateEntry] {
        let pairs: [(key: String, value: StateValue)] = switch value {
        case let .list(items): items.enumerated().map { (String($0.offset), $0.element) }
        case let .dict(values): values.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
        default: []
        }
        return pairs.map { child in
            let childTarget = target.child(child.key)
            return StateEntry(
                target: childTarget ?? target, name: child.key, category: .store, value: child.value,
                editable: childTarget != nil && child.value.isPlain, persistent: false
            )
        }
    }

    private var allVisible: [StateEntry] {
        let base = fromBridge ? (listed?.entries ?? []) : derived
        let filtered = query.trimmingCharacters(in: .whitespaces).isEmpty
            ? base
            : StateSearch.filterAndRank(base, query: query, names: true, values: true)
        return fromBridge ? filtered : Array(filtered.dropFirst(page.offset).prefix(page.size))
    }

    private var highlightedKey: String? { highlightPath.first }
    private var remainingHighlight: [String] { Array(highlightPath.dropFirst()) }

    /// The pinned child matching `highlightPath.first`, enriched with any remaining path hint for multi-level drill-down.
    private var highlighted: StateEntry? {
        guard let key = highlightedKey, query.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        let base = pinnedEntry ?? (fromBridge ? listed?.entries : derived)?.first { $0.name == key }
        guard var entry = base else { return nil }
        if !remainingHighlight.isEmpty {
            let suffix = remainingHighlight.joined(separator: ".")
            entry.matchHint = StateMatchHint(
                relativePath: remainingHighlight,
                preview: highlightPreview ?? suffix,
                matchCount: 1
            )
        }
        return entry
    }

    private var shown: [StateEntry] {
        guard let key = highlighted?.name else { return allVisible }
        return allVisible.filter { $0.name != key }
    }

    private var hasMore: Bool {
        if !query.trimmingCharacters(in: .whitespaces).isEmpty { return false }
        return fromBridge ? listed?.hasMore ?? false : page.offset + page.size < derived.count
    }

    private var total: Int? {
        if !query.trimmingCharacters(in: .whitespaces).isEmpty { return allVisible.count }
        return fromBridge ? listed?.total : derived.count
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.s3) {
                    Color.clear.frame(height: 0).id("top")
                    SearchField(text: $query, prompt: "Filter inside \(title)")
                    if let error {
                        Text(error).font(.footnote).foregroundStyle(Theme.danger)
                    }
                    if let match = highlighted {
                        VStack(alignment: .leading, spacing: Theme.s2) {
                            Text("Matched")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(Theme.accent)
                            GlassSection {
                                rowView(for: match, propagateHighlight: true)
                            }
                            .overlay(
                                RoundedRectangle(cornerRadius: Theme.listRadius, style: .continuous)
                                    .strokeBorder(Theme.accent.opacity(0.65), lineWidth: 1.5)
                                    .allowsHitTesting(false)
                            )
                        }
                    }
                    if shown.isEmpty, highlighted == nil, !loading {
                        Text(query.isEmpty ? "Nothing inside." : "No match for \"\(query)\".")
                            .font(.subheadline).foregroundStyle(Theme.textSecondary).padding(.vertical, Theme.s4)
                    }
                    ValueColumns(entries: shown, wide: wide) { entry in
                        rowView(for: entry, propagateHighlight: false)
                    }
                    .rise(0)
                    PageBar(page: page, hasMore: hasMore, total: total, loading: loading) { next in
                        page = next
                        proxy.scrollTo("top", anchor: .top)
                    }
                }
                .padding(.horizontal, Theme.s4)
                .padding(.vertical, Theme.s3)
            }
            .modifier(BackToTopPastEnd(proxy: proxy))
        }
        .scrollDismissesKeyboard(.interactively)
        .keyboardDoneToolbar()
        .canvas()
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .overlay {
            if loading, shown.isEmpty, highlighted == nil {
                ProgressView()
            }
        }
        .task(id: page) { await reload() }
    }

    private func rowView(for entry: StateEntry, propagateHighlight: Bool) -> some View {
        VariableRow(
            entry: entry,
            live: tools.watched[entry.target] ?? tools.frozen[entry.target],
            tools: tools,
            error: nil,
            highlightPath: propagateHighlight ? remainingHighlight : [],
            highlightPreview: propagateHighlight ? highlightPreview : nil
        ) { operation in
            let result = await tools.apply(operation, to: entry.target)
            if result.result == .rejected {
                error = result.validation.first?.message
            } else {
                error = nil
                await reload()
            }
        }
    }

    /// The current page again after a change: from the bridge, or the whole value for engines without children.
    private func reload() async {
        loading = true
        defer { loading = false }
        do {
            if fromBridge {
                listed = try await tools.inspector.inspect(.children(of: target, page: page))
                if let key = highlightedKey {
                    if let hit = listed?.entries.first(where: { $0.name == key }) {
                        pinnedEntry = hit
                    } else if let childTarget = target.child(key),
                              var fetched = try? await tools.inspector.inspect(.get(childTarget)).entries.first {
                        fetched.name = key
                        pinnedEntry = fetched
                    }
                }
            } else if let refreshed = try await tools.inspector.inspect(.get(target)).entries.first?.value {
                value = refreshed
            }
        } catch StateBridgeError.timedOut {
            error = "The game did not answer in time. Resume it for a moment, then try again."
        } catch {
            self.error = "This value is not available: \(error.localizedDescription)"
        }
    }
}

extension StateCategory {
    var title: String {
        switch self {
        case .variables: "Variables"
        case .switches: "Switches"
        case .selfSwitches: "Self switches"
        case .items: "Items"
        case .weapons: "Weapons"
        case .armors: "Armor"
        case .party: "Party"
        case .actors: "Actors"
        case .system: "Gold & system"
        case .store: "Store"
        case .persistent: "Persistent"
        case .labels: "Labels"
        case .storage: "Storage"
        case .enemies: "Enemies"
        case .maps: "Maps"
        }
    }
}

extension StateTarget {
    /// The number players know a value by in RPG Maker's editor.
    var number: Int? {
        switch self {
        case let .variable(id), let .switch(id), let .item(_, id), let .partyMember(id): id
        case let .actorProperty(id, _): id
        default: nil
        }
    }

    var shortDescription: String {
        switch self {
        case let .variable(id): "Variable \(id)"
        case let .switch(id): "Switch \(id)"
        case .gold: "Gold"
        case let .item(kind, id): "\(kind.rawValue.capitalized) \(id)"
        case let .renpyStore(store, path): (store == "store" ? "" : store.replacingOccurrences(of: "store.", with: "") + ".") + path
            .joined(separator: ".")
        case let .renpyPersistent(path): "persistent." + path.joined(separator: ".")
        case let .scriptVariable(root, path): ([root] + path).joined(separator: ".")
        default: "Value"
        }
    }

    /// The target one level down, for values that can be edited by path.
    func child(_ key: String) -> StateTarget? {
        switch self {
        case let .renpyStore(name, path): .renpyStore(name: name, path: path + [key])
        case let .renpyPersistent(path): .renpyPersistent(path: path + [key])
        case let .scriptVariable(root, path): .scriptVariable(root: root, path: path + [key])
        default: nil
        }
    }
}

extension StateValue {
    var shortText: String {
        switch self {
        case let .bool(b): b ? "On" : "Off"
        case let .int(i): i.formatted()
        case let .double(d): d.formatted()
        case let .string(s): "“\(s)”"
        case let .list(l): l.count == 1 ? "1 item" : "\(l.count) items"
        case let .dict(d): d.count == 1 ? "1 value" : "\(d.count) values"
        case let .engineObject(type, _): type
        case .unsupported: "Unsupported"
        case .null: "—"
        }
    }

    var isText: Bool {
        if case .string = self {
            true
        } else {
            false
        }
    }

    var isInt: Bool {
        if case .int = self {
            true
        } else {
            false
        }
    }

    var isPlain: Bool {
        switch self {
        case .bool, .int, .double, .string: true
        default: false
        }
    }

    /// Typed text as a value of this value's kind.
    func parse(_ text: String) -> StateValue? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        switch self {
        case .int: return Int(trimmed.replacingOccurrences(of: ",", with: "")).map(StateValue.int)
        case .double: return Double(trimmed).map(StateValue.double)
        case .string: return .string(text)
        default: return nil
        }
    }
}
