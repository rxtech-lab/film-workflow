import SwiftUI

struct BlenderEditorInspector: View {
    @Bindable var session: BlenderEditorSession
    @State private var renaming: BlenderNode?
    @State private var deleting: BlenderNode?

    var body: some View {
        if let node = session.selected {
            VStack(spacing: 0) {
                HStack {
                    Picker("Object", selection: $session.selection) {
                        ForEach(session.design.nodes) { item in
                            Label(item.name, systemImage: item.kind.symbol).tag(Optional(item.id))
                        }
                    }
                    .labelsHidden()
                    .accessibilityIdentifier("blender.object")
                    Menu {
                        Button("Rename…", systemImage: "pencil") { session.pause(); renaming = node }
                        Button("Delete…", systemImage: "trash", role: .destructive) {
                            session.pause()
                            deleting = node
                        }
                        .disabled((node.kind == .camera && session.design.nodes.filter { $0.kind == .camera }.count == 1)
                                  || session.design.nodes.contains { $0.parentID == node.id })
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Object actions")
                }
                .padding(12)
                Divider()
                Form {
                    Section("Transform") {
                        vector("Location", \.location, node)
                        vector("Rotation (°)", \.rotation, node)
                        if node.kind != .camera && node.kind != .light { vector("Scale", \.scale, node) }
                    }
                    properties(node)
                    animation(node)
                }
                .formStyle(.grouped)
                .id(node.id)
            }
            .disabled(session.isSaving)
            .sheet(item: $renaming) { BlenderObjectSheet(session: session, existing: $0) }
            .confirmationDialog("Delete this object and its keyframes?", isPresented: Binding(
                get: { deleting != nil }, set: { if !$0 { deleting = nil } }
            ), titleVisibility: .visible, presenting: deleting) { item in
                Button("Delete “\(item.name)”", role: .destructive) { session.remove(item.id) }
            }
        } else {
            ContentUnavailableView("No Object Selected", systemImage: "cube",
                                   description: Text("Select an object or add one in the timeline."))
        }
    }

    private func vector(_ title: LocalizedStringKey, _ path: WritableKeyPath<BlenderPose, BlenderVector>,
                        _ node: BlenderNode) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.callout).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                axis("X", color: .red, node, path.appending(path: \.x))
                axis("Y", color: .green, node, path.appending(path: \.y))
                axis("Z", color: .blue, node, path.appending(path: \.z))
            }
        }.padding(.vertical, 2)
    }

    private func axis(_ name: String, color: Color, _ node: BlenderNode,
                      _ path: WritableKeyPath<BlenderPose, Double>) -> some View {
        HStack(spacing: 4) {
            Text(name).font(.caption.weight(.bold)).foregroundStyle(color)
            number(name, node, path)
                .labelsHidden()
                .font(.callout)
                .textFieldStyle(.roundedBorder)
        }
    }

    private func number(_ title: String, _ node: BlenderNode, _ path: WritableKeyPath<BlenderPose, Double>,
                        range: ClosedRange<Double> = -1_000_000...1_000_000) -> some View {
        TextField(title, value: Binding(
            get: { node.pose(at: session.frame)[keyPath: path] },
            set: { value in
                guard value.isFinite, session.selection == node.id else { return }
                session.updatePose(node.id) { $0[keyPath: path] = min(range.upperBound, max(range.lowerBound, value)) }
            }
        ), format: .number.grouping(.never).precision(.fractionLength(0...3)))
        .multilineTextAlignment(.trailing)
        .monospacedDigit()
    }

    @ViewBuilder private func properties(_ node: BlenderNode) -> some View {
        if node.kind == .text {
            Section {
                TextField("Text", text: Binding(
                    get: { node.text ?? "" },
                    set: { value in
                        guard session.selection == node.id else { return }
                        session.update(node.id) { $0.text = String(value.prefix(BlenderNode.maximumTextLength)) }
                    }
                ), axis: .vertical)
                .lineLimit(1...6)
                .accessibilityIdentifier("blender.text")
            } header: {
                Text("Text")
            } footer: {
                if !session.usesRealityKit {
                    Text("Translations of this film replace this text in each language’s render.")
                }
            }
        }
        switch node.kind {
        case .camera:
            Section("Camera") {
                if let span = node.orthoScale {
                    TextField("Orthographic Scale", value: Binding(
                        get: { node.pose(at: session.frame).orthoScale ?? span },
                        set: { value in
                            guard value.isFinite, session.selection == node.id else { return }
                            let range = BlenderPose.orthoScaleRange
                            session.updatePose(node.id) {
                                $0.orthoScale = min(range.upperBound, max(range.lowerBound, value))
                            }
                        }
                    ), format: .number.grouping(.never).precision(.fractionLength(0...6)))
                    .multilineTextAlignment(.trailing)
                    .monospacedDigit()
                } else {
                    number("Focal length (mm)", node, \.lens, range: 1...100_000)
                }
                if session.camera?.id == node.id {
                    Toggle("Camera View", isOn: $session.cameraView)
                } else {
                    Button("Make Active Camera") {
                        session.makeActiveCamera(node.id)
                        session.cameraView = true
                    }
                }
            }
        case .mesh:
            if node.preview == nil {
                Text("This object uses a box preview. Render to see the original geometry and materials.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("The preview uses a static mesh. Render to see modifiers, deformation and materials.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        default:
            Section(node.kind == .light ? "Light" : "Material") {
                ColorPicker("Color", selection: Binding(
                    get: { Color(hex: node.color) ?? .white },
                    set: { color in
                        if let hex = color.hexString() { session.update(node.id) { $0.color = hex } }
                    }
                ), supportsOpacity: false)
                if node.kind == .light {
                    number("Power (W)", node, \.energy, range: 0...1_000_000_000)
                }
            }
        }
    }

    private func animation(_ node: BlenderNode) -> some View {
        Section {
            let hasKey = node.keyframes.contains { $0.frame == session.frame }
            HStack {
                Text("Frame \(session.frame)").monospacedDigit()
                Spacer()
                Button(hasKey ? "Remove Key" : "Add Key", systemImage: hasKey ? "diamond.fill" : "diamond") {
                    session.toggleKeyframe()
                }
            }
        } header: {
            Text("Animation · \(node.keyframes.count) keys")
        } footer: {
            if node.keyframes.isEmpty {
                Text("Add a key to start animating, then move to another frame and edit the pose.")
            } else {
                Text("Pose changes add a key at the current frame. Drag diamonds in the timeline to adjust timing.")
            }
        }
    }
}

struct BlenderObjectSheet: View {
    let session: BlenderEditorSession
    var existing: BlenderNode?
    @Environment(\.dismiss) private var dismiss
    @State private var kind: BlenderNode.Kind = .cube
    @State private var name = ""

    private var suggestedName: String {
        let base = kind.rawValue.capitalized
        let names = Set(session.design.nodes.map(\.name))
        var candidate = base
        var count = 2
        while names.contains(candidate) {
            candidate = "\(base) \(count)"
            count += 1
        }
        return candidate
    }

    private var objectName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty && existing == nil ? suggestedName : trimmed
    }

    private var valid: Bool {
        !objectName.isEmpty && objectName.utf8.count <= 63 &&
        !session.design.nodes.contains { $0.id != existing?.id && $0.name == objectName }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if existing == nil {
                        Picker("Type", selection: $kind) {
                            ForEach(BlenderNode.Kind.allCases.filter { $0 != .mesh }, id: \.self) { item in
                                Label(item.rawValue.capitalized, systemImage: item.symbol).tag(item)
                            }
                        }
                    }
                    TextField("Name", text: $name, prompt: Text(suggestedName))
                } footer: {
                    if !valid { Text("Choose a unique name up to 63 bytes.").foregroundStyle(.red) }
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(existing == nil ? "Add Object" : "Rename Object")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(existing == nil ? "Add" : "Rename") {
                        if let existing {
                            session.update(existing.id) { $0.name = objectName }
                        } else {
                            var node = BlenderDesign.starter(scene: session.design.scene).nodes.first { $0.kind == kind }
                                ?? BlenderNode.new(name: objectName, kind: kind)
                            node.name = objectName
                            if kind == .plane { node.pose.location.z = -1 }
                            session.add(node)
                        }
                        dismiss()
                    }.disabled(!valid)
                }
            }
        }
        .frame(width: 380, height: 220)
        .onAppear { name = existing?.name ?? "" }
    }
}
