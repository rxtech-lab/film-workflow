import SwiftUI
import Speech

struct MobileDirectorSheet: View {
    let desk: BroadcastDesk
    @Environment(\.dismiss) private var dismiss
    @State private var cue = ""
    @State private var unavailable = DirectorAgent.unavailable
    @State private var languages: [String] = []
    @Environment(\.scenePhase) private var phase

    var body: some View {
        @Bindable var director = desk.director
        NavigationStack {
            Form {
                Section {
                    Picker("Director output", selection: $director.updatesStreamDirectly) {
                        Text("Preview only").tag(false)
                        Text("Update stream").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .sensoryFeedback(.selection, trigger: director.updatesStreamDirectly)
                } footer: {
                    Text(director.updatesStreamDirectly
                         ? "Future scene and overlay cues go directly to Program, including recordings."
                         : "Use Take or Show on air to send preview changes to Program.")
                }
                Section {
                    if let agent = desk.director.agent {
                        Toggle("Apple Foundation Models", isOn: Binding(get: { agent.isEnabled }, set: { value in
                            desk.setDirector(false)
                            agent.isEnabled = value
                        })).disabled(unavailable != nil && !agent.isEnabled)
                        if let unavailable { Text(unavailable).foregroundStyle(.secondary) }
                        if !agent.isEnabled {
                            Text("Fixed commands only. Try “Take Studio” or “Generate overlay Welcome”.")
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
                    Text("This project remembers these settings. Listening starts paused.")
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
            .overlay(alignment: .bottom) {
                if desk.director.agent?.working == true || desk.director.rendering {
                    ProgressView("Directing…").padding().background(.regularMaterial, in: .capsule)
                }
            }
            .sensoryFeedback(.selection, trigger: desk.director.grants)
            .sensoryFeedback(.impact, trigger: desk.director.paused)
        }
    }
}

struct MobileOutputSheet: View {
    let desk: BroadcastDesk
    @Environment(\.dismiss) private var dismiss
    @State private var settings = BroadcastOutputSettings()
    @State private var key = ""
    @State private var error: String?
    @State private var confirm = false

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
                    if settings.destination == .custom {
                        TextField("RTMPS URL", text: $settings.customURL).keyboardType(.URL)
                            .autocorrectionDisabled().textInputAutocapitalization(.never)
                    }
                    SecureField("Stream key", text: $key).autocorrectionDisabled().textInputAutocapitalization(.never)
                    Text("The stream key is used for this session only.").foregroundStyle(.secondary)
                }
                if !desk.canStart { Text("Start preview and take a ready scene before starting output.") }
                Button(settings.mode.streams ? "Go live" : "Start recording") {
                    if settings.mode.streams { confirm = true } else { start() }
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
            .onChange(of: settings.ingestURL) { key = "" }
            .confirmationDialog("Send program to \(settings.ingestURL)?", isPresented: $confirm, titleVisibility: .visible) {
                Button("Go live") { start() }
            }
            .filmAlert($error)
        }
    }

    private func start() {
        guard desk.canStart else { return }
        do {
            try desk.outputs.start(settings: settings, key: key)
            desk.show.output = settings.applyingSelection(to: desk.show.output)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

