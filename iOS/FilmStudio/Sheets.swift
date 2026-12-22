import SwiftUI
import VideoEditorCore

struct ClipSheet: View {
    @Environment(\.dismiss) private var dismiss
    let session: EditingSession
    @State var clip: Clip
    @State private var leading = 0.0
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Timing in seconds") {
                    number("Start", $clip.start)
                    if clip.source.capabilities.contains(.duration) {
                        number("Trim from start", $leading)
                        number("Duration before trim", $clip.duration)
                    }
                }
                if clip.source.kind.hasAudio {
                    Section("Volume") { Slider(value: $clip.volume, in: 0...max(2, clip.volume)) }
                }
                if clip.source.kind != .audio && clip.source.kind != .zoom {
                    Section("Picture") {
                        if clip.source.kind != .captions {
                            Picker("Framing", selection: $clip.transform.fit) {
                                ForEach(FitMode.allCases, id: \.self) { Text($0.rawValue.capitalized) }
                            }
                        }
                        LabeledContent("Opacity") { Slider(value: $clip.opacity) }
                    }
                }
                Toggle("Enabled", isOn: $clip.isEnabled)
            }
            .navigationTitle(clip.source.displayName).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", role: .cancel) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save", role: .confirm, action: save) }
            }
            .filmAlert($error)
        }
    }

    private func number(_ title: String, _ value: Binding<Double>) -> some View {
        LabeledContent(title) {
            TextField(title, value: value, format: .number.precision(.fractionLength(0...3)))
                .keyboardType(.decimalPad).multilineTextAlignment(.trailing)
        }
    }

    private func save() {
        do {
            guard let old = session.selected, clip.start >= 0, leading >= 0, clip.duration > leading else {
                throw FilmError("Check the start time and duration.")
            }
            try session.edit { value in
                if clip.duration != old.duration {
                    try TimelineEditor.trimTrailing(&value, clipID: clip.id, by: clip.duration - old.duration)
                }
                if leading > 0 { try TimelineEditor.trimLeading(&value, clipID: clip.id, by: leading) }
                if old.start != clip.start { try TimelineEditor.move(&value, clipID: clip.id, to: clip.start) }
                if old.isEnabled != clip.isEnabled {
                    try TimelineEditor.setEnabled(&value, clipIDs: [clip.id], isEnabled: clip.isEnabled)
                }
                try TimelineEditor.update(&value, clipID: clip.id) {
                    $0.volume = clip.volume
                    $0.opacity = clip.opacity
                    $0.transform = clip.transform
                }
            }
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

struct CaptionSheet: View {
    @Environment(\.dismiss) private var dismiss
    let session: EditingSession
    @State private var text = ""
    @State private var seconds = 3.0
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                TextField("Caption text", text: $text, axis: .vertical).lineLimit(3...8)
                Stepper("Duration · \(seconds.formatted()) s", value: $seconds, in: 0.5...60, step: 0.5)
                LabeledContent("Start", value: timeLabel(session.player.currentTime))
            }
            .navigationTitle("New Caption").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", role: .cancel) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add", role: .confirm) {
                        do { try session.addCaption(text, seconds: seconds); dismiss() }
                        catch { self.error = error.localizedDescription }
                    }.disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .filmAlert($error)
        }.presentationDetents([.medium, .large])
    }
}

struct ExportSheet: View {
    @Environment(\.dismiss) private var dismiss
    let session: EditingSession
    @State private var options = TimelineExporter.Options()
    @State private var task: Task<Void, Never>?
    @State private var progress = 0.0
    @State private var output: URL?
    @State private var review: BlenderExportSnapshot?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                if let output {
                    ShareLink(item: output) { Label("Share or Save Movie", systemImage: "square.and.arrow.up") }
                } else {
                    Picker("Resolution", selection: $options.resolution) {
                        ForEach(TimelineExporter.Resolution.allCases, id: \.self) { Text($0.displayName) }
                    }
                    Picker("Codec", selection: $options.video) {
                        ForEach(TimelineExporter.VideoCodec.allCases, id: \.self) { Text($0.displayName).tag(Optional($0)) }
                    }
                    Picker("Format", selection: $options.container) {
                        ForEach(TimelineExporter.Container.choices(audioOnly: false), id: \.self) { Text($0.displayName) }
                    }
                    Button("Export Movie", systemImage: "film", action: prepareExport)
                }
            }
            .disabled(task != nil)
            .overlay {
                if task != nil {
                    VStack {
                        ProgressView(value: progress) { Text("Exporting \(progress.formatted(.percent))") }
                        Button("Cancel", role: .cancel) { task?.cancel() }
                    }.padding(24).frame(maxWidth: 300).background(.regularMaterial, in: .rect(cornerRadius: 20))
                }
            }
            .navigationTitle("Export").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() }.disabled(task != nil) }
            .filmAlert($error)
        }
        .interactiveDismissDisabled(task != nil)
        .presentationDetents([.medium, .large])
        .alert("Use the last 3D renders?", isPresented: Binding(
            get: { review != nil }, set: { if !$0 { review = nil } }
        ), presenting: review) { snapshot in
            Button("Export Last Renders") { export(snapshot) }
            Button("Cancel", role: .cancel) {}
        } message: { snapshot in
            Text("The latest edits to \(snapshot.outdated.joined(separator: ", ")) are missing from the rendered footage. Render again on your Mac to include them.")
        }
        .sensoryFeedback(.warning, trigger: review != nil) { _, next in next }
        .sensoryFeedback(.success, trigger: output)
        .onDisappear {
            task?.cancel()
            if let output { try? FileManager.default.removeItem(at: output.deletingLastPathComponent()) }
        }
    }

    private func prepareExport() {
        do {
            let snapshot = try session.reviewExport()
            if snapshot.outdated.isEmpty { export(snapshot) }
            else { review = snapshot }
        } catch { self.error = error.localizedDescription }
    }

    private func export(_ snapshot: BlenderExportSnapshot) {
        progress = 0
        task = Task {
            defer { task = nil }
            let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
            do {
                let resolver = try session.exportResolver(for: snapshot)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let url = dir.appendingPathComponent(session.film.name).appendingPathExtension(options.fileExtension)
                try await TimelineExporter.export(snapshot.timeline, resolver: resolver, to: url, options: options) { value in
                    Task { @MainActor in progress = value }
                }
                output = url
            } catch {
                try? FileManager.default.removeItem(at: dir)
                if !Task.isCancelled { self.error = "Check for missing footage or Mac-only compositions. \(error.localizedDescription)" }
            }
        }
    }
}
