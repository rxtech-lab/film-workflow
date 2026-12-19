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

/// Identifies any translatable item in a film.
nonisolated enum ProjectTranslationTarget: Identifiable, Hashable, Sendable {
    case remotion(UUID)
    case narrative(UUID)
    case caption(UUID)
    case sequence(UUID)
    /// A 3D film: its text objects are translated and rendered once per language.
    case blender(UUID)

    var id: String {
        switch self {
        case .remotion(let uuid): return "remotion:\(uuid.uuidString)"
        case .narrative(let uuid): return "narrative:\(uuid.uuidString)"
        case .caption(let uuid): return "caption:\(uuid.uuidString)"
        case .sequence(let uuid): return "sequence:\(uuid.uuidString)"
        case .blender(let uuid): return "blender:\(uuid.uuidString)"
        }
    }

    var uuid: UUID {
        switch self {
        case .remotion(let id), .narrative(let id), .caption(let id), .sequence(let id), .blender(let id): return id
        }
    }

    var footageKind: FootageKind {
        switch self {
        case .remotion: return .remotion
        case .narrative: return .narration
        case .caption: return .caption
        case .sequence: return .sequence
        case .blender: return .imported
        }
    }

    var libraryItemID: LibraryItemID {
        LibraryItemID(kind: footageKind, id: uuid)
    }

    var agentTarget: AgentTarget {
        switch self {
        case .remotion(let id): return AgentTarget(kind: .remotion, projectUUID: id)
        case .narrative(let id): return AgentTarget(kind: .narrative, projectUUID: id)
        case .caption(let id): return AgentTarget(kind: .caption, projectUUID: id)
        case .sequence(let id): return AgentTarget(kind: .sequence, projectUUID: id)
        case .blender(let id): return AgentTarget(kind: .blender, projectUUID: id)
        }
    }

    init?(libraryItem: LibraryItemID) {
        switch libraryItem.kind {
        case .remotion: self = .remotion(libraryItem.id)
        case .narration: self = .narrative(libraryItem.id)
        case .caption: self = .caption(libraryItem.id)
        case .sequence: self = .sequence(libraryItem.id)
        // Only 3D films offer languages among imported footage.
        case .imported: self = .blender(libraryItem.id)
        default: return nil
        }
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

    /// Human-readable label for menus and pickers. Empty `code` means the original language.
    static func displayName(_ code: String, sourceLanguage: String = "") -> String {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            if !sourceLanguage.isEmpty {
                return String(localized: "Original (\(CaptionTranslationAvailability.displayName(sourceLanguage)))")
            }
            return String(localized: "Original")
        }
        return CaptionTranslationAvailability.displayName(trimmed)
    }

    /// Common + system-supported BCP-47 language choices, deduplicated and sorted by display name.
    @MainActor
    static func availableTargetCodes(excluding sourceCode: String = "", including existing: [String] = []) -> [String] {
        var set = Set(CaptionLanguage.commonCodes)
        set.formUnion(CaptionTranslationAvailability.shared.supportedTargets)
        set.formUnion(existing.filter { !$0.isEmpty })
        if !sourceCode.isEmpty { set.remove(sourceCode) }
        return set.sorted {
            CaptionTranslationAvailability.displayName($0)
                .localizedCaseInsensitiveCompare(CaptionTranslationAvailability.displayName($1)) == .orderedAscending
        }
    }
}
