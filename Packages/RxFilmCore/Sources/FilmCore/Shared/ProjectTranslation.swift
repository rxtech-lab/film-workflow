import Foundation

/// A translated variant of a `RemotionProject` stored alongside its original source.
/// Its on-disk files live under `<projectDir>/translations/<languageCode>/src/`.
nonisolated struct RemotionTranslation: Codable, Identifiable, Hashable, Sendable {
    var id: UUID = UUID()
    /// Normalized BCP-47 language code, e.g. `"zh-Hans"`, `"ja"`, `"es"`.
    var languageCode: String
    /// Mirror of `translations/<languageCode>/src/Composition.tsx`.
    var compositionSource: String = ""
    var updatedAt: Date = Date()
    var engine: String = ""
    var model: String = ""

    var producerDescription: String {
        [engine, model].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

/// A translated variant of a `NarrativeProject`'s script and optional per-language speaker voice overrides.
nonisolated struct NarrativeTranslation: Codable, Identifiable, Hashable, Sendable {
    var id: UUID = UUID()
    /// Normalized BCP-47 language code, e.g. `"zh-Hans"`, `"ja"`, `"es"`.
    var languageCode: String
    var paragraphs: [NarrativeParagraph] = []
    var sceneDescription: String = ""
    var notes: String = ""
    var context: String = ""
    /// Optional speaker overrides (e.g. target-language Azure voices). When empty,
    /// generation falls back to the base `NarrativeProject.speakers`.
    var speakers: [NarrativeSpeaker] = []
    var updatedAt: Date = Date()
    var engine: String = ""
    var model: String = ""

    var producerDescription: String {
        [engine, model].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

/// Which components of a sequence should be translated when translating a `SequenceProject`.
nonisolated struct SequenceTranslationScope: Hashable, Sendable {
    /// Translate Remotion video/motion clips referenced by the sequence.
    var includeVideo: Bool = true
    /// Translate Narrative projects referenced by narration clips on the sequence (and synthesize audio).
    var includeNarrative: Bool = true
    /// Translate Caption projects referenced by caption clips on the sequence.
    var includeCaption: Bool = true

    var isEmpty: Bool { !includeVideo && !includeNarrative && !includeCaption }

    var summaryParts: [String] {
        var parts: [String] = []
        if includeVideo { parts.append(String(localized: "Video")) }
        if includeNarrative { parts.append(String(localized: "Narrative")) }
        if includeCaption { parts.append(String(localized: "Captions")) }
        return parts
    }
}

/// Formatting helpers for compact language badges and menu labels across cards and inspectors.
nonisolated enum ProjectLanguageBadge {
    /// Short uppercase tag for compact badges, e.g. `"EN"`, `"ZH-S"`, `"ZH-T"`, `"JA"`.
    static func shortCode(_ code: String) -> String {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return String(localized: "Orig") }
        let normalized = (try? CaptionLanguage.normalized(trimmed)) ?? trimmed
        switch normalized {
        case "zh-Hans": return "ZH-S"
        case "zh-Hant": return "ZH-T"
        default:
            let parts = normalized.split(separator: "-")
            if parts.count == 1 { return parts[0].uppercased() }
            if normalized.count <= 5 { return normalized.uppercased() }
            return parts[0].uppercased()
        }
    }
}
