import Foundation

nonisolated extension AgentPreset {
    /// Only these tokens are stored in the per-thread draft. Thumbnails and
    /// outgoing directions are derived from them, including after undo or paste.
    var token: String { "@[\(id)]" }
    var label: String { "@\(name)" }

    private static let byToken = Dictionary(uniqueKeysWithValues: all.map { ($0.token, $0) })

    /// The SDK composer edits plain text. Brackets keep a typed @name
    /// distinct from a deliberate preset and allow multi-word names.
    private var editorToken: String { "@[\(name)]" }

    static func editorText(_ draft: String) -> String {
        replacingMentions(in: draft, with: \.editorToken)
    }

    static func portableText(_ text: String) -> String {
        guard text.contains("@[") else { return text }
        var draft = text
        for preset in all where draft.contains(preset.editorToken) {
            draft = draft.replacingOccurrences(of: preset.editorToken, with: preset.token)
        }
        return draft
    }

    static func mentions(in text: String) -> [(range: NSRange, preset: AgentPreset)] {
        guard text.contains("@[") else { return [] }
        return text.matches(of: /@\[[a-z0-9]+-[0-9]+\]/).compactMap { match in
            guard let preset = byToken[String(match.output)] else { return nil }
            return (NSRange(match.range, in: text), preset)
        }
    }

    static func selected(in text: String) -> [AgentPreset] {
        var seen = Set<String>()
        return mentions(in: text).compactMap { seen.insert($0.preset.id).inserted ? $0.preset : nil }
    }

    // Send readable directions inline. This travels through every SDK backend,
    // including queued turns, steering, and history replay. Only collapse exact
    // catalog expansions so that other user-written instructions stay visible.
    private var expanded: String { "\(label) (\(category.rawValue) preset: \(prompt))" }

    static func agentText(_ draft: String) -> String {
        replacingMentions(in: draft, with: \.expanded)
    }

    static func draftText(_ sent: String) -> String {
        guard sent.contains(" preset: ") else { return sent }
        var draft = sent
        for preset in all where draft.contains(preset.label) {
            draft = draft.replacingOccurrences(of: preset.expanded, with: preset.token)
        }
        return draft
    }

    static func displayText(_ sent: String) -> String {
        replacingMentions(in: draftText(sent), with: \.label)
    }

    private static func replacingMentions(in draft: String, with key: KeyPath<AgentPreset, String>) -> String {
        let matches = mentions(in: draft)
        guard !matches.isEmpty else { return draft }
        let result = NSMutableString(string: draft)
        for (range, preset) in matches.reversed() {
            result.replaceCharacters(in: range, with: preset[keyPath: key])
        }
        return result as String
    }

    /// One thumbnail represents every occurrence of this preset in the draft.
    func removing(from draft: String, selection: NSRange) -> (text: String, selection: NSRange) {
        let result = NSMutableString(string: draft)
        var start = selection.location
        var end = NSMaxRange(selection)
        for (range, preset) in Self.mentions(in: draft).reversed() where preset == self {
            var deletion = range
            if NSMaxRange(range) < result.length, result.character(at: NSMaxRange(range)) == 32,
               range.location == 0 || result.character(at: range.location - 1) == 32 {
                deletion.length += 1
            }
            result.deleteCharacters(in: deletion)
            start -= min(deletion.length, max(0, start - deletion.location))
            end -= min(deletion.length, max(0, end - deletion.location))
        }
        return (result as String, NSRange(start..<end))
    }
}
