import SwiftUI
import UniformTypeIdentifiers

struct VideoGenProjectParametersView: View {
    @Environment(\.projectStorage) private var storage
    @Bindable var project: VideoGenProject

    @State private var veoModels: [PickableModel] = []
    @State private var isLoadingModels = false
    @State private var modelsError: String?

    @State private var showFirstFramePicker = false
    @State private var showLastFramePicker = false
    @State private var showReferencePicker = false

    private var family: VeoModelFamily { project.veoFamily }

    /// Durations left after the model, resolution and reference-image
    /// constraints have all had their say.
    private var availableDurations: [VideoDuration] {
        family.durations(
            resolution: project.googleResolutionEnum,
            usingReferenceImages: !project.googleReferenceImagePaths.isEmpty,
            interpolating: project.googleFirstFrameImagePath != nil && project.googleLastFrameImagePath != nil
        )
    }

    var body: some View {
        Form {
            Section {
                Picker("Generate On", selection: Binding(
                    get: { project.generationLocationEnum },
                    set: { project.generationLocationEnum = $0; project.updatedAt = Date() }
                )) {
                    ForEach(VideoGenerationLocation.allCases) { Text($0.displayName).tag($0) }
                }
                .pickerStyle(.segmented)
            } footer: {
                if project.generationLocationEnum == .local {
                    Text("Runs entirely on this Mac with a downloaded model. No cloud credits are used.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if project.generationLocationEnum == .local {
                LocalVideoParametersSections(project: project)
            } else {
                cloudSections
            }
        }
        .formStyle(.grouped)
        // Attached to the Form rather than to each button so a section being
        // hidden by a capability check never tears down a presented picker.
        .fileImporter(
            isPresented: $showFirstFramePicker,
            allowedContentTypes: [.image],
            allowsMultipleSelection: false
        ) { handleFirstFrame($0) }
        .fileImporter(
            isPresented: $showLastFramePicker,
            allowedContentTypes: [.image],
            allowsMultipleSelection: false
        ) { handleLastFrame($0) }
        .fileImporter(
            isPresented: $showReferencePicker,
            allowedContentTypes: [.image],
            allowsMultipleSelection: true
        ) { handleReferenceImages($0) }
        .onAppear {
            if project.googleModel.isEmpty {
                let prefill = (try? AppConfig.loadFromKeychain())?.subscriptionVideoModel ?? ""
                if !prefill.isEmpty {
                    project.googleModel = prefill
                    VeoModelFamily.clamp(project)
                }
            }
            // The cloud model list needs the account; a local-only session
            // never asks for it.
            if project.generationLocationEnum == .cloud {
                Task { await loadVeoModels(forceRefresh: false) }
            }
        }
        .onChange(of: project.generationLocation) { _, _ in
            if project.generationLocationEnum == .cloud, veoModels.isEmpty {
                Task { await loadVeoModels(forceRefresh: false) }
            }
        }
        .onChange(of: project.googleFirstFrameImagePath) { _, _ in VeoModelFamily.clamp(project) }
        .onChange(of: project.googleLastFrameImagePath) { _, _ in VeoModelFamily.clamp(project) }
        .onChange(of: project.googleModel) { _, _ in
            VeoModelFamily.clamp(project)
            project.updatedAt = Date()
        }
        .onChange(of: project.googleResolution) { _, _ in
            VeoModelFamily.clamp(project)
            project.updatedAt = Date()
        }
    }

    @ViewBuilder
    private var cloudSections: some View {
        Section {
            TextEditor(text: $project.prompt)
                .frame(minHeight: 80)
                .font(.body)
        } header: {
            Text("Prompt")
        }

        if family != .gateway {
            Section {
                TextEditor(text: $project.negativePrompt)
                    .frame(minHeight: 44)
                    .font(.body)
            } header: {
                Text("Negative Prompt")
            } footer: {
                Text("What to keep out of the shot. Optional.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }

        modelSection
        parametersSection
        framesSection

        if family.supportsReferenceImages {
            referenceImagesSection
        }
    }

    // MARK: - Sections

    @ViewBuilder
    private var modelSection: some View {
        Section {
            HStack {
                Picker("Model", selection: $project.googleModel) {
                    if project.googleModel.isEmpty {
                        Text("Select a model").tag("")
                    } else if !veoModels.contains(where: { $0.id == project.googleModel }) {
                        Text(project.googleModel).tag(project.googleModel)
                    }
                    ForEach(veoModels) { model in
                        Text(model.displayName).tag(model.id)
                    }
                }

                Button {
                    Task { await loadVeoModels(forceRefresh: true) }
                } label: {
                    if isLoadingModels {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .disabled(isLoadingModels)
                .help("Refresh model list")
            }

            if let modelsError {
                Text(modelsError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        } header: {
            Text("Model")
        }
    }

    @ViewBuilder
    private var parametersSection: some View {
        Section {
            Picker("Aspect Ratio", selection: Binding(
                get: { project.googleAspectRatioEnum },
                set: { project.googleAspectRatioEnum = $0; project.updatedAt = Date() }
            )) {
                ForEach(VideoAspectRatio.allCases) { value in
                    Text(value.displayName).tag(value)
                }
            }

            Picker("Resolution", selection: Binding(
                get: { project.googleResolutionEnum },
                set: { project.googleResolutionEnum = $0; project.updatedAt = Date() }
            )) {
                ForEach(family.resolutions) { value in
                    Text(value.displayName).tag(value)
                }
            }

            Picker("Duration", selection: Binding(
                get: { project.googleDurationEnum },
                set: { project.googleDurationEnum = $0; project.updatedAt = Date() }
            )) {
                ForEach(availableDurations) { value in
                    Text(value.displayName).tag(value)
                }
            }
            .disabled(availableDurations.count <= 1)

            if !family.isOmni && family != .gateway {
                Picker("People", selection: Binding(
                    get: { project.googlePersonGenerationEnum },
                    set: { project.googlePersonGenerationEnum = $0; project.updatedAt = Date() }
                )) {
                    ForEach(VideoPersonGeneration.allCases) { value in
                        Text(value.displayName).tag(value)
                    }
                }
            }

            if family.supportsAudio {
                Toggle("Generate audio", isOn: $project.googleGenerateAudio)
            }

            if family.maxVideos > 1 {
                Stepper(
                    "Clips: \(project.googleNumberOfVideos)",
                    value: $project.googleNumberOfVideos,
                    in: 1...family.maxVideos
                )
            }

            if family.supportsSeed {
                Toggle("Use a fixed seed", isOn: $project.useSeed)
                if project.useSeed {
                    HStack {
                        Text("Seed")
                        Spacer()
                        TextField("Seed", value: $project.seed, format: .number)
                            #if os(macOS)
                            .textFieldStyle(.roundedBorder)
                            #else
                            .keyboardType(.numberPad)
                            #endif
                            .multilineTextAlignment(.trailing)
                            .frame(width: 120)
                    }
                }
            }
        } header: {
            Text("Video Parameters")
        } footer: {
            Text(constraintFooter)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var constraintFooter: LocalizedStringKey {
        if family == .gateway { return "Options follow what the selected model supports." }
        if family.isOmni { return "Native audio is included. Describe sound and people in the prompt. Frames and reference images are separate generation modes." }
        if !project.googleReferenceImagePaths.isEmpty {
            return "Reference images render 8-second clips only."
        }
        if project.googleResolutionEnum.requiresEightSeconds {
            return "1080p and 4K render 8-second clips only."
        }
        return "Options follow what the selected model supports."
    }

    @ViewBuilder
    private var framesSection: some View {
        Section {
            framePicker(
                title: "First frame",
                path: project.googleFirstFrameImagePath,
                showPicker: $showFirstFramePicker,
                onRemove: {
                    project.googleFirstFrameImagePath = nil
                    project.updatedAt = Date()
                }
            )

            framePicker(
                title: "Last frame",
                path: project.googleLastFrameImagePath,
                showPicker: $showLastFramePicker,
                onRemove: {
                    project.googleLastFrameImagePath = nil
                    project.updatedAt = Date()
                }
            )
            .disabled((family.isOmni || family == .gateway) && project.googleFirstFrameImagePath == nil)
        } header: {
            Text("Frames")
        } footer: {
            Text("Optional. A first frame animates that image; adding a last frame makes the model interpolate between the two.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func framePicker(
        title: LocalizedStringKey,
        path: String?,
        showPicker: Binding<Bool>,
        onRemove: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 12) {
            thumbnail(path: path)

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                Button("Choose…") { showPicker.wrappedValue = true }
                    .buttonStyle(.borderless)
                    .disabled(family.isOmni && !project.googleReferenceImagePaths.isEmpty)
            }

            Spacer()

            if path != nil {
                Button("Remove", role: .destructive, action: onRemove)
                    .buttonStyle(.borderless)
            }
        }
    }

    @ViewBuilder
    private func thumbnail(path: String?) -> some View {
        if let path, let image = Image(contentsOfFile: storage.absoluteURL(for: path)) {
            image
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: 64, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: 6))
        } else {
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.secondary.opacity(0.15))
                .frame(width: 64, height: 64)
                .overlay(Image(systemName: "photo").foregroundStyle(.secondary))
        }
    }

    @ViewBuilder
    private var referenceImagesSection: some View {
        Section {
            if project.googleReferenceImagePaths.isEmpty {
                Text("No reference images.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(project.googleReferenceImagePaths, id: \.self) { path in
                            thumbnail(path: path)
                                .contextMenu {
                                    Button("Remove", role: .destructive) {
                                        removeReferenceImage(path)
                                    }
                                }
                        }
                    }
                }
            }

            Button {
                showReferencePicker = true
            } label: {
                Label("Add Reference Images", systemImage: "photo.on.rectangle.angled")
            }
            .disabled(project.googleReferenceImagePaths.count >= family.maxReferenceImages || (family.isOmni && (project.googleFirstFrameImagePath != nil || project.googleLastFrameImagePath != nil)))
        } header: {
            Text("Reference Images")
        } footer: {
            Text("Keeps characters or objects consistent across shots. Describe how to use the images in your prompt.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Import handlers

    private func handleFirstFrame(_ result: Result<[URL], Error>) {
        importSingle(result) { path in
            if let old = project.googleFirstFrameImagePath { storage.deleteFile(at: old) }
            project.googleFirstFrameImagePath = path
        }
    }

    private func handleLastFrame(_ result: Result<[URL], Error>) {
        importSingle(result) { path in
            if let old = project.googleLastFrameImagePath { storage.deleteFile(at: old) }
            project.googleLastFrameImagePath = path
        }
    }

    private func importSingle(_ result: Result<[URL], Error>, apply: (String) -> Void) {
        guard case .success(let urls) = result, let url = urls.first else { return }
        guard url.startAccessingSecurityScopedResource() else { return }
        defer { url.stopAccessingSecurityScopedResource() }
        guard let path = try? storage.copyImage(from: url) else { return }
        apply(path)
        VeoModelFamily.clamp(project)
        project.updatedAt = Date()
    }

    private func handleReferenceImages(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result else { return }
        for url in urls.prefix(max(0, family.maxReferenceImages - project.googleReferenceImagePaths.count)) {
            guard url.startAccessingSecurityScopedResource() else { continue }
            defer { url.stopAccessingSecurityScopedResource() }
            if let path = try? storage.copyImage(from: url) {
                project.googleReferenceImagePaths.append(path)
            }
        }
        // Reference images force an 8-second clip.
        VeoModelFamily.clamp(project)
        project.updatedAt = Date()
    }

    private func removeReferenceImage(_ path: String) {
        storage.deleteFile(at: path)
        project.googleReferenceImagePaths.removeAll { $0 == path }
        VeoModelFamily.clamp(project)
        project.updatedAt = Date()
    }

    @MainActor
    private func loadVeoModels(forceRefresh: Bool) async {
        guard AuthManager.shared.isAuthenticated else {
            modelsError = "Sign in to your RxLab account to load video models."
            return
        }
        isLoadingModels = true
        modelsError = nil
        defer { isLoadingModels = false }
        do {
            veoModels = try await BackendModelCatalog.shared.models(
                capability: .video,
                forceRefresh: forceRefresh
            )
        } catch {
            modelsError = error.localizedDescription
        }
    }
}
