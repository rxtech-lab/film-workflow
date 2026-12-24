import Foundation
import Observation
import simd

nonisolated enum BlenderCameraKey: String {
    case forward = "w", backward = "s", left = "a", right = "d"
    case turnLeft = "q", turnRight = "e", zoomIn = "=", zoomOut = "-", keyframe = "k"
}

extension BlenderPose {
    nonisolated mutating func translateCamera(by local: SIMD3<Double>) {
        let delta = orientation.act(local)
        location.x += delta.x
        location.y += delta.y
        location.z += delta.z
    }

    /// Positive amounts zoom in. Equal and opposite inputs restore the framing.
    nonisolated mutating func zoomCamera(by amount: Double) {
        if let span = orthoScale {
            let range = Self.orthoScaleRange
            orthoScale = min(range.upperBound, max(range.lowerBound, span * exp(-amount)))
        } else {
            lens = min(100_000, max(1, lens * exp(amount)))
        }
    }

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
    private(set) var realityRevision: UUID?
    var usesRealityKit: Bool { realityRevision != nil }
    /// The viewer asks for the movie on every frame. Decode the scene only after it changes.
    @ObservationIgnored private var realityMovie: (metadata: Data?, path: String?, revision: UUID, url: URL?)?
    var isDirty: Bool { design != baseline }
    var isSaving = false
    var selection: UUID?
    var frame: Int
    /// Only the viewport follows the pointer. Edits and undo always use the playhead.
    private(set) var skimFrame: Int?
    var previewFrame: Int { skimFrame ?? frame }
    var cameraView = false {
        didSet { if !cameraView { pickingFocus = false } }
    }
    var pickingFocus = false {
        didSet { if pickingFocus { pause() } }
    }

    private struct Snapshot {
        var design: BlenderDesign
        var selection: UUID?
        var frame: Int
    }

    private var past: [Snapshot] = []
    private var future: [Snapshot] = []
    @ObservationIgnored private var lastCameraGesture: UUID?
    private var playback: Task<Void, Never>?
    var isPlaying: Bool { playback != nil }
    var canUndo: Bool { !past.isEmpty }
    var canRedo: Bool { !future.isEmpty }
    var selected: BlenderNode? { design.nodes.first { $0.id == selection } }
    var camera: BlenderNode? { design.nodes.first { $0.kind == .camera } }
    var range: ClosedRange<Int> { design.scene.first...design.scene.last }

    init(asset: ImportedAsset, design: BlenderDesign, frame: Int, fingerprint: BlenderFingerprint? = nil,
         realityRevision: UUID? = nil) {
        self.asset = asset
        self.design = design
        self.baseline = design
        self.sourceFingerprint = fingerprint
        self.realityRevision = realityRevision
        self.frame = min(design.scene.last, max(design.scene.first, frame))
        self.selection = design.nodes.first?.id
        cameraView = camera != nil && currentRender != nil
    }

    func realityMovie(for revision: UUID) -> URL? {
        let metadata = asset.captureMetadata, path = asset.relativePath
        if let cached = realityMovie, cached.metadata == metadata, cached.path == path, cached.revision == revision {
            return cached.url
        }
        var url: URL?
        if path != nil {
            if let draft = asset.realityDraft {
                if draft.revision == revision, draft.rendered { url = asset.realityMovie(for: draft)?.url }
            } else if asset.id == revision, asset.realityFilm != nil {
                url = asset.resolveURL()
            }
        }
        realityMovie = (metadata, path, revision, url)
        return url
    }

    func didSave(fingerprint: BlenderFingerprint? = nil, realityRevision: UUID? = nil) {
        lastCameraGesture = nil
        sourceFingerprint = fingerprint
        self.realityRevision = realityRevision
        baseline = design
    }

    func seek(_ destination: Int) {
        lastCameraGesture = nil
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
        lastCameraGesture = nil
        pickingFocus = false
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
            pickingFocus = false
            lastCameraGesture = nil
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

    private func edit(cameraGesture: UUID? = nil, _ change: (inout Snapshot) -> Void) {
        guard !isSaving else { return }
        var updated = snapshot
        change(&updated)
        guard updated.design != design else { return }
        if cameraGesture == nil || cameraGesture != lastCameraGesture { past.append(snapshot) }
        if past.count > 100 { past.removeFirst() }
        future.removeAll()
        snapshot = updated
        lastCameraGesture = cameraGesture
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

    func handleCameraKey(_ key: BlenderCameraKey, isRepeat: Bool) {
        guard cameraView, !isSaving else { return }
        if key == .keyframe {
            if !isRepeat { toggleCameraKeyframe() }
            return
        }

        // Treat repeated key events as one undoable camera movement.
        let gesture = isRepeat ? (lastCameraGesture ?? UUID()) : UUID()
        moveCamera([key], duration: 0.05, gesture: gesture)
    }

    func toggleCameraKeyframe() {
        guard cameraView, let index = design.nodes.firstIndex(where: { $0.kind == .camera }) else { return }
        edit { draft in
            draft.selection = draft.design.nodes[index].id
            draft.design.nodes[index].toggleKeyframe(at: draft.frame)
        }
    }

    /// Consecutive samples of one gesture edit one pose and take one undo step.
    func editCamera(gesture: UUID = UUID(), _ change: (inout BlenderPose) -> Void) {
        guard cameraView, !isSaving, let index = design.nodes.firstIndex(where: { $0.kind == .camera }) else { return }
        edit(cameraGesture: gesture) { draft in
            draft.selection = draft.design.nodes[index].id
            draft.design.nodes[index].updatePose(at: draft.frame) { pose in
                var updated = pose
                change(&updated)
                if updated.isValid { pose = updated }
            }
        }
    }

    func moveCamera(_ keys: Set<BlenderCameraKey>, duration: TimeInterval, gesture: UUID = UUID()) {
        func axis(_ positive: BlenderCameraKey, _ negative: BlenderCameraKey) -> Double {
            (keys.contains(positive) ? 1 : 0) - (keys.contains(negative) ? 1 : 0)
        }
        let right = axis(.right, .left)
        let forward = axis(.forward, .backward)
        let turn = axis(.turnLeft, .turnRight)
        let zoom = axis(.zoomIn, .zoomOut)
        editCamera(gesture: gesture) { pose in
            // Dolly on local -Z, or pan up when depth has no effect in orthographic view.
            let direction: SIMD3<Double> = pose.orthoScale == nil ? [right, 0, -forward] : [right, forward, 0]
            let speed = pose.orthoScale.map { $0 * 0.4 } ?? 4
            pose.translateCamera(by: direction * (speed * duration / max(1, simd_length(direction))))
            // Continuous yaw avoids a jump across 360° during keyframe interpolation.
            pose.rotation.z += turn * 40 * duration
            pose.zoomCamera(by: zoom * 1.2 * duration)
        }
    }

    static let apertureStops: [Double] = [0.7, 1, 1.4, 2, 2.8, 4, 5.6, 8, 11, 16, 22, 32, 45, 64]

    func adjustAperture(by direction: Int) {
        let current = camera?.pose(at: frame).aperture ?? BlenderPose.defaultAperture
        // Imported stops can be rounded to Float32 by Blender.
        let next = direction > 0 ? Self.apertureStops.first { $0 > current + 0.001 }
                                 : Self.apertureStops.last { $0 < current - 0.001 }
        if let next { setAperture(next) }
    }

    func setAperture(_ aperture: Double?) {
        editCamera { pose in
            pose.aperture = aperture
            if aperture == nil { pose.focusDistance = nil }
        }
    }

    func setFocusDistance(_ distance: Double) {
        guard distance.isFinite, distance > 0 else { return }
        editCamera { pose in
            pose.focusDistance = distance
            pose.aperture = pose.aperture ?? BlenderPose.defaultAperture
        }
        pickingFocus = false
    }

    func setShutterSpeed(_ seconds: Double?) {
        guard cameraView, camera != nil else { return }
        if let seconds, !(seconds > 0 && Float(seconds * design.scene.fps).isFinite) { return }
        edit { $0.design.shutterSpeed = seconds }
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
