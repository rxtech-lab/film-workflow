import SwiftData
import SwiftUI

/// Generate, cloud Resume and local Restart for a video project, shown under
/// its inspector tabs.
///
/// Local renders belong to `LocalVideoGenerationQueue`, not to this view: the
/// footer observes the queue, so switching to another item and back shows the
/// same render, and closing the inspector never stops it.
struct VideoInspectorFooter: View {
    let project: VideoGenProject
    @Environment(\.modelContext) private var modelContext

    @State private var queue = LocalVideoGenerationQueue.shared
    @State private var manager = LocalVideoModelManager.shared
    @State private var generateTask: Task<Void, Never>?
    @State private var progress: VideoGenProgress = .submitting
    @State private var showProgressSheet = false
    @State private var showLocalProgress = false
    @State private var showResumeChoice = false
    @State private var showLocalCancelConfirm = false
    @State private var errorMessage: String?
    @State private var showError = false
    @State private var unavailableModel: UnavailableModelNotice?

    private var isLocal: Bool { project.generationLocationEnum == .local }
    private var localRender: ActiveLocalRender? { queue.render(for: project.id) }
    private var isGenerating: Bool { generateTask != nil || localRender != nil }

    private var canGenerate: Bool {
        guard !project.prompt.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        if isLocal {
            let model = LocalVideoModelCatalog.resolved(id: project.localModelID)
            if !project.localModelID.isEmpty && project.localModelID != model.id { return false }
            if model.pythonRuntime?.requiresImage == true && project.localImagePath == nil { return false }
            if model.pythonRuntime?.needsMotion == true && project.localMotionPath == nil { return false }
            return !queue.isBusy && manager.configuringID == nil && manager.readyInstallation(for: model) != nil
                && (model.pythonRuntime != nil || MLXVideoRenderer.isWorkerBundled)
        }
        return !project.googleModel.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            // Cloud and local recovery are independent: a pending cloud job
            // keeps its Resume whatever the item is currently set to.
            if project.hasPendingJob, generateTask == nil || isLocal {
                cloudPendingBanner
            }
            if let record = project.localRenderRecord, localRender == nil, generateTask == nil {
                localRestartBanner(record)
            }
            if let render = localRender {
                LocalVideoProgressCard(render: render, onShowDetails: { showLocalProgress = true },
                                       onCancel: { showLocalCancelConfirm = true })
            } else if isLocal, let other = queue.active {
                HStack {
                    Label("Rendering “\(other.projectName)” on this Mac. One local render runs at a time.", systemImage: "cpu")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Show") { showLocalProgress = true }.controlSize(.small)
                }
                .padding(8)
            }
            GenerateButton(title: "Generate", isBusy: isGenerating, isEnabled: canGenerate, tip: FilmFeatureTip.generateVideo) { startGenerate() }
                .padding(10)
        }
        .alert("Error", isPresented: $showError) { Button("OK") {} } message: { Text(errorMessage ?? "An unknown error occurred.") }
        .unavailableModelAlert($unavailableModel)
        .confirmationDialog("This project already has a generation running.", isPresented: $showResumeChoice, titleVisibility: .visible) {
            Button("Resume It") { startResume() }
            Button("Start a New One") {
                VideoGenerationService.abandonPendingJob(project, context: modelContext)
                startGenerate(force: true)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Starting a new generation abandons the running one — the provider may still bill it.")
        }
        .confirmationDialog("Cancel this generation?", isPresented: $showLocalCancelConfirm, titleVisibility: .visible) {
            Button("Cancel Generation", role: .destructive) {
                if let id = localRender?.id { queue.cancel(jobID: id) }
            }
            Button("Keep Generating", role: .cancel) {}
        } message: {
            Text("The local renderer will stop and its memory will be released. Frames rendered so far are discarded.")
        }
        .sheet(isPresented: $showProgressSheet) {
            VideoGenProgressSheet(projectName: project.name, progress: $progress) { generateTask?.cancel() }
        }
        .sheet(isPresented: $showLocalProgress) {
            LocalVideoProgressView()
        }
    }

    private var cloudPendingBanner: some View {
        HStack {
            Label("A generation is still running at the provider.", systemImage: "clock.arrow.2.circlepath")
                .font(.caption)
            Spacer()
            Button("Resume") {
                FilmFeatureTip.resumeVideo.didPerform()
                startResume()
            }
            .controlSize(.small)
            .disabled(generateTask != nil)
            .filmTip(.resumeVideo, when: !isGenerating)
        }
        .padding(8)
        .background(.yellow.opacity(0.15))
    }

    private func localRestartBanner(_ record: LocalRenderRecord) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Label(record.failureMessage == nil ? "A local render was interrupted." : "The last local render failed.",
                      systemImage: "arrow.counterclockwise")
                    .font(.caption)
                if let message = record.failureMessage {
                    Text(message).font(.caption2).foregroundStyle(.secondary).lineLimit(3)
                }
            }
            Spacer()
            Button("Discard") { VideoGenerationService.discardLocalRecord(project, context: modelContext) }
                .controlSize(.small)
            Button(record.failureMessage == nil ? "Restart" : "Retry") { startRestart() }
                .controlSize(.small)
                .disabled(queue.isBusy)
        }
        .padding(8)
        .background(Color.accentColor.opacity(0.1))
    }

    private func startGenerate(force: Bool = false) {
        guard generateTask == nil else { return }
        if isLocal {
            runLocal { try await VideoGenerationService.generate(project: project, context: modelContext,
                                                                 config: (try? AppConfig.loadFromKeychain()) ?? AppConfig()) }
            return
        }
        if project.hasPendingJob, !force { showResumeChoice = true; return }
        run { config, onProgress in
            try await VideoGenerationService.generate(project: project, context: modelContext, config: config, onProgress: onProgress)
        }
    }

    private func startRestart() {
        guard generateTask == nil else { return }
        runLocal { try await VideoGenerationService.restartLocal(project: project, context: modelContext) }
    }

    private func startResume() {
        guard generateTask == nil else { return }
        run { config, onProgress in
            try await VideoGenerationService.resume(project: project, context: modelContext, config: config, onProgress: onProgress)
        }
    }

    /// Local renders report through the queue, so this only presents the
    /// dismissible progress view and surfaces errors.
    private func runLocal(_ work: @escaping @MainActor () async throws -> GeneratedVideo) {
        showLocalProgress = true
        generateTask = Task { @MainActor in
            defer { generateTask = nil }
            do {
                _ = try await work()
                showLocalProgress = false
            } catch is CancellationError {
                showLocalProgress = false
            } catch {
                showLocalProgress = false
                errorMessage = error.localizedDescription
                showError = true
            }
        }
    }

    private func run(work: @escaping @MainActor (AppConfig, @escaping VideoProgressHandler) async throws -> Any?) {
        progress = .submitting
        showProgressSheet = true
        generateTask = Task { @MainActor in
            defer { showProgressSheet = false; generateTask = nil }
            do {
                let config = try AppConfig.loadFromKeychain()
                _ = try await work(config) { update in progress = update }
            } catch is CancellationError {
            } catch {
                // A stale saved model needs the picker, not a retry.
                if let notice = UnavailableModelNotice(error) { unavailableModel = notice; return }
                errorMessage = error.localizedDescription
                showError = true
            }
        }
    }
}
