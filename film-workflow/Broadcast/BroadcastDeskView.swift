import SwiftUI
import Speech

struct BroadcastDeskView: View {
    @State private var desk: BroadcastDesk
    @State private var confirmNetwork = false
    @State private var sheet: DeskSheet?
    @State private var removal: Removal?
    @State private var showingAudience = false

    init(document: ProjectDocument, desk: BroadcastDesk? = nil) {
        _desk = State(initialValue: desk ?? BroadcastDesk(document: document))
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
                    // One surface in the order a show is built: scene, pictures, sound, director.
                    HStack(spacing: 0) {
                        scenes.frame(minWidth: 150, maxWidth: 180)
                        Divider()
                        layers.frame(minWidth: 180, maxWidth: .infinity)
                        Divider()
                        graphics.frame(minWidth: 200, maxWidth: .infinity)
                        Divider()
                        // As many strips as there are inputs, up to three before it scrolls,
                        // or two when the window is narrow.
                        let strips = desk.audioChannels.isEmpty ? 2 : min(3, desk.audioChannels.count)
                        mixer.frame(minWidth: 74 + CGFloat(min(2, strips)) * 64, maxWidth: 74 + CGFloat(strips) * 64)
                        Divider()
                        DirectorPanel(desk: desk) { sheet = .director }
                            .frame(minWidth: 270, idealWidth: 310, maxWidth: 350)
                    }
                    .clipShape(.rect(cornerRadius: DeskMetrics.panelRadius))
                    .glassEffect(.regular, in: .rect(cornerRadius: DeskMetrics.panelRadius))
                    .frame(minHeight: 270, maxHeight: .infinity)
                }
                .padding(.horizontal, DeskMetrics.margin)
                .padding(.top, 6).padding(.bottom, DeskMetrics.margin)
                .frame(minWidth: 1100, minHeight: 720)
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
                            desk.removeGraphic(item.id)
                        }
                    }
                    Button("Cancel", role: .cancel) {}
                }
            }
        }
        .onAppear {
            desk.document.broadcastDesk = desk
            desk.open()
            if DeskWelcomeStep.shouldPresent(for: desk) { sheet = .welcome }
        }
        .onChange(of: desk.announced?.id) { _, id in if id != nil { showingAudience = true } }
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
        ToolbarItem(placement: .primaryAction) {
            Button("Audience", systemImage: "qrcode") { showingAudience.toggle() }
                .help("Votes and pages for your audience")
                .accessibilityIdentifier("broadcast.audience")
                .popover(isPresented: $showingAudience, arrowEdge: .bottom) {
                    LiveAppList(desk: desk) {
                        showingAudience = false
                        sheet = .newApp
                    }.frame(width: 380, height: 600)
                }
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
        VStack(spacing: DeskMetrics.gap) {
            HStack(spacing: DeskMetrics.gap) {
                monitor(program: false)
                monitor(program: true)
            }
            // Two halves, so each control lines up with the monitor it changes.
            HStack(spacing: DeskMetrics.gap) {
                SelectionBar(desk: desk) { sheet = .layer($0) }
                    .font(.callout).controlSize(.small)
                    .frame(maxWidth: .infinity, alignment: .leading)
                takeButton.frame(maxWidth: .infinity, alignment: .trailing)
            }
            .frame(height: 32)
        }
    }

    private var takeButton: some View {
        Button { desk.take() } label: {
            Label("Take Scene", systemImage: "arrow.right")
                .fontWeight(.semibold).padding(.horizontal, 10)
        }
        .buttonStyle(.glassProminent)
        .buttonBorderShape(.capsule)
        .controlSize(.large)
        .disabled(!desk.canTake)
        .keyboardShortcut(.return, modifiers: .command)
        .help("Replace Program with Preview (⌘Return)")
        .accessibilityLabel("Take Scene")
        .accessibilityIdentifier("broadcast.take")
    }

    /// The picture format, or the first thing that is wrong with a source.
    @ViewBuilder private var status: some View {
        if let issue = desk.issues.first(where: { _, value in !value.hasPrefix("Preparing") }) {
            Label(issue.value, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                .font(.callout).lineLimit(1).help(issue.value)
            Button("Retry") { desk.retry() }.controlSize(.small).buttonBorderShape(.capsule)
        } else {
            Text("1280 × 720   ·   30 fps").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
    }

    private func monitor(program: Bool) -> some View {
        let name = program ? desk.show.lastCut?.name : desk.edited.name
        let shape = RoundedRectangle(cornerRadius: DeskMetrics.monitorRadius)
        let onAir = program && desk.outputs.isActive
        return VStack(spacing: 6) {
            HStack(spacing: 8) {
                Text(program ? (desk.outputs.streamStatus == "Live" ? "ON AIR" : "PROGRAM") : "PREVIEW")
                    .font(.caption2.weight(.bold)).tracking(0.8)
                    .foregroundStyle(onAir ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                    .padding(.horizontal, 8).frame(height: 18)
                    .background(onAir ? AnyShapeStyle(.red) : AnyShapeStyle(.primary.opacity(0.12)), in: .rect(cornerRadius: 5))
                Text(name ?? "No scene").font(.callout.weight(.medium)).lineLimit(1)
                Spacer(minLength: 0)
                if !program && desk.show.lastCut?.id == desk.selection && desk.program != desk.preview {
                    Text("Unpublished edits").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                if !program && !desk.previewGraphics.isEmpty {
                    Button("Clear Preview") { desk.hidePreview() }
                        .controlSize(.small).buttonBorderShape(.capsule).help("Hide every graphic in Preview")
                }
                if program { status }
            }
            .frame(height: DeskMetrics.tallyHeight)
            Color.black.aspectRatio(16 / 9, contentMode: .fit)
                .overlay {
                    if desk.hasPictures, name != nil, program || !desk.edited.sources.isEmpty || !desk.previewGraphics.isEmpty || desk.sketch?.isVisible == true {
                        MonitorPicture(desk: desk, program: program)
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
                .overlay {
                    shape.strokeBorder(onAir ? AnyShapeStyle(.red) : AnyShapeStyle(.primary.opacity(0.12)), lineWidth: onAir ? 2 : 1)
                        .allowsHitTesting(false)
                }
                .overlay {
                    // Outside the clip, so the edge of the monitor can't hide a resize handle.
                    if !program, desk.running { PlacementCanvas(desk: desk) }
                }
                .overlay(alignment: .bottom) { if !program { progress } }
                .frame(maxWidth: .infinity)
        }
    }

    /// Work on a graphic is reported where the graphic appears.
    @ViewBuilder private var progress: some View {
        let manual = desk.preparing != nil
        if manual || desk.director.rendering {
            let phase = manual ? desk.preparationProgress ?? desk.preparing : desk.directorProgress
            HStack(spacing: 10) {
                if desk.sketch?.isVisible == true { Image(systemName: "pencil.and.scribble").symbolEffect(.pulse).foregroundStyle(.tint) }
                else { ProgressView().controlSize(.small) }
                Text(phase ?? String(localized: "Preparing graphic…")).monospacedDigit().lineLimit(1)
                Button("Cancel") {
                    if manual { desk.cancelPreparation() }
                    else { desk.director.cancelRender() }
                }
                .controlSize(.small).buttonBorderShape(.capsule)
            }
            .font(.callout)
            .padding(.leading, 14).padding(.trailing, 8).frame(height: 36)
            .glassEffect(.regular, in: .capsule)
            .padding(12)
            .accessibilityElement(children: .contain).accessibilityIdentifier("broadcast.progress")
        }
    }

    private var mixer: some View {
        DeskPanel(title: "Audio") {
            add("Audio") { sheet = .audio }
        } content: {
            AudioMixer(desk: desk) { sheet = .audio } actions: { source in
                if desk.edited.sources.contains(where: { $0.id == source.id }) { sourceActions(source) }
            }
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
        let pictures = desk.edited.sources.filter { !$0.kind.isAudio }
        let selected = pictures.first { $0.id == desk.selectedSource }
        return DeskPanel(title: "Sources") {
            more { if let selected { sourceActions(selected) } }.disabled(selected == nil)
            add("Sources") { sheet = .source(nil) }
        } content: {
            if pictures.isEmpty {
                empty("Add a source", "plus.rectangle.on.rectangle") { sheet = .source(nil) }
            } else {
                rows {
                    ForEach(pictures.reversed()) { layer in
                        HStack(spacing: 8) {
                            Button { desk.chooseLayer(layer.id) } label: {
                                HStack(spacing: 9) {
                                    Image(systemName: layer.kind.icon).foregroundStyle(.secondary).frame(width: 18)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(layer.name).lineLimit(1)
                                        if let issue = desk.issues[layer.id] {
                                            Text(issue).foregroundStyle(.orange).font(.caption).lineLimit(2).help(issue)
                                        } else {
                                            Text(verbatim: layer.sizeSummary)
                                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer(minLength: 0)
                                }.contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            icon("Edit source", "slider.horizontal.3") { desk.chooseLayer(layer.id); sheet = .layer(layer) }
                            icon("Toggle source", layer.isVisible ? "eye" : "eye.slash") {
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
        if layer.kind == .motion {
            Button("Edit Design…", systemImage: "pencil.and.outline") { pick(); sheet = .design(layer) }
        } else if layer.kind != .group {
            Button("Replace…", systemImage: "arrow.triangle.2.circlepath") { pick(); sheet = .source(layer) }
        }
        if layer.kind.isAudio {
            Button("Rename", systemImage: "pencil") { sheet = .layer(layer) }
        } else {
            let pictures = desk.edited.sources.filter { !$0.kind.isAudio }
            Button("Edit Layer", systemImage: "slider.horizontal.3") { pick(); sheet = .layer(layer) }
            Divider()
            Button("Move forward", systemImage: "chevron.up") { pick(); desk.moveSource(1) }
                .disabled(layer.id == pictures.last?.id)
            Button("Move backward", systemImage: "chevron.down") { pick(); desk.moveSource(-1) }
                .disabled(layer.id == pictures.first?.id)
        }
        Divider()
        Button("Remove source", systemImage: "trash", role: .destructive) { pick(); removal = .source(layer) }
    }

    private var graphics: some View {
        DeskPanel(title: "Staged Graphics") {
            if desk.director.rendering { ProgressView().controlSize(.small) }
            more {
                Button("Combine Graphics…", systemImage: "square.stack.3d.up") { sheet = .combine }
                    .disabled(desk.show.staged.count < 2)
                Button("Clear Preview", systemImage: "eye.slash") { desk.hidePreview() }.disabled(desk.previewGraphics.isEmpty)
            }
            add("Staged Graphics") { sheet = .graphic }
        } content: {
            if desk.show.staged.isEmpty {
                empty("Prepare a graphic", "text.rectangle") { sheet = .graphic }
            } else {
                List {
                    ForEach(desk.show.staged.reversed()) { item in
                        graphicRow(item)
                            .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0))
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                    }.onMove(perform: desk.moveGraphics)
                }
                .listStyle(.plain).scrollContentBackground(.hidden)
                .contentMargins(.vertical, 6, for: .scrollContent)
                .accessibilityIdentifier("broadcast.graphic.layers")
            }
        }
    }

    private func graphicRow(_ item: BroadcastSource) -> some View {
        let visible = desk.isPreviewing(item.id)
        let selected = desk.selectedSource == item.id
        return HStack(spacing: 8) {
            Button { desk.setPreview(item.id, visible: !visible) } label: {
                Image(systemName: visible ? "eye.fill" : "eye.slash")
                    .foregroundStyle(visible ? .primary : .secondary)
                    .frame(width: 24, height: 30).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(visible ? "Hide Preview" : "Preview")
            .accessibilityValue(item.name)
            .accessibilityIdentifier("broadcast.graphic.preview")
            .help(visible ? "Hide Preview" : "Preview")
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Image(systemName: item.kind.icon).font(.caption).foregroundStyle(.secondary)
                    Text(item.name).lineLimit(1).truncationMode(.middle)
                }
                if let issue = desk.issues[item.id] {
                    Text(issue).foregroundStyle(.orange).font(.caption).lineLimit(1).help(issue)
                } else {
                    ViewThatFits(in: .horizontal) {
                        Text(verbatim: item.sizeSummary).fixedSize()
                        Text(verbatim: item.appearanceSummary)
                    }
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .foregroundStyle(visible ? .primary : .secondary)
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { desk.chooseLayer(item.id); sheet = .layer(item) }
            .onTapGesture { desk.chooseLayer(item.id) }
            .accessibilityElement(children: .combine)
            .accessibilityAction { desk.chooseLayer(item.id) }
            .help("\(item.name)\n\(item.transformSummary)")
            more { graphicActions(item) }
            Image(systemName: "line.3.horizontal").font(.caption).foregroundStyle(.tertiary)
                .help("Drag to reorder layers")
        }
        .padding(.horizontal, 8).padding(.vertical, 7)
        .background(selected ? Color.accentColor.opacity(0.2) : .clear, in: .rect(cornerRadius: DeskMetrics.rowRadius))
        .contentShape(Rectangle())
        .contextMenu { graphicActions(item) }
    }

    @ViewBuilder private func graphicActions(_ item: BroadcastSource) -> some View {
        let drawn = item.nested.filter { $0.kind == .motion }
        if drawn.count == 1 {
            Button("Edit Design…", systemImage: "pencil.and.outline") { sheet = .design(drawn[0]) }
        } else if !drawn.isEmpty {
            Menu("Edit Design…", systemImage: "pencil.and.outline") {
                ForEach(drawn) { part in Button(part.name) { sheet = .design(part) } }
            }
        }
        if item.kind == .motion {
            Button("Change with Agent…", systemImage: "sparkles") { sheet = .redraw(item) }
                .disabled(desk.director.agent?.canDraw != true || desk.preparing != nil)
        }
        Button("Edit Layer", systemImage: "slider.horizontal.3") { sheet = .layer(item) }
        Divider()
        Button("Add to Scene", systemImage: "rectangle.stack.badge.plus") { desk.addToScene(item) }
        if item.kind == .group {
            Button("Separate", systemImage: "square.stack.3d.up.slash") { desk.separate(item.id) }
        } else {
            Button("Combine Graphics…", systemImage: "square.stack.3d.up") { sheet = .combine }
                .disabled(desk.show.staged.count < 2)
        }
        Divider()
        Button("Remove graphic", systemImage: "trash", role: .destructive) { removal = .graphic(item) }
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

/// The only view of the desk that changes with every frame.
private struct MonitorPicture: View {
    let desk: BroadcastDesk
    let program: Bool

    var body: some View {
        if let image = program ? desk.programImage : desk.editImage {
            Image(decorative: image, scale: 1).resizable()
        }
    }
}
