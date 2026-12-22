import AVFoundation
import SwiftData
import UIKit
import XCTest
import VideoEditorCore
@testable import FilmStudio

@MainActor
final class FilmStudioTests: XCTestCase {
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

    func testRejectMissingStoreAndUnsafeNames() throws {
        _ = try ProjectDocument.films()
        XCTAssertThrowsError(try ProjectDocument.destination("../Other"))
        let url = ProjectDocument.library.appending(path: UUID().uuidString + ".rxfilmstudio")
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
