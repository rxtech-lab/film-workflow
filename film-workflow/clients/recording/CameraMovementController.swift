import AppKit
import CoreGraphics
import CoreMedia
import Foundation
import ImageIO
import OSLog

private let cameraControlLogger = Logger(subsystem: "rxlab.film-workflow", category: "CameraControl")

nonisolated enum MovementStopReason: String, Sendable {
    case release
    case focusLost
    case pause
    case stop
    case disconnect
    case cameraChange
    case manualOverride
}

/// Lock-guarded dispatch snapshot so the camera capture queue can read whether
/// on-device Vision analysis is active without hopping to MainActor per frame.
nonisolated private final class FollowDispatchGate: @unchecked Sendable {
    private let lock = NSLock()
    private var enabled = false
    private var generation: UInt64 = 0

    func update(enabled: Bool, generation: UInt64) {
        lock.lock()
        self.enabled = enabled
        self.generation = generation
        lock.unlock()
    }

    func snapshot() -> (enabled: Bool, generation: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        return (enabled, generation)
    }
}

/// Single-controller movement arbiter for the selected webcam camera.
/// Coordinates hardware adapter attachment/detachment, manual directional/Center/Zoom
/// commands, built-in tracking verification, drag-to-track subject selection,
/// smooth on-device Vision tracking, and live framing micro-adjustment.
@MainActor @Observable final class CameraMovementController {
    static let shared = CameraMovementController()

    private(set) var attachedDeviceID: String?
    private(set) var capabilities: CameraControlCapabilities = .empty
    private(set) var trackingMode: CameraTrackingMode = .off
    private(set) var builtInTrackingStatus: BuiltInTrackingState = .unchecked
    private(set) var followStatus: PersonFollowStatus = .idle
    private(set) var previewSubjectBox: CGRect?
    private(set) var framingTarget: CGPoint = CGPoint(x: 0.5, y: 0.5)
    private(set) var heldDirection: CameraMoveDirection?
    private(set) var zoom: Double = 1.0
    private(set) var controlError: String?
    private(set) var needsBuiltInTrackingConfirmation = false
    private(set) var userConfirmedBuiltInTrackingOff = false
    private(set) var isAttaching = false

    private var adapter: (any CameraControlAdapter)?
    private let adapterResolver: (RecordingSource) -> CameraAdapterResolution
    private let detector: WebcamPersonFollowDetector
    private let nowProvider: () -> Double
    private let hasCustomNowProvider: Bool
    private var tracker = PersonFollowTracker()
    private var controlGeneration: UInt64 = 0
    private var staleCheckTask: Task<Void, Never>?
    private var followCommandTask: Task<Void, Never>?
    private var manualMoveTask: Task<Void, Never>?
    private var zoomTask: Task<Void, Never>?
    private var pendingZoomTarget: Double?
    private var isMicroAdjustingWhileTracking = false
    private var pendingFramingReanchor = false
    private var focusObserver: NSObjectProtocol?
    private let dispatchGate = FollowDispatchGate()
    private var activeCaptureFormatLabel: String?
    private var isRecordingActive = false

    var availableTrackingModes: [CameraTrackingMode] { capabilities.availableTrackingModes }
    var shouldShowPanel: Bool { capabilities.hasAnyControl || capabilities.controlHint != nil || controlError != nil }
    var canDragToTrack: Bool { capabilities.supportsPanTilt && capabilities.supportsVerifiedStop }
    var hasCustomFramingTarget: Bool {
        abs(framingTarget.x - 0.5) > 0.015 || abs(framingTarget.y - 0.5) > 0.015
    }
    var droppedAnalysisFrames: Int { detector.droppedAnalysisFrames }

    init(
        adapterResolver: ((RecordingSource) -> CameraAdapterResolution)? = nil,
        detector: WebcamPersonFollowDetector? = nil,
        nowProvider: (() -> Double)? = nil
    ) {
        self.adapterResolver = adapterResolver ?? { CameraAdapterRegistry.resolution(for: $0) }
        self.detector = detector ?? WebcamPersonFollowDetector()
        self.hasCustomNowProvider = nowProvider != nil
        self.nowProvider = nowProvider ?? { CMClockGetTime(CMClockGetHostTimeClock()).seconds }
        self.detector.onDetections = { [weak self] boxes, timestamp, generation in
            Task { @MainActor [weak self] in
                self?.handleDetections(boxes, at: timestamp, generation: generation)
            }
        }
        focusObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.stopAllMovement(reason: .focusLost)
            }
        }
    }

    func previewOutline(mirrored: Bool) -> CGRect? {
        guard trackingMode == .onDevicePersonFollow, let box = previewSubjectBox else { return nil }
        guard mirrored else { return box }
        return CGRect(x: max(0, 1.0 - box.maxX), y: box.minY, width: box.width, height: box.height)
    }

    func previewFramingTarget(mirrored: Bool) -> CGPoint? {
        guard trackingMode == .onDevicePersonFollow, hasCustomFramingTarget else { return nil }
        guard mirrored else { return framingTarget }
        return CGPoint(x: max(0, min(1, 1.0 - framingTarget.x)), y: framingTarget.y)
    }

    func updateCaptureContext(format: String?, recordingActive: Bool) async {
        activeCaptureFormatLabel = format
        isRecordingActive = recordingActive
        await adapter?.updateCaptureContext(format: format, recordingActive: recordingActive)
    }

    /// Attaches the adapter for `source` after cancelling queued commands, stopping
    /// the old device, and detaching the old adapter.
    func selectCamera(_ source: RecordingSource?) async {
        await detachCurrent(reason: .cameraChange)
        guard let source else { return }
        attachedDeviceID = source.id
        controlError = nil
        needsBuiltInTrackingConfirmation = false
        userConfirmedBuiltInTrackingOff = false

        cameraControlLogger.info("CAMERA: selectCamera name=\(source.name, privacy: .public) id=\(source.id, privacy: .public) model=\(source.modelID ?? "nil", privacy: .public) virtual=\(String(describing: source.isVirtualCamera), privacy: .public)")
        switch adapterResolver(source) {
        case .none:
            cameraControlLogger.info("CAMERA: selectCamera resolved=.none for \(source.name, privacy: .public)")
            capabilities = .empty
        case .virtualHint(let hint):
            cameraControlLogger.info("CAMERA: selectCamera resolved=.virtualHint for \(source.name, privacy: .public)")
            capabilities = .virtualHint(hint)
        case .adapter(let newAdapter):
            isAttaching = true
            defer { isAttaching = false }
            let targetID = source.id
            do {
                await newAdapter.updateCaptureContext(format: activeCaptureFormatLabel, recordingActive: isRecordingActive)
                let caps = try await newAdapter.attach()
                guard attachedDeviceID == targetID else {
                    await newAdapter.detach()
                    return
                }
                adapter = newAdapter
                capabilities = caps
                cameraControlLogger.info("CAMERA: selectCamera attached \(source.name, privacy: .public) panTilt=\(caps.supportsPanTilt) rel=\(caps.supportsRelativePanTilt) abs=\(caps.supportsAbsolutePanTilt) center=\(caps.supportsCenter) zoom=\(caps.supportsZoom) showPanel=\(self.shouldShowPanel) status=\(caps.hardwareTrialStatus, privacy: .public)")
                let settings = try? await newAdapter.readSettings()
                if let z = settings?.zoom { zoom = z }
                else if let minZ = caps.zoomRange?.min { zoom = minZ }
                if let state = settings?.builtInTracking {
                    builtInTrackingStatus = state
                } else {
                    builtInTrackingStatus = await newAdapter.readBuiltInTrackingState()
                }
            } catch {
                guard attachedDeviceID == targetID else { return }
                cameraControlLogger.error("CAMERA: selectCamera attach failed for \(source.name, privacy: .public): \(error.localizedDescription, privacy: .public)")
                capabilities = .empty
                controlError = error.localizedDescription
            }
        }
    }

    func detachCurrent(reason: MovementStopReason = .cameraChange) async {
        bumpGeneration()
        staleCheckTask?.cancel(); staleCheckTask = nil
        followCommandTask?.cancel(); followCommandTask = nil
        manualMoveTask?.cancel(); manualMoveTask = nil
        zoomTask?.cancel(); zoomTask = nil; pendingZoomTarget = nil
        isMicroAdjustingWhileTracking = false
        pendingFramingReanchor = false
        heldDirection = nil
        trackingMode = .off
        followStatus = .idle
        previewSubjectBox = nil
        tracker.reset()
        framingTarget = tracker.framingTarget
        detector.setTrackedObjectRect(nil)
        controlError = nil
        needsBuiltInTrackingConfirmation = false

        let oldAdapter = adapter
        adapter = nil
        attachedDeviceID = nil
        capabilities = .empty
        builtInTrackingStatus = .unchecked
        if let oldAdapter {
            await oldAdapter.cancelPendingCommands()
            await oldAdapter.detach()
        }
    }

    func setTrackingMode(_ mode: CameraTrackingMode) async {
        controlError = nil
        guard availableTrackingModes.contains(mode) else {
            trackingMode = .off
            return
        }
        if mode == trackingMode { return }

        // Stop any existing movement or follow before switching controllers.
        bumpGeneration()
        staleCheckTask?.cancel(); staleCheckTask = nil
        followCommandTask?.cancel(); followCommandTask = nil
        manualMoveTask?.cancel(); manualMoveTask = nil
        isMicroAdjustingWhileTracking = false
        pendingFramingReanchor = false
        heldDirection = nil
        previewSubjectBox = nil
        tracker.reset()
        framingTarget = tracker.framingTarget
        detector.setTrackedObjectRect(nil)
        needsBuiltInTrackingConfirmation = false

        guard let adapter else {
            trackingMode = .off
            followStatus = .idle
            return
        }
        await adapter.cancelPendingCommands()
        try? await adapter.stopMovement()

        switch mode {
        case .off:
            if capabilities.supportsBuiltInTrackingToggle {
                do { try await adapter.setBuiltInTracking(enabled: false) }
                catch { controlError = error.localizedDescription }
            }
            trackingMode = .off
            followStatus = .idle

        case .onDevicePersonFollow:
            guard capabilities.supportsPanTilt && capabilities.supportsVerifiedStop else {
                trackingMode = .off
                controlError = "On-Device Person Follow requires verified pan, tilt, and stop controls."
                return
            }
            let state = await adapter.readBuiltInTrackingState()
            builtInTrackingStatus = state
            switch state {
            case .inactive, .unsupported:
                activateLocalFollow()
            case .active:
                if capabilities.supportsBuiltInTrackingToggle {
                    do {
                        try await adapter.setBuiltInTracking(enabled: false)
                        builtInTrackingStatus = .inactive
                        activateLocalFollow()
                    } catch {
                        trackingMode = .off
                        controlError = "Disable built-in tracking in Insta360 Link Controller before starting On-Device Person Follow."
                    }
                } else {
                    trackingMode = .off
                    needsBuiltInTrackingConfirmation = true
                    controlError = "Built-in camera tracking is active. Disable it in Insta360 Link Controller first."
                }
            case .unchecked:
                if userConfirmedBuiltInTrackingOff {
                    activateLocalFollow()
                } else {
                    trackingMode = .off
                    needsBuiltInTrackingConfirmation = true
                }
            }

        case .cameraTracking:
            guard capabilities.supportsBuiltInTrackingToggle else {
                trackingMode = .off
                controlError = "Camera Tracking is not controllable from this camera's adapter."
                return
            }
            do {
                try await adapter.setBuiltInTracking(enabled: true)
                builtInTrackingStatus = .active
                trackingMode = .cameraTracking
                followStatus = .idle
            } catch {
                trackingMode = .off
                controlError = error.localizedDescription
            }
        }
    }

    /// Starts (or re-locks) on-device tracking onto a user-dragged normalized top-left rectangle
    /// in unmirrored camera coordinates (`0...1`).
    func selectTrackingTarget(normalizedRect: CGRect) async {
        controlError = nil
        guard canDragToTrack, let adapter else { return }

        let x = max(0.0, min(0.95, Double(normalizedRect.minX)))
        let y = max(0.0, min(0.95, Double(normalizedRect.minY)))
        let w = max(0.04, min(1.0 - x, Double(normalizedRect.width)))
        let h = max(0.04, min(1.0 - y, Double(normalizedRect.height)))
        let clamped = CGRect(x: x, y: y, width: w, height: h)

        cameraControlLogger.info("CAMERA: selectTrackingTarget rect=(\(x, format: .fixed(precision: 2)), \(y, format: .fixed(precision: 2)), \(w, format: .fixed(precision: 2)), \(h, format: .fixed(precision: 2)))")

        let wasCameraTracking = trackingMode == .cameraTracking
        needsBuiltInTrackingConfirmation = false
        userConfirmedBuiltInTrackingOff = true
        isMicroAdjustingWhileTracking = false
        pendingFramingReanchor = false
        manualMoveTask?.cancel(); manualMoveTask = nil
        followCommandTask?.cancel(); followCommandTask = nil
        heldDirection = nil

        await adapter.cancelPendingCommands()
        try? await adapter.stopMovement()
        if wasCameraTracking, capabilities.supportsBuiltInTrackingToggle {
            try? await adapter.setBuiltInTracking(enabled: false)
            builtInTrackingStatus = .inactive
        }

        activateLocalFollow(initialTarget: clamped)
    }

    /// Resets any live framing micro-adjustment back to frame center while keeping tracking active.
    func resetFramingOffset() {
        guard trackingMode == .onDevicePersonFollow else { return }
        cameraControlLogger.info("CAMERA: resetFramingOffset")
        pendingFramingReanchor = false
        tracker.resetFramingTarget()
        framingTarget = tracker.framingTarget
    }

    func confirmBuiltInTrackingDisabledAndEnableFollow() async {
        userConfirmedBuiltInTrackingOff = true
        needsBuiltInTrackingConfirmation = false
        controlError = nil
        await setTrackingMode(.onDevicePersonFollow)
    }

    func dismissBuiltInTrackingPrompt() {
        needsBuiltInTrackingConfirmation = false
        trackingMode = .off
    }

    /// Synchronously enters a held directional move so a quick press/release gesture
    /// can never race into runaway movement. When on-device tracking is active,
    /// directional arrows micro-adjust the gimbal and re-anchor the framing target
    /// on release instead of turning tracking off.
    func startHoldMove(_ direction: CameraMoveDirection, speed: Double = 0.6) {
        if heldDirection == direction { return }
        controlError = nil

        if trackingMode == .onDevicePersonFollow {
            manualMoveTask?.cancel()
            followCommandTask?.cancel(); followCommandTask = nil
            isMicroAdjustingWhileTracking = true
            pendingFramingReanchor = false
            heldDirection = direction
            let gen = controlGeneration
            let microSpeed = min(speed, 0.38)
            guard let adapter else { return }
            cameraControlLogger.info("CAMERA: microAdjust startHoldMove dir=\(direction.rawValue, privacy: .public) speed=\(microSpeed)")
            manualMoveTask = Task { [weak self] in
                await adapter.cancelPendingCommands()
                guard let self, !Task.isCancelled, self.controlGeneration == gen, self.heldDirection == direction else { return }
                do {
                    try await adapter.startMove(direction: direction, speed: microSpeed)
                } catch CameraControlError.cancelled {
                } catch {
                    if self.controlGeneration == gen { self.controlError = error.localizedDescription }
                }
            }
            return
        }

        let wasCameraTracking = trackingMode == .cameraTracking
        endAutomaticFollowForManualControl()
        manualMoveTask?.cancel()
        heldDirection = direction
        let gen = controlGeneration
        guard let adapter else { return }
        cameraControlLogger.info("CAMERA: startHoldMove dir=\(direction.rawValue, privacy: .public) speed=\(speed)")
        manualMoveTask = Task { [weak self] in
            await adapter.cancelPendingCommands()
            guard let self, !Task.isCancelled, self.controlGeneration == gen, self.heldDirection == direction else { return }
            if wasCameraTracking, self.capabilities.supportsBuiltInTrackingToggle {
                try? await adapter.setBuiltInTracking(enabled: false)
                self.builtInTrackingStatus = .inactive
            }
            guard !Task.isCancelled, self.controlGeneration == gen, self.heldDirection == direction else { return }
            do {
                try await adapter.startMove(direction: direction, speed: speed)
            } catch CameraControlError.cancelled {
            } catch {
                if self.controlGeneration == gen { self.controlError = error.localizedDescription }
            }
        }
    }

    /// Synchronously exits a held directional move, invalidating any unstarted hold
    /// task and sending an explicit cancel + stop to the adapter.
    func stopHoldMove() {
        guard heldDirection != nil else { return }
        heldDirection = nil
        manualMoveTask?.cancel()

        if isMicroAdjustingWhileTracking && trackingMode == .onDevicePersonFollow {
            isMicroAdjustingWhileTracking = false
            pendingFramingReanchor = true
            let gen = controlGeneration
            cameraControlLogger.info("CAMERA: microAdjust stopHoldMove (re-anchoring framing target)")
            manualMoveTask = Task { [weak self] in
                guard let self, let adapter = self.adapter, self.controlGeneration == gen else { return }
                await adapter.cancelPendingCommands()
                do {
                    try await adapter.stopMovement()
                } catch CameraControlError.cancelled {
                } catch {
                    if self.controlGeneration == gen { self.controlError = error.localizedDescription }
                }
            }
            return
        }

        bumpGeneration()
        manualMoveTask = Task { [weak self] in
            await self?.stopAllMovement(reason: .release)
        }
    }

    func beginManualMove(_ direction: CameraMoveDirection, speed: Double = 0.6) async {
        startHoldMove(direction, speed: speed)
        await manualMoveTask?.value
    }

    func endManualMove() async {
        stopHoldMove()
        await manualMoveTask?.value
    }

    /// Center immediately ends automatic follow, resets framing target, and centers the gimbal.
    func center() async {
        controlError = nil
        let wasCameraTracking = trackingMode == .cameraTracking
        endAutomaticFollowForManualControl()
        manualMoveTask?.cancel(); manualMoveTask = nil
        heldDirection = nil
        guard let adapter else { return }
        let gen = controlGeneration
        await adapter.cancelPendingCommands()
        if wasCameraTracking, capabilities.supportsBuiltInTrackingToggle {
            try? await adapter.setBuiltInTracking(enabled: false)
            builtInTrackingStatus = .inactive
        }
        cameraControlLogger.info("CAMERA: center")
        do {
            try await adapter.center()
        } catch CameraControlError.cancelled {
        } catch {
            if controlGeneration == gen { controlError = error.localizedDescription }
        }
    }

    func setZoom(_ value: Double) async {
        controlError = nil
        zoom = value
        guard adapter != nil else { return }
        pendingZoomTarget = value
        if let existing = zoomTask {
            await existing.value
            return
        }
        let task = Task { [weak self] in
            defer { self?.zoomTask = nil }
            while let self, !Task.isCancelled, let next = self.pendingZoomTarget {
                self.pendingZoomTarget = nil
                guard let adapter = self.adapter else { return }
                cameraControlLogger.info("CAMERA: setZoom value=\(next)")
                do {
                    try await adapter.setZoom(next)
                } catch CameraControlError.cancelled {
                } catch {
                    self.controlError = error.localizedDescription
                }
            }
        }
        zoomTask = task
        await task.value
    }

    /// Stops any active movement, cancels pending adapter commands, and invalidates
    /// late detection results.
    func stopAllMovement(reason: MovementStopReason) async {
        let shouldSuspendFollow = reason != .release
        if shouldSuspendFollow {
            bumpGeneration()
            staleCheckTask?.cancel(); staleCheckTask = nil
            followCommandTask?.cancel(); followCommandTask = nil
            manualMoveTask?.cancel(); manualMoveTask = nil
            isMicroAdjustingWhileTracking = false
            pendingFramingReanchor = false
            previewSubjectBox = nil
            tracker.reset()
            framingTarget = tracker.framingTarget
            detector.setTrackedObjectRect(nil)
            if reason == .stop || reason == .disconnect || reason == .cameraChange || reason == .manualOverride || reason == .focusLost {
                trackingMode = .off
                followStatus = .idle
            } else if trackingMode == .onDevicePersonFollow {
                followStatus = .idle
            }
        }
        heldDirection = nil
        guard let adapter else { return }
        await adapter.cancelPendingCommands()
        do {
            try await adapter.stopMovement()
        } catch CameraControlError.cancelled {
        } catch {
            controlError = error.localizedDescription
        }
    }

    /// Resumes on-device follow cleanly after a recording pause if it remained selected.
    func resumeFollowIfSelected() {
        guard trackingMode == .onDevicePersonFollow, adapter != nil else { return }
        activateLocalFollow()
    }

    nonisolated func submitVideoBufferFromCaptureQueue(_ sampleBuffer: CMSampleBuffer, orientation: CGImagePropertyOrientation = .up) {
        let state = dispatchGate.snapshot()
        guard state.enabled else { return }
        detector.enqueue(sampleBuffer: sampleBuffer, orientation: orientation, generation: state.generation)
    }

    func clearControlError() { controlError = nil }

    /// Test hook for injecting synthetic detection frames deterministically.
    func injectDetectionsForTesting(_ boxes: [CGRect], at timestamp: Double, evaluatedAt: Double? = nil) {
        let now = evaluatedAt ?? (hasCustomNowProvider ? nowProvider() : timestamp)
        handleDetections(boxes, at: timestamp, generation: controlGeneration, receivedAt: now)
    }

    /// Test hook for waiting until in-flight follow or manual command tasks complete.
    func flushCommandsForTesting() async {
        await followCommandTask?.value
        await manualMoveTask?.value
    }

    /// Test hook for checking staleness deterministically.
    func evaluateStalenessForTesting(at timestamp: Double) {
        guard trackingMode == .onDevicePersonFollow else { return }
        if let decision = tracker.evaluateStaleness(at: timestamp) {
            applyDecision(decision, generation: controlGeneration)
        }
    }

    // MARK: - Private

    private func activateLocalFollow(initialTarget: CGRect? = nil) {
        bumpGeneration()
        trackingMode = .onDevicePersonFollow
        isMicroAdjustingWhileTracking = false
        pendingFramingReanchor = false
        tracker.reset()
        // Cinematic closed-loop tracking: adaptive One Euro smoothing removes detector
        // jitter without lagging a walking subject; a slightly taller dead zone keeps tilt
        // calm (operators rarely chase small vertical motion); hysteresis makes each
        // correction one deliberate glide back to the framing target.
        tracker.minCommandInterval = 0.05
        tracker.smoothingEnabled = true
        tracker.smoothingMinCutoff = 0.9
        tracker.smoothingBeta = 3.0
        tracker.deadZoneWidth = 0.16
        tracker.deadZoneHeight = 0.22
        tracker.settleZoneFraction = 0.30
        tracker.gain = 0.90
        framingTarget = tracker.framingTarget

        if let initialTarget {
            tracker.setInitialTarget(initialTarget)
            detector.setTrackedObjectRect(initialTarget)
            previewSubjectBox = initialTarget
            followStatus = .following
        } else {
            detector.setTrackedObjectRect(nil)
            previewSubjectBox = nil
            followStatus = .searching
        }

        dispatchGate.update(enabled: true, generation: controlGeneration)
        startStaleMonitor()
    }

    private func endAutomaticFollowForManualControl() {
        bumpGeneration()
        staleCheckTask?.cancel(); staleCheckTask = nil
        followCommandTask?.cancel(); followCommandTask = nil
        isMicroAdjustingWhileTracking = false
        pendingFramingReanchor = false
        trackingMode = .off
        followStatus = .idle
        previewSubjectBox = nil
        tracker.reset()
        framingTarget = tracker.framingTarget
        detector.setTrackedObjectRect(nil)
    }

    private func bumpGeneration() {
        controlGeneration &+= 1
        dispatchGate.update(enabled: false, generation: controlGeneration)
        detector.setGeneration(controlGeneration)
    }

    private func startStaleMonitor() {
        staleCheckTask?.cancel()
        let gen = controlGeneration
        staleCheckTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self, self.controlGeneration == gen, self.trackingMode == .onDevicePersonFollow else { return }
                guard !self.isMicroAdjustingWhileTracking else { continue }
                let now = self.nowProvider()
                if let decision = self.tracker.evaluateStaleness(at: now) {
                    self.applyDecision(decision, generation: gen)
                }
            }
        }
    }

    private func handleDetections(_ boxes: [CGRect], at timestamp: Double, generation: UInt64, receivedAt: Double? = nil) {
        guard generation == controlGeneration, trackingMode == .onDevicePersonFollow else { return }
        let now = receivedAt ?? nowProvider()
        // Reject expired frames whose detection completed after staleTimeout so
        // delayed Vision work never steers the camera from stale positions.
        if now - timestamp > tracker.staleTimeout {
            if !isMicroAdjustingWhileTracking, let staleDecision = tracker.evaluateStaleness(at: now) {
                applyDecision(staleDecision, generation: generation)
            }
            return
        }

        let previousBox = previewSubjectBox ?? tracker.trackedBox
        let decision = tracker.update(candidates: boxes, at: timestamp)

        // While the user is holding an arrow button to micro-adjust framing, keep the
        // preview outline live without fighting their manual gimbal movement.
        if isMicroAdjustingWhileTracking {
            if let box = decision.subjectBox {
                previewSubjectBox = box
            } else if decision.status != .ambiguous, let closest = Self.closestCandidate(in: boxes, to: previousBox) {
                tracker.setInitialTarget(closest)
                previewSubjectBox = closest
            }
            return
        }

        // On the first valid subject frame after releasing a micro-adjustment, anchor
        // the framing target to the subject's new position so tracking preserves the adjustment.
        if pendingFramingReanchor {
            pendingFramingReanchor = false
            let anchoredBox: CGRect?
            if let box = decision.subjectBox {
                anchoredBox = box
            } else if decision.status != .ambiguous, let closest = Self.closestCandidate(in: boxes, to: previousBox) {
                tracker.setInitialTarget(closest)
                anchoredBox = closest
            } else {
                anchoredBox = nil
            }

            if let box = anchoredBox {
                tracker.anchorFramingTarget(to: box)
                framingTarget = tracker.framingTarget
                previewSubjectBox = box
                followStatus = .centered
                cameraControlLogger.info("CAMERA: re-anchored framingTarget=(\(self.framingTarget.x, format: .fixed(precision: 2)), \(self.framingTarget.y, format: .fixed(precision: 2)))")
                return
            }
        }

        applyDecision(decision, generation: generation)
    }

    private static func closestCandidate(in boxes: [CGRect], to referenceBox: CGRect?) -> CGRect? {
        guard !boxes.isEmpty else { return nil }
        let ref = referenceBox.map { CGPoint(x: $0.midX, y: $0.midY) } ?? CGPoint(x: 0.5, y: 0.5)
        return boxes.min { lhs, rhs in
            hypot(Double(lhs.midX - ref.x), Double(lhs.midY - ref.y))
                < hypot(Double(rhs.midX - ref.x), Double(rhs.midY - ref.y))
        }
    }

    private func applyDecision(_ decision: PersonFollowDecision, generation: UInt64) {
        guard generation == controlGeneration else { return }
        followStatus = decision.status
        previewSubjectBox = decision.subjectBox
        guard let adapter else { return }

        if decision.shouldStopMovement {
            if capabilities.supportsAbsolutePanTilt {
                // Absolute gimbals stream a jerk-limited velocity profile, so a zero target
                // eases the move out like a fluid head instead of slamming to a halt. The
                // adapter still settles to zero on its own if commands stop arriving.
                // Chained after the previous command so an older non-zero velocity can
                // never land after this settle.
                let previous = followCommandTask
                previous?.cancel()
                followCommandTask = Task { [weak self] in
                    await previous?.value
                    guard let self, self.controlGeneration == generation else { return }
                    do { try await adapter.setTrackingVelocity(pan: 0, tilt: 0) }
                    catch CameraControlError.cancelled { }
                    catch { self.controlError = error.localizedDescription }
                }
            } else {
                followCommandTask?.cancel()
                followCommandTask = Task { [weak self] in
                    await adapter.cancelPendingCommands()
                    do { try await adapter.stopMovement() }
                    catch CameraControlError.cancelled { }
                    catch { self?.controlError = error.localizedDescription }
                }
            }
        } else if abs(decision.panDelta) > 0.001 || abs(decision.tiltDelta) > 0.001 {
            let previous = followCommandTask
            previous?.cancel()
            let pan = decision.panDelta
            let tilt = decision.tiltDelta
            followCommandTask = Task { [weak self] in
                await previous?.value
                guard let self, !Task.isCancelled, self.controlGeneration == generation else { return }
                do { try await adapter.setTrackingVelocity(pan: pan, tilt: tilt) }
                catch CameraControlError.cancelled { }
                catch {
                    if self.controlGeneration == generation {
                        self.controlError = error.localizedDescription
                    }
                }
            }
        }
    }
}
