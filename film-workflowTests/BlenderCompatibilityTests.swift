import Foundation
import SwiftData
import Testing
import VideoEditorCore
import VideoEffectsCore

@testable import film_workflow

@MainActor
@Suite("Blender footage replacement")
struct BlenderCompatibilityTests {
    private let id = UUID()

    private func timing(_ last: Int = 240, first: Int = 1, step: Int = 1, fps: Int = 24, base: Int = 1) -> BlenderTiming {
        BlenderTiming(scene: "Camera", first: first, last: last, step: step, fpsNumerator: fps,
                      fpsDenominator: base, frameCount: (last - first) / step + 1)
    }

    private func cut(rate: Double = 1, reverse: Bool = false) -> Clip {
        Clip(source: ClipSource(id: "imported:\(id.uuidString.lowercased())", kind: .video, displayName: "Numbered"),
             start: 3, duration: 2 / rate, inPoint: 2, playbackRate: rate, isReversed: reverse,
             sourceDuration: 10, opacity: 0.75, transform: ClipTransform(scale: 1.5, offsetX: 0.2),
             effects: [.init(definitionID: "rx.blur")])
    }

    private func sequence(_ name: String, _ clips: [Clip]) -> SequenceProject {
        let sequence = SequenceProject(name: name)
        sequence.timeline = Timeline(id: sequence.id, fps: 24, tracks: [Track(kind: .video, name: "V1", clips: clips)])
        return sequence
    }

    private func changes(_ sequences: [SequenceProject], _ proposed: BlenderTiming,
                         previous: BlenderTiming? = nil) throws -> [(SequenceProject, Data)] {
        try BlenderCompatibility.updates(for: id, previous: previous ?? timing(), proposed: proposed, sequences: sequences)
    }

    @Test("Frames 49–96 keep their mapping across compatible renders and split points")
    func preservedCuts() throws {
        var sequences: [SequenceProject] = []
        for rate in [0.5, 1, 2] {
            for reverse in [false, true] {
                let clip = cut(rate: rate, reverse: reverse)
                let sequence = sequence("Cut \(rate) \(reverse)", [clip])
                var timeline = sequence.timeline
                try TimelineEditor.split(&timeline, clipID: clip.id, at: clip.start + clip.duration / 2)
                sequence.timeline = timeline
                sequences.append(sequence)
            }
        }
        let originals = sequences.map(\.timelineData)
        for end in [96, 120, 300] {
            let updates = try changes(sequences, timing(end))
            #expect(updates.count == sequences.count)
            for (sequence, bytes) in updates {
                let updated = try TimelineCodec.decode(bytes)
                var expected = sequence.timeline
                for index in expected.tracks[0].clips.indices {
                    expected.tracks[0].clips[index].sourceDuration = Double(end) / 24
                }
                #expect(updated == expected)
                let frames = updated.allClips.flatMap { clip in
                    (0..<24).map { offset in
                        let time = clip.start + (Double(offset) + 0.5) / (24 * clip.playbackRate)
                        return 1 + Int(floor(clip.sourceTime(at: time) * 24))
                    }
                }
                #expect(frames == (updated.allClips[0].isReversed ? Array((49...96).reversed()) : Array(49...96)))
            }
        }
        do {
            _ = try changes(sequences, timing(95))
            Issue.record("Accepted a replacement missing frame 96")
        } catch BlenderCompatibilityError.affectedEdits(let errors) {
            #expect(errors.count == sequences.count)
            #expect(errors.allSatisfy { $0.contains("frame 96") })
        }
        #expect(sequences.map(\.timelineData) == originals)
    }

    @Test("Source identity and actual frame count are independent of movie length")
    func rejectTimingChanges() throws {
        var renamed = timing()
        renamed.scene = "Another camera"
        var truncated = timing()
        truncated.frameCount = 239
        for proposed in [timing(340, first: 101), timing(300, fps: 30), timing(step: 2), renamed, truncated] {
            #expect(throws: BlenderCompatibilityError.self) { try changes([], proposed) }
        }
        #expect(try changes([], timing(fps: 48, base: 2)).isEmpty)
    }

    @Test("Fractional FPS and skipped source frame numbers keep half-open boundaries")
    func fractional() throws {
        let previous = timing(240_000, step: 3, fps: 24_000, base: 1_001)
        let shorter = timing(120_000, step: 3, fps: 24_000, base: 1_001)
        var clip = cut(rate: 2, reverse: true)
        clip.inPoint = 0.125
        clip.duration = (shorter.duration - clip.inPoint) / clip.playbackRate
        clip.sourceDuration = previous.duration
        let sequence = sequence("Fractional", [clip])
        let bytes = try #require(changes([sequence], shorter, previous: previous).first?.1)
        #expect(try TimelineCodec.decode(bytes).allClips.first?.sourceDuration == 5_005)
        // The final encoded sample starts on Blender frame 119,998.
        do {
            _ = try changes([sequence], timing(119_997, step: 3, fps: 24_000, base: 1_001), previous: previous)
            Issue.record("Accepted a missing sample")
        } catch BlenderCompatibilityError.affectedEdits(let errors) {
            #expect(errors.first?.contains("frame 119998") == true)
        }
        sequence.timeline.tracks[0].clips[0].duration += 0.000_001
        #expect(throws: BlenderCompatibilityError.self) { try changes([sequence], shorter, previous: previous) }
    }

    @Test("Odd-frame joins cover forward and reversed handles on disabled tracks and clips")
    func transitions() throws {
        var left = cut(rate: 2)
        left.isEnabled = false
        var right = cut(rate: 0.5, reverse: true)
        right.start = left.end
        let sequence = sequence("Alternate cut", [left, right])
        sequence.timeline.tracks[0].isEnabled = false
        sequence.timeline.transitions = [
            TransitionInstance(definitionID: "rx.cross-dissolve",
                               attachment: .between(outgoing: left.id, incoming: right.id), duration: 7.0 / 24)
        ]
        let main = sequenceWithSingleCut()
        do {
            _ = try changes([main, sequence], timing(96))
            Issue.record("Missing handles were ignored")
        } catch BlenderCompatibilityError.affectedEdits(let issues) {
            #expect(issues.count == 2)
            #expect(issues.allSatisfy { $0.contains("Alternate cut") && $0.contains("Numbered") })
            #expect(issues.first?.contains("97–104") == true)
            #expect(issues.last?.contains("97–98") == true)
        }
        #expect(try changes([main, sequence], timing(104)).count == 2)
        // Already-held tail frames need no extra samples on an equal-length refresh.
        #expect(try changes([sequence], timing(96), previous: timing(96)).count == 1)
    }

    private func sequenceWithSingleCut() -> SequenceProject { sequence("Main", [cut()]) }

    @Test("An unreadable sequence blocks the entire replacement even after display fallback")
    func unreadable() throws {
        let main = sequenceWithSingleCut()
        let original = main.timelineData
        let damaged = sequence("Damaged", [])
        damaged.timelineData = Data("broken".utf8)
        #expect(damaged.timeline.isEmpty)
        do {
            _ = try changes([main, damaged], timing(300))
            Issue.record("Accepted unreadable cut")
        } catch BlenderCompatibilityError.affectedEdits(let errors) {
            #expect(errors.first?.contains("Damaged") == true)
        }
        #expect(main.timelineData == original)
    }

    @Test("The latest edit is checked, and extending the movie enables a longer trim")
    func concurrentEditAndExtension() throws {
        let sequence = sequenceWithSingleCut()
        #expect(try changes([sequence], timing(120)).count == 1)
        sequence.timeline.tracks[0].clips[0].duration = 8
        #expect(throws: BlenderCompatibilityError.self) { try changes([sequence], timing(120)) }
        sequence.timelineData = try #require(changes([sequence], timing(300)).first?.1)
        let clipID = try #require(sequence.timeline.allClips.first?.id)
        try TimelineEditor.trimTrailing(&sequence.timeline, clipID: clipID, by: 4)
        #expect(sequence.timeline.allClips.first?.sourceEnd == 12.5)
    }

    @Test("Undo skips impossible cuts and keeps valid bounds even after removing the last clip")
    func undo() throws {
        let manager = UndoManager()
        manager.groupsByEvent = false
        let sequence = sequenceWithSingleCut()
        func edit(_ timeline: Timeline) {
            manager.beginUndoGrouping()
            sequence.editTimeline(timeline, undoManager: manager)
            manager.endUndoGrouping()
        }
        var extended = sequence.timeline
        extended.tracks[0].clips[0].duration = 8
        edit(extended)
        extended.tracks[0].clips.removeAll()
        edit(extended)
        BlenderCompatibility.refreshUndo(for: id, previous: timing(), proposed: timing(120), sequences: [sequence])
        manager.undo()
        #expect(!manager.canUndo)
        #expect(sequence.timeline.allClips.first?.sourceEnd == 4)
        #expect(sequence.timeline.allClips.first?.sourceDuration == 5)
        manager.redo()
        #expect(sequence.timeline.isEmpty)
        sequence.discardTimelineUndo()
        #expect(!manager.canUndo)
    }

    @Test("Reopening cannot collect a movie or job while a previous reader still holds the film")
    func recovery() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("Recovery-\(UUID()).rxfilmstudio")
        defer { try? fm.removeItem(at: root) }
        let container = try ModelContainer(for: ImportedAsset.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let asset = ImportedAsset(name: "Linked", kind: .video, originalPath: "")
        context.insert(asset)
        let first = ProjectStorage(packageURL: root)
        first.recoverBlenderMedia(context: context)
        let job = try first.blenderJob(UUID())
        let folder = first.blenderFolder(for: asset.id).appendingPathComponent("Renders")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let active = folder.appendingPathComponent("\(UUID()).mov")
        let thumbnail = folder.appendingPathComponent("\(UUID()).jpg")
        let previous = folder.appendingPathComponent("\(UUID()).mov")
        let linked = folder.appendingPathComponent("\(UUID()).mov")
        let linkedTarget = folder.appendingPathComponent("\(UUID()).mov")
        let alias = root.appendingPathComponent("Archived.mov")
        let inspection = folder.deletingLastPathComponent().appendingPathComponent("Thumbnail.jpg")
        let unrelated = folder.appendingPathComponent("\(UUID()).mov")
        try fm.createDirectory(at: unrelated, withIntermediateDirectories: false)
        for file in [active, thumbnail, previous, linked, linkedTarget, inspection] { try Data([1]).write(to: file) }
        try fm.createSymbolicLink(at: alias, withDestinationURL: linkedTarget)
        context.insert(ImportedAsset(name: "Linked take", kind: .video, originalPath: alias.path))
        let referenced = ImportedAsset(name: "Archived take", kind: .video, originalPath: linked.path)
        referenced.bookmarkData = try linked.bookmarkData()
        context.insert(referenced)
        asset.relativePath = first.relativePath(for: active)
        asset.thumbnailFilePath = first.relativePath(for: thumbnail)
        try context.save()

        let second = ProjectStorage(packageURL: root)
        second.recoverBlenderMedia(context: context)
        #expect(fm.fileExists(atPath: previous.path))
        #expect(fm.fileExists(atPath: job.path))
        try first.blenderLease?.close()
        try second.blenderLease?.close()
        let reopened = ProjectStorage(packageURL: root)
        reopened.recoverBlenderMedia(context: context)
        #expect(!fm.fileExists(atPath: previous.path))
        #expect(!fm.fileExists(atPath: inspection.path))
        #expect(!fm.fileExists(atPath: job.path))
        #expect(fm.fileExists(atPath: linked.path))
        #expect(fm.fileExists(atPath: alias.path))
        #expect(fm.fileExists(atPath: unrelated.path))
        #expect(fm.fileExists(atPath: active.path))
        #expect(fm.fileExists(atPath: thumbnail.path))
    }

    @Test("A failed commit or a newer persisted cut preserves the previous movie and timeline")
    func failedPublication() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("Publication-\(UUID())")
        defer { try? fm.removeItem(at: root) }
        let document = try ProjectDocument.create(at: root.appendingPathComponent("Publication.rxfilmstudio"))
        let context = document.container.mainContext
        let source = root.appendingPathComponent("Camera.blend")
        try Data([0]).write(to: source)
        let asset = ImportedAsset(name: "Camera", kind: .video, originalPath: source.path)
        asset.id = id
        try asset.linkBlenderSource(source)
        let fingerprint = try #require(BlenderFingerprint(source))
        var scene = BlenderScene(name: "Camera", first: 1, last: 240, step: 1, fpsNumerator: 24,
                                 fpsDenominator: 1, width: 128, height: 72)
        var link = try #require(asset.blenderLink)
        link.apply(.init(active: scene, scenes: [scene], thumbnailURL: nil), fingerprint: fingerprint)
        try asset.setBlenderLink(link)
        context.insert(asset)
        let sequence = sequenceWithSingleCut()
        context.insert(sequence)
        func result(_ scene: BlenderScene) throws -> BlenderRenderResult {
            let folder = try document.storage.blenderJob(UUID())
            let movie = folder.appendingPathComponent("movie.mov")
            let thumbnail = folder.appendingPathComponent("thumbnail.jpg")
            try Data([1, 2, 3]).write(to: movie)
            try Data([4]).write(to: thumbnail)
            return BlenderRenderResult(scene: scene, frameCount: scene.frameCount, movieURL: movie, thumbnailURL: thumbnail)
        }
        try BlenderPublication.publish(result(scene), to: asset, job: UUID(), fingerprint: fingerprint,
                                       expected: link, context: context)
        let exporter = ModelContext(document.container)
        let cached = try #require(exporter.fetch(FetchDescriptor<ImportedAsset>()).first)
        let first = try #require(cached.resolveURL())
        let pinned = try BlenderExportSnapshot(timeline: sequence.timeline, context: exporter)
        var stale = sequence.timeline
        var extra = cut(rate: 2, reverse: true)
        extra.start = 6
        extra.inPoint = 8 + 1.0 / 24
        extra.sourceDuration = 15
        stale.tracks[0].clips.append(extra)
        do {
            _ = try BlenderExportSnapshot(timeline: stale, context: exporter)
            Issue.record("A stale second cut past the last rendered frame was accepted")
        } catch let error as BlenderFailure {
            #expect(error.message.contains("frame 241"))
        }
        stale.tracks[0].clips[1].isEnabled = false
        #expect(try BlenderExportSnapshot(timeline: stale, context: exporter).media[id]?.fileURL == first)
        link = try #require(asset.blenderLink)
        try BlenderPublication.publish(result(scene), to: asset, job: UUID(), fingerprint: fingerprint,
                                       expected: link, context: context)
        let previous = try #require(asset.resolveURL())
        #expect(previous != first)
        #expect(pinned.media[id]?.fileURL == first)
        #expect(try BlenderExportSnapshot(timeline: sequence.timeline, context: exporter).media[id]?.fileURL == previous)
        var extended = sequence.timeline
        extended.tracks[0].clips[0].sourceDuration = 15
        try pinned.validate(for: extended, in: document.storage)
        #expect(pinned.timeline.allClips.first?.sourceDuration == 10)
        extended.tracks[0].clips[0].start += 1
        #expect(throws: BlenderFailure.self) { try pinned.validate(for: extended, in: document.storage) }
        try Data([1]).write(to: first)
        #expect(throws: BlenderFailure.self) { try pinned.validate(for: sequence.timeline, in: document.storage) }
        let previousThumbnail = asset.thumbnailFilePath
        let original = sequence.timelineData
        scene.last = 120
        link = try #require(asset.blenderLink)
        link.override = scene
        try asset.setBlenderLink(link)
        let job = UUID()
        let renders = previous.deletingLastPathComponent()
        do {
            try BlenderPublication.publish(result(scene), to: asset, job: job, fingerprint: fingerprint,
                                           expected: link, context: context) { _ in
                #expect(sequence.timeline.allClips.first?.sourceDuration == 5)
                #expect(asset.resolveURL() != previous)
                throw CocoaError(.fileWriteOutOfSpace)
            }
            Issue.record("An out-of-space save was accepted")
        } catch let error as CocoaError {
            #expect(error.code == .fileWriteOutOfSpace)
        }
        #expect(sequence.timelineData == original)
        #expect(asset.resolveURL() == previous)
        #expect(asset.thumbnailFilePath == previousThumbnail)
        #expect(asset.durationSeconds == 10)
        for ext in ["mov", "jpg"] {
            #expect(!fm.fileExists(atPath: renders.appendingPathComponent(job.uuidString + "." + ext).path))
        }
        let editor = ModelContext(document.container)
        let latest = try #require(editor.fetch(FetchDescriptor<SequenceProject>()).first)
        latest.timeline.tracks[0].clips[0].duration = 8
        try editor.save()
        #expect(throws: BlenderCompatibilityError.self) {
            try BlenderPublication.publish(result(scene), to: asset, job: UUID(), fingerprint: fingerprint,
                                           expected: link, context: context)
        }
        #expect(asset.resolveURL() == previous)
        try Data([1]).write(to: previous)
        #expect(asset.resolveURL() == nil)
        #expect(throws: BlenderFailure.self) { try BlenderExportSnapshot(timeline: latest.timeline, context: context) }
        await document.close()
    }

    @Test("A linked folder cannot redirect job creation or recovery outside the film")
    func linkedMediaFolder() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("BlenderFolder-\(UUID())")
        defer { try? fm.removeItem(at: root) }
        let storage = ProjectStorage(packageURL: root.appendingPathComponent("Film.rxfilmstudio"))
        try storage.ensureDirectories()
        let external = root.appendingPathComponent("External")
        try fm.createDirectory(at: external, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: storage.blenderRoot, withDestinationURL: external)
        #expect(throws: BlenderFailure.self) { try storage.blenderJob(UUID()) }
        #expect(try fm.contentsOfDirectory(atPath: external.path).isEmpty)
    }

    @Test("A film store created before Blender retains ordinary imported footage")
    func lightweightMigration() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("Legacy-\(UUID()).rxfilmstudio")
        defer { try? fm.removeItem(at: root) }
        let storage = ProjectStorage(packageURL: root)
        try storage.ensureDirectories()
        let metadata = DocumentMetadata(id: UUID(), formatVersion: DocumentMetadata.currentFormatVersion,
                                        createdAt: Date(), appVersion: "1")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(metadata).write(to: storage.metadataURL)
        let path = "Media/Imported/Original.mov"
        try Data([1, 2]).write(to: storage.absoluteURL(for: path))
        do {
            let old = try ModelContainer(for: PreBlender.ImportedAsset.self,
                                         configurations: ModelConfiguration(url: storage.storeURL))
            let row = PreBlender.ImportedAsset()
            row.id = id
            row.relativePath = path
            old.mainContext.insert(row)
            try old.mainContext.save()
        }
        let reopened = try ProjectDocument.open(root)
        let restored = try #require(reopened.container.mainContext.fetch(FetchDescriptor<ImportedAsset>()).first)
        #expect(restored.id == id)
        #expect(!restored.isBlender)
        let resolved = try #require(restored.resolveURL())
        #expect(resolved.path == reopened.storage.absoluteURL(for: path).path)
        #expect(try Data(contentsOf: resolved) == Data(contentsOf: storage.absoluteURL(for: path)))
        await reopened.close()
    }
}

/// Before externalSourceData, imported footage had exactly these persisted fields.
private enum PreBlender {
    @Model final class ImportedAsset {
        var id = UUID()
        var marketplaceItemId: String?
        var name = "Original"
        var createdAt = Date()
        var updatedAt = Date()
        var groupID: UUID?
        var kind = "video"
        var relativePath: String?
        var bookmarkData: Data?
        var bookmarkIsSecurityScoped = false
        var captureMetadata: Data?
        var originalPath = ""
        var durationSeconds: Double = 0
        var width = 0
        var height = 0
        var thumbnailFilePath: String?
        init() {}
    }
}
