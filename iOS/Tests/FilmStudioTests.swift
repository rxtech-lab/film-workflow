import AVFoundation
import SwiftData
import UIKit
import UniformTypeIdentifiers
import XCTest
import VideoEditorCore
@testable import FilmStudio

@MainActor
final class FilmStudioTests: XCTestCase {
    func testMacRealityDraftNeedsAPlayableRenderBeforeInsertion() async throws {
        _ = try ProjectDocument.films()
        let film = try ProjectDocument.create(UUID().uuidString, format: .landscape)
        let package = film.storage.packageURL
        addTeardownBlock { @MainActor in
            try film.container.erase()
            try FileManager.default.removeItem(at: package)
        }
        let sequence = try XCTUnwrap(film.context.fetch(FetchDescriptor<SequenceProject>()).first)
        let editor = EditingSession(film: film, sequence: sequence)
        defer { editor.player.unload() }
        let scene = BlenderScene(name: "Scene", first: 1, last: 8, step: 1, fpsNumerator: 8, fpsDenominator: 1,
                                 width: 320, height: 180)
        var draft = RealityFilmDraft(design: .starter(scene: scene))
        let asset = ImportedAsset(name: "Mac scene", kind: .video, originalPath: "")
        asset.setDimensions(scene)
        asset.captureMetadata = try JSONEncoder().encode(draft)
        film.context.insert(asset)
        try film.context.save()
        let item = Footage(asset)
        XCTAssertTrue(asset.needsMacRender)
        XCTAssertThrowsError(try editor.append(item))

        let folder = film.storage.blenderFolder(for: asset.id).appending(path: "Renders")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let movie = folder.appending(path: UUID().uuidString + ".mov")
        asset.relativePath = film.storage.relativePath(for: movie)
        draft.rendered = true
        asset.captureMetadata = try JSONEncoder().encode(draft)
        try film.context.save()
        XCTAssertTrue(asset.needsMacRender)
        XCTAssertThrowsError(try editor.append(item))

        let preset = RealityFilm(width: 320, height: 180, fps: 8, seconds: 1)
        try await RealityFilmRenderer(preset).write(to: movie) { _ in }
        draft.rendered = false
        asset.captureMetadata = try JSONEncoder().encode(draft)
        try film.context.save()
        XCTAssertTrue(asset.needsMacRender)
        XCTAssertThrowsError(try editor.append(item))
        XCTAssertTrue(editor.timeline.isEmpty)
        XCTAssertTrue(editor.undo.isEmpty)

        draft.rendered = true
        asset.captureMetadata = try JSONEncoder().encode(draft)
        try film.context.save()
        XCTAssertFalse(asset.needsMacRender)
        try editor.append(item)
        XCTAssertEqual(editor.timeline.duration, scene.duration, accuracy: 0.01)
        guard case let .file(url, _, _) = try await editor.resolver.resolve(item.source) else {
            return XCTFail("Expected a playable Mac scene")
        }
        XCTAssertEqual(url, movie)
        let player = editor.player
        let deadline = ContinuousClock.now + .seconds(10)
        while player.isLoading, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertFalse(player.isLoading)
        XCTAssertNil(player.lastError)
        XCTAssertTrue(player.placeholders.isEmpty)
        player.play()
        while player.currentTime < 0.1, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(30)) }
        player.pause()
        XCTAssertGreaterThanOrEqual(player.currentTime, 0.1)
        XCTAssertTrue(try editor.reviewExport().outdated.isEmpty)

        // Existing clips may play the previous generation, but export must identify it for review.
        draft.rendered = false
        asset.captureMetadata = try JSONEncoder().encode(draft)
        try film.context.save()
        let review = try editor.reviewExport()
        XCTAssertEqual(review.outdated, ["Mac scene"])
        let approved = try editor.exportResolver(for: review)
        guard case let .file(approvedURL, _, _) = try await approved.resolve(item.source) else {
            return XCTFail("Expected a reviewed render")
        }
        XCTAssertEqual(approvedURL, movie)
        try FileManager.default.removeItem(at: movie)
        XCTAssertThrowsError(try editor.exportResolver(for: review))
        XCTAssertThrowsError(try editor.reviewExport())
    }

    func testRealityKitMovie() async throws {
        _ = try ProjectDocument.films()
        let film = try ProjectDocument.create(UUID().uuidString, format: .landscape)
        let package = film.storage.packageURL
        addTeardownBlock { @MainActor in
            try film.container.erase()
            try FileManager.default.removeItem(at: package)
        }
        let scene = RealityFilm(subject: .pillars, width: 320, height: 180, fps: 8, seconds: 1)
        let take = try await scene.publish(name: "Orbit", groupID: nil, context: film.context) { _ in }
        XCTAssertEqual(take.realityFilm, scene)
        let sequence = try XCTUnwrap(film.context.fetch(FetchDescriptor<SequenceProject>()).first)
        let editor = EditingSession(film: film, sequence: sequence)
        defer { editor.player.unload() }
        try editor.append(Footage(take))
        XCTAssertEqual(editor.timeline.duration, 1, accuracy: 0.01)
        let movie = AVURLAsset(url: try XCTUnwrap(take.resolveURL()))
        let generator = AVAssetImageGenerator(asset: movie)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let first = try await generator.image(at: .zero).image
        let next = try await generator.image(at: CMTime(value: 1, timescale: 8)).image
        XCTAssertNotEqual(UIImage(cgImage: first).pngData(), UIImage(cgImage: next).pngData())
        let attachment = XCTAttachment(image: UIImage(cgImage: first))
        attachment.lifetime = .keepAlways
        attachment.name = "RealityKit movie frame"
        add(attachment)
    }

    func testEditAndReopen() async throws {
        _ = try ProjectDocument.films()
        let film = try ProjectDocument.create(UUID().uuidString, format: .portrait)
        let package = film.storage.packageURL
        addTeardownBlock { @MainActor in
            try film.container.erase()
            try FileManager.default.removeItem(at: package)
        }
        let sequence = try XCTUnwrap(film.context.fetch(FetchDescriptor<SequenceProject>()).first)
        XCTAssertEqual(sequence.width, 1080)
        XCTAssertEqual(sequence.height, 1920)
        let editor = EditingSession(film: film, sequence: sequence)
        defer { editor.player.unload() }
        try editor.addCaption("First line", seconds: 3)
        let source = try XCTUnwrap(editor.selected?.source)
        guard case let .captions(cues) = try await editor.resolver.resolve(source) else { return XCTFail("No captions") }
        XCTAssertEqual(cues.first?.text, "First line")
        editor.player.seek(to: 1)
        editor.split()
        XCTAssertEqual(editor.timeline.allClips.count, 2)
        editor.history(back: true)
        XCTAssertEqual(editor.timeline.allClips.count, 1)
        editor.history(back: false)
        XCTAssertEqual(editor.timeline.allClips.count, 2)
        let copy = try await ProjectDocument.importCopy(film.storage.packageURL)
        let copied = copy.storage.packageURL
        addTeardownBlock { @MainActor in
            try copy.container.erase()
            try FileManager.default.removeItem(at: copied)
        }
        XCTAssertNotEqual(copy.storage.packageURL, film.storage.packageURL)
        let reopened = try XCTUnwrap(copy.context.fetch(FetchDescriptor<SequenceProject>()).first)
        XCTAssertEqual(reopened.timeline, editor.timeline)
    }

    func testMovieExport() async throws {
        _ = try ProjectDocument.films()
        let film = try ProjectDocument.create(UUID().uuidString, format: .landscape)
        let package = film.storage.packageURL
        addTeardownBlock { @MainActor in
            try film.container.erase()
            try FileManager.default.removeItem(at: package)
        }
        let sequence = try XCTUnwrap(film.context.fetch(FetchDescriptor<SequenceProject>()).first)
        sequence.timeline = Timeline(id: sequence.id, width: 640, height: 360)
        let editor = EditingSession(film: film, sequence: sequence)
        defer { editor.player.unload() }
        let image = UIGraphicsImageRenderer(size: CGSize(width: 160, height: 90)).pngData { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 160, height: 90))
        }
        let url = film.storage.packageURL.appending(path: "test.png")
        try image.write(to: url)
        try await editor.importFile(url)
        let asset = try XCTUnwrap(film.context.fetch(FetchDescriptor<ImportedAsset>()).first)
        try FileManager.default.removeItem(at: url)
        try editor.append(Footage(asset))
        let clip = try XCTUnwrap(editor.selected)
        try editor.edit { try TimelineEditor.trimTrailing(&$0, clipID: clip.id, by: -4) }
        try editor.addCaption("Hello", seconds: 1)
        editor.player.unload()
        let movie = film.storage.packageURL.appending(path: "test.mp4")
        try await TimelineExporter.export(editor.timeline, resolver: editor.resolver, to: movie, preset: .h264) { _ in }
        let result = AVURLAsset(url: movie)
        let duration = try await result.load(.duration)
        XCTAssertEqual(duration.seconds, 1, accuracy: 0.1)
        let generator = AVAssetImageGenerator(asset: result)
        let frame = try await generator.image(at: .zero).image
        XCTAssertEqual(frame.width, 640)
        XCTAssertEqual(frame.height, 360)
    }

    func testFilesRecognizesBothProjectTypes() throws {
        XCTAssertEqual(UTType.flowcyCutProject.preferredFilenameExtension, ProjectStorage.packageExtension)
        for ext in [ProjectStorage.packageExtension, ProjectStorage.legacyExtension] {
            let type = try XCTUnwrap(UTType(filenameExtension: ext, conformingTo: .package))
            XCTAssertTrue(UTType.readableFilmProjects.contains(type))
            XCTAssertEqual(type.preferredFilenameExtension, ext)
        }
    }

    func testPackageNamesAndLegacyDiscovery() throws {
        _ = try ProjectDocument.films()
        let name = UUID().uuidString
        let target = try ProjectDocument.destination(name + ".rxfilmstudio")
        XCTAssertEqual(target.lastPathComponent, name + ".flowcycut")
        let legacy = target.deletingPathExtension().appendingPathExtension("rxfilmstudio")
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: legacy) }
        XCTAssertTrue(try ProjectDocument.films().contains { $0.path == legacy.path })
        XCTAssertThrowsError(try ProjectDocument.destination(name))
    }

    func testRejectMissingStoreAndUnsafeNames() throws {
        _ = try ProjectDocument.films()
        XCTAssertThrowsError(try ProjectDocument.destination("../Other"))
        let url = ProjectDocument.library.appending(path: UUID().uuidString + ".flowcycut")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: url) }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let metadata = DocumentMetadata(id: UUID(), formatVersion: DocumentMetadata.currentFormatVersion,
                                        createdAt: Date(), appVersion: "test")
        try encoder.encode(metadata).write(to: ProjectStorage(packageURL: url).metadataURL)
        XCTAssertThrowsError(try ProjectDocument.open(url))
        XCTAssertFalse(FileManager.default.fileExists(atPath: ProjectStorage(packageURL: url).storeURL.path))
    }
}
