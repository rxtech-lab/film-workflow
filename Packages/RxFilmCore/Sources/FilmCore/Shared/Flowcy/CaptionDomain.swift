import Foundation

/// Which end of a caption a timestamp edit applies to.
nonisolated enum CaptionTimestampBoundary: String, CaseIterable, Identifiable, Sendable {
    case start
    case end

    var id: String { rawValue }
}

/// What actually produces a translation.
///
/// Two very different things sit behind this: Apple's `Translation` framework —
/// offline, free, purpose-built, and unavailable outside SwiftUI — and an LLM
/// through `CaptionAIEngine`, which costs tokens but knows the project glossary
/// and can run headless for MCP. Neither is strictly better, so both ship.
nonisolated enum CaptionTranslationEngineKind: String, CaseIterable, Identifiable, Sendable {
    /// Apple's on-device translation. The default.
    case appleTranslation
    /// Whichever AI backend is configured in Settings.
    case aiBackend

    var id: String { rawValue }

    /// Can run without a SwiftUI view attached — which is what MCP needs.
    ///
    /// A `TranslationSession` is only ever vended by the `.translationTask`
    /// modifier, so the Apple engine simply cannot exist in a headless context.
    var supportsHeadless: Bool { self == .aiBackend }

    /// Plain-text name, for strings that have to be concatenated with a model
    /// name. `displayName` is a `LocalizedStringKey` and can't be.
    var shortName: String {
        switch self {
        case .appleTranslation: return "Apple Translation"
        case .aiBackend: return "AI model"
        }
    }

    /// What produced a stored translation, e.g. "AI model · gpt-4o-mini".
    ///
    /// Takes raw values rather than a case because both are read back off a
    /// persisted record, which may name an engine this build no longer has —
    /// showing the stored string beats showing nothing. Empty when neither was
    /// recorded, which is what a translation written before this existed looks
    /// like.
    static func producerDescription(engine: String, model: String) -> String {
        let engineName = CaptionTranslationEngineKind(rawValue: engine)?.shortName ?? engine
        return [engineName, model].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

#if FILM_CORE
nonisolated enum CaptionTranslationAvailability {
    static func displayName(_ code: String) -> String {
        Locale.current.localizedString(forIdentifier: code) ?? code
    }
}
#endif
