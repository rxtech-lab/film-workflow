import SwiftUI
import Speech

struct BroadcastDeskView: View {
    @State private var desk: BroadcastDesk
    @State private var confirmNetwork = false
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
                VStack(spacing: DeskMetrics.gap) {
                    monitors.layoutPriority(1)
                    GlassEffectContainer(spacing: DeskMetrics.gap) {
                        HStack(spacing: DeskMetrics.gap) {
                            scenes.frame(minWidth: 180, idealWidth: 220, maxWidth: 260)
                            layers.frame(minWidth: 240, maxWidth: .infinity)
                            graphics.frame(minWidth: 250, maxWidth: .infinity)
                            DirectorPanel(desk: desk) { sheet = .director }
                                .frame(minWidth: 300, idealWidth: 334, maxWidth: 380)
                        }
                    }
                    .frame(minHeight: 290, maxHeight: .infinity)
                }
                .padding(.horizontal, DeskMetrics.margin)
                .padding(.top, 6).padding(.bottom, DeskMetrics.margin)
                .frame(minWidth: 1060, minHeight: 740)
                .background { Color(nsColor: .windowBackgroundColor).ignoresSafeArea() }
                .toolbar { toolbar }
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
                .confirmationDialog("Connect to WebRTC sources?", isPresented: $confirmNetwork, titleVisibility: .visible) {
                    Button("Connect and preview") { desk.start() }
                } message: {
                    Text(desk.remoteHosts.joined(separator: ", "))
                }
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
                    let manual = desk.preparing != nil
                    if manual || desk.director.rendering {
                        let update = manual ? desk.preparationProgress : desk.directorProgress
                        HStack {
                            if let progress = update?.fraction {
                                ProgressView(value: progress).frame(width: 90)
                                Text(progress, format: .percent.precision(.fractionLength(0))).monospacedDigit()
                            } else { ProgressView().controlSize(.small) }
                            Text(update?.status ?? desk.preparing ?? String(localized: "Preparing graphic…"))
                            Button("Cancel") {
                                if manual { desk.cancelPreparation() }
                                else { desk.director.cancelRender() }
                            }
                        }
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .glassEffect(.regular, in: .capsule)
                        .padding(.top, 8)
                    }
                }
            }
        }
        .onAppear {
            desk.document.broadcastDesk = desk
            if DeskWelcomeStep.shouldPresent(for: desk) { sheet = .welcome }
        }
        .onDisappear { Task { await desk.close() } }
    }

    /// The one status colour on the desk: red means the program is being streamed or recorded.
    private var programColor: Color { desk.outputs.isActive ? .red : .secondary }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        @Bindable var desk = desk
        ToolbarItem(placement: .navigation) {
            Label(desk.document.displayName, systemImage: "dot.radiowaves.left.and.right")
                .labelStyle(.titleAndIcon).font(.headline).lineLimit(1)
                .frame(maxWidth: 320, alignment: .leading)
                .padding(.leading, 6)
        }
        .sharedBackgroundVisibility(.hidden)
        ToolbarSpacer(.flexible, placement: .primaryAction)
        ToolbarItem(placement: .primaryAction) {
            Button("Set Up Show", systemImage: "questionmark") { sheet = .welcome }
                .help("Set up your camera and microphone")
                .accessibilityIdentifier("broadcast.setup")
        }
        ToolbarSpacer(.fixed, placement: .primaryAction)
        ToolbarItem(placement: .primaryAction) {
            Button {
                if desk.running { desk.stop() }
                else if desk.remoteHosts.isEmpty { desk.start() }
                else { confirmNetwork = true }
            } label: {
                Label(desk.running ? "Stop Preview" : "Start Preview",
                      systemImage: desk.running ? "stop.fill" : "play.fill")
                    .labelStyle(.titleAndIcon)
            }
            .disabled(desk.outputs.isActive)
            .accessibilityIdentifier("broadcast.preview")
        }
        ToolbarSpacer(.fixed, placement: .primaryAction)
        ToolbarItem(placement: .primaryAction) {
            BroadcastOutputBar(outputs: desk.outputs, settings: $desk.show.output, ready: desk.canStart)
        }
        .sharedBackgroundVisibility(.hidden)
    }

    private var monitors: some View {
        VStack(spacing: 8) {
            HStack(spacing: 14) {
                monitor(program: false)
                takeButton
                    // Center on the pictures rather than the pictures plus their labels.
                    .padding(.top, DeskMetrics.tallyHeight + 8)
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
            }
            .font(.callout).buttonBorderShape(.capsule).controlSize(.small)
            .padding(.horizontal, 4).frame(height: 26)
        }
    }

    /// Sits between the monitors because it moves the left picture to the right.
    private var takeButton: some View {
        Button {
            desk.take()
        } label: {
            VStack(spacing: 6) {
                Image(systemName: "arrow.right").font(.title2.weight(.semibold))
                Text("Take Scene").font(.caption.weight(.semibold))
                    .multilineTextAlignment(.center).lineLimit(2).minimumScaleFactor(0.8)
            }
            .frame(width: 68, height: 62)
        }
        .buttonStyle(.glassProminent)
        .buttonBorderShape(.roundedRectangle(radius: DeskMetrics.panelRadius))
        .disabled(!desk.ready(desk.edited))
        .accessibilityLabel("Take Scene")
        .accessibilityIdentifier("broadcast.take")
    }

    private func monitor(program: Bool) -> some View {
        let image = program ? desk.programImage : desk.editImage
        let name = program ? desk.show.lastCut?.name : desk.edited.name
        let shape = RoundedRectangle(cornerRadius: DeskMetrics.monitorRadius)
        return VStack(spacing: 8) {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Circle().fill(program ? programColor : .secondary).frame(width: 7, height: 7)
                    Text(program ? (desk.outputs.streamStatus == "Live" ? "ON AIR" : "PROGRAM") : "PREVIEW")
                        .font(.caption.weight(.bold)).tracking(1)
                }
                .padding(.horizontal, 11).frame(height: DeskMetrics.tallyHeight)
                .glassEffect(.regular, in: .capsule)
                Text(name ?? "No scene").fontWeight(.medium).lineLimit(1).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if !program && desk.show.lastCut?.id == desk.selection && desk.show.lastCut != desk.edited {
                    Text("Unpublished edits").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Color.black.aspectRatio(16 / 9, contentMode: .fit)
                .overlay {
                    if let image, name != nil, program || !desk.edited.sources.isEmpty || desk.previewGraphic != nil {
                        Image(decorative: image, scale: 1).resizable()
                    } else {
                        VStack(spacing: 10) {
                            Image(systemName: program ? "tv" : "rectangle.on.rectangle")
                                .font(.system(size: 30, weight: .light))
                            Text(!desk.running ? (program ? "Outputs are off" : "Start preview to capture sources")
                                 : (program ? "Take a scene to program" : "Add a source to this scene"))
                        }.foregroundStyle(.white.opacity(0.6))
                    }
                }
                .clipShape(shape)
                .overlay { shape.strokeBorder(.primary.opacity(0.1)).allowsHitTesting(false) }
                .overlay {
                    // Outside the clip, so the rounded corner can't hide the resize handle.
                    if !program, desk.running, let layer = desk.currentLayer, layer.isVisible, !layer.kind.isAudio {
                        PlacementHandles(layer: layer) { desk.setLayer($0) }.id(layer.id)
                    }
                }
                .frame(maxWidth: .infinity)
        }
    }

    private var scenes: some View {
        DeskPanel(title: "Scenes") {
            more { sceneActions(desk.edited) }
            add("Scenes") { sheet = .newScene }
        } content: {
            rows {
                ForEach(desk.show.scenes) { scene in
                    let onProgram = scene.id == desk.show.lastCut?.id
                    Button { desk.select(scene.id) } label: {
                        HStack(spacing: 9) {
                            Image(systemName: "rectangle.stack").foregroundStyle(.secondary).frame(width: 18)
                            Text(scene.name).lineLimit(1)
                            Spacer(minLength: 0)
                            if onProgram {
                                Image(systemName: "dot.radiowaves.left.and.right")
                                    .foregroundStyle(programColor).help("Program")
                            }
                        }
                        .deskRow(selected: scene.id == desk.selection)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(scene.name)
                    .accessibilityValue(onProgram ? Text("Program") : Text(verbatim: ""))
                    .accessibilityAddTraits(scene.id == desk.selection ? .isSelected : [])
                    .contextMenu { sceneActions(scene) }
                }
            }
        }
    }

    /// The desk edits its selected scene, so acting on another row selects it first.
    @ViewBuilder private func sceneActions(_ scene: BroadcastScene) -> some View {
        let pick = { if desk.selection != scene.id { desk.select(scene.id) } }
        Button("Rename", systemImage: "pencil") { pick(); sheet = .renameScene }
        Button("Duplicate", systemImage: "plus.square.on.square") { pick(); sheet = .duplicateScene }
        Divider()
        Button("Move up", systemImage: "chevron.up") { pick(); desk.moveScene(-1) }
            .disabled(scene.id == desk.show.scenes.first?.id)
        Button("Move down", systemImage: "chevron.down") { pick(); desk.moveScene(1) }
            .disabled(scene.id == desk.show.scenes.last?.id)
        Divider()
        Button("Remove scene", systemImage: "trash", role: .destructive) { pick(); removal = .scene }
            .disabled(desk.show.scenes.count < 2 || scene.id == desk.show.lastCut?.id)
    }

    private var layers: some View {
        let selected = desk.edited.sources.first { $0.id == desk.selectedSource }
        return DeskPanel(title: "Sources") {
            more { if let selected { sourceActions(selected) } }.disabled(selected == nil)
            add("Sources") { sheet = .source(nil) }
        } content: {
            if desk.edited.sources.isEmpty {
                empty("Add a source", "plus.rectangle.on.rectangle") { sheet = .source(nil) }
            } else {
                rows {
                    ForEach(desk.edited.sources.reversed()) { layer in
                        HStack(spacing: 8) {
                            Button { desk.chooseLayer(layer.id) } label: {
                                HStack(spacing: 9) {
                                    Image(systemName: layer.kind.icon).foregroundStyle(.secondary).frame(width: 18)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(layer.name).lineLimit(1)
                                        if let issue = desk.issues[layer.id] {
                                            Text(issue).foregroundStyle(.orange).font(.caption).lineLimit(2).help(issue)
                                        }
                                    }
                                    Spacer(minLength: 0)
                                }.contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            icon("Edit source", "slider.horizontal.3") { desk.chooseLayer(layer.id); sheet = .layer(layer) }
                            icon("Toggle source", layer.kind.isAudio ? (layer.isVisible ? "speaker.wave.2" : "speaker.slash")
                                 : (layer.isVisible ? "eye" : "eye.slash")) {
                                var changed = layer
                                changed.isVisible.toggle()
                                desk.setLayer(changed)
                            }
                        }
                        .deskRow(selected: layer.id == desk.selectedSource)
                        .contextMenu { sourceActions(layer) }
                    }
                }
            }
        }
    }

    /// Sources are listed front to back, so forward moves a row up.
    @ViewBuilder private func sourceActions(_ layer: BroadcastSource) -> some View {
        let pick = { if desk.selectedSource != layer.id { desk.chooseLayer(layer.id) } }
        Button("Replace…", systemImage: "arrow.triangle.2.circlepath") { pick(); sheet = .source(layer) }
        Divider()
        Button("Move forward", systemImage: "chevron.up") { pick(); desk.moveSource(1) }
            .disabled(layer.id == desk.edited.sources.last?.id)
        Button("Move backward", systemImage: "chevron.down") { pick(); desk.moveSource(-1) }
            .disabled(layer.id == desk.edited.sources.first?.id)
        Divider()
        Button("Remove source", systemImage: "trash", role: .destructive) { pick(); removal = .source(layer) }
    }

    private var graphics: some View {
        DeskPanel(title: "Staged Graphics") {
            if desk.director.rendering { ProgressView().controlSize(.small) }
            add("Staged Graphics") { sheet = .graphic }
        } content: {
            Text(desk.liveOverlay.map { "On program · \($0.name)" } ?? "Off air until shown")
                .lineLimit(1).font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16).padding(.bottom, 8)
            if desk.show.staged.isEmpty {
                empty("Prepare a graphic", "text.rectangle") { sheet = .graphic }
            } else {
                rows {
                    ForEach(desk.show.staged) { item in
                        let showing = desk.liveOverlay?.id == item.id
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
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
                                    .buttonStyle(.bordered)
                            }.controlSize(.small).buttonBorderShape(.capsule)
                            if let issue = desk.issues[item.id] { Text(issue).font(.caption).foregroundStyle(.orange) }
                        }.deskRow(selected: desk.previewGraphic == item.id)
                    }
                }
            }
        }
    }

    private func rows<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ScrollView {
            LazyVStack(spacing: 4) { content() }
                .padding(.horizontal, DeskMetrics.panelInset).padding(.bottom, DeskMetrics.panelInset)
        }
    }

    private func add(_ title: LocalizedStringResource, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: "plus").frame(width: 24, height: 24).contentShape(Rectangle()) }
            .buttonStyle(.borderless).accessibilityLabel("Add to \(String(localized: title))")
    }

    private func more<Items: View>(@ViewBuilder _ items: () -> Items) -> some View {
        Menu(content: items) { Image(systemName: "ellipsis").frame(width: 24, height: 24).contentShape(Rectangle()) }
            .menuStyle(.button).buttonStyle(.borderless).menuIndicator(.hidden).fixedSize()
            .help("More").accessibilityLabel("More")
    }

    private func icon(_ label: LocalizedStringKey, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(minWidth: 16, minHeight: 20) }
            .buttonStyle(.borderless).help(label).accessibilityLabel(label)
    }

    private func empty(_ title: LocalizedStringKey, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 10) {
                Image(systemName: symbol).font(.system(size: 26, weight: .light))
                Text(title)
            }
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle())
        }.buttonStyle(.plain)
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
