import SwiftUI

struct AgentSuggestionPicker: View {
    let items: [AgentSuggestion]
    let showCategories: Bool
    let hasFootage: Bool
    @Binding var filter: AgentSuggestion.Filter
    @Binding var highlighted: Int
    let choose: (AgentSuggestion) -> Void

    var body: some View {
        VStack(spacing: 6) {
            if showCategories {
                SuggestionFilters(hasFootage: hasFootage, filter: $filter)
            }
            if items.isEmpty {
                Text("No matches").foregroundStyle(.secondary)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                                Button {
                                    choose(item)
                                } label: {
                                    HStack {
                                        switch item {
                                        case .preset(let preset):
                                            AgentPresetThumbnail(preset: preset)
                                                .frame(width: 32, height: 32)
                                                .clipShape(.rect(cornerRadius: 5))
                                            Text(preset.name)
                                        case .footage(let target):
                                            Label(target.name, systemImage: "film")
                                        case .command(let command):
                                            Text(command.command)
                                        }
                                        Spacer()
                                        Text(item.section).font(.caption).foregroundStyle(.secondary)
                                    }
                                    .lineLimit(1)
                                    .padding(6)
                                    .background(Color.accentColor.opacity(index == highlighted ? 0.2 : 0),
                                                in: .rect(cornerRadius: 6))
                                    .contentShape(.rect)
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("agent-preset-option-\(item.id)")
                                .id(item.id)
                            }
                        }
                    }
                    .frame(maxHeight: 220)
                    .onChange(of: highlighted) { _, index in
                        if items.indices.contains(index) {
                            proxy.scrollTo(items[index].id)
                        }
                    }
                }
            }
        }
        .padding(8)
        .background(.regularMaterial, in: .rect(cornerRadius: 12))
    }
}

private struct SuggestionFilters: View {
    let hasFootage: Bool
    @Binding var filter: AgentSuggestion.Filter

    private var filters: [AgentSuggestion.Filter] {
        [.all] + AgentPreset.Category.allCases.map(AgentSuggestion.Filter.category)
            + (hasFootage ? [.footage] : [])
    }

    var body: some View {
        ScrollView(.horizontal) {
            HStack {
                ForEach(filters, id: \.self) { option in
                    Button(option.title) { filter = option }
                        .buttonStyle(.bordered)
                        .tint(filter == option ? Color.accentColor : .secondary)
                        .accessibilityIdentifier("agent-preset-filter-\(option.title)")
                }
            }
        }
        .scrollIndicators(.hidden)
    }
}
