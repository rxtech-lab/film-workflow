import AppKit
import SwiftData

/// Injectable operations for serialized webcam switching (live defaults target
/// `CameraMovementController.shared` and `WebcamPreviewController.shared`).
struct WebcamSwitchOperations {
    var attachedCameraID: @MainActor () -> String?
    var detachAdapter: @MainActor (MovementStopReason) async -> Void
    var selectPreviewCamera: @MainActor (String, CameraCaptureFormat?) async -> Void
    var stopPreviewCamera: @MainActor () async -> Void
    var attachAdapter: @MainActor (RecordingSource?) async -> Void
    var updateCaptureContext: @MainActor (String?, Bool) async -> Void

    static let live = WebcamSwitchOperations(
        attachedCameraID: {
            CameraMovementController.shared.attachedDeviceID
        },
        detachAdapter: { reason in
            await CameraMovementController.shared.detachCurrent(reason: reason)
        },
        selectPreviewCamera: { id, format in
            await WebcamPreviewController.shared.selectCamera(id: id, requestedFormat: format)
        },
        stopPreviewCamera: {
            await WebcamPreviewController.shared.stopCamera()
        },
        attachAdapter: { source in
            await CameraMovementController.shared.selectCamera(source)
        },
        updateCaptureContext: { format, recordingActive in
            await CameraMovementController.shared.updateCaptureContext(format: format, recordingActive: recordingActive)
        }
    )
}

@MainActor @Observable final class RecordingSetup {
    static let shared = RecordingSetup()
    private(set) var isPresented = false
    private(set) var isEditing = false
    private(set) var isBusy = false
    /// True from the mouse-down that starts an area drag until its mouse-up.
    /// Keeps the Start button looking live and stops the toolbar walking around
    /// under the cursor while the rect is still being dragged out.
    private(set) var isAdjustingArea = false
    /// What the drag started from, so an abandoned drag can put it back.
    private var areaDragOriginKind: RecordingSourceKind?
    private(set) var project: ScreenRecordingProject?
    private(set) var document: ProjectDocument?
    private(set) var replay = false
    var pending = RecordingSettings()
    var error: String?
    /// Notice displayed beside Record when switching cameras falls back to the
    /// closest supported resolution.
    var formatChangeNotice: String?
    private var refreshTask: Task<Void, Never>?
    private var startTask: Task<Void, Never>?
    private var webcamSwitchTask: Task<Void, Never>?
    private var webcamSwitchToken: UInt64 = 0
    /// Test seam for verifying serialized camera switch ordering without physical hardware.
    var webcamSwitchOperations: WebcamSwitchOperations = .live

    var hasPermissions: Bool { RecordingPermissions.shared.allows(pending, replay: replay) }

    var missingSavedCameraName: String? {
        guard pending.isWebcam else { return nil }
        let id = pending.effectiveWebcamCameraID
        guard !id.isEmpty, !RecordingSources.shared.cameras.contains(where: { $0.id == id }) else { return nil }
        return pending.webcamCameraName ?? id
    }

    var missingSavedMicrophoneName: String? {
        guard pending.isWebcam, let id = pending.effectiveWebcamMicrophoneID else { return nil }
        guard !RecordingSources.shared.microphones.contains(where: { $0.id == id }) else { return nil }
        return pending.webcamMicrophoneName ?? id
    }

    var availableWebcamFormats: [CameraCaptureFormat] {
        guard pending.isWebcam else { return [] }
        let id = pending.effectiveWebcamCameraID
        guard !id.isEmpty else { return [] }
        return RecordingSources.shared.formats(forCameraID: id)
    }

    var selectionError: String? {
        let sources = RecordingSources.shared
        switch pending.sourceKind {
        case .window:
            if pending.selectedWindowIDs.isEmpty { return "Select at least one window." }
            if pending.selectedWindowIDs.contains(where: { id in !sources.windows.contains { $0.id == id } }) { return "A selected window is unavailable. Update your selection." }
        case .display, .area:
            guard let display = sources.displays.first(where: { $0.id == pending.sourceID }) else { return "Choose a display." }
            if pending.sourceKind == .area, !RecordingSelectionGeometry.validArea(pending.area, in: display.frame) { return "Drag on a display to select a recording area." }
        case .device:
            if !sources.deviceScreens.contains(where: { $0.id == pending.sourceID }) { return "Choose a connected device." }
        case .webcam:
            let cameraID = pending.effectiveWebcamCameraID
            if cameraID.isEmpty { return "Choose a camera." }
            if let missingCam = missingSavedCameraName {
                return "Saved camera \"\(missingCam)\" is disconnected. Reconnect it or choose another camera."
            }
            if let missingMic = missingSavedMicrophoneName {
                return "Saved microphone \"\(missingMic)\" is disconnected. Reconnect it, choose another microphone, or select None."
            }
            return nil
        }
        if pending.cameraIDs.contains(where: { id in !sources.cameras.contains { $0.id == id } }) { return "A selected camera is disconnected." }
        if pending.microphoneIDs.contains(where: { id in !sources.microphones.contains { $0.id == id } }) { return "A selected microphone is disconnected." }
        if pending.audioMode == .selectedApps, pending.applicationBundleIDs.isEmpty { return "Choose an app for audio capture." }
        return nil
    }

    var canStart: Bool {
        guard isPresented && !isBusy && hasPermissions && selectionError == nil else { return false }
        if pending.isWebcam {
            return WebcamPreviewController.shared.isReady(
                forCameraID: pending.effectiveWebcamCameraID,
                requestedFormat: pending.webcamFormat
            )
        }
        return true
    }

    /// A drag in flight keeps the record button looking armed even while the
    /// half-dragged rect is still too small to record. Starting is still gated
    /// on `canStart`; this only governs appearance.
    var startControlEnabled: Bool { canStart || isAdjustingArea }

    @discardableResult
    func openQuickRecording(in document: ProjectDocument, initialKind: RecordingSourceKind? = nil) throws -> ScreenRecordingProject {
        guard !RecordingSession.shared.isActive, !isBusy else { throw RecordingError.message("Another recording session is active.") }
        if isPresented, let project {
            if let initialKind { choose(initialKind) }
            RecordingWindows.shared.showSetup()
            return project
        }
        let context = document.container.mainContext
        var descriptor = FetchDescriptor<ScreenRecordingProject>(sortBy: [SortDescriptor(\.updatedAt, order: .reverse)])
        descriptor.fetchLimit = 1
        let project: ScreenRecordingProject
        if let existing = try context.fetch(descriptor).first {
            project = existing
        } else {
            project = ScreenRecordingProject(name: String(localized: "Screen Recording"))
            context.insert(project)
            do { try context.save() } catch { context.delete(project); throw error }
        }
        open(project: project, document: document, initialKind: initialKind)
        pending.mode = .content
        return project
    }

    func open(
        project: ScreenRecordingProject,
        document: ProjectDocument,
        replay: Bool = false,
        editing: Bool = false,
        initialKind: RecordingSourceKind? = nil
    ) {
        guard !isBusy else { return }
        if isPresented {
            if let initialKind { choose(initialKind) }
            RecordingWindows.shared.showSetup()
            return
        }
        let session = RecordingSession.shared
        guard !session.isActive || (editing && session.phase == .paused && session.project?.id == project.id) else { return }
        self.project = project; self.document = document; self.replay = replay
        isEditing = editing; pending = editing ? session.settings : project.settings
        if let initialKind {
            pending.sourceKind = initialKind
            if initialKind == .webcam { pending.mode = .content }
        }
        error = nil; formatChangeNotice = nil; isPresented = true
        RecordingPermissions.shared.refresh()
        RecordingSources.shared.refreshDevices()
        if pending.isWebcam {
            prepareWebcamDefaultsIfNeeded()
        }
        RecordingWindows.shared.showSetup()
        if pending.isWebcam {
            Task { await syncWebcamHardware() }
        }
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.isPresented else { return }
                RecordingPermissions.shared.refresh()
                if self.pending.isWebcam {
                    if !self.isBusy {
                        RecordingSources.shared.refreshDevices()
                        self.prepareWebcamDefaultsIfNeeded()
                        await self.syncWebcamPreviewIfReconnected()
                        self.updateSelection()
                    }
                } else if RecordingPermissions.shared.baseGranted && !self.isBusy {
                    do {
                        try await RecordingSources.shared.refresh(includeScreenSources: true)
                        guard !Task.isCancelled, self.isPresented else { return }
                        if self.pending.sourceID.isEmpty, [.display, .area].contains(self.pending.sourceKind) {
                            self.pending.sourceID = RecordingSources.shared.displays.first?.id ?? ""
                        }
                        self.updateSelection()
                    } catch { self.error = error.localizedDescription }
                } else if !self.hasPermissions { RecordingSelectionOverlays.shared.dismiss() }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    func choose(_ kind: RecordingSourceKind) {
        guard !isBusy else { return }
        let wasWebcam = pending.isWebcam
        isAdjustingArea = false; areaDragOriginKind = nil
        let windows = pending.selectedWindowIDs
        pending.sourceKind = kind
        error = nil
        switch kind {
        case .window:
            pending.selectedWindowIDs = windows
        case .display, .area:
            if !RecordingSources.shared.displays.contains(where: { $0.id == pending.sourceID }) { pending.sourceID = RecordingSources.shared.displays.first?.id ?? "" }
        case .device:
            if !RecordingSources.shared.deviceScreens.contains(where: { $0.id == pending.sourceID }) { pending.sourceID = RecordingSources.shared.deviceScreens.first?.id ?? "" }
        case .webcam:
            pending.mode = .content
            RecordingSources.shared.refreshDevices()
            prepareWebcamDefaultsIfNeeded()
            RecordingSelectionOverlays.shared.dismiss()
            Task { await syncWebcamHardware() }
        }
        if wasWebcam && !pending.isWebcam {
            formatChangeNotice = nil
            let previousSwitch = cancelInFlightWebcamSwitch()
            let ops = webcamSwitchOperations
            Task {
                await previousSwitch?.value
                await ops.detachAdapter(.cameraChange)
                await WebcamPreviewController.shared.stopAll()
            }
        }
        updateSelection()
    }

    func selectWebcamCamera(id: String) {
        guard !isBusy else { return }
        let previousFormat = pending.webcamFormat
        let source = RecordingSources.shared.cameras.first { $0.id == id }
        pending.setWebcamCamera(id: id, name: source?.name)
        let supported = RecordingSources.shared.formats(forCameraID: id)
        let negotiated = CameraCaptureFormat.closest(to: previousFormat, in: supported)
        pending.webcamFormat = negotiated.selected
        if let selected = negotiated.selected {
            pending.cameraFPS = selected.fps
        }
        if negotiated.changed, let selected = negotiated.selected, let previousFormat {
            formatChangeNotice = "\(previousFormat.displayLabel) isn’t supported on \(source?.name ?? "this camera") — switched to \(selected.displayLabel)."
        } else {
            formatChangeNotice = nil
        }
        error = nil
        // Keep the microphone and its live meter running across camera switches;
        // serialize the switch so the old adapter stops/detaches before preview switches.
        scheduleWebcamCameraSwitch(
            cameraID: id,
            source: source,
            requestedFormat: pending.webcamFormat
        )
        updateSelection()
    }

    func selectWebcamMicrophone(id: String?) {
        guard !isBusy else { return }
        let normalized = (id?.isEmpty == false) ? id : nil
        let source = normalized.flatMap { target in RecordingSources.shared.microphones.first { $0.id == target } }
        pending.setWebcamMicrophone(id: normalized, name: source?.name)
        error = nil
        Task {
            if normalized != nil, !RecordingPermissions.shared.microphoneGranted, !RecordingPermissions.shared.isMicrophoneDenied {
                await RecordingPermissions.shared.request(.microphone)
            }
            await WebcamPreviewController.shared.selectMicrophone(id: normalized)
        }
        updateSelection()
    }

    func selectWebcamFormat(_ format: CameraCaptureFormat) {
        guard !isBusy else { return }
        pending.webcamFormat = format
        pending.cameraFPS = format.fps
        formatChangeNotice = nil
        error = nil
        let cameraID = pending.effectiveWebcamCameraID
        guard !cameraID.isEmpty else { return }
        let source = RecordingSources.shared.cameras.first { $0.id == cameraID }
        scheduleWebcamCameraSwitch(
            cameraID: cameraID,
            source: source,
            requestedFormat: format
        )
    }

    @discardableResult
    private func cancelInFlightWebcamSwitch() -> Task<Void, Never>? {
        webcamSwitchToken &+= 1
        let previous = webcamSwitchTask
        previous?.cancel()
        webcamSwitchTask = nil
        return previous
    }

    private func scheduleWebcamCameraSwitch(
        cameraID: String,
        source: RecordingSource?,
        requestedFormat: CameraCaptureFormat?
    ) {
        let previous = cancelInFlightWebcamSwitch()
        let token = webcamSwitchToken
        let ops = webcamSwitchOperations
        webcamSwitchTask = Task { [weak self] in
            await previous?.value
            guard let self, !Task.isCancelled, self.webcamSwitchToken == token else { return }

            let targetID = (!cameraID.isEmpty && source != nil) ? cameraID : nil

            // Reconcile from actual attached adapter state: always stop and detach any
            // different camera's adapter BEFORE switching preview, even when a format change
            // superseded an earlier camera switch mid-flight.
            if let currentAttached = ops.attachedCameraID(), currentAttached != targetID {
                await ops.detachAdapter(targetID == nil ? .disconnect : .cameraChange)
                guard !Task.isCancelled, self.webcamSwitchToken == token else { return }
            }

            if let targetID, let source {
                await ops.selectPreviewCamera(targetID, requestedFormat)
                guard !Task.isCancelled, self.webcamSwitchToken == token else { return }

                // If the final camera is not yet attached (including when a cancelled switch
                // already detached the previous adapter), attach it now before updating context.
                if ops.attachedCameraID() != targetID {
                    await ops.attachAdapter(source)
                    guard !Task.isCancelled, self.webcamSwitchToken == token else { return }
                }
                let formatLabel = (WebcamPreviewController.shared.actualFormat ?? requestedFormat)?.displayLabel
                await ops.updateCaptureContext(formatLabel, false)
            } else {
                await ops.stopPreviewCamera()
                guard !Task.isCancelled, self.webcamSwitchToken == token else { return }
            }

            if self.webcamSwitchToken == token {
                self.webcamSwitchTask = nil
            }
        }
    }

    private func prepareWebcamDefaultsIfNeeded() {
        let sources = RecordingSources.shared
        // If no camera has ever been saved, default to the first connected camera.
        // If a saved camera ID exists but is disconnected, keep it so we identify it cleanly.
        if pending.effectiveWebcamCameraID.isEmpty, let first = sources.cameras.first {
            pending.setWebcamCamera(id: first.id, name: first.name)
        } else if let connected = sources.cameras.first(where: { $0.id == pending.effectiveWebcamCameraID }) {
            pending.setWebcamCamera(id: connected.id, name: connected.name)
            let supported = sources.formats(forCameraID: connected.id)
            if pending.webcamFormat == nil {
                let initial = CameraCaptureFormat.closest(to: nil, in: supported).selected
                pending.webcamFormat = initial
                if let initial { pending.cameraFPS = initial.fps }
            }
        }
        if let micID = pending.effectiveWebcamMicrophoneID,
           let connectedMic = sources.microphones.first(where: { $0.id == micID }) {
            pending.setWebcamMicrophone(id: connectedMic.id, name: connectedMic.name)
        }
    }

    private func syncWebcamHardware() async {
        guard isPresented, pending.isWebcam else { return }
        if !RecordingPermissions.shared.cameraGranted && !RecordingPermissions.shared.isCameraDenied {
            await RecordingPermissions.shared.request(.camera)
        }
        if pending.effectiveWebcamMicrophoneID != nil,
           !RecordingPermissions.shared.microphoneGranted,
           !RecordingPermissions.shared.isMicrophoneDenied {
            await RecordingPermissions.shared.request(.microphone)
        }
        RecordingSources.shared.refreshDevices()
        prepareWebcamDefaultsIfNeeded()
        let movementController = CameraMovementController.shared
        WebcamPreviewController.shared.onVideoBuffer = { sampleBuffer, orientation in
            movementController.submitVideoBufferFromCaptureQueue(sampleBuffer, orientation: orientation)
        }
        let cameraID = pending.effectiveWebcamCameraID
        let cameraSource = cameraID.isEmpty ? nil : RecordingSources.shared.cameras.first { $0.id == cameraID }
        scheduleWebcamCameraSwitch(
            cameraID: cameraID,
            source: cameraSource,
            requestedFormat: pending.webcamFormat
        )
        await webcamSwitchTask?.value
        if let micID = pending.effectiveWebcamMicrophoneID,
           RecordingSources.shared.microphones.contains(where: { $0.id == micID }) {
            await WebcamPreviewController.shared.selectMicrophone(id: micID)
        } else {
            await WebcamPreviewController.shared.stopMicrophone()
        }
    }

    private func syncWebcamPreviewIfReconnected() async {
        guard isPresented, pending.isWebcam, !RecordingSession.shared.isActive, webcamSwitchTask == nil else { return }
        let cameraID = pending.effectiveWebcamCameraID
        if !cameraID.isEmpty,
           let source = RecordingSources.shared.cameras.first(where: { $0.id == cameraID }),
           WebcamPreviewController.shared.activeCameraID != cameraID,
           RecordingPermissions.shared.cameraGranted {
            scheduleWebcamCameraSwitch(
                cameraID: cameraID,
                source: source,
                requestedFormat: pending.webcamFormat
            )
            await webcamSwitchTask?.value
        }
        if let micID = pending.effectiveWebcamMicrophoneID,
           RecordingSources.shared.microphones.contains(where: { $0.id == micID }),
           WebcamPreviewController.shared.activeMicrophoneID != micID,
           RecordingPermissions.shared.microphoneGranted {
            await WebcamPreviewController.shared.selectMicrophone(id: micID)
        }
    }

    func toggleWindow(_ id: String) {
        guard !isBusy else { return }
        var ids = pending.selectedWindowIDs
        if ids.contains(id) { ids.removeAll { $0 == id } } else { ids.append(id) }
        pending.selectedWindowIDs = ids
        updateSelection()
    }
    func beginAreaDrag(displayID: String) {
        guard !isBusy else { return }
        areaDragOriginKind = pending.sourceKind
        isAdjustingArea = true
        if !displayID.isEmpty { pending.sourceID = displayID }
    }
    /// A drag on a display becomes an area selection, so the existing area
    /// handles, crop and toolbar placement all take over from here.
    func updateAreaDrag(_ rect: CGRect) {
        guard !isBusy, isAdjustingArea else { return }
        if pending.sourceKind != .area { pending.sourceKind = .area }
        pending.area = rect
        updateSelection()
    }
    func endAreaDrag() {
        guard isAdjustingArea else { return }
        isAdjustingArea = false
        // A click with a little jitter, or a drag abandoned below the minimum,
        // must not strand the user in area mode with a red error where they
        // only meant to pick a display.
        if selectionError != nil, areaDragOriginKind == .display {
            pending.sourceKind = .display
            pending.area = .zero
        }
        areaDragOriginKind = nil
        updateSelection()
    }
    func updateSelection() {
        guard isPresented, !isBusy else { return }
        if pending.isWebcam {
            RecordingSelectionOverlays.shared.dismiss()
        } else if hasPermissions {
            RecordingSelectionOverlays.shared.showSetup(settings: pending)
        } else {
            RecordingSelectionOverlays.shared.dismiss()
        }
        // Mid-drag the toolbar would chase the rect around under the cursor.
        // It settles once on mouse-up instead.
        guard !isAdjustingArea else { return }
        RecordingWindows.shared.positionSetup(area: pending.sourceKind == .area ? pending.area : nil)
    }
    func accept() {
        RecordingPermissions.shared.refresh()
        guard canStart, let project, let document else { return }
        isBusy = true; error = nil
        let value = pending, editing = isEditing
        startTask = Task {
            defer { isBusy = false; startTask = nil }
            do {
                try await RecordingSources.shared.refresh(includeScreenSources: !value.isWebcam)
                try Task.checkCancellation()
                guard selectionError == nil, hasPermissions else { throw RecordingError.message(selectionError ?? "Complete permission setup before recording.") }
                if editing {
                    try await RecordingSession.shared.changeSettings(value)
                    project.settings = value; try document.container.mainContext.save()
                    dismiss(keepToolbar: true)
                } else {
                    let old = project.settings
                    project.settings = value
                    do { try document.container.mainContext.save() } catch { project.settings = old; throw error }
                    try await RecordingSession.shared.start(project: project, document: document, replay: replay)
                }
            } catch is CancellationError { }
            catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
                if !isPresented { isPresented = true; RecordingWindows.shared.showSetup() }
            }
        }
    }
    func cancel() {
        guard !(isEditing && isBusy) else { return }
        startTask?.cancel()
        if RecordingSession.shared.phase == .preparing { Task { await RecordingSession.shared.stop() } }
        dismiss(keepToolbar: isEditing)
    }
    func recordingStarted() {
        let keepVisible = RecordingSession.shared.settings.isWebcam
        dismiss(keepToolbar: true, keepWebcamPipeline: keepVisible)
    }
    func returnFromWebcamStartupFailure(message: String) {
        guard isPresented else { return }
        error = message
        RecordingWindows.shared.showSetup()
        Task { await syncWebcamHardware() }
    }
    func sessionEnded() {
        if isEditing, isPresented { dismiss() }
    }
    private func dismiss(keepToolbar: Bool = false, keepWebcamPipeline: Bool = false) {
        isPresented = false
        isAdjustingArea = false; areaDragOriginKind = nil
        refreshTask?.cancel(); refreshTask = nil
        let previousSwitch = keepWebcamPipeline ? nil : cancelInFlightWebcamSwitch()
        let session = RecordingSession.shared
        // For webcam recordings, the recording screen stays visible from setup
        // through Stop. For screen recordings, the toolbar stays only while
        // preparing; once recording begins the pet-side panel takes over.
        if keepToolbar, session.isActive, (session.settings.isWebcam || session.phase == .preparing) {
            RecordingWindows.shared.showRecordingToolbar()
        } else {
            RecordingWindows.shared.hideToolbar()
        }
        RecordingSelectionOverlays.shared.dismiss()
        Task { await RecordingInputPreviewStore.shared.stopAll() }
        if !keepWebcamPipeline {
            let ops = webcamSwitchOperations
            Task {
                await previousSwitch?.value
                await ops.detachAdapter(.stop)
                await WebcamPreviewController.shared.stopAll()
            }
        }
    }

    // MARK: - Test Hooks

    func waitForWebcamSwitchForTesting() async {
        await webcamSwitchTask?.value
    }

    var isRefreshActiveForTesting: Bool { refreshTask != nil }

    func setPresentedForTesting(_ presented: Bool) {
        isPresented = presented
    }

    func startRefreshLoopForTesting() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.isPresented else { return }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }
}

nonisolated enum RecordingSelectionGeometry {
    static func flip(_ rect: CGRect, desktopTop: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: desktopTop - rect.maxY, width: rect.width, height: rect.height)
    }
    static func validArea(_ rect: CGRect, in display: CGRect) -> Bool {
        [rect.minX, rect.minY, rect.width, rect.height].allSatisfy(\.isFinite) && rect.width >= 4 && rect.height >= 4 && display.contains(rect)
    }
    static func drag(from start: CGPoint, to end: CGPoint, within frame: CGRect) -> CGRect {
        let a = CGPoint(x: min(frame.maxX, max(frame.minX, start.x)), y: min(frame.maxY, max(frame.minY, start.y)))
        let b = CGPoint(x: min(frame.maxX, max(frame.minX, end.x)), y: min(frame.maxY, max(frame.minY, end.y)))
        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }
    static func toolbarFrame(size: CGSize, area: CGRect?, visibleFrame: CGRect) -> CGRect {
        let size = CGSize(width: min(size.width, visibleFrame.width - 16), height: size.height)
        var origin = CGPoint(x: (area?.midX ?? visibleFrame.midX) - size.width / 2, y: visibleFrame.minY + 28)
        if let area, area.width > 0 {
            origin.y = area.minY - size.height - 12
            if origin.y < visibleFrame.minY + 8 { origin.y = area.maxY + 12 }
        }
        origin.x = max(visibleFrame.minX + 8, min(origin.x, visibleFrame.maxX - size.width - 8))
        origin.y = max(visibleFrame.minY + 8, min(origin.y, visibleFrame.maxY - size.height - 8))
        return CGRect(origin: origin, size: size)
    }
}

/// Shades the selection overlays paint. Kept here so the values are assertable
/// without rendering, and so every surface draws the same selection language.
nonisolated enum RecordingSelectionStyle {
    /// Everything outside the chosen area dims to this.
    static let areaShade: CGFloat = 0.28
    /// An unselected display dims hard enough to read as "not this one" while
    /// staying legible enough to aim at. The selected display gets no wash.
    static func displayShade(selected: Bool) -> CGFloat { selected ? 0 : 0.6 }
    /// The selected display owns the bright outline; the others recede.
    static func displayOutlineAlpha(selected: Bool) -> CGFloat { selected ? 1 : 0.55 }
}
