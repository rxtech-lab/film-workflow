import AppKit
import SwiftUI

struct BroadcastOutputBar: View {
    let outputs: BroadcastOutputs
    @Binding var settings: BroadcastOutputSettings
    let ready: @MainActor () -> Bool
    @State private var showingSheet = false
    @State private var issue: String?
    @State private var saved: URL?

    init(outputs: BroadcastOutputs, settings: Binding<BroadcastOutputSettings>, ready: @escaping @MainActor @autoclosure () -> Bool) {
        self.outputs = outputs
        _settings = settings
        self.ready = ready
    }

    var body: some View {
        HStack(spacing: 8) {
            // An idle output has no control of its own, so it only appears once
            // it is running or has something to report.
            if outputs.isStreaming || outputs.streamError != nil {
                indicator("antenna.radiowaves.left.and.right", title: outputs.streamStatus,
                          since: outputs.streamingSince, active: outputs.isStreaming,
                          color: outputs.streamStatus == "Live" ? .green : .orange,
                          error: outputs.streamError, stopTitle: "Stop streaming") {
                    outputs.stopStreaming()
                }
            }
            if outputs.isRecording || outputs.isFinishing || outputs.recordingError != nil {
                indicator("record.circle", title: outputs.recordingStatus,
                          since: outputs.recordingSince, active: outputs.isRecording,
                          color: .red, error: outputs.recordingError, stopTitle: "Stop recording") {
                    Task {
                        await outputs.stopRecording()
                        if outputs.recordingError == nil { saved = outputs.recordingURL }
                    }
                }
            }
            Button("Outputs…", systemImage: "slider.horizontal.3") { showingSheet = true }
                .labelStyle(.titleAndIcon)
                .buttonStyle(.glass)
                .disabled((outputs.isRecording && outputs.isStreaming) || outputs.isFinishing)
        }
        .lineLimit(1)
        .fixedSize()
        .sheet(isPresented: $showingSheet) {
            BroadcastOutputSheet(outputs: outputs, settings: $settings, ready: ready)
        }
        .onChange(of: outputs.streamError) { _, value in if let value { issue = value } }
        .onChange(of: outputs.recordingError) { _, value in if let value { issue = value } }
        .alert("Output stopped", isPresented: .init(get: { issue != nil }, set: { if !$0 { issue = nil } })) {
            Button("OK") { issue = nil }
        } message: { Text(issue ?? "") }
        .popover(isPresented: .init(get: { saved != nil }, set: { if !$0 { saved = nil } })) {
            if let saved {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Recording saved", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    Text(saved.lastPathComponent)
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([saved])
                        self.saved = nil
                    }
                }
                .padding()
            }
        }
    }

    private func indicator(_ symbol: String, title: String, since: Date?, active: Bool, color: Color,
                           error: String?, stopTitle: String, stop: @escaping () -> Void) -> some View {
        HStack(spacing: 6) {
            Image(systemName: error == nil ? symbol : "exclamationmark.triangle.fill")
                .foregroundStyle(error != nil ? .orange : active ? color : Color.secondary)
            Text(title).fontWeight(.medium)
            if let since {
                Text(since, style: .timer).monospacedDigit().fixedSize()
            }
            if active {
                Button(action: stop) { Label(stopTitle, systemImage: "stop.fill") }
                    .labelStyle(.iconOnly)
                    .help(stopTitle)
                    .buttonStyle(.borderless)
            }
        }
        .help(error ?? title)
        .font(.callout)
        .padding(.horizontal, 12).frame(height: 32)
        .glassEffect(.regular.tint(active ? color.opacity(0.2) : nil), in: .capsule)
    }
}

struct BroadcastOutputSheet: View {
    let outputs: BroadcastOutputs
    @Binding var settings: BroadcastOutputSettings
    let ready: @MainActor () -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var draft: BroadcastOutputSettings
    @State private var key = ""
    @State private var whipToken = ""
    @State private var loadingWHIP = false
    @State private var issue: String?
    @State private var operation: Task<Void, Never>?
    private var busy: Bool { operation != nil || loadingWHIP }

    init(outputs: BroadcastOutputs, settings: Binding<BroadcastOutputSettings>, ready: @escaping @MainActor () -> Bool) {
        self.outputs = outputs
        _settings = settings
        self.ready = ready
        var draft = settings.wrappedValue
        if outputs.isRecording { draft.mode = .stream }
        if outputs.isStreaming { draft.mode = .record }
        _draft = State(initialValue: draft)
    }

    var body: some View {
        NavigationStack {
            Form {
                Picker("Output", selection: $draft.mode) {
                    ForEach(BroadcastOutputSettings.Mode.allCases, id: \.self) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(outputs.isActive)

                if draft.mode.streams {
                    Section {
                        Picker("Destination", selection: $draft.destination) {
                            ForEach(BroadcastOutputSettings.Destination.allCases, id: \.self) { destination in
                                Text(destination.rawValue).tag(destination)
                            }
                        }
                        if draft.destination == .webRTC {
                            WHIPFields(url: $draft.whipURL, token: $whipToken)
                        } else {
                            if draft.destination == .custom {
                                TextField("Ingest URL", text: $draft.customURL, prompt: Text("rtmps://server/app"))
                            } else {
                                LabeledContent("Ingest URL", value: draft.ingestURL)
                            }
                            SecureField("Stream key", text: $key, prompt: Text("Use saved key or enter a new one"))
                        }
                    } header: {
                        Text("Stream")
                    } footer: {
                        if draft.destination == .webRTC {
                            Text("For low-latency streaming, paste your provider’s HTTPS publishing URL. The URL and optional token are saved in this Mac’s Keychain.")
                        } else if draft.ingestURL.lowercased().hasPrefix("rtmp://") {
                            Label("RTMP sends the stream key and show without encryption.", systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.orange)
                        } else {
                            Text("Keep the key out of the URL. Keys are stored in this Mac’s Keychain.")
                        }
                    }
                }

                if draft.mode.records {
                    Section("Recording") {
                        LabeledContent("Folder") {
                            Text(draft.recordingFolder.path(percentEncoded: false))
                                .truncationMode(.middle).lineLimit(1)
                            Button("Choose…", action: chooseFolder)
                        }
                        LabeledContent("Format", value: "QuickTime · H.264 + AAC")
                    }
                }

                if !ready() {
                    Label("Start Preview, then use Take Scene to enable Start.", systemImage: "info.circle")
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Broadcast outputs")
            .safeAreaInset(edge: .bottom, spacing: 0) {
                DeskFormActions {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Save") { apply(start: false) }
                        .help("Save these settings without starting any outputs")
                    Button("Start") { apply(start: true) }
                        .disabled(!ready())
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .frame(width: 560, height: 525)
        .disabled(busy)
        .interactiveDismissDisabled(busy)
        .onChange(of: draft.keyAccount) { _, _ in key = "" }
        .task(id: draft.mode.streams && draft.destination == .webRTC) {
            guard draft.mode.streams, draft.destination == .webRTC, draft.whipURL.isEmpty else { return }
            loadingWHIP = true
            defer { loadingWHIP = false }
            do {
                let account = draft.keyAccount
                let saved = try await Task.detached { try BroadcastKeychain.read(account: account) }.value
                guard !Task.isCancelled, !saved.isEmpty else { return }
                let pair = try JSONDecoder().decode(WHIPDestination.self, from: Data(saved.utf8))
                draft.whipURL = pair.url.absoluteString
                whipToken = pair.token
            } catch {
                issue = error.localizedDescription
            }
        }
        .onDisappear { operation?.cancel() }
        .overlay {
            if busy {
                ProgressView("Preparing outputs…")
                    .padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .alert("Check output settings", isPresented: .init(get: { issue != nil }, set: { if !$0 { issue = nil } })) {
            Button("OK") { issue = nil }
        } message: { Text(issue ?? "") }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = draft.recordingFolder
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let url = panel.url {
            draft.recordingFolder = url
        }
    }

    private func apply(start: Bool) {
        guard !busy, !start || ready() else { return }
        let proposed = draft
        let entered = (draft.destination == .webRTC ? whipToken : key).trimmingCharacters(in: .whitespacesAndNewlines)
        operation = Task {
            defer { operation = nil }
            do {
                let secret = try await Task.detached {
                    if proposed.mode.streams, proposed.destination == .webRTC {
                        try proposed.validate(key: entered)
                        let pair = try WHIPDestination(url: proposed.ingestURL, token: entered)
                        let saved = String(decoding: try JSONEncoder().encode(pair), as: UTF8.self)
                        try BroadcastKeychain.save(saved, account: proposed.keyAccount)
                        return entered
                    }
                    var secret = ""
                    if proposed.mode.streams {
                        if !entered.isEmpty { secret = entered }
                        else if start { secret = try BroadcastKeychain.read(account: proposed.keyAccount) }
                    }
                    // Save can configure the desk before a provider has issued a key.
                    try proposed.validate(key: (!start && secret.isEmpty) ? "pending" : secret)
                    if proposed.mode.streams, !entered.isEmpty {
                        try BroadcastKeychain.save(entered, account: proposed.keyAccount)
                    }
                    return secret
                }.value
                // Keychain may have waited for user interaction. Respect a closed
                // document or lost source before initializing either output.
                guard !Task.isCancelled else { return }
                if start {
                    guard ready() else { throw BroadcastOutputError("The on-air scene is unavailable.") }
                    try outputs.start(settings: proposed, key: secret)
                }
                settings = proposed.applyingSelection(to: settings)
                dismiss()
            } catch {
                issue = error.localizedDescription
            }
        }
    }
}
