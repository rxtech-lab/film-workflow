import SwiftData
import SwiftUI

/// The Remotion project's parameters, owning the seeding status the
/// parameters view reports.
struct RemotionSettingsTab: View {
    let project: RemotionProject
    @State private var statusMessage: String?
    @State private var isSeeding = false

    var body: some View {
        RemotionParametersView(project: project, statusMessage: $statusMessage, isSeeding: $isSeeding)
    }
}

/// Source and Render for a Remotion project, shown under its inspector tabs.
struct RemotionInspectorFooter: View {
    let project: RemotionProject
    /// Opens the composition in the editor (timeline, canvas and inspector) instead of a sheet.
    var onEdit: () -> Void = {}
    @Environment(\.modelContext) private var modelContext

    @State private var showSourceSheet = false
    @State private var showExportSheet = false
    @State private var exportOptions = RemotionExportOptions()
    @State private var renderTask: Task<Void, Never>?
    @State private var renderProgress = RenderProgress(stage: .starting, fraction: nil, detail: nil)
    @State private var showProgressSheet = false
    @State private var renderError: String?
    @State private var showRenderError = false
    @State private var refreshToken = 0

    var body: some View {
        HStack(spacing: 8) {
            Button {
                FilmFeatureTip.remotionSource.didPerform()
                showSourceSheet = true
            } label: { Label("Source", systemImage: "doc.text") }
                .disabled(project.compositionSource.isEmpty)
                .filmTip(.remotionSource, when: !project.compositionSource.isEmpty && !showSourceSheet && !showProgressSheet)
            Button(action: onEdit) { Label("Edit", systemImage: "cursorarrow.motionlines") }
                .disabled(project.compositionSource.isEmpty || showProgressSheet)
                .help("Open the composition's elements on the timeline and canvas")
                .accessibilityIdentifier("remotion.editElements")
            GenerateButton(title: "Render", isBusy: showProgressSheet, isEnabled: !project.compositionSource.isEmpty, tip: FilmFeatureTip.remotionRender) {
                beginRender()
            }
        }
        .padding(10)
        .sheet(isPresented: $showSourceSheet) {
            RemotionSourceSheetView(projectDir: project.activeProjectDir, refreshToken: refreshToken,
                                    onSaved: { _ in project.syncCompositionSourceFromDisk(context: modelContext) }) { showSourceSheet = false }
        }
        .sheet(isPresented: $showExportSheet) {
            RemotionExportSheet(projectName: project.name, sourceWidth: project.compositionWidth, sourceHeight: project.compositionHeight,
                                sourceFps: project.compositionFps, options: $exportOptions,
                                onCancel: { showExportSheet = false },
                                onExport: { showExportSheet = false; startRender() })
        }
        .sheet(isPresented: $showProgressSheet) {
            RemotionRenderProgressSheet(projectName: project.name, progress: $renderProgress) { renderTask?.cancel() }
        }
        .alert("Render failed", isPresented: $showRenderError) { Button("OK") {} } message: { Text(renderError ?? String(localized: "An unknown error occurred.")) }
    }

    private func beginRender() {
        guard !showProgressSheet else { return }
        let res = ExportResolution.allCases.first {
            $0.size.width == project.compositionWidth && $0.size.height == project.compositionHeight
        } ?? .p1080
        exportOptions = RemotionExportOptions(resolution: res, frameRate: ExportFrameRate(rawValue: project.compositionFps) ?? .fps30)
        showExportSheet = true
    }

    private func startRender() {
        renderError = nil
        renderProgress = RenderProgress(stage: .starting, fraction: nil, detail: nil)
        showProgressSheet = true
        let (w, h) = exportOptions.resolution.size
        let fps = exportOptions.frameRate.rawValue
        renderTask = Task { @MainActor in
            defer { showProgressSheet = false; renderTask = nil }
            do {
                // Alpha, because the timeline and sequence renders only look up
                // the alpha variant — an opaque render would leave the clip on
                // its "Not rendered yet" slate.
                _ = try await RemotionRenderService.ensureRender(project: project, width: w, height: h, fps: fps, context: modelContext, force: true, preserveAlpha: true) { p in
                    renderProgress = p
                }
                refreshToken += 1
            } catch is CancellationError {
            } catch {
                renderError = error.localizedDescription
                showRenderError = true
            }
        }
    }
}
