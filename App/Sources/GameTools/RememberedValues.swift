import GameCore
import GameTools
import RuntimeCore
import SwiftUI

/// The same session list is reachable from Game Tools, Cheats and the full variables browser.
struct RememberedValuesLink: View {
    let tools: MutationEngine
    let game: GameID?

    var body: some View {
        let count = tools.remembered.values.reduce(0) { $0 + $1.count }
        if count > 0 {
            GlassSection {
                NavigationLink {
                    RememberedValuesView(tools: tools, game: game)
                } label: {
                    ListRow(
                        icon: "bookmark.fill",
                        title: "Remembered values",
                        subtitle: "\(count.formatted()) saved for this session"
                    ) { Chevron() }
                }
                .buttonStyle(.row)
            }
        }
    }
}

struct RememberedValuesView: View {
    let tools: MutationEngine
    let game: GameID?

    var body: some View {
        VariablesView(
            tools: tools,
            categories: tools.capabilities.categories.filter { tools.remembered[$0] != nil },
            title: "Remembered values",
            cheatsFor: game,
            rememberedOnly: true
        )
    }
}

extension VariablesView {
    enum FindMode: String, CaseIterable {
        case all, changed, up, down, equals

        var title: String {
            switch self {
            case .all: "All"
            case .changed: "Changed"
            case .up: "Went up"
            case .down: "Went down"
            case .equals: "Equals…"
            }
        }

        func keeps(_ now: StateValue, was: StateValue, equals: Double? = nil) -> Bool {
            switch self {
            case .all: return true
            case .changed: return now != was
            case .up, .down:
                if case let .int(a) = now, case let .int(b) = was {
                    return self == .up ? a > b : a < b
                }
                guard let a = now.number, let b = was.number else { return false }
                return self == .up ? a > b : a < b
            case .equals: return equals != nil && now.number == equals
            }
        }
    }
}

struct ValueComparison: View {
    let before: StateValue
    let now: StateValue

    var body: some View {
        Group {
            if before == now {
                Label("Unchanged", systemImage: "equal").foregroundStyle(Theme.textSecondary)
            } else if VariablesView.FindMode.up.keeps(now, was: before) {
                Label("Up from \(before.shortText)", systemImage: "arrow.up").foregroundStyle(Theme.success)
            } else if VariablesView.FindMode.down.keeps(now, was: before) {
                Label("Down from \(before.shortText)", systemImage: "arrow.down").foregroundStyle(Theme.dangerText)
            } else {
                Label("Changed from \(before.shortText)", systemImage: "arrow.right").foregroundStyle(Theme.textSecondary)
            }
        }
        .font(.footnote.monospacedDigit())
        .lineLimit(1)
        .padding(.bottom, Theme.s1)
    }
}

struct RememberedFilter: View {
    @Binding var find: VariablesView.FindMode
    @Binding var equals: String
    let matches: Int
    let count: Int
    let forget: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.s2) {
            ScrollView(.horizontal) {
                GlassSegmentBar(items: VariablesView.FindMode.allCases.map { ($0, $0.title) }, selection: $find).fixedSize()
            }
            .scrollIndicators(.hidden)
            .scrollClipDisabled()
            .accessibilityLabel("Show values that")
            if find == .equals {
                TextField("Number", text: $equals)
                    .keyboardType(.numbersAndPunctuation)
                    .font(Theme.value)
                    .foregroundStyle(Theme.textPrimary)
                    .padding(.horizontal, Theme.s3)
                    .frame(maxWidth: 220, minHeight: 44)
                    .glass(radius: Theme.fieldRadius)
                    .accessibilityLabel("Equals this number")
                    .transition(.opacity)
            }
            HStack(spacing: Theme.s3) {
                Text("\(matches.formatted()) of \(count.formatted()) match")
                    .font(.footnote.monospacedDigit()).foregroundStyle(Theme.textSecondary)
                    .contentTransition(.numericText())
                Spacer(minLength: Theme.s2)
                Button("Forget values", action: forget)
                    .buttonStyle(.link)
                    .font(.footnote)
            }
        }
        .animation(Theme.snap, value: find)
    }
}
