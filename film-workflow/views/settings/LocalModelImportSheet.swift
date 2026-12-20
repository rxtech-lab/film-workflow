import SwiftUI
import UniformTypeIdentifiers

struct LocalModelImportSheet: View {
    let manager: LocalVideoModelManager
    let onImport: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var sources: [LocalModelSource] = []
    @State private var selection: String?
    @State private var scanning = true
    @State private var choosing = false
    @State private var error: String?
    @State private var operation: Task<Void, Never>?
    @State private var progress: LocalModelVerifyProgress?

    private var selected: LocalModelSource? { sources.first { $0.id == selection } }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 0) {
                Text("Use a download from another app or choose a model folder. Film Studio keeps an independent copy and shares disk space on APFS.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding()
                Divider()
                List(sources, selection: $selection) { source in
                    HStack(spacing: 12) {
                        Image(systemName: source.video == nil ? "shippingbox" : "film")
                            .font(.title2).foregroundStyle(.secondary).frame(width: 28)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(source.name).font(.headline).lineLimit(1).truncationMode(.middle)
                            Text(source.provider + " · " + (source.video?.displayName ?? (source.videoTask == nil ? String(localized: "Library only") : String(localized: "Check Diffusers compatibility after import"))))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(source.size.formatted(.byteCount(style: .file))).monospacedDigit().foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 5)
                    .help(source.files.first?.url.deletingLastPathComponent().path ?? source.name)
                }
                .listStyle(.inset)
                .overlay {
                    if scanning {
                        ProgressView("Looking for models…")
                    } else if sources.isEmpty {
                        ContentUnavailableView("No models found", systemImage: "folder",
                            description: Text("Choose a folder containing model weights and configuration files."))
                    }
                }
                Divider()
                HStack {
                    Button("Choose Folder…") { choosing = true }
                    Spacer()
                    if let selected {
                        Text("\(selected.files.count) files").foregroundStyle(.secondary)
                    }
                    Button("Import") {
                        if let selected { startImport(selected) }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(selected == nil)
                }
                .padding()
            }
            .disabled(operation != nil || scanning)
            .navigationTitle("Models on This Mac")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        if let operation { operation.cancel() } else { dismiss() }
                    }
                }
            }
            .overlay {
                if let progress {
                    VStack(spacing: 10) {
                        Text("Importing and verifying files").font(.headline)
                        ProgressView(value: progress.fraction)
                        Text("\(Int(progress.fraction * 100))% · \(progress.currentFile)")
                            .monospacedDigit().lineLimit(1).truncationMode(.middle)
                    }
                    .frame(width: 310)
                    .padding(22)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                    .shadow(radius: 12)
                }
            }
        }
        .frame(minWidth: 560, idealWidth: 620, minHeight: 420, idealHeight: 470, maxHeight: .infinity)
        .interactiveDismissDisabled(operation != nil)
        .task {
            sources = await Task.detached(priority: .userInitiated) { LocalModelSource.discover() }.value
            scanning = false
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
            scanning = true
            Task {
                defer { scanning = false }
                do {
                    let url = try result.get()
                    let source = try await Task.detached(priority: .userInitiated) { try LocalModelSource.folder(url) }.value
                    sources.removeAll { $0.id == source.id }
                    sources.insert(source, at: 0)
                    selection = source.id
                } catch { self.error = error.localizedDescription }
            }
        }
        .alert("Couldn’t Import Model", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") {}
        } message: { Text(error ?? "") }
    }

    private func startImport(_ source: LocalModelSource) {
        progress = .init(verifiedBytes: 0, totalBytes: source.size, currentFile: source.name)
        operation = Task {
            defer { operation = nil; progress = nil }
            do {
                try await manager.importModel(source) { update in
                    Task { @MainActor in
                        if operation != nil { progress = update }
                    }
                }
                onImport(source.video?.displayName ?? source.name)
                dismiss()
            } catch is CancellationError {
                return
            } catch { self.error = error.localizedDescription }
        }
    }
}
