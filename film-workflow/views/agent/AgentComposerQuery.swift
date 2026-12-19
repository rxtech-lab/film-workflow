import Foundation

/// Ranges here and in the editor are UTF-16 ranges in the unsent draft.
struct AgentComposerQuery: Equatable {
    let trigger: Character
    let search: String
    let range: NSRange

    init?(draft: String, selection: NSRange) {
        guard selection.length == 0, selection.location <= draft.utf16.count,
              let caret = Range(selection, in: draft)?.lowerBound else { return nil }
        let before = draft[..<caret]
        guard let start = before.lastIndex(where: { $0 == "@" || $0 == "/" }),
              start == draft.startIndex || draft[draft.index(before: start)].isWhitespace else { return nil }
        let query = before[before.index(after: start)...]
        // Support multi-word names, but never reopen on an inserted chip,
        // a footage token, an email address, or a previous line.
        guard !query.contains(where: { $0.isNewline || "[]:".contains($0) }),
              query.first != " ", draft[start] != "/" || !query.contains(" ") else { return nil }
        trigger = draft[start]
        search = String(query)
        range = NSRange(start..<caret, in: draft)
    }

    func applying(_ suggestion: AgentSuggestion, to draft: String) -> (text: String, selection: NSRange) {
        var insertion = suggestion.insertion
        if !insertion.isEmpty {
            let tail = (draft as NSString).substring(from: NSMaxRange(range))
            if tail.isEmpty || tail.first?.isWhitespace == false { insertion.append(" ") }
        }
        let result = (draft as NSString).replacingCharacters(in: range, with: insertion)
        return (result, NSRange(location: range.location + insertion.utf16.count, length: 0))
    }

    func suggestions(targets: [AgentTargetOption], filter: AgentSuggestion.Filter) -> [AgentSuggestion] {
        if trigger == "/" {
            return AgentSlashCommand.allCases
                .filter { $0.rawValue.hasPrefix(search.lowercased()) }
                .map(AgentSuggestion.command)
        }

        func matches(_ text: String) -> Bool { search.isEmpty || text.localizedCaseInsensitiveContains(search) }
        var items: [AgentSuggestion] = []
        if filter != .footage {
            for preset in AgentPreset.all where filter == .all || filter == .category(preset.category) {
                if matches(preset.name) || matches(preset.category.rawValue) {
                    items.append(.preset(preset))
                }
            }
        }
        if filter == .all || filter == .footage {
            items += targets.filter { matches($0.name) }.map(AgentSuggestion.footage)
        }
        return items
    }
}

enum AgentSuggestion: Identifiable {
    case preset(AgentPreset)
    case footage(AgentTargetOption)
    case command(AgentSlashCommand)

    enum Filter: Hashable {
        case all, category(AgentPreset.Category), footage

        var title: String {
            switch self {
            case .all: String(localized: "All")
            case .category(let category): category.rawValue
            case .footage: String(localized: "Footage")
            }
        }
    }

    var id: String {
        switch self {
        case .preset(let preset): preset.id
        case .footage(let target): target.id
        case .command(let command): command.command
        }
    }

    var section: String {
        switch self {
        case .preset(let preset): preset.category.rawValue
        case .footage: Filter.footage.title
        case .command: String(localized: "Commands")
        }
    }

    var insertion: String {
        switch self {
        case .preset(let preset): preset.token
        case .footage(let target): target.token
        case .command: ""
        }
    }
}
