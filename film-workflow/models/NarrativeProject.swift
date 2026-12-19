import Foundation
import SwiftData

@Model
final class NarrativeProject: GroupableProject {
    /// Stable identity for MCP, agent targets and timeline references.
    /// A `PersistentIdentifier` is neither stable across launches nor
    /// representable in a scene payload.
    var id: UUID = UUID()

    var name: String
    var createdAt: Date
    var updatedAt: Date
    var groupID: UUID?

    var provider: String
    var sceneDescription: String
    var notes: String
    var context: String
    var azureOutputFormat: String = AzureAudioFormat.mp3.rawValue

    /// Generate captions automatically after each synthesis run. The speech
    /// service supplies only the timings; caption text stays verbatim.
    var captionsEnabled: Bool = false
    /// Empty means "use the narrative default from `CaptionSettings`".
    var captionProviderOverride: String = ""

    var speakers: [NarrativeSpeaker]
    var paragraphs: [NarrativeParagraph]

    /// BCP-47 code of the original script, if tagged. Empty when unspecified.
    var sourceLanguage: String = ""
    /// Currently selected language for transcript editing, generation, and preview.
    /// Empty means the original script.
    var activeLanguage: String = ""
    /// Translated scripts (and optional per-language speaker voice overrides).
    var translations: [NarrativeTranslation] = []

    @Relationship(deleteRule: .cascade, inverse: \GeneratedNarrative.project)
    var generatedFiles: [GeneratedNarrative]

    init(name: String) {
        self.name = name
        self.createdAt = Date()
        self.updatedAt = Date()
        self.groupID = nil
        self.provider = NarrativeProvider.gemini.rawValue
        self.sceneDescription = ""
        self.notes = ""
        self.context = ""
        self.speakers = [
            NarrativeSpeaker(displayName: "Speaker 1", voice: GeminiVoice.achernar.rawValue)
        ]
        self.paragraphs = []
        self.generatedFiles = []
    }

    var providerEnum: NarrativeProvider {
        get { NarrativeProvider(rawValue: provider) ?? .gemini }
        set { provider = newValue.rawValue }
    }

    var azureOutputFormatEnum: AzureAudioFormat {
        get { AzureAudioFormat(rawValue: azureOutputFormat) ?? .mp3 }
        set { azureOutputFormat = newValue.rawValue }
    }

    /// Sorted BCP-47 codes of translated scripts or generated audio takes.
    var supportedLanguages: [String] {
        var codes = Set(translations.map(\.languageCode))
        for file in generatedFiles where !file.languageCode.isEmpty {
            codes.insert(file.languageCode)
        }
        return codes.sorted()
    }

    func translation(for language: String) -> NarrativeTranslation? {
        guard !language.isEmpty else { return nil }
        return translations.first { $0.languageCode == language }
    }

    func effectiveLanguage(_ requested: String) -> String {
        guard !requested.isEmpty, supportedLanguages.contains(requested) else { return "" }
        return requested
    }

    func effectiveParagraphs(for language: String) -> [NarrativeParagraph] {
        guard !language.isEmpty, let variant = translation(for: language), !variant.paragraphs.isEmpty else {
            return paragraphs
        }
        return variant.paragraphs
    }

    func effectiveSpeakers(for language: String) -> [NarrativeSpeaker] {
        guard !language.isEmpty, let variant = translation(for: language), !variant.speakers.isEmpty else {
            return speakers
        }
        return variant.speakers
    }

    func effectiveSceneDescription(for language: String) -> String {
        guard !language.isEmpty, let variant = translation(for: language), !variant.sceneDescription.isEmpty else {
            return sceneDescription
        }
        return variant.sceneDescription
    }

    func effectiveNotes(for language: String) -> String {
        guard !language.isEmpty, let variant = translation(for: language), !variant.notes.isEmpty else {
            return notes
        }
        return variant.notes
    }

    func effectiveContext(for language: String) -> String {
        guard !language.isEmpty, let variant = translation(for: language), !variant.context.isEmpty else {
            return context
        }
        return variant.context
    }

    func generatedFiles(for language: String) -> [GeneratedNarrative] {
        generatedFiles
            .filter { $0.languageCode == language }
            .sorted { $0.createdAt > $1.createdAt }
    }

    func latestGeneratedFile(for language: String) -> GeneratedNarrative? {
        generatedFiles(for: language).first
    }

    func upsertTranslation(_ translation: NarrativeTranslation) {
        guard !translation.languageCode.isEmpty else { return }
        if let index = translations.firstIndex(where: { $0.languageCode == translation.languageCode }) {
            translations[index] = translation
        } else {
            translations.append(translation)
        }
        updatedAt = Date()
    }

    @MainActor
    func removeTranslation(_ language: String, context: ModelContext) {
        guard !language.isEmpty else { return }
        translations.removeAll { $0.languageCode == language }
        if activeLanguage == language { activeLanguage = "" }
        let storage = ProjectStorage.forContainer(context.container)
        for file in generatedFiles where file.languageCode == language {
            storage.deleteFile(at: file.audioFilePath)
            context.delete(file)
        }
        updatedAt = Date()
        try? context.save()
    }
}
