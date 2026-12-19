import AppKit
import Foundation
import SwiftData
import Testing
import VideoEditorCore

@testable import film_workflow

@Suite("Project entry modes", .serialized)
@MainActor
struct ProjectModeTests {
    @Test("Saving and reopening keeps the selected workspace", arguments: ProjectMode.allCases)
    func roundTrip(mode: ProjectMode) async throws {
        let package = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).rxfilmstudio")
        defer { try? FileManager.default.removeItem(at: package) }
        let document = try ProjectDocument.create(at: package, mode: mode)
        await document.close()
        let reopened = try ProjectDocument.open(package)
        #expect(reopened.metadata.mode == mode)
        #expect(reopened.id == document.id)
        await reopened.close()
    }

    @Test("Legacy films open in Video with imported media and any completed edits",
          arguments: [false, true])
    func legacyFilm(hasCut: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let package = root.appendingPathComponent("Introduction.rxfilmstudio")
        let film = try ProjectDocument.create(at: package)
        #expect(film.metadata.mode == .video)

        // Recreate the previous import path. An interrupted build could have
        // copied footage into the library before creating the first sequence.
        let file = root.appendingPathComponent("Logo.png")
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8,
                                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                                   isPlanar: false, colorSpaceName: .deviceRGB,
                                                   bytesPerRow: 0, bitsPerPixel: 0))
        let bytes = try #require(bitmap.representation(using: .png, properties: [:]))
        try bytes.write(to: file)
        let context = film.container.mainContext
        let imported = try await MediaImporter.importCopy(url: file, kind: .image, name: "Logo", groupID: nil,
                                                          storage: film.storage, context: context)
        let sourceID = DocumentMediaResolver.sourceID(.imported, imported.id)
        if hasCut {
            let sequence = SequenceProject(name: "First cut")
            var timeline = sequence.timeline
            let track = try #require(timeline.tracks.first { $0.kind == .video })
            let source = ClipSource(id: sourceID, kind: .image, displayName: imported.name)
            try TimelineEditor.insert(&timeline, clip: Clip(source: source, start: 1, duration: 4), on: track.id)
            sequence.timeline = timeline
            context.insert(sequence)
        }
        try context.save()
        await film.close()
        try FileManager.default.removeItem(at: file)
        let url = film.storage.metadataURL
        var metadata = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        metadata.removeValue(forKey: "mode")
        try JSONSerialization.data(withJSONObject: metadata).write(to: url)

        let reopened = try ProjectDocument.open(package)
        #expect(reopened.metadata.mode == .video)
        let library = reopened.container.mainContext
        let asset = try #require(library.fetch(FetchDescriptor<ImportedAsset>()).first)
        let mediaURL = try #require(asset.resolveURL())
        #expect(try Data(contentsOf: mediaURL) == bytes)
        let sequences = try library.fetch(FetchDescriptor<SequenceProject>())
        #expect(sequences.count == (hasCut ? 1 : 0))
        if hasCut {
            let clip = try #require(sequences.first?.timeline.allClips.first)
            #expect(clip.source.id == sourceID)
            #expect(clip.start == 1)
            #expect(clip.duration == 4)
        }
        await reopened.close()
    }

    @Test("The shared editor and web tools remain available without guided commands")
    func toolSurface() {
        let names = Set(MCPToolRegistry.allDescriptors().map(\.name))
        #expect(names.contains("project_template_apply"))
        #expect(names.contains("web_read"))
        #expect(!names.contains { $0.hasPrefix("wizard_") })
    }
}
