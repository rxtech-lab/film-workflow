import SwiftUI
import VideoEditorCore

/// Per-window navigation and persistence. The three editor panels share a
/// single draft. Navigating away never commits a half-edited scene.
@MainActor @Observable
final class BlenderEditing {
    struct Creation: Identifiable {
        let id = UUID()
        let groupID: UUID?
    }

    var creation: Creation?
    var session: BlenderEditorSession?
    var busy: String?
    var error: String?
    var confirmExit = false
    var setup = false
    private var baseline: BlenderDraft?
    private(set) var clipID: UUID?
    private var operation: Task<Void, Never>?
    private var afterExit: (() -> Void)?
    private var afterSetup: (() -> Void)?

    func newScene(groupID: UUID?) {
        leave { [weak self] in self?.creation = Creation(groupID: groupID) }
    }

    func open(_ asset: ImportedAsset, in state: EditorWindowState, clip: Clip? = nil) {
        guard busy == nil, session?.asset.id != asset.id else { return }
        if session != nil {
            leave { [weak self, weak state] in
                if let state { self?.open(asset, in: state, clip: clip) }
            }
            return
        }
        state.endSkim()
        state.player.pause()
        state.footagePlayer.pause()
        if state.composition != nil { state.closeComposition() }
        let time = state.playhead
        busy = String(localized: "Opening 3D scene…")
        operation = Task {
            defer { busy = nil; operation = nil }
            do {
                try Task.checkCancellation()
                if asset.isRealityFilm {
                    let draft = try RealityFilmAuthoring.load(asset)
                    let frame = Self.initialFrame(clip: clip, playhead: time, scene: draft.realityKit.scene, rendered: nil)
                    clipID = clip?.id
                    session = BlenderEditorSession(asset: asset, design: draft.realityKit, frame: frame,
                                                   realityRevision: draft.revision)
                    return
                }
                let draft = try await BlenderAuthoring.load(asset)
                try Task.checkCancellation()
                let frame = Self.initialFrame(clip: clip, playhead: time,
                    scene: draft.design.scene, rendered: asset.blenderLink?.movie?.scene)
                baseline = draft
                clipID = clip?.id
                session = BlenderEditorSession(asset: asset, design: draft.design, frame: frame, fingerprint: draft.fingerprint)
            } catch {
                guard !Task.isCancelled else { return }
                if BlenderInstallationService.shared.installation == nil, asset.blenderSourceURL() != nil {
                    retryOpening(asset, in: state, clip: clip)
                    setup = true
                } else {
                    self.error = error.localizedDescription
                }
            }
        }
    }

    private func retryOpening(_ asset: ImportedAsset, in state: EditorWindowState, clip: Clip?) {
        afterSetup = { [weak self, weak state] in
            if let state { self?.open(asset, in: state, clip: clip) }
        }
    }

    // Other editors can publish a new source for the same asset. Leave unsaved
    // changes on their original baseline so the conflict check still applies.
    var cleanRevision: UUID? {
        guard busy == nil, let session, !session.isDirty else { return nil }
        if session.usesRealityKit { return session.asset.realityDraft?.revision ?? session.asset.id }
        return session.asset.blenderLink?.managedSource?.revision
    }

    func refreshIfNeeded() async {
        guard let revision = cleanRevision, let session, !Task.isCancelled else { return }
        do {
            let updated: BlenderEditorSession
            if let current = session.realityRevision {
                guard current != revision else { return }
                let draft = try RealityFilmAuthoring.load(session.asset)
                updated = BlenderEditorSession(asset: session.asset, design: draft.realityKit, frame: session.frame,
                                               realityRevision: draft.revision)
            } else {
                guard let baseline, BlenderFingerprint(session.asset.blenderSourceURL()) != baseline.fingerprint else { return }
                let draft = try await BlenderAuthoring.load(session.asset)
                guard !Task.isCancelled, self.session === session, cleanRevision == revision else { return }
                updated = BlenderEditorSession(asset: session.asset, design: draft.design, frame: session.frame,
                                               fingerprint: draft.fingerprint)
                self.baseline = draft
            }
            session.pause()
            if updated.design.nodes.contains(where: { $0.id == session.selection }) {
                updated.selection = session.selection
            }
            updated.cameraView = session.cameraView && updated.camera != nil
            self.session = updated
        } catch {
            if !Task.isCancelled, self.session === session { self.error = error.localizedDescription }
        }
    }

    static func initialFrame(clip: Clip?, playhead: Double, scene: BlenderScene, rendered: BlenderScene?) -> Int {
        guard let clip else { return scene.first }
        let source = rendered ?? scene
        guard source.frameCount > 0 else { return scene.first }
        let time = clip.range.contains(playhead) ? playhead : clip.start
        let sample = clip.sourceTime(at: time) * source.fps / Double(source.step)
        guard sample.isFinite else { return scene.first }
        // Reversed clips start at the exclusive end of their source range.
        let index = clip.isReversed ? ceil(sample - 1e-9) - 1 : floor(sample + 1e-9)
        let frame = source.first + Int(max(0, min(Double(source.frameCount - 1), index))) * source.step
        return min(scene.last, max(scene.first, frame))
    }

    func back(to state: EditorWindowState) {
        let clipID = clipID
        leave { [weak state] in
            if let clipID { state?.selectedClipID = clipID }
            state?.showSequenceViewer()
        }
    }

    func leave(then action: @escaping () -> Void) {
        guard busy == nil else { return }
        session?.pause()
        afterExit = action
        if session?.isDirty == true { confirmExit = true }
        else { finishExit() }
    }

    func finishExit() {
        let action = afterExit
        reset()
        action?()
    }

    func reset() {
        operation?.cancel()
        session?.pause()
        session = nil
        clipID = nil
        baseline = nil
        afterExit = nil
        afterSetup = nil
    }

    func resumeAfterSetup() {
        let action = afterSetup
        afterSetup = nil
        action?()
    }

    func save(then action: @escaping () -> Void = {}) {
        guard let session, busy == nil else { return }
        session.pause()
        guard session.isDirty else { action(); return }
        guard session.usesRealityKit || BlenderInstallationService.shared.installation != nil else {
            afterSetup = { [weak self] in self?.save(then: action) }
            setup = true
            return
        }
        busy = String(localized: "Saving 3D scene…")
        session.isSaving = true
        operation = Task {
            defer { session.isSaving = false; busy = nil; operation = nil }
            do {
                if let revision = session.realityRevision {
                    let saved = try await RealityFilmAuthoring.save(session.design, to: session.asset, replacing: revision)
                    session.didSave(realityRevision: saved)
                } else if let baseline {
                    try await BlenderAuthoring.save(session.design, to: session.asset, replacing: baseline)
                    guard let fingerprint = BlenderFingerprint(session.asset.blenderSourceURL()) else {
                        throw BlenderFailure("The saved 3D scene is unavailable.")
                    }
                    self.baseline = BlenderDraft(design: session.design, fingerprint: fingerprint)
                    session.didSave(fingerprint: fingerprint)
                } else {
                    throw BlenderFailure("Reopen the 3D scene before saving.")
                }
                busy = nil
                operation = nil
                action()
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}

struct BlenderEditingHost: ViewModifier {
    let state: EditorWindowState
    @Bindable var editing: BlenderEditing
    let sequence: SequenceProject?
    let assets: [ImportedAsset]
    @Environment(\.dismiss) private var dismiss
    @State private var resume = false

    func body(content: Content) -> some View {
        content
            .environment(editing)
            .disabled(editing.busy != nil)
            .overlay {
                if let busy = editing.busy {
                    ProgressView(busy)
                        .padding(24)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
            }
            .sheet(item: $editing.creation) { request in
                BlenderCreationSheet(sequence: sequence, groupID: request.groupID) { asset in
                    state.select(asset.libraryItemID)
                    editing.open(asset, in: state)
                }
            }
            .sheet(isPresented: $editing.setup, onDismiss: {
                if resume { editing.resumeAfterSetup() }
                resume = false
            }) {
                BlenderSetupView { resume = true }
            }
            .alert("Couldn’t edit 3D scene", isPresented: Binding(
                get: { editing.error != nil }, set: { if !$0 { editing.error = nil } }
            )) { Button("OK") {} } message: {
                Text(String((editing.error ?? "").prefix(1000)))
            }
            .confirmationDialog("Save changes to the 3D scene?", isPresented: $editing.confirmExit,
                                titleVisibility: .visible) {
                Button("Save") { editing.save { editing.finishExit() } }
                Button("Discard Changes", role: .destructive) { editing.finishExit() }
                Button("Cancel", role: .cancel) {}
            }
            .dismissalConfirmationDialog("Save changes to the 3D scene?",
                                         shouldPresent: editing.session?.isDirty == true) {
                Button("Save") { editing.save { dismiss() } }
                Button("Discard Changes", role: .destructive) { editing.reset(); dismiss() }
                Button("Cancel", role: .cancel) {}
            }
            .onChange(of: assets.map(\.id)) { _, ids in
                if let session = editing.session, !ids.contains(session.asset.id) { editing.reset() }
            }
            .task(id: editing.cleanRevision) { await editing.refreshIfNeeded() }
            .onDisappear { editing.reset() }
    }
}
