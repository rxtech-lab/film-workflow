import Foundation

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

extension ProjectLanguageBadge {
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
