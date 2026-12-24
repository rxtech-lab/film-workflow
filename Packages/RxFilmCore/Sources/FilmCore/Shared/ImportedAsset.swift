import Foundation
import SwiftData

enum ImportedAssetKind: String, Codable, CaseIterable {
    case video
    case audio
    case image

    var systemImage: String {
        switch self {
        case .video: return "film"
        case .audio: return "waveform"
        case .image: return "photo"
        }
    }
}

/// A file the user brought in from Finder: either copied into `Media/Imported`
/// or referenced in place through a bookmark.
@Model
final class ImportedAsset: GroupableProject {
    var id: UUID = UUID()
    var marketplaceItemId: String?
    var name: String
    var createdAt: Date
    var updatedAt: Date
    var groupID: UUID?

    var kind: String = ImportedAssetKind.video.rawValue
    /// Package-relative when copied in.
    var relativePath: String?
    /// Set when referenced in place.
    var bookmarkData: Data?
    var bookmarkIsSecurityScoped: Bool = false
    var captureMetadata: Data?
    /// Optional for lightweight migration. External scenes use bookmarks,
    /// authored scenes and published movies use package-relative references.
    var externalSourceData: Data?
    var originalPath: String = ""

    var durationSeconds: Double = 0
    var width: Int = 0
    var height: Int = 0
    var thumbnailFilePath: String?

    init(name: String, kind: ImportedAssetKind, originalPath: String) {
        self.name = name
        self.createdAt = Date()
        self.updatedAt = Date()
        self.groupID = nil
        self.kind = kind.rawValue
        self.originalPath = originalPath
    }

    var kindEnum: ImportedAssetKind {
        get { ImportedAssetKind(rawValue: kind) ?? .video }
        set { kind = newValue.rawValue }
    }

    var isReferenced: Bool { isBlender || relativePath == nil }

    var thumbnailURL: URL? { thumbnailFilePath.map { ProjectStorage.for(model: self).absoluteURL(for: $0) } }

    /// A rendered 3D film movie inside this asset's own folder, if intact.
    func blenderMovieURL(_ movie: BlenderMovie) -> URL? {
        guard movie.relativePath.hasPrefix("Media/Blender/\(id.uuidString)/Renders/"),
              !movie.relativePath.contains(".."), movie.relativePath.hasSuffix(".mov") else { return nil }
        let storage = ProjectStorage.for(model: self)
        let url = storage.absoluteURL(for: movie.relativePath)
        guard storage.containsBlenderFile(url), movie.byteCount > 0,
              BlenderFingerprint(url)?.size == movie.byteCount,
              FileManager.default.isReadableFile(atPath: url.path) else { return nil }
        return url
    }

    /// The movie for `language`, when it shares the original's timing so cuts map frame for frame.
    func blenderURL(language: String) -> URL? {
        guard let link = blenderLink, let translation = link.translation(language),
              let movie = translation.movie, movie.timing == link.movie?.timing else { return nil }
        return blenderMovieURL(movie)
    }

    /// What the library shows: the active language's movie, else the original.
    var blenderPreviewURL: URL? {
        blenderURL(language: blenderLink?.activeLanguage ?? "") ?? resolveURL()
    }

    func realityMovie(for draft: RealityFilmDraft) -> (url: URL, file: BlenderFingerprint)? {
        guard let path = relativePath else { return nil }
        let storage = ProjectStorage.for(model: self)
        let url = storage.absoluteURL(for: path)
        let published = "Media/Blender/\(id.uuidString)/Renders/\(url.lastPathComponent)"
        let legacy = ProjectStorage.MediaKind.imported.rawValue + "/" + url.lastPathComponent
        guard path == published || (!draft.rendered && path == legacy),
              storage.contains3DMovie(url), let file = BlenderFingerprint(url), file.size > 0,
              draft.movieByteCount.map({ $0 == file.size }) != false else { return nil }
        return (url, file)
    }

    /// The media file, resolving a bookmark when the asset is referenced.
    func resolveURL() -> URL? {
        if isBlender {
            guard let movie = blenderLink?.movie, movie.relativePath == relativePath else { return nil }
            return blenderMovieURL(movie)
        }
        if let draft = realityDraft { return realityMovie(for: draft)?.url }
        if let relativePath {
            return ProjectStorage.for(model: self).absoluteURL(for: relativePath)
        }
        #if os(macOS)
        if let bookmarkData {
            var stale = false
            let options: URL.BookmarkResolutionOptions = bookmarkIsSecurityScoped ? [.withSecurityScope] : []
            if let url = try? URL(resolvingBookmarkData: bookmarkData, options: options, bookmarkDataIsStale: &stale) {
                if bookmarkIsSecurityScoped { _ = url.startAccessingSecurityScopedResource() }
                if stale, let fresh = try? url.bookmarkData(options: bookmarkIsSecurityScoped ? [.withSecurityScope] : []) {
                    self.bookmarkData = fresh
                }
                return url
            }
        }
        // A package-owned draft has no movie yet. An empty path resolves to the working directory.
        guard !originalPath.isEmpty else { return nil }
        let fallback = URL(fileURLWithPath: originalPath)
        return FileManager.default.fileExists(atPath: fallback.path) ? fallback : nil
        #else
        return nil // A Mac bookmark or absolute path cannot follow a film to iOS.
        #endif
    }

    var dimensionsLabel: String {
        var parts: [String] = []
        if durationSeconds > 0 { parts.append("\(Int(durationSeconds.rounded()))s") }
        if width > 0, height > 0 { parts.append("\(width)×\(height)") }
        if let link = blenderLink, let scene = link.movie?.scene ?? link.scene {
            parts.append("\((scene.fps / Double(max(1, scene.step))).formatted(.number.precision(.fractionLength(0...3)))) fps")
        } else {
            parts.append(isReferenced ? "referenced" : "copied")
        }
        return parts.joined(separator: " · ")
    }
}
