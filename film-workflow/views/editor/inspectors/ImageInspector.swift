import SwiftData
import SwiftUI

/// Generate button for an image project, shown under its inspector tabs.
struct ImageInspectorFooter: View {
    let project: ImageGenProject
    @Environment(\.modelContext) private var modelContext

    @State private var isGenerating = false
    @State private var errorMessage: String?
    @State private var showError = false
    @State private var unavailableModel: UnavailableModelNotice?

    private var canGenerate: Bool {
        !project.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        GenerateButton(title: "Generate", isBusy: isGenerating, isEnabled: canGenerate, tip: FilmFeatureTip.generateImage) { Task { await generate() } }
            .padding(10)
            .alert("Error", isPresented: $showError) { Button("OK") {} } message: { Text(errorMessage ?? "An unknown error occurred.") }
            .unavailableModelAlert($unavailableModel)
    }

    private func generate() async {
        isGenerating = true
        defer { isGenerating = false }
        do {
            let config = try AppConfig.loadFromKeychain()
            try await ImageGenerationService.generate(project: project, context: modelContext, config: config)
        } catch {
            // A stale saved model is not a failure the user can retry out of —
            // it needs the picker, so it gets the alert that opens it rather
            // than the generic error box.
            if let notice = UnavailableModelNotice(error) { unavailableModel = notice; return }
            errorMessage = error.localizedDescription
            showError = true
        }
    }
}
