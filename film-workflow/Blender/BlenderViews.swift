import AppKit
import SwiftData
import SwiftUI
import VideoEditorCore

struct BlenderHost: ViewModifier {
    @Bindable var workspace: BlenderWorkspace
    let editing: BlenderEditing
    let assets: [ImportedAsset]
    @State private var resume: BlenderWorkspace.Request?

    func body(content: Content) -> some View {
        content
            .environment(workspace)
            .task(id: assets.map(\.id)) { await workspace.observe(assets) }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                if assets.contains(where: \.isBlender) { BlenderInstallationService.shared.refresh() }
            }
            .sheet(item: $workspace.setup, onDismiss: {
                if let resume { workspace.perform(resume.action, on: resume.asset, editing: editing) }
                resume = nil
            }) { request in
                BlenderSetupView { resume = request }
            }
            .sheet(isPresented: $workspace.progressVisible) {
                BlenderProgressSheet(workspace: workspace)
            }
            .overlay(alignment: .bottomTrailing) {
                if let job = workspace.job, !workspace.progressVisible {
                    Button { workspace.progressVisible = true } label: {
                        HStack {
                            ProgressView(value: job.progress?.fraction ?? 0).frame(width: 80)
                            Text("3D · \(Int((job.progress?.fraction ?? 0) * 100))%").monospacedDigit()
                        }.padding(8)
                    }.buttonStyle(.glass).padding()
                }
            }
            .alert("3D film source missing", isPresented: Binding(
                get: { workspace.missing != nil }, set: { if !$0 { workspace.missing = nil } }
            ), presenting: workspace.missing) { request in
                Button("Relink…") { workspace.relink(request.asset, then: request.action) }
                Button("Cancel", role: .cancel) {}
            } message: { request in
                Text("Locate the original scene for “\(request.asset.name)”. Existing footage will stay available.")
            }
            .alert("3D Film", isPresented: Binding(
                get: { workspace.error != nil && !workspace.progressVisible }, set: { if !$0 { workspace.error = nil } }
            )) {
                if let retry = workspace.retry {
                    Button("Retry Render") { workspace.perform(retry.action, on: retry.asset, editing: editing) }
                }
                Button("OK", role: .cancel) {}
            } message: { Text(workspace.error ?? "") }
    }
}

struct BlenderBadge: View {
    var body: some View {
        Label("3D", systemImage: "cube.fill")
            .font(.system(size: 10, weight: .semibold))
            .padding(.horizontal, 6).padding(.vertical, 3)
            .foregroundStyle(.black)
            .background(.orange, in: RoundedRectangle(cornerRadius: 5))
            .fixedSize()
    }
}

/// A draft thumbnail is not playable footage. Keep the viewer informative
/// until the first movie is ready, including on machines without Blender.
struct BlenderScenePreview: View {
    let asset: ImportedAsset
    let workspace: BlenderWorkspace

    var body: some View {
        ZStack {
            Color.black
            if let thumbnail = asset.thumbnailURL, let image = NSImage(contentsOf: thumbnail) {
                Image(nsImage: image).resizable().scaledToFit()
                    .overlay(alignment: .bottom) {
                        Label("Draft Preview", systemImage: "cube")
                            .font(.caption.weight(.medium)).foregroundStyle(.white)
                            .padding(8).background(.black.opacity(0.65), in: Capsule()).padding()
                    }
            } else {
                let status = workspace.status(asset)
                ContentUnavailableView {
                    Label(status, systemImage: "cube")
                } description: {
                    Text("Double-click the footage to edit the scene. Render it to add it to a sequence.")
                }.colorScheme(.dark)
            }
        }
    }
}

struct BlenderClipActions: View {
    let asset: ImportedAsset
    let workspace: BlenderWorkspace
    let edit: () -> Void
    var body: some View {
        HStack {
            BlenderBadge()
            Spacer()
            Button("Edit 3D Scene", systemImage: "cube", action: edit)
            if asset.isBlender {
                Button("Open in Blender", systemImage: "arrow.up.forward.app") { workspace.perform(.open, on: asset) }
                    .labelStyle(.iconOnly).help("Open in Blender")
                    .accessibilityIdentifier("blender.clip.open")
            }
        }.padding(12)
        Divider()
    }
}

struct BlenderInspector: View {
    let asset: ImportedAsset
    let context: InspectorContext
    private struct SettingsDraft: Identifiable {
        let id = UUID()
        let original: BlenderLink
    }
    @State private var editing: SettingsDraft?
    @State private var confirmSeparate = false
    @State private var showDetails = false
    private var workspace: BlenderWorkspace { context.document.blender }

    private var sceneStatus: some View {
        let status = workspace.status(asset)
        return HStack {
            BlenderBadge()
            Spacer()
            Text(status)
                .font(.callout.weight(.medium))
                .foregroundStyle(status == "Ready" ? Color.secondary : Color.orange)
                .accessibilityIdentifier("blender.status")
        }
    }

    private var editButton: some View {
        Button("Edit 3D Scene", systemImage: "cube") {
            let clip = context.state.selectedClipID.flatMap { context.sequence?.timeline.clip(id: $0) }
            context.state.blenderEditing.open(asset, in: context.state, clip: clip)
        }
        .accessibilityIdentifier("blender.file.edit")
    }

    private var renderButton: some View {
        let active = workspace.job?.asset.id == asset.id
        let title = active ? "Show Progress" : (asset.blenderLink?.failure != nil ? "Retry Render" : asset.canDrag ? "Render Again" : "Render")
        return Button {
            workspace.perform(.render, on: asset, editing: context.state.blenderEditing)
        } label: {
            Label(title, systemImage: active ? "chart.bar" : "film")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent).controlSize(.large).padding(12)
        .disabled(workspace.inspecting == asset.id)
        .accessibilityIdentifier("blender.render")
    }

    private var realitySettings: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                sceneStatus
                Text(asset.name).font(.headline).lineLimit(2)
                editButton
                Divider()
                LabeledContent("Engine", value: "RealityKit")
                LabeledContent("Resolution", value: "\(asset.width) × \(asset.height)")
                if let fps = asset.realityFrameRate {
                    LabeledContent("Frame Rate", value: "\(fps) fps")
                }
                LabeledContent("Duration", value: "\(asset.durationSeconds.formatted()) s")
                if asset.canDrag, let url = asset.resolveURL() {
                    Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    if asset.realityNeedsRender {
                        Text("Preview and export use the last successful render.").font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Text("Render the scene to add it to a sequence.").font(.caption).foregroundStyle(.secondary)
                }
            }.padding(16)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if asset.isRealityFilm {
                realitySettings
                Divider()
                renderButton
            } else if let link = asset.blenderLink {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        sceneStatus
                        let path = asset.blenderSourceURL()?.path ?? asset.originalPath
                        Text(link.managedSource == nil ? (path as NSString).lastPathComponent : asset.name + ".blend").font(.headline)
                            .lineLimit(1).truncationMode(.middle).help(path)
                        HStack {
                            editButton
                            Button("Open in Blender", systemImage: "arrow.up.forward.app") { workspace.perform(.open, on: asset) }
                                .labelStyle(.iconOnly).help("Open in Blender")
                                .accessibilityIdentifier("blender.file.open")
                            Spacer()
                            Menu {
                                Button("Open in Blender", systemImage: "arrow.up.forward.app") { workspace.perform(.open, on: asset) }
                                Button("Reveal in Finder") {
                                    if let url = asset.blenderSourceURL() {
                                        NSWorkspace.shared.activateFileViewerSelecting([url])
                                    }
                                }.disabled(asset.blenderSourceURL() == nil)
                                Button("Relink…") { workspace.relink(asset) }
                                Button("Read Scene Again") { workspace.perform(.inspect, on: asset) }
                                    .disabled(workspace.inspecting != nil || workspace.job != nil)
                            } label: { Image(systemName: "ellipsis.circle") }
                                .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Scene actions")
                        }
                        if link.managedSource == nil {
                            Text("Saving 3D edits creates a copy in this film and keeps the original file unchanged.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if workspace.sourceStates[asset.id] == .missing {
                            Button("Relink…") { workspace.relink(asset) }
                        } else if BlenderInstallationService.shared.installation == nil {
                            Button("Set Up Blender…", systemImage: "arrow.down.circle") {
                                workspace.perform(.inspect, on: asset)
                            }
                            Text("Download Blender or choose an existing installation.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Divider()
                        if let scene = link.scene {
                            LabeledContent("Scene", value: scene.name)
                            LabeledContent("Frames", value: "\(scene.first)–\(scene.last) · Step \(scene.step)")
                            LabeledContent("Resolution", value: "\(scene.width) × \(scene.height)")
                            LabeledContent("Frame Rate", value: "\((scene.fps / Double(max(1, scene.step))).formatted(.number.precision(.fractionLength(0...3)))) fps")
                            LabeledContent("Codec", value: link.transparent ? "ProRes 4444 · Alpha" : "ProRes 422")
                        } else if workspace.inspecting == asset.id {
                            ProgressView("Reading scene…").controlSize(.small)
                        }
                        if !link.scenes.isEmpty {
                            Button("Render Settings…", systemImage: "slider.horizontal.3") {
                                editing = SettingsDraft(original: link)
                            }.disabled(workspace.job?.asset.id == asset.id || workspace.inspecting == asset.id)
                        }
                        if let failure = link.failure {
                            Label(BlenderWorkspace.summary(failure), systemImage: "exclamationmark.triangle")
                                .textSelection(.enabled).font(.caption).fixedSize(horizontal: false, vertical: true)
                            if failure.count > 360 {
                                Button("Show Details…") { showDetails = true }
                                    .sheet(isPresented: $showDetails) {
                                        NavigationStack {
                                            ScrollView {
                                                Text(failure).font(.system(.caption, design: .monospaced))
                                                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding()
                                            }
                                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                                            .navigationTitle("3D Film Details")
                                            .toolbar {
                                                ToolbarItem(placement: .confirmationAction) {
                                                    Button("Done") { showDetails = false }
                                                }
                                            }
                                        }.frame(width: 560, height: 400)
                                    }
                            }
                        }
                        if link.incompatible, let movie = link.movie {
                            Button("Restore Previous Settings") {
                                var restored = link
                                restored.override = movie.scene
                                restored.selected = movie.scene.name
                                restored.transparent = movie.transparent
                                workspace.save(restored, for: asset)
                            }
                            Button("Import as Separate Asset…") { confirmSeparate = true }
                        }
                        if link.movie != nil && asset.canDrag && (link.needsRender || workspace.status(asset) != "Ready") {
                            Text("Preview and export use the last successful render.").font(.caption).foregroundStyle(.secondary)
                        }
                        Divider()
                        BlenderLanguages(asset: asset, link: link, workspace: workspace) {
                            context.state.openTranslationSheet(for: .blender(asset.id))
                        }
                    }.padding(16)
                }
                Divider()
                renderButton
            } else {
                ContentUnavailableView("Unreadable 3D Film Link", systemImage: "exclamationmark.triangle")
            }
        }
        .sheet(item: $editing) { draft in
            BlenderRenderSettings(link: draft.original) { settings in
                guard asset.blenderLink?.withoutLanguages == draft.original.withoutLanguages else {
                    workspace.error = "The scene changed. Review the latest settings."
                    return
                }
                workspace.save(settings, for: asset)
            }
        }
        .confirmationDialog("Render the new timing as a separate asset?", isPresented: $confirmSeparate) {
            Button("Import and Render") { workspace.importSeparately(asset, state: context.state) }
        } message: { Text("Existing clips will continue to use “\(asset.name)”.") }
    }
}

/// Each language replaces the film's text objects and renders its own movie.
private struct BlenderLanguages: View {
    let asset: ImportedAsset
    let link: BlenderLink
    let workspace: BlenderWorkspace
    let addLanguage: () -> Void
    @Environment(\.modelContext) private var modelContext
    @State private var removing: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Languages").font(.headline)
                Spacer()
                Button("Add Language…", systemImage: "globe", action: addLanguage)
                    .accessibilityIdentifier("blender.language.add")
            }
            if link.languages.isEmpty {
                Text("Translate the text objects in this film. Each language renders its own movie, and sequences in that language use it.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(link.languages, id: \.self) { code in
                let status = workspace.status(asset, language: code)
                HStack {
                    Text(CaptionTranslationAvailability.displayName(code))
                    if link.activeLanguage == code {
                        Image(systemName: "eye").foregroundStyle(.secondary).help("Shown in the library")
                    }
                    Spacer()
                    Text(status).font(.caption.weight(.medium))
                        .foregroundStyle(status == "Ready" ? Color.secondary : Color.orange)
                    Menu {
                        Button("Show in Library", systemImage: "eye") { setActive(code) }
                            .disabled(link.activeLanguage == code)
                        Button("Render Again", systemImage: "film") { workspace.renderLanguage(code, of: asset) }
                            .disabled(workspace.job?.asset.id == asset.id || link.movie == nil)
                        Divider()
                        Button("Remove…", systemImage: "trash", role: .destructive) { removing = code }
                    } label: { Image(systemName: "ellipsis.circle") }
                        .menuStyle(.borderlessButton).fixedSize()
                        .accessibilityLabel("Language actions")
                }
                if let failure = link.translation(code)?.failure {
                    Text(BlenderWorkspace.summary(failure)).font(.caption).foregroundStyle(.secondary)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .confirmationDialog("Remove this language and its render?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), titleVisibility: .visible, presenting: removing) { code in
            Button("Remove \(CaptionTranslationAvailability.displayName(code))", role: .destructive) { remove(code) }
        }
    }

    private func setActive(_ code: String) {
        guard var current = asset.blenderLink else { return }
        current.activeLanguage = code
        save(current)
    }

    private func remove(_ code: String) {
        guard var current = asset.blenderLink else { return }
        current.removeTranslation(code)
        save(current)
    }

    private func save(_ current: BlenderLink) {
        do {
            try asset.setBlenderLink(current)
            asset.updatedAt = Date()
            try modelContext.save()
        } catch { workspace.error = error.localizedDescription }
    }
}

private struct BlenderRenderSettings: View {
    @State private var link: BlenderLink
    @State private var scene: BlenderScene
    @State private var custom: Bool
    @Environment(\.dismiss) private var dismiss
    let save: (BlenderLink) -> Void

    init(link: BlenderLink, save: @escaping (BlenderLink) -> Void) {
        _link = State(initialValue: link)
        _scene = State(initialValue: link.scene ?? link.scenes[0])
        _custom = State(initialValue: link.override != nil)
        self.save = save
    }

    var body: some View {
        NavigationStack {
            Form {
                Picker("Scene", selection: Binding(get: { scene.name }, set: { name in
                    if let value = link.scenes.first(where: { $0.name == name }) { scene = value; custom = false }
                })) {
                    ForEach(link.scenes, id: \.name) { Text($0.name).tag($0.name) }
                }
                Toggle("Override saved range and resolution", isOn: $custom)
                    .onChange(of: custom) { if !custom, let saved = link.scenes.first(where: { $0.name == scene.name }) { scene = saved } }
                Section("Frame Range") {
                    number("First frame", $scene.first)
                    number("Last frame", $scene.last)
                    number("Frame step", $scene.step)
                }.disabled(!custom)
                Section("Resolution") {
                    number("Width", $scene.width)
                    number("Height", $scene.height)
                }.disabled(!custom)
                Toggle("Transparent background · ProRes 4444", isOn: $link.transparent)
            }
            .formStyle(.grouped)
            .navigationTitle("3D Render Settings")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        link.selected = scene.name
                        link.override = custom ? scene : nil
                        save(link)
                        dismiss()
                    }.disabled((try? scene.validate()) == nil || !link.scenes.contains { $0.name == scene.name })
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }.frame(width: 435, height: 520)
    }

    private func number(_ label: String, _ value: Binding<Int>) -> some View {
        TextField(label, value: value, format: .number.grouping(.never)).multilineTextAlignment(.trailing)
    }
}

private struct BlenderProgressSheet: View {
    @Bindable var workspace: BlenderWorkspace
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let job = workspace.job {
                let progress = job.progress
                let fraction = progress?.fraction ?? 0
                HStack {
                    BlenderBadge()
                    Text(job.asset.name).font(.headline).lineLimit(1)
                    Spacer()
                    Text(progress?.stage ?? "Preparing").foregroundStyle(.secondary)
                }
                ZStack {
                    RoundedRectangle(cornerRadius: 8).fill(.black)
                    if let image = job.preview {
                        Image(nsImage: image).resizable().scaledToFit()
                    } else { ProgressView().controlSize(.small).colorScheme(.dark) }
                }.frame(height: 270).clipShape(RoundedRectangle(cornerRadius: 8))
                VStack(spacing: 8) {
                    HStack {
                        if let total = progress?.total ?? job.asset.blenderLink?.scene?.frameCount {
                            Text("Frame \(progress?.frame ?? 0) of \(total)")
                        }
                        Spacer()
                        Text(fraction, format: .percent.precision(.fractionLength(1))).bold()
                    }
                    ProgressView(value: fraction)
                    TimelineView(.periodic(from: job.start, by: 1)) { tick in
                        let seconds = max(0, tick.date.timeIntervalSince(job.start))
                        HStack {
                            Text("Elapsed \(time(seconds))")
                            Spacer()
                            if fraction > 0, fraction < 1 { Text("About \(time(seconds * (1 - fraction) / fraction)) left") }
                        }.foregroundStyle(.secondary).font(.caption)
                    }
                }.monospacedDigit()
                HStack {
                    Button("Cancel Render", role: .destructive) { workspace.cancel() }
                    Spacer()
                    Button("Run in Background") { workspace.progressVisible = false }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20).frame(width: 520, height: 465)
        .interactiveDismissDisabled()
    }

    private func time(_ value: Double) -> String {
        Duration.seconds(value).formatted(.time(pattern: .minuteSecond))
    }
}
