import SwiftUI

/// Shared by Settings and the Video inspector sheet.
struct LocalModelManagerView: View {
    var focusedModelID: String? = nil
    @State private var importing = false
    @State private var browsing = false
    @Environment(\.dismiss) private var dismiss
    var manager = LocalVideoModelManager.shared
    @State private var pendingRemoval: (any ModelPackage)?
    @State private var status: StatusMessage?
    @State private var errorMessage: String?

    struct StatusMessage: Equatable {
        let text: String
        let systemImage: String
    }

    var body: some View {
        Group {
            if focusedModelID != nil {
                NavigationStack {
                    library
                        .navigationTitle("Models")
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { dismiss() }
                            }
                        }
                }
                .frame(minWidth: 580, idealWidth: 640, minHeight: 540, idealHeight: 650, maxHeight: .infinity)
            } else {
                library
            }
        }
        .sheet(isPresented: $browsing) { HuggingFaceBrowser(manager: manager) }
        .sheet(isPresented: $importing) {
            LocalModelImportSheet(manager: manager) { name in
                flash(StatusMessage(text: String(localized: "\(name) imported"), systemImage: "checkmark.circle"))
            }
        }
        .overlay(alignment: .bottom) {
            if let status {
                Label(status.text, systemImage: status.systemImage)
                    .font(.callout)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.bottom, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: status)
        .onAppear { manager.refresh() }
        .confirmationDialog(
            "Delete \(pendingRemoval?.displayName ?? "")?",
            isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
            titleVisibility: .visible,
            presenting: pendingRemoval
        ) { model in
            Button("Delete Model", role: .destructive) { remove(model) }
            Button("Cancel", role: .cancel) { pendingRemoval = nil }
        } message: { model in
            Text("This deletes the model and any partial download from Film Studio. Other apps’ files and generated videos are kept.")
        }
        .alert("Couldn't Delete Model", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK") {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private var library: some View {
        Form {
            if focusedModelID == nil {
                Section("Cloud Models") {
                    LabeledContent {
                        Button("Manage…") { AppNavigation.shared.showAIProviderSettings(focus: .subscriptionModels) }
                    } label: {
                        Label("Flowcy model defaults", systemImage: "cloud")
                    }
                }
            }

            Section {
                LabeledContent {
                    Button { browsing = true } label: {
                        Label("Add Model…", systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent)
                } label: {
                    Label("Hugging Face", systemImage: "shippingbox")
                }
                LabeledContent {
                    Button("Import…") { importing = true }
                } label: {
                    Label("Models on This Mac", systemImage: "internaldrive")
                }
                ForEach(manager.packages) { package in
                    LocalModelManagerRow(model: package, manager: manager) { pendingRemoval = package }
                }
            } header: {
                Text("Local Models")
            } footer: {
                Text("Only models with a supported renderer appear in the video editor.")
            }

            ForEach(LocalVideoModelCatalog.all) { model in
                Section {
                    LocalModelManagerRow(model: model, manager: manager) { pendingRemoval = model }
                } header: {
                    Text("Video Generation")
                } footer: {
                    Text("\(model.license) license")
                }
            }

            Section {
                if focusedModelID == nil {
                    LabeledContent {
                        Button("Manage…") { AppNavigation.shared.showCaptionSettings(focus: .whisperModels) }
                    } label: { Label("Whisper", systemImage: "waveform") }
                }
                LabeledContent {
                    Button("Show in Finder") { NSWorkspace.shared.open(SharedModelStorage.root) }
                } label: {
                    Label("RxLab/Models", systemImage: "folder")
                }
            } header: {
                Text("Shared Storage")
            } footer: {
                Text("Film Studio, Lyric Studio and RxCode reuse matching model weights on this Mac.")
            }
        }
        .formStyle(.grouped)
    }

    private func remove(_ model: any ModelPackage) {
        pendingRemoval = nil
        do {
            try manager.remove(model)
            flash(StatusMessage(text: String(localized: "\(model.displayName) deleted"), systemImage: "trash"))
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func flash(_ message: StatusMessage) {
        status = message
        Task {
            try? await Task.sleep(for: .seconds(2))
            if status == message { status = nil }
        }
    }
}

private struct LocalModelManagerRow: View {
    let model: any ModelPackage
    let manager: LocalVideoModelManager
    var onRemove: () -> Void

    @State private var showCancelConfirm = false
    @State private var tested = false
    private var importedFrom: String? { (model as? HubModelPackage)?.importedFrom }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.displayName).font(.headline).textSelection(.enabled)
                    if let importedFrom {
                        Text("Imported from \(importedFrom) · Library only").font(.caption).foregroundStyle(.secondary)
                    } else {
                        Link(destination: HuggingFaceCatalog.base.appending(path: model.repository).appending(path: "tree/\(model.revision)")) {
                            Text("Hugging Face ↗  ·  \(model.revision.prefix(7))").font(.caption)
                        }
                    }
                }
                Spacer()
                Text(bytes(model.downloadSize)).foregroundStyle(.secondary).fixedSize()
            }
            phaseView
            if let video = model as? LocalVideoModelDescriptor {
                DisclosureGroup("Requirements") { requirements(video) }
            }
        }
        .padding(.vertical, 4)
        .onChange(of: manager.phase(for: model).isBusy) { _, busy in
            if busy { tested = false }
        }
        .confirmationDialog("Cancel this download?", isPresented: $showCancelConfirm, titleVisibility: .visible) {
            Button("Cancel Download", role: .destructive) { manager.cancel(model) }
            Button("Keep Downloading", role: .cancel) {}
        } message: {
            Text("Downloaded data will be deleted. An installed version stays available.")
        }
    }

    private var deleteButton: some View {
        Button("Delete…", role: .destructive, action: onRemove)
    }

    private func requirements(_ model: LocalVideoModelDescriptor) -> some View {
        let preset = model.defaultPreset
        return Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
            GridRow { Text("Download size").foregroundStyle(.secondary); Text(bytes(model.downloadSize)) }
            GridRow { Text("Required storage").foregroundStyle(.secondary); Text(String(localized: "\(bytes(model.requiredStorage)) · \(bytes(manager.availableDiskBytes())) available")) }
            GridRow { Text("Memory").foregroundStyle(.secondary); Text(String(localized: "\(model.minimumMemoryGB) GB minimum · \(model.recommendedMemoryGB) GB recommended · this Mac: \(manager.hardware.physicalMemoryGB) GB")) }
            GridRow { Text("Video").foregroundStyle(.secondary); Text(String(localized: "\(preset.resolutionLabel) · \(preset.fps) fps · \(model.presets.map { "\($0.frames)" }.joined(separator: " / ")) frames · silent")) }
            GridRow { Text("Compatibility").foregroundStyle(.secondary); Text(manager.compatibilityIssue(for: model) ?? String(localized: "Compatible with this Mac")) }
        }
        .font(.callout)
    }

    @ViewBuilder
    private var phaseView: some View {
        switch manager.phase(for: model) {
        case .notInstalled:
            HStack {
                Text("Not installed").foregroundStyle(.secondary)
                Spacer()
                if model is HubModelPackage || FileManager.default.fileExists(atPath: manager.modelDirectory(model).path) { deleteButton }
                if importedFrom == nil {
                    Button("Download") { manager.install(model) }
                        .buttonStyle(.borderedProminent)
                        .disabled((model as? LocalVideoModelDescriptor).flatMap { manager.compatibilityIssue(for: $0) } != nil)
                }
            }
        case .downloading(let progress):
            downloadProgress(progress, paused: false)
        case .paused(let progress):
            downloadProgress(progress, paused: true)
        case .verifying(let progress):
            VStack(alignment: .leading, spacing: 6) {
                Label("Verifying files", systemImage: "checkmark.shield")
                    .font(.subheadline.weight(.medium))
                ProgressView(value: progress.fraction)
                Text(String(localized: "\(Int(progress.fraction * 100))% · \(bytes(progress.verifiedBytes)) of \(bytes(progress.totalBytes))\(progress.currentFile.isEmpty ? "" : " · " + progress.currentFile)"))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        case .ready(let installed):
            HStack {
                Label(tested ? "Checksums passed" : (importedFrom != nil ? "Imported" : (model is HubModelPackage ? "Downloaded" : "Ready")),
                      systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                Spacer()
                Button { NSWorkspace.shared.open(installed.directory) } label: { Image(systemName: "folder") }
                    .help("Show files in Finder")
                Button("Verify") {
                    tested = false
                    manager.verifyInstalled(model) { tested = true }
                }
                .help("Verify the size and checksum of every model file")
                deleteButton
            }
        case .damaged(_, let problems):
            VStack(alignment: .leading, spacing: 6) {
                Label("Some files need repair", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                ForEach(problems, id: \.self) { problem in
                    Text(problem.description).font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Spacer()
                    deleteButton
                    if importedFrom == nil {
                        Button("Repair") { manager.install(model) }.buttonStyle(.borderedProminent)
                    } else {
                        Text("Delete and reimport to repair.").foregroundStyle(.secondary)
                    }
                }
            }
        case .failed(let message):
            VStack(alignment: .leading, spacing: 6) {
                Label(message, systemImage: "xmark.octagon.fill")
                    .foregroundStyle(.red)
                    .font(.callout)
                HStack {
                    Spacer()
                    deleteButton
                    Button("Try Again") { manager.install(model) }.buttonStyle(.borderedProminent)
                }
            }
        }
    }

    private func downloadProgress(_ progress: LocalModelDownloadProgress, paused: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(paused ? "Download paused" : "Downloading", systemImage: paused ? "pause.circle" : "arrow.down.circle")
                .font(.subheadline.weight(.medium))
            ProgressView(value: progress.fraction)
            HStack {
                Text(String(localized: "\(Int(progress.fraction * 100))% · \(bytes(progress.downloadedBytes)) of \(bytes(progress.totalBytes))"))
                if !paused, let rate = progress.bytesPerSecond {
                    Text("· \(bytes(Int64(rate)))/s")
                }
                if !paused, let eta = progress.etaSeconds {
                    Text("· \(Self.remaining(eta)) left")
                }
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            if !progress.currentFile.isEmpty, !paused {
                Text(progress.currentFile).font(.caption2).foregroundStyle(.tertiary)
            }
            HStack {
                Spacer()
                if !paused || manager.activeInstallation(model) != nil {
                    Button("Cancel", role: .destructive) { showCancelConfirm = true }
                }
                if paused {
                    deleteButton
                    Button("Resume") { manager.install(model) }.buttonStyle(.borderedProminent)
                } else {
                    Button("Pause") { manager.pause(model) }
                }
            }
        }
    }

    private func bytes(_ count: Int64) -> String { ByteCountFormatter.string(fromByteCount: count, countStyle: .file) }

    static func remaining(_ seconds: Double) -> String {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = seconds >= 3600 ? [.hour, .minute] : [.minute, .second]
        formatter.unitsStyle = .abbreviated
        return formatter.string(from: seconds) ?? ""
    }
}
