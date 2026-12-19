import SwiftUI
import Speech

struct DirectorPanel: View {
    let desk: BroadcastDesk
    var settings: () -> Void

    var body: some View {
        let director = desk.director
        let speech = desk.speech
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Label("AI Director", systemImage: "waveform").font(.headline)
                Spacer()
                Button(action: settings) { Image(systemName: "slider.horizontal.3") }
                    .buttonStyle(.plain).help("Speech, commands and graphic placement")
                    .accessibilityLabel("Director Settings")
                Button(director.paused ? "Start Director" : "Pause Director") {
                    desk.setDirector(director.paused)
                }.disabled(!desk.running).controlSize(.small)
                    .accessibilityIdentifier("broadcast.director")
            }.frame(height: 30)
            ForEach(DirectorPermission.allCases, id: \.self) { permission in
                Toggle(permission.rawValue, isOn: Binding(get: { director.grants[permission] != nil }, set: {
                    director.set(permission, $0)
                    desk.update()
                }))
                .toggleStyle(.switch).controlSize(.small)
            }
            Divider().padding(.vertical, 3)
            HStack {
                Text("Live transcript").font(.headline)
                Spacer()
                if speech.canInstall && !director.paused {
                    Button("Install Model") { desk.setDirector(true, install: true) }.controlSize(.small)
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
                            if let action = event.action {
                                Label(action, systemImage: "arrow.turn.down.right").foregroundStyle(.secondary)
                            } else if director.renderID == event.id {
                                Label("Preparing graphic…", systemImage: "hourglass").foregroundStyle(.secondary)
                            }
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(minHeight: 30)
        }
        .padding(.horizontal, 16).padding(.vertical, 9)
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

    init(desk: BroadcastDesk) {
        self.desk = desk
        _language = State(initialValue: desk.show.language)
        _area = State(initialValue: desk.show.overlayArea)
    }

    var body: some View {
        DeskForm(title: "Director Settings", action: "Save") {
            desk.director.manualChange()
            let restart = desk.show.language != language && !desk.director.paused
            desk.show.language = language
            desk.show.overlayArea = BroadcastSource.bounded(area)
            if restart { desk.setDirector(true) }
            dismiss()
        } content: {
            Section("On this Mac") {
                Picker("Speech language", selection: $language) {
                    if !locales.contains(where: { $0.identifier == language }) {
                        Text(language).tag(language)
                    }
                    ForEach(locales, id: \.identifier) { locale in
                        let name = Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier
                        Text(installed.contains(locale) ? "\(name) · Installed" : name).tag(locale.identifier)
                    }
                }
                LabeledContent("Apple Intelligence", value: desk.director.intelligenceAvailable ? "Available" : "Unavailable")
                Text("The director listens to the program mix. Speech and scene matching stay on this Mac. Spoken commands also work without Apple Intelligence.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("Director graphic area") { RectFields(rect: $area) }
            Section("Example phrases") {
                Text("“Create scene Highlights” copies the preview off air.\n“Switch to Gameplay” takes a ready scene.\n“Generate overlay Maya” prepares a PNG.\n“Introduce Maya” prepares an animated name.\n“Show overlay Maya” and “Hide overlay” control a staged graphic.")
                Text("With both overlay permissions enabled, the director can show a graphic when it finishes rendering.")
                    .foregroundStyle(.secondary)
            }
        }
        .task {
            locales = await SpeechTranscriber.supportedLocales.sorted { $0.identifier < $1.identifier }
            installed = await SpeechTranscriber.installedLocales
        }
    }
}
