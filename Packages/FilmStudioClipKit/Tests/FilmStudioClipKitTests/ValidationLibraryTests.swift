import CoreMedia
import FilmStudioClipKit
import Foundation
import Testing

struct ValidationLibraryTests {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    private var catalog: URL { root.appending(path: "Catalog", directoryHint: .isDirectory) }

    @Test func onlyCommittedRunsAreVisible() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let library = ValidationLibrary(catalog: catalog)
        #expect(try library.runs().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: catalog.path))

        let staging = catalog.appending(path: ".publishing-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        for file in [staging.appending(path: "record.json"), catalog.appending(path: ".partial.json"),
                     catalog.appending(path: "record.json.tmp"), catalog.appending(path: "settings.json")] {
            try Data("unfinished".utf8).write(to: file)
        }
        #expect(try library.runs().isEmpty)
        #expect(try library.snapshot().unreadableCount == 0)

        let run = ValidationRun(id: UUID(), revision: 1, directory: root.appending(path: "Movies"))
        try library.commit(run)
        #expect(try ValidationLibrary(catalog: catalog).runs().map(\.id) == [run.id])
    }

    @Test func damagedAndMisidentifiedRecordsDoNotHideOtherRevisions() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let library = ValidationLibrary(catalog: catalog)
        let original = ValidationRun(id: UUID(), revision: 1, directory: root.appending(path: "v1"))
        try library.commit(original)
        let broken = catalog.appending(path: "\(UUID()).json")
        try Data("{".utf8).write(to: broken)
        try JSONEncoder().encode(original).write(to: catalog.appending(path: "\(UUID()).json"))
        let next = ValidationRun(id: UUID(), revision: 3, directory: root.appending(path: "v3"))
        try library.commit(next)

        let reader = ValidationLibrary(catalog: catalog)
        let snapshot = try reader.snapshot()
        #expect(snapshot.unreadableCount == 2)
        #expect(snapshot.runs.map(\.id) == [next.id, original.id])
        #expect(try reader.runs().map(\.id) == snapshot.runs.map(\.id))
        #expect(try Data(contentsOf: broken) == Data("{".utf8))
    }

    @Test func freshReaderRetainsBothRevisionsAndTheirMovieReferences() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let publisher = ValidationLibrary(catalog: catalog)
        let movies = root.appending(path: "Film Studio & 映画", directoryHint: .isDirectory)
        func publish(_ revision: Int) throws -> ValidationRun {
            let directory = movies.appending(path: "v\(revision)-\(UUID())", directoryHint: .isDirectory)
            let run = ValidationRun(id: UUID(), revision: revision, directory: directory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for clip in ValidationRun.Clip.allCases {
                try Data(run.name(clip).utf8).write(to: run.movie(clip), options: .withoutOverwriting)
            }
            try publisher.commit(run)
            return run
        }

        let original = try publish(1)
        let revision = try publish(2)
        let runs = try ValidationLibrary(catalog: catalog).runs()
        #expect(runs.map(\.id) == [revision.id, original.id])
        #expect(runs.map(\.revision) == [2, 1])
        for (run, expected) in zip(runs, [revision, original]) {
            #expect(run.directory == expected.directory)
            #expect(run.published == expected.published)
            #expect(run.movie(.sync).lastPathComponent == "Picture & sound v\(run.revision).mp4")
            #expect(run.movie(.title).lastPathComponent == "Lower third v\(run.revision).mov")
            for clip in ValidationRun.Clip.allCases {
                #expect(try Data(contentsOf: run.movie(clip)) == Data(expected.name(clip).utf8))
            }
        }
    }

    @Test func offlineMoviesRemainListedButFailInspection() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let run = ValidationRun(id: UUID(), revision: 1, directory: root.appending(path: "Disconnected"))
        try ValidationLibrary(catalog: catalog).commit(run)
        let restored = try #require(try ValidationLibrary(catalog: catalog).runs().first)
        for clip in ValidationRun.Clip.allCases {
            await #expect(throws: Error.self) { try await restored.inspect(clip) }
        }
        #expect(try ValidationLibrary(catalog: catalog).runs().map(\.id) == [run.id])
    }

    @Test func fixturesRequireExactPictureAudioAndTransparency() throws {
        func metadata(
            width: Int = 1280, height: Int = 720, frame: CMTime = CMTime(value: 20, timescale: 600),
            frames: Int64 = 120, alpha: Bool = false, channels: Int = 2, rate: Int = 48_000, codec: String = "avc1"
        ) -> MovieMetadata {
            MovieMetadata(
                width: width, height: height, frameDuration: frame, duration: CMTime(value: frames, timescale: 30),
                hasAlpha: alpha, audioChannels: channels, audioSampleRate: rate, codec: codec
            )
        }
        let sync = ValidationRun.Clip.sync
        let title = ValidationRun.Clip.title
        try sync.verify(metadata())
        try title.verify(metadata(alpha: true, channels: 0, rate: 0, codec: "ap4h"))
        for movie in [
            metadata(width: 1920), metadata(height: 1080), metadata(frame: CMTime(value: 1001, timescale: 30_000)),
            metadata(frames: 119), metadata(alpha: true), metadata(channels: 1), metadata(rate: 44_100),
            metadata(channels: 0, rate: 0), metadata(codec: "ap4h"),
        ] {
            #expect(throws: Error.self) { try sync.verify(movie) }
        }
        #expect(throws: Error.self) { try title.verify(metadata(channels: 0, rate: 0, codec: "ap4h")) }
        #expect(throws: Error.self) { try title.verify(metadata(alpha: true, codec: "ap4h")) }
    }
}
