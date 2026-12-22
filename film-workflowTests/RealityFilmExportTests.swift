import SwiftData
import VideoEditorCore
import XCTest
@testable import film_workflow

@MainActor
final class RealityFilmExportTests: XCTestCase {
    private func withFilm(_ test: (ImportedAsset, ModelContext, ProjectStorage, Timeline) async throws -> Void) async throws {
        let root = ProcessInfo.processInfo.environment["RXFILM_BLENDER_TEST_ROOT"].map { URL(filePath: $0) }
            ?? FileManager.default.temporaryDirectory
        let storage = ProjectStorage(packageURL: root.appending(path: "\(UUID()).rxfilmstudio"))
        defer { try? FileManager.default.removeItem(at: storage.packageURL) }
        try storage.ensureDirectories()
        let container = try ModelContainer(for: ImportedAsset.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        ProjectStorage.register(storage, for: container)
        defer { ProjectStorage.unregister(container: container) }
        let asset = ImportedAsset(name: "Orbit", kind: .video, originalPath: "")
        container.mainContext.insert(asset)
        let clips = [Clip(source: asset.clipSource, start: 0, duration: 0.5),
                     Clip(source: asset.clipSource, start: 0.5, duration: 0.5, inPoint: 0.5)]
        let cut = Timeline(width: 320, height: 180, fps: 12, tracks: [Track(kind: .video, name: "V1", clips: clips)])
        try await test(asset, container.mainContext, storage, cut)
    }

    func testReviewPinsLastPublishedMovieAcrossEdits() async throws {
        try await withFilm { asset, context, storage, cut in
            var design = RealityFilm(width: 320, height: 180, fps: 12, seconds: 1).editableDesign()
            let draft = RealityFilmDraft(design: design)
            asset.captureMetadata = try JSONEncoder().encode(draft)
            try context.save()
            XCTAssertThrowsError(try BlenderExportSnapshot(timeline: cut, context: context))

            let folder = storage.blenderFolder(for: asset.id).appendingPathComponent("Renders")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            func publish(_ revision: UUID) throws -> URL {
                let movie = folder.appendingPathComponent("\(UUID()).mov")
                try Data([1, 2, 3]).write(to: movie)
                asset.relativePath = storage.relativePath(for: movie)
                asset.captureMetadata = try JSONEncoder().encode(RealityFilmDraft(design: design, revision: revision, rendered: true))
                try context.save()
                return movie
            }
            let first = try publish(draft.revision)
            let exporter = ModelContext(context.container)
            let cached = try XCTUnwrap(exporter.fetch(FetchDescriptor<ImportedAsset>()).first)
            XCTAssertEqual(cached.resolveURL(), first)
            XCTAssertTrue(try BlenderExportSnapshot(timeline: cut, context: exporter).outdated.isEmpty)
            design.nodes[0].name = "Edited sphere"
            let revision = try await RealityFilmAuthoring.save(design, to: asset, replacing: draft.revision)
            let reviewed = try BlenderExportSnapshot(timeline: cut, context: exporter, language: "fr")
            XCTAssertEqual(reviewed.outdated, ["Orbit"])
            XCTAssertEqual(reviewed.reviewedMovies, [try XCTUnwrap(asset.relativePath): 3])
            var longer = cut
            longer.tracks[0].clips[1].duration += 1.0 / 12
            XCTAssertThrowsError(try BlenderExportSnapshot(timeline: longer, context: exporter))

            let second = try publish(revision)
            let current = try BlenderExportSnapshot(timeline: cut, context: exporter)
            XCTAssertTrue(current.outdated.isEmpty)
            XCTAssertEqual(current.media[asset.id]?.fileURL, second)
            XCTAssertNotEqual(current.reviewedMovies, reviewed.reviewedMovies)
            XCTAssertEqual(reviewed.media[asset.id]?.fileURL, first)
            try reviewed.validate(for: cut, in: storage)
            try Data([3, 2, 1]).write(to: first, options: .atomic)
            XCTAssertThrowsError(try reviewed.validate(for: cut, in: storage))
            try FileManager.default.removeItem(at: second)
            XCTAssertThrowsError(try BlenderExportSnapshot(timeline: cut, context: exporter))
        }
    }

    func testEditedLegacyTakeRequiresReviewAndRejectsLinkedFiles() async throws {
        try await withFilm { asset, context, storage, cut in
            let preset = RealityFilm(width: 320, height: 180, fps: 12, seconds: 1)
            let movie = storage.mediaDir(.imported).appendingPathComponent("\(UUID()).mov")
            try Data([1, 2, 3]).write(to: movie)
            asset.relativePath = storage.relativePath(for: movie)
            asset.captureMetadata = try JSONEncoder().encode(preset)
            try context.save()
            _ = try await RealityFilmAuthoring.save(preset.editableDesign(), to: asset, replacing: asset.id)
            let reviewed = try BlenderExportSnapshot(timeline: cut, context: context)
            XCTAssertEqual(reviewed.outdated, ["Orbit"])
            XCTAssertEqual(reviewed.media[asset.id]?.fileURL, movie)
            try reviewed.validate(for: cut, in: storage)
            let other = storage.packageURL.appendingPathComponent("other.mov")
            try FileManager.default.moveItem(at: movie, to: other)
            try FileManager.default.createSymbolicLink(at: movie, withDestinationURL: other)
            XCTAssertThrowsError(try BlenderExportSnapshot(timeline: cut, context: context))
        }
    }
}
