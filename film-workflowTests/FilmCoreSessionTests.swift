import AppKit
import Darwin
import FilmCoreProtocol
import Foundation
import SwiftData
import Testing
import VideoEditorCore
@testable import film_workflow

@MainActor
@Suite("Embedded film core", .serialized)
struct FilmCoreSessionTests {
    @Test(arguments: [false, true])
    func closeDrainsEditsMadeWhileSaving(resizeExisting: Bool) async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "Closing-\(UUID()).rxfilmstudio")
        defer { try? FileManager.default.removeItem(at: url) }
        let film = try ProjectDocument.create(at: url)
        await film.finishRecovery()
        let session = try #require(film.session)
        let context = film.container.mainContext
        context.autosaveEnabled = false
        let sequence = SequenceProject(name: "First draft")
        context.insert(sequence)
        if resizeExisting {
            try await session.flush()
            // The core returns its own modification date for a timeline edit.
            // Installing it saves the projection while the rename is pending.
            sequence.timeline.width = 1280
            sequence.updatedAt = Date(timeIntervalSince1970: 1)
        }
        let initial = session.changeCount
        let closing = Task { try await session.close() }
        // changeCount advances synchronously when the projection is saved,
        // just before the first IPC round trip. No autosave will follow.
        for _ in 0..<500 where session.changeCount == initial { await Task.yield() }
        try #require(session.changeCount > initial)
        sequence.name = "Final draft"
        try await closing.value
        #expect(await film.close())
        let reopened = try await ProjectDocument.openForEditor(url)
        #expect(reopened.editorStore.sequences.first?.name == "Final draft")
        if resizeExisting { #expect(reopened.editorStore.sequences.first?.timeline.width == 1280) }
        #expect(await reopened.close())
    }

    @Test func closeDrainsFileOnlyEditsMadeWhileSaving() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "ClosingMedia-\(UUID()).rxfilmstudio")
        defer { try? FileManager.default.removeItem(at: url) }
        let film = try ProjectDocument.create(at: url)
        await film.finishRecovery()
        let session = try #require(film.session)
        let context = film.container.mainContext
        context.autosaveEnabled = false
        let path = try film.storage.saveAudio(Data("original".utf8), extension: "wav")
        try await session.flush()
        context.insert(SequenceProject(name: "Assembly"))
        let initial = session.changeCount
        let closing = Task { try await session.close() }
        for _ in 0..<500 where session.changeCount == initial { await Task.yield() }
        try #require(session.changeCount > initial)
        // Change an existing staged file after the save captured its inputs.
        // No model change or explicit save will signal the later edit.
        let replacement = Data("revised audio".utf8)
        try replacement.write(to: film.storage.absoluteURL(for: path), options: .atomic)
        #expect(!context.hasChanges)
        try await closing.value
        #expect(try Data(contentsOf: url.appending(path: path)) == replacement)
        #expect(await film.close())
    }

    @Test func disconnectedEditorCannotAcknowledgeRecordingWrites() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let film = try ProjectDocument.create(at: root.appending(path: "Closed.rxfilmstudio"))
        let session = try #require(film.session)
        #expect(await film.close())
        await #expect(throws: RPCError.disconnected) { try await session.flush() }
        await #expect(throws: RPCError.disconnected) {
            _ = try await RecordingCapture.begin(film, under: root)
        }
        #expect(try RecordingCapture.interrupted(film, under: root).isEmpty)
    }

    @Test func editorAndAutomationShareOneStore() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "Shared.rxfilmstudio")
        let film = try ProjectDocument.create(at: url)
        let session = try #require(film.session)
        #expect(film.container.configurations.allSatisfy { $0.isStoredInMemoryOnly })
        #expect(film.storage.packageURL != film.packageURL)
        let holder = try #require(FilmLockHolder.read(package: url))
        #expect(holder.pid != getpid())
        let sequence = SequenceProject(name: "Assembly")
        let context = film.container.mainContext
        context.insert(sequence)
        let captions = CaptionProject(name: "Dialogue")
        context.insert(captions)
        let segment = CaptionSegment(startMs: 50, endMs: 500, text: "Hello")
        segment.project = captions
        context.insert(segment)
        let path = try film.storage.saveAudio(Data("staged".utf8), extension: "wav")
        try context.save()
        try await session.flush()
        #expect(try Data(contentsOf: url.appending(path: path)) == Data("staged".utf8))
        let other = try await ProjectDocument.openForEditor(url)
        let peer = try #require(other.session)
        #expect(FilmLockHolder.read(package: url)?.pid == holder.pid)
        #expect(other.editorStore.sequences.first?.id == sequence.id)
        #expect(other.editorStore.captions.first?.orderedSegments.first?.uuid == segment.uuid)
        let before = session.previewRevision(for: sequence.id)
        let result = try await peer.call("sequence.get", params: ["sequenceID": .string(sequence.id.uuidString)])
        var timeline = sequence.timeline
        timeline.width = 640
        _ = try await peer.call("sequence.applyEdit", params: [
            "sequenceID": .string(sequence.id.uuidString), "mutationID": .string(UUID().uuidString),
            "expectedSequenceRevision": try #require(result["sequenceRevision"]), "timeline": try .encode(timeline)
        ])
        for _ in 0..<100 where sequence.timeline.width != 640 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(sequence.timeline.width == 640)
        #expect(session.previewRevision(for: sequence.id) > before)
        await other.close()
        #expect(FilmLockHolder.read(package: url)?.pid == holder.pid)
        let undo = UndoManager()
        timeline.width = 720
        sequence.editTimeline(timeline, undoManager: undo)
        try await session.flush()
        #expect(undo.canUndo)
        undo.undo()
        try await session.flush()
        #expect(sequence.timeline.width == 640)
        let preview = session.previewRevision(for: sequence.id)
        film.setEffectsBrowserVisible(true)
        try await session.flush()
        #expect(session.previewRevision(for: sequence.id) == preview)
        await film.close()
        let copy = root.appending(path: "Copy.rxfilmstudio")
        try FileManager.default.copyItem(at: url, to: copy)
        let reopened = try await ProjectDocument.openForEditor(copy)
        #expect(reopened.editorStore.sequences.first?.timeline.width == 640)
        #expect(reopened.panelLayout.effectsBrowserVisible == true)
        #expect(reopened.editorStore.captions.first?.orderedSegments.first?.text == "Hello")
        await reopened.close()
    }
}

extension FilmCoreSessionTests {
    @Test func billingRecoveryRespectsBudgetAndRequiresSafeReplay() {
        typealias Recovery = RemoteFilmDocumentSession.BillingRecovery
        let keyed: [String: JSONValue] = ["idempotencyKey": .string("take-1")]
        func error(_ reason: String, required: Int = 40) -> RPCError {
            RPCError(-32011, "billing.required", data: .object([
                "reason": .string(reason), "availableCredits": .int(5), "requiredCredits": .int(required)
            ]))
        }
        #expect(Recovery(error("maxCredits"), method: "generate.video", params: keyed) == nil)
        #expect(Recovery(error("billing"), method: "generate.video", params: keyed) == nil)
        #expect(Recovery(error("insufficient_credits", required: 0), method: "generate.video", params: keyed) == nil)
        #expect(Recovery(error("insufficient_credits"), method: "caption.transcribe", params: [:]) == nil)
        #expect(Recovery(error("insufficient_credits"), method: "generate.video", params: keyed) == .topUp(required: 40))
        #expect(Recovery(error("flowcy_subscription_required"), method: "generate.resume", params: [:]) == .subscription)
        #expect(Recovery(error("flowcy_subscription_required"), method: "models.list", params: [:]) == .subscription)
    }

    @Test func autosaveCannotPublishLaterGesturesAheadOfUndoHistory() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "Queued-\(UUID()).rxfilmstudio")
        defer { try? FileManager.default.removeItem(at: url) }
        let film = try ProjectDocument.create(at: url)
        let session = try #require(film.session)
        let sequence = SequenceProject(name: "Assembly")
        film.container.mainContext.insert(sequence)
        let undo = UndoManager()
        undo.groupsByEvent = false
        let initial = sequence.timeline
        let params: [String: JSONValue] = ["sequenceID": .string(sequence.id.uuidString)]
        func resize(_ width: Int) {
            var timeline = sequence.timeline
            timeline.width = width
            sequence.editTimeline(timeline, undoManager: undo)
        }
        // Queue the save and gestures without giving the writer time to run.
        try film.container.mainContext.save()
        resize(640)
        resize(720)
        resize(960)
        try await session.flush()
        let created = try await session.call("sequence.get", params: params)
        #expect(created["timeline"]?["width"]?.int == 960)
        let revision = try #require(created["sequenceRevision"]?.int)
        sequence.name = "Renamed"
        try film.container.mainContext.save()
        resize(1024)
        resize(1280)
        try await session.flush()
        let edited = try await session.call("sequence.get", params: params)
        #expect(edited["sequenceRevision"]?.int == revision + 2)
        #expect(edited["timeline"]?["width"]?.int == 1280)
        #expect(!session.hasConflict)
        for width in [1024, 960, 720, 640, initial.width] {
            undo.undo()
            #expect(sequence.timeline.width == width)
        }
        #expect(!undo.canUndo)
        try await session.flush()
        #expect(await film.close())
        let reopened = try await ProjectDocument.openForEditor(url)
        #expect(reopened.editorStore.sequences.first?.timeline == initial)
        #expect(reopened.editorStore.sequences.first?.name == "Renamed")
        #expect(await reopened.close())
    }

    @Test func independentClipMovesCanMergeButRemovedTargetsCannot() throws {
        var base = Timeline()
        let video = try #require(base.tracks.first { $0.kind == .video })
        let media = ClipSource(id: "image:\(UUID())", kind: .image, displayName: "Still")
        let left = Clip(source: media, start: 0, duration: 2)
        let right = Clip(source: media, start: 6, duration: 2)
        try TimelineEditor.insert(&base, clip: left, on: video.id)
        try TimelineEditor.insert(&base, clip: right, on: video.id)
        var local = base
        try TimelineEditor.move(&local, clipID: left.id, to: 2)
        var remote = base
        try TimelineEditor.move(&remote, clipID: right.id, to: 5)
        let merged = try #require(TimelineReconciliation.merge(base: base, local: local, remote: remote))
        #expect(merged.clip(id: left.id)?.start == 2)
        #expect(merged.clip(id: right.id)?.start == 5)
        try TimelineEditor.move(&remote, clipID: right.id, to: 3)
        #expect(TimelineReconciliation.merge(base: base, local: local, remote: remote) == nil)
        TimelineEditor.remove(&remote, clipID: left.id)
        #expect(TimelineReconciliation.merge(base: base, local: local, remote: remote) == nil)
    }

    @Test func movingBetweenTracksCannotRestoreADeletedClip() throws {
        var base = Timeline()
        let origin = try #require(base.tracks.first { $0.kind == .video })
        let destination = TimelineEditor.addTrack(&base, kind: .video)
        let source = ClipSource(id: "image:\(UUID())", kind: .image, displayName: "Still")
        let clip = Clip(source: source, start: 0, duration: 2)
        try TimelineEditor.insert(&base, clip: clip, on: origin.id)
        var moved = base
        try TimelineEditor.move(&moved, clipID: clip.id, to: 1, onTrack: destination)
        var other = base
        other.width += 100
        let combined = try #require(TimelineReconciliation.merge(base: base, local: moved, remote: other))
        #expect(combined.track(containing: clip.id)?.id == destination)
        #expect(combined.width == other.width)
        TimelineEditor.remove(&other, clipID: clip.id)
        #expect(TimelineReconciliation.merge(base: base, local: moved, remote: other) == nil)
        #expect(TimelineReconciliation.merge(base: base, local: other, remote: moved) == nil)
    }

    @Test func reconnectDoesNotDisturbOtherFilms() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try ProjectDocument.create(at: root.appending(path: "A.rxfilmstudio"))
        let b = try ProjectDocument.create(at: root.appending(path: "B.rxfilmstudio"))
        let first = try #require(a.session)
        let second = try #require(b.session)
        let aPID = try #require(FilmLockHolder.read(package: a.packageURL)?.pid)
        let bPID = try #require(FilmLockHolder.read(package: b.packageURL)?.pid)
        let id = try await first.call("sequence.create")["sequenceID"]
        let session = try await first.call("film.info")["sessionID"]
        try #require(aPID != bPID && aPID > 1 && aPID != getpid())
        try #require(kill(aPID, SIGKILL) == 0)
        _ = try await second.call("sequence.create", params: ["name": .string("Unaffected")])
        for _ in 0..<150 where FilmLockHolder.read(package: a.packageURL)?.pid == aPID {
            try await Task.sleep(for: .milliseconds(40))
        }
        try await first.flush()
        #expect(try await first.call("film.info")["sessionID"] != session)
        #expect(a.editorStore.sequences.first?.id.uuidString == id?.string)
        #expect(b.editorStore.sequences.first?.name == "Unaffected")
        #expect(FilmLockHolder.read(package: b.packageURL)?.pid == bPID)
        #expect(await a.close())
        #expect(await b.close())
    }

    @Test func sourceOnlyChangesAreScopedAndConflictingDraftsSurvive() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "Sources.rxfilmstudio")
        let controller = ProjectDocumentController.shared
        let film = try controller.createDocument(at: url)
        let host = try #require(film.session)
        let project = RemotionProject(name: "Opener")
        let cut = SequenceProject(name: "Opening")
        let untouched = SequenceProject(name: "Credits")
        let context = film.container.mainContext
        context.insert(project)
        context.insert(cut)
        context.insert(untouched)
        let track = try #require(cut.timeline.tracks.first { $0.kind == .video })
        let source = ClipSource(id: "remotion:\(project.id)", kind: .remotion, displayName: project.name)
        try TimelineEditor.insert(&cut.timeline, clip: Clip(source: source, start: 0, duration: 2), on: track.id)
        let relative = "Remotion/\(project.id)/src/Theme.ts"
        let file = film.storage.absoluteURL(for: relative)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("first".utf8).write(to: file)
        try await host.flush()
        let peer = try await ProjectDocument.openForEditor(url)
        let remote = try #require(peer.session)
        let original = host.previewRevision(for: cut.id)
        let other = host.previewRevision(for: untouched.id)
        let draft = Data("my draft".utf8)
        let changed = Data("updated remotely".utf8)
        try draft.write(to: file, options: .atomic)
        try changed.write(to: peer.storage.absoluteURL(for: relative), options: .atomic)
        try await remote.flush()
        for _ in 0..<100 where !host.hasConflict { try await Task.sleep(for: .milliseconds(20)) }
        #expect(host.hasConflict)
        #expect(try Data(contentsOf: file) == draft)
        #expect(host.previewRevision(for: cut.id) == original + 1)
        #expect(host.previewRevision(for: untouched.id) == other)
        controller.requestOpen(url)
        for _ in 0..<80 where !NSApp.windows.contains(where: { $0.title == film.displayName }) {
            try await Task.sleep(for: .milliseconds(50))
        }
        let window = try #require(NSApp.windows.first { $0.title == film.displayName })
        try await Task.sleep(for: .milliseconds(450))
        let view = try #require(window.contentView)
        view.layoutSubtreeIfNeeded()
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        Attachment.record(png, named: "FilmCore-Conflict.png")
        host.resolve(keepDraft: false)
        try await host.flush()
        #expect(try Data(contentsOf: file) == changed)
        #expect(await peer.close())
        window.close()
        for _ in 0..<100 where controller.document(for: url) != nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(controller.document(for: url) == nil)
    }
}
