import SwiftUI
import Speech

struct BroadcastDeskView: View {
    @State private var desk: BroadcastDesk
    @State private var sheet: DeskSheet?
    @State private var removal: Removal?

    init(document: ProjectDocument) {
        _desk = State(initialValue: BroadcastDesk(document: document))
    }

    enum Removal {
        case scene, source(BroadcastSource), graphic(BroadcastSource)
    }

    var body: some View {
        @Bindable var desk = desk
        Group {
            if let failure = desk.loadFailure {
                ContentUnavailableView("Couldn’t Open Broadcast", systemImage: "exclamationmark.triangle",
                                       description: Text(failure))
            } else {
                VStack(spacing: 0) {
                    HStack(spacing: 16) {
                        Label(desk.document.displayName, systemImage: "dot.radiowaves.left.and.right")
                            .font(.headline).lineLimit(1)
                        Spacer()
                        Button {
                            if desk.running { desk.stop() } else { desk.start() }
                        } label: {
                            Label(desk.running ? "Stop Preview" : "Start Preview",
                                  systemImage: desk.running ? "stop.fill" : "play.fill")
                        }
                        .disabled(desk.outputs.isActive)
                        .accessibilityIdentifier("broadcast.preview")
                        Divider().frame(height: 22)
                        BroadcastOutputBar(outputs: desk.outputs, settings: $desk.show.output, ready: desk.canStart)
                    }
                    .padding(.horizontal, 20).frame(height: 58)
                    Divider()
                    monitors
                    Divider()
                    HStack(spacing: 0) {
                        scenes.frame(minWidth: 176, idealWidth: 210, maxWidth: 250)
                        Divider()
                        layers.frame(minWidth: 255, maxWidth: .infinity)
                        Divider()
                        graphics.frame(minWidth: 250, maxWidth: .infinity)
                        Divider()
                        DirectorPanel(desk: desk) { sheet = .director }
                            .frame(minWidth: 300, idealWidth: 334, maxWidth: 380)
                    }
                    .background(.background)
                    .frame(minHeight: 295, maxHeight: .infinity)
                }
                .frame(minWidth: 1060, minHeight: 740)
                .sheet(item: $sheet) { sheet in sheet.view(desk) }
                .alert("Broadcast", isPresented: Binding(get: { desk.error != nil }, set: { if !$0 { desk.error = nil } })) {
                    Button("OK") { desk.error = nil }
                } message: { Text(desk.error ?? "") }
                .confirmationDialog("Remove this item from the show?", isPresented: Binding(
                    get: { removal != nil }, set: { if !$0 { removal = nil } }
                ), presenting: removal) { action in
                    Button("Remove", role: .destructive) {
                        switch action {
                        case .scene: desk.deleteScene()
                        case .source(let source):
                            desk.editScene { $0.sources.removeAll { $0.id == source.id } }
                            desk.chooseLayer(nil)
                        case .graphic(let item):
                            guard desk.liveOverlay?.id != item.id else { return }
                            desk.show.staged.removeAll { $0.id == item.id }
                            desk.chooseLayer(nil)
                        }
                    }
                    Button("Cancel", role: .cancel) {}
                }
                .overlay(alignment: .top) {
                    if let name = desk.preparing {
                        HStack {
                            if let progress = desk.progress {
                                ProgressView(value: progress).frame(width: 90)
                                Text(progress, format: .percent.precision(.fractionLength(0))).monospacedDigit()
                            } else { ProgressView().controlSize(.small) }
                            Text(name)
                            Button("Cancel") { desk.cancelPreparation() }
                        }
                        .padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                        .shadow(radius: 6).padding(.top, 64)
                    }
                }
            }
        }
        .onAppear { desk.document.broadcastDesk = desk }
        .onDisappear { Task { await desk.close() } }
    }

    private var monitors: some View {
        VStack(spacing: 12) {
            HStack(spacing: 18) {
                monitor(program: false)
                monitor(program: true)
            }
            HStack(spacing: 12) {
                if let issue = desk.issues.first(where: { _, value in !value.hasPrefix("Preparing") }) {
                    Label(issue.value, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                        .lineLimit(1).help(issue.value)
                    Button("Retry") { desk.retry() }
                } else {
                    Text("1280 × 720   ·   30 fps").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Spacer()
                if desk.previewGraphic != nil {
                    Text("Staged graphics use Show on air").foregroundStyle(.secondary)
                    Button("Clear Preview") { desk.chooseLayer(nil) }
                } else if desk.show.lastCut == nil && desk.running {
                    Text("Take a scene before starting outputs").foregroundStyle(.secondary)
                }
                Button {
                    desk.take()
                } label: {
                    Label("Take Scene", systemImage: "arrow.right").frame(minWidth: 104)
                }
                .buttonStyle(.borderedProminent).disabled(!desk.ready(desk.edited))
                .accessibilityIdentifier("broadcast.take")
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
        .background(.black.opacity(0.055))
    }

    private func monitor(program: Bool) -> some View {
        let image = program ? desk.programImage : desk.editImage
        let name = program ? desk.show.lastCut?.name : desk.edited.name
        let color: Color = program ? (desk.outputs.isActive ? .red : .green) : .accentColor
        return VStack(spacing: 9) {
            HStack(spacing: 8) {
                Circle().fill(color).frame(width: 8, height: 8)
                Text(program ? (desk.outputs.streamStatus == "Live" ? "ON AIR" : "PROGRAM") : "PREVIEW")
                    .font(.caption.weight(.bold)).tracking(1.3)
                Text(name ?? "No scene").lineLimit(1).foregroundStyle(.secondary)
                Spacer()
                if !program && desk.show.lastCut?.id == desk.selection && desk.show.lastCut != desk.edited {
                    Text("Unpublished edits").font(.caption).foregroundStyle(.secondary)
                }
            }
            Color.black.aspectRatio(16 / 9, contentMode: .fit)
                .overlay {
                    if let image, name != nil, program || !desk.edited.sources.isEmpty || desk.previewGraphic != nil {
                        Image(decorative: image, scale: 1).resizable()
                    } else {
                        VStack(spacing: 8) {
                            Image(systemName: program ? "tv" : "rectangle.on.rectangle")
                                .font(.system(size: 28, weight: .light))
                            Text(!desk.running ? (program ? "Outputs are off" : "Start preview to capture sources")
                                 : (program ? "Take a scene to program" : "Add a source to this scene"))
                        }.foregroundStyle(.white.opacity(0.65))
                    }
                    if !program, desk.running, let layer = desk.currentLayer, layer.isVisible, !layer.kind.isAudio {
                        PlacementHandles(layer: layer) { desk.setLayer($0) }.id(layer.id)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 9))
                .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(color.opacity(0.65), lineWidth: 1) }
                .frame(maxWidth: .infinity)
        }
    }

    private var scenes: some View {
        DeskColumn(title: "Scenes", add: { sheet = .newScene }) {
            ForEach(desk.show.scenes) { scene in
                Button { desk.select(scene.id) } label: {
                    HStack {
                        Image(systemName: "rectangle.stack")
                        Text(scene.name).lineLimit(1)
                        Spacer()
                        if scene.id == desk.show.lastCut?.id {
                            Image(systemName: "dot.radiowaves.left.and.right")
                                .foregroundStyle(desk.outputs.isActive ? .red : .green).help("Program")
                        }
                    }
                    .deskRow(selected: scene.id == desk.selection)
                }.buttonStyle(.plain)
            }
        } footer: {
            icon("Rename", "pencil") { sheet = .renameScene }
            icon("Duplicate", "plus.square.on.square") { sheet = .duplicateScene }
            icon("Move up", "chevron.up") { desk.moveScene(-1) }
            icon("Move down", "chevron.down") { desk.moveScene(1) }
            Spacer()
            icon("Remove scene", "trash") { removal = .scene }
                .disabled(desk.show.scenes.count < 2 || desk.selection == desk.show.lastCut?.id)
        }
    }

    private var layers: some View {
        DeskColumn(title: "Sources", add: { sheet = .source(nil) }) {
            if desk.edited.sources.isEmpty {
                empty("Add a source", "plus.rectangle.on.rectangle") { sheet = .source(nil) }
            }
            ForEach(desk.edited.sources.reversed()) { layer in
                HStack(spacing: 8) {
                    Button { desk.chooseLayer(layer.id) } label: {
                        HStack {
                            Image(systemName: layer.kind.icon).frame(width: 18)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(layer.name).lineLimit(1)
                                if let issue = desk.issues[layer.id] {
                                    Text(issue).foregroundStyle(.orange).font(.caption).lineLimit(2).help(issue)
                                }
                            }
                            Spacer(minLength: 0)
                        }.contentShape(Rectangle())
                    }
                    icon("Edit source", "slider.horizontal.3") { desk.chooseLayer(layer.id); sheet = .layer(layer) }
                    icon("Toggle source", layer.kind.isAudio ? (layer.isVisible ? "speaker.wave.2" : "speaker.slash")
                         : (layer.isVisible ? "eye" : "eye.slash")) {
                        var changed = layer
                        changed.isVisible.toggle()
                        desk.setLayer(changed)
                    }
                }
                .buttonStyle(.plain)
                .deskRow(selected: layer.id == desk.selectedSource)
            }
        } footer: {
            Group {
                icon("Move forward", "chevron.up") { desk.moveSource(1) }
                icon("Move backward", "chevron.down") { desk.moveSource(-1) }
                Button("Replace…") { sheet = .source(desk.currentLayer) }
                Spacer()
                icon("Remove source", "trash") {
                    if let layer = desk.currentLayer { removal = .source(layer) }
                }
            }.disabled(desk.selectedSource == nil)
        }
    }

    private var graphics: some View {
        DeskColumn(title: "Staged Graphics", add: { sheet = .graphic }) {
            if desk.show.staged.isEmpty {
                empty("Prepare a graphic", "text.rectangle") { sheet = .graphic }
            }
            ForEach(desk.show.staged) { item in
                let showing = desk.liveOverlay?.id == item.id
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Button { desk.chooseLayer(item.id, staged: true) } label: {
                            Label(item.name, systemImage: item.kind.icon).lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        icon("Edit graphic", "slider.horizontal.3") { sheet = .layer(item) }
                        icon("Remove graphic", "trash") { removal = .graphic(item) }.disabled(showing)
                    }
                    HStack {
                        Button("Preview") { desk.chooseLayer(item.id, staged: true) }
                            .accessibilityIdentifier("broadcast.graphic.preview")
                        Spacer()
                        Button(showing ? "Dismiss" : "Show on air") { desk.display(showing ? nil : item) }
                            .disabled(!showing && (!desk.canStart || desk.issues[item.id] != nil))
                            .tint(showing ? .red : .accentColor).buttonStyle(.borderedProminent)
                    }.controlSize(.small)
                    if let issue = desk.issues[item.id] { Text(issue).font(.caption).foregroundStyle(.orange) }
                }.deskRow(selected: desk.previewGraphic == item.id)
            }
        } footer: {
            Text(desk.liveOverlay.map { "On program · \($0.name)" } ?? "Off air until shown")
                .lineLimit(1).font(.caption).foregroundStyle(.secondary)
            Spacer()
            if desk.director.rendering { ProgressView().controlSize(.small) }
        }
    }

    private func icon(_ label: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(minWidth: 16, minHeight: 20) }
            .buttonStyle(.borderless).help(label).accessibilityLabel(label)
    }

    private func empty(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 10) {
                Image(systemName: symbol).font(.title)
                Text(title)
            }.foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 40)
        }.buttonStyle(.plain)
    }
}

private extension View {
    func deskRow(selected: Bool) -> some View {
        padding(10).background(selected ? Color.accentColor.opacity(0.16) : .clear,
                               in: RoundedRectangle(cornerRadius: 8)).contentShape(Rectangle())
    }
}

private struct DeskColumn<Content: View, Footer: View>: View {
    let title: String
    let add: () -> Void
    @ViewBuilder var content: () -> Content
    @ViewBuilder var footer: () -> Footer
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                Button(action: add) { Image(systemName: "plus") }
                    .buttonStyle(.borderless).accessibilityLabel("Add to \(title)")
            }.padding(.horizontal, 15).frame(height: 44)
            ScrollView {
                LazyVStack(spacing: 3) { content() }.padding(.horizontal, 6)
            }
            Divider()
            HStack(spacing: 10) { footer() }.padding(.horizontal, 12).frame(height: 42)
        }
    }
}

private struct PlacementHandles: View {
    var layer: BroadcastSource
    var change: (BroadcastSource) -> Void
    @State private var origin: CGRect?

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let frame = layer.endFrame ?? layer.frame
            Rectangle().strokeBorder(.cyan, lineWidth: 1.5).contentShape(Rectangle())
                .gesture(drag(size, resize: false))
                .overlay(alignment: .bottomTrailing) {
                    Circle().fill(.white).strokeBorder(.cyan, lineWidth: 2).frame(width: 13, height: 13)
                        .padding(5).contentShape(Rectangle()).offset(x: 8, y: 8)
                        .gesture(drag(size, resize: true))
                }
                .frame(width: frame.width * size.width, height: frame.height * size.height)
                .position(x: frame.midX * size.width, y: frame.midY * size.height)
        }
    }

    private func drag(_ size: CGSize, resize: Bool) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .onChanged { value in
                guard size.width > 0, size.height > 0 else { return }
                if origin == nil { origin = layer.endFrame ?? layer.frame }
                guard var rect = origin else { return }
                let dx = value.translation.width / size.width
                let dy = value.translation.height / size.height
                if resize {
                    rect.size.width = min(1 - rect.minX, rect.width + dx)
                    rect.size.height = min(1 - rect.minY, rect.height + dy)
                } else {
                    rect.origin.x += dx
                    rect.origin.y += dy
                }
                var changed = layer
                if layer.endFrame != nil { changed.endFrame = BroadcastSource.bounded(rect) }
                else { changed.frame = BroadcastSource.bounded(rect) }
                change(changed)
            }
            .onEnded { _ in origin = nil }
    }
}
