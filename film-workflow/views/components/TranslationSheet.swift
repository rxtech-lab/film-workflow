import RxAgentSDK
import SwiftData
import SwiftUI

/// Dedicated sheet for adding or updating a language translation on a Remotion clip,
/// Narrative, Caption, or Sequence. Lets the user pick the target language, the AI agent
/// (and model), the thinking level, and — for sequences — which components to translate
/// (video/Remotion, narrative, captions: some or all).
struct TranslationSheet: View {
    let target: ProjectTranslationTarget
    let document: ProjectDocument
    let initialLanguage: String?
    let onStart: (TranslationCoordinator.Request) -> Void
    let onCancel: () -> Void

    @Environment(\.modelContext) private var modelContext
    @Environment(\.openSettings) private var openSettings

    @State private var availability = CaptionTranslationAvailability.shared
    @State private var backendAvailability = AgentBackendAvailability.shared
    @State private var modelCatalog = AgentModelCatalog.shared
    #if os(macOS)
    @State private var clientStore = AgentManagementStore.shared
    @State private var acpModels: [String: [RxAgentSDK.AgentModelOption]] = [:]
    @State private var selectedACPClientID: String = ""
    #endif

    @State private var selectedLanguage: String = "zh-Hans"
    @State private var customLanguage: String = ""
    @State private var scope = SequenceTranslationScope()
    @State private var selectedBackend: AgentBackend = .claudeCode
    @State private var selectedModel: String = ""
    @State private var selectedEffort: String = ""
    @State private var appConfig: AppConfig?
    @State private var didInitialize = false

    private static let otherTag = "__other__"

    private var toolCapableBackends: [AgentBackend] {
        AgentBackend.supported.filter { $0 != .appleIntelligence }
    }

    // MARK: - Target inspection

    private var targetName: String {
        switch target {
        case .remotion(let id):
            return fetchRemotion(id)?.name ?? String(localized: "Remotion")
        case .narrative(let id):
            return fetchNarrative(id)?.name ?? String(localized: "Narration")
        case .caption(let id):
            return fetchCaption(id)?.name ?? String(localized: "Captions")
        case .sequence(let id):
            return fetchSequence(id)?.name ?? String(localized: "Sequence")
        case .blender(let id):
            return fetchImported(id)?.name ?? String(localized: "3D Film")
        }
    }

    private var sourceLanguage: String {
        switch target {
        case .remotion(let id): return fetchRemotion(id)?.sourceLanguage ?? ""
        case .narrative(let id): return fetchNarrative(id)?.sourceLanguage ?? ""
        case .caption(let id): return fetchCaption(id)?.sourceLanguageCode ?? ""
        case .sequence(let id): return fetchSequence(id)?.sourceLanguage ?? ""
        case .blender(let id): return fetchImported(id)?.blenderLink?.sourceLanguage ?? ""
        }
    }

    private var existingLanguages: [String] {
        switch target {
        case .remotion(let id): return fetchRemotion(id)?.supportedLanguages ?? []
        case .narrative(let id): return fetchNarrative(id)?.supportedLanguages ?? []
        case .caption(let id): return fetchCaption(id)?.translatedLanguages ?? []
        case .sequence(let id): return fetchSequence(id)?.availableLanguages(in: modelContext) ?? []
        case .blender(let id): return fetchImported(id)?.blenderLink?.languages ?? []
        }
    }

    private var sequenceCounts: (video: Int, narrative: Int, caption: Int) {
        guard case .sequence(let id) = target, let sequence = fetchSequence(id) else {
            return (0, 0, 0)
        }
        return (
            sequence.referencedRemotionProjects(in: modelContext).count
                + sequence.referencedBlenderAssets(in: modelContext).count,
            sequence.referencedNarrativeProjects(in: modelContext).count,
            sequence.referencedCaptionProjects(in: modelContext).count
        )
    }

    private var targetCodes: [String] {
        ProjectLanguageBadge.availableTargetCodes(excluding: sourceLanguage, including: existingLanguages)
    }

    private var resolvedLanguageCode: String? {
        let raw = selectedLanguage == Self.otherTag ? customLanguage : selectedLanguage
        guard let normalized = try? CaptionLanguage.normalized(raw), !normalized.isEmpty else {
            return nil
        }
        return normalized
    }

    private var effectiveModelID: String {
        if !selectedModel.isEmpty { return selectedModel }
        switch selectedBackend {
        case .claudeCode: return appConfig?.claudeCodeModel ?? ""
        case .codex: return appConfig?.codexModel ?? ""
        case .subscription: return appConfig?.subscriptionChatModel ?? ""
        case .openAICompatible: return appConfig?.openAIModel ?? ""
        case .acp, .appleIntelligence, .rxCodeLocal: return ""
        }
    }

    private var availableEfforts: [String] {
        modelCatalog.efforts(for: selectedBackend, model: effectiveModelID)
    }

    private var settingsDefaultEffort: String? {
        guard selectedBackend == .codex else { return nil }
        let configured = appConfig?.codexReasoningEffort.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !configured.isEmpty, availableEfforts.contains(configured) else { return nil }
        return configured
    }

    private var backendWarning: LocalizedStringKey? {
        #if os(macOS)
        if selectedBackend == .acp {
            if clientStore.clients.filter(\.enabled).isEmpty {
                return "No enabled ACP clients found. Install or enable one in Settings › Agent."
            }
            return nil
        }
        #endif
        return backendAvailability.unavailableReason(selectedBackend, config: appConfig)
    }

    private var effectiveSequenceScope: SequenceTranslationScope {
        let counts = sequenceCounts
        return SequenceTranslationScope(
            includeVideo: scope.includeVideo && counts.video > 0,
            includeNarrative: scope.includeNarrative && counts.narrative > 0,
            includeCaption: scope.includeCaption && counts.caption > 0
        )
    }

    private var hasAnySequenceTranslatableClips: Bool {
        let counts = sequenceCounts
        return counts.video + counts.narrative + counts.caption > 0
    }

    private var canStart: Bool {
        guard resolvedLanguageCode != nil else { return false }
        guard backendWarning == nil else { return false }
        if case .sequence = target, hasAnySequenceTranslatableClips {
            return !effectiveSequenceScope.isEmpty
        }
        return true
    }

    private var sheetTitle: String {
        switch target {
        case .remotion: return String(localized: "Translate Remotion Clip")
        case .narrative: return String(localized: "Translate Narrative")
        case .caption: return String(localized: "Translate Captions")
        case .sequence: return String(localized: "Translate Sequence")
        case .blender: return String(localized: "Translate 3D Film")
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                languageSection
                if case .sequence = target {
                    sequenceScopeSection
                }
                agentSection
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(sheetTitle)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Translate") {
                        submit()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canStart)
                    .accessibilityIdentifier("translation.sheet.start")
                }
            }
        }
        .frame(minWidth: 480, idealWidth: 500, minHeight: 480, idealHeight: 540, maxHeight: .infinity)
        .task {
            await loadDefaults()
        }
        .onChange(of: selectedBackend) { _, newBackend in
            selectedModel = ""
            selectedEffort = ""
            #if os(macOS)
            if newBackend == .acp, selectedACPClientID.isEmpty,
               let first = clientStore.clients.first(where: \.enabled) {
                selectedACPClientID = first.id
            }
            #endif
        }
        .onChange(of: selectedModel) { _, _ in
            if !selectedEffort.isEmpty, !availableEfforts.contains(selectedEffort) {
                selectedEffort = ""
            }
        }
    }

    // MARK: - Sections

    private var languageSection: some View {
        Section {
            LabeledContent("Item") {
                Label(targetName, systemImage: target.footageKind.systemImage)
                    .foregroundStyle(.secondary)
            }
            Picker("Target Language", selection: $selectedLanguage) {
                ForEach(targetCodes, id: \.self) { code in
                    let name = CaptionTranslationAvailability.displayName(code)
                    if existingLanguages.contains(code) {
                        Text("\(name) (\(code)) · Translated").tag(code)
                    } else {
                        Text("\(name) (\(code))").tag(code)
                    }
                }
                Divider()
                Text("Other…").tag(Self.otherTag)
            }
            .accessibilityIdentifier("translation.sheet.language")

            if selectedLanguage == Self.otherTag {
                TextField("BCP-47 code (e.g. zh-Hans, ja, es)", text: $customLanguage)
                    .accessibilityIdentifier("translation.sheet.customLanguage")
            }
        } header: {
            Text("Language")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if let code = resolvedLanguageCode, existingLanguages.contains(code) {
                    Text("\(CaptionTranslationAvailability.displayName(code)) already exists on this item — translating again will update it.")
                } else if !sourceLanguage.isEmpty {
                    Text("Source language: \(CaptionTranslationAvailability.displayName(sourceLanguage)). Original content is always preserved.")
                } else {
                    Text("Original content is always preserved alongside each translated language.")
                }
                if case .narrative = target {
                    Text("Translates the script and automatically generates audio for the new language.")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private var sequenceScopeSection: some View {
        let counts = sequenceCounts
        return Section {
            Toggle(isOn: $scope.includeVideo) {
                HStack {
                    Label("Video (Remotion)", systemImage: FootageKind.remotion.systemImage)
                    Spacer()
                    Text(counts.video == 0 ? "None on timeline" : "\(counts.video) \(counts.video == 1 ? "clip" : "clips")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(counts.video == 0)
            .accessibilityIdentifier("translation.sheet.scope.video")

            Toggle(isOn: $scope.includeNarrative) {
                HStack {
                    Label("Narrative", systemImage: FootageKind.narration.systemImage)
                    Spacer()
                    Text(counts.narrative == 0 ? "None on timeline" : "\(counts.narrative) \(counts.narrative == 1 ? "narration" : "narrations")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(counts.narrative == 0)
            .accessibilityIdentifier("translation.sheet.scope.narrative")

            Toggle(isOn: $scope.includeCaption) {
                HStack {
                    Label("Captions", systemImage: FootageKind.caption.systemImage)
                    Spacer()
                    Text(counts.caption == 0 ? "None on timeline" : "\(counts.caption) \(counts.caption == 1 ? "track" : "tracks")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(counts.caption == 0)
            .accessibilityIdentifier("translation.sheet.scope.caption")
        } header: {
            HStack {
                Text("What to Translate")
                Spacer()
                if hasAnySequenceTranslatableClips {
                    Button("Select All") {
                        scope = SequenceTranslationScope(
                            includeVideo: counts.video > 0,
                            includeNarrative: counts.narrative > 0,
                            includeCaption: counts.caption > 0
                        )
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
            }
        } footer: {
            if !hasAnySequenceTranslatableClips {
                Text("This sequence has no Remotion, Narrative, or Caption clips yet. The language will still be registered on the sequence.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("Choose any combination of video, narrative, and captions to translate. Translated narratives automatically synthesize audio for the selected language.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var agentSection: some View {
        Section {
            Picker("Agent", selection: $selectedBackend) {
                ForEach(toolCapableBackends) { backend in
                    Text(backend.displayName).tag(backend)
                }
            }
            .accessibilityIdentifier("translation.sheet.agent")

            #if os(macOS)
            if selectedBackend == .acp {
                let enabledClients = clientStore.clients.filter(\.enabled)
                if !enabledClients.isEmpty {
                    Picker("ACP Client", selection: $selectedACPClientID) {
                        ForEach(enabledClients) { client in
                            Text(client.name).tag(client.id)
                        }
                    }
                    if let models = acpModels[selectedACPClientID], !models.isEmpty {
                        Picker("Model", selection: $selectedModel) {
                            Text("Default").tag("")
                            ForEach(models) { option in
                                Text(option.displayName).tag(option.id)
                            }
                        }
                    }
                }
            }
            #endif

            if selectedBackend == .claudeCode || selectedBackend == .codex || selectedBackend == .subscription || selectedBackend == .rxCodeLocal {
                let options = modelCatalog.options(for: selectedBackend)
                Picker("Model", selection: $selectedModel) {
                    Text("Default").tag("")
                    ForEach(options) { option in
                        Text(option.displayName).tag(option.id)
                    }
                }
                .accessibilityIdentifier("translation.sheet.model")
            }

            if !availableEfforts.isEmpty {
                Picker("Thinking Level", selection: $selectedEffort) {
                    if let settingsDefault = settingsDefaultEffort {
                        Text("Settings (\(settingsDefault.capitalized))").tag("")
                    } else {
                        Text("Engine Default").tag("")
                    }
                    ForEach(availableEfforts, id: \.self) { level in
                        Text(level.capitalized).tag(level)
                    }
                }
                .accessibilityIdentifier("translation.sheet.thinking")
            } else {
                LabeledContent("Thinking Level") {
                    Text("Default")
                        .foregroundStyle(.secondary)
                }
            }

            if let warning = backendWarning {
                VStack(alignment: .leading, spacing: 6) {
                    Label(warning, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Button("Open AI Provider Settings") {
                        AppNavigation.shared.showAIProviderSettings()
                        openSettings()
                    }
                    .font(.caption)
                }
            }
        } header: {
            Text("Agent & Thinking Level")
        } footer: {
            Text("Runs as an agent task so you can monitor progress and inspect tool calls in the Agent window.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Initialization & submission

    private func loadDefaults() async {
        appConfig = try? AppConfig.loadFromKeychain()
        await availability.refreshIfNeeded()
        await modelCatalog.loadCodexModels(forceRefresh: false)
        await modelCatalog.loadSubscriptionChatModels(forceRefresh: false)
        #if os(macOS)
        await clientStore.load()
        #endif

        guard !didInitialize else { return }
        didInitialize = true

        // Seed target language: explicit initialLanguage > first untranslated common target > zh-Hans.
        if let initialLanguage, !initialLanguage.isEmpty {
            if targetCodes.contains(initialLanguage) {
                selectedLanguage = initialLanguage
            } else {
                selectedLanguage = Self.otherTag
                customLanguage = initialLanguage
            }
        } else if let firstUntranslated = targetCodes.first(where: { !existingLanguages.contains($0) }) {
            selectedLanguage = firstUntranslated
        } else if let first = targetCodes.first {
            selectedLanguage = first
        }

        // Seed sequence scope to match available clips on the timeline.
        if case .sequence = target {
            let counts = sequenceCounts
            scope = SequenceTranslationScope(
                includeVideo: counts.video > 0,
                includeNarrative: counts.narrative > 0,
                includeCaption: counts.caption > 0
            )
        }

        // Seed agent, model, and thinking level from last-picked thread settings.
        let seeded = AgentThread.startingFromLastPick(target: target.agentTarget)
        let preferred = seeded.backendOverride ?? AgentSettings.shared.defaultBackend
        if toolCapableBackends.contains(preferred) {
            selectedBackend = preferred
        } else if let firstConfigured = toolCapableBackends.first(where: { backendAvailability.isConfigured($0, config: appConfig) }) {
            selectedBackend = firstConfigured
        } else if let first = toolCapableBackends.first {
            selectedBackend = first
        }
        selectedModel = seeded.modelOverride(for: selectedBackend) ?? ""
        let seededEffort = seeded.effortOverride(for: selectedBackend) ?? ""
        selectedEffort = availableEfforts.contains(seededEffort) ? seededEffort : ""

        #if os(macOS)
        if let client = seeded.availableACPClient(in: clientStore) ?? clientStore.clients.first(where: \.enabled) {
            selectedACPClientID = client.id
        }
        for client in clientStore.clients where client.enabled {
            if let sdkClient = try? clientStore.client(for: client) {
                acpModels[client.id] = await sdkClient.availableModels(workingDirectory: document.packageURL)
            }
        }
        #endif
    }

    private func submit() {
        guard let code = resolvedLanguageCode else { return }
        let model: String? = selectedModel.isEmpty ? nil : selectedModel
        let effort: String? = selectedEffort.isEmpty ? nil : selectedEffort
        let finalScope: SequenceTranslationScope
        if case .sequence = target {
            finalScope = effectiveSequenceScope
        } else {
            finalScope = SequenceTranslationScope()
        }
        #if os(macOS)
        let acpClient = selectedBackend == .acp
            ? clientStore.clients.first { $0.id == selectedACPClientID && $0.enabled }
            : nil
        let request = TranslationCoordinator.Request(
            target: target,
            targetName: targetName,
            targetLanguage: code,
            sequenceScope: finalScope,
            backend: selectedBackend,
            model: model,
            effort: effort,
            acpClient: acpClient
        )
        #else
        let request = TranslationCoordinator.Request(
            target: target,
            targetName: targetName,
            targetLanguage: code,
            sequenceScope: finalScope,
            backend: selectedBackend,
            model: model,
            effort: effort
        )
        #endif
        onStart(request)
    }

    // MARK: - Fetch helpers

    private func fetchRemotion(_ id: UUID) -> RemotionProject? {
        try? modelContext.fetch(FetchDescriptor<RemotionProject>(predicate: #Predicate { $0.id == id })).first
    }

    private func fetchNarrative(_ id: UUID) -> NarrativeProject? {
        try? modelContext.fetch(FetchDescriptor<NarrativeProject>(predicate: #Predicate { $0.id == id })).first
    }

    private func fetchCaption(_ id: UUID) -> CaptionProject? {
        try? modelContext.fetch(FetchDescriptor<CaptionProject>(predicate: #Predicate { $0.projectUUID == id })).first
    }

    private func fetchImported(_ id: UUID) -> ImportedAsset? {
        try? modelContext.fetch(FetchDescriptor<ImportedAsset>(predicate: #Predicate { $0.id == id })).first
    }

    private func fetchSequence(_ id: UUID) -> SequenceProject? {
        try? modelContext.fetch(FetchDescriptor<SequenceProject>(predicate: #Predicate { $0.id == id })).first
    }
}
