import SwiftData
import SwiftUI

struct RealityFilmSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Binding private var isRendering: Bool
    @State private var scene: RealityFilm
    @State private var name: String
    @State private var preview: CGImage?
    @State private var fraction = 0.0
    @State private var progress = 0.0
    @State private var rendering: Task<Void, Never>?
    @State private var error: String?
    let groupID: UUID?
    let created: (ImportedAsset) -> Void

    init(sequence: SequenceProject? = nil, source: ImportedAsset? = nil, groupID: UUID? = nil,
         isRendering: Binding<Bool> = .constant(false), created: @escaping (ImportedAsset) -> Void = { _ in }) {
        _isRendering = isRendering
        self.created = created
        self.groupID = source?.groupID ?? groupID
        _name = State(initialValue: source.map { $0.name + " 2" } ?? "Untitled 3D Film")
        var scene = source?.realityFilm ?? RealityFilm(width: sequence?.width ?? 1920,
            height: sequence?.height ?? 1080, fps: min(120, max(1, sequence?.fps ?? 30)))
        let scale = min(1, 3840 / Double(max(1, scene.width, scene.height)))
        scene.width = max(64, Int(Double(scene.width) * scale / 2) * 2)
        scene.height = max(64, Int(Double(scene.height) * scale / 2) * 2)
        _scene = State(initialValue: scene)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Color.black.frame(height: 176)
                        .overlay {
                            if let preview {
                                Image(preview, scale: 1, label: Text("RealityKit preview")).resizable().scaledToFit()
                            } else { ProgressView().tint(.white) }
                        }
                        .clipShape(.rect(cornerRadius: 12))
                    Slider(value: $fraction).accessibilityLabel("Preview time")
                }
                Section("RealityKit") {
                    TextField("Name", text: $name)
                    Picker("Subject", selection: $scene.subject) {
                        ForEach(RealityFilm.Subject.allCases, id: \.self) { Text($0.rawValue.capitalized) }
                    }
                    Picker("Finish", selection: $scene.finish) {
                        ForEach(RealityFilm.Finish.allCases, id: \.self) { Text($0.rawValue.capitalized) }
                    }
                }
                Section("Camera and animation") {
                    LabeledContent("Elevation") { Slider(value: $scene.elevation, in: 0...70) }
                    LabeledContent("Distance") { Slider(value: $scene.distance, in: 3...10) }
                    Stepper("Turns · \(scene.turns.formatted())", value: $scene.turns, in: -3...3, step: 0.25)
                    Stepper("Duration · \(scene.seconds) s", value: $scene.seconds, in: 1...30)
                    LabeledContent("Output", value: "\(scene.width) × \(scene.height) · \(scene.fps) fps")
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .disabled(rendering != nil)
            .overlay {
                if rendering != nil {
                    ProgressView(value: progress) { Text("Rendering \(progress.formatted(.percent))") }
                        .padding(24).frame(maxWidth: 300).background(.regularMaterial, in: .rect(cornerRadius: 18))
                }
            }
            .navigationTitle("3D Film")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { if let rendering { rendering.cancel() } else { dismiss() } }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Render", role: .confirm, action: render)
                        .disabled(rendering != nil || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("reality.render")
                }
            }
            .alert("RealityKit", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK") {}
            } message: { Text(error ?? "") }
        }
        #if os(macOS)
        .frame(width: 480, height: 680)
        #endif
        .interactiveDismissDisabled(rendering != nil)
        .task(id: PreviewKey(scene: scene, time: fraction)) {
            do {
                try await Task.sleep(for: .milliseconds(100))
                var small = scene
                let scale = min(1, 640 / Double(max(scene.width, scene.height)))
                small.width = max(64, Int(Double(scene.width) * scale / 2) * 2)
                small.height = max(64, Int(Double(scene.height) * scale / 2) * 2)
                let image = try await RealityFilmRenderer(small).preview(at: fraction)
                try Task.checkCancellation()
                preview = image
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
        .sensoryFeedback(.selection, trigger: scene.subject)
        .onDisappear { rendering?.cancel() }
    }

    private struct PreviewKey: Equatable {
        var scene: RealityFilm
        var time: Double
    }

    private func render() {
        progress = 0
        isRendering = true
        rendering = Task {
            defer { rendering = nil; isRendering = false }
            do {
                let asset = try await scene.publish(name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                                                    groupID: groupID, context: context) { progress = $0 }
                #if os(iOS)
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                #endif
                dismiss()
                created(asset)
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
}
