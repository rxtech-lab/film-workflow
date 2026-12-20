import SwiftUI

/// The Video inspector's settings when generating on this Mac. Reads and
/// writes only the project's `local*` fields; cloud settings are untouched.
struct LocalVideoParametersSections: View {
    @Bindable var project: VideoGenProject
    @State private var manager = LocalVideoModelManager.shared
    @State private var showModelManager = false

    private var model: LocalVideoModelDescriptor { LocalVideoModelCatalog.resolved(id: project.localModelID) }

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
                    get: { model.id },
                    set: { project.localModelID = $0; LocalVideoSettings.clamp(project); project.updatedAt = Date() }
                )) {
                    ForEach(LocalVideoModelCatalog.all) { Text($0.displayName).tag($0.id) }
                }
                LocalModelCard(model: model, manager: manager) { showModelManager = true }
            } header: {
                Text("Local Model")
            }

            if manager.readyInstallation(for: model) != nil {
                settingsSection
            }
        }
        .onAppear { LocalVideoSettings.clamp(project) }
        .sheet(isPresented: $showModelManager) {
            LocalModelManagerView(focusedModelID: model.id)
        }
    }

    @ViewBuilder
    private var settingsSection: some View {
        let preset = LocalVideoSettings.preset(for: project)
        Section {
            LabeledContent("Resolution", value: preset.resolutionLabel)
            Picker("Duration", selection: Binding(
                get: { preset.id },
                set: { project.localPresetID = $0; project.updatedAt = Date() }
            )) {
                ForEach(model.presets) { value in
                    Text(value.displayName).tag(value.id)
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
                Text("Silent, \(preset.fps) fps. Rendering runs on this Mac and can take a long time; fewer steps are faster but less detailed.")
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
            } else if !MLXVideoRenderer.isWorkerBundled {
                Label("This build does not include the MLX worker, so models can be installed but not used yet.",
                      systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            HStack {
                Spacer()
                actionButton
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch manager.phase(for: model) {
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
            Button("Repair") { manager.install(model); onManage() }
        case .paused:
            Button("Resume Download") { manager.install(model); onManage() }
        case .downloading, .verifying:
            Button("Show Progress", action: onManage)
        case .ready:
            Button("Manage…", action: onManage)
        }
    }
}
