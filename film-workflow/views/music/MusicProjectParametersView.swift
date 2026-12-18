import RxAuthSwift
import SwiftData
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import PhotosUI
#endif

struct MusicProjectParametersView: View {
    @Environment(\.projectStorage) private var storage
    private let maxReferenceImages = MusicProject.maximumReferenceImages
    @Bindable var project: MusicProject
    @State private var defaultModel = ""
    @State private var models: [PickableModel]?
    @State private var catalogError: String?
    @State private var refreshing = false
    @State private var selectedInstruments: Set<MusicInstrument> = []
    @State private var showImagePicker = false
    @State private var pendingImageDeletion: Int?
    #if os(iOS)
    @State private var showPhotoPicker = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    #endif

    private var input: MusicInput { project.musicInput(defaultModel: defaultModel) }

    var body: some View {
        Form {
            basicInfoSection
            modelSection
            generalPromptSection
            musicalParametersSection
            instrumentsSection
            if input.supportsAudio {
                MusicAudioReferenceSection(project: project)
                    .id(project.id)
            } else if input.supportsImages {
                referenceImagesSection
            }
        }
        .formStyle(.grouped)
        .navigationTitle(project.name)
        .onAppear {
            defaultModel = (try? AppConfig.loadFromKeychain())?.subscriptionMusicModel ?? ""
            selectedInstruments = project.instrumentEnums
        }
        .onReceive(NotificationCenter.default.publisher(for: AppConfig.musicModelChanged)) { notification in
            defaultModel = notification.object as? String ?? ""
        }
        .task(id: AuthManager.shared.currentUser?.id) {
            models = nil
            refreshing = false
            await loadModels(refresh: false)
        }
        .onChange(of: project.subscriptionModel) { _, _ in
            project.updatedAt = Date()
        }
        #if os(iOS)
        .sensoryFeedback(.selection, trigger: project.subscriptionModel)
        #endif
        .onChange(of: project.referenceImagePaths) { _, _ in
            project.updatedAt = Date()
        }
        .onChange(of: selectedInstruments) { _, newValue in
            project.instrumentEnums = newValue
        }
        .fileImporter(
            isPresented: $showImagePicker,
            allowedContentTypes: [.image],
            allowsMultipleSelection: true
        ) { result in
            handleImageImport(result)
        }
        #if os(iOS)
        .photosPicker(
            isPresented: $showPhotoPicker,
            selection: $selectedPhotoItems,
            maxSelectionCount: max(0, maxReferenceImages - project.referenceImagePaths.count),
            matching: .images
        )
        .onChange(of: selectedPhotoItems) { _, newItems in
            handlePhotoImport(newItems)
        }
        #endif
        .confirmationDialog(
            "Delete this reference image?",
            isPresented: Binding(
                get: { pendingImageDeletion != nil },
                set: { if !$0 { pendingImageDeletion = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingImageDeletion
        ) { index in
            Button("Delete Image", role: .destructive) {
                removeImage(at: index)
                pendingImageDeletion = nil
            }
            Button("Cancel", role: .cancel) { pendingImageDeletion = nil }
        } message: { _ in
            Text("The stored reference image file will be permanently deleted.")
        }
    }

    // MARK: - Sections

    private var basicInfoSection: some View {
        Section("Basic Info") {
            TextField("Project Name", text: $project.name)

            Picker("Input Mode", selection: $project.inputModeEnum) {
                ForEach(InputMode.allCases) { mode in
                    Text(mode.localizedName).tag(mode)
                }
            }
        }
    }

    private var modelSection: some View {
        Section {
            SubscriptionModelPicker(
                title: "Music model", emptyLabel: "Use app default",
                models: models ?? [], isCatalogLoaded: models != nil, selection: $project.subscriptionModel
            )
            if project.subscriptionModel.isEmpty {
                Text(verbatim: models?.first { $0.id == input.model }?.displayName ?? input.model)
                    .font(.caption).foregroundStyle(.secondary)
            }
            if SubscriptionModelPicker.isUnavailable(input.model, in: models ?? [], isCatalogLoaded: models != nil) {
                UnavailableModelWarning(model: input.model, capability: .music)
            }
            if let catalogError {
                Text(catalogError).font(.caption).foregroundStyle(.red)
            }
            Button("Refresh model list") {
                Task { await loadModels(refresh: true) }
            }
            .disabled(refreshing || !AuthManager.shared.isAuthenticated)
        } footer: {
            if input.supportsAudio && !project.referenceImagePaths.isEmpty {
                Text("Your saved images are only used with Lyria 3.5.")
            } else if input.supportsImages && project.referenceAudioPath != nil {
                Text("Your saved audio is only used with Lyria 4.")
            }
        }
        .overlay { if refreshing { ProgressView().controlSize(.small) } }
    }

    @MainActor
    private func loadModels(refresh: Bool) async {
        let auth = AuthManager.shared
        let account = auth.currentUser?.id
        catalogError = nil
        guard auth.isAuthenticated else { return }
        refreshing = true
        defer { if account == auth.currentUser?.id { refreshing = false } }
        do {
            let rows = try await BackendModelCatalog.shared.models(capability: .music, forceRefresh: refresh)
            guard !Task.isCancelled, account == auth.currentUser?.id else { return }
            models = rows
        } catch {
            guard !Task.isCancelled, account == auth.currentUser?.id else { return }
            catalogError = error.localizedDescription
        }
    }

    private var generalPromptSection: some View {
        Section {
            TextField("", text: $project.generalPrompt, axis: .vertical)
                .lineLimit(3...6)
                .textFieldStyle(.plain)
                .multilineTextAlignment(.leading)
                .labelsHidden()
                .frame(maxWidth: .infinity, alignment: .leading)
        } header: {
            Text("Overall Vibe")
        } footer: {
            Text("Sets the overall feeling or atmosphere of the music. Included at the top of the generated prompt.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var musicalParametersSection: some View {
        Section("Musical Parameters") {
            Picker("Genre", selection: $project.genreEnum) {
                ForEach(MusicGenre.allCases) { genre in
                    Text(genre.localizedName).tag(genre)
                }
            }

            Picker("Mood", selection: $project.moodEnum) {
                ForEach(Mood.allCases) { mood in
                    Text(mood.localizedName).tag(mood)
                }
            }

            Picker("BPM", selection: $project.bpmPreset) {
                ForEach(BPMPreset.allCases) { bpm in
                    Text(bpm.displayName).tag(bpm)
                }
            }

            Picker("Key / Scale", selection: $project.keyScaleEnum) {
                ForEach(KeyScale.allCases) { key in
                    Text(key.localizedName).tag(key)
                }
            }

            Picker("Duration", selection: $project.musicLengthEnum) {
                ForEach(MusicLength.allCases) { length in
                    Text(verbatim: length.rawValue).tag(length)
                }
            }

            Picker("Type", selection: $project.generationTypeEnum) {
                ForEach(GenerationType.allCases) { type in
                    Text(type.localizedName).tag(type)
                }
            }

            Picker("Output Format", selection: $project.outputFormatEnum) {
                ForEach(AudioFormat.allCases) { format in
                    Text(verbatim: format.displayName).tag(format)
                }
            }

            if project.generationTypeEnum == .withLyrics {
                Picker("Lyrics Language", selection: $project.lyricsLanguageEnum) {
                    ForEach(LyricsLanguage.allCases) { lang in
                        Text(lang.localizedName).tag(lang)
                    }
                }
            }
        }
    }

    private var instrumentsSection: some View {
        Section("Instruments") {
            LazyVGrid(columns: [
                GridItem(.adaptive(minimum: 150), alignment: .leading)
            ], alignment: .leading, spacing: 8) {
                ForEach(MusicInstrument.allCases) { instrument in
                    Toggle(instrument.localizedName, isOn: Binding(
                        get: { selectedInstruments.contains(instrument) },
                        set: { isOn in
                            if isOn {
                                selectedInstruments.insert(instrument)
                            } else {
                                selectedInstruments.remove(instrument)
                            }
                        }
                    ))
                    #if os(macOS)
                    .toggleStyle(.checkbox)
                    #else
                    .toggleStyle(.switch)
                    .padding(.vertical, 6)
                    #endif
                }
            }
        }
    }

    private var referenceImagesSection: some View {
        Section("Reference Images") {
            if !project.referenceImagePaths.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Array(project.referenceImagePaths.enumerated()), id: \.offset) { index, path in
                            let url = storage.absoluteURL(for: path)
                            ZStack(alignment: .topTrailing) {
                                if let image = Image(contentsOfFile: url) {
                                    image
                                        .resizable()
                                        .aspectRatio(contentMode: .fill)
                                        .frame(width: 100, height: 100)
                                        .clipShape(RoundedRectangle(cornerRadius: 8))
                                }

                                Button {
                                    pendingImageDeletion = index
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.white, .red)
                                }
                                .buttonStyle(.borderless)
                                .padding(4)
                            }
                        }
                    }
                }
                .frame(height: 110)
            }

            #if os(iOS)
            Menu {
                Button {
                    showPhotoPicker = true
                } label: {
                    Label("Photo Library", systemImage: "photo.on.rectangle")
                }
                Button {
                    showImagePicker = true
                } label: {
                    Label("Files", systemImage: "folder")
                }
            } label: {
                Label("Add Images", systemImage: "photo.on.rectangle.angled")
            }
            .disabled(project.referenceImagePaths.count >= maxReferenceImages)
            #else
            Button {
                showImagePicker = true
            } label: {
                Label("Add Images", systemImage: "photo.on.rectangle.angled")
            }
            .disabled(project.referenceImagePaths.count >= maxReferenceImages)
            #endif

            if project.referenceImagePaths.count >= maxReferenceImages {
                Text("Flowcy accepts up to four reference images per track.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Actions

    private func handleImageImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            let remaining = maxReferenceImages - project.referenceImagePaths.count
            for url in urls.prefix(max(0, remaining)) {
                guard url.startAccessingSecurityScopedResource() else { continue }
                defer { url.stopAccessingSecurityScopedResource() }
                if let relativePath = try? storage.copyImage(from: url) {
                    project.referenceImagePaths.append(relativePath)
                }
            }
        case .failure:
            break
        }
    }

    #if os(iOS)
    private func handlePhotoImport(_ items: [PhotosPickerItem]) {
        let remaining = maxReferenceImages - project.referenceImagePaths.count
        guard remaining > 0 else {
            selectedPhotoItems = []
            return
        }
        let itemsToImport = Array(items.prefix(remaining))
        Task {
            for item in itemsToImport {
                do {
                    guard let data = try await item.loadTransferable(type: Data.self) else { continue }
                    let relativePath: String
                    if let ext = preferredImageExtension(from: item), !ext.isEmpty {
                        relativePath = try storage.saveImage(data, fileExtension: ext)
                    } else {
                        relativePath = try storage.saveImage(data)
                    }
                    await MainActor.run {
                        project.referenceImagePaths.append(relativePath)
                    }
                } catch {
                    #if DEBUG
                    print("Failed to import photo item: \(error)")
                    #endif
                }
            }
            await MainActor.run {
                selectedPhotoItems = []
            }
        }
    }

    private func preferredImageExtension(from item: PhotosPickerItem) -> String? {
        item.supportedContentTypes
            .first(where: { $0.conforms(to: .image) })?
            .preferredFilenameExtension
    }
    #endif

    private func removeImage(at index: Int) {
        let path = project.referenceImagePaths.remove(at: index)
        storage.deleteFile(at: path)
    }
}

private struct MusicAudioReferenceSection: View {
    @Environment(\.projectStorage) private var storage
    @Bindable var project: MusicProject
    @State private var picking = false
    @State private var importing = false
    @State private var deleting = false
    @State private var errorMessage: String?

    var body: some View {
        Section {
            if let path = project.referenceAudioPath {
                Label(project.referenceAudioName ?? storage.absoluteURL(for: path).lastPathComponent,
                      systemImage: "waveform")
                Button("Remove Audio", role: .destructive) { deleting = true }
                    .confirmationDialog("Delete the stored copy of this audio?", isPresented: $deleting,
                                        titleVisibility: .visible) {
                        Button("Delete", role: .destructive) {
                            project.referenceAudioPath = nil
                            project.referenceAudioName = nil
                            project.updatedAt = Date()
                            storage.deleteFile(at: path)
                        }
                    }
            } else {
                Button("Add Audio") { picking = true }
                    .disabled(importing)
                    .overlay { if importing { ProgressView().controlSize(.small) } }
                    .fileImporter(isPresented: $picking, allowedContentTypes: [.mp3, .wav]) { result in
                        Task { await importAudio(result) }
                    }
                    .alert("Error", isPresented: Binding(
                        get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }
                    )) { Button("OK") {} } message: { Text(errorMessage ?? "") }
            }
        } header: {
            Text("Reference Audio")
        } footer: {
            Text("Optional instrumental MP3 or WAV, 3–300 seconds, up to 12 MB.")
        }
        #if os(iOS)
        .sensoryFeedback(.success, trigger: project.referenceAudioPath)
        .sensoryFeedback(.error, trigger: errorMessage) { _, value in value != nil }
        #endif
    }

    @MainActor
    private func importAudio(_ result: Result<URL, Error>) async {
        importing = true
        defer { importing = false }
        do {
            let url = try result.get()
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let audio = try await MusicReferenceAudio.read(url)
            guard project.referenceAudioPath == nil, !project.isDeleted else { return }
            project.referenceAudioPath = try storage.saveAudio(audio.data, extension: url.pathExtension)
            project.referenceAudioName = url.lastPathComponent
            project.updatedAt = Date()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
