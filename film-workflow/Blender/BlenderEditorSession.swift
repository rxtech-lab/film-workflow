import Foundation
import Observation

/// A single draft shared by the viewer, inspector and timeline. Keeping its history
/// separate from the sequence prevents an undo from trimming the parent clip.
@MainActor @Observable
final class BlenderEditorSession {
    let asset: ImportedAsset
    private(set) var design: BlenderDesign
    private var baseline: BlenderDesign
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
    private var playback: Task<Void, Never>?
    var isPlaying: Bool { playback != nil }
    var canUndo: Bool { !past.isEmpty }
    var canRedo: Bool { !future.isEmpty }
    var selected: BlenderNode? { design.nodes.first { $0.id == selection } }
    var camera: BlenderNode? { design.nodes.first { $0.kind == .camera } }
    var range: ClosedRange<Int> { design.scene.first...design.scene.last }

    init(asset: ImportedAsset, design: BlenderDesign, frame: Int) {
        self.asset = asset
        self.design = design
        self.baseline = design
        self.frame = min(design.scene.last, max(design.scene.first, frame))
        self.selection = design.nodes.first?.id
    }

    func didSave() {
        baseline = design
    }

    func seek(_ destination: Int) {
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

    private func edit(_ change: (inout Snapshot) -> Void) {
        guard !isSaving else { return }
        var updated = snapshot
        change(&updated)
        guard updated.design != design else { return }
        past.append(snapshot)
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

    /// Before the first key, edits apply to the entire scene. After that, edit
    /// the exact current pose, seeding a new key from the interpolated values.
    func updatePose(_ id: UUID, _ change: (inout BlenderPose) -> Void) {
        update(id) { node in
            var pose = node.pose(at: frame)
            let previous = pose
            change(&pose)
            guard pose != previous else { return }
            if node.keyframes.isEmpty {
                node.pose = pose
            } else if let index = node.keyframes.firstIndex(where: { $0.frame == frame }) {
                node.keyframes[index].pose = pose
            } else {
                node.keyframes.append(.init(frame: frame, pose: pose))
                node.keyframes.sort { $0.frame < $1.frame }
            }
        }
    }

    func toggleKeyframe() {
        guard let selection else { return }
        update(selection) { node in
            if let index = node.keyframes.firstIndex(where: { $0.frame == frame }) {
                let key = node.keyframes.remove(at: index)
                if node.keyframes.isEmpty { node.pose = key.pose }
            } else {
                let key = BlenderKeyframe(frame: frame, pose: node.pose(at: frame))
                node.keyframes.append(key)
                node.keyframes.sort { $0.frame < $1.frame }
            }
        }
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
