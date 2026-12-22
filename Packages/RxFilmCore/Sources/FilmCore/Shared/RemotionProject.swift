import Foundation
import SwiftData

@Model
final class RemotionProject: GroupableProject {
    var id: UUID
    var marketplaceItemId: String?
    var name: String
    var createdAt: Date
    var updatedAt: Date
    var groupID: UUID?

    var text: String
    var durationSeconds: Double
    var themeColorHex: String
    var imagePaths: [String]
    var referenceImagePath: String?
    var audioFilePaths: [String] = []
    var prompt: String = ""

    var compositionWidth: Int = 1920
    var compositionHeight: Int = 1080
    var compositionFps: Int = 30

    var compositionSource: String

    /// True when the composition leaves its background clear so it can be
    /// layered over other footage. Renders used on the timeline keep alpha
    /// either way; this drives the seed template, the agent guidance and
    /// standalone export (ProRes 4444 instead of MP4).
    var transparentBackground: Bool = false

    /// True when the composition was created through the MCP `footage_create`
    /// tool, which seeds a default composition and starts the preview
    /// immediately. Such items never show the "Generate Initial Composition"
    /// button.
    var createdViaMCP: Bool = false

    /// BCP-47 code of the original composition text, if tagged. Empty when unspecified.
    var sourceLanguage: String = ""
    /// Currently selected language for preview, editing, and timeline playback.
    /// Empty means the original source (`src/`).
    var activeLanguage: String = ""
    /// Translated variants of this composition stored under `translations/<lang>/`.
    var translations: [RemotionTranslation] = []

    /// On-disk Remotion project folder inside the film package.
    var projectDir: URL {
        ProjectStorage.for(model: self).remotionProjectDir(id: id)
    }

    /// Sorted BCP-47 codes of translated variants on this composition.
    var supportedLanguages: [String] {
        translations.map(\.languageCode).sorted()
    }

    func translation(for language: String) -> RemotionTranslation? {
        guard !language.isEmpty else { return nil }
        return translations.first { $0.languageCode == language }
    }

    /// Returns `requested` when a translation for it exists on this composition, else `""` (original).
    func effectiveLanguage(_ requested: String) -> String {
        guard !requested.isEmpty, translation(for: requested) != nil else { return "" }
        return requested
    }

    /// On-disk project directory for a given language (`""` = original root dir).
    func projectDir(for language: String) -> URL {
        let resolved = effectiveLanguage(language)
        guard !resolved.isEmpty else { return projectDir }
        return projectDir.appendingPathComponent("translations/\(resolved)", isDirectory: true)
    }

    /// Raw on-disk folder path for `language` even before its translation entry is saved.
    func translationDir(for language: String) -> URL {
        guard !language.isEmpty else { return projectDir }
        return projectDir.appendingPathComponent("translations/\(language)", isDirectory: true)
    }

    /// On-disk directory for `activeLanguage`, falling back to original when unset or missing.
    var activeProjectDir: URL {
        projectDir(for: activeLanguage)
    }

    func compositionSource(for language: String) -> String {
        let resolved = effectiveLanguage(language)
        guard !resolved.isEmpty else { return compositionSource }
        return translation(for: resolved)?.compositionSource ?? compositionSource
    }

    var activeCompositionSource: String {
        compositionSource(for: activeLanguage)
    }

    func upsertTranslation(
        languageCode: String,
        compositionSource: String,
        engine: String = "",
        model: String = ""
    ) {
        guard !languageCode.isEmpty else {
            self.compositionSource = compositionSource
            self.updatedAt = Date()
            return
        }
        if let index = translations.firstIndex(where: { $0.languageCode == languageCode }) {
            translations[index].compositionSource = compositionSource
            translations[index].updatedAt = Date()
            if !engine.isEmpty { translations[index].engine = engine }
            if !model.isEmpty { translations[index].model = model }
        } else {
            translations.append(RemotionTranslation(
                languageCode: languageCode,
                compositionSource: compositionSource,
                updatedAt: Date(),
                engine: engine,
                model: model
            ))
        }
        updatedAt = Date()
    }

    /// Prepares `<projectDir>/translations/<language>/` with its own `src/` (seeded from original
    /// if empty) and a `public` symlink pointing to the shared `<projectDir>/public`.
    @discardableResult
    func prepareTranslationDirectory(for language: String) throws -> URL {
        guard !language.isEmpty else { return projectDir }
        let fm = FileManager.default
        let targetDir = translationDir(for: language)
        try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)

        // Ensure shared public/ exists and symlink translations/<lang>/public -> ../../public
        let sharedPublic = projectDir.appendingPathComponent("public", isDirectory: true)
        try fm.createDirectory(at: sharedPublic, withIntermediateDirectories: true)
        let localPublic = targetDir.appendingPathComponent("public", isDirectory: true)
        if !fm.fileExists(atPath: localPublic.path) {
            try? fm.removeItem(at: localPublic)
            try fm.createSymbolicLink(atPath: localPublic.path, withDestinationPath: "../../public")
        }

        // Seed src/ from original if not yet created.
        let targetSrc = targetDir.appendingPathComponent("src", isDirectory: true)
        let targetComp = targetSrc.appendingPathComponent("Composition.tsx")
        if !fm.fileExists(atPath: targetComp.path) {
            let originalSrc = projectDir.appendingPathComponent("src", isDirectory: true)
            if fm.fileExists(atPath: originalSrc.path) {
                try? fm.removeItem(at: targetSrc)
                try fm.copyItem(at: originalSrc, to: targetSrc)
            } else {
                try fm.createDirectory(at: targetSrc, withIntermediateDirectories: true)
                if !compositionSource.isEmpty {
                    try compositionSource.write(to: targetComp, atomically: true, encoding: .utf8)
                }
            }
        }
        #if os(macOS)
        try RemotionRuntime.scaffold(at: targetDir, includeComposition: false)
        #endif
        return targetDir
    }

    #if !FILM_CORE
    @MainActor
    func removeTranslation(_ language: String, context: ModelContext) {
        guard !language.isEmpty else { return }
        translations.removeAll { $0.languageCode == language }
        if activeLanguage == language { activeLanguage = "" }
        try? FileManager.default.removeItem(at: translationDir(for: language))
        #if os(macOS)
        for render in RemotionRenderService.renders(for: self, context: context) where render.languageCode == language {
            RemotionRenderService.delete(render, context: context)
        }
        #endif
        updatedAt = Date()
        try? context.save()
        NotificationCenter.default.post(name: .remotionPreviewChanged, object: nil,
                                        userInfo: ["directory": projectDir.standardizedFileURL])
    }

    #endif

    init(name: String) {
        self.id = UUID()
        self.name = name
        self.createdAt = Date()
        self.updatedAt = Date()
        self.groupID = nil
        self.text = ""
        self.durationSeconds = 5
        self.themeColorHex = "#1E1E1E"
        self.imagePaths = []
        self.referenceImagePath = nil
        self.audioFilePaths = []
        self.prompt = ""
        self.compositionWidth = 1920
        self.compositionHeight = 1080
        self.compositionFps = 30
        self.compositionSource = ""
        self.createdViaMCP = false
        self.transparentBackground = false
    }
}
