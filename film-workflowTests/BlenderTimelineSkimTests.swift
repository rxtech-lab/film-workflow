import Foundation
import Testing
@testable import film_workflow

@Suite("3D timeline skimming")
@MainActor
struct BlenderTimelineSkimTests {
    private func makeSession() -> BlenderEditorSession {
        let scene = BlenderScene(name: "Studio", first: 10, last: 60, step: 1, fpsNumerator: 25, fpsDenominator: 1,
                                 width: 960, height: 540)
        let asset = ImportedAsset(name: "Shot", kind: .video, originalPath: "")
        return BlenderEditorSession(asset: asset, design: .starter(scene: scene), frame: 20)
    }

    @Test("Hover previews animated poses and restores the playhead without changing the draft")
    func previewPose() throws {
        let session = makeSession()
        let cube = try #require(session.selected)
        session.toggleKeyframe()
        session.seek(60)
        session.updatePose(cube.id) { $0.location.x = 8 }
        session.didSave()
        session.skim(to: -10)
        #expect(session.previewFrame == 10)
        session.skim(to: 40)
        #expect(session.selected?.pose(at: session.previewFrame).location.x == 4)
        #expect(session.frame == 60)
        session.endSkim()
        #expect(session.previewFrame == 60)
        #expect(!session.isDirty)
    }

    @Test("Seek and edits clear the transient frame, and undo returns to the committed frame")
    func committedFrame() {
        let session = makeSession()
        session.skim(to: 70)
        #expect(session.previewFrame == 60)
        session.seek(25)
        session.endSkim()
        #expect(session.previewFrame == 25)
        session.skim(to: 45)
        session.toggleKeyframe()
        #expect(session.selected?.keyframes.map(\.frame) == [25])
        #expect(session.previewFrame == 25)
        session.undo()
        #expect(session.frame == 25)
        #expect(!session.isDirty)
    }

    @Test("Playback starts at the preview and ignores hover, as does saving")
    func playbackAndSave() {
        let session = makeSession()
        session.skim(to: 32)
        session.togglePlayback()
        session.skim(to: 50)
        #expect(session.isPlaying)
        #expect(session.skimFrame == nil)
        #expect(session.previewFrame == 32)
        session.pause()
        session.isSaving = true
        session.skim(to: 55)
        #expect(session.previewFrame == 32)
        #expect(!session.canUndo)
    }
}
