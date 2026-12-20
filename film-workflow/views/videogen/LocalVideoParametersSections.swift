import SwiftUI
import UniformTypeIdentifiers

/// The Video inspector's settings when generating on this Mac. Reads and
/// writes only the project's `local*` fields; cloud settings are untouched.
struct LocalVideoParametersSections: View {
    @Bindable var project: VideoGenProject
    @State private var manager = LocalVideoModelManager.shared
    @Environment(\.projectStorage) private var storage
    @State private var choosingMotion = false
    @State private var choosingImage = false
    @State private var inputError: String?
    @State private var showModelManager = false

    private var model: LocalVideoModelDescriptor { LocalVideoModelCatalog.resolved(id: project.localModelID) }

    private var missingModel: Bool { !project.localModelID.isEmpty && model.id != project.localModelID }

    var body: some View {
        Group {
            Section {
                TextEditor(text: $project.prompt)
                    .frame(minHeight: 80)
                    .font(.body)
            } header: {
                Text("Prompt")
            }

            Section {
                Picker("Model", selection: Binding(
                    get: { project.localModelID.isEmpty ? model.id : project.localModelID },
                    set: {
                        project.localModelID = $0
                        project.localSampleSteps = model.defaultSteps
                        LocalVideoSettings.clamp(project)
                        project.updatedAt = Date()
                    }
                )) {
                    if missingModel { Text("Model unavailable").tag(project.localModelID) }
                    ForEach(LocalVideoModelCatalog.all) { Text($0.displayName).tag($0.id) }
                }
                if missingModel {
                    Button("Manage Models…") { showModelManager = true }
                } else {
                    LocalModelCard(model: model, manager: manager) { showModelManager = true }
                }
            } header: {
                Text("Local Model")
            }

            if let runtime = model.pythonRuntime, runtime.acceptsImage {
                Section("Source Media") {
                    source(runtime.requiresImage ? "Reference image" : "First frame (optional)", path: project.localImagePath, motion: false) {
                        choosingImage = true
                    }
                    if runtime.needsMotion {
                        source("Driving video", path: project.localMotionPath, motion: true) { choosingMotion = true }
                    }
                }
            }
            if !missingModel, manager.readyInstallation(for: model) != nil {
                settingsSection
            }
        }
        .onAppear { LocalVideoSettings.clamp(project) }
        .fileImporter(isPresented: $choosingImage, allowedContentTypes: [.jpeg, .png]) { addInput($0, motion: false) }
        .fileImporter(isPresented: $choosingMotion, allowedContentTypes: [.movie]) { addInput($0, motion: true) }
        .alert("Couldn’t Import Media", isPresented: Binding(get: { inputError != nil }, set: { if !$0 { inputError = nil } })) {
            Button("OK") {}
        } message: { Text(inputError ?? "") }
        .sheet(isPresented: $showModelManager) {
            LocalModelManagerView(focusedModelID: model.id)
        }
    }

    private func source(_ title: LocalizedStringKey, path: String?, motion: Bool, choose: @escaping () -> Void) -> some View {
        LabeledContent(title) {
            if let selected = path {
                Button("Replace…", action: choose).help(selected)
                Button { try? project.replaceLocalInput(with: nil, motion: motion, storage: storage) } label: { Image(systemName: "xmark.circle") }.help("Clear selection")
            } else {
                Button("Choose…", action: choose)
            }
        }
    }

    private func addInput(_ result: Result<URL, Error>, motion: Bool) {
        do {
            let url = try result.get()
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            try project.replaceLocalInput(with: url, motion: motion, storage: storage)
        } catch { inputError = error.localizedDescription }
    }

    @ViewBuilder
    private var settingsSection: some View {
        let preset = LocalVideoSettings.preset(for: project)
        Section {
            if model.pythonRuntime?.needsMotion == true {
                LabeledContent("Target area", value: preset.resolutionLabel)
            } else {
                LabeledContent("Resolution", value: preset.resolutionLabel)
            }
            Picker(model.pythonRuntime?.needsMotion == true ? "Frames" : "Duration", selection: Binding(
                get: { preset.id },
                set: { project.localPresetID = $0; project.updatedAt = Date() }
            )) {
                ForEach(model.presets) { value in
                    Text(model.pythonRuntime?.needsMotion == true ? String(value.frames) : value.displayName).tag(value.id)
                }
            }
            Stepper(value: Binding(
                get: { project.localSampleSteps },
                set: { project.localSampleSteps = $0; project.updatedAt = Date() }
            ), in: model.stepRange, step: 5) {
                LabeledContent("Steps", value: "\(project.localSampleSteps)")
            }
            Toggle("Use a fixed seed", isOn: $project.localUseSeed)
            if project.localUseSeed {
                LabeledContent("Seed") {
                    TextField("Seed", value: $project.localSeed, format: .number.grouping(.never))
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 120)
                }
            }
        } header: {
            Text("Video Parameters")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if model.pythonRuntime?.needsMotion == true {
                    Text("Uses the first frames of the driving video at its rounded frame rate. Output follows the image aspect ratio and has no sound.")
                } else {
                    Text("Silent, \(preset.fps) fps. Rendering runs on this Mac and can take a long time; fewer steps are faster but less detailed.")
                }
                if !preset.isBenchmarked {
                    Text("This preset has not been benchmarked on Mac hardware yet.")
                        .foregroundStyle(.orange)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }
}

/// Compatibility, memory, storage and install status for one model, with the
/// action that moves it towards Ready.
struct LocalModelCard: View {
    let model: LocalVideoModelDescriptor
    let manager: LocalVideoModelManager
    var onManage: () -> Void
    @State private var setup = false
    @State private var showHuggingFace = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.displayName).font(.headline)
                    Text(model.summary).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                statusBadge
            }

            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 3) {
                GridRow {
                    Text("Download").foregroundStyle(.secondary)
                    Text(ByteCountFormatter.string(fromByteCount: model.downloadSize, countStyle: .file))
                }
                GridRow {
                    Text("Storage").foregroundStyle(.secondary)
                    Text(String(localized: "\(ByteCountFormatter.string(fromByteCount: model.requiredStorage, countStyle: .file)) · \(ByteCountFormatter.string(fromByteCount: manager.availableDiskBytes(), countStyle: .file)) free"))
                }
                GridRow {
                    Text("Memory").foregroundStyle(.secondary)
                    Text(String(localized: "\(model.recommendedMemoryGB) GB recommended · this Mac has \(manager.hardware.physicalMemoryGB) GB"))
                }
            }
            .font(.caption)

            if let issue = manager.compatibilityIssue(for: model) {
                Label(issue, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else if model.pythonRuntime == nil && !MLXVideoRenderer.isWorkerBundled {
                Label("This build does not include the MLX worker, so models can be installed but not used yet.",
                      systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            HStack {
                Button {
                    showHuggingFace = true
                } label: {
                    Label("Hugging Face", systemImage: "plus")
                }
                .help("Add from Hugging Face")
                Spacer()
                actionButton
            }
        }
        .padding(.vertical, 4)
        .sheet(isPresented: $setup) { VideoRuntimeSetupSheet(model: model, manager: manager) }
        .sheet(isPresented: $showHuggingFace) {
            HuggingFaceBrowser(manager: manager)
        }
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch manager.phase(for: model) {
        case .ready where manager.setupRequired(model):
            Text(manager.configuringID == model.id ? "Setting up…" : "Downloaded").font(.caption)
        case .ready: Label("Ready", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.caption)
        case .downloading(let p): Text("\(Int(p.fraction * 100))%").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        case .paused: Label("Paused", systemImage: "pause.circle").foregroundStyle(.secondary).font(.caption)
        case .verifying: Label("Verifying", systemImage: "checkmark.shield").foregroundStyle(.secondary).font(.caption)
        case .damaged: Label("Needs Repair", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.caption)
        case .failed: Label("Failed", systemImage: "xmark.octagon.fill").foregroundStyle(.red).font(.caption)
        case .notInstalled: Text("Not installed").font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var actionButton: some View {
        switch manager.phase(for: model) {
        case .notInstalled, .failed:
            Button("Download") {
                manager.install(model)
                onManage()
            }
            .disabled(manager.compatibilityIssue(for: model) != nil)
        case .damaged:
            if model.id.hasPrefix("local-") {
                Button("Manage Models…", action: onManage)
            } else {
                Button("Repair") { manager.install(model); onManage() }
            }
        case .paused:
            Button("Resume Download") { manager.install(model); onManage() }
        case .downloading, .verifying:
            Button("Show Progress", action: onManage)
        case .ready where manager.setupRequired(model):
            Button(manager.configuringID == model.id ? "Show Progress" : (model.pythonRuntime?.isDiffusers == true ? "Set Up Diffusers…" : "Set Up MLX…")) { setup = true }
        case .ready:
            Button("Manage…", action: onManage)
        }
    }
}
