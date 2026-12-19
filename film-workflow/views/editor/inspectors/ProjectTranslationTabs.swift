import SwiftData
import SwiftUI

// MARK: - Remotion Translation Tab

struct RemotionTranslationTab: View {
    @Bindable var project: RemotionProject
    let context: InspectorContext

    @Environment(\.modelContext) private var modelContext
    @State private var translationCoordinator = TranslationCoordinator.shared
    @State private var removingLanguage: String?

    private var languages: [String] { project.supportedLanguages }
    private var pendingLanguages: [String] {
        translationCoordinator.pendingLanguages(for: project.libraryItemID, in: context.document.id)
    }

    var body: some View {
        Form {
            Section {
                Picker("Active Language", selection: Binding(
                    get: { project.effectiveLanguage(project.activeLanguage) },
                    set: { setActiveLanguage($0) }
                )) {
                    Text(ProjectLanguageBadge.displayName("", sourceLanguage: project.sourceLanguage)).tag("")
                    ForEach(languages, id: \.self) { code in
                        Text(CaptionTranslationAvailability.displayName(code)).tag(code)
                    }
                }
                .accessibilityIdentifier("remotion.translation.activeLanguage")

                CaptionLanguagePicker(title: "Source Language", language: project.sourceLanguage) { code in
                    project.sourceLanguage = code
                    project.updatedAt = Date()
                    try modelContext.save()
                }
            } header: {
                Text("Active Language")
            } footer: {
                Text("Switches which language variant previews in the library, opens in the Elements/Source editors, and exports on its own. Sequences choose their own language.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                if languages.isEmpty && pendingLanguages.isEmpty {
                    Text("Only the original language is available.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(languages.filter { !pendingLanguages.contains($0) }, id: \.self) { code in
                        languageRow(code)
                    }
                    ForEach(pendingLanguages, id: \.self) { code in
                        PendingTranslationRow(code: code)
                    }
                }
                Button {
                    context.state.openTranslationSheet(for: .remotion(project.id))
                } label: {
                    Label("Add Language…", systemImage: "plus")
                }
                .accessibilityIdentifier("remotion.translation.add")
            } header: {
                Text("Supported Languages")
            }
        }
        .formStyle(.grouped)
        .confirmationDialog(
            "Remove this translation?",
            isPresented: Binding(get: { removingLanguage != nil }, set: { if !$0 { removingLanguage = nil } }),
            titleVisibility: .visible,
            presenting: removingLanguage
        ) { code in
            Button("Remove", role: .destructive) {
                project.removeTranslation(code, context: modelContext)
                removingLanguage = nil
            }
            Button("Cancel", role: .cancel) { removingLanguage = nil }
        } message: { code in
            Text("The \(CaptionTranslationAvailability.displayName(code)) variant and its cached renders will be deleted. The original composition stays untouched.")
        }
    }

    private func languageRow(_ code: String) -> some View {
        let variant = project.translation(for: code)
        let isActive = project.effectiveLanguage(project.activeLanguage) == code
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(CaptionTranslationAvailability.displayName(code))
                    .font(.callout.weight(.medium))
                Text(code)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                Spacer()
                if isActive {
                    Text("Active")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                }
            }
            if let variant {
                let producer = variant.producerDescription
                Text(producer.isEmpty
                     ? "Updated \(variant.updatedAt.formatted(date: .abbreviated, time: .shortened))"
                     : "Updated with \(producer) · \(variant.updatedAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 12) {
                if !isActive {
                    Button("Switch to") { setActiveLanguage(code) }
                }
                Button("Update…") {
                    context.state.openTranslationSheet(for: .remotion(project.id), language: code)
                }
                Button("Remove", role: .destructive) { removingLanguage = code }
            }
            .buttonStyle(.borderless)
            .font(.caption)
        }
        .padding(.vertical, 2)
    }

    private func setActiveLanguage(_ code: String) {
        guard project.activeLanguage != code else { return }
        project.activeLanguage = code
        project.updatedAt = Date()
        try? modelContext.save()
        NotificationCenter.default.post(name: .remotionPreviewChanged, object: nil,
                                        userInfo: ["directory": project.projectDir.standardizedFileURL])
    }
}

// MARK: - Narrative Translation Tab

struct NarrativeTranslationTab: View {
    @Bindable var project: NarrativeProject
    let context: InspectorContext

    @Environment(\.modelContext) private var modelContext
    @State private var translationCoordinator = TranslationCoordinator.shared
    @State private var removingLanguage: String?
    @State private var generatingLanguage: String?
    @State private var generationError: String?

    private var languages: [String] { project.supportedLanguages }
    private var pendingLanguages: [String] {
        translationCoordinator.pendingLanguages(for: project.libraryItemID, in: context.document.id)
    }

    var body: some View {
        Form {
            Section {
                Picker("Active Language", selection: Binding(
                    get: { project.effectiveLanguage(project.activeLanguage) },
                    set: { setActiveLanguage($0) }
                )) {
                    Text(ProjectLanguageBadge.displayName("", sourceLanguage: project.sourceLanguage)).tag("")
                    ForEach(languages, id: \.self) { code in
                        Text(CaptionTranslationAvailability.displayName(code)).tag(code)
                    }
                }
                .accessibilityIdentifier("narrative.translation.activeLanguage")

                CaptionLanguagePicker(title: "Source Language", language: project.sourceLanguage) { code in
                    project.sourceLanguage = code
                    project.updatedAt = Date()
                    try modelContext.save()
                }
            } header: {
                Text("Active Language")
            } footer: {
                Text("Switches which script opens in the Transcript tab and which audio take previews in the library.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                if languages.isEmpty && pendingLanguages.isEmpty {
                    Text("Only the original language is available.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(languages.filter { !pendingLanguages.contains($0) }, id: \.self) { code in
                        languageRow(code)
                    }
                    ForEach(pendingLanguages, id: \.self) { code in
                        PendingTranslationRow(code: code)
                    }
                }
                Button {
                    context.state.openTranslationSheet(for: .narrative(project.id))
                } label: {
                    Label("Add Language…", systemImage: "plus")
                }
                .accessibilityIdentifier("narrative.translation.add")
            } header: {
                Text("Supported Languages")
            }
        }
        .formStyle(.grouped)
        .confirmationDialog(
            "Remove this translation?",
            isPresented: Binding(get: { removingLanguage != nil }, set: { if !$0 { removingLanguage = nil } }),
            titleVisibility: .visible,
            presenting: removingLanguage
        ) { code in
            Button("Remove", role: .destructive) {
                project.removeTranslation(code, context: modelContext)
                removingLanguage = nil
            }
            Button("Cancel", role: .cancel) { removingLanguage = nil }
        } message: { code in
            Text("The \(CaptionTranslationAvailability.displayName(code)) script and its generated audio takes will be deleted. The original narration stays untouched.")
        }
        .alert("Couldn’t Generate Audio", isPresented: Binding(get: { generationError != nil }, set: { if !$0 { generationError = nil } })) {
            Button("OK") { generationError = nil }
        } message: {
            Text(generationError ?? "")
        }
    }

    private func languageRow(_ code: String) -> some View {
        let variant = project.translation(for: code)
        let latestAudio = project.latestGeneratedFile(for: code)
        let isActive = project.effectiveLanguage(project.activeLanguage) == code
        let isGenerating = generatingLanguage == code
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(CaptionTranslationAvailability.displayName(code))
                    .font(.callout.weight(.medium))
                Text(code)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                Spacer()
                if isActive {
                    Text("Active")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                }
            }
            HStack(spacing: 8) {
                if let variant {
                    Text("\(variant.paragraphs.count) paragraphs")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let latestAudio {
                    Label(latestAudio.durationSeconds > 0 ? "Audio · \(Int(latestAudio.durationSeconds.rounded()))s" : "Audio ready",
                          systemImage: "waveform")
                        .font(.caption)
                        .foregroundStyle(.green)
                } else {
                    Label("No audio yet", systemImage: "waveform.slash")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            HStack(spacing: 12) {
                if !isActive {
                    Button("Switch to") { setActiveLanguage(code) }
                }
                Button(isGenerating ? "Generating…" : (latestAudio == nil ? "Generate Audio" : "Regenerate Audio")) {
                    generateAudio(for: code)
                }
                .disabled(generatingLanguage != nil)
                Button("Update…") {
                    context.state.openTranslationSheet(for: .narrative(project.id), language: code)
                }
                Button("Remove", role: .destructive) { removingLanguage = code }
            }
            .buttonStyle(.borderless)
            .font(.caption)
        }
        .padding(.vertical, 2)
    }

    private func setActiveLanguage(_ code: String) {
        guard project.activeLanguage != code else { return }
        project.activeLanguage = code
        project.updatedAt = Date()
        try? modelContext.save()
    }

    private func generateAudio(for code: String) {
        generatingLanguage = code
        Task { @MainActor in
            defer { generatingLanguage = nil }
            do {
                let config = try AppConfig.loadFromKeychain()
                _ = try await NarrativeGenerationService.generate(
                    project: project, language: code, context: modelContext, config: config
                )
                try? modelContext.save()
            } catch {
                generationError = error.localizedDescription
            }
        }
    }
}

// MARK: - Sequence Translation Tab

struct SequenceTranslationTab: View {
    @Bindable var sequence: SequenceProject
    let context: InspectorContext

    @Environment(\.modelContext) private var modelContext
    @State private var translationCoordinator = TranslationCoordinator.shared
    @State private var removingLanguage: String?

    private var languages: [String] {
        sequence.availableLanguages(in: modelContext)
    }

    private var pendingLanguages: [String] {
        translationCoordinator.pendingLanguages(for: sequence.libraryItemID, in: context.document.id)
    }

    var body: some View {
        let remotions = sequence.referencedRemotionProjects(in: modelContext)
        let narratives = sequence.referencedNarrativeProjects(in: modelContext)
        let captions = sequence.referencedCaptionProjects(in: modelContext)

        Form {
            Section {
                Picker("Active Language", selection: Binding(
                    get: { sequence.activeLanguage },
                    set: { setActiveLanguage($0) }
                )) {
                    Text(ProjectLanguageBadge.displayName("", sourceLanguage: sequence.sourceLanguage)).tag("")
                    ForEach(languages, id: \.self) { code in
                        Text(CaptionTranslationAvailability.displayName(code)).tag(code)
                    }
                }
                .accessibilityIdentifier("sequence.translation.activeLanguage")

                CaptionLanguagePicker(title: "Source Language", language: sequence.sourceLanguage) { code in
                    sequence.sourceLanguage = code
                    sequence.updatedAt = Date()
                    try modelContext.save()
                }
            } header: {
                Text("Sequence Language")
            } footer: {
                Text("Switching the sequence language dynamically plays matching Remotion, Narrative, and Caption translations while keeping one shared timeline.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                if languages.isEmpty && pendingLanguages.isEmpty {
                    Text("No translated languages yet.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(languages.filter { !pendingLanguages.contains($0) }, id: \.self) { code in
                        languageRow(code, remotions: remotions, narratives: narratives, captions: captions)
                    }
                    ForEach(pendingLanguages, id: \.self) { code in
                        PendingTranslationRow(code: code)
                    }
                }
                Button {
                    context.state.openTranslationSheet(for: .sequence(sequence.id))
                } label: {
                    Label("Add Language…", systemImage: "plus")
                }
                .accessibilityIdentifier("sequence.translation.add")
            } header: {
                Text("Supported Languages")
            } footer: {
                Text("When translating a sequence you can choose Video (Remotion), Narrative, Captions, or any combination.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .confirmationDialog(
            "Remove this language from the sequence?",
            isPresented: Binding(get: { removingLanguage != nil }, set: { if !$0 { removingLanguage = nil } }),
            titleVisibility: .visible,
            presenting: removingLanguage
        ) { code in
            Button("Remove", role: .destructive) {
                sequence.removeLanguage(code)
                try? modelContext.save()
                removingLanguage = nil
            }
            Button("Cancel", role: .cancel) { removingLanguage = nil }
        } message: { code in
            Text("Removes \(CaptionTranslationAvailability.displayName(code)) from this sequence's language list. Translations kept on individual footage items remain intact.")
        }
    }

    private func languageRow(
        _ code: String,
        remotions: [RemotionProject],
        narratives: [NarrativeProject],
        captions: [CaptionProject]
    ) -> some View {
        let isActive = sequence.activeLanguage == code
        let videoDone = remotions.filter { $0.translation(for: code) != nil }.count
        let narrativeDone = narratives.filter { $0.latestGeneratedFile(for: code) != nil || $0.translation(for: code) != nil }.count
        let captionDone = captions.filter { $0.translatedLanguages.contains(code) }.count

        var parts: [String] = []
        if !remotions.isEmpty { parts.append("Video \(videoDone)/\(remotions.count)") }
        if !narratives.isEmpty { parts.append("Narrative \(narrativeDone)/\(narratives.count)") }
        if !captions.isEmpty { parts.append("Captions \(captionDone)/\(captions.count)") }

        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(CaptionTranslationAvailability.displayName(code))
                    .font(.callout.weight(.medium))
                Text(code)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                Spacer()
                if isActive {
                    Text("Active")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                }
            }
            if !parts.isEmpty {
                Text(parts.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 12) {
                if !isActive {
                    Button("Switch to") { setActiveLanguage(code) }
                }
                Button("Translate / Update…") {
                    context.state.openTranslationSheet(for: .sequence(sequence.id), language: code)
                }
                if sequence.languages.contains(code) {
                    Button("Remove", role: .destructive) { removingLanguage = code }
                }
            }
            .buttonStyle(.borderless)
            .font(.caption)
        }
        .padding(.vertical, 2)
    }

    private func setActiveLanguage(_ code: String) {
        sequence.setActiveLanguage(code)
        try? modelContext.save()
    }
}

private struct PendingTranslationRow: View {
    let code: String

    var body: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text(CaptionTranslationAvailability.displayName(code))
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
            Text(code)
                .font(.caption2.monospaced())
                .foregroundStyle(.tertiary)
            Spacer()
            Text("(Translating…)")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}
