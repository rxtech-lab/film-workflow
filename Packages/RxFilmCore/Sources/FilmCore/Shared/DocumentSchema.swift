import Foundation
import SwiftData

nonisolated enum ProjectMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case video
    case streaming

    var id: String { rawValue }
}

nonisolated struct DocumentMetadata: Codable, Sendable {
    static let currentFormatVersion = 2

    var id: UUID
    var formatVersion: Int
    var createdAt: Date
    var appVersion: String
    var mode: ProjectMode = .video
}

extension DocumentMetadata {
    private enum StorageKey: String, CodingKey { case storage }

    nonisolated init(from decoder: Decoder) throws {
        let format = try decoder.container(keyedBy: StorageKey.self)
        if let storage = try format.decodeIfPresent(String.self, forKey: .storage) {
            throw ProjectDocumentError.unsupportedStorage(storage)
        }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        formatVersion = try values.decode(Int.self, forKey: .formatVersion)
        createdAt = try values.decode(Date.self, forKey: .createdAt)
        appVersion = try values.decode(String.self, forKey: .appVersion)
        // Older projects, including partially built films, already store their
        // imported footage and any edits in the ordinary editor's library.
        mode = try values.decodeIfPresent(ProjectMode.self, forKey: .mode) ?? .video
    }
}

enum ProjectDocumentError: LocalizedError {
    case notAPackage(URL)
    case missingStore(URL)
    case unsupportedFormat(Int)
    case unsupportedStorage(String)
    case alreadyExists(URL)

    var errorDescription: String? {
        switch self {
        case .notAPackage(let url):
            return "\"\(url.lastPathComponent)\" is not a FlowcyCut film."
        case .missingStore(let url):
            return "\"\(url.lastPathComponent)\" is missing its library database."
        case .unsupportedFormat(let v):
            return "This film was saved by a newer version of FlowcyCut (format \(v))."
        case .unsupportedStorage(let storage):
            return "This version of FlowcyCut cannot open film storage format \(storage)."
        case .alreadyExists(let url):
            return "\"\(url.lastPathComponent)\" already exists."
        }
    }
}

extension ProjectDocument {
    /// Every model persisted inside a film. Agent threads live in the app-level
    /// store instead (`AppModelContainer`), because they span films.
    static let schema = Schema([
        ScreenRecordingProject.self,
        RecordingTake.self,
        AudioRecordingProject.self,
        AudioRecordingTake.self,
        MusicProject.self,
        GeneratedMusic.self,
        NarrativeProject.self,
        GeneratedNarrative.self,
        RemotionProject.self,
        ImageGenProject.self,
        GeneratedImage.self,
        VideoGenProject.self,
        GeneratedVideo.self,
        CaptionProject.self,
        CaptionSegment.self,
        ProjectGroup.self,
        RemotionRender.self,
        StoryboardProject.self,
        SequenceProject.self,
        SequenceRender.self,
        ImportedAsset.self,
    ])

    /// Inspect a package without opening SwiftData or running migrations.
    static func readMetadata(at url: URL) throws -> DocumentMetadata {
        let metadataURL = url.appendingPathComponent(ProjectStorage.metadataFilename)
        guard let data = try? Data(contentsOf: metadataURL) else {
            throw ProjectDocumentError.notAPackage(url)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(DocumentMetadata.self, from: data)
    }
}
