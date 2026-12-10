import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import PhotosUI
#endif

struct MusicProjectParametersView: View {
    @Environment(\.projectStorage) private var storage
    private let maxReferenceImages = MusicProject.maximumReferenceImages
    @Bindable var project: MusicProject
    @State private var selectedInstruments: Set<MusicInstrument> = []
    @State private var showImagePicker = false
    @State private var pendingImageDeletion: Int?
    #if os(iOS)
    @State private var showPhotoPicker = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    #endif

    var body: some View {
        Form {
            basicInfoSection
            generalPromptSection
            musicalParametersSection
            instrumentsSection
            referenceImagesSection
        }
        .formStyle(.grouped)
        .navigationTitle(project.name)
        .onAppear {
            selectedInstruments = project.instrumentEnums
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
