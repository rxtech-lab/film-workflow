import SwiftUI

/// Shared by Settings and the Video inspector sheet.
struct LocalModelManagerView: View {
    var focusedModelID: String? = nil
    @State private var importing = false
    @State private var browsing = false
    @Environment(\.dismiss) private var dismiss
    var manager = LocalVideoModelManager.shared
    var lyricLibrary = LyricStudioLibrary.shared
    @State private var lyricDownloads: [LyricStudioLibrary.Download] = []
    @State private var pendingLyricRemoval: LyricStudioModel?
    @State private var deleting = false
    @State private var lyricLoadError: String?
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
        .disabled(deleting)
        .overlay {
            if deleting {
                ProgressView("Deleting model…")
                    .padding(20)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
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
        .task { await refreshLyricDownloads() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await refreshLyricDownloads() }
        }
        .confirmationDialog(
            "Delete \(pendingRemoval?.displayName ?? "")?",
            isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
            titleVisibility: .visible,
            presenting: pendingRemoval
        ) { model in
            Button("Delete Model", role: .destructive) { remove(model) }
            Button("Cancel", role: .cancel) { pendingRemoval = nil }
        } message: { model in
            Text("This deletes the model and any partial download from FlowcyCut. Other apps’ files and generated videos are kept.")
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
                .id(AppNavigation.SettingsFocus.cloudModels)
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
                ForEach(manager.packages.filter { $0.videoModel == nil }) { package in
                    LocalModelManagerRow(model: package, manager: manager) { pendingRemoval = package }
                }
            } header: {
                Text("Local Models")
            } footer: {
                Text("Only models with a supported renderer appear in the video editor.")
            }
            .id(AppNavigation.SettingsFocus.localModels)

            if !lyricDownloads.isEmpty || lyricLoadError != nil {
                lyricSection
            }

            Section {
                ForEach(manager.videoModels) { model in
                    LocalModelManagerRow(model: model, manager: manager) { pendingRemoval = model }
                }
            } header: {
                Text("Video Generation")
            } footer: {
                Text("Expand a model to check its requirements. Complete setup before rendering with a new pipeline.")
            }
            .id(AppNavigation.SettingsFocus.videoGeneration)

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
                Text("FlowcyCut, Lyric Studio and RxCode reuse matching model weights on this Mac.")
            }
            .id(AppNavigation.SettingsFocus.sharedStorage)
        }
        .formStyle(.grouped)
    }

    private var lyricSection: some View {
        Section("Downloaded by Lyric Studio") {
            if let lyricLoadError {
                Label(lyricLoadError, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
            }
            ForEach(lyricDownloads) { download in
                let model = download.model
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(model.name).font(.headline).textSelection(.enabled)
                        Text([model.ref.repo, model.ref.revision.map { String($0.prefix(7)) }]
                            .compactMap { $0 }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    Spacer()
                    Text(download.bytes.formatted(.byteCount(style: .file))).foregroundStyle(.secondary).fixedSize()
                    Button("Delete…", role: .destructive) { pendingLyricRemoval = model }
                }
                .padding(.vertical, 4)
            }
        }
        .confirmationDialog(
            "Delete \(pendingLyricRemoval?.name ?? "") from Lyric Studio?",
            isPresented: Binding(get: { pendingLyricRemoval != nil }, set: { if !$0 { pendingLyricRemoval = nil } }),
            titleVisibility: .visible,
            presenting: pendingLyricRemoval
        ) { model in
            Button("Delete Model", role: .destructive) { removeLyricDownload(model) }
            Button("Cancel", role: .cancel) { pendingLyricRemoval = nil }
        } message: { _ in
            Text("Lyric Studio will need to download this model again to use it. Files shared with other models and copies imported into FlowcyCut are kept.")
        }
    }

    private func refreshLyricDownloads() async {
        do {
            lyricDownloads = try await lyricLibrary.downloads()
            lyricLoadError = nil
        } catch {
            lyricDownloads = []
            lyricLoadError = error.localizedDescription
        }
    }

    private func removeLyricDownload(_ model: LyricStudioModel) {
        pendingLyricRemoval = nil
        deleting = true
        Task {
            defer { deleting = false }
            do {
                try await lyricLibrary.remove(model)
                flash(StatusMessage(text: String(localized: "\(model.name) deleted"), systemImage: "trash"))
            } catch {
                errorMessage = error.localizedDescription
            }
            await refreshLyricDownloads()
        }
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
    @State private var setupModel: LocalVideoModelDescriptor?
    private var importedFrom: String? { manager.packages.first { $0.id == model.id }?.importedFrom }

    var body: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    if let importedFrom {
                        Text(model is HubModelPackage ? "Imported from \(importedFrom) · Library only" : "Imported from \(importedFrom)").foregroundStyle(.secondary)
                    } else {
                        Link(destination: HuggingFaceCatalog.base.appending(path: model.repository).appending(path: "tree/\(model.revision)")) {
                            Text("Hugging Face ↗  ·  \(model.revision.prefix(7))")
                        }
                    }
                    Spacer()
                    Text(bytes(model.downloadSize)).foregroundStyle(.secondary).fixedSize()
                }
                .font(.callout)
                phaseView
                if let video = model as? LocalVideoModelDescriptor {
                    Text(video.summary).font(.callout).foregroundStyle(.secondary)
                    DisclosureGroup("Requirements") { requirements(video) }
                    Text("\(video.license) license").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
        } label: {
            HStack {
                Text(model.displayName).font(.headline).lineLimit(2).truncationMode(.middle)
                    .help(model.displayName).textSelection(.enabled)
                Spacer()
                status.font(.callout).fixedSize()
            }
        }
        .sheet(item: $setupModel) { VideoRuntimeSetupSheet(model: $0, manager: manager) }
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

    @ViewBuilder
    private var status: some View {
        switch manager.phase(for: model) {
        case .notInstalled:
            Text("Not installed").foregroundStyle(.secondary)
        case .downloading:
            Label("Downloading", systemImage: "arrow.down.circle").foregroundStyle(.tint)
        case .paused:
            Label("Download paused", systemImage: "pause.circle").foregroundStyle(.secondary)
        case .verifying:
            Label("Verifying files", systemImage: "checkmark.shield").foregroundStyle(.tint)
        case .ready:
            if let video = model as? LocalVideoModelDescriptor, manager.setupRequired(video) {
                if manager.configuringID == video.id {
                    ProgressView().controlSize(.small)
                    Text("Setting up…")
                } else {
                    Button(video.pythonRuntime?.isDiffusers == true ? "Set Up Diffusers…" : "Set Up MLX…") { setupModel = video }
                }
            } else {
                Label(tested ? "Checksums passed" : (importedFrom != nil ? "Imported" : (model is HubModelPackage ? "Downloaded" : "Ready")),
                  systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            }
        case .damaged:
            Label("Some files need repair", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        case .failed:
            Label("Download failed", systemImage: "xmark.octagon.fill").foregroundStyle(.red)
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
                ProgressView(value: progress.fraction)
                Text(String(localized: "\(Int(progress.fraction * 100))% · \(bytes(progress.verifiedBytes)) of \(bytes(progress.totalBytes))\(progress.currentFile.isEmpty ? "" : " · " + progress.currentFile)"))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        case .ready(let installed):
            HStack {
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
            .disabled(manager.configuringID == model.id)
        case .damaged(_, let problems):
            VStack(alignment: .leading, spacing: 6) {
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
            ProgressView(value: progress.fraction)
            HStack {
                Text(progress.fraction, format: .percent.precision(.fractionLength(1)))
                Text("\(bytes(progress.downloadedBytes)) of \(bytes(progress.totalBytes))")
                Spacer()
                if !paused, let rate = progress.bytesPerSecond {
                    Text("\(bytes(Int64(rate)))/s")
                }
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            if !paused {
                HStack {
                    Text(progress.currentFile).lineLimit(1).truncationMode(.middle)
                        .help(progress.currentFile).foregroundStyle(.secondary)
                    Spacer()
                    if let eta = progress.etaSeconds {
                        Text("\(Self.remaining(eta)) left").monospacedDigit().fixedSize()
                    } else if progress.downloadedBytes < progress.totalBytes {
                        Text("Estimating time remaining…").foregroundStyle(.secondary).fixedSize()
                    }
                }
                .font(.callout)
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
        return formatter.string(from: seconds.rounded(.up)) ?? ""
    }
}
