import AppKit
import AVFoundation
import SwiftData
import SwiftUI
import VideoEditorUI

@MainActor
final class AudioRecordingWindowController {
    static let shared = AudioRecordingWindowController()

    private var window: AudioRecordingNSWindow?
    private var delegate: AudioRecordingWindowDelegate?

    var isVisible: Bool { window?.isVisible == true }

    func open(project: AudioRecordingProject, document: ProjectDocument) {
        AudioRecordingSession.shared.bind(project: project, document: document)
        let win = ensureWindow()
        win.title = "Audio Recording — \(project.name)"
        if !win.isVisible {
            centerWindow(win)
        }
        win.makeKeyAndOrderFront(nil)
        if NSClassFromString("XCTestCase") == nil {
            NSApp.activate()
        }
    }

    func close() {
        window?.orderOut(nil)
        if !AudioRecordingSession.shared.isActive {
            AudioRecordingSession.shared.stopMonitoring()
        }
    }

    private func ensureWindow() -> AudioRecordingNSWindow {
        if let window { return window }
        let visible = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let width = min(760.0, visible.width - 48)
        let height = min(640.0, visible.height - 64)
        let rect = CGRect(
            x: visible.midX - width / 2,
            y: visible.midY - height / 2,
            width: width,
            height: height
        )
        let win = AudioRecordingNSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "Audio Recording"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.isMovableByWindowBackground = false
        win.isReleasedWhenClosed = false
        win.minSize = NSSize(width: 660, height: 560)
        let windowDelegate = AudioRecordingWindowDelegate()
        win.delegate = windowDelegate
        win.contentView = NSHostingView(rootView: AudioRecordingWindowView())
        self.delegate = windowDelegate
        self.window = win
        RecordingSources.shared.excludedWindowIDs.insert(CGWindowID(win.windowNumber))
        return win
    }

    private func centerWindow(_ window: NSWindow) {
        let visible = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let size = window.frame.size
        let rect = CGRect(
            x: visible.midX - size.width / 2,
            y: visible.midY - size.height / 2,
            width: size.width,
            height: size.height
        )
        window.setFrame(rect, display: true)
    }
}

private final class AudioRecordingNSWindow: NSWindow {}

@MainActor
private final class AudioRecordingWindowDelegate: NSObject, NSWindowDelegate {
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        let session = AudioRecordingSession.shared
        if session.phase == .finalizing || session.isApplyingDenoise {
            return false
        }
        if session.isActive {
            Task {
                await session.stopRecording()
                session.stopMonitoring()
                sender.orderOut(nil)
            }
            return false
        }
        session.stopMonitoring()
        return true
    }
}

// MARK: - Window Root View

struct AudioRecordingWindowView: View {
    @State private var session = AudioRecordingSession.shared
    @State private var sources = RecordingSources.shared
    @State private var permissions = RecordingPermissions.shared

    @State private var showAppPickerSheet = false
    @State private var denoiseTakeTarget: AudioRecordingTake?
    @State private var customExportRequest: AudioExportRequest?
    @State private var quickExportRequest: AudioExportRequest?
    @State private var previewPlayer = AudioTakePreviewPlayer()

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    waveformStage
                    if let take = session.lastRecordedTake, !session.isActive {
                        lastRecordedTakeCard(take)
                    }
                    inputsSection
                    formatQualitySection
                    if let err = session.error {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.red)
                            Text(err)
                                .font(.callout)
                                .foregroundStyle(.red)
                                .textSelection(.enabled)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
                .padding(18)
            }
            Divider()
            transportFooter
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .ignoresSafeArea(.container, edges: .top)
        .task {
            permissions.refresh()
            sources.refreshDevices()
            session.startMonitoringIfIdle()
        }
        .onChange(of: session.phase) { _, newPhase in
            if newPhase == .recording {
                previewPlayer.stop()
            }
        }
        .onDisappear {
            previewPlayer.stop()
        }
        .sheet(isPresented: $showAppPickerSheet) {
            AudioAppPickerSheet(
                selectedBundleIDs: Binding(
                    get: { session.settings.applicationBundleIDs },
                    set: {
                        session.settings.applicationBundleIDs = $0
                        session.persistSettings()
                    }
                ),
                onDone: { showAppPickerSheet = false }
            )
        }
        .sheet(item: $denoiseTakeTarget) { take in
            if let doc = session.document {
                AudioDenoiseSheet(take: take, document: doc) {
                    denoiseTakeTarget = nil
                }
            }
        }
        .audioExportHost(customRequest: $customExportRequest, quickExport: $quickExportRequest)
        .overlay {
            if session.phase == .finalizing || session.isApplyingDenoise {
                ZStack {
                    Color.black.opacity(0.30).ignoresSafeArea()
                    VStack(spacing: 12) {
                        if session.isApplyingDenoise {
                            ProgressView(value: session.denoiseProgress, total: 1.0)
                                .progressViewStyle(.linear)
                                .frame(width: 220)
                        } else {
                            ProgressView()
                                .controlSize(.regular)
                        }
                        Text(session.statusMessage ?? "Processing audio…")
                            .font(.callout.weight(.medium))
                    }
                    .padding(22)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                    .shadow(radius: 16)
                }
            }
        }
    }

    // MARK: - Header Bar

    private var headerBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "mic.circle.fill")
                .font(.title3)
                .foregroundStyle(session.phase == .recording ? .red : .accentColor)
            VStack(alignment: .leading, spacing: 1) {
                Text(session.project?.name ?? "Audio Recording")
                    .font(.headline.weight(.semibold))
                    .lineLimit(1)
                Text(session.document?.displayName ?? "Film")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            statusPill
            Text(formattedElapsed(session.elapsed))
                .font(.system(size: 16, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(session.phase == .recording ? .red : .primary)
        }
        .padding(.leading, 76)
        .padding(.trailing, 18)
        .padding(.top, 10)
        .padding(.bottom, 10)
        .frame(minHeight: 46)
        .background {
            ZStack {
                Rectangle().fill(.bar)
                AudioWindowDragRegion()
            }
        }
    }

    @ViewBuilder
    private var statusPill: some View {
        switch session.phase {
        case .recording:
            HStack(spacing: 5) {
                Circle().fill(.red).frame(width: 7, height: 7)
                Text("REC").font(.caption2.weight(.bold))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(.red.opacity(0.16), in: Capsule())
            .foregroundStyle(.red)
        case .paused:
            Text("PAUSED")
                .font(.caption2.weight(.bold))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(.orange.opacity(0.18), in: Capsule())
                .foregroundStyle(.orange)
        case .finalizing:
            Text("SAVING")
                .font(.caption2.weight(.bold))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(.blue.opacity(0.16), in: Capsule())
                .foregroundStyle(.blue)
        case .idle:
            HStack(spacing: 4) {
                Text(session.settings.format.shortLabel)
                    .font(.caption2.weight(.semibold))
                if session.settings.format.isLossless {
                    Text("LOSSLESS")
                        .font(.system(size: 9, weight: .bold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(.green.opacity(0.18), in: Capsule())
                        .foregroundStyle(.green)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(.secondary.opacity(0.12), in: Capsule())
        }
    }

    // MARK: - Live Soundwave Stage

    private var waveformStage: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.black.opacity(0.92))

                AudioLiveWaveformView(
                    samples: session.liveWaveform,
                    phase: session.phase
                )
                .clipShape(RoundedRectangle(cornerRadius: 12))

                VStack {
                    HStack {
                        HStack(spacing: 6) {
                            Image(systemName: "waveform")
                                .foregroundStyle(session.phase == .recording ? .red : .cyan)
                            Text(waveformHeaderTitle)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.white.opacity(0.85))
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(.white.opacity(0.10), in: Capsule())

                        Spacer()

                        Text(session.combinedDBFS <= -59 ? "−∞ dB" : String(format: "%.1f dB", session.combinedDBFS))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(session.combinedDBFS > -3 ? .red : .white.opacity(0.8))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(.white.opacity(0.10), in: Capsule())
                    }
                    Spacer()
                }
                .padding(10)

                if !session.settings.hasAnyInput {
                    VStack(spacing: 6) {
                        Image(systemName: "mic.slash")
                            .font(.title2)
                            .foregroundStyle(.white.opacity(0.5))
                        Text("Select a microphone or Laptop Audio below to start monitoring")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.6))
                    }
                }
            }
            .frame(height: 152)
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(
                        session.phase == .recording ? Color.red.opacity(0.65) : Color.white.opacity(0.08),
                        lineWidth: session.phase == .recording ? 1.5 : 1
                    )
            }
            .accessibilityIdentifier("audioRecording.waveform")
        }
    }

    private var waveformHeaderTitle: String {
        switch session.phase {
        case .recording: return "Recording Live Soundwave"
        case .paused: return "Paused"
        case .finalizing: return "Finalizing…"
        case .idle: return session.settings.hasAnyInput ? "Live Input Monitor" : "No Input Selected"
        }
    }

    // MARK: - Last Recorded Take & Post-Recording Denoise Bar

    private func lastRecordedTakeCard(_ take: AudioRecordingTake) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    previewPlayer.toggle(url: take.audioURL)
                } label: {
                    Image(systemName: previewPlayer.isPlaying(url: take.audioURL) ? "pause.circle.fill" : "play.circle.fill")
                        .font(.title2)
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
                .help("Preview recorded take")

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(take.name)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        if take.isDenoiseApplied {
                            Label("Denoised", systemImage: "waveform.badge.minus")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.teal.opacity(0.18), in: Capsule())
                                .foregroundStyle(.teal)
                        }
                    }
                    Text("\(DurationLabel.short(take.durationSeconds)) · \(take.formatSummary)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                if take.isDenoiseApplied {
                    Button("Original") {
                        previewPlayer.stop()
                        if let doc = session.document {
                            try? session.revertDenoise(for: take, document: doc)
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Revert to original un-denoised recording")
                }

                Button {
                    previewPlayer.stop()
                    denoiseTakeTarget = take
                } label: {
                    Label(take.isDenoiseApplied ? "Adjust Denoise…" : "Denoise…", systemImage: "sparkles")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityIdentifier("audioRecording.denoise")

                Button {
                    customExportRequest = AudioExportRequest(
                        sourceURL: take.audioURL,
                        suggestedName: take.name,
                        format: take.formatEnum,
                        quality: take.qualityEnum,
                        channelMode: take.channelModeEnum
                    )
                } label: {
                    Label("Export…", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityIdentifier("audioRecording.export")
            }

            AudioWaveformView(
                url: take.audioURL,
                currentTime: previewPlayer.currentURL == take.audioURL ? previewPlayer.currentTime : nil
            )
            .id(take.audioFilePath)
            .frame(height: 40)
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .padding(12)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        }
    }

    // MARK: - Audio Inputs Section (Multi-Mic + Laptop Audio)

    private var inputsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Audio Inputs", systemImage: "slider.vertical.3")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button {
                    permissions.refresh()
                    sources.refreshDevices()
                    session.startMonitoringIfIdle()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .disabled(session.isActive)
            }

            if !permissions.microphoneGranted {
                HStack(spacing: 10) {
                    Image(systemName: "mic.slash.fill").foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Microphone permission is needed to record microphones.")
                            .font(.callout.weight(.medium))
                        Text("You can still enable Laptop Audio or grant Microphone access now.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Allow Microphone") {
                        Task {
                            await permissions.request(.microphone)
                            sources.refreshDevices()
                            session.startMonitoringIfIdle()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    if permissions.isMicrophoneDenied {
                        Button("Open Settings") { permissions.openSettings(.microphone) }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                }
                .padding(10)
                .background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
            }

            VStack(spacing: 6) {
                // Laptop / System Audio row
                laptopAudioRow

                if !sources.microphones.isEmpty {
                    Divider().padding(.vertical, 2)
                }

                // Multi-select Microphone rows
                if sources.microphones.isEmpty {
                    HStack {
                        Image(systemName: "mic.slash").foregroundStyle(.secondary)
                        Text("No microphones detected")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .padding(10)
                } else {
                    ForEach(sources.microphones) { mic in
                        microphoneRow(mic)
                    }
                }
            }
            .padding(10)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            }
        }
    }

    private var laptopAudioRow: some View {
        let isSelected = session.settings.includeLaptopAudio
        let level = session.inputLevels[AudioRecordingSession.systemInputID] ?? 0
        return HStack(spacing: 10) {
            Toggle(isOn: Binding(
                get: { session.settings.includeLaptopAudio },
                set: { session.setLaptopAudioEnabled($0) }
            )) {
                HStack(spacing: 8) {
                    Image(systemName: "laptopcomputer")
                        .frame(width: 20)
                        .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Laptop Audio (System Audio)")
                            .font(.callout.weight(.medium))
                        Text(laptopAudioSubtitle)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .toggleStyle(.checkbox)
            .disabled(session.isActive)
            .accessibilityIdentifier("audioRecording.laptopAudioToggle")

            Spacer(minLength: 8)

            if isSelected {
                Picker("Laptop Audio Scope", selection: Binding(
                    get: { session.settings.systemAudioMode },
                    set: { session.setSystemAudioMode($0) }
                )) {
                    Text("All Apps").tag(AudioRecordingSystemAudioMode.allApps)
                    Text("Selected Apps").tag(AudioRecordingSystemAudioMode.selectedApps)
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 118)
                .disabled(session.isActive)

                if session.settings.systemAudioMode == .selectedApps {
                    Button {
                        showAppPickerSheet = true
                    } label: {
                        Text(session.settings.applicationBundleIDs.isEmpty
                             ? "Choose Apps…"
                             : "\(session.settings.applicationBundleIDs.count) Apps…")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(session.isActive)
                }

                InputLevelBar(level: level, tint: session.phase == .recording ? .red : .cyan)
                    .frame(width: 72, height: 8)
            }
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 4)
    }

    private var laptopAudioSubtitle: String {
        switch session.settings.systemAudioMode {
        case .off: return "Capture audio playing on this Mac"
        case .allApps: return "Capturing all apps and system sound"
        case .selectedApps:
            let count = session.settings.applicationBundleIDs.count
            return count == 0 ? "Choose which apps to capture" : "Capturing \(count) selected app\(count == 1 ? "" : "s")"
        }
    }

    private func microphoneRow(_ mic: RecordingSource) -> some View {
        let isSelected = session.settings.microphoneIDs.contains(mic.id)
        let level = session.inputLevels[mic.id] ?? 0
        return HStack(spacing: 10) {
            Toggle(isOn: Binding(
                get: { isSelected },
                set: { _ in session.toggleMicrophone(mic.id) }
            )) {
                HStack(spacing: 8) {
                    Image(systemName: micSymbol(mic))
                        .frame(width: 20)
                        .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(mic.name)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                        Text(mic.deviceTypeLabel ?? "Microphone")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .toggleStyle(.checkbox)
            .disabled(session.isActive)
            .accessibilityIdentifier("audioRecording.mic.\(mic.id)")

            Spacer(minLength: 8)

            if isSelected {
                InputLevelBar(level: level, tint: session.phase == .recording ? .red : .green)
                    .frame(width: 72, height: 8)
            }
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 4)
    }

    private func micSymbol(_ mic: RecordingSource) -> String {
        let type = (mic.deviceTypeLabel ?? "").lowercased()
        if type.contains("bluetooth") { return "airpodspro" }
        if type.contains("usb") { return "mic.fill" }
        if type.contains("camera") { return "web.camera" }
        return "mic"
    }

    // MARK: - Format & Quality Section

    private var formatQualitySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Format & Quality", systemImage: "waveform.path.ecg")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if session.settings.format.isLossless {
                    Text("Lossless Recording")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(.green.opacity(0.16), in: Capsule())
                        .foregroundStyle(.green)
                }
            }

            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Format").font(.caption).foregroundStyle(.secondary)
                    Picker("Format", selection: Binding(
                        get: { session.settings.format },
                        set: {
                            session.settings.format = $0
                            session.persistSettings()
                        }
                    )) {
                        ForEach(AudioRecordingFormat.recordableCases) { format in
                            Text(format.displayName).tag(format)
                        }
                    }
                    .labelsHidden()
                    .disabled(session.isActive)
                    .accessibilityIdentifier("audioRecording.formatPicker")
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                VStack(alignment: .leading, spacing: 4) {
                    Text("Quality").font(.caption).foregroundStyle(.secondary)
                    Picker("Quality", selection: Binding(
                        get: { session.settings.quality },
                        set: {
                            session.settings.quality = $0
                            session.persistSettings()
                        }
                    )) {
                        ForEach(AudioRecordingQuality.allCases) { quality in
                            Text("\(quality.displayName) (\(quality.detailLabel(for: session.settings.format)))").tag(quality)
                        }
                    }
                    .labelsHidden()
                    .disabled(session.isActive)
                    .accessibilityIdentifier("audioRecording.qualityPicker")
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                VStack(alignment: .leading, spacing: 4) {
                    Text("Channels").font(.caption).foregroundStyle(.secondary)
                    Picker("Channels", selection: Binding(
                        get: { session.settings.channelMode },
                        set: {
                            session.settings.channelMode = $0
                            session.persistSettings()
                        }
                    )) {
                        ForEach(AudioRecordingChannelMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 126)
                    .disabled(session.isActive)
                    .accessibilityIdentifier("audioRecording.channelPicker")
                }
            }
            .padding(12)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            }
        }
    }

    // MARK: - Transport Footer

    private var transportFooter: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(footerSelectionSummary)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Text("\(session.settings.format.displayName) · \(session.settings.quality.detailLabel(for: session.settings.format)) · \(session.settings.channelMode.displayName)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            switch session.phase {
            case .idle:
                Button {
                    Task { await session.startRecording() }
                } label: {
                    Label("Record", systemImage: "record.circle.fill")
                        .padding(.horizontal, 6)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .controlSize(.large)
                .disabled(!session.canStart)
                .accessibilityIdentifier("audioRecording.recordButton")

            case .recording:
                Button {
                    session.pauseRecording()
                } label: {
                    Label("Pause", systemImage: "pause.fill")
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .accessibilityIdentifier("audioRecording.pauseButton")

                Button {
                    Task { await session.stopRecording() }
                } label: {
                    Label("Stop & Save", systemImage: "stop.fill")
                        .padding(.horizontal, 4)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .controlSize(.large)
                .accessibilityIdentifier("audioRecording.stopButton")

            case .paused:
                Button {
                    session.resumeRecording()
                } label: {
                    Label("Resume", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .accessibilityIdentifier("audioRecording.resumeButton")

                Button {
                    Task { await session.stopRecording() }
                } label: {
                    Label("Stop & Save", systemImage: "stop.fill")
                        .padding(.horizontal, 4)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .controlSize(.large)
                .accessibilityIdentifier("audioRecording.stopButton")

            case .finalizing:
                ProgressView().controlSize(.small)
                Text("Saving…").font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(.bar)
    }

    private var footerSelectionSummary: String {
        var parts: [String] = []
        let micCount = session.settings.microphoneIDs.count
        if micCount == 1, let firstID = session.settings.microphoneIDs.first,
           let name = sources.microphones.first(where: { $0.id == firstID })?.name {
            parts.append(name)
        } else if micCount > 1 {
            parts.append("\(micCount) Microphones")
        }
        if session.settings.includeLaptopAudio {
            parts.append("Laptop Audio")
        }
        return parts.isEmpty ? "No audio inputs selected" : parts.joined(separator: " + ")
    }

    private func formattedElapsed(_ seconds: TimeInterval) -> String {
        let total = max(0, seconds)
        let mins = Int(total) / 60
        let secs = Int(total) % 60
        let tenths = Int((total.truncatingRemainder(dividingBy: 1)) * 10)
        return String(format: "%02d:%02d.%d", mins, secs, tenths)
    }
}

// MARK: - Live Soundwave Canvas

private struct AudioLiveWaveformView: View {
    let samples: [Float]
    let phase: AudioRecordingSession.Phase

    var body: some View {
        Canvas { context, size in
            let midY = size.height / 2

            // Subtle horizontal reference grid
            var centerLine = Path()
            centerLine.move(to: CGPoint(x: 0, y: midY))
            centerLine.addLine(to: CGPoint(x: size.width, y: midY))
            context.stroke(centerLine, with: .color(.white.opacity(0.14)), lineWidth: 1)

            for fraction in [0.25, 0.75] {
                var guide = Path()
                let y = size.height * fraction
                guide.move(to: CGPoint(x: 0, y: y))
                guide.addLine(to: CGPoint(x: size.width, y: y))
                context.stroke(guide, with: .color(.white.opacity(0.05)), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
            }

            guard !samples.isEmpty else { return }

            let barWidth: CGFloat = 2.5
            let spacing: CGFloat = 1.5
            let stride = barWidth + spacing
            let maxBars = max(1, Int(floor((size.width - 16) / stride)))
            let visible = samples.suffix(maxBars)
            let startX = size.width - 8 - CGFloat(visible.count) * stride

            let baseColor: Color = switch phase {
            case .recording: Color(red: 1.0, green: 0.30, blue: 0.32)
            case .paused: Color.orange.opacity(0.75)
            case .finalizing: Color.blue.opacity(0.8)
            case .idle: Color.cyan.opacity(0.85)
            }

            for (index, rawAmplitude) in visible.enumerated() {
                let amp = CGFloat(min(1.0, max(0.03, rawAmplitude)))
                // Perceptual boost so quiet speech still reads clearly on the wave.
                let shaped = pow(amp, 0.75)
                let halfBarHeight = max(2, shaped * (size.height * 0.42))
                let x = startX + CGFloat(index) * stride
                let rect = CGRect(
                    x: x,
                    y: midY - halfBarHeight,
                    width: barWidth,
                    height: halfBarHeight * 2
                )
                let barColor = rawAmplitude > 0.90 ? Color.red : baseColor
                context.fill(Path(roundedRect: rect, cornerRadius: barWidth / 2), with: .color(barColor))
            }
        }
    }
}

private struct InputLevelBar: View {
    let level: Double
    let tint: Color

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.10))
                Capsule()
                    .fill(level > 0.90 ? Color.red : tint)
                    .frame(width: max(0, geo.size.width * min(1, max(0, level))))
                    .animation(.linear(duration: 0.05), value: level)
            }
        }
    }
}

// MARK: - App Picker Sheet for Selected Laptop Audio Apps

private struct AudioAppPickerSheet: View {
    @Binding var selectedBundleIDs: [String]
    let onDone: () -> Void

    @State private var searchText = ""

    private struct AppOption: Identifiable, Hashable {
        let id: String // bundleID
        let name: String
        let isActiveAudio: Bool
    }

    private var availableApps: [AppOption] {
        let selfBundle = Bundle.main.bundleIdentifier ?? ""
        let activeAudioBundles = Set(RecordingAudioTap.processes().keys)
        var byBundle: [String: AppOption] = [:]

        for app in NSWorkspace.shared.runningApplications {
            guard let bundleID = app.bundleIdentifier, !bundleID.isEmpty, bundleID != selfBundle else { continue }
            guard app.activationPolicy == .regular || activeAudioBundles.contains(bundleID) else { continue }
            let name = app.localizedName ?? bundleID
            byBundle[bundleID] = AppOption(
                id: bundleID,
                name: name,
                isActiveAudio: activeAudioBundles.contains(bundleID)
            )
        }
        for bundleID in activeAudioBundles where bundleID != selfBundle && byBundle[bundleID] == nil {
            byBundle[bundleID] = AppOption(id: bundleID, name: bundleID, isActiveAudio: true)
        }

        let sorted = byBundle.values.sorted { lhs, rhs in
            if lhs.isActiveAudio != rhs.isActiveAudio { return lhs.isActiveAudio }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        guard !searchText.isEmpty else { return sorted }
        return sorted.filter {
            $0.name.localizedCaseInsensitiveContains(searchText) || $0.id.localizedCaseInsensitiveContains(searchText)
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                TextField("Filter applications", text: $searchText)
                    .textFieldStyle(.roundedBorder)
                    .padding(12)

                List(availableApps) { app in
                    Toggle(isOn: Binding(
                        get: { selectedBundleIDs.contains(app.id) },
                        set: { enabled in
                            var updated = selectedBundleIDs
                            updated.removeAll { $0 == app.id }
                            if enabled { updated.append(app.id) }
                            selectedBundleIDs = updated
                        }
                    )) {
                        HStack {
                            Text(app.name)
                            if app.isActiveAudio {
                                Text("Playing Audio")
                                    .font(.caption2)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(.green.opacity(0.16), in: Capsule())
                                    .foregroundStyle(.green)
                            }
                        }
                    }
                    .toggleStyle(.checkbox)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Select Laptop Audio Apps")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: onDone)
                }
            }
        }
        .frame(minWidth: 420, minHeight: 420)
    }
}

// MARK: - Lightweight Take Preview Player

@MainActor
@Observable
private final class AudioTakePreviewPlayer {
    private var player: AVPlayer?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private(set) var currentURL: URL?
    private(set) var isPlaying = false
    private(set) var currentTime: TimeInterval = 0

    func isPlaying(url: URL) -> Bool {
        isPlaying && currentURL == url
    }

    func toggle(url: URL) {
        if currentURL == url, isPlaying {
            player?.pause()
            isPlaying = false
            return
        }
        stop()
        let item = AVPlayerItem(url: url)
        let newPlayer = AVPlayer(playerItem: item)
        self.player = newPlayer
        self.currentURL = url
        self.currentTime = 0
        self.isPlaying = true

        timeObserver = newPlayer.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 20),
            queue: .main
        ) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self, self.isPlaying else { return }
                self.currentTime = max(0, CMTimeGetSeconds(time))
            }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isPlaying = false
                self?.currentTime = 0
            }
        }
        newPlayer.play()
    }

    func stop() {
        if let observer = timeObserver, let player {
            player.removeTimeObserver(observer)
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        timeObserver = nil
        endObserver = nil
        player?.pause()
        player = nil
        isPlaying = false
        currentTime = 0
        currentURL = nil
    }
}

// MARK: - Window Drag Helper

private struct AudioWindowDragRegion: NSViewRepresentable {
    func makeNSView(context: Context) -> AudioWindowDragView { AudioWindowDragView() }
    func updateNSView(_ nsView: AudioWindowDragView, context: Context) {}
}

private final class AudioWindowDragView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }
    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }
}
