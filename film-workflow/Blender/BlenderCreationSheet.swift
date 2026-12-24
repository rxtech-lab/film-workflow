import SwiftData
import SwiftUI

struct BlenderCreationSheet: View {
    enum Engine { case blender, realityKit }
    @State private var engine: Engine

    private enum Template: String, CaseIterable {
        case turntable, cube, empty

        var title: LocalizedStringKey {
            switch self {
            case .turntable: "Turntable"
            case .cube: "Default Cube"
            case .empty: "Camera and Light"
            }
        }

        func design(for scene: BlenderScene) -> BlenderDesign {
            var design = BlenderDesign.starter(scene: scene)
            switch self {
            case .turntable:
                if scene.last > scene.first {
                    design.nodes[0].keyframes = [
                        .init(frame: scene.first, pose: .init()),
                        .init(frame: scene.last, pose: .init(rotation: .init(z: 360)))
                    ]
                }
                design.nodes.append(BlenderNode(name: "Floor", kind: .plane,
                    pose: .init(location: .init(z: -1.01), scale: .init(x: 12, y: 12, z: 1)), color: "#34394B"))
            case .cube: break
            case .empty: design.nodes.removeAll { $0.kind == .cube }
            }
            return design
        }
    }

    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @State private var name = String(localized: "Untitled 3D Film")
    @State private var template: Template = .turntable
    @State private var scene: BlenderScene
    @State private var realityScene: RealityFilm
    @State private var creating: Task<Void, Never>?
    @State private var error: String?
    @State private var setup = false
    @State private var service = BlenderInstallationService.shared
    @State private var checking = true
    let groupID: UUID?
    let created: (ImportedAsset) -> Void

    init(sequence: SequenceProject?, groupID: UUID?, engine: Engine = .blender, created: @escaping (ImportedAsset) -> Void) {
        _engine = State(initialValue: engine)
        self.groupID = groupID
        self.created = created
        let fps = max(1, min(240, sequence?.fps ?? 30))
        let width = sequence?.width ?? 1920
        let height = sequence?.height ?? 1080
        _scene = State(initialValue: BlenderScene(name: "Scene", first: 1, last: fps * 5, step: 1,
            fpsNumerator: fps, fpsDenominator: 1, width: width, height: height))
        let scale = min(1, 4096 / Double(max(1, width, height)))
        _realityScene = State(initialValue: RealityFilm(
            width: max(64, Int(Double(width) * scale / 2) * 2),
            height: max(64, Int(Double(height) * scale / 2) * 2),
            fps: min(120, fps)))
    }

    var body: some View {
        NavigationStack {
            HStack(spacing: 0) {
                Form {
                    Section {
                        TextField("Name", text: $name).multilineTextAlignment(.trailing)
                        Picker("Engine", selection: $engine) {
                            Text("Blender").tag(Engine.blender)
                            Text("RealityKit").tag(Engine.realityKit)
                        }
                        .pickerStyle(.radioGroup).horizontalRadioGroupLayout()
                    } footer: {
                        Text("The scene opens in the 3D editor. Render it when you’re ready to add it to a sequence.")
                    }
                    output
                }
                Divider()
                Form {
                    Section {
                        ScenePreview(engine: engine, template: template, scene: scene, reality: realityScene, valid: valid)
                            .id(engine)
                    }
                    switch engine {
                    case .blender: blenderSettings
                    case .realityKit: realitySettings
                    }
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .disabled(creating != nil)
            .overlay {
                if creating != nil {
                    ProgressView("Creating 3D film…").padding(24)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
            }
            .navigationTitle("New 3D Film")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        if let creating { creating.cancel() } else { dismiss() }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create", action: create)
                        .disabled(!valid || creating != nil || title.isEmpty
                                  || (engine == .blender && (checking || service.installation == nil)))
                        .accessibilityIdentifier(engine == .blender ? "blender.create" : "reality.create")
                }
            }
        }
        .frame(width: 760, height: 530)
        .interactiveDismissDisabled(creating != nil)
        .task { await service.refresh().value; checking = false }
        .sheet(isPresented: $setup) { BlenderSetupView {} }
        .alert("Couldn’t create 3D film", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) { Button("OK") {} } message: { Text(error ?? "") }
        .onDisappear { creating?.cancel() }
    }

    private var title: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var valid: Bool {
        switch engine {
        case .blender: (1...240).contains(scene.fpsNumerator) && (try? scene.validate()) != nil
        case .realityKit: realityScene.valid
        }
    }

    private var output: some View {
        Section("Output") {
            let blender = engine == .blender
            number("Width", blender ? $scene.width : $realityScene.width)
            number("Height", blender ? $scene.height : $realityScene.height)
            number("Frames per second", blender ? $scene.fpsNumerator : $realityScene.fps)
            if blender {
                number("Duration in frames", $scene.last)
            } else {
                LabeledContent("Duration") {
                    Text("\(realityScene.seconds) s").monospacedDigit()
                    Stepper("Duration", value: $realityScene.seconds, in: 1...30).labelsHidden()
                }
            }
            if !valid {
                Text(blender ? "Use 4–16,384 px, 1–240 fps and 1–1,048,574 frames."
                             : "Use even dimensions from 64 to 4,096 px and 1–120 fps.")
                    .foregroundStyle(.orange)
            } else if blender {
                LabeledContent("Duration", value: "\(scene.duration.formatted(.number.precision(.fractionLength(0...2)))) s")
            } else {
                LabeledContent("Frames", value: "\(realityScene.seconds * realityScene.fps)")
            }
        }
    }

    private var blenderSettings: some View {
        Section {
            Picker("Template", selection: $template) {
                ForEach(Template.allCases, id: \.self) { value in Text(value.title).tag(value) }
            }
            if !checking, service.installation == nil {
                Button("Set Up Blender…") { setup = true }
            }
        } footer: {
            Text("The .blend file is saved inside this film.")
        }
    }

    private var realitySettings: some View {
        Section {
            Picker("Subject", selection: $realityScene.subject) {
                ForEach(RealityFilm.Subject.allCases, id: \.self) { Text($0.rawValue.capitalized) }
            }
            Picker("Finish", selection: $realityScene.finish) {
                ForEach(RealityFilm.Finish.allCases, id: \.self) { Text($0.rawValue.capitalized) }
            }
            LabeledContent("Elevation") {
                Slider(value: $realityScene.elevation, in: 0...70, step: 1)
                Text("\(Int(realityScene.elevation))°").monospacedDigit().frame(width: 36, alignment: .trailing)
            }
            LabeledContent("Distance") {
                Slider(value: $realityScene.distance, in: 3...10, step: 0.1)
                Text(realityScene.distance, format: .number.precision(.fractionLength(1)))
                    .monospacedDigit().frame(width: 36, alignment: .trailing)
            }
            LabeledContent("Turns") {
                Text(realityScene.turns.formatted()).monospacedDigit()
                Stepper("Turns", value: $realityScene.turns, in: -3...3, step: 0.25).labelsHidden()
            }
        }
    }

    private func number(_ label: LocalizedStringKey, _ value: Binding<Int>) -> some View {
        TextField(label, value: value, format: .number.grouping(.never))
            .multilineTextAlignment(.trailing).monospacedDigit()
    }

    private func create() {
        creating = Task {
            defer { creating = nil }
            do {
                let asset: ImportedAsset
                switch engine {
                case .blender:
                    asset = try await BlenderAuthoring.create(name: title, design: template.design(for: scene),
                                                              groupID: groupID, context: context)
                case .realityKit:
                    asset = try await RealityFilmAuthoring.create(name: title, scene: realityScene,
                                                                  groupID: groupID, context: context)
                }
                dismiss()
                created(asset)
            } catch {
                if !Task.isCancelled { self.error = String(error.localizedDescription.prefix(1000)) }
            }
        }
    }

    private struct ScenePreview: View {
        let engine: Engine
        let template: Template
        let scene: BlenderScene
        let reality: RealityFilm
        let valid: Bool
        @State private var fraction = 0.0
        @State private var image: CGImage?
        @State private var failed = false

        private enum Request: Equatable {
            case blender(Template, BlenderScene, Double)
            case realityKit(RealityFilm, Double)
        }

        private var request: Request {
            engine == .blender ? .blender(template, scene, fraction) : .realityKit(reality, fraction)
        }

        private var previewFrame: Int {
            guard valid else { return 0 }
            let count = engine == .blender ? scene.frameCount : reality.seconds * reality.fps
            return min(count, 1 + Int(Double(count) * fraction))
        }

        var body: some View {
            VStack(spacing: 10) {
                Color.black.frame(height: 176)
                    .overlay {
                        if !valid {
                            Text("Check the output settings")
                        } else if engine == .blender && template == .empty {
                            Label("Empty scene", systemImage: "cube")
                        } else if let image {
                            Image(image, scale: 1, label: Text(engine == .blender ? "Blender preview" : "RealityKit preview"))
                                .resizable().scaledToFit()
                        } else if failed {
                            Text("Preview unavailable")
                        } else {
                            ProgressView().tint(.white)
                        }
                    }
                    .foregroundStyle(.white)
                    .clipShape(.rect(cornerRadius: 8))
                HStack {
                    Text("Frame \(previewFrame)").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                        .frame(width: 108, alignment: .leading)
                    Slider(value: $fraction).accessibilityLabel("Preview time")
                        .disabled(!valid || (engine == .blender && (template != .turntable || scene.frameCount < 2)))
                }
            }
            .task(id: request) {
                guard valid, engine != .blender || template != .empty else { return }
                do {
                    try await Task.sleep(for: .milliseconds(80))
                    let frame: CGImage?
                    switch request {
                    case .blender(let template, let scene, let fraction):
                        let renderer = BlenderDraftRenderer(design: template.design(for: scene))
                        frame = await renderer.image(at: fraction * scene.duration, maximumSize: CGSize(width: 640, height: 640))
                    case .realityKit(var small, let fraction):
                        let scale = min(1, max(640 / Double(max(small.width, small.height)),
                                               64 / Double(min(small.width, small.height))))
                        small.width = max(64, Int(Double(small.width) * scale / 2) * 2)
                        small.height = max(64, Int(Double(small.height) * scale / 2) * 2)
                        frame = try await RealityFilmRenderer(design: small.editableDesign()).preview(at: fraction)
                    }
                    try Task.checkCancellation()
                    image = frame
                    failed = frame == nil
                } catch {
                    if !Task.isCancelled { image = nil; failed = true }
                }
            }
        }
    }
}
