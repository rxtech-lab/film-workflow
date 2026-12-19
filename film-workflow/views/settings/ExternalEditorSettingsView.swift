import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ExternalEditorSettingsView: View {
    @State private var service = BlenderInstallationService.shared
    @State private var setup: Setup?
    @State private var choosingApp = false

    private struct Setup: Identifiable {
        let id = UUID()
        let candidate: URL?
    }

    var body: some View {
        Form {
            Section {
                if let blender = service.installation {
                    HStack(spacing: 12) {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: blender.appURL.path))
                            .resizable().frame(width: 44, height: 44)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Blender \(blender.version)").font(.headline)
                            Text(blender.appURL.path).font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                                .help(blender.appURL.path)
                        }
                        Spacer()
                        Label(service.tested ? "Connected" : "Detected", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    }
                    HStack {
                        Button("Change Installation…") { choosingApp = true }
                        Spacer()
                        Button("Test Connection") { setup = Setup(candidate: blender.appURL) }
                            .accessibilityIdentifier("blender.test")
                    }
                } else {
                    Label("Blender Required", systemImage: "exclamationmark.triangle")
                    Button("Choose Existing Installation…") { choosingApp = true }
                }
            } header: {
                Text("Blender")
            } footer: {
                Text("Film Studio opens linked scenes in this app and renders them in the background. Test Connection checks the version and renders a small frame.")
            }

            Section {
                LabeledContent("Blender \(BlenderReleaseCatalog.version)") {
                    Button("Download Blender…") { setup = Setup(candidate: nil) }
                        .accessibilityIdentifier("blender.download")
                }
            } header: {
                Text("Available Download")
            } footer: {
                Text("Downloads come from blender.org. Each installation is stored separately in your Applications folder.")
            }
        }
        .formStyle(.grouped)
        .onAppear { service.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            service.refresh()
        }
        .fileImporter(isPresented: $choosingApp, allowedContentTypes: [.applicationBundle]) { result in
            if case .success(let url) = result { setup = Setup(candidate: url) }
        }
        .sheet(item: $setup) { request in
            BlenderSetupView(testing: request.candidate, onContinue: {})
        }
    }
}

struct BlenderSetupView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var service = BlenderInstallationService.shared
    @State private var destination = BlenderReleaseCatalog.destination()
    @State private var choosingApp = false
    @State private var operation: Task<Void, Never>?
    @State private var progress: BlenderSetupProgress?
    @State private var ready: BlenderInstallation?
    @State private var problem: String?
    @State private var candidate: URL?
    let onContinue: () -> Void

    init(testing: URL? = nil, onContinue: @escaping () -> Void) {
        _candidate = State(initialValue: testing)
        self.onContinue = onContinue
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.clear
                if let ready {
                    VStack(spacing: 12) {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: ready.appURL.path))
                            .resizable().frame(width: 72, height: 72)
                        Text("Blender \(ready.version) is ready").font(.title2.bold())
                        Label("Background render passed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        Text(ready.appURL.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                } else if progress == nil {
                    options
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                if let progress { progressView(progress).padding(28) }
            }
            .navigationTitle("Set Up Blender")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if ready == nil {
                        Button("Cancel") {
                            if let operation {
                                operation.cancel()
                            } else {
                                dismiss()
                            }
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if ready != nil {
                        Button("Continue") {
                            onContinue()
                            dismiss()
                        }
                    } else if progress == nil {
                        Button(problem == nil ? "Download Blender" : "Retry") { start(test: candidate) }
                            .disabled(candidate == nil && !BlenderReleaseCatalog.compatible)
                    }
                }
            }
        }
        .frame(width: 520, height: 354)
        .interactiveDismissDisabled(operation != nil)
        .onAppear { if let candidate { start(test: candidate) } }
        .onDisappear { operation?.cancel() }
        .fileImporter(isPresented: $choosingApp, allowedContentTypes: [.applicationBundle]) { result in
            if case .success(let url) = result { start(test: url) }
        }
    }

    private var options: some View {
        Form {
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            if BlenderReleaseCatalog.compatible {
                Section("Recommended for Apple Silicon") {
                    LabeledContent("Blender \(BlenderReleaseCatalog.version)", value: size(BlenderReleaseCatalog.bytes))
                    LabeledContent("Install in") {
                        Text((destination.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath)
                            .lineLimit(1).truncationMode(.middle).help(destination.path)
                    }
                    if candidate != nil {
                        Button("Download Blender") { start(test: nil) }
                    }
                }
            } else {
                Text("Downloading Blender requires Apple Silicon and macOS 13 or later.")
            }
            Button("Choose Existing Installation…") { choosingApp = true }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private func progressView(_ stage: BlenderSetupProgress) -> some View {
        VStack(spacing: 14) {
            switch stage {
            case .downloading(let bytes, let rate):
                Text("Downloading Blender \(BlenderReleaseCatalog.version)").font(.headline)
                let fraction = Double(bytes) / Double(BlenderReleaseCatalog.bytes)
                ProgressView(value: fraction)
                HStack {
                    Text("\(fraction.formatted(.percent.precision(.fractionLength(0)))) · \(size(bytes)) of \(size(BlenderReleaseCatalog.bytes))")
                    Spacer()
                    if rate > 0 {
                        let remaining = Duration.seconds(Double(BlenderReleaseCatalog.bytes - bytes) / Double(rate))
                        Text("\(size(rate))/s · \(remaining.formatted(.time(pattern: .minuteSecond))) left")
                    }
                }.font(.caption).monospacedDigit()
            case .verifying(let fraction):
                Text("Verifying Download").font(.headline)
                ProgressView(value: fraction)
                Text(fraction.formatted(.percent.precision(.fractionLength(0)))).monospacedDigit()
            case .installing:
                ProgressView()
                Text("Installing Blender").font(.headline)
                Text(destination.path).foregroundStyle(.secondary)
            case .testing:
                ProgressView()
                let bundle = Bundle(url: candidate ?? destination)
                let version = bundle?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
                Text("Testing Blender \(version)").font(.headline)
                Text("Checking the app signature, version and background rendering…").foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.center)
    }

    private func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func start(test: URL?) {
        guard operation == nil else { return }
        candidate = test
        problem = nil
        progress = test == nil ? .downloading(bytes: 0, bytesPerSecond: 0) : .testing
        operation = Task {
            defer {
                operation = nil
                progress = nil
            }
            do {
                if let test {
                    try await service.connect(test)
                } else {
                    try await service.install(at: destination) { stage in
                        Task { @MainActor in
                            if operation != nil { progress = stage }
                        }
                    }
                }
                ready = service.installation
            } catch {
                if Task.isCancelled {
                    candidate = nil
                } else {
                    problem = error.localizedDescription
                }
            }
        }
    }
}
