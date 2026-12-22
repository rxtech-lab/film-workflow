import CoreGraphics
import Foundation
import SwiftData
import VideoEditorCore

@MainActor
enum BlenderPublication {
    /// No suspension between reading the current cuts and committing their
    /// new bounds. A failed save only rolls back this publication.
    static func publish(_ result: BlenderRenderResult, to asset: ImportedAsset, job: UUID,
                        fingerprint: BlenderFingerprint, expected: BlenderLink,
                        context: ModelContext, commit: (ModelContext) throws -> Void = { try $0.save() }) throws {
        try Task.checkCancellation()
        guard asset.modelContext === context, !asset.isDeleted, expected.withoutLanguages == asset.blenderLink?.withoutLanguages,
              expected.inspected == fingerprint,
              expected.scene == result.scene,
              result.frameCount == result.scene.frameCount, result.frameCount > 0 else {
            throw BlenderFailure("The asset or render settings changed. Render again.")
        }
        guard let byteCount = BlenderFingerprint(result.movieURL)?.size, byteCount > 0 else {
            throw BlenderFailure("The rendered 3D film movie is unavailable.")
        }
        try context.save()
        let scene = result.scene
        let timing = BlenderTiming(scene, frameCount: result.frameCount)
        let previous = expected.movie?.timing
        // MCP edits use a separate context. A registered model can still carry
        // the earlier cut before SwiftData delivers the merge notification.
        let reader = ModelContext(context.container)
        let id = asset.id
        guard let saved = try reader.fetch(FetchDescriptor<ImportedAsset>(predicate: #Predicate { $0.id == id })).first,
              saved.blenderLink?.withoutLanguages == expected.withoutLanguages, saved.originalPath == asset.originalPath else {
            throw BlenderFailure("The linked asset changed during rendering. Render again.")
        }
        let persisted = try reader.fetch(FetchDescriptor<SequenceProject>())
        let updates = try BlenderCompatibility.updates(for: id, previous: previous, proposed: timing, sequences: persisted)
        let sequences = try context.fetch(FetchDescriptor<SequenceProject>())
        let live = Dictionary(uniqueKeysWithValues: sequences.map { ($0.persistentModelID, $0) })
        guard persisted.count == sequences.count,
              persisted.allSatisfy({ live[$0.persistentModelID]?.timelineData == $0.timelineData }) else {
            throw BlenderFailure("The timeline changed in another editor. Review the latest cuts and render again.")
        }
        let storage = ProjectStorage.for(model: asset)
        let folder = storage.blenderFolder(for: asset.id).appendingPathComponent("Renders")
        let movie = folder.appendingPathComponent(job.uuidString + ".mov")
        let thumbnail = folder.appendingPathComponent(job.uuidString + ".jpg")
        let fm = FileManager.default
        guard storage.containsBlenderFile(folder), let path = storage.relativePath(for: movie) else {
            throw BlenderFailure("Invalid film package path.")
        }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        var next = expected.adoptingLanguages(of: asset.blenderLink)
        next.movie = BlenderMovie(relativePath: path, fingerprint: fingerprint, timing: timing,
                                  scene: scene, transparent: expected.transparent, byteCount: byteCount)
        next.failure = nil
        next.incompatible = false
        let data = try JSONEncoder().encode(next)
        try fm.moveItem(at: result.movieURL, to: movie)
        var thumbnailMoved = false
        do {
            try fm.moveItem(at: result.thumbnailURL, to: thumbnail)
            thumbnailMoved = true
            try Task.checkCancellation()
            guard fingerprint == BlenderFingerprint(asset.blenderSourceURL()) else {
                throw BlenderFailure("Source Changed. Render again to use the latest save.")
            }
            asset.relativePath = path
            asset.thumbnailFilePath = storage.relativePath(for: thumbnail)
            asset.externalSourceData = data
            asset.setDimensions(scene)
            asset.updatedAt = Date()
            for (row, bytes) in updates {
                let sequence = live[row.persistentModelID]
                sequence?.timelineData = bytes
                sequence?.updatedAt = asset.updatedAt
            }
            do { try commit(context) } catch {
                context.rollback()
                throw error
            }
        } catch {
            try? fm.removeItem(at: movie)
            if thumbnailMoved { try? fm.removeItem(at: thumbnail) }
            throw error
        }
        BlenderCompatibility.refreshUndo(for: asset.id, previous: previous, proposed: timing, sequences: sequences)
    }

    /// A language render never changes cuts: it must match the original's timing,
    /// and only replaces that language's movie.
    static func publishTranslation(_ result: BlenderRenderResult, to asset: ImportedAsset, language: String,
                                   texts: [String: String], job: UUID, fingerprint: BlenderFingerprint,
                                   context: ModelContext) throws {
        try Task.checkCancellation()
        guard asset.modelContext === context, !asset.isDeleted, var link = asset.blenderLink,
              link.inspected == fingerprint, link.scene == result.scene,
              link.translation(language)?.texts == texts,
              result.frameCount == result.scene.frameCount, result.frameCount > 0,
              fingerprint == BlenderFingerprint(asset.blenderSourceURL()) else {
            throw BlenderFailure("The 3D film or its translation changed during rendering. Render again.")
        }
        guard let byteCount = BlenderFingerprint(result.movieURL)?.size, byteCount > 0 else {
            throw BlenderFailure("The rendered 3D film movie is unavailable.")
        }
        let storage = ProjectStorage.for(model: asset)
        let folder = storage.blenderFolder(for: asset.id).appendingPathComponent("Renders")
        let movie = folder.appendingPathComponent(job.uuidString + ".mov")
        guard storage.containsBlenderFile(folder), let path = storage.relativePath(for: movie) else {
            throw BlenderFailure("Invalid film package path.")
        }
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try fm.moveItem(at: result.movieURL, to: movie)
        do {
            let rendered = BlenderMovie(relativePath: path, fingerprint: fingerprint,
                                        timing: BlenderTiming(result.scene, frameCount: result.frameCount),
                                        scene: result.scene, transparent: link.transparent, byteCount: byteCount)
            link.updateTranslation(language) {
                $0.movie = rendered
                $0.renderedTexts = texts
                $0.failure = nil
            }
            try asset.setBlenderLink(link)
            asset.updatedAt = Date()
            try context.save()
        } catch {
            context.rollback()
            try? fm.removeItem(at: movie)
            throw error
        }
    }
}
