import SwiftUI
import RxAgentSDK
import Speech

struct DirectorPanel: View {
    let desk: BroadcastDesk
    var settings: () -> Void
    @State private var showingActivity = false

    var body: some View {
        let director = desk.director
        DeskPanel(title: "AI Director") {
            Button(action: settings) {
                Image(systemName: "slider.horizontal.3").frame(width: 24, height: 24).contentShape(Rectangle())
            }
            .buttonStyle(.borderless).help("Speech, commands and graphic placement")
            .accessibilityLabel("Director Settings")
            Button(director.paused ? "Start Director" : "Pause Director") {
                desk.setDirector(director.paused)
            }
            .disabled(!desk.running).controlSize(.small).buttonBorderShape(.capsule)
            .accessibilityIdentifier("broadcast.director")
        } content: {
            VStack(spacing: 6) {
                ForEach(DirectorPermission.allCases, id: \.self) { permission in
                    Toggle(isOn: Binding(get: { director.grants[permission] != nil }, set: {
                        director.set(permission, $0)
                        desk.update()
                    })) {
                        Text(permission.rawValue).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .toggleStyle(.switch).controlSize(.small)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(.primary.opacity(0.05), in: .rect(cornerRadius: DeskMetrics.rowRadius))
            .padding(.horizontal, DeskMetrics.panelInset)
            activity
            transcript
        }
    }

    /// Names the agent, says what it is doing, and opens its live answers.
    private var activity: some View {
        let agent = desk.director.agent
        let failed = !(agent?.working ?? false) && desk.director.events.first.flatMap { agent?.turns[$0.id]?.error } != nil
        return Button { showingActivity = true } label: {
            HStack(spacing: 8) {
                if agent?.working == true { ProgressView().controlSize(.mini).frame(width: 16) }
                else {
                    Image(systemName: failed ? "exclamationmark.triangle" : "sparkles")
                        .foregroundStyle(failed ? .orange : .secondary).frame(width: 16)
                }
                Text(agent?.label ?? "Spoken commands only").lineLimit(1)
                Spacer(minLength: 4)
                if agent?.working == true { Text("Thinking…").foregroundStyle(.secondary) }
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12).frame(height: 32)
            .background(.primary.opacity(0.05), in: .rect(cornerRadius: DeskMetrics.rowRadius))
            .contentShape(.rect(cornerRadius: DeskMetrics.rowRadius))
        }
        .buttonStyle(.plain)
        .help("Show the transcript and the agent’s live answers")
        .accessibilityLabel("Agent Activity")
        .accessibilityIdentifier("broadcast.director.activity")
        .padding(.horizontal, DeskMetrics.panelInset).padding(.top, 6)
        .popover(isPresented: $showingActivity, arrowEdge: .leading) {
            DirectorActivityView(desk: desk) {
                showingActivity = false
                settings()
            }
        }
    }

    private var transcript: some View {
        let director = desk.director
        let speech = desk.speech
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Live transcript").font(.subheadline.weight(.semibold))
                Spacer()
                if speech.canInstall && !director.paused {
                    Button("Install Model") { desk.setDirector(true, install: true) }
                        .controlSize(.small).buttonBorderShape(.capsule)
                }
            }
            Text(speech.listening && !hasProgramAudio ? "Add an audio source and take the scene to program." : speech.status)
                .font(.caption).foregroundStyle(.secondary)
                .lineLimit(2).help(speech.status)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if !speech.partial.isEmpty { Text(speech.partial).foregroundStyle(.secondary) }
                    ForEach(director.events) { event in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(event.phrase).textSelection(.enabled)
                            DirectorOutcome(action: event.action, rendering: director.renderID == event.id)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(minHeight: 30)
        }
        .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 10)
    }

    private var hasProgramAudio: Bool {
        desk.program.sources.contains {
            $0.kind.isAudio && $0.isVisible && $0.volume > 0 && desk.issues[$0.id] == nil
        }
    }
}

struct DirectorSettings: View {
    let desk: BroadcastDesk
    @Environment(\.dismiss) private var dismiss
    @State private var language: String
    @State private var area: CGRect
    @State private var locales = [Locale]()
    @State private var installed = [Locale]()
    @State private var engine: AgentBackend?
    @State private var model: String
    @State private var models: [RxAgentSDK.AgentModelOption] = []
    @State private var engines: [AgentBackend] = []

    init(desk: BroadcastDesk) {
        self.desk = desk
        let agent = desk.director.agent
        _engine = State(initialValue: agent?.backend)
        _model = State(initialValue: agent?.backend.flatMap { agent?.model(for: $0) } ?? "")
        _language = State(initialValue: desk.show.language)
        _area = State(initialValue: desk.show.overlayArea)
    }

    var body: some View {
        DeskForm(title: "Director", action: "Save", height: 540) {
            desk.director.manualChange()
            let restart = desk.show.language != language && !desk.director.paused
            desk.show.language = language
            desk.show.overlayArea = BroadcastSource.bounded(area)
            desk.director.agent?.choose(engine, model: model)
            if restart { desk.setDirector(true) }
            dismiss()
        } content: {
            Section {
                Picker("Agent", selection: $engine) {
                    Text("Spoken commands only").tag(AgentBackend?.none)
                    // Keep the saved choice visible even when it needs setting up again.
                    ForEach(DirectorAgent.engines.filter { engines.contains($0) || $0 == engine }) { item in
                        Text(item.displayName).tag(Optional(item))
                    }
                }
                .accessibilityIdentifier("broadcast.director.agent")
                if !models.isEmpty || !model.isEmpty {
                    Picker("Model", selection: $model) {
                        Text("Default").tag("")
                        if !model.isEmpty, !models.contains(where: { $0.id == model }) { Text(model).tag(model) }
                        ForEach(models) { Text($0.displayName).tag($0.id) }
                    }
                }
                Picker("Speech language", selection: $language) {
                    if !locales.contains(where: { $0.identifier == language }) {
                        Text(language).tag(language)
                    }
                    ForEach(locales, id: \.identifier) { locale in
                        let name = Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier
                        Text(installed.contains(locale) ? "\(name) · Installed" : name).tag(locale.identifier)
                    }
                }
            } footer: {
                if let engine {
                    Text(engine.requiresNetwork ? "Gets a transcript of everything said on air, and uses your plan."
                         : "Runs on this Mac. Just say what you want on screen.")
                } else {
                    Text("Only understands exact English commands.")
                }
            }
            .onChange(of: engine) { _, value in model = value.flatMap { desk.director.agent?.model(for: $0) } ?? "" }
            .task(id: engine) { await loadModels() }
            Section("Text position") {
                TextPositionPicker(area: $area)
                NavigationLink("Exact Position") {
                    Form { RectFields(rect: $area) }.formStyle(.grouped).navigationTitle("Exact Position")
                }
            }
            Section {
                NavigationLink("Voice Commands") { commands }
            }
        }
        .task {
            await AgentManagementStore.shared.load()
            let config = try? AppConfig.loadFromKeychain()
            engines = DirectorAgent.engines.filter { AgentBackendAvailability.shared.isConfigured($0, config: config) }
            locales = await SpeechTranscriber.supportedLocales.sorted { $0.identifier < $1.identifier }
            installed = await SpeechTranscriber.installedLocales
        }
    }

    private var commands: some View {
        Form {
            Section {
                Text("“Create scene Highlights” copies the preview off air.\n“Switch to Gameplay” takes a ready scene.\n“Generate overlay Maya” prepares a PNG.\n“Introduce Maya” prepares an animated name.\n“Show overlay Maya” and “Hide overlay” control a staged graphic.")
                Text("With an agent selected, say “Generate Remotion” followed by a description, or ask for an animation in your own words.")
            } footer: {
                Text("With both overlay permissions enabled, the director can show a graphic when it finishes rendering.")
            }
        }
        .formStyle(.grouped).navigationTitle("Voice Commands")
    }

    private func loadModels() async {
        models = []
        guard let engine else { return }
        if engine == .subscription { await AgentModelCatalog.shared.loadSubscriptionChatModels(forceRefresh: false) }
        await AgentManagementStore.shared.load()
        let found = await DirectorAgent.client(for: engine, config: try? AppConfig.loadFromKeychain())?.availableModels() ?? []
        if !Task.isCancelled { models = found }
    }
}

/// Tap a spot on a little screen instead of typing percentages.
private struct TextPositionPicker: View {
    @Binding var area: CGRect
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let spots: [[LocalizedStringKey]] = [["Top left", "Top", "Top right"],
                                                        ["Bottom left", "Bottom", "Bottom right"]]

    /// Keeps the chosen size, inside the same margins as the default lower third.
    private func origin(_ row: Int, _ column: Int) -> CGPoint {
        let x = [0.055, (1 - area.width) / 2, 1 - area.width - 0.055][column]
        return CGPoint(x: max(0, x), y: max(0, row == 0 ? 0.07 : 1 - area.height - 0.07))
    }

    private func isSelected(_ row: Int, _ column: Int) -> Bool {
        let spot = origin(row, column)
        return abs(spot.x - area.minX) < 0.01 && abs(spot.y - area.minY) < 0.01
    }

    var body: some View {
        GeometryReader { proxy in
            RoundedRectangle(cornerRadius: 6).fill(.tint)
                .overlay { Text(verbatim: "Aa").font(.headline).foregroundStyle(.white) }
                .frame(width: area.width * proxy.size.width, height: area.height * proxy.size.height)
                .position(x: area.midX * proxy.size.width, y: area.midY * proxy.size.height)
            Grid(horizontalSpacing: 0, verticalSpacing: 0) {
                ForEach(0..<2, id: \.self) { row in
                    GridRow {
                        ForEach(0..<3, id: \.self) { column in
                            Button {
                                withAnimation(reduceMotion ? nil : .snappy) { area.origin = origin(row, column) }
                            } label: {
                                Color.clear.contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Self.spots[row][column])
                            .accessibilityAddTraits(isSelected(row, column) ? .isSelected : [])
                        }
                    }
                }
            }
        }
        .background(.primary.opacity(0.06), in: .rect(cornerRadius: 12))
        .aspectRatio(16 / 9, contentMode: .fit)
        .frame(height: 150)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 4)
    }
}
