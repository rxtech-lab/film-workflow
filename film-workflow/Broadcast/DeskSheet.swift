import SwiftUI
import UniformTypeIdentifiers

enum DeskSheet: Identifiable {
    case welcome, newScene, renameScene, duplicateScene
    case source(BroadcastSource?), layer(BroadcastSource), graphic, director

    var id: String {
        switch self {
        case .welcome: "Welcome"
        case .newScene: "New Scene"
        case .renameScene: "Rename Scene"
        case .duplicateScene: "Duplicate Scene"
        case .source(let source): source == nil ? "Add Source" : "Replace Source"
        case .layer: "Edit Layer"
        case .graphic: "Prepare Graphic"
        case .director: "Director Settings"
        }
    }

    @ViewBuilder func view(_ desk: BroadcastDesk) -> some View {
        switch self {
        case .welcome: DeskWelcomeSheet(desk: desk)
        case .newScene, .renameScene, .duplicateScene: SceneForm(desk: desk, operation: self)
        case .source(let source): SourceForm(desk: desk, original: source)
        case .layer(let layer): LayerForm(desk: desk, layer: layer)
        case .graphic: GraphicForm(desk: desk)
        case .director: DirectorSettings(desk: desk)
        }
    }
}

struct DeskForm<Content: View>: View {
    var title: String
    var action: String
    var height: CGFloat = 565
    var enabled = true
    var apply: () -> Void
    @ViewBuilder var content: () -> Content
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form { content() }
                .formStyle(.grouped)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle(title)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    DeskFormActions {
                        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                        Button(action, action: apply).keyboardShortcut(.defaultAction).disabled(!enabled)
                    }
                }
        }.frame(width: 520, height: height)
    }
}

struct DeskFormActions<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 10) {
                Spacer()
                content()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

private struct SceneForm: View {
    let desk: BroadcastDesk
    let operation: DeskSheet
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""

    var body: some View {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let duplicate = desk.show.scenes.contains { scene in
            if case .renameScene = operation, desk.selection == scene.id { return false }
            return scene.name.localizedCaseInsensitiveCompare(title) == .orderedSame
        }
        DeskForm(title: operation.id, action: "Save", height: 200, enabled: !title.isEmpty && !duplicate) {
            switch operation {
            case .renameScene: desk.editScene { $0.name = title }
            case .duplicateScene: desk.addScene(desk.edited.duplicate(named: title))
            default: desk.addScene(BroadcastScene(name: title))
            }
            dismiss()
        } content: {
            TextField("Scene name", text: $name)
            if duplicate { Text("Choose a unique name so the director can identify this scene.").foregroundStyle(.orange) }
        }
        .onAppear {
            if case .renameScene = operation { name = desk.edited.name }
            if case .duplicateScene = operation { name = desk.edited.name + " copy" }
        }
    }
}

private struct SourceForm: View {
    let desk: BroadcastDesk
    let original: BroadcastSource?
    @Environment(\.dismiss) private var dismiss
    @State private var kind: BroadcastSourceKind?
    @State private var options: [RecordingSource] = []
    @State private var device = ""
    @State private var endpoint = ""
    @State private var file: URL?
    @State private var name = ""
    @State private var refresh = UUID()
    @State private var loading = false
    @State private var issue: String?

    private var selection: RecordingSource? { options.first { $0.id == device } }
    private var defaultName: String {
        if kind == .webRTC { return WHEPEndpoint.url(endpoint)?.host ?? "" }
        return file?.deletingPathExtension().lastPathComponent ?? selection?.name ?? ""
    }

    var body: some View {
        DeskForm(title: DeskSheet.source(original).id, action: original == nil ? "Add" : "Replace",
                 height: 365, enabled: !loading && !defaultName.isEmpty && desk.preparing == nil, apply: add) {
            Picker("Source type", selection: $kind) {
                Text("Choose a source").tag(nil as BroadcastSourceKind?)
                ForEach(BroadcastSourceKind.allCases.filter { $0 != .animation }, id: \.self) { type in
                    Label(type.title, systemImage: type.icon).tag(Optional(type))
                }
            }
            .onChange(of: kind) { _, _ in
                device = ""
                options = []
                file = nil
                issue = nil
                refresh = UUID()
            }
            if let kind {
                if kind == .webRTC {
                    TextField("HTTPS WHEP URL", text: $endpoint)
                    Text(WHEPEndpoint.help).foregroundStyle(.secondary)
                } else if kind.isFile {
                    LabeledContent(kind.title) {
                        Text(file?.lastPathComponent ?? "No file selected").lineLimit(1).truncationMode(.middle)
                        Button("Choose…") {
                            let panel = NSOpenPanel()
                            panel.allowedContentTypes = kind == .video ? [.movie] : [.image]
                            if panel.runModal() == .OK { file = panel.url }
                        }
                    }
                    Text(kind == .video ? "The video loops without sound. A copy is saved in this project."
                         : "A copy is saved in this project. Transparent images keep their alpha channel.")
                        .foregroundStyle(.secondary)
                } else {
                    HStack {
                        Picker(kind == .gameAudio ? "Application" : kind.title, selection: $device) {
                            Text("Select…").tag("")
                            ForEach(options) { option in Text(option.name).tag(option.id) }
                        }
                        Button("Refresh", systemImage: "arrow.clockwise") { refresh = UUID() }
                            .labelStyle(.iconOnly).disabled(loading)
                    }
                    if let issue { Text(issue).foregroundStyle(.orange) }
                    if kind == .window || kind == .display {
                        Text("Add Game audio separately to include sound from an application.").foregroundStyle(.secondary)
                    }
                }
                TextField("Source name", text: $name, prompt: Text(defaultName))
            }
            if desk.preparing != nil { Text("Wait for the current import or render to finish.").foregroundStyle(.secondary) }
        }
        .overlay { if loading { ProgressView().padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10)) } }
        .onAppear {
            kind = original?.kind
            if original?.kind == .webRTC { endpoint = original?.locator ?? "" }
        }
        .task(id: refresh) {
            loading = false
            guard let kind, !kind.isFile, kind != .webRTC else { return }
            loading = true
            issue = nil
            do {
                let values = try await BroadcastDevices.options(for: kind)
                guard !Task.isCancelled else { return }
                options = values
                device = values.first(where: { $0.id == original?.locator })?.id ?? values.first?.id ?? ""
                if values.isEmpty {
                    issue = kind == .uvc ? "Connect a USB video device and refresh, or choose Webcam."
                        : "No sources available. Connect the device or open the application and refresh."
                }
            } catch {
                guard !Task.isCancelled else { return }
                issue = error.localizedDescription
            }
            loading = false
        }
    }

    private func add() {
        guard let kind else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var source = BroadcastSource(name: trimmed.isEmpty ? defaultName : trimmed, kind: kind, locator: kind == .webRTC ? endpoint : device)
        source.preserveAspectRatio = [.uvc, .webRTC].contains(kind) ? true : original?.preserveAspectRatio
        if let original {
            source.frame = original.frame
            source.crop = original.crop
            source.endFrame = original.endFrame
            source.movementDuration = original.movementDuration
            source.entry = original.entry
            source.exit = original.exit
            source.transitionDuration = original.transitionDuration
            source.volume = original.volume
            source.isVisible = original.isVisible
        } else if [.camera, .uvc, .webRTC].contains(kind) && desk.edited.sources.contains(where: { !$0.kind.isAudio }) {
            source.frame = CGRect(x: 0.71, y: 0.69, width: 0.26, height: 0.26)
        }
        if let file {
            let sceneID = desk.selection
            let storage = desk.document.storage
            desk.prepare(name: "Importing \(source.name)…") { _ in
                source.locator = try await Task.detached(priority: .userInitiated) {
                    try storage.copyFile(from: file, kind: .imported, fallbackExtension: kind == .image ? "png" : "mov")
                }.value
                return source
            } accept: { [desk, original] item in
                desk.putSource(item, replacing: original?.id, in: sceneID)
            }
        } else {
            desk.putSource(source, replacing: original?.id)
        }
        dismiss()
    }
}

private struct GraphicForm: View {
    let desk: BroadcastDesk
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var brief = ""
    private enum Kind { case remotion, animatedTitle, png }
    @State private var kind = Kind.remotion

    var body: some View {
        let custom = kind == .remotion
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let request = brief.trimmingCharacters(in: .whitespacesAndNewlines)
        let agent = desk.director.agent
        let canDraw = agent?.isEnabled == true && (1...2400).contains(request.count)
        let valid = (1...80).contains(title.count) && (!custom || canDraw)
        DeskForm(title: "Prepare Graphic", action: "Prepare", height: custom ? 402 : 295,
                 enabled: valid && desk.preparing == nil) {
            desk.prepare(name: "Preparing \(title)…") { [document = desk.document, kind] progress in
                if kind == .remotion {
                    return try await BroadcastGraphics.generate(title, style: .remotion(brief: request), agent: agent,
                                                                in: document, progress: progress)
                }
                return try await BroadcastGraphics.prepare(title, animated: kind == .animatedTitle, in: document, progress: progress)
            } accept: { [desk] item in desk.stage(item, select: true) }
            dismiss()
        } content: {
            Picker("Graphic", selection: $kind) {
                Text("Remotion").tag(Kind.remotion)
                Text("Animated Title").tag(Kind.animatedTitle)
                Text("Transparent PNG").tag(Kind.png)
            }.pickerStyle(.segmented).labelsHidden()
            if custom {
                Section {
                    TextField("Name", text: $name, prompt: Text("Countdown"))
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Description")
                        TextField("Description", text: $brief,
                                  prompt: Text("Draw a five-second countdown with a gold ring in the top right."),
                                  axis: .vertical)
                            .labelsHidden().multilineTextAlignment(.leading)
                            .lineLimit(4...6)
                            .accessibilityIdentifier("broadcast.graphic.brief")
                    }
                } footer: {
                    if let agent, agent.isEnabled {
                        Text("\(agent.label) writes the animation. MotionSwift renders it locally for preview before you go on air.")
                    } else {
                        Text("Choose an agent in Director Settings to draw a Remotion graphic.")
                    }
                }
                if title.count > 80 || request.count > 2400 {
                    Text("Use up to 80 characters for the name and 2,400 for the description.").foregroundStyle(.orange)
                }
            } else {
                TextField("Title", text: $name, prompt: Text("Speaker name or score"))
                Text("Up to 80 characters. The graphic will appear in Staged Graphics for preview before you show it on air.")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct RectFields: View {
    @Binding var rect: CGRect

    var body: some View {
        Grid(horizontalSpacing: 16, verticalSpacing: 10) {
            GridRow {
                field("Left", \.origin.x, 0...(1 - rect.width))
                field("Top", \.origin.y, 0...(1 - rect.height))
            }
            GridRow {
                field("Width", \.size.width, 0.025...max(0.025, 1 - rect.minX))
                field("Height", \.size.height, 0.025...max(0.025, 1 - rect.minY))
            }
        }
    }

    private func field(_ title: String, _ path: WritableKeyPath<CGRect, CGFloat>,
                       _ range: ClosedRange<CGFloat>) -> some View {
        let value = Binding<Double>(get: { rect[keyPath: path] * 100 }, set: {
            rect[keyPath: path] = min(range.upperBound, max(range.lowerBound, $0 / 100))
        })
        return HStack {
            Text(title)
            Spacer()
            TextField(title, value: value, format: .number.precision(.fractionLength(0...2)))
                .labelsHidden().multilineTextAlignment(.trailing).frame(width: 60)
            Text("%").foregroundStyle(.secondary)
            Stepper(title, value: value, in: (range.lowerBound * 100)...(range.upperBound * 100))
                .labelsHidden()
        }
    }
}

private struct LayerForm: View {
    let desk: BroadcastDesk
    @State var layer: BroadcastSource
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let name = layer.name.trimmingCharacters(in: .whitespacesAndNewlines)
        DeskForm(title: "Edit Layer", action: "Save", height: layer.kind.isAudio ? 235 : 605, enabled: !name.isEmpty) {
            layer.name = name
            desk.setLayer(layer)
            dismiss()
        } content: {
            TextField("Name", text: $layer.name)
            if layer.kind.isAudio {
                LabeledContent("Volume") {
                    Slider(value: $layer.volume, in: 0...2)
                    Text(layer.volume, format: .percent.precision(.fractionLength(0))).monospacedDigit().frame(width: 55)
                }
            } else {
                Section("Placement") {
                    RectFields(rect: $layer.frame)
                    Button("Fill canvas") { layer.frame = BroadcastSource.full }
                }
                Section("Crop") {
                    RectFields(rect: $layer.crop)
                    Button("Reset crop") { layer.crop = BroadcastSource.full }
                }
                Section("Motion") {
                    Toggle("Move to a second position", isOn: Binding(
                        get: { layer.endFrame != nil },
                        set: { layer.endFrame = $0 ? layer.frame : nil }
                    ))
                    if layer.endFrame != nil {
                        RectFields(rect: Binding(get: { layer.endFrame ?? layer.frame }, set: { layer.endFrame = $0 }))
                        Stepper("Move over \(layer.movementDuration, specifier: "%.1f") s",
                                value: $layer.movementDuration, in: 0.1...120, step: 0.1)
                        Text("Drag the handles in Preview to adjust the final position.").foregroundStyle(.secondary)
                    }
                    transition("Entry", $layer.entry)
                    transition("Exit", $layer.exit)
                    if layer.entry != .none || layer.exit != .none {
                        Stepper("Transition duration \(layer.transitionDuration, specifier: "%.2f") s",
                                value: $layer.transitionDuration, in: 0.05...10, step: 0.05)
                    }
                }
            }
        }
    }

    private func transition(_ title: String, _ value: Binding<BroadcastTransition>) -> some View {
        Picker(title, selection: value) {
            ForEach(BroadcastTransition.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
        }.pickerStyle(.segmented)
    }
}
