import SwiftUI

struct HuggingFaceBrowser: View {
    let manager: LocalVideoModelManager
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var category = "text-to-video"
    @State private var results: [HuggingFaceCatalog.Result] = []
    @State private var selection: String?
    @State private var variants: [HubModelPackage] = []
    @State private var variantID = ""
    @State private var searchError: String?
    @State private var detailError: String?
    @State private var searching = false
    @State private var retry = 0

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    TextField("Search or paste a Hugging Face URL or owner/model", text: $query)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { retry += 1 }
                    Picker("Category", selection: $category) {
                        Text("All tasks").tag("")
                        Text("Text to video").tag("text-to-video")
                        Text("Image to video").tag("image-to-video")
                        Text("Text to image").tag("text-to-image")
                        Text("Image to image").tag("image-to-image")
                        Text("Audio").tag("text-to-audio")
                        Text("Speech").tag("text-to-speech")
                        Text("Transcription").tag("automatic-speech-recognition")
                        Text("Text generation").tag("text-generation")
                    }
                    .labelsHidden()
                    .frame(width: 160)
                    .disabled(!query.isEmpty)
                }
                .padding()
                Divider()
                HSplitView {
                    List(results, selection: $selection) { result in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(result.id.components(separatedBy: "/").last ?? result.id)
                                .font(.headline).lineLimit(2)
                            HStack {
                                Text(result.id.components(separatedBy: "/").first ?? "").lineLimit(1)
                                Spacer()
                                if let count = result.downloads {
                                    Label(count.formatted(.number.notation(.compactName)), systemImage: "arrow.down.circle")
                                }
                            }
                            .font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 5)
                        .tag(result.id)
                    }
                    .listStyle(.sidebar)
                    .frame(minWidth: 260, idealWidth: 300, maxWidth: 380)
                    .overlay {
                        if searching { ProgressView().controlSize(.small) }
                        else if let searchError { failure(searchError) }
                        else if results.isEmpty { ContentUnavailableView.search(text: query) }
                    }
                    Group {
                        if let package = variants.first(where: { $0.id == variantID }), selection != nil {
                            details(package)
                        } else if let detailError {
                            failure(detailError)
                        } else if selection != nil {
                            ProgressView("Loading model files…")
                        } else {
                            ContentUnavailableView("Select a model", systemImage: "shippingbox")
                        }
                    }
                    .frame(minWidth: 390, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle("Add from Hugging Face")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
        .frame(minWidth: 760, idealWidth: 840, minHeight: 520, idealHeight: 570, maxHeight: .infinity)
        .task(id: [category, query, String(retry)]) { await search() }
        .task(id: selection) {
            variants = []
            detailError = nil
            guard let selection else { return }
            do {
                let value = try await HuggingFaceCatalog.package(selection)
                if !Task.isCancelled {
                    variants = value.variants
                    variantID = variants.first?.id ?? ""
                }
            } catch {
                if !Task.isCancelled { detailError = error.localizedDescription }
            }
        }
    }

    private func search() async {
        searchError = nil
        searching = true
        results = []
        selection = nil
        defer { if !Task.isCancelled { searching = false } }
        do {
            let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
            if !term.isEmpty { try await Task.sleep(for: .milliseconds(350)) }
            if let id = HuggingFaceCatalog.repositoryID(term) {
                results = [.init(id: id, pipeline_tag: nil, downloads: nil)]
            } else {
                let found = try await HuggingFaceCatalog.search(term, task: term.isEmpty ? category : "")
                try Task.checkCancellation()
                results = found
            }
            selection = results.first?.id
        } catch {
            if !Task.isCancelled { searchError = error.localizedDescription }
        }
    }

    private func failure(_ message: String) -> some View {
        VStack(spacing: 12) {
            Text(message).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button("Try Again") { retry += 1 }
        }
        .padding()
    }

    private func details(_ model: HubModelPackage) -> some View {
        let video = LocalVideoModelCatalog.all.first { $0.repository.lowercased() == model.repository.lowercased() && $0.revision == model.revision }
        let target: any ModelPackage = video.map { $0 as any ModelPackage } ?? model
        let exists = manager.packages.contains { $0.id == model.id }
        return VStack(alignment: .leading, spacing: 12) {
            Text(model.repository).font(.title2.bold()).textSelection(.enabled)
            Link("View on Hugging Face ↗", destination: HuggingFaceCatalog.base.appending(path: model.repository))
            HStack {
                Text(model.task ?? "Model")
                Spacer()
                Text(String(model.revision.prefix(7))).monospaced()
            }
            .foregroundStyle(.secondary)
            if variants.count > 1 {
                Picker("GGUF variant", selection: $variantID) {
                    ForEach(variants) { choice in
                        Text(choice.variant ?? choice.repository).tag(choice.id)
                    }
                }
                .lineLimit(1)
                .truncationMode(.middle)
            }
            Divider()
            HStack {
                Text("\(target.files.count) files").font(.headline)
                Spacer()
                Text(size(target.downloadSize)).font(.headline.monospacedDigit())
            }
            ScrollView {
                LazyVStack(spacing: 9) {
                    ForEach(target.files, id: \.path) { file in
                        HStack {
                            Text(file.path).lineLimit(1).truncationMode(.middle).help(file.path)
                            Spacer()
                            Text(size(file.size)).foregroundStyle(.secondary).monospacedDigit()
                        }.font(.callout)
                    }
                }
            }
            Divider()
            if video == nil {
                Label("Download only. Film Studio has no renderer for this revision.", systemImage: "info.circle")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Text("\(size(manager.availableDiskBytes())) available").foregroundStyle(.secondary)
                Spacer()
                Button(exists || manager.activeInstallation(target) != nil ? "In Library" : "Download") {
                    do {
                        if let video { manager.install(video) }
                        else { try manager.add(model) }
                        dismiss()
                    } catch {
                        variants = []
                        detailError = error.localizedDescription
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(exists || manager.phase(for: target).isBusy || manager.activeInstallation(target) != nil)
            }
        }
        .padding(20)
    }

    private func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
