import Foundation
import Testing
@testable import film_workflow

@Suite("Blender 3D editor")
@MainActor
struct BlenderEditorSessionTests {
    private func makeSession() -> BlenderEditorSession {
        let scene = BlenderScene(name: "Studio", first: 10, last: 60, step: 1, fpsNumerator: 25, fpsDenominator: 1,
                                 width: 960, height: 540)
        let asset = ImportedAsset(name: "Shot", kind: .video, originalPath: "")
        return BlenderEditorSession(asset: asset, design: .starter(scene: scene), frame: 1)
    }

    @Test("Camera transform and lens edits create keys only after animation starts")
    func cameraKeys() throws {
        let session = makeSession()
        let camera = try #require(session.camera)
        session.selection = camera.id
        #expect(session.frame == 10)
        session.updatePose(camera.id) { $0.lens = 35 }
        #expect(session.camera?.keyframes.isEmpty == true)
        session.toggleKeyframe()
        session.seek(90)
        #expect(session.frame == 60)
        session.updatePose(camera.id) { pose in
            pose.location.x = 16
            pose.lens = 85
        }
        session.seek(35)
        session.updatePose(camera.id) { $0.rotation.z = 90 }
        let keys = try #require(session.camera?.keyframes)
        #expect(keys.map(\.frame) == [10, 35, 60])
        #expect(keys[1].pose.location.x == 11)
        #expect(keys[1].pose.lens == 60)
        #expect(keys[1].pose.rotation.z == 90)
        #expect(session.isDirty)
        try session.design.validate()
        session.didSave()
        #expect(!session.isDirty)
        session.undo()
        #expect(session.camera?.keyframes.count == 2)
        #expect(session.isDirty)
        session.redo()
        #expect(!session.isDirty)
    }

    @Test("WASD follows the active camera axes even when a different camera is selected")
    func cameraMovement() throws {
        let session = makeSession()
        let active = try #require(session.camera)
        session.updatePose(active.id) { $0 = BlenderPose(rotation: .init(x: 90, z: 90)) }
        let other = BlenderNode(name: "Close-up", kind: .camera)
        session.add(other)
        session.cameraView = true
        session.handleCameraKey(.forward, isRepeat: false)
        session.handleCameraKey(.right, isRepeat: false)
        let moved = try #require(session.camera)
        #expect(session.selection == active.id)
        #expect(session.design.nodes.last == other)
        #expect(moved.keyframes.isEmpty)
        #expect(abs(moved.pose.location.x + 0.2) < 1e-9)
        #expect(abs(moved.pose.location.y - 0.2) < 1e-9)
        session.handleCameraKey(.left, isRepeat: false)
        session.handleCameraKey(.backward, isRepeat: false)
        session.update(active.id) { $0.orthoScale = 20 }
        session.handleCameraKey(.forward, isRepeat: false)
        let pan = try #require(session.camera?.pose.location)
        #expect(abs(pan.x) < 1e-9 && abs(pan.y) < 1e-9)
        #expect(abs(pan.z - 0.4) < 1e-9)
    }

    @Test("K uses the playhead, and holding Q animates continuous yaw in one undo step")
    func cameraKeyframeShortcut() throws {
        let session = makeSession()
        let camera = try #require(session.camera)
        session.updatePose(camera.id) { $0.rotation.z = 359 }
        session.cameraView = true
        session.handleCameraKey(.keyframe, isRepeat: false)
        session.handleCameraKey(.keyframe, isRepeat: true)
        session.seek(50)
        session.skim(to: 60)
        session.handleCameraKey(.turnLeft, isRepeat: false)
        session.handleCameraKey(.turnLeft, isRepeat: true)
        let animated = try #require(session.camera)
        #expect(session.previewFrame == 50)
        #expect(animated.keyframes.map(\.frame) == [10, 50])
        #expect(animated.pose(at: 30).rotation.z == 361)
        session.undo()
        #expect(session.camera?.keyframes.map(\.frame) == [10])
        session.redo()
        #expect(session.camera == animated)
        session.handleCameraKey(.turnRight, isRepeat: false)
        #expect(session.camera?.pose(at: 50).rotation.z == 361)
        session.handleCameraKey(.keyframe, isRepeat: false)
        #expect(session.camera?.keyframes.map(\.frame) == [10])
    }

    @Test("Orbit and saving ignore camera shortcuts without changing selection or history")
    func inactiveCameraShortcuts() {
        let session = makeSession()
        let selection = session.selection
        session.handleCameraKey(.forward, isRepeat: false)
        session.cameraView = true
        session.isSaving = true
        session.handleCameraKey(.keyframe, isRepeat: false)
        #expect(session.selection == selection)
        #expect(!session.isDirty)
        #expect(!session.canUndo)
    }

    @Test("Moving a diamond preserves its pose, rejects collisions, and removes the last key without jumping")
    func moveKey() throws {
        let session = makeSession()
        let cube = try #require(session.selected)
        session.toggleKeyframe()
        session.seek(45)
        session.updatePose(cube.id) { $0.location.x = 7 }
        session.moveKeyframe(cube.id, from: 45, to: 10)
        session.moveKeyframe(cube.id, from: 45, to: 70)
        #expect(session.selected?.keyframes.map(\.frame) == [10, 45])
        session.moveKeyframe(cube.id, from: 45, to: 25)
        #expect(session.frame == 25)
        #expect(session.selected?.pose(at: 25).location.x == 7)
        session.seek(10)
        session.toggleKeyframe()
        session.seek(25)
        session.toggleKeyframe()
        #expect(session.selected?.keyframes.isEmpty == true)
        #expect(session.selected?.pose.location.x == 7)
    }

    @Test("Adding, activating and deleting cameras restores selection and history")
    func cameraHistory() throws {
        let session = makeSession()
        let first = try #require(session.camera)
        let other = BlenderNode(name: "Close-up", kind: .camera)
        session.add(other)
        #expect(session.selection == other.id)
        session.makeActiveCamera(other.id)
        #expect(session.camera?.id == other.id)
        session.remove(other.id)
        #expect(session.camera?.id == first.id)
        session.undo()
        #expect(session.selection == other.id)
        #expect(session.camera?.id == other.id)
        session.isSaving = true
        session.toggleKeyframe()
        session.redo()
        #expect(session.camera?.id == other.id)
        #expect(session.camera?.keyframes.isEmpty == true)
    }
}
