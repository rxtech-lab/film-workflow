import XCTest
import VideoEditorCore
@testable import VideoEditorUI

final class TimelineInteractionTests: XCTestCase {
    @MainActor
    func testDragReturnsOneDraftAgainstMouseDownTimeline() throws {
        var timeline = Timeline()
        let track = try XCTUnwrap(timeline.tracks.first { $0.kind == .video })
        let clip = Clip(source: ClipSource(id: "still", kind: .image, displayName: "Still"), start: 0, duration: 2)
        try TimelineEditor.insert(&timeline, clip: clip, on: track.id)
        var drag = ClipDragState(clip: clip, trackID: track.id, mode: .move, base: timeline)
        for position in 1...5 {
            var preview = try XCTUnwrap(drag.base)
            try TimelineEditor.move(&preview, clipID: clip.id, to: Double(position))
            drag.draft = preview
        }
        // Another client moved the same clip before the pointer was released.
        try TimelineEditor.move(&timeline, clipID: clip.id, to: 8)
        let (base, draft) = try XCTUnwrap(drag.finish(clipID: clip.id))
        XCTAssertEqual(base.clip(id: clip.id)?.start, 0)
        XCTAssertEqual(draft.clip(id: clip.id)?.start, 5)
        XCTAssertEqual(timeline.clip(id: clip.id)?.start, 8)
        XCTAssertNil(drag.finish(clipID: clip.id))
    }

    @MainActor
    func testLaneUnderPointerStaysWithDraftDuringRemoteReorder() throws {
        let clip = Clip(source: ClipSource(id: "still", kind: .image, displayName: "Still"), start: 0, duration: 2)
        let source = Track(kind: .video, name: "V1", clips: [clip])
        let target = Track(kind: .video, name: "V2")
        var timeline = Timeline(tracks: [source, target, Track(kind: .video, name: "V3")])
        var drag = ClipDragState(clip: clip, trackID: source.id, mode: .move, base: timeline)
        timeline.tracks.swapAt(1, 2)
        var preview = drag.canvasTimeline(current: timeline)
        XCTAssertEqual(preview.tracks[1].id, target.id)
        try TimelineEditor.move(&preview, clipIDs: [clip.id], by: 0, laneOffset: 1)
        drag.draft = preview
        let (_, draft) = try XCTUnwrap(drag.finish(clipID: clip.id))
        XCTAssertEqual(draft[trackID: target.id]?.clips.first?.id, clip.id)
        XCTAssertEqual(drag.canvasTimeline(current: timeline), timeline)
    }

    @MainActor
    func testCancelledRejectedAndUnchangedDragsDoNotCommit() throws {
        var timeline = Timeline()
        let track = try XCTUnwrap(timeline.tracks.first { $0.kind == .video })
        let clip = Clip(source: ClipSource(id: "still", kind: .image, displayName: "Still"), start: 0, duration: 2)
        try TimelineEditor.insert(&timeline, clip: clip, on: track.id)
        var drag = ClipDragState(clip: clip, trackID: track.id, mode: .trimTrailing, base: timeline)
        drag.draft = timeline
        var unchanged = drag
        XCTAssertNil(unchanged.finish(clipID: clip.id))
        try TimelineEditor.trimTrailing(&timeline, clipID: clip.id, by: -1)
        drag.draft = timeline
        var rejected = drag
        rejected.rejection = "Overlap"
        XCTAssertNil(rejected.finish(clipID: clip.id))
        drag.cancel()
        XCTAssertTrue(drag.cancelled)
        XCTAssertNil(drag.previewClip)
        XCTAssertNil(drag.draft)
        XCTAssertNil(drag.finish(clipID: clip.id))
        XCTAssertFalse(drag.cancelled)
    }

    @MainActor
    func testNarrowClipsAndCapabilityHitTesting() {
        for width in [4.0, 12, 100, 1000] {
            XCTAssertEqual(TimelineClipInteraction.mode(at: 0, width: width, capabilities: [.duration, .drag], tool: .select), .trimLeading)
            XCTAssertEqual(TimelineClipInteraction.mode(at: width, width: width, capabilities: [.duration, .drag], tool: .select), .trimTrailing)
            XCTAssertEqual(TimelineClipInteraction.mode(at: width / 2, width: width, capabilities: [.duration, .drag], tool: .select), .move)
            XCTAssertNil(TimelineClipInteraction.mode(at: 0, width: width, capabilities: [.duration, .drag], tool: .blade))
            XCTAssertNil(TimelineClipInteraction.mode(at: 0, width: width, capabilities: [], tool: .select))
        }
    }

    @MainActor
    func testSpeedBarEdgesRetimeWhileLowerEdgesTrim() {
        let capabilities: TimelineEditingCapabilities = [.duration, .speed, .drag]
        for width in [4.0, 12, 100, 1000] {
            XCTAssertEqual(TimelineClipInteraction.mode(at: 0, y: 5, width: width, capabilities: capabilities, tool: .select, showsSpeedOverlay: true), .retimeLeading)
            XCTAssertEqual(TimelineClipInteraction.mode(at: width, y: 5, width: width, capabilities: capabilities, tool: .select, showsSpeedOverlay: true), .retimeTrailing)
            XCTAssertEqual(TimelineClipInteraction.mode(at: 0, y: 25, width: width, capabilities: capabilities, tool: .select, showsSpeedOverlay: true), .trimLeading)
            XCTAssertEqual(TimelineClipInteraction.mode(at: width, y: 25, width: width, capabilities: capabilities, tool: .select, showsSpeedOverlay: true), .trimTrailing)
            XCTAssertNil(TimelineClipInteraction.mode(at: 0, y: 5, width: width, capabilities: capabilities, tool: .blade, showsSpeedOverlay: true))
        }
        var clip = Clip(source: ClipSource(id: "audio", kind: .audio, displayName: "Audio"), start: 0, duration: 2)
        XCTAssertFalse(TimelineClipInteraction.showsSpeedOverlay(for: clip))
        clip.playbackRate = 1.2
        XCTAssertTrue(TimelineClipInteraction.showsSpeedOverlay(for: clip))
        clip.source.capabilities.remove(.speed)
        XCTAssertFalse(TimelineClipInteraction.showsSpeedOverlay(for: clip))
    }

    @MainActor
    func testWaveformStripAdjustsVolumeWhileEdgesTrim() {
        let capabilities: TimelineEditingCapabilities = [.duration, .speed, .drag]
        let top: CGFloat = 32
        for width in [4.0, 12, 100, 1000] {
            // Inside the strip: the edges still trim, the middle sets volume.
            XCTAssertEqual(TimelineClipInteraction.mode(at: width / 2, y: 40, width: width, capabilities: capabilities, tool: .select, waveformTop: top), .volume)
            XCTAssertEqual(TimelineClipInteraction.mode(at: 0, y: 40, width: width, capabilities: capabilities, tool: .select, waveformTop: top), .trimLeading)
            XCTAssertEqual(TimelineClipInteraction.mode(at: width, y: 40, width: width, capabilities: capabilities, tool: .select, waveformTop: top), .trimTrailing)
            // Above the strip the body moves; without a strip nothing changes.
            XCTAssertEqual(TimelineClipInteraction.mode(at: width / 2, y: 20, width: width, capabilities: capabilities, tool: .select, waveformTop: top), .move)
            XCTAssertEqual(TimelineClipInteraction.mode(at: width / 2, y: 40, width: width, capabilities: capabilities, tool: .select, waveformTop: nil), .move)
            XCTAssertNil(TimelineClipInteraction.mode(at: width / 2, y: 40, width: width, capabilities: capabilities, tool: .blade, waveformTop: top))
        }
        // Volume needs no drag capability: a pinned clip can still be turned down.
        XCTAssertEqual(TimelineClipInteraction.mode(at: 50, y: 40, width: 100, capabilities: [], tool: .select, waveformTop: top), .volume)
        // Unknown pointer height never lands in the strip.
        XCTAssertEqual(TimelineClipInteraction.mode(at: 50, width: 100, capabilities: [.drag], tool: .select, waveformTop: top), .move)
        XCTAssertEqual(TimelineClipInteraction.waveformHeight(for: .audio), 28)
        XCTAssertEqual(TimelineClipInteraction.waveformHeight(for: .video), 14)
        XCTAssertEqual(TimelineClipInteraction.waveformHeight(for: .image), 0)
        XCTAssertEqual(TimelineClipInteraction.waveformHeight(for: .captions), 0)
    }

    @MainActor
    func testVolumeDragMapping() {
        let unit = TimelineClipInteraction.volumePointsPerUnit
        // Up raises, down lowers, one unit of travel is 100%.
        XCTAssertEqual(TimelineClipInteraction.volume(from: 1, translation: -unit / 2), 1.5, accuracy: 0.0001)
        XCTAssertEqual(TimelineClipInteraction.volume(from: 1, translation: unit / 2), 0.5, accuracy: 0.0001)
        // Clamped to the inspector's range.
        XCTAssertEqual(TimelineClipInteraction.volume(from: 1, translation: -unit * 5), 2)
        XCTAssertEqual(TimelineClipInteraction.volume(from: 1, translation: unit * 5), 0)
        // Sticks at 100% when close, so a drag can return to unity.
        XCTAssertEqual(TimelineClipInteraction.volume(from: 0.5, translation: -unit * 0.49), 1)
        XCTAssertEqual(TimelineClipInteraction.volume(from: 0.5, translation: -unit * 0.4), 0.9, accuracy: 0.0001)
    }

    @MainActor
    func testMarqueeLaneRange() {
        let ruler: CGFloat = 24, lane: CGFloat = 52
        func lanes(_ minY: CGFloat, _ maxY: CGFloat, count: Int = 4) -> ClosedRange<Int>? {
            TimelineClipInteraction.laneRange(minY: minY, maxY: maxY, rulerHeight: ruler, laneHeight: lane, laneCount: count)
        }
        XCTAssertEqual(lanes(30, 40), 0...0)
        XCTAssertEqual(lanes(30, 90), 0...1)
        // Starting in the ruler still reaches the first lane.
        XCTAssertEqual(lanes(0, 30), 0...0)
        XCTAssertNil(lanes(0, 10))
        XCTAssertNil(lanes(30, 40, count: 0))
        // Below the last lane clamps to it.
        XCTAssertEqual(lanes(100, 5000), 1...3)
        XCTAssertEqual(lanes(4000, 5000), 3...3)
    }
}
