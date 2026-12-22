import Foundation
import SwiftData
import Testing
import VideoEditorCore

@testable import film_workflow

@Suite("Timeline focus")
@MainActor
struct TimelineFocusTests {
    private func makeDocument() throws -> ProjectDocument {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("TimelineFocus-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("Focus")
            .appendingPathExtension("rxfilmstudio")
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        return try ProjectDocumentController.shared.createDocument(at: url)
    }

    private func clip(_ start: TimeInterval, _ duration: TimeInterval, id: UUID = UUID()) -> Clip {
        Clip(
            id: id,
            source: ClipSource(id: "image:\(UUID().uuidString)", kind: .image, displayName: "Shot"),
            start: start,
            duration: duration
        )
    }

    @Test("Drag release merges independent peer moves and keeps conflicting edits out of undo")
    func peerEditDuringDrag() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "Drag-\(UUID()).rxfilmstudio")
        defer { try? FileManager.default.removeItem(at: url) }
        let film = try ProjectDocument.create(at: url)
        let host = try #require(film.session)
        let sequence = SequenceProject(name: "Cut")
        let left = clip(0, 2)
        let right = clip(8, 2)
        let track = try #require(sequence.timeline.tracks.first { $0.kind == .video })
        try TimelineEditor.insert(&sequence.timeline, clip: left, on: track.id)
        try TimelineEditor.insert(&sequence.timeline, clip: right, on: track.id)
        film.container.mainContext.insert(sequence)
        try await host.flush()

        let base = sequence.timeline
        var draft = base
        try TimelineEditor.move(&draft, clipID: left.id, to: 2)
        let peer = try await ProjectDocument.openForEditor(url)
        let remote = try #require(peer.session)
        let other = try #require(peer.editorStore.sequences.first)
        try TimelineEditor.move(&other.timeline, clipID: right.id, to: 6)
        try await remote.flush()
        let saved = other.timeline
        for _ in 0..<100 where sequence.timeline != saved {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(sequence.timeline == saved)
        let undo = UndoManager()
        undo.groupsByEvent = false
        sequence.editTimeline(draft, basedOn: base, undoManager: undo)
        try await host.flush()
        #expect(sequence.timeline.clip(id: left.id)?.start == 2)
        #expect(sequence.timeline.clip(id: right.id)?.start == 6)
        try #require(undo.canUndo)
        undo.undo()
        try await host.flush()
        #expect(sequence.timeline == saved)
        #expect(!undo.canUndo)

        var competing = base
        try TimelineEditor.move(&competing, clipID: right.id, to: 5)
        sequence.editTimeline(competing, basedOn: base, undoManager: undo)
        do {
            try await host.flush()
            Issue.record("A conflicting move must not replace the peer's edit")
        } catch {
            #expect(host.hasConflict)
        }
        #expect(!undo.canUndo)
        #expect(sequence.timeline == competing)
        host.resolve(keepDraft: false)
        try await host.flush()
        #expect(sequence.timeline == saved)
        #expect(await peer.close())
        #expect(await film.close())
    }

    @Test("Adding a clip asks the views to show that clip")
    func addClipFocuses() async throws {
        let document = try makeDocument()
        let parent = document.packageURL.deletingLastPathComponent()
        defer {
            try? FileManager.default.removeItem(at: parent)
        }

        // A generated still is the cheapest source a clip can point at.
        let context = document.container.mainContext
        let project = ImageGenProject(name: "Still")
        context.insert(project)
        context.insert(GeneratedImage(imageFilePath: "Media/Images/missing.png", prompt: "x", project: project))
        let sequence = SequenceProject(name: "Cut")
        context.insert(sequence)
        try context.save()

        var timeline = sequence.timeline
        let placed = clip(3, 4)
        try TimelineEditor.insert(&timeline, clip: placed, on: #require(timeline.tracks.first { $0.kind == .video }).id)
        sequence.timeline = timeline
        try context.save()

        document.focusTimeline(sequenceID: sequence.id, clipID: placed.id, time: placed.start)
        let focus = try #require(document.pendingTimelineFocus)
        #expect(focus.sequenceID == sequence.id)
        #expect(focus.clipID == placed.id)
        #expect(focus.time == 3)
        await ProjectDocumentController.shared.close(document)
    }

    @Test("The same clip twice still counts as a new request")
    func repeatedFocusIsDistinct() {
        let sequenceID = UUID(), clipID = UUID()
        let first = TimelineFocus(sequenceID: sequenceID, clipID: clipID, time: 2)
        let second = TimelineFocus(sequenceID: sequenceID, clipID: clipID, time: 2)
        // `.task(id:)` only re-runs when the value changes, so two identical
        // edits must not compare equal or the second would be ignored.
        #expect(first != second)
    }

    @Test("A negative time is clamped rather than seeking before the start")
    func clampsTime() {
        #expect(TimelineFocus(sequenceID: UUID(), time: -5).time == 0)
    }

    @Test("A rearranged timeline focuses the clip that moved")
    func focusTargetPicksTheChange() {
        let stableID = UUID(), movedID = UUID()
        var before = Timeline(width: 1920, height: 1080, fps: 30)
        let videoTrack = before.tracks.first { $0.kind == .video }!.id
        try? TimelineEditor.insert(&before, clip: clip(0, 5, id: stableID), on: videoTrack)
        try? TimelineEditor.insert(&before, clip: clip(5, 5, id: movedID), on: videoTrack)

        var after = Timeline(width: 1920, height: 1080, fps: 30)
        let afterTrack = after.tracks.first { $0.kind == .video }!.id
        try? TimelineEditor.insert(&after, clip: clip(0, 5, id: stableID), on: afterTrack)
        try? TimelineEditor.insert(&after, clip: clip(5, 9, id: movedID), on: afterTrack)

        let target = SequenceProject.focusTarget(before: before, after: after)
        #expect(target?.clipID == movedID)

        // A brand-new clip wins over an unchanged one.
        let addedID = UUID()
        var grown = after
        try? TimelineEditor.insert(&grown, clip: clip(14, 3, id: addedID), on: afterTrack)
        #expect(SequenceProject.focusTarget(before: after, after: grown)?.clipID == addedID)

        // Nothing at all: no focus rather than a wrong one.
        #expect(SequenceProject.focusTarget(before: nil, after: Timeline(width: 1920, height: 1080, fps: 30)) == nil)
    }
}
