import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct AudioExportRequest: Identifiable, Hashable {
    let id = UUID()
    let sourceURL: URL
    let suggestedName: String
    var format: AudioRecordingFormat = .wav
    var quality: AudioRecordingQuality = .high
    var channelMode: AudioRecordingChannelMode = .stereo
}

/// Coordinates quick one-click format exports and custom-settings sheet exports from
/// the Footage Browser, Library, Inspector, or Audio Recording window.
struct AudioExportHostModifier: ViewModifier {
    @Binding var customRequest: AudioExportRequest?
    @Binding var quickExport: AudioExportRequest?

    @State private var isExporting = false
    @State private var exportProgress: Double = 0
    @State private var exportLabel = ""
    @State private var errorMessage: String?

    func body(content: Content) -> some View {
        content
            .onChange(of: quickExport) { _, request in
                guard let request else { return }
                quickExport = nil
                presentSavePanelAndExport(request, applyDenoise: false, denoiseStrength: 0)
            }
            .sheet(item: $customRequest) { request in
                AudioExportSheet(request: request) { format, quality, channelMode, applyDenoise, strength in
                    var updated = request
                    updated.format = format
                    updated.quality = quality
                    updated.channelMode = channelMode
                    customRequest = nil
                    presentSavePanelAndExport(updated, applyDenoise: applyDenoise, denoiseStrength: strength)
                } onCancel: {
                    customRequest = nil
                }
            }
            .overlay {
                if isExporting {
                    ZStack {
                        Color.black.opacity(0.28).ignoresSafeArea()
                        VStack(spacing: 12) {
                            ProgressView(value: exportProgress, total: 1.0)
                                .progressViewStyle(.linear)
                                .frame(width: 220)
                            Text(exportLabel)
                                .font(.callout.weight(.medium))
                            Text("\(Int((exportProgress * 100).rounded()))%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .padding(20)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                        .shadow(radius: 16)
                    }
                    .transition(.opacity)
                }
            }
            .alert(
                "Audio Export Failed",
                isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
            ) {
                Button("OK") { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "An unknown error occurred.")
            }
    }

    private func presentSavePanelAndExport(
        _ request: AudioExportRequest,
        applyDenoise: Bool,
        denoiseStrength: Double
    ) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [request.format.utType]
        panel.canCreateDirectories = true
        panel.title = "Export Audio (\(request.format.shortLabel))"
        let safeBase = sanitizeFilename(request.suggestedName)
        panel.nameFieldStringValue = "\(safeBase).\(request.format.fileExtension)"
        panel.directoryURL = FileManager.default.urls(for: .musicDirectory, in: .userDomainMask).first
            ?? FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first

        guard panel.runModal() == .OK, let destination = panel.url else { return }

        isExporting = true
        exportProgress = 0
        exportLabel = applyDenoise
            ? "Denoising & Exporting \(request.format.shortLabel)…"
            : "Exporting \(request.format.shortLabel)…"

        Task {
            defer {
                isExporting = false
                exportProgress = 0
            }
            do {
                if applyDenoise {
                    let tempURL = FileStorage.temporaryFileURL(extension: request.format.fileExtension)
                    defer { try? FileManager.default.removeItem(at: tempURL) }
                    _ = try await AudioDenoiser.denoise(
                        inputURL: request.sourceURL,
                        outputURL: tempURL,
                        format: request.format,
                        quality: request.quality,
                        strength: denoiseStrength
                    ) { p in
                        Task { @MainActor in exportProgress = p * 0.85 }
                    }
                    _ = try await AudioRecordingExporter.exportFile(
                        from: tempURL,
                        to: destination,
                        format: request.format,
                        quality: request.quality,
                        channelMode: request.channelMode
                    ) { p in
                        Task { @MainActor in exportProgress = 0.85 + p * 0.15 }
                    }
                } else {
                    _ = try await AudioRecordingExporter.exportFile(
                        from: request.sourceURL,
                        to: destination,
                        format: request.format,
                        quality: request.quality,
                        channelMode: request.channelMode
                    ) { p in
                        Task { @MainActor in exportProgress = p }
                    }
                }
                NSWorkspace.shared.activateFileViewerSelecting([destination])
            } catch is CancellationError {
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func sanitizeFilename(_ name: String) -> String {
        let invalid = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        let cleaned = name.components(separatedBy: invalid).joined(separator: "-").trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Audio Recording" : cleaned
    }
}

extension View {
    func audioExportHost(
        customRequest: Binding<AudioExportRequest?>,
        quickExport: Binding<AudioExportRequest?>
    ) -> some View {
        modifier(AudioExportHostModifier(customRequest: customRequest, quickExport: quickExport))
    }
}

struct AudioExportSheet: View {
    let request: AudioExportRequest
    let onExport: (AudioRecordingFormat, AudioRecordingQuality, AudioRecordingChannelMode, Bool, Double) -> Void
    let onCancel: () -> Void

    @State private var format: AudioRecordingFormat
    @State private var quality: AudioRecordingQuality
    @State private var channelMode: AudioRecordingChannelMode
    @State private var applyDenoise = false
    @State private var denoiseStrength: Double = AudioDenoisePreset.balanced.strength

    init(
        request: AudioExportRequest,
        onExport: @escaping (AudioRecordingFormat, AudioRecordingQuality, AudioRecordingChannelMode, Bool, Double) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.request = request
        self.onExport = onExport
        self.onCancel = onCancel
        _format = State(initialValue: request.format)
        _quality = State(initialValue: request.quality)
        _channelMode = State(initialValue: request.channelMode)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Output Format") {
                    Picker("Format", selection: $format) {
                        ForEach(AudioRecordingFormat.exportableCases) { fmt in
                            Text(fmt.displayName).tag(fmt)
                        }
                    }
                    HStack {
                        Text("Compression")
                        Spacer()
                        Text(format.isLossless ? "Lossless" : "Lossy (AAC)")
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                (format.isLossless ? Color.green : Color.secondary).opacity(0.16),
                                in: Capsule()
                            )
                            .foregroundStyle(format.isLossless ? .green : .secondary)
                    }
                }

                Section("Quality & Channels") {
                    Picker("Quality", selection: $quality) {
                        ForEach(AudioRecordingQuality.allCases) { q in
                            Text("\(q.displayName) — \(q.detailLabel(for: format))").tag(q)
                        }
                    }
                    Picker("Channels", selection: $channelMode) {
                        ForEach(AudioRecordingChannelMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                Section("Processing") {
                    Toggle("Apply Noise Reduction on Export", isOn: $applyDenoise)
                    if applyDenoise {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("Denoise Strength")
                                Spacer()
                                Text("\(Int((denoiseStrength * 100).rounded()))%")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Slider(value: $denoiseStrength, in: 0.15...1.0, step: 0.05)
                            HStack(spacing: 8) {
                                ForEach(AudioDenoisePreset.allCases) { preset in
                                    Button(preset.displayName) {
                                        denoiseStrength = preset.strength
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Export Audio")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Export…") {
                        onExport(format, quality, channelMode, applyDenoise, denoiseStrength)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .frame(minWidth: 460, minHeight: 400)
    }
}

/// Sheet for applying or adjusting post-recording noise reduction on an `AudioRecordingTake`.
struct AudioDenoiseSheet: View {
    let take: AudioRecordingTake
    let document: ProjectDocument
    let onDone: () -> Void

    @State private var session = AudioRecordingSession.shared
    @State private var strength: Double
    @State private var errorMessage: String?

    init(take: AudioRecordingTake, document: ProjectDocument, onDone: @escaping () -> Void) {
        self.take = take
        self.document = document
        self.onDone = onDone
        _strength = State(initialValue: take.denoiseStrength)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Take") {
                    LabeledContent("Name", value: take.name)
                    LabeledContent("Status", value: take.isDenoiseApplied ? "Denoised" : "Original")
                    LabeledContent("Format", value: take.formatSummary)
                }

                Section("Noise Reduction") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Strength")
                            Spacer()
                            Text("\(Int((strength * 100).rounded()))%")
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $strength, in: 0.15...1.0, step: 0.05)
                        HStack(spacing: 8) {
                            ForEach(AudioDenoisePreset.allCases) { preset in
                                Button(preset.displayName) {
                                    strength = preset.strength
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                        Text("Removes steady background hiss, fan noise, and low-frequency rumble while keeping your original recording intact so you can revert anytime.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if take.isDenoiseApplied {
                    Section {
                        Button("Revert to Original Recording", systemImage: "arrow.uturn.backward") {
                            do {
                                try session.revertDenoise(for: take, document: document)
                                onDone()
                            } catch {
                                errorMessage = error.localizedDescription
                            }
                        }
                    }
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage).foregroundStyle(.red)
                    }
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Denoise Audio")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onDone)
                        .disabled(session.isApplyingDenoise)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(take.isDenoiseApplied ? "Re-Apply Denoise" : "Apply Denoise") {
                        Task {
                            do {
                                try await session.applyDenoise(to: take, strength: strength, document: document)
                                onDone()
                            } catch {
                                errorMessage = error.localizedDescription
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(session.isApplyingDenoise)
                }
            }
            .overlay {
                if session.isApplyingDenoise {
                    ZStack {
                        Color.black.opacity(0.28).ignoresSafeArea()
                        VStack(spacing: 12) {
                            ProgressView(value: session.denoiseProgress, total: 1.0)
                                .progressViewStyle(.linear)
                                .frame(width: 220)
                            Text("Applying Noise Reduction…")
                                .font(.callout.weight(.medium))
                            Text("\(Int((session.denoiseProgress * 100).rounded()))%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .padding(20)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                        .shadow(radius: 14)
                    }
                }
            }
        }
        .frame(minWidth: 440, minHeight: 380)
    }
}

/// Reusable context-menu section for right-click audio export in the Footage Browser & Library.
struct AudioExportContextMenu: View {
    let sourceURL: URL
    let title: String
    var defaultFormat: AudioRecordingFormat = .wav
    var defaultQuality: AudioRecordingQuality = .high
    var defaultChannelMode: AudioRecordingChannelMode = .stereo
    let onQuickExport: (AudioExportRequest) -> Void
    let onCustomExport: (AudioExportRequest) -> Void

    var body: some View {
        Menu {
            ForEach(AudioRecordingFormat.exportableCases) { fmt in
                Button {
                    onQuickExport(AudioExportRequest(
                        sourceURL: sourceURL,
                        suggestedName: title,
                        format: fmt,
                        quality: defaultQuality,
                        channelMode: defaultChannelMode
                    ))
                } label: {
                    Text(fmt.displayName)
                }
            }
            Divider()
            Button {
                onCustomExport(AudioExportRequest(
                    sourceURL: sourceURL,
                    suggestedName: title,
                    format: defaultFormat,
                    quality: defaultQuality,
                    channelMode: defaultChannelMode
                ))
            } label: {
                Label("Export with Settings…", systemImage: "slider.horizontal.3")
            }
        } label: {
            Label("Export Audio As", systemImage: "square.and.arrow.up")
        }
    }
}
