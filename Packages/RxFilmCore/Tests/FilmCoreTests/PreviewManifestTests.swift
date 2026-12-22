import FilmCoreProtocol
import FilmMotionRuntime
import Foundation
import Testing
import VideoEditorCore

@MainActor
struct PreviewManifestTests {
    @Test func changedSourcesReplaceOnlyMatchingVersions() throws {
        let id = UUID()
        let file = PreviewSource(kind: "image")
        var cue = PreviewSource(kind: "caption")
        let cached = SequencePreviewSnapshot(sequenceID: id, sequenceRevision: 3, previewRevision: 8, language: "",
            timeline: .object([:]), sources: ["file": file, "removed": file, "cue": cue],
            sourceVersions: ["file": "1", "removed": "1", "cue": "1"])
        cue.cues = [.init(start: 0, end: 1, text: "Updated", translations: [:])]
        let delta = SequencePreviewSnapshot(sequenceID: id, sequenceRevision: 4, previewRevision: 9, language: "",
            timeline: .object([:]), sources: ["cue": cue], sourceVersions: ["file": "1", "cue": "2"])
        let complete = try delta.resolvingSources(from: cached)
        #expect(complete.sources == ["file": file, "cue": cue])
        #expect(complete.sourceVersions == delta.sourceVersions)
        #expect(throws: RPCError.incompatible) { try delta.resolvingSources(from: nil) }
        let wrong = SequencePreviewSnapshot(sequenceID: id, sequenceRevision: 4, previewRevision: 9, language: "",
            timeline: .object([:]), sources: [:], sourceVersions: ["cue": "2"])
        #expect(throws: RPCError.incompatible) { try wrong.resolvingSources(from: cached) }
    }

    @Test func roundTripIncludesAllPreparedInputs() throws {
        let video = URL(fileURLWithPath: "/media/test clip.mov")
        let reversed = URL(fileURLWithPath: "/cache/reversed.m4a")
        let project = MotionNestedProject(publicDirectory: URL(fileURLWithPath: "/remotion/public", isDirectory: true),
                                          files: ["src/Root.tsx": "export const RemotionRoot = () => null"])
        let cues = [TextCue(start: 0.25, end: 1.75, text: "Hello", translations: ["": "Hello", "zh": "你好"])]
        let missing = ClipSource(id: "image:2", kind: .image, displayName: "missing")
        let caption = ClipSource(id: "caption:1", kind: .captions, displayName: "captions")
        var bilingual = Clip(source: caption, start: 2, duration: 2)
        bilingual.captions = CaptionOptions(languages: ["", "zh"])
        let timeline = Timeline(width: 640, height: 360, fps: 24, tracks: [
            Track(kind: .video, name: "video", clips: [
                Clip(source: ClipSource(id: "video:1", kind: .video, displayName: "test"), start: 0, duration: 2),
                Clip(source: missing, start: 2, duration: 1)
            ]),
            Track(kind: .caption, name: "captions", clips: [Clip(source: caption, start: 0, duration: 2), bilingual]),
            Track(kind: .overlay, name: "overlay", clips: [
                Clip(source: ClipSource(id: "remotion:1", kind: .remotion, displayName: "intro"), start: 0, duration: 1)
            ])
        ])
        var media = MotionSequenceSources(media: [
            "video:1": .file(video, naturalDuration: 2, naturalSize: nil), "caption:1": .captions(cues)
        ], failures: [missing.id: .missing(missing)], naturalSizes: [video: CGSize(width: 720, height: 1280)],
           durations: [video: 2.125], reversedAudio: [video: reversed], nested: ["remotion:1": project])
        media.imageSequenceFrameDurations[video] = 1.0 / 24
        let snapshot = SequencePreviewSnapshot(sequenceID: timeline.id, sequenceRevision: 2, previewRevision: 4,
                                               language: "zh", timeline: try .encode(timeline), sources: media.manifest(for: timeline))
        let decoded = try JSONValue.encode(snapshot).decode(SequencePreviewSnapshot.self)
        let reconstructed = MotionSequenceSources(manifest: decoded.sources, timeline: try decoded.decodedTimeline())
        #expect(decoded == snapshot)
        #expect(reconstructed.manifest(for: timeline) == snapshot.sources)
        #expect(reconstructed.naturalSizes == media.naturalSizes)
        #expect(reconstructed.durations == media.durations)
        #expect(reconstructed.imageSequenceFrameDurations == media.imageSequenceFrameDurations)
        #expect(reconstructed.nested == media.nested)
        #expect(reconstructed.failures == media.failures)
        #expect(reconstructed.reversedAudio == media.reversedAudio)
        let localized = FilmMotionCompiler.localized(timeline, language: decoded.language)
        #expect(localized.tracks[1].clips[0].captions.languages == ["zh"])
        #expect(localized.tracks[1].clips[1].captions.languages == ["", "zh"])
    }
}
