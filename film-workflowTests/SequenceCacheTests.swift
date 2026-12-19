import Foundation
import Testing
import VideoEditorCore

@testable import film_workflow

@MainActor
struct SequenceCacheTests {
    @Test("A stored timeline update replaces the empty cached cut")
    func refreshesCachedTimeline() throws {
        let sequence = SequenceProject(name: "First cut")
        #expect(sequence.timeline.allClips.isEmpty)
        var updated = sequence.timeline
        let clip = Clip(source: .init(id: "remotion:test", kind: .remotion, displayName: "Title"), start: 0, duration: 4)
        try TimelineEditor.insert(&updated, clip: clip, on: #require(updated.tracks.first { $0.kind == .video }).id)
        // SwiftData can refresh the stored property after an agent saves in a
        // different context, without invoking the computed timeline setter.
        sequence.timelineData = try TimelineCodec.encode(updated)
        #expect(sequence.timeline.duration == 4)
        #expect(sequence.timeline.allClips.map(\.id) == [clip.id])
    }
}
