import Foundation
import SwiftData
import UniformTypeIdentifiers

extension URL {
    nonisolated var isBlenderProject: Bool { pathExtension.lowercased() == "blend" }
}

extension UTType {
    static var blenderProject: UTType {
        UTType(filenameExtension: "blend") ?? UTType(importedAs: "org.blender.blend", conformingTo: .data)
    }
}

nonisolated struct BlenderFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Inode and change time catch atomic saves and replacements even if the size
/// and modification date have been preserved.
nonisolated struct BlenderFingerprint: Codable, Equatable, Sendable {
    let device: Int32
    let inode: UInt64
    let size: Int64
    let modified: Int
    let nanos: Int
    let changed: Int
    let changedNanos: Int

    init?(_ source: URL?) {
        guard let source else { return nil }
        var info = stat()
        guard stat(source.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        modified = info.st_mtimespec.tv_sec
        nanos = info.st_mtimespec.tv_nsec
        changed = info.st_ctimespec.tv_sec
        changedNanos = info.st_ctimespec.tv_nsec
    }
}

nonisolated struct BlenderMovie: Codable, Equatable, Sendable {
    let relativePath: String
    let fingerprint: BlenderFingerprint
    let timing: BlenderTiming
    let scene: BlenderScene
    let transparent: Bool
    /// Remains comparable when a package is copied to another volume.
    let byteCount: Int64
}

/// A film-owned source follows the package when copied or renamed. Multiple
/// timings may share one generation until one of them is edited.
nonisolated struct BlenderSource: Codable, Equatable, Sendable {
    let owner: UUID
    let revision: UUID

    var relativePath: String {
        "Media/Blender/\(owner.uuidString)/Sources/\(revision.uuidString).blend"
    }
}

/// One language of a 3D film: translated text-object bodies and the movie rendered with them.
nonisolated struct BlenderTranslation: Codable, Equatable, Sendable {
    var languageCode: String
    /// Translated text by text-object node ID (`UUID.uuidString`).
    var texts: [String: String]
    var movie: BlenderMovie?
    /// The texts `movie` was rendered with.
    var renderedTexts: [String: String]?
    var failure: String?
    var updatedAt: Date?
    var engine: String?
    var model: String?
}

/// Nil overrides follow new saved scene defaults on the next render.
nonisolated struct BlenderLink: Codable, Equatable, Sendable {
    private(set) var editor = "blender"
    var managedSource: BlenderSource?
    var scenes: [BlenderScene] = []
    var inspected: BlenderFingerprint?
    var selected: String?
    var override: BlenderScene?
    var transparent = false
    var movie: BlenderMovie?
    var failure: String?
    var incompatible = false
    /// Language of the text in the .blend itself. Empty or nil when unknown.
    var sourceLanguage: String?
    /// The language the library previews. Empty or nil for the original.
    var activeLanguage: String?
    var translations: [BlenderTranslation]?

    var scene: BlenderScene? { override ?? scenes.first { $0.name == selected } }

    var languages: [String] { (translations ?? []).map(\.languageCode).sorted() }

    /// Language changes never invalidate a render of the original.
    var withoutLanguages: BlenderLink {
        var copy = self
        copy.sourceLanguage = nil
        copy.activeLanguage = nil
        copy.translations = nil
        return copy
    }

    /// `self` with the language state of `other`.
    func adoptingLanguages(of other: BlenderLink?) -> BlenderLink {
        var copy = self
        copy.sourceLanguage = other?.sourceLanguage
        copy.activeLanguage = other?.activeLanguage
        copy.translations = other?.translations
        return copy
    }

    func translation(_ language: String) -> BlenderTranslation? {
        guard !language.isEmpty else { return nil }
        return translations?.first { $0.languageCode == language }
    }

    /// A language renders with the same scene, timing and source revision as the original.
    func needsRender(_ translation: BlenderTranslation) -> Bool {
        guard let movie = translation.movie else { return true }
        return movie.scene != scene || movie.transparent != transparent || movie.fingerprint != inspected
            || translation.renderedTexts != translation.texts
    }

    /// Store or replace one language's texts. Unchanged texts keep their render.
    mutating func setTranslation(_ language: String, texts: [String: String], engine: String? = nil, model: String? = nil) {
        var list = translations ?? []
        if let index = list.firstIndex(where: { $0.languageCode == language }) {
            if list[index].texts != texts { list[index].failure = nil }
            list[index].texts = texts
            list[index].updatedAt = Date()
            if let engine, !engine.isEmpty { list[index].engine = engine }
            if let model, !model.isEmpty { list[index].model = model }
        } else {
            list.append(BlenderTranslation(languageCode: language, texts: texts, updatedAt: Date(),
                                           engine: engine, model: model))
        }
        translations = list.sorted { $0.languageCode < $1.languageCode }
    }

    mutating func removeTranslation(_ language: String) {
        translations?.removeAll { $0.languageCode == language }
        if activeLanguage == language { activeLanguage = nil }
    }

    mutating func updateTranslation(_ language: String, _ change: (inout BlenderTranslation) -> Void) {
        guard let index = translations?.firstIndex(where: { $0.languageCode == language }) else { return }
        change(&translations![index])
    }
    var needsRender: Bool {
        guard let movie else { return true }
        return movie.scene != scene || movie.transparent != transparent || movie.fingerprint != inspected
    }

    mutating func apply(_ inspection: BlenderInspection, fingerprint: BlenderFingerprint) {
        let previous = scenes.first { $0.name == selected }
        scenes = inspection.scenes
        if selected == nil { selected = inspection.active.name }
        // A custom range/size follows the new scene's rate. Explicitly restored
        // timing remains fixed until the user chooses the saved settings again.
        if let previous, var custom = override, let saved = scenes.first(where: { $0.name == selected }) {
            if custom.fpsNumerator == previous.fpsNumerator && custom.fpsDenominator == previous.fpsDenominator {
                custom.fpsNumerator = saved.fpsNumerator
                custom.fpsDenominator = saved.fpsDenominator
            }
            if custom.step == previous.step { custom.step = saved.step }
            override = custom
        }
        inspected = fingerprint
    }
}

extension ImportedAsset {
    var isBlender: Bool { externalSourceData != nil }
    var blenderLink: BlenderLink? {
        guard let externalSourceData else { return nil }
        return try? JSONDecoder().decode(BlenderLink.self, from: externalSourceData)
    }

    func setBlenderLink(_ link: BlenderLink) throws {
        externalSourceData = try JSONEncoder().encode(link)
    }

    func linkBlenderSource(_ url: URL) throws {
        guard url.isFileURL, url.isBlenderProject, BlenderFingerprint(url) != nil else {
            throw BlenderFailure("Choose a readable .blend project.")
        }
        let bookmark = try url.bookmarkData()
        var link = blenderLink ?? BlenderLink()
        link.managedSource = nil
        link.inspected = nil
        link.failure = nil
        link.incompatible = false
        try setBlenderLink(link)
        originalPath = url.path
        bookmarkData = bookmark
        bookmarkIsSecurityScoped = false
        updatedAt = Date()
    }

    /// Prefer the saved path after Blender rotates the old file to .blend1.
    /// Fall back to the bookmark if the original itself has moved.
    func blenderSourceURL() -> URL? {
        guard let link = blenderLink else { return nil }
        if let managed = link.managedSource {
            let storage = ProjectStorage.for(model: self)
            let file = storage.absoluteURL(for: managed.relativePath)
            guard storage.containsBlenderFile(file), BlenderFingerprint(file) != nil else { return nil }
            return file
        }
        let source = URL(fileURLWithPath: originalPath)
        if source.isBlenderProject, BlenderFingerprint(source) != nil { return source }
        var stale = false
        guard let bookmarkData,
              let moved = try? URL(resolvingBookmarkData: bookmarkData, options: [.withoutUI, .withoutMounting],
                                   bookmarkDataIsStale: &stale),
              moved.isBlenderProject, BlenderFingerprint(moved) != nil else { return nil }
        return moved
    }

    func setDimensions(_ scene: BlenderScene) {
        durationSeconds = scene.duration
        width = scene.width
        height = scene.height
    }
}
