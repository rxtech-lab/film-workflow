import SwiftUI
import AVFoundation
import UniformTypeIdentifiers

private enum BroadcastPanel: Identifiable {
    case scene, source(BroadcastSource?), director, output
    var id: String {
        switch self {
        case .scene: "New scene"
        case .source(let original): original == nil ? "Add source" : "Replace source"
        case .director: "AI Director"
        case .output: "Output"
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
                    Button("AI Director", systemImage: "sparkles") { panel = .director }
                    Button("Output", systemImage: "dot.radiowaves.left.and.right") { panel = .output }
                }
            }
            .confirmationDialog("Connect to WebRTC sources?", isPresented: $confirmNetwork, titleVisibility: .visible) {
                Button("Connect and preview") { desk.start() }
            } message: {
                Text(desk.remoteHosts.joined(separator: ", "))
            }
            .sheet(item: $panel) { panel in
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
            .busy(busy)
            .filmAlert($desk.error)
        }
        .onChange(of: desk.outputs.streamError) { _, message in if let message { desk.error = message } }
        .onChange(of: desk.outputs.recordingError) { _, message in if let message { desk.error = message } }
        .sensoryFeedback(.selection, trigger: desk.selection)
        .sensoryFeedback(.success, trigger: desk.show.lastCut)
        .sensoryFeedback(.impact, trigger: panel?.id)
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
                .overlay {
                    if let image = live ? desk.programImage : desk.editImage {
                        Image(decorative: image, scale: 1).resizable().scaledToFit()
                    }
                }.clipShape(.rect(cornerRadius: 12))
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
                Button("Take", systemImage: "arrow.right") { desk.take() }
                    .buttonStyle(.borderedProminent).disabled(!desk.ready(desk.edited))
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
            if !desk.show.staged.isEmpty {
                Section("Graphics") {
                    ForEach(desk.show.staged) { item in
                        let showing = desk.liveOverlay?.id == item.id
                        let previewing = desk.previewGraphic == item.id
                        Menu {
                            Button(previewing ? "Clear Preview" : "Preview") {
                                desk.chooseLayer(previewing ? nil : item.id, staged: true)
                            }
                            Button(showing ? "Dismiss" : "Show on air") { desk.display(showing ? nil : item) }
                                .disabled(!showing && (!desk.canStart || desk.issues[item.id] != nil))
                        } label: {
                            Label(item.name, systemImage: showing ? "dot.radiowaves.left.and.right" :
                                    (previewing ? "eye" : item.kind.icon))
                        }
                    }
                }
                .sensoryFeedback(.selection, trigger: desk.previewGraphic)
                .sensoryFeedback(.impact, trigger: desk.liveOverlay?.id)
            }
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

