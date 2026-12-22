import SwiftData
import SwiftUI

struct BlenderCreationSheet: View {
    enum Engine { case blender, realityKit }
    @State private var engine: Engine
    @State private var renderingRealityFilm = false
    let sequence: SequenceProject?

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
    @State private var name = String(localized: "Untitled 3D Scene")
    @State private var template: Template = .turntable
    @State private var scene: BlenderScene
    @State private var creating: Task<Void, Never>?
    @State private var error: String?
    @State private var setup = false
    @State private var service = BlenderInstallationService.shared
    @State private var checking = true
    let groupID: UUID?
    let created: (ImportedAsset) -> Void

    init(sequence: SequenceProject?, groupID: UUID?, engine: Engine = .blender, created: @escaping (ImportedAsset) -> Void) {
        _engine = State(initialValue: engine)
        self.sequence = sequence
        self.groupID = groupID
        self.created = created
        let fps = max(1, min(240, sequence?.fps ?? 30))
        _scene = State(initialValue: BlenderScene(name: "Scene", first: 1, last: fps * 5, step: 1,
            fpsNumerator: fps, fpsDenominator: 1, width: sequence?.width ?? 1920, height: sequence?.height ?? 1080))
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Engine", selection: $engine) {
                Text("Blender").tag(Engine.blender)
                Text("RealityKit").tag(Engine.realityKit)
            }
            .pickerStyle(.radioGroup).horizontalRadioGroupLayout().padding()
            .disabled(creating != nil || renderingRealityFilm)
            Divider()
            switch engine {
            case .blender: blenderForm
            case .realityKit:
                RealityFilmSheet(sequence: sequence, groupID: groupID, isRendering: $renderingRealityFilm, created: created)
            }
        }
    }

    private var blenderForm: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name).multilineTextAlignment(.trailing)
                    Picker("Template", selection: $template) {
                        ForEach(Template.allCases, id: \.self) { value in Text(value.title).tag(value) }
                    }
                } footer: {
                    Text("The .blend file is saved inside this film. Edit objects and keyframes on the timeline, then render to use the footage in a sequence.")
                }
                Section("Output") {
                    number("Width", $scene.width)
                    number("Height", $scene.height)
                    number("Frames per second", $scene.fpsNumerator)
                    number("Duration in frames", $scene.last)
                    if valid {
                        LabeledContent("Duration", value: "\(scene.duration.formatted(.number.precision(.fractionLength(0...2)))) s")
                    } else {
                        Text("Use 4–16,384 px, 1–240 fps and 1–1,048,574 frames.").foregroundStyle(.orange)
                    }
                }
                if !checking, service.installation == nil {
                    Button("Set Up Blender…") { setup = true }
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
                    Button("Create") { create() }
                        .disabled(!valid || checking || service.installation == nil || creating != nil
                                  || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("blender.create")
                }
            }
        }
        .frame(width: 450, height: 460)
        .interactiveDismissDisabled(creating != nil)
        .task { await service.refresh().value; checking = false }
        .sheet(isPresented: $setup) { BlenderSetupView {} }
        .alert("Couldn’t create 3D film", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) { Button("OK") {} } message: { Text(error ?? "") }
        .onDisappear { creating?.cancel() }
    }

    private var valid: Bool {
        (1...240).contains(scene.fpsNumerator) && (try? scene.validate()) != nil
    }

    private func number(_ label: LocalizedStringKey, _ value: Binding<Int>) -> some View {
        TextField(label, value: value, format: .number.grouping(.never))
            .multilineTextAlignment(.trailing).monospacedDigit()
    }

    private func create() {
        let design = template.design(for: scene)
        creating = Task {
            defer { creating = nil }
            do {
                let asset = try await BlenderAuthoring.create(name: name, design: design, groupID: groupID, context: context)
                dismiss()
                created(asset)
            } catch {
                if !Task.isCancelled { self.error = String(error.localizedDescription.prefix(1000)) }
            }
        }
    }
}
