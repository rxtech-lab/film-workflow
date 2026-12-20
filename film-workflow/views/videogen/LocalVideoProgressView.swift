import SwiftUI

/// Inline status for a local render, shown in the Video inspector footer of
/// the item being rendered. Opening it shows the full progress sheet.
struct LocalVideoProgressCard: View {
    let render: ActiveLocalRender
    var onShowDetails: () -> Void
    var onCancel: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label(LocalVideoProgressText.headline(render), systemImage: "cpu")
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                    Spacer()
                    Button("Details", action: onShowDetails).controlSize(.small)
                    Button("Cancel", role: .destructive, action: onCancel)
                        .controlSize(.small)
                        .disabled(render.isCancelling)
                }
                if let fraction = render.stepFraction {
                    ProgressView(value: fraction)
                } else {
                    ProgressView().progressViewStyle(.linear)
                }
                Text(LocalVideoProgressText.timing(render))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(8)
            .background(Color.accentColor.opacity(0.08))
        }
    }
}

/// Full progress for the active local render: stage, steps, timing and an
/// occasional intermediate frame. Dismissing it leaves the render running.
struct LocalVideoProgressView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var queue = LocalVideoGenerationQueue.shared
    @State private var showCancelConfirm = false

    var body: some View {
        NavigationStack {
            Group {
                if let render = queue.active {
                    content(render)
                } else {
                    ContentUnavailableView("No local render running", systemImage: "cpu",
                                           description: Text("Finished videos appear with the item's other takes."))
                }
            }
            .navigationTitle("Generating on This Mac")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel Generation", role: .destructive) { showCancelConfirm = true }
                        .disabled(queue.active == nil || queue.active?.isCancelling == true)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Hide") { dismiss() }
                }
            }
        }
        .frame(minWidth: 520, idealWidth: 560, minHeight: 520, idealHeight: 560, maxHeight: .infinity)
        .confirmationDialog("Cancel this generation?", isPresented: $showCancelConfirm, titleVisibility: .visible) {
            Button("Cancel Generation", role: .destructive) {
                if let id = queue.active?.id { queue.cancel(jobID: id) }
            }
            Button("Keep Generating", role: .cancel) {}
        } message: {
            Text("The local renderer will stop and its memory will be released. Frames rendered so far are discarded.")
        }
    }

    private func content(_ render: ActiveLocalRender) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            VStack(alignment: .leading, spacing: 16) {
                if LocalVideoModelCatalog.model(id: render.modelID)?.pythonRuntime == nil { preview(render) }

                VStack(alignment: .leading, spacing: 6) {
                    Text(render.projectName).font(.headline).lineLimit(1)
                    Text(render.prompt).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text(LocalVideoProgressText.headline(render))
                        .font(.subheadline.weight(.medium))
                    if let fraction = render.stepFraction {
                        ProgressView(value: fraction)
                    } else {
                        ProgressView().progressViewStyle(.linear)
                    }
                    Text(LocalVideoProgressText.timing(render))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                if LocalVideoModelCatalog.model(id: render.modelID)?.pythonRuntime == nil {
                    Toggle("Show intermediate frames", isOn: Binding(
                        get: { render.previewsEnabled },
                        set: { queue.setPreviewsEnabled($0) }
                    ))
                    .disabled(queue.memoryPressureElevated)
                    if queue.memoryPressureElevated {
                        Text("Previews are paused while memory is under pressure.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                Text("You can hide this window and keep editing. Rendering continues in the background.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(20)
        }
    }

    @ViewBuilder
    private func preview(_ render: ActiveLocalRender) -> some View {
        ZStack {
            Rectangle().fill(Color.black)
            if let image = render.preview {
                Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fit)
            } else {
                Image(systemName: "film").font(.largeTitle).foregroundStyle(.secondary)
            }
        }
        .aspectRatio(832.0 / 480.0, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

enum LocalVideoProgressText {
    static func headline(_ render: ActiveLocalRender) -> String {
        if render.isCancelling { return String(localized: "Cancelling…") }
        if render.stage == .generating, render.totalSteps > 0 {
            return String(localized: "Generating video · Step \(render.step) of \(render.totalSteps)")
        }
        return render.stage.title
    }

    static func timing(_ render: ActiveLocalRender) -> String {
        var parts = [String(localized: "\(duration(render.elapsed)) elapsed")]
        if let remaining = render.estimatedRemaining {
            parts.append(String(localized: "about \(duration(remaining)) left"))
        }
        if render.peakMemoryBytes > 0 {
            parts.append(String(localized: "peak \(ByteCountFormatter.string(fromByteCount: render.peakMemoryBytes, countStyle: .memory))"))
        }
        return parts.joined(separator: " · ")
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let s = Int(seconds)
        if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60) }
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}
