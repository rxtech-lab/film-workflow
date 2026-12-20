import SwiftUI
import Textual

struct HuggingFaceBrowser: View {
    let manager: LocalVideoModelManager
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var category = "text-to-video"
    @State private var categories: [HuggingFaceCatalog.Category] = []
    @State private var cursor: String?
    @State private var requestedCursor: String?
    @State private var results: [HuggingFaceCatalog.Result] = []
    @State private var selection: String?
    @State private var card: HuggingFaceCatalog.ModelCard?
    @State private var searchError: String?
    @State private var detailError: String?
    @State private var searching = false
    @State private var retry = 0

    init(manager: LocalVideoModelManager, initialQuery: String = "") {
        self.manager = manager
        _query = State(initialValue: initialQuery)
    }

    var body: some View {
        let screen = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1440, height: 900)
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    TextField("Search or paste a Hugging Face URL or owner/model", text: $query)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { retry += 1 }
                    Picker("Category", selection: $category) {
                        Text("All tasks").tag("")
                        if categories.isEmpty {
                            Text("Text to video").tag("text-to-video")
                            Text("Image to video").tag("image-to-video")
                        }
                        ForEach(categories) { task in Text(task.label).tag(task.id) }
                    }
                    .labelsHidden()
                    .frame(width: 220)
                    .disabled(HuggingFaceCatalog.repositoryID(query) != nil)
                }
                .padding()
                Divider()
                HSplitView {
                    List(selection: $selection) {
                        ForEach(results) { result in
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
                        if let cursor {
                            Button("Load More") { requestedCursor = cursor }
                                .disabled(searching)
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .listStyle(.sidebar)
                    .frame(minWidth: 260, idealWidth: 320, maxWidth: 360)
                    .overlay {
                        if searching { ProgressView().controlSize(.small) }
                        else if let searchError { failure(searchError) }
                        else if results.isEmpty { ContentUnavailableView.search(text: query) }
                    }
                    Group {
                        if let card, selection != nil {
                            HuggingFaceModelDetail(card: card, manager: manager)
                                .id(card.repository + card.revision)
                        } else if let detailError {
                            failure(detailError)
                        } else if selection != nil {
                            ProgressView("Loading model files…")
                        } else {
                            ContentUnavailableView("Select a model", systemImage: "shippingbox")
                        }
                    }
                    .frame(minWidth: 480, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle("Add from Hugging Face")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
        .frame(minWidth: min(1100, screen.width - 80), maxWidth: .infinity,
               minHeight: min(760, screen.height - 120), maxHeight: .infinity)
        .task { categories = (try? await HuggingFaceCatalog.categories()) ?? [] }
        .task(id: [category, query, String(retry)]) { await search() }
        .task(id: requestedCursor) {
            if let requestedCursor { await search(after: requestedCursor) }
        }
        .task(id: selection) {
            card = nil
            detailError = nil
            guard let selection else { return }
            do {
                let value = try await HuggingFaceCatalog.modelCard(selection)
                try Task.checkCancellation()
                card = value
            } catch {
                if !Task.isCancelled { detailError = error.localizedDescription }
            }
        }
    }

    private func search(after page: String? = nil) async {
        searchError = nil
        searching = true
        if page == nil {
            cursor = nil
            requestedCursor = nil
            results = []
            selection = nil
        }
        defer { if !Task.isCancelled { searching = false } }
        do {
            let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
            if page == nil && !term.isEmpty { try await Task.sleep(for: .milliseconds(350)) }
            if let id = HuggingFaceCatalog.repositoryID(term) {
                results = [.init(id: id, pipeline_tag: nil, downloads: nil)]
            } else {
                let found = try await HuggingFaceCatalog.search(term, task: category, cursor: page)
                try Task.checkCancellation()
                guard requestedCursor == page else { return }
                var seen = Set(results.map(\.id))
                results += found.models.filter { seen.insert($0.id).inserted }
                cursor = found.cursor
            }
            if page == nil { selection = results.first?.id }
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
}

private struct HuggingFaceModelDetail: View {
    let card: HuggingFaceCatalog.ModelCard
    let manager: LocalVideoModelManager
    private let variants: [HubModelPackage]
    @Environment(\.dismiss) private var dismiss
    @State private var variantID: String
    @State private var showFiles = false
    @State private var readme: String?
    @State private var loading = true
    @State private var readmeError: String?
    @State private var retry = 0
    @State private var installError: String?

    init(card: HuggingFaceCatalog.ModelCard, manager: LocalVideoModelManager) {
        self.card = card
        self.manager = manager
        let variants = card.package?.variants ?? []
        self.variants = variants
        _variantID = State(initialValue: variants.first?.id ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text(card.repository).font(.title2.bold()).textSelection(.enabled)
                Spacer()
                Link("View on Hugging Face ↗", destination: card.url).fixedSize()
            }
            HStack(spacing: 14) {
                if let task = card.task { Text(task) }
                if let library = card.library { Text(library) }
                if let license = card.license { Label(license, systemImage: "doc.text") }
                Spacer()
                if let count = card.downloads {
                    Label(count.formatted(.number.notation(.compactName)), systemImage: "arrow.down.circle")
                }
                if let likes = card.likes { Label(likes.formatted(), systemImage: "heart") }
                Text(String(card.revision.prefix(7))).monospaced().help(card.revision)
            }
            .font(.callout)
            .foregroundStyle(.secondary)

            if let model = variants.first(where: { $0.id == variantID }) {
                details(model)
            } else {
                Divider()
                modelCard
                Divider()
                Text(CatalogError.noWeights.localizedDescription).foregroundStyle(.secondary)
            }
        }
        .padding(20)
        .task(id: retry) {
            loading = true
            readmeError = nil
            defer { if !Task.isCancelled { loading = false } }
            do {
                let body = try await card.readme()
                try Task.checkCancellation()
                readme = body
            } catch {
                if !Task.isCancelled { readmeError = error.localizedDescription }
            }
        }
        .alert("Couldn’t Add Model", isPresented: Binding(get: { installError != nil }, set: { if !$0 { installError = nil } })) {
            Button("OK") { installError = nil }
        } message: { Text(installError ?? "") }
    }

    private var modelCard: some View {
        Group {
            if loading {
                ProgressView("Loading README…")
            } else if let readmeError {
                VStack {
                    Text(readmeError).foregroundStyle(.secondary)
                    Button("Try Again") { retry += 1 }
                }
            } else if let readme {
                ScrollView {
                    StructuredText(markdown: readme, baseURL: card.contentURL)
                        .textual.structuredTextStyle(.gitHub)
                        .textual.textSelection(.enabled)
                        .textual.imageAttachmentLoader(ModelCardImageLoader())
                        .environment(\.openURL, OpenURLAction { url in
                            ["https", "http"].contains(url.scheme) ? .systemAction : .discarded
                        })
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.trailing, 10)
                }
            } else {
                ContentUnavailableView("No README", systemImage: "doc.text")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func details(_ model: HubModelPackage) -> some View {
        let video = LocalVideoModelCatalog.bundled.first { $0.repository.lowercased() == model.repository.lowercased() && $0.revision == model.revision }
        let target: any ModelPackage = video.map { $0 as any ModelPackage } ?? model
        let exists = manager.packages.contains { $0.id == model.id } || manager.activeInstallation(target) != nil
        Picker("Model details", selection: $showFiles) {
            Text("Model Card").tag(false)
            Text("Files").tag(true)
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        if showFiles {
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
            .id(variantID)
        } else {
            modelCard
        }
        Divider()
        if variants.count > 1 {
            Picker("GGUF variant", selection: $variantID) {
                ForEach(variants) { choice in
                    Text(choice.variant ?? choice.repository).tag(choice.id)
                }
            }
            .lineLimit(1)
            .truncationMode(.middle)
        }
        if let candidate = video ?? model.videoModel {
            let engine = candidate.pythonRuntime?.engine ?? "MLX"
            Label(candidate.pythonRuntime == nil ? String(localized: "Local video · MLX") :
                  String(localized: "Local video · \(engine) · Setup checks compatibility after download."),
                  systemImage: "film")
                .font(.callout).foregroundStyle(.secondary)
        } else {
            Label("Download only. No compatible local video pipeline found.", systemImage: "info.circle")
                .font(.callout).foregroundStyle(.secondary)
        }
        HStack {
            Text("\(target.files.count) files").font(.headline)
            Text(size(target.downloadSize)).font(.headline.monospacedDigit())
            Spacer()
            Text("\(size(manager.availableDiskBytes())) available").foregroundStyle(.secondary)
            Button(exists ? "In Library" : "Download") {
                do {
                    if let video { manager.install(video) }
                    else { try manager.add(model) }
                    dismiss()
                } catch {
                    installError = error.localizedDescription
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(exists || manager.phase(for: target).isBusy)
        }
    }

    private func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

// Public model cards must not load local files or contact arbitrary image hosts.
private nonisolated struct ModelCardImageLoader: AttachmentLoader {
    func attachment(for url: URL, text: String, environment: ColorEnvironmentValues) async throws -> some Attachment {
        guard url.scheme == "https", LocalVideoModelCatalog.isAllowedDownloadHost(url.host) else {
            throw URLError(.unsupportedURL)
        }
        return try await URLAttachmentLoader.image().attachment(for: url, text: text, environment: environment)
    }
}
