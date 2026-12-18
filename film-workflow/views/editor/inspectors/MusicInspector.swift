import SwiftData
import SwiftUI

/// Generate button and prompt preview for a music project, shown under every
/// one of its inspector tabs.
struct MusicInspectorFooter: View {
    let project: MusicProject
    @Environment(\.modelContext) private var modelContext
    @Environment(\.projectStorage) private var storage

    @State private var uploadStatus: String?
    @State private var isGenerating = false
    @State private var previewConfig = AppConfig()
    @State private var showPromptSheet = false
    @State private var errorMessage: String?
    @State private var showError = false

    var body: some View {
        GenerateButton(title: "Generate", isBusy: isGenerating, isEnabled: true, tip: FilmWorkflowTips.GenerateMusicTip()) {
            previewConfig = (try? AppConfig.loadFromKeychain()) ?? AppConfig()
            showPromptSheet = true
        }
        .overlay {
            if let uploadStatus {
                Text(verbatim: uploadStatus)
                    .font(.caption.monospacedDigit())
                    .padding(6)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
            }
        }
        .padding(10)
        .alert("Error", isPresented: $showError) { Button("OK") {} } message: { Text(errorMessage ?? String(localized: "An unknown error occurred.")) }
        .sheet(isPresented: $showPromptSheet) { promptPreviewSheet }
    }

    @ViewBuilder
    private var promptPreviewSheet: some View {
        let input = project.musicInput(defaultModel: previewConfig.subscriptionMusicModel)
        let basePrompt = PromptBuilder.build(from: project)
        let prompt = project.inputModeEnum == .prompt
            ? basePrompt + "\n\nAdditional instructions:\n" + project.promptText
            : basePrompt

        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    LabeledContent("Music model", value: input.model)
                    Text(prompt)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let path = input.audioPath {
                        Divider()
                        Label(project.referenceAudioName ?? storage.absoluteURL(for: path).lastPathComponent,
                              systemImage: "waveform")
                    }
                    if !input.imagePaths.isEmpty {
                        Divider()
                        Text("Reference Images (\(input.imagePaths.count))").font(.subheadline.bold())
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(Array(input.imagePaths.enumerated()), id: \.offset) { _, path in
                                    if let image = Image(contentsOfFile: storage.absoluteURL(for: path)) {
                                        image.resizable().aspectRatio(contentMode: .fill)
                                            .frame(width: 80, height: 80)
                                            .clipShape(RoundedRectangle(cornerRadius: 6))
                                    }
                                }
                            }
                        }
                    }
                }
                .padding()
            }
            .navigationTitle("Prompt Preview")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { showPromptSheet = false } }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        showPromptSheet = false
                        Task { await generate() }
                    } label: { Label("Start Generation", systemImage: "wand.and.stars") }
                    .disabled(isGenerating)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 500, minHeight: 400, maxHeight: .infinity)
        #endif
    }

    private func generate() async {
        isGenerating = true
        defer { isGenerating = false; uploadStatus = nil }
        do {
            try await MusicGenerationService.generate(project: project, context: modelContext, config: previewConfig) { sent, total in
                guard total > 0, sent < total else { uploadStatus = nil; return }
                let percent = Int(100 * Double(sent) / Double(total))
                let uploaded = ByteCountFormatter.string(fromByteCount: sent, countStyle: .file)
                let size = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
                uploadStatus = String(localized: "Uploading \(percent)% · \(uploaded) / \(size)")
            }
        } catch {
            errorMessage = error.localizedDescription
            showError = true
        }
    }
}
