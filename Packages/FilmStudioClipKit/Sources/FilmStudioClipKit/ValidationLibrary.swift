import CoreMedia
import Foundation

/// A two-clip test run, independent of the editor database and render cache.
public struct ValidationRun: Codable, Identifiable, Sendable {
    public let id: UUID
    public let revision: Int
    public let directory: URL
    public let published: Date

    public init(id: UUID, revision: Int, directory: URL) {
        self.id = id
        self.revision = revision
        self.directory = directory
        self.published = Date()
    }

    public enum Clip: String, CaseIterable, Codable, Sendable {
        case sync = "Picture & sound"
        case title = "Lower third"
        public var transparent: Bool { self == .title }
        public var format: String { transparent ? "ProRes 4444" : "H.264 · Stereo" }

        public func verify(_ movie: MovieMetadata) throws {
            guard movie.width == 1280, movie.height == 720,
                  movie.frameDuration == CMTime(value: 1, timescale: 30),
                  movie.duration == CMTime(value: 4, timescale: 1),
                  movie.codec == (transparent ? "ap4h" : "avc1"),
                  movie.hasAlpha == transparent,
                  movie.audioChannels == (transparent ? 0 : 2),
                  movie.audioSampleRate == (transparent ? 0 : 48_000) else {
                throw LibraryError.unexpectedMedia(rawValue)
            }
        }
    }

    public func name(_ clip: Clip) -> String { "\(clip.rawValue) v\(revision)" }

    public func movie(_ clip: Clip) -> URL {
        directory.appending(path: name(clip)).appendingPathExtension(clip.transparent ? "mov" : "mp4")
    }

    public func inspect(_ clip: Clip) async throws -> MovieMetadata {
        let metadata = try await PublishedMovieValidator.inspect(movie(clip))
        try clip.verify(metadata)
        return metadata
    }
}

private enum LibraryError: LocalizedError {
    case noGroup, unexpectedMedia(String)

    var errorDescription: String? {
        switch self {
        case .noGroup: "Film Studio can’t access the shared catalog. Check the app group and signing team."
        case .unexpectedMedia(let name): "\(name) failed validation. Check its format, timing, audio and transparency."
        }
    }
}

/// Only a fully validated pair becomes visible, via a single atomic write.
/// Each publication owns a new directory. Older runs are never overwritten.
public struct ValidationLibrary: Sendable {
    public static let didPublish = Notification.Name("rxlab.film-workflow.finalcut.published")
    private let catalog: URL

    public static func shared() throws -> Self {
        guard let group = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: "P9KK452K8P.rxlab.film-workflow.finalcut"
        ) else { throw LibraryError.noGroup }
        return Self(catalog: group.appending(path: "Validation", directoryHint: .isDirectory))
    }

    public init(catalog: URL) { self.catalog = catalog }

    public func runs() throws -> [ValidationRun] {
        try snapshot().runs
    }

    /// Keep older versions available if one publication record is damaged.
    /// Failure to read the catalog itself is still an error, not an empty library.
    public func snapshot() throws -> (runs: [ValidationRun], unreadableCount: Int) {
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(
                at: catalog, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
            )
        } catch CocoaError.fileReadNoSuchFile { return ([], 0) }

        let decoder = JSONDecoder()
        var runs: [ValidationRun] = []
        var unreadableCount = 0
        for file in files where file.pathExtension == "json" {
            guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent) else { continue }
            guard let run = try? decoder.decode(ValidationRun.self, from: Data(contentsOf: file)),
                  run.id == id, run.revision > 0, run.directory.isFileURL else {
                unreadableCount += 1
                continue
            }
            runs.append(run)
        }
        runs.sort { $0.published > $1.published }
        return (runs, unreadableCount)
    }

    public func commit(_ run: ValidationRun) throws {
        try FileManager.default.createDirectory(at: catalog, withIntermediateDirectories: true)
        try JSONEncoder().encode(run).write(to: catalog.appending(path: "\(run.id).json"), options: .atomic)
    }
}
