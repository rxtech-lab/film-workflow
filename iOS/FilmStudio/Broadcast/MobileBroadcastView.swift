import SwiftUI
import AVFoundation
import UniformTypeIdentifiers

private enum BroadcastPanel: Identifiable {
    case scene, source(BroadcastSource?), director, output
    case title, design(BroadcastSource), placement(BroadcastSource), combine, audience, question
    var id: String {
        switch self {
        case .scene: "New scene"
        case .source(let original): original == nil ? "Add source" : "Replace source"
        case .director: "AI Director"
        case .output: "Output"
        case .design(let graphic): "Design \(graphic.id)"
        case .placement: "Edit Layer"
        case .title: "New title"
        case .combine: "Combine"
        case .audience: "Audience"
        case .question: "Question"
        }
    }
}

struct MobileBroadcastView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var desk: BroadcastDesk
    @State private var confirmNetwork = false
    @State private var panel: BroadcastPanel?
    @State private var deleting: BroadcastSource?
    @State private var removing: BroadcastSource?
    @State private var deleteScene = false
    @State private var stopping = false
    @State private var busy: String?
    @State private var monitor = false

    init(film: ProjectDocument) {
        _desk = State(initialValue: BroadcastDesk(document: film))
    }

    var body: some View {
        @Bindable var desk = desk
        NavigationStack {
            Group {
                if let failure = desk.loadFailure {
                    ContentUnavailableView("Unable to open broadcast", systemImage: "exclamationmark.triangle",
                                           description: Text(failure))
                } else {
                    GeometryReader { geo in
                        if geo.size.width >= 900 {
                            HStack(spacing: 0) {
                                controls.frame(width: 316)
                                Divider()
                                VStack(spacing: 16) {
                                    Spacer()
                                    HStack { screen(false); screen(true) }
                                    transport
                                    Spacer()
                                }.padding()
                            }
                        } else if geo.size.height <= 480 && geo.size.width > 560 {
                            HStack(spacing: 0) {
                                controls.frame(width: geo.size.width * 0.4)
                                VStack {
                                    compactMonitor
                                    transport
                                }
                            }
                        } else {
                            VStack(spacing: 8) {
                                compactMonitor.frame(maxHeight: geo.size.height * 0.4)
                                transport
                                controls
                            }
                        }
                    }
                }
            }
            .navigationTitle(desk.document.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Films", systemImage: "chevron.backward") {
                        if desk.outputs.isActive { stopping = true }
                        else { dismiss() }
                    }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    Button("Audience", systemImage: "qrcode") { panel = .audience }
                        .accessibilityIdentifier("broadcast.audience")
                    Button("AI Director", systemImage: "sparkles") { panel = .director }
                    Button("Output", systemImage: "dot.radiowaves.left.and.right") { panel = .output }
                }
            }
            .confirmationDialog("Connect to WebRTC sources?", isPresented: $confirmNetwork, titleVisibility: .visible) {
                Button("Connect and preview") { desk.start() }
            } message: {
                Text(desk.remoteHosts.joined(separator: ", "))
            }
            .sheet(item: $panel, onDismiss: openPending) { panel in
                switch panel {
                case .scene:
                    NameSheet(title: "New scene", initial: "") { name, _ in
                        guard !desk.show.scenes.contains(where: { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame })
                        else { throw FilmError("Choose a unique scene name.") }
                        desk.addScene(BroadcastScene(name: name))
                    }
                case .source(let original): MobileSourceSheet(desk: desk, original: original)
                case .director: MobileDirectorSheet(desk: desk)
                case .output: MobileOutputSheet(desk: desk)
                case .title: NameSheet(title: "New title", initial: "") { name, _ in addTitle(name) }
                case .design(let graphic): GraphicEditor(desk: desk, graphic: graphic)
                case .placement(let item): MobileLayerSheet(desk: desk, item: item)
                case .combine: MobileCombineSheet(desk: desk)
                case .audience: MobileAudienceSheet(desk: desk)
                case .question: MobileQuestionSheet(desk: desk)
                }
            }
            .confirmationDialog("Stop all outputs and leave?", isPresented: $stopping, titleVisibility: .visible) {
                Button("Stop and close", role: .destructive) { shutdown(close: true) }
            }
            .confirmationDialog("Delete this scene?", isPresented: $deleteScene, titleVisibility: .visible) {
                Button("Delete scene", role: .destructive) { desk.deleteScene() }
            }
            .confirmationDialog("Remove source?", isPresented: Binding(get: { deleting != nil },
                set: { if !$0 { deleting = nil } }), titleVisibility: .visible, presenting: deleting) { source in
                Button("Remove", role: .destructive) { desk.editScene { $0.sources.removeAll { $0.id == source.id } } }
            }
            .confirmationDialog("Remove this graphic?", isPresented: Binding(get: { removing != nil },
                set: { if !$0 { removing = nil } }), titleVisibility: .visible, presenting: removing) { item in
                Button("Remove graphic", role: .destructive) { desk.removeGraphic(item.id) }
            }
            .busy(busy)
            .filmAlert($desk.error)
        }
        .onChange(of: desk.outputs.streamError) { _, message in if let message { desk.error = message } }
        .onChange(of: desk.outputs.recordingError) { _, message in if let message { desk.error = message } }
        .sensoryFeedback(.selection, trigger: desk.selection)
        .sensoryFeedback(.success, trigger: desk.program)
        .sensoryFeedback(.impact, trigger: panel?.id)
        .onAppear { desk.open() }
        .onChange(of: desk.director.question?.id) { _, id in if id != nil { openPending() } }
        .onChange(of: desk.announced?.id) { _, id in if id != nil { openPending() } }
        .onChange(of: phase) { _, phase in
            if phase == .background && desk.running { shutdown(close: false) }
        }
        .onDisappear {
            desk.stop()
            desk.save()
            Task { await desk.outputs.stopAll() }
        }
    }

    private func shutdown(close: Bool) {
        busy = "Stopping broadcast…"
        Task {
            await desk.close()
            busy = nil
            if close { dismiss() }
        }
    }

    private func screen(_ live: Bool) -> some View {
        VStack(alignment: .leading) {
            Label(live ? "Program" : "Preview", systemImage: live ? "circle.fill" : "rectangle.on.rectangle")
                .foregroundStyle(live ? Color.red : .green).font(.caption.bold())
            Color.black.aspectRatio(16/9, contentMode: .fit)
                .overlay { MonitorPicture(desk: desk, live: live) }.clipShape(.rect(cornerRadius: 12))
            Text(live ? desk.show.lastCut?.name ?? "No scene on air" : desk.edited.name)
                .font(.caption).lineLimit(1)
        }.padding(.horizontal, 8)
    }

    private var compactMonitor: some View {
        VStack(spacing: 8) {
            screen(monitor)
            Picker("Monitor", selection: $monitor) {
                Text("Preview").tag(false)
                Text("Program").tag(true)
            }.pickerStyle(.segmented).padding(.horizontal)
        }
    }

    private var transport: some View {
        HStack {
            if desk.running {
                Button(String(localized: "broadcast.take", defaultValue: "Take"), systemImage: "arrow.right") { desk.take() }
                    .buttonStyle(.borderedProminent).disabled(!desk.canTake)
                if !desk.issues.isEmpty { Button("Retry") { desk.retry() } }
                if desk.outputs.isActive {
                    Button("Stop output", role: .destructive) {
                        busy = "Stopping output…"
                        Task { await desk.outputs.stopAll(); busy = nil }
                    }
                } else {
                    Button("Stop preview") { desk.stop() }
                }
            } else {
                Button("Start preview", systemImage: "play.fill") {
                    if desk.remoteHosts.isEmpty { desk.start() }
                    else { confirmNetwork = true }
                }
                    .buttonStyle(.borderedProminent)
            }
        }.buttonStyle(.bordered).controlSize(.large)
    }

    private var controls: some View {
        List {
            if let file = desk.outputs.recordingURL, !desk.outputs.isRecording && !desk.outputs.isFinishing,
               desk.outputs.recordingError == nil {
                ShareLink(item: file) { Label("Share recording", systemImage: "square.and.arrow.up") }
            }
            if desk.outputs.isActive {
                Section("Output") {
                    if desk.outputs.isStreaming { Label(desk.outputs.streamStatus, systemImage: "antenna.radiowaves.left.and.right") }
                    if desk.outputs.isRecording { Label(desk.outputs.recordingStatus, systemImage: "record.circle") }
                }
            }
            if let question = desk.director.question {
                Button { panel = .question } label: { Label(question.text, systemImage: "questionmark.bubble.fill") }
                    .accessibilityIdentifier("broadcast.director.question")
            }
            Section("Scenes") {
                ForEach(desk.show.scenes) { scene in
                    Button { desk.select(scene.id) } label: {
                        HStack {
                            Label(scene.name, systemImage: scene.id == desk.selection ? "checkmark.circle.fill" : "rectangle")
                            Spacer()
                            if desk.show.lastCut?.id == scene.id { Image(systemName: "circle.fill").foregroundStyle(.red).font(.caption) }
                        }
                    }.foregroundStyle(.primary)
                }
                Button("New scene", systemImage: "plus") { panel = .scene }
                if desk.show.scenes.count > 1 && desk.show.lastCut?.id != desk.selection {
                    Button("Delete scene", role: .destructive) { deleteScene = true }
                }
            }
            Section("Preview sources") {
                ForEach(desk.edited.sources.reversed()) { source in
                    Menu {
                        Button("Replace", systemImage: "arrow.triangle.2.circlepath") { panel = .source(source) }
                        if !source.kind.isAudio {
                            Button("Edit Layer", systemImage: "slider.horizontal.3") { panel = .placement(source) }
                        }
                        Button(source.isVisible ? "Hide" : "Show", systemImage: "eye") {
                            var item = source
                            item.isVisible.toggle()
                            desk.setLayer(item)
                        }
                        Button("Remove", systemImage: "trash", role: .destructive) { deleting = source }
                    } label: {
                        VStack(alignment: .leading) {
                            Label(source.name, systemImage: source.isVisible ? source.kind.icon : "eye.slash")
                            if let issue = desk.issues[source.id] { Text(issue).font(.caption).foregroundStyle(.orange) }
                        }
                    }.foregroundStyle(.primary)
                }
                Button("Add source", systemImage: "plus") { panel = .source(nil) }
            }
            Section("Graphics") {
                ForEach(desk.show.staged.reversed()) { item in graphic(item) }
                    .onMove(perform: desk.moveGraphics)
                Button("New title", systemImage: "plus") { panel = .title }
                if desk.show.staged.count > 1 {
                    Button("Combine Graphics…", systemImage: "square.stack.3d.up") { panel = .combine }
                }
            }
            .sensoryFeedback(.selection, trigger: desk.previewGraphics)
            .sensoryFeedback(.selection, trigger: desk.show.staged.map(\.id))
        }
    }

    private func addTitle(_ text: String) {
        busy = String(localized: "Preparing \(text)…")
        Task {
            defer { busy = nil }
            do { desk.stage(try await BroadcastGraphics.prepare(text, animated: true, in: desk.document), select: true) }
            catch { desk.error = error.localizedDescription }
        }
    }

    private func graphic(_ item: BroadcastSource) -> some View {
        let visible = desk.isPreviewing(item.id)
        let drawn = item.nested.filter { $0.kind == .motion }
        return HStack(spacing: 12) {
            Button {
                desk.setPreview(item.id, visible: !visible)
            } label: {
                Image(systemName: visible ? "eye.fill" : "eye.slash")
                    .frame(width: 36, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .foregroundStyle(visible ? Color.accentColor : .secondary)
            .accessibilityLabel(visible ? "Hide Preview" : "Preview")
            .accessibilityValue(item.name)
            .accessibilityIdentifier("broadcast.graphic.preview")
            Menu {
                Button("Edit Layer", systemImage: "slider.horizontal.3") { panel = .placement(item) }
                if drawn.count == 1 {
                    Button("Edit Design…", systemImage: "pencil.and.outline") { panel = .design(drawn[0]) }
                } else if !drawn.isEmpty {
                    Menu("Edit Design…", systemImage: "pencil.and.outline") {
                        ForEach(drawn) { part in Button(part.name) { panel = .design(part) } }
                    }
                }
                // Full-screen artwork and combined graphics place their own elements.
                if item.usesCanvasPlacement != true {
                    Menu("Position", systemImage: "arrow.up.and.down.and.arrow.left.and.right") {
                        position("Top left", 0, 0, of: item)
                        position("Top right", 1, 0, of: item)
                        position("Center", 0.5, 0.5, of: item)
                        position("Bottom left", 0, 1, of: item)
                        position("Bottom right", 1, 1, of: item)
                    }
                }
                Button("Add to Scene", systemImage: "rectangle.stack.badge.plus") { desk.addToScene(item) }
                if item.kind == .group {
                    Button("Separate", systemImage: "square.stack.3d.up.slash") { desk.separate(item.id) }
                }
                Divider()
                Button("Remove graphic", systemImage: "trash", role: .destructive) { removing = item }
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Label(item.name, systemImage: item.kind.icon).lineLimit(1)
                        if let issue = desk.issues[item.id] { Text(issue).font(.caption).foregroundStyle(.orange) }
                        else { Text(verbatim: item.transformSummary).font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
                    }
                    Spacer()
                }.contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .foregroundStyle(visible ? Color.primary : .secondary)
            Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary)
                .frame(width: 32, height: 44).contentShape(Rectangle())
                .accessibilityLabel("Drag to reorder layers")
                .accessibilityIdentifier("broadcast.graphic.drag")
        }
    }

    /// Keeps the size and a margin in Preview.
    private func position(_ title: LocalizedStringKey, _ x: CGFloat, _ y: CGFloat, of item: BroadcastSource) -> some View {
        Button(title) {
            desk.setLayer(item.positioned(x: x, y: y))
        }
    }

    /// The link of a new app and a question of the director open by themselves,
    /// unless another sheet is in the way. Both can be opened again from the list.
    private func openPending() {
        guard panel == nil else { return }
        if desk.director.question != nil { panel = .question }
        else if desk.announced != nil { panel = .audience }
    }
}

extension BroadcastSource {
    /// Align the painted bounds, including rotation. The frame is normalized,
    /// so rotate in canvas pixels before applying the five percent margin.
    func positioned(x: CGFloat, y: CGFloat) -> BroadcastSource {
        let width = CGFloat(BroadcastFrame.width), height = CGFloat(BroadcastFrame.height)
        let bounds = CGRect(x: 0, y: 0, width: frame.width * width, height: frame.height * height)
            .applying(CGAffineTransform(rotationAngle: angle * .pi / 180))
        func origin(_ part: CGFloat, length: CGFloat, painted: CGFloat) -> CGFloat {
            let inset = min(0.5, max(length / 2, painted / 2 + 0.05))
            return inset + part * (1 - 2 * inset) - length / 2
        }
        var moved = self
        moved.frame.origin = CGPoint(x: origin(x, length: frame.width, painted: bounds.width / width),
                                     y: origin(y, length: frame.height, painted: bounds.height / height))
        moved.frame = Self.placed(moved.frame)
        moved.endFrame = nil
        return moved
    }
}

/// The only view of the desk that changes with every frame. An open menu in a view
/// that is redrawn this often loses taps.
private struct MonitorPicture: View {
    let desk: BroadcastDesk
    let live: Bool

    var body: some View {
        if let image = live ? desk.programImage : desk.editImage {
            Image(decorative: image, scale: 1).resizable().scaledToFit()
        }
    }
}

private struct MobileSourceSheet: View {
    let desk: BroadcastDesk
    let original: BroadcastSource?
    @Environment(\.dismiss) private var dismiss
    @State private var kind = BroadcastSourceKind.camera
    @State private var endpoint = ""
    @State private var name = ""
    @State private var selected = ""
    @State private var options: [AVCaptureDevice] = []
    @State private var inset = false
    @State private var volume = 1.0
    @State private var file: URL?
    @State private var picking = false
    @State private var copying = false
    @State private var error: String?

    private var label: String? {
        if kind.isFile { return file?.deletingPathExtension().lastPathComponent }
        if kind == .webRTC { return WHEPEndpoint.url(endpoint)?.host }
        return options.first { $0.uniqueID == selected }?.localizedName
    }

    var body: some View {
        NavigationStack {
            Form {
                Picker("Input", selection: $kind) {
                    ForEach([BroadcastSourceKind.camera, .uvc, .webRTC, .microphone, .image, .video], id: \.self) { item in
                        Label(item.title, systemImage: item.icon).tag(item)
                    }
                }
                if kind.isFile {
                    Button(file?.lastPathComponent ?? "Choose file…") { picking = true }
                    Text("A copy is saved in the project. Videos loop without sound.").foregroundStyle(.secondary)
                } else if kind == .webRTC {
                    TextField("HTTPS WHEP URL", text: $endpoint).keyboardType(.URL)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Text(WHEPEndpoint.help).foregroundStyle(.secondary)
                } else {
                    if options.isEmpty {
                        Text(kind == .uvc ? "Connect a compatible UVC device to a USB-C iPad, or choose Webcam."
                             : "No device available. Try WebRTC for video.").foregroundStyle(.secondary)
                    } else {
                        Picker("Device", selection: $selected) {
                            ForEach(options, id: \.uniqueID) { device in Text(device.localizedName).tag(device.uniqueID) }
                        }
                    }
                    Button("Refresh devices", systemImage: "arrow.clockwise") { refresh() }
                }
                TextField("Source name", text: $name, prompt: Text(label ?? "Optional"))
                if kind.isAudio { Slider(value: $volume, in: 0...2) { Text("Volume") } }
                else { Toggle("Picture in picture", isOn: $inset) }
            }
            .navigationTitle(original == nil ? "Add source" : "Replace source")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { save() }.disabled(label == nil) }
            }
        }
        .onAppear {
            if let original {
                if [.camera, .uvc, .webRTC, .microphone, .image, .video].contains(original.kind) { kind = original.kind }
                if kind == .webRTC { endpoint = original.locator }
                name = original.name
                inset = original.frame != BroadcastSource.full
                volume = original.volume
            }
            refresh()
        }
        .busy(copying ? "Importing…" : nil)
        .interactiveDismissDisabled(copying)
        .filmAlert($error)
        .fileImporter(isPresented: $picking, allowedContentTypes: kind == .image ? [.image] : [.movie]) { result in
            do { file = try result.get() } catch { self.error = error.localizedDescription }
        }
        .onChange(of: kind) { file = nil; refresh() }
        .sensoryFeedback(.selection, trigger: kind)
    }

    private func refresh() {
        options = MobileBroadcastDevices.devices(kind)
        selected = options.first { $0.uniqueID == original?.locator }?.uniqueID ?? options.first?.uniqueID ?? ""
    }

    private func save() {
        guard let label else { return }
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var source = BroadcastSource(name: title.isEmpty ? label : title, kind: kind, locator: kind == .webRTC ? endpoint : selected)
        source.volume = volume
        source.preserveAspectRatio = !kind.isAudio
        if inset && !kind.isAudio { source.frame = CGRect(x: 0.69, y: 0.67, width: 0.28, height: 0.28) }
        if let original {
            source.isVisible = original.isVisible
            source.crop = original.crop
            source.entry = original.entry
            source.exit = original.exit
            source.transitionDuration = original.transitionDuration
            if inset && original.frame != BroadcastSource.full {
                source.frame = original.frame
                source.endFrame = original.endFrame
                source.movementDuration = original.movementDuration
            }
        }
        guard kind.isFile, let file else {
            desk.putSource(source, replacing: original?.id)
            dismiss()
            return
        }
        copying = true
        let storage = desk.document.storage
        let ext = kind == .image ? "png" : "mov"
        Task {
            defer { copying = false }
            do {
                source.locator = try await Task.detached {
                    let scoped = file.startAccessingSecurityScopedResource()
                    defer { if scoped { file.stopAccessingSecurityScopedResource() } }
                    return try storage.copyFile(from: file, kind: .imported, fallbackExtension: ext)
                }.value
                desk.putSource(source, replacing: original?.id)
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}

