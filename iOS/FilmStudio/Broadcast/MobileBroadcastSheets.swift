import SwiftUI
import Speech

struct MobileDirectorSheet: View {
    let desk: BroadcastDesk
    @Environment(\.dismiss) private var dismiss
    @State private var cue = ""
    @State private var asking = false
    @State private var unavailable = DirectorAgent.unavailable
    @State private var languages: [String] = []
    @Environment(\.scenePhase) private var phase

    var body: some View {
        @Bindable var director = desk.director
        NavigationStack {
            Form {
                Section {
                    if let agent = desk.director.agent {
                        Toggle("Apple Foundation Models", isOn: Binding(get: { agent.isEnabled }, set: { value in
                            desk.setDirector(false)
                            agent.isEnabled = value
                        })).disabled(unavailable != nil && !agent.isEnabled)
                        if let unavailable { Text(unavailable).foregroundStyle(.secondary) }
                        if !agent.isEnabled {
                            Text("Fixed commands only. Try “Switch to Studio” or “Generate overlay Welcome”.")
                                .foregroundStyle(.secondary)
                        }
                    }
                    if !languages.isEmpty {
                        Picker("Speech language", selection: Binding(get: { desk.show.language }, set: { language in
                            desk.show.language = language
                            if !desk.director.paused { desk.setDirector(true) }
                        })) {
                            ForEach(languages, id: \.self) { code in
                                Text(Locale.current.localizedString(forIdentifier: code) ?? code).tag(code)
                            }
                        }
                    }
                    Toggle("Listen to program", isOn: Binding(get: { !desk.director.paused },
                        set: { desk.setDirector($0) })).disabled(!desk.running)
                    Text(desk.running ? desk.speech.status : "Start preview to enable the director.")
                    if desk.speech.canInstall {
                        Button("Install speech model") { desk.setDirector(true, install: true) }
                    }
                    if !desk.speech.partial.isEmpty { Text(desk.speech.partial).italic() }
                } footer: {
                    Text("Only program audio is transcribed. Take a scene with a microphone to use voice cues. No cloud fallback.")
                }
                Section {
                    ForEach(DirectorPermission.allCases, id: \.self) { item in
                        Toggle(item.title, isOn: Binding(get: { desk.director.grants[item] != nil }, set: { value in
                            desk.director.set(item, value)
                            desk.update()
                        }))
                    }
                } header: {
                    Text("Allow the director to")
                } footer: {
                    Text("The director only changes Preview. Use Take to send it to Program. This project remembers your settings.")
                }
                Section("Cue") {
                    TextField("Type a cue", text: $cue)
                    Button("Send cue") { desk.hear(cue); cue = "" }
                        .disabled(desk.director.paused || cue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                Section("Activity") {
                    ForEach(desk.director.events) { event in
                        VStack(alignment: .leading) {
                            Text(event.phrase)
                            if let action = event.action { Text(action).foregroundStyle(.secondary) }
                            if let error = desk.director.agent?.errors[event.id] { Text(error).foregroundStyle(.orange) }
                        }
                    }
                }
            }
            .onChange(of: phase) { _, phase in if phase == .active { unavailable = DirectorAgent.unavailable } }
            .task {
                let supported = await SpeechTranscriber.supportedLocales.map(\.identifier)
                languages = Set(supported + [desk.show.language]).sorted()
            }
            .navigationTitle("AI Director").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .sheet(isPresented: Binding(get: { asking && desk.director.question != nil }, set: { asking = $0 })) {
                MobileQuestionSheet(desk: desk)
            }
            .onChange(of: desk.director.question?.id) { _, id in asking = id != nil }
            .overlay(alignment: .bottom) {
                if desk.director.agent?.working == true || desk.director.rendering {
                    ProgressView(desk.directorProgress ?? String(localized: "Directing…")).padding().background(.regularMaterial, in: .capsule)
                }
            }
            .sensoryFeedback(.selection, trigger: desk.director.grants)
            .sensoryFeedback(.impact, trigger: desk.director.paused)
        }
    }
}

/// The director needs a decision. Swiping the sheet away keeps the question for later.
struct MobileQuestionSheet: View {
    let desk: BroadcastDesk
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            if let question = desk.director.question {
                DirectorQuestionView(desk: desk, question: question) { dismiss() }.controlSize(.large)
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .onChange(of: desk.director.question?.id) { _, id in if id == nil { dismiss() } }
    }
}

struct MobileAudienceSheet: View {
    let desk: BroadcastDesk
    @State private var creating = false

    var body: some View {
        LiveAppList(desk: desk) { creating = true }
            .sheet(isPresented: $creating) { MobileVoteSheet(desk: desk) }
            .sensoryFeedback(.impact, trigger: creating)
    }
}

private struct MobileVoteSheet: View {
    let desk: BroadcastDesk
    @Environment(\.dismiss) private var dismiss
    @State private var draft = LiveAppFields.Draft()
    @State private var creating = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                LiveAppFields(draft: $draft)
                Text("Anyone with the link can answer. No account is needed.").foregroundStyle(.secondary)
            }
            .navigationTitle("New Vote").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create", action: create).disabled(!draft.isReady)
                        .accessibilityIdentifier("broadcast.audience.create")
                }
            }
        }
        .busy(creating ? String(localized: "Opening the vote…") : nil)
        .interactiveDismissDisabled(creating)
        .filmAlert($error)
    }

    private func create() {
        guard let vote = draft.vote else { return }
        creating = true
        Task {
            defer { creating = false }
            do {
                for id in try await desk.publish(vote) { desk.chooseLayer(id, staged: true) }
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}

struct MobileLayerSheet: View {
    let desk: BroadcastDesk
    @State var item: BroadcastSource
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $item.name)
                    BroadcastLayerAppearance(layer: $item)
                }
                Section("Placement") {
                    field("Width", id: "width", \.size.width, 0.025...max(1, item.frame.width))
                    field("Height", id: "height", \.size.height, 0.025...max(1, item.frame.height))
                    field("Left", id: "left", \.origin.x, min(-item.frame.width, item.frame.minX)...max(1, item.frame.minX))
                    field("Top", id: "top", \.origin.y, min(-item.frame.height, item.frame.minY)...max(1, item.frame.minY))
                    Button("Fill canvas") { item.frame = BroadcastSource.full }
                }
            }
            .navigationTitle("Edit Layer").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        desk.setLayer(item)
                        dismiss()
                    }.disabled(item.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .sensoryFeedback(.alignment, trigger: item.angle == 0) { _, aligned in aligned }
    }

    private func field(_ title: LocalizedStringKey, id: String, _ path: WritableKeyPath<CGRect, CGFloat>,
                       _ range: ClosedRange<CGFloat>) -> some View {
        let value = Binding<Double>(get: { item.frame[keyPath: path] }, set: { new in
            var frame = item.frame
            frame[keyPath: path] = new
            item.frame = BroadcastSource.placed(frame)
        })
        return LabeledContent(title) {
            HStack {
                Slider(value: value, in: Double(range.lowerBound)...Double(range.upperBound))
                    .accessibilityLabel(title)
                    .accessibilityIdentifier("broadcast.layer.\(id)")
                Text(value.wrappedValue, format: .percent.precision(.fractionLength(0))).monospacedDigit()
                    .frame(width: 50, alignment: .trailing)
            }
        }
    }
}

struct MobileCombineSheet: View {
    let desk: BroadcastDesk
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: Set<UUID> = []
    @State private var name = ""

    var body: some View {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        NavigationStack {
            Form {
                TextField("Name", text: $name, prompt: Text("Combined graphic"))
                Section {
                    ForEach(desk.show.staged) { item in
                        Toggle(isOn: Binding(get: { chosen.contains(item.id) }, set: {
                            if $0 { chosen.insert(item.id) } else { chosen.remove(item.id) }
                        })) { Label(item.name, systemImage: item.kind.icon).lineLimit(1) }
                    }
                } header: { Text("Graphics") } footer: {
                    Text("They are shown, moved and hidden as one. You can still edit each design, or separate them again.")
                }
            }
            .navigationTitle("Combine").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Combine") {
                        desk.combine(chosen, named: title.isEmpty ? String(localized: "Combined graphic") : title)
                        dismiss()
                    }.disabled(chosen.count < 2 || title.count > 80)
                }
            }
            .sensoryFeedback(.selection, trigger: chosen)
        }
        .onAppear { chosen = Set(desk.previewGraphics.count > 1 ? desk.previewGraphics : desk.show.staged.map(\.id)) }
    }
}

struct MobileOutputSheet: View {
    let desk: BroadcastDesk
    @Environment(\.dismiss) private var dismiss
    @State private var settings = BroadcastOutputSettings()
    @State private var key = ""
    @State private var error: String?
    @State private var confirm = false
    private var streamKey: String {
        settings.destination == .webRTC ? key.trimmingCharacters(in: .whitespacesAndNewlines) : key
    }
    private var confirmationTarget: String {
        guard settings.destination == .webRTC else { return settings.ingestURL }
        return URL(string: settings.ingestURL)?.host() ?? "WebRTC"
    }

    var body: some View {
        NavigationStack {
            Form {
                Picker("Output", selection: $settings.mode) {
                    ForEach(BroadcastOutputSettings.Mode.allCases, id: \.self) { Text($0.rawValue) }
                }.pickerStyle(.segmented)
                if settings.mode.streams {
                    Picker("Service", selection: $settings.destination) {
                        ForEach(BroadcastOutputSettings.Destination.allCases, id: \.self) { Text($0.rawValue) }
                    }
                    if settings.destination == .webRTC {
                        Section {
                            WHIPFields(url: $settings.whipURL, token: $key)
                        } header: {
                            Text("Low-latency streaming")
                        } footer: {
                            Text("Paste your provider’s HTTPS publishing URL. The URL and optional token are used for this session only.")
                        }
                    } else {
                        if settings.destination == .custom {
                            TextField("RTMPS URL", text: $settings.customURL).keyboardType(.URL)
                                .autocorrectionDisabled().textInputAutocapitalization(.never)
                        }
                        SecureField("Stream key", text: $key).autocorrectionDisabled().textInputAutocapitalization(.never)
                        Text("The stream key is used for this session only.").foregroundStyle(.secondary)
                    }
                }
                if !desk.canStart { Text("Start preview and take a ready scene before starting output.") }
                Button(settings.mode.streams ? "Go live" : "Start recording") {
                    guard settings.mode.streams else { start(); return }
                    do {
                        try settings.validate(key: streamKey)
                        confirm = true
                    } catch { self.error = error.localizedDescription }
                }.disabled(!desk.canStart || desk.outputs.isActive)
                if let file = desk.outputs.recordingURL, !desk.outputs.isRecording && !desk.outputs.isFinishing {
                    ShareLink(item: file) { Label("Share recording", systemImage: "square.and.arrow.up") }
                }
            }
            .navigationTitle("Output").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .onAppear {
                settings = desk.show.output
                settings.recordingFolder = .documentsDirectory
            }
            .onChange(of: settings.keyAccount) { key = "" }
            .sensoryFeedback(.selection, trigger: settings.destination)
            .sensoryFeedback(.error, trigger: error)
            .confirmationDialog("Send program to \(confirmationTarget)?", isPresented: $confirm, titleVisibility: .visible) {
                Button("Go live") { start() }
            }
            .filmAlert($error)
        }
    }

    private func start() {
        guard desk.canStart else { return }
        do {
            try desk.outputs.start(settings: settings, key: streamKey)
            desk.show.output = settings.applyingSelection(to: desk.show.output)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

