import SwiftUI

struct VideoRuntimeSetupSheet: View {
    let model: LocalVideoModelDescriptor
    let manager: LocalVideoModelManager
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?

    private var isDiffusers: Bool { model.pythonRuntime?.isDiffusers == true }
    private var title: LocalizedStringKey { isDiffusers ? "Set Up Diffusers" : "Set Up MLX" }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Model", value: model.displayName)
                    LabeledContent("Engine", value: model.pythonRuntime?.engine ?? "")
                    LabeledContent("Additional space", value: (model.pythonRuntime?.setupBytes ?? 0).formatted(.byteCount(style: .file)))
                }
                Section {
                    Label("Install Python 3.12 and dependencies in a private environment with uv.", systemImage: "shippingbox")
                    if isDiffusers {
                        Label("Check that the installed Diffusers pipeline accepts the required inputs.", systemImage: "checkmark.shield")
                        Label("Load local safetensors on Metal. Custom repository code is disabled.", systemImage: "cpu")
                    } else {
                        Label("Download verified engine code and convert the model to 4-bit MLX weights.", systemImage: "cpu")
                        Label("Check Metal and the converted files before enabling generation.", systemImage: "checkmark.shield")
                    }
                } footer: {
                    Text("Setup needs internet access and can take several minutes. Your original weights are kept. Rendering runs locally.")
                }
                if let failure = manager.setupFailures[model.id] {
                    Section("Setup failed") {
                        Text(failure).foregroundStyle(.red).textSelection(.enabled)
                    }
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(title)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(manager.configuringID == model.id ? "Hide" : "Close") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if manager.readyInstallation(for: model) != nil {
                        Button("Done") { dismiss() }
                    } else {
                        Button(title) {
                            do { try manager.configureRuntime(model) } catch { self.error = error.localizedDescription }
                        }
                        .disabled(manager.configuringID != nil || LocalVideoGenerationQueue.shared.isBusy)
                    }
                }
            }
            .overlay {
                if manager.configuringID == model.id {
                    ProgressView(manager.setupMessage)
                        .padding(24)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .alert("Couldn’t Set Up Video Generation", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK") {}
            } message: { Text(error ?? "") }
        }
        .frame(minWidth: 520, idealWidth: 560, minHeight: 400, idealHeight: 460, maxHeight: .infinity)
    }
}
