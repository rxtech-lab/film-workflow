import Foundation
import Observation
import simd

nonisolated enum BlenderCameraKey: String {
    case forward = "w", backward = "s", left = "a", right = "d"
    case turnLeft = "q", turnRight = "e", keyframe = "k"

    func apply(to pose: inout BlenderPose, orthoScale: Double?) {
        switch self {
        case .turnLeft, .turnRight:
            // Keep yaw continuous across 360° for linear keyframe interpolation.
            pose.rotation.z += self == .turnLeft ? 2 : -2
        case .forward, .backward, .left, .right:
            let direction: SIMD3<Double>
            if self == .left || self == .right {
                direction = [1, 0, 0]
            } else {
                // Dolly along local -Z. In an orthographic view depth has no
                // visible effect, so pan along the camera's up axis instead.
                direction = orthoScale == nil ? [0, 0, -1] : [0, 1, 0]
            }
            let distance = orthoScale.map { $0 / 50 } ?? 0.2
            let delta = pose.orientation.act(direction) * (self == .left || self == .backward ? -distance : distance)
            pose.location.x += delta.x
            pose.location.y += delta.y
            pose.location.z += delta.z
        case .keyframe:
            break
        }
    }
}

extension BlenderPose {
    nonisolated var orientation: simd_quatd {
        let r = SIMD3(rotation.x, rotation.y, rotation.z) * (.pi / 180)
        return simd_quatd(angle: r.z, axis: [0, 0, 1])
            * simd_quatd(angle: r.y, axis: [0, 1, 0])
            * simd_quatd(angle: r.x, axis: [1, 0, 0])
    }
}

/// A single draft shared by the viewer, inspector and timeline. Keeping its history
/// separate from the sequence prevents an undo from trimming the parent clip.
@MainActor @Observable
final class BlenderEditorSession {
    let asset: ImportedAsset
    private(set) var design: BlenderDesign
    private var baseline: BlenderDesign
    private(set) var sourceFingerprint: BlenderFingerprint?
    var isDirty: Bool { design != baseline }
    var isSaving = false
    var selection: UUID?
    var frame: Int
    /// Only the viewport follows the pointer. Edits and undo always use the playhead.
    private(set) var skimFrame: Int?
    var previewFrame: Int { skimFrame ?? frame }
    var cameraView = false

    private struct Snapshot {
        var design: BlenderDesign
        var selection: UUID?
        var frame: Int
    }

    private var past: [Snapshot] = []
    private var future: [Snapshot] = []
    private var lastCameraKey: BlenderCameraKey?
    private var playback: Task<Void, Never>?
    var isPlaying: Bool { playback != nil }
    var canUndo: Bool { !past.isEmpty }
    var canRedo: Bool { !future.isEmpty }
    var selected: BlenderNode? { design.nodes.first { $0.id == selection } }
    var camera: BlenderNode? { design.nodes.first { $0.kind == .camera } }
    var range: ClosedRange<Int> { design.scene.first...design.scene.last }

    init(asset: ImportedAsset, design: BlenderDesign, frame: Int, fingerprint: BlenderFingerprint? = nil) {
        self.asset = asset
        self.design = design
        self.baseline = design
        self.sourceFingerprint = fingerprint
        self.frame = min(design.scene.last, max(design.scene.first, frame))
        self.selection = design.nodes.first?.id
        cameraView = camera != nil && currentRender != nil
    }

    func didSave(fingerprint: BlenderFingerprint? = nil) {
        lastCameraKey = nil
        sourceFingerprint = fingerprint
        baseline = design
    }

    func seek(_ destination: Int) {
        lastCameraKey = nil
        pause()
        frame = min(range.upperBound, max(range.lowerBound, destination))
    }

    func skim(to destination: Int) {
        guard !isPlaying, !isSaving else { return }
        let target = min(range.upperBound, max(range.lowerBound, destination))
        if skimFrame != target { skimFrame = target }
    }

    func endSkim() {
        if skimFrame != nil { skimFrame = nil }
    }

    func togglePlayback() {
        lastCameraKey = nil
        if isPlaying { pause(); return }
        if let skimFrame {
            frame = skimFrame
            endSkim()
        }
        if frame == range.upperBound { frame = range.lowerBound }
        let start = frame
        let fps = design.scene.fps
        let clock = ContinuousClock()
        let origin = clock.now
        playback = Task { [weak self] in
            while !Task.isCancelled, let self {
                let elapsed = origin.duration(to: clock.now).components
                let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
                frame = min(range.upperBound, start + Int(seconds * fps))
                if frame == range.upperBound {
                    pause()
                    return
                }
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }

    func pause() {
        endSkim()
        playback?.cancel()
        playback = nil
    }

    private var snapshot: Snapshot {
        get { Snapshot(design: design, selection: selection, frame: frame) }
        set {
            pause()
            lastCameraKey = nil
            design = newValue.design
            selection = newValue.selection
            frame = newValue.frame
            if camera == nil { cameraView = false }
        }
    }

    func undo() {
        guard !isSaving, let previous = past.popLast() else { return }
        future.append(snapshot)
        snapshot = previous
    }

    func redo() {
        guard !isSaving, let next = future.popLast() else { return }
        past.append(snapshot)
        snapshot = next
    }

    private func edit(coalescing: Bool = false, _ change: (inout Snapshot) -> Void) {
        guard !isSaving else { return }
        var updated = snapshot
        change(&updated)
        guard updated.design != design else { return }
        if !coalescing { past.append(snapshot) }
        if past.count > 100 { past.removeFirst() }
        future.removeAll()
        snapshot = updated
    }

    func add(_ node: BlenderNode) {
        edit {
            $0.design.nodes.append(node)
            $0.selection = node.id
        }
    }

    func remove(_ id: UUID) {
        edit {
            $0.design.nodes.removeAll { $0.id == id }
            if $0.selection == id { $0.selection = $0.design.nodes.first?.id }
        }
    }

    func makeActiveCamera(_ id: UUID) {
        guard let index = design.nodes.firstIndex(where: { $0.id == id && $0.kind == .camera }) else { return }
        edit { draft in
            let node = draft.design.nodes.remove(at: index)
            draft.design.nodes.insert(node, at: 0)
        }
    }

    func update(_ id: UUID, _ change: (inout BlenderNode) -> Void) {
        guard let index = design.nodes.firstIndex(where: { $0.id == id }) else { return }
        edit { change(&$0.design.nodes[index]) }
    }

    /// A held key edits one pose and takes one undo step, even across many repeats.
    func handleCameraKey(_ key: BlenderCameraKey, isRepeat: Bool) {
        guard cameraView, !isSaving, let index = design.nodes.firstIndex(where: { $0.kind == .camera }) else { return }
        if key == .keyframe && isRepeat { return }
        edit(coalescing: isRepeat && lastCameraKey == key) { draft in
            let camera = draft.design.nodes[index]
            draft.selection = camera.id
            if key == .keyframe {
                draft.design.nodes[index].toggleKeyframe(at: draft.frame)
            } else {
                draft.design.nodes[index].updatePose(at: draft.frame) { pose in
                    var moved = pose
                    key.apply(to: &moved, orthoScale: camera.orthoScale)
                    if moved.isValid { pose = moved }
                }
            }
        }
        lastCameraKey = key
    }

    func updatePose(_ id: UUID, _ change: (inout BlenderPose) -> Void) {
        update(id) { $0.updatePose(at: frame, change) }
    }

    func toggleKeyframe() {
        guard let selection else { return }
        update(selection) { $0.toggleKeyframe(at: frame) }
    }

    func moveKeyframe(_ id: UUID, from: Int, to: Int) {
        guard range.contains(to), let index = design.nodes.firstIndex(where: { $0.id == id }),
              let keyIndex = design.nodes[index].keyframes.firstIndex(where: { $0.frame == from }),
              !design.nodes[index].keyframes.contains(where: { $0.frame == to }) else { return }
        edit {
            $0.design.nodes[index].keyframes[keyIndex].frame = to
            $0.design.nodes[index].keyframes.sort { $0.frame < $1.frame }
            $0.frame = to
        }
    }
}

private extension BlenderNode {
    /// Before the first key, edits apply to the entire scene. After that, edit
    /// the exact current pose, seeding a new key from the interpolated values.
    mutating func updatePose(at frame: Int, _ change: (inout BlenderPose) -> Void) {
        let previous = pose(at: frame)
        var updated = previous
        change(&updated)
        guard updated != previous else { return }
        if keyframes.isEmpty {
            pose = updated
        } else if let index = keyframes.firstIndex(where: { $0.frame == frame }) {
            keyframes[index].pose = updated
        } else {
            keyframes.append(.init(frame: frame, pose: updated))
            keyframes.sort { $0.frame < $1.frame }
        }
    }

    mutating func toggleKeyframe(at frame: Int) {
        if let index = keyframes.firstIndex(where: { $0.frame == frame }) {
            let key = keyframes.remove(at: index)
            if keyframes.isEmpty { pose = key.pose }
        } else {
            keyframes.append(.init(frame: frame, pose: pose(at: frame)))
            keyframes.sort { $0.frame < $1.frame }
        }
    }
}
