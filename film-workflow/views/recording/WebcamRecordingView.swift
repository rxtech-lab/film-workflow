import AppKit
import AVFoundation
import SwiftUI

private enum QuickRecordingModeChoice: String, CaseIterable, Identifiable {
    case screen = "Screen"
    case screenAndCamera = "Screen + Camera"
    case webcam = "Webcam"
    var id: String { rawValue }
}

/// Root view hosted inside the dedicated hidden-titlebar recording window.
struct WebcamRecordingWindowView: View {
    @State private var setup = RecordingSetup.shared
    @State private var session = RecordingSession.shared
    @State private var permissions = RecordingPermissions.shared
    @State private var movement = CameraMovementController.shared

    var body: some View {
        Group {
            if session.isActive && session.settings.isWebcam {
                WebcamRecordingView()
            } else {
                WebcamSetupView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .ignoresSafeArea(.container, edges: .top)
        .onExitCommand { if setup.isPresented { setup.cancel() } }
        .onChange(of: setup.pending) { _, _ in setup.updateSelection() }
        .onChange(of: permissions.granted) { _, _ in setup.updateSelection() }
        .onChange(of: movement.shouldShowPanel) { _, _ in RecordingWindows.shared.positionSetup(area: nil) }
        .onChange(of: session.settings) { _, _ in if session.isActive && !setup.isPresented { RecordingWindows.shared.positionSetup(area: nil) } }
        .onChange(of: session.phase) { _, _ in if session.isActive { RecordingWindows.shared.positionSetup(area: nil) } }
    }
}

struct WebcamSetupView: View {
    @State private var setup = RecordingSetup.shared
    @State private var sources = RecordingSources.shared
    @State private var permissions = RecordingPermissions.shared
    @State private var preview = WebcamPreviewController.shared
    @State private var movement = CameraMovementController.shared

    private var selectedCameraID: String { setup.pending.effectiveWebcamCameraID }
    private var selectedCamera: RecordingSource? { sources.cameras.first { $0.id == selectedCameraID } }
    private var selectedMicrophoneID: String { setup.pending.effectiveWebcamMicrophoneID ?? "" }
    private var selectedMicrophone: RecordingSource? {
        guard !selectedMicrophoneID.isEmpty else { return nil }
        return sources.microphones.first { $0.id == selectedMicrophoneID }
    }
    private var supportedFormats: [CameraCaptureFormat] { setup.availableWebcamFormats }

    private var modeBinding: Binding<QuickRecordingModeChoice> {
        Binding(
            get: { .webcam },
            set: { choice in
                switch choice {
                case .screen:
                    setup.pending.cameraIDs = []
                    setup.choose(.display)
                case .screenAndCamera:
                    if setup.pending.cameraIDs.isEmpty, let first = sources.cameras.first {
                        setup.pending.cameraIDs = [first.id]
                    }
                    setup.choose(.display)
                case .webcam:
                    setup.choose(.webcam)
                }
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Text("Quick Recording").font(.headline.weight(.semibold))
                Spacer()
                Picker("Mode", selection: modeBinding) {
                    ForEach(QuickRecordingModeChoice.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 320)
                .accessibilityIdentifier("recording.modePicker")
            }
            .padding(.leading, 76)
            .padding(.trailing, 18)
            .padding(.top, 10)
            .padding(.bottom, 10)
            .frame(minHeight: 42)
            .background {
                ZStack {
                    Rectangle().fill(.bar)
                    WebcamWindowDragRegion()
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 14) {
                    previewSurface
                    if movement.shouldShowPanel {
                        WebcamCameraControlPanel()
                    }
                }

                sourcesRow

                permissionAndMissingNotices

                Divider()

                HStack(spacing: 12) {
                    WebcamAudioMeterBar(
                        microphoneName: selectedMicrophone?.name ?? setup.missingSavedMicrophoneName,
                        isSilent: selectedMicrophoneID.isEmpty,
                        level: preview.microphoneLevel,
                        dBFS: preview.microphoneLevelDBFS,
                        peakDBFS: preview.microphonePeakDBFS
                    )
                    Spacer(minLength: 8)
                    if let notice = setup.formatChangeNotice {
                        Text(notice)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .help(notice)
                            .accessibilityIdentifier("recording.webcam.formatNotice")
                    } else if let err = setup.error ?? preview.cameraError ?? setup.selectionError {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(setup.error != nil || preview.cameraError != nil ? .red : .secondary)
                            .lineLimit(2)
                            .help(err)
                    }
                    Button("Record", systemImage: "record.circle.fill") { setup.accept() }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .disabled(!setup.canStart)
                        .accessibilityIdentifier("recording.start")
                }
            }
            .padding(18)
        }
    }

    private var previewSurface: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12)
                .fill(Color.black)

            if !permissions.cameraGranted {
                VStack(spacing: 10) {
                    Image(systemName: "video.slash.fill").font(.largeTitle).foregroundStyle(.secondary)
                    Text("Camera access is required for Webcam recording.").font(.headline).foregroundStyle(.white)
                    HStack {
                        Button("Allow Camera Access") { Task { await permissions.request(.camera) } }
                            .buttonStyle(.borderedProminent)
                        Button("Open Settings") { permissions.openSettings(.camera) }
                            .buttonStyle(.bordered)
                    }
                }
                .padding()
            } else if let missing = setup.missingSavedCameraName {
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.largeTitle).foregroundStyle(.orange)
                    Text("Saved camera \"\(missing)\" is disconnected").font(.headline).foregroundStyle(.white)
                    Text("Reconnect it or choose another camera below.").font(.caption).foregroundStyle(.secondary)
                }
                .padding()
            } else if let captureSession = preview.previewSession {
                RecordingCameraSurface(session: captureSession, mirrored: setup.pending.previewMirrored)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                WebcamTrackingOverlay(
                    outline: movement.previewOutline(mirrored: setup.pending.previewMirrored),
                    framingTarget: movement.previewFramingTarget(mirrored: setup.pending.previewMirrored),
                    status: movement.followStatus,
                    videoAspectRatio: preview.actualFormat.map { Double($0.width) / Double(max(1, $0.height)) } ?? (16.0 / 9.0),
                    mirrored: setup.pending.previewMirrored,
                    dragEnabled: movement.canDragToTrack,
                    onSelectTarget: { rect in
                        Task { await movement.selectTrackingTarget(normalizedRect: rect) }
                    }
                )
                .clipShape(RoundedRectangle(cornerRadius: 12))
                if !preview.isPreviewReady {
                    ProgressView("Starting camera preview…")
                        .padding(10)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
                }
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "person.crop.rectangle.fill").font(.largeTitle).foregroundStyle(.gray)
                    Text(sources.cameras.isEmpty ? "No cameras detected" : "Select a camera to preview")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            VStack {
                HStack {
                    if let actual = preview.actualFormat {
                        Text(actual.displayLabel)
                            .font(.caption.monospacedDigit())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(.black.opacity(0.55), in: Capsule())
                            .foregroundStyle(.white)
                    }
                    Spacer()
                    Toggle(isOn: $setup.pending.previewMirrored) {
                        Image(systemName: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                    }
                    .toggleStyle(.button)
                    .controlSize(.small)
                    .help("Mirror preview (recorded video is not flipped)")
                    .accessibilityLabel("Mirror preview")
                    .accessibilityIdentifier("recording.webcam.mirrorToggle")
                }
                Spacer()
            }
            .padding(10)
        }
        .frame(maxWidth: .infinity, minHeight: 280, maxHeight: .infinity)
    }

    private var sourcesRow: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Camera").font(.caption).foregroundStyle(.secondary)
                Picker("Camera", selection: Binding(
                    get: { selectedCameraID },
                    set: { setup.selectWebcamCamera(id: $0) }
                )) {
                    if let missing = setup.missingSavedCameraName {
                        Text("\(missing) (Disconnected)").tag(selectedCameraID)
                    } else if selectedCameraID.isEmpty {
                        Text("Choose a camera").tag("")
                    }
                    ForEach(sources.cameras) { cam in
                        Text(cam.name).tag(cam.id)
                    }
                }
                .labelsHidden()
                .accessibilityIdentifier("recording.webcam.cameraPicker")
            }

            VStack(alignment: .leading, spacing: 3) {
                Text("Microphone").font(.caption).foregroundStyle(.secondary)
                Picker("Microphone", selection: Binding(
                    get: { selectedMicrophoneID },
                    set: { setup.selectWebcamMicrophone(id: $0.isEmpty ? nil : $0) }
                )) {
                    Text("None — silent").tag("")
                    if let missing = setup.missingSavedMicrophoneName {
                        Text("\(missing) (Disconnected)").tag(selectedMicrophoneID)
                    }
                    ForEach(sources.microphones) { mic in
                        Text(mic.name).tag(mic.id)
                    }
                }
                .labelsHidden()
                .accessibilityIdentifier("recording.webcam.microphonePicker")
            }

            VStack(alignment: .leading, spacing: 3) {
                Text("Resolution").font(.caption).foregroundStyle(.secondary)
                Picker("Resolution", selection: Binding(
                    get: {
                        if let current = setup.pending.webcamFormat,
                           let match = supportedFormats.first(where: { $0.matchesPreset(current) }) {
                            return match
                        }
                        return supportedFormats.first ?? CameraCaptureFormat(width: 1920, height: 1080, fps: 30)
                    },
                    set: { setup.selectWebcamFormat($0) }
                )) {
                    ForEach(supportedFormats) { format in
                        Text(format.displayLabel).tag(format)
                    }
                }
                .labelsHidden()
                .disabled(supportedFormats.isEmpty)
                .accessibilityIdentifier("recording.webcam.formatPicker")
            }
        }
        .disabled(setup.isBusy)
    }

    @ViewBuilder
    private var permissionAndMissingNotices: some View {
        if !selectedMicrophoneID.isEmpty && !permissions.microphoneGranted {
            HStack(spacing: 10) {
                Image(systemName: "mic.slash.fill").foregroundStyle(.orange)
                Text("Microphone access is not granted. Enable access to record audio, or switch to silent recording.")
                    .font(.caption)
                Spacer()
                if !permissions.isMicrophoneDenied {
                    Button("Allow Mic") { Task { await permissions.request(.microphone) } }
                        .controlSize(.small)
                }
                Button("Open Settings") { permissions.openSettings(.microphone) }
                    .controlSize(.small)
                Button("Record Silent") { setup.selectWebcamMicrophone(id: nil) }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("recording.webcam.recordSilent")
            }
            .padding(10)
            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        }
    }
}

struct WebcamRecordingView: View {
    @State private var session = RecordingSession.shared
    @State private var setup = RecordingSetup.shared
    @State private var sources = RecordingSources.shared
    @State private var preview = WebcamPreviewController.shared
    @State private var movement = CameraMovementController.shared

    private var cameraSource: RecordingSource? {
        sources.cameras.first { $0.id == session.settings.effectiveWebcamCameraID }
    }
    private var microphoneName: String? {
        guard let micID = session.settings.effectiveWebcamMicrophoneID else { return nil }
        return sources.microphones.first { $0.id == micID }?.name ?? session.settings.webcamMicrophoneName ?? "Microphone"
    }
    private var actualFormatLabel: String {
        if let format = session.activeCaptureFormat ?? preview.actualFormat ?? session.settings.webcamFormat {
            return format.displayLabel
        }
        return "\(session.settings.cameraFPS) fps"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Quick Recording").font(.headline.weight(.semibold))
                Spacer()
                Label(session.document?.displayName ?? "Film", systemImage: "film")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(.leading, 76)
            .padding(.trailing, 18)
            .padding(.top, 10)
            .padding(.bottom, 10)
            .frame(minHeight: 42)
            .background {
                ZStack {
                    Rectangle().fill(.bar)
                    WebcamWindowDragRegion()
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 14) {
                    Label("Webcam", systemImage: "web.camera").font(.headline)
                    Divider().frame(height: 22)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(cameraSource?.name ?? session.settings.webcamCameraName ?? "Camera")
                            .font(.callout.weight(.medium))
                        Text(cameraSource?.deviceTypeLabel ?? "Camera")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Label(actualFormatLabel, systemImage: "lock.fill")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .help("Inputs and resolution stay locked during a healthy take")
                        .accessibilityIdentifier("recording.webcam.lockedFormat")
                }

                HStack(alignment: .top, spacing: 14) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12).fill(Color.black)
                        if let captureSession = preview.previewSession {
                            RecordingCameraSurface(session: captureSession, mirrored: session.settings.previewMirrored)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                            WebcamTrackingOverlay(
                                outline: movement.previewOutline(mirrored: session.settings.previewMirrored),
                                framingTarget: movement.previewFramingTarget(mirrored: session.settings.previewMirrored),
                                status: movement.followStatus,
                                videoAspectRatio: (session.activeCaptureFormat ?? preview.actualFormat).map { Double($0.width) / Double(max(1, $0.height)) } ?? (16.0 / 9.0),
                                mirrored: session.settings.previewMirrored,
                                dragEnabled: movement.canDragToTrack,
                                onSelectTarget: { rect in
                                    Task { await movement.selectTrackingTarget(normalizedRect: rect) }
                                }
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                        } else {
                            Image(systemName: "video.slash").font(.largeTitle).foregroundStyle(.secondary)
                        }
                        if session.phase == .preparing {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("Preparing capture…").font(.callout.weight(.medium))
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(.ultraThinMaterial, in: Capsule())
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 280, maxHeight: .infinity)

                    if movement.shouldShowPanel {
                        WebcamCameraControlPanel()
                    }
                }

                WebcamAudioMeterBar(
                    microphoneName: microphoneName,
                    isSilent: session.settings.effectiveWebcamMicrophoneID == nil,
                    level: preview.microphoneLevel,
                    dBFS: preview.microphoneLevelDBFS,
                    peakDBFS: preview.microphonePeakDBFS
                )

                if let failedName = session.failedInputName {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(failedName) disconnected — recording paused").font(.callout.weight(.semibold))
                            Text(session.recoverableFootageAvailable
                                 ? "Recorded footage is preserved. Reconnect \(failedName) to resume, or finalize the take."
                                 : "Reconnect \(failedName) to resume, or finalize to return.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(
                            session.isReconnectingInput ? "Reconnecting…" : "Reconnect Input",
                            systemImage: "arrow.clockwise"
                        ) {
                            session.resume()
                        }
                        .buttonStyle(.bordered)
                        .disabled(session.isReconnectingInput)
                        .accessibilityIdentifier("recording.webcam.reconnectInput")
                        Button("Finalize Take", systemImage: "stop.fill") {
                            Task { await session.stop() }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .accessibilityIdentifier("recording.webcam.finalizeTake")
                    }
                    .padding(10)
                    .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
                } else if let error = session.error {
                    Text(error).font(.caption).foregroundStyle(.red)
                }

                Divider()

                HStack(spacing: 12) {
                    if session.phase == .preparing {
                        ProgressView().controlSize(.small)
                        Text("Preparing").font(.headline)
                        Spacer()
                        Button("Cancel", role: .cancel) { setup.cancel() }
                            .accessibilityIdentifier("recording.webcam.cancel")
                    } else if session.phase == .finalizing {
                        ProgressView().controlSize(.small)
                        Text("Saving take…").font(.headline)
                        Spacer()
                    } else {
                        Image(systemName: session.phase == .paused ? "pause.circle.fill" : "record.circle.fill")
                            .foregroundStyle(session.phase == .paused ? .orange : .red)
                        Text(session.phase == .paused ? "Paused" : "Recording").font(.headline)
                        Text(Self.formatClock(session.elapsed))
                            .font(.headline.monospacedDigit())
                            .accessibilityIdentifier("recording.webcam.clock")
                        Spacer()
                        if session.phase == .paused {
                            Button(
                                session.isReconnectingInput ? "Reconnecting…" : "Resume",
                                systemImage: "play.fill"
                            ) { session.resume() }
                                .buttonStyle(.bordered)
                                .disabled(session.isReconnectingInput)
                                .accessibilityIdentifier("recording.toolbar.resume")
                        } else {
                            Button("Pause", systemImage: "pause.fill") { session.pause() }
                                .buttonStyle(.bordered)
                                .disabled(!session.canPause)
                                .accessibilityIdentifier("recording.toolbar.pause")
                        }
                        Button("Stop", systemImage: "stop.fill") { Task { await session.stop() } }
                            .buttonStyle(.borderedProminent)
                            .tint(.red)
                            .accessibilityIdentifier("recording.toolbar.stop")
                    }
                }
            }
            .padding(18)
        }
    }

    static func formatClock(_ elapsed: Double) -> String {
        let total = max(0, Int(elapsed))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return String(format: "%02d:%02d:%02d", h, m, s)
    }
}

struct WebcamCameraControlPanel: View {
    @State private var movement = CameraMovementController.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Camera controls").font(.headline)

            if !movement.capabilities.hasAnyControl {
                if let hint = movement.capabilities.controlHint {
                    Text(hint)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("recording.webcam.virtualHint")
                }
            } else {
                if movement.capabilities.supportsPanTilt || movement.capabilities.supportsCenter {
                    VStack(spacing: 4) {
                        if movement.capabilities.supportsPanTilt {
                            holdDirectionButton(.up, symbol: "chevron.up")
                        }
                        HStack(spacing: 4) {
                            if movement.capabilities.supportsPanTilt {
                                holdDirectionButton(.left, symbol: "chevron.left")
                            }
                            if movement.capabilities.supportsCenter {
                                Button {
                                    Task { await movement.center() }
                                } label: {
                                    Image(systemName: "scope").frame(width: 28, height: 24)
                                }
                                .buttonStyle(.bordered)
                                .help("Center camera")
                                .accessibilityLabel("Center")
                                .accessibilityIdentifier("recording.webcam.center")
                            }
                            if movement.capabilities.supportsPanTilt {
                                holdDirectionButton(.right, symbol: "chevron.right")
                            }
                        }
                        if movement.capabilities.supportsPanTilt {
                            holdDirectionButton(.down, symbol: "chevron.down")
                        }
                        if movement.trackingMode == .onDevicePersonFollow {
                            Text("Arrows micro-adjust framing")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .padding(.top, 2)
                            if movement.hasCustomFramingTarget {
                                Button("Reset Framing") {
                                    movement.resetFramingOffset()
                                }
                                .controlSize(.mini)
                                .buttonStyle(.bordered)
                                .accessibilityIdentifier("recording.webcam.resetFraming")
                            }
                        }
                    }
                    .frame(maxWidth: .infinity)
                }

                if movement.capabilities.supportsZoom, let range = movement.capabilities.zoomRange {
                    Divider()
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Zoom").font(.caption.weight(.medium))
                            Spacer()
                            Text(String(format: "%.1f%@", movement.zoom, range.unit))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(
                            value: Binding(
                                get: { movement.zoom },
                                set: { newValue in Task { await movement.setZoom(newValue) } }
                            ),
                            in: range.min...range.max,
                            step: range.step
                        )
                        .accessibilityIdentifier("recording.webcam.zoom")
                        HStack {
                            Text(String(format: "%.0f%@", range.min, range.unit))
                            Spacer()
                            Text(String(format: "%.0f%@", range.max, range.unit))
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }
                }

                if movement.availableTrackingModes.count > 1 {
                    Divider()
                    VStack(alignment: .leading, spacing: 6) {
                        Picker("Tracking", selection: Binding(
                            get: { movement.trackingMode },
                            set: { mode in Task { await movement.setTrackingMode(mode) } }
                        )) {
                            ForEach(movement.availableTrackingModes) { mode in
                                Text(mode.rawValue).tag(mode)
                            }
                        }
                        .pickerStyle(.menu)
                        .accessibilityIdentifier("recording.webcam.tracking")

                        if movement.trackingMode == .onDevicePersonFollow {
                            Text(movement.followStatus.displayLabel)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        } else if movement.canDragToTrack {
                            Text("Drag a box on the video to track")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if movement.needsBuiltInTrackingConfirmation {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Turn off AI Tracking in Insta360 Link Controller before starting On-Device Person Follow.")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                        HStack {
                            Button("Confirm Off") {
                                Task { await movement.confirmBuiltInTrackingDisabledAndEnableFollow() }
                            }
                            .controlSize(.small)
                            .buttonStyle(.borderedProminent)
                            Button("Cancel") { movement.dismissBuiltInTrackingPrompt() }
                                .controlSize(.small)
                        }
                    }
                    .padding(8)
                    .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                }
            }

            if let error = movement.controlError {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.caption)
                    Text(error).font(.caption2).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Button { movement.clearControlError() } label: { Image(systemName: "xmark").font(.caption2) }
                        .buttonStyle(.plain)
                }
                .padding(6)
                .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
                .accessibilityIdentifier("recording.webcam.controlError")
            }
        }
        .padding(12)
        .frame(width: 215, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.65), in: RoundedRectangle(cornerRadius: 12))
    }

    private func holdDirectionButton(_ direction: CameraMoveDirection, symbol: String) -> some View {
        let isHeld = movement.heldDirection == direction
        return Image(systemName: symbol)
            .frame(width: 28, height: 24)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(isHeld ? Color.accentColor.opacity(0.25) : Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(isHeld ? Color.accentColor : Color.primary.opacity(0.15), lineWidth: 1))
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        movement.startHoldMove(direction)
                    }
                    .onEnded { _ in
                        movement.stopHoldMove()
                    }
            )
            .accessibilityLabel(direction.rawValue)
            .accessibilityIdentifier("recording.webcam.move.\(direction.rawValue.lowercased())")
    }
}

struct WebcamTrackingOverlay: View {
    let outline: CGRect?
    let framingTarget: CGPoint?
    let status: PersonFollowStatus
    let videoAspectRatio: Double
    let mirrored: Bool
    let dragEnabled: Bool
    let onSelectTarget: (CGRect) -> Void

    @State private var dragStart: CGPoint?
    @State private var dragCurrent: CGPoint?

    static func aspectFitRect(in size: CGSize, aspectRatio: Double) -> CGRect {
        guard size.width > 0, size.height > 0, aspectRatio > 0 else {
            return CGRect(origin: .zero, size: size)
        }
        let containerAspect = Double(size.width / size.height)
        if containerAspect > aspectRatio {
            let width = size.height * aspectRatio
            return CGRect(x: (size.width - width) / 2, y: 0, width: width, height: size.height)
        } else {
            let height = size.width / aspectRatio
            return CGRect(x: 0, y: (size.height - height) / 2, width: size.width, height: height)
        }
    }

    static func normalizedUnmirroredRect(from dragRect: CGRect, in videoRect: CGRect, mirrored: Bool) -> CGRect? {
        guard videoRect.width > 1, videoRect.height > 1 else { return nil }
        let clipped = dragRect.intersection(videoRect)
        guard !clipped.isNull, clipped.width >= 20, clipped.height >= 20 else { return nil }
        let normX = (clipped.minX - videoRect.minX) / videoRect.width
        let normY = (clipped.minY - videoRect.minY) / videoRect.height
        let normW = clipped.width / videoRect.width
        let normH = clipped.height / videoRect.height
        let unmirroredX = mirrored ? max(0, 1.0 - (normX + normW)) : normX
        return CGRect(x: unmirroredX, y: normY, width: normW, height: normH)
    }

    var body: some View {
        GeometryReader { geo in
            let videoRect = Self.aspectFitRect(in: geo.size, aspectRatio: videoAspectRatio)

            ZStack {
                Color.clear
                    .contentShape(Rectangle())

                if let rect = outline {
                    let frame = CGRect(
                        x: videoRect.minX + rect.minX * videoRect.width,
                        y: videoRect.minY + rect.minY * videoRect.height,
                        width: rect.width * videoRect.width,
                        height: rect.height * videoRect.height
                    )
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(status == .centered ? Color.green : Color.accentColor, lineWidth: 2)
                        .frame(width: max(8, frame.width), height: max(8, frame.height))
                        .position(x: frame.midX, y: frame.midY)
                        .allowsHitTesting(false)
                }

                if let target = framingTarget {
                    let point = CGPoint(
                        x: videoRect.minX + target.x * videoRect.width,
                        y: videoRect.minY + target.y * videoRect.height
                    )
                    Image(systemName: "plus")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(4)
                        .background(Color.accentColor.opacity(0.75), in: Circle())
                        .position(point)
                        .allowsHitTesting(false)
                }

                if let start = dragStart, let current = dragCurrent {
                    let rawDrag = CGRect(
                        x: min(start.x, current.x),
                        y: min(start.y, current.y),
                        width: abs(current.x - start.x),
                        height: abs(current.y - start.y)
                    )
                    let clipped = rawDrag.intersection(videoRect)
                    if !clipped.isNull, clipped.width > 4, clipped.height > 4 {
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Color.accentColor.opacity(0.16))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                            )
                            .frame(width: clipped.width, height: clipped.height)
                            .position(x: clipped.midX, y: clipped.midY)
                            .allowsHitTesting(false)
                    }
                }
            }
            .allowsHitTesting(dragEnabled)
            .gesture(
                DragGesture(minimumDistance: 12)
                    .onChanged { value in
                        guard dragEnabled else { return }
                        if dragStart == nil { dragStart = value.startLocation }
                        dragCurrent = value.location
                    }
                    .onEnded { value in
                        defer {
                            dragStart = nil
                            dragCurrent = nil
                        }
                        guard dragEnabled else { return }
                        let start = dragStart ?? value.startLocation
                        let end = value.location
                        let dragRect = CGRect(
                            x: min(start.x, end.x),
                            y: min(start.y, end.y),
                            width: abs(end.x - start.x),
                            height: abs(end.y - start.y)
                        )
                        if let normalized = Self.normalizedUnmirroredRect(from: dragRect, in: videoRect, mirrored: mirrored) {
                            onSelectTarget(normalized)
                        }
                    }
            )
            .accessibilityIdentifier("recording.webcam.trackingOverlay")
        }
    }
}

struct WebcamAudioMeterBar: View {
    let microphoneName: String?
    let isSilent: Bool
    let level: Double
    let dBFS: Double
    let peakDBFS: Double

    var body: some View {
        if isSilent {
            Label("None — silent", systemImage: "mic.slash")
                .font(.callout)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("recording.webcam.silentMeter")
        } else {
            HStack(spacing: 10) {
                Image(systemName: "mic.fill").foregroundStyle(.secondary)
                Text(microphoneName ?? "Microphone").font(.callout).lineLimit(1)
                GeometryReader { geo in
                    let width = max(1, geo.size.width)
                    let fillWidth = width * min(1, max(0, level))
                    let peakPosition = width * RecordingAudioMeter.normalized(fromDBFS: peakDBFS)
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.15))
                        Capsule()
                            .fill(level > 0.9 ? Color.red : level > 0.72 ? Color.yellow : Color.green)
                            .frame(width: fillWidth)
                        Rectangle()
                            .fill(Color.yellow)
                            .frame(width: 2, height: 10)
                            .offset(x: max(0, min(width - 2, peakPosition)))
                    }
                }
                .frame(width: 130, height: 8)
                Text(String(format: "%.0f dBFS · Peak %.0f", dBFS, peakDBFS))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .accessibilityIdentifier("recording.webcam.audioMeter")
        }
    }
}

/// Restricts window dragging to the top titlebar strip so interactive controls
/// (such as press-and-hold D-pad buttons and the zoom slider) never initiate
/// window drags or lose release events.
private struct WebcamWindowDragRegion: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { DragHandleNSView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class DragHandleNSView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }
        override func mouseDown(with event: NSEvent) {
            window?.performDrag(with: event)
        }
    }
}
