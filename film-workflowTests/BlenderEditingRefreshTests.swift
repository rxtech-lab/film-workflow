import Foundation
import SwiftData
import Testing
import VideoEditorCore
@testable import film_workflow

@MainActor
struct BlenderEditingRefreshTests {
    @Test("Agent publications refresh a clean clip and never replace unsaved camera edits")
    func sourceRevisions() async throws {
        let root = ProcessInfo.processInfo.environment["RXFILM_BLENDER_TEST_ROOT"].map { URL(filePath: $0) }
            ?? FileManager.default.temporaryDirectory
        let url = root.appending(path: "\(UUID()).rxfilmstudio")
        defer { try? FileManager.default.removeItem(at: url) }
        let document = try ProjectDocument.create(at: url)
        let asset = ImportedAsset(name: "Shot", kind: .video, originalPath: "")
        let scene = BlenderScene(name: "Scene", first: 1, last: 60, step: 1, fpsNumerator: 30,
                                 fpsDenominator: 1, width: 640, height: 360)
        var design = BlenderDesign.starter(scene: scene)
        let camera = try #require(design.nodes.firstIndex { $0.kind == .camera })
        let cameraID = design.nodes[camera].id
        func publish(_ lens: Double) throws {
            design.nodes[camera].pose.lens = lens
            let output = url.appending(path: "Draft.blend")
            try Data("lens \(lens)".utf8).write(to: output)
            try BlenderAuthoring.publish(output, design: design, to: asset, context: document.container.mainContext)
        }
        try publish(35)
        let state = EditorWindowState()
        let editing = state.blenderEditing
        let clip = Clip(source: asset.clipSource, start: 0, duration: 2)
        editing.open(asset, in: state, clip: clip)
        for _ in 0..<100 where editing.busy != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let initial = try #require(editing.session)
        initial.seek(24)
        initial.selection = cameraID
        initial.cameraView = true
        let revision = try #require(editing.cleanRevision)
        try publish(55)
        #expect(editing.cleanRevision != revision)
        await editing.refreshIfNeeded()
        let updated = try #require(editing.session)
        #expect(updated.design == design)
        #expect(updated.frame == 24)
        #expect(updated.selection == cameraID)
        #expect(updated.cameraView)
        #expect(editing.clipID == clip.id)
        #expect(!updated.isDirty)
        await editing.refreshIfNeeded()
        #expect(editing.session === updated)

        let baseline = try await BlenderAuthoring.load(asset)
        updated.updatePose(cameraID) { $0.lens = 65 }
        try publish(75)
        #expect(editing.cleanRevision == nil)
        await editing.refreshIfNeeded()
        #expect(editing.session === updated)
        #expect(updated.camera?.pose.lens == 65)
        await #expect(throws: BlenderFailure.self) {
            try await BlenderAuthoring.save(updated.design, to: asset, replacing: baseline)
        }
        updated.undo()
        #expect(editing.cleanRevision != nil)
        await editing.refreshIfNeeded()
        #expect(editing.session?.camera?.pose.lens == 75)
        editing.reset()
        await document.close()
    }
}
