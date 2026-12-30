import SwiftUI
import VideoEditorCore
import VideoEditorUI

/// The thumbnail on its own page: a frame or generated picture underneath, an
/// optional designed title on top, each changed separately.
struct ThumbnailEditorView: View {
    enum Tool: String, CaseIterable { case frame, image, design }

    let draft: PublishDraft
    @State private var tool: Tool = .frame
    @State private var position = 0.2
    @State private var scrubbed: CGImage?
    @State private var text: AIChoice? = AIChoiceMemory.text.last
    @State private var image: AIChoice? = AIChoiceMemory.image.last
    @State private var prompt = ""
    @State private var instruction = ""
    @State private var usesCurrent = false

    var body: some View {
        if let studio = draft.studio {
            HStack(spacing: 0) {
                preview(studio).padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                VStack(alignment: .leading, spacing: 16) {
                    Picker("Edit", selection: $tool) {
                        Text("Frame").tag(Tool.frame)
                        Text("Image").tag(Tool.image)
                        Text("Title").tag(Tool.design)
                    }
                    .pickerStyle(.segmented).labelsHidden()
                    controls(studio).disabled(studio.isWorking)
                    Spacer()
                    if let error = studio.error {
                        Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    }
                    Button("Undo", systemImage: "arrow.uturn.backward") { studio.undo() }.disabled(!studio.canUndo)
                }
                .padding(20)
                .frame(width: 290)
            }
            .statusOverlay(studio.status, cancel: studio.cancel)
            .onAppear {
                if case .frame(let time)? = studio.base, draft.duration > 0 { position = time / draft.duration }
            }
            .task(id: tool == .frame ? position : -1) { await scrub() }
        }
    }

    /// While a frame is being looked for the page shows that frame, not the thumbnail.
    private func preview(_ studio: ThumbnailStudio) -> some View {
        Color.secondary.opacity(0.12)
            .aspectRatio(CGFloat(studio.spec.width) / CGFloat(studio.spec.height), contentMode: .fit)
            .overlay {
                if let shown = (tool == .frame ? scrubbed : nil) ?? studio.image {
                    Image(decorative: shown, scale: 1).resizable().scaledToFit()
                } else {
                    StudioEmptyState(title: "No thumbnail yet", symbol: "photo", message: "Pick a frame from the video, or generate an image.")
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func scrub() async {
        guard tool == .frame, let source = draft.source else { scrubbed = nil; return }
        try? await Task.sleep(for: .milliseconds(60))
        guard !Task.isCancelled else { return }
        let frame = await source.thumbnail(at: position * draft.duration, maximumSize: CGSize(width: 960, height: 960))
        if !Task.isCancelled { scrubbed = frame }
    }

    @ViewBuilder
    private func controls(_ studio: ThumbnailStudio) -> some View {
        switch tool {
        case .frame:
            VStack(alignment: .leading, spacing: 12) {
                Slider(value: $position, in: 0...0.999) { Text("Moment") }.labelsHidden()
                Text("\(DurationLabel.short(position * draft.duration)) of \(DurationLabel.short(draft.duration))")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Button("Use This Frame") { studio.useFrame(at: position * draft.duration) }.buttonStyle(.borderedProminent)
                Divider()
                Text("Or let a model look through the video and choose.").font(.caption).foregroundStyle(.secondary)
                AIModelPicker(purpose: .text, selection: $text)
                Button("Choose for Me", systemImage: "sparkles") {
                    guard let text else { return }
                    Task {
                        studio.useBestFrame(text, context: await draft.context())
                        await studio.finish()
                        if case .frame(let time)? = studio.base { position = time / draft.duration }
                    }
                }
                .disabled(text == nil)
            }
        case .image:
            VStack(alignment: .leading, spacing: 12) {
                AIModelPicker(purpose: .image, selection: $image)
                TextField("Prompt", text: $prompt, prompt: Text("Describe the picture"), axis: .vertical).lineLimit(4...8).labelsHidden().textFieldStyle(.roundedBorder)
                if image?.engine == .codex, studio.image != nil {
                    Toggle("Start from the current picture", isOn: $usesCurrent)
                }
                Button("Generate Image", systemImage: "sparkles") {
                    if let image { studio.generate(image, prompt: prompt, usingCurrentImage: usesCurrent && image.engine == .codex) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(image == nil || prompt.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        case .design:
            VStack(alignment: .leading, spacing: 12) {
                Text(studio.hasDesign ? "Say what to change about the title." : "A model designs the title as a layer you can keep changing.")
                    .font(.caption).foregroundStyle(.secondary)
                AIModelPicker(purpose: .text, selection: $text)
                TextField("Instructions", text: $instruction, prompt: Text(studio.hasDesign ? "Bigger, and move it to the left" : "Style or wording (optional)"), axis: .vertical)
                    .lineLimit(3...6).labelsHidden().textFieldStyle(.roundedBorder)
                Button(studio.hasDesign ? "Change Title" : "Design Title", systemImage: "sparkles") {
                    guard let text else { return }
                    let wish = instruction
                    instruction = ""
                    Task { studio.design(text, instruction: wish, context: await draft.context()) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(text == nil || studio.image == nil)
                if studio.hasDesign { Button("Remove Title", role: .destructive) { studio.removeDesign() } }
                if studio.image == nil { Text("Choose a frame or an image first.").font(.caption).foregroundStyle(.secondary) }
            }
        }
    }
}
