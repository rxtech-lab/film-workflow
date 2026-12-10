import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import Vision

nonisolated enum PersonFollowStatus: String, Codable, Sendable, Equatable {
    case idle
    case searching
    case following
    case centered
    case targetLost
    case ambiguous
    case stale

    var displayLabel: String {
        switch self {
        case .idle: "Off"
        case .searching: "Looking for subject…"
        case .following: "Tracking subject"
        case .centered: "Locked on target"
        case .targetLost: "Subject out of frame"
        case .ambiguous: "Multiple people crossing — holding still"
        case .stale: "Detection paused — holding still"
        }
    }
}

nonisolated struct PersonFollowDecision: Equatable, Sendable {
    var status: PersonFollowStatus
    /// Normalized subject outline in top-left camera frame coordinates (`0...1`),
    /// or `nil` when no unambiguous subject is tracked.
    var subjectBox: CGRect?
    /// Steering nudge / velocity in `[-1, 1]` for pan (+ right) and tilt (+ up). Zero means hold still.
    var panDelta: Double = 0
    var tiltDelta: Double = 0
    /// True when the controller must actively stop any in-flight movement.
    var shouldStopMovement: Bool = false

    func previewOutline(mirrored: Bool) -> CGRect? {
        guard let box = subjectBox else { return nil }
        guard mirrored else { return box }
        return CGRect(x: max(0, 1.0 - box.maxX), y: box.minY, width: box.width, height: box.height)
    }
}

/// One Euro low-pass filter (Casiez et al.): heavy smoothing while the signal is slow
/// (kills detector jitter on a standing subject) and low lag while it moves fast
/// (keeps up with a walking subject). Time-based, so it is robust to uneven frame cadence.
nonisolated struct OneEuroFilter: Sendable {
    var minCutoff: Double
    var beta: Double
    var derivativeCutoff: Double = 1.0

    private var lastValue: Double?
    private var lastDerivative: Double = 0
    private var lastTime: Double?

    init(minCutoff: Double, beta: Double, derivativeCutoff: Double = 1.0) {
        self.minCutoff = minCutoff
        self.beta = beta
        self.derivativeCutoff = derivativeCutoff
    }

    mutating func reset(to value: Double? = nil, at time: Double? = nil) {
        lastValue = value
        lastDerivative = 0
        lastTime = value == nil ? nil : time
    }

    mutating func filter(_ value: Double, at time: Double) -> Double {
        guard let previous = lastValue, let previousTime = lastTime else {
            lastValue = value
            lastTime = time
            lastDerivative = 0
            return value
        }
        let dt = time - previousTime
        guard dt > 1e-4 else { return previous }
        let rawDerivative = (value - previous) / dt
        let derivative = lastDerivative + Self.alpha(cutoff: derivativeCutoff, dt: dt) * (rawDerivative - lastDerivative)
        let cutoff = minCutoff + beta * abs(derivative)
        let filtered = previous + Self.alpha(cutoff: cutoff, dt: dt) * (value - previous)
        lastValue = filtered
        lastDerivative = derivative
        lastTime = time
        return filtered
    }

    private static func alpha(cutoff: Double, dt: Double) -> Double {
        let tau = 1.0 / (2.0 * Double.pi * max(1e-3, cutoff))
        return 1.0 / (1.0 + tau / dt)
    }
}

/// Pure, deterministic single-subject tracker and steering controller.
/// Operates on normalized top-left bounding boxes (`0...1`) after EXIF orientation
/// has been applied by Vision. Preview mirroring never flips physical steering.
nonisolated struct PersonFollowTracker: Sendable {
    var deadZoneWidth: Double = 0.24
    var deadZoneHeight: Double = 0.28
    var maxMatchDistance: Double = 0.28
    var ambiguityDistanceMargin: Double = 0.08
    var crossingOverlapThreshold: Double = 0.22
    var staleTimeout: Double = 0.75
    var minCommandInterval: Double = 0.18
    var maxPanStep: Double = 0.25
    var maxTiltStep: Double = 0.20
    var gain: Double = 0.65
    /// Once an axis starts recentering it keeps steering until the subject is within this
    /// fraction of the dead zone (hysteresis), so the camera glides all the way back to the
    /// framing target instead of stuttering on/off at the dead-zone edge.
    var settleZoneFraction: Double = 0.35
    /// Enables adaptive One Euro smoothing of the subject center (off = raw detections).
    var smoothingEnabled: Bool = false
    /// One Euro minimum cutoff (Hz): lower = steadier while the subject is still.
    var smoothingMinCutoff: Double = 0.9
    /// One Euro speed coefficient: higher = less lag while the subject moves quickly.
    var smoothingBeta: Double = 3.0
    /// Desired subject center in unmirrored top-left normalized camera coordinates (`0.5, 0.5` = frame center).
    /// Shifted when the user micro-adjusts framing while tracking is active.
    var framingTarget: CGPoint = CGPoint(x: 0.5, y: 0.5)

    private(set) var trackedBox: CGRect?
    private var filterX = OneEuroFilter(minCutoff: 0.9, beta: 3.0)
    private var filterY = OneEuroFilter(minCutoff: 0.9, beta: 3.0)
    private var panEngaged = false
    private var tiltEngaged = false
    private(set) var lastDetectionTime: Double?
    private(set) var lastCommandTime: Double = -.infinity
    private(set) var status: PersonFollowStatus = .idle

    var hasCustomFramingTarget: Bool {
        abs(framingTarget.x - 0.5) > 0.015 || abs(framingTarget.y - 0.5) > 0.015
    }

    mutating func reset(preserveFramingTarget: Bool = false) {
        trackedBox = nil
        resetMotionState()
        lastDetectionTime = nil
        lastCommandTime = -.infinity
        status = .idle
        if !preserveFramingTarget {
            framingTarget = CGPoint(x: 0.5, y: 0.5)
        }
    }

    mutating func setInitialTarget(_ box: CGRect) {
        trackedBox = box
        resetMotionState(seed: box)
        lastCommandTime = -.infinity
        status = .following
    }

    mutating func anchorFramingTarget(to box: CGRect) {
        let clampedX = max(0.18, min(0.82, Double(box.midX)))
        let clampedY = max(0.18, min(0.82, Double(box.midY)))
        framingTarget = CGPoint(x: clampedX, y: clampedY)
        resetMotionState(seed: box, at: lastDetectionTime)
        lastCommandTime = -.infinity
    }

    mutating func resetFramingTarget() {
        framingTarget = CGPoint(x: 0.5, y: 0.5)
        lastCommandTime = -.infinity
    }

    private mutating func resetMotionState(seed box: CGRect? = nil, at time: Double? = nil) {
        filterX = OneEuroFilter(minCutoff: smoothingMinCutoff, beta: smoothingBeta)
        filterY = OneEuroFilter(minCutoff: smoothingMinCutoff, beta: smoothingBeta)
        if let box, let time {
            filterX.reset(to: Double(box.midX), at: time)
            filterY.reset(to: Double(box.midY), at: time)
        }
        panEngaged = false
        tiltEngaged = false
    }

    /// Converts Vision normalized bounding boxes (origin bottom-left) into top-left normalized boxes.
    static func fromVisionRects(_ rects: [CGRect]) -> [CGRect] {
        rects.compactMap { rect in
            guard rect.width > 0.01, rect.height > 0.01 else { return nil }
            let x = max(0, min(1, rect.minX))
            let y = max(0, min(1, 1.0 - rect.maxY))
            let w = min(1.0 - x, rect.width)
            let h = min(1.0 - y, rect.height)
            guard w > 0.01, h > 0.01 else { return nil }
            return CGRect(x: x, y: y, width: w, height: h)
        }
    }

    /// Converts a top-left normalized bounding box into Vision bottom-left normalized coordinates.
    static func toVisionRect(_ rect: CGRect) -> CGRect {
        let x = max(0, min(1, rect.minX))
        let topY = max(0, min(1, rect.minY))
        let w = max(0.02, min(1.0 - x, rect.width))
        let h = max(0.02, min(1.0 - topY, rect.height))
        let visionY = max(0, min(1.0 - h, 1.0 - (topY + h)))
        return CGRect(x: x, y: visionY, width: w, height: h)
    }

    /// Evaluates a fresh list of top-left normalized bounding boxes at `timestamp`.
    mutating func update(candidates: [CGRect], at timestamp: Double) -> PersonFollowDecision {
        lastDetectionTime = timestamp

        guard !candidates.isEmpty else {
            let hadTarget = trackedBox != nil
            trackedBox = nil
            resetMotionState()
            status = hadTarget ? .targetLost : .searching
            return PersonFollowDecision(status: status, subjectBox: nil, shouldStopMovement: true)
        }

        let selected: CGRect
        if let previous = trackedBox {
            let ranked = candidates.map { box -> (box: CGRect, dist: Double, iou: Double) in
                let d = hypot(Double(box.midX - previous.midX), Double(box.midY - previous.midY))
                return (box, d, Self.iou(previous, box))
            }.sorted { lhs, rhs in
                if abs(lhs.dist - rhs.dist) > 0.0001 { return lhs.dist < rhs.dist }
                return lhs.iou > rhs.iou
            }

            let nearby = ranked.filter { $0.dist <= maxMatchDistance || $0.iou > 0.1 }
            guard let best = nearby.first else {
                trackedBox = nil
                resetMotionState()
                status = .targetLost
                return PersonFollowDecision(status: .targetLost, subjectBox: nil, shouldStopMovement: true)
            }

            // Detect ambiguity when a second person is nearly equidistant or crossing over the tracked subject.
            if nearby.count >= 2 {
                let second = nearby[1]
                let nearlyEquidistant = (second.dist - best.dist) <= ambiguityDistanceMargin
                let crossingTracked = Self.iou(best.box, second.box) >= crossingOverlapThreshold
                    || (Self.iou(previous, best.box) > 0.05 && Self.iou(previous, second.box) > 0.05)
                if nearlyEquidistant || crossingTracked {
                    panEngaged = false
                    tiltEngaged = false
                    status = .ambiguous
                    return PersonFollowDecision(status: .ambiguous, subjectBox: nil, shouldStopMovement: true)
                }
            }
            selected = best.box
        } else {
            // Start with the subject nearest the desired framing target.
            let targetX = Double(framingTarget.x)
            let targetY = Double(framingTarget.y)
            let byTarget = candidates.sorted { lhs, rhs in
                let dl = hypot(Double(lhs.midX) - targetX, Double(lhs.midY) - targetY)
                let dr = hypot(Double(rhs.midX) - targetX, Double(rhs.midY) - targetY)
                if abs(dl - dr) > 0.005 { return dl < dr }
                return (lhs.width * lhs.height) > (rhs.width * rhs.height)
            }
            selected = byTarget[0]
        }

        trackedBox = selected

        let rawCenter = CGPoint(x: selected.midX, y: selected.midY)
        let filteredCenter: CGPoint
        if smoothingEnabled {
            filterX.minCutoff = smoothingMinCutoff; filterX.beta = smoothingBeta
            filterY.minCutoff = smoothingMinCutoff; filterY.beta = smoothingBeta
            filteredCenter = CGPoint(
                x: filterX.filter(Double(rawCenter.x), at: timestamp),
                y: filterY.filter(Double(rawCenter.y), at: timestamp)
            )
        } else {
            filteredCenter = rawCenter
        }

        // Error in unmirrored camera coordinates relative to framingTarget:
        // center.x > target.x => subject is to the right of desired framing => pan right (+).
        // center.y < target.y => subject is above desired framing => tilt up (+).
        let dx = Double(filteredCenter.x) - Double(framingTarget.x)
        let dy = Double(framingTarget.y) - Double(filteredCenter.y)
        let halfW = deadZoneWidth / 2.0
        let halfH = deadZoneHeight / 2.0
        let settle = max(0.0, min(1.0, settleZoneFraction))

        // Per-axis hysteresis: engage when leaving the dead zone, release only once the
        // subject is back near the framing target. This turns edge chatter into one
        // continuous, deliberate recentering move.
        if panEngaged { panEngaged = abs(dx) > halfW * settle } else { panEngaged = abs(dx) > halfW }
        if tiltEngaged { tiltEngaged = abs(dy) > halfH * settle } else { tiltEngaged = abs(dy) > halfH }

        guard panEngaged || tiltEngaged else {
            status = .centered
            return PersonFollowDecision(status: .centered, subjectBox: selected, panDelta: 0, tiltDelta: 0, shouldStopMovement: true)
        }

        status = .following
        guard timestamp - lastCommandTime >= minCommandInterval else {
            return PersonFollowDecision(status: .following, subjectBox: selected, panDelta: 0, tiltDelta: 0, shouldStopMovement: false)
        }

        // Proportional to the full framing error (not just the overshoot past the dead zone),
        // so the move decelerates naturally as the subject approaches the target, with a
        // tanh soft-saturation instead of a hard clamp so there is no speed "corner".
        let pan = panEngaged ? Self.softSaturate(dx * gain, limit: maxPanStep) : 0
        let tilt = tiltEngaged ? Self.softSaturate(dy * gain, limit: maxTiltStep) : 0
        lastCommandTime = timestamp
        return PersonFollowDecision(status: .following, subjectBox: selected, panDelta: pan, tiltDelta: tilt, shouldStopMovement: false)
    }

    private static func softSaturate(_ value: Double, limit: Double) -> Double {
        guard limit > 0 else { return 0 }
        return limit * tanh(value / limit)
    }

    mutating func evaluateStaleness(at timestamp: Double) -> PersonFollowDecision? {
        guard let last = lastDetectionTime, timestamp - last > staleTimeout else { return nil }
        status = .stale
        return PersonFollowDecision(status: .stale, subjectBox: nil, panDelta: 0, tiltDelta: 0, shouldStopMovement: true)
    }

    private static func iou(_ a: CGRect, _ b: CGRect) -> Double {
        let inter = a.intersection(b)
        guard !inter.isNull, inter.width > 0, inter.height > 0 else { return 0 }
        let interArea = Double(inter.width * inter.height)
        let unionArea = Double(a.width * a.height + b.width * b.height) - interArea
        return unionArea > 0 ? interArea / unionArea : 0
    }
}

/// Runs Apple Vision subject tracking (`VNTrackObjectRequest` when user drags a target box,
/// or `VNDetectHumanRectanglesRequest` for automatic person follow) on a throttled background
/// queue using only the latest camera frame, discarding stale frames so detection never
/// blocks the capture pipeline or `AVAssetWriter`.
nonisolated final class WebcamPersonFollowDetector: @unchecked Sendable {
    typealias DetectionClosure = @Sendable (CVPixelBuffer, CGImagePropertyOrientation) throws -> [CGRect]

    private let queue = DispatchQueue(label: "rx.recording.vision.person-follow", qos: .utility)
    private let lock = NSLock()
    private var pendingFrame: (buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation, timestamp: Double, generation: UInt64)?
    private var isProcessing = false
    private var activeGeneration: UInt64 = 0
    private var minAnalysisInterval: Double
    private var lastAnalysisStart: Double = -.infinity
    private var _droppedAnalysisFrames = 0
    private var _processedAnalysisFrames = 0
    private let hasCustomDetect: Bool
    private let detect: DetectionClosure

    // Drag-selected object tracking state (accessed on `queue` or reset under `lock`).
    private var pendingObjectRect: CGRect?
    private var clearObjectTrackingRequested = false
    private var sequenceHandler = VNSequenceRequestHandler()
    private var trackedObjectObservation: VNDetectedObjectObservation?

    var onDetections: (@Sendable ([CGRect], Double, UInt64) -> Void)?

    var droppedAnalysisFrames: Int { lock.withLock { _droppedAnalysisFrames } }
    var processedAnalysisFrames: Int { lock.withLock { _processedAnalysisFrames } }

    init(minAnalysisInterval: Double = 0.06, detect: DetectionClosure? = nil) {
        self.minAnalysisInterval = minAnalysisInterval
        self.hasCustomDetect = detect != nil
        self.detect = detect ?? Self.defaultVisionDetect
    }

    func setGeneration(_ generation: UInt64) {
        lock.lock()
        activeGeneration = generation
        pendingFrame = nil
        lock.unlock()
    }

    /// Locks Vision object tracking onto a user-dragged top-left normalized bounding box.
    /// Pass `nil` to revert to automatic human rectangle detection.
    func setTrackedObjectRect(_ normalizedTopLeftRect: CGRect?) {
        lock.lock()
        if let rect = normalizedTopLeftRect {
            pendingObjectRect = rect
            clearObjectTrackingRequested = false
        } else {
            pendingObjectRect = nil
            clearObjectTrackingRequested = true
        }
        lock.unlock()
    }

    /// Non-blocking latest-frame-only submission from the camera video callback.
    func enqueue(sampleBuffer: CMSampleBuffer, orientation: CGImagePropertyOrientation = .up, generation: UInt64) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        enqueue(pixelBuffer: pixelBuffer, orientation: orientation, timestamp: now, generation: generation)
    }

    func enqueue(pixelBuffer: CVPixelBuffer, orientation: CGImagePropertyOrientation = .up, timestamp: Double, generation: UInt64) {
        var shouldStart = false
        lock.lock()
        guard generation == activeGeneration else {
            lock.unlock()
            return
        }
        if pendingFrame != nil {
            _droppedAnalysisFrames += 1
        }
        pendingFrame = (pixelBuffer, orientation, timestamp, generation)
        if !isProcessing {
            isProcessing = true
            shouldStart = true
        }
        lock.unlock()

        if shouldStart {
            queue.async { [weak self] in
                self?.drainLoop()
            }
        }
    }

    private func drainLoop() {
        while true {
            let next: (buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation, timestamp: Double, generation: UInt64)?
            let delay: Double
            let newObjectRect: CGRect?
            let shouldClearObject: Bool
            lock.lock()
            newObjectRect = pendingObjectRect
            pendingObjectRect = nil
            shouldClearObject = clearObjectTrackingRequested
            clearObjectTrackingRequested = false
            if let frame = pendingFrame {
                if frame.generation != activeGeneration {
                    pendingFrame = nil
                    isProcessing = false
                    lock.unlock()
                    return
                }
                let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds
                let elapsed = now - lastAnalysisStart
                if elapsed < minAnalysisInterval {
                    delay = minAnalysisInterval - elapsed
                    next = nil
                } else {
                    pendingFrame = nil
                    lastAnalysisStart = now
                    delay = 0
                    next = frame
                }
            } else {
                isProcessing = false
                lock.unlock()
                return
            }
            lock.unlock()

            if shouldClearObject {
                trackedObjectObservation = nil
                sequenceHandler = VNSequenceRequestHandler()
            } else if let rect = newObjectRect {
                let visionRect = PersonFollowTracker.toVisionRect(rect)
                trackedObjectObservation = VNDetectedObjectObservation(boundingBox: visionRect)
                sequenceHandler = VNSequenceRequestHandler()
            }

            if delay > 0 {
                Thread.sleep(forTimeInterval: delay)
                continue
            }
            guard let frame = next else { continue }

            let boxes = analyzeFrame(buffer: frame.buffer, orientation: frame.orientation)
            let valid: Bool = lock.withLock {
                _processedAnalysisFrames += 1
                return frame.generation == activeGeneration
            }
            if valid {
                onDetections?(boxes, frame.timestamp, frame.generation)
            }
        }
    }

    private func analyzeFrame(buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation) -> [CGRect] {
        if hasCustomDetect {
            return (try? detect(buffer, orientation)) ?? []
        }
        if let observation = trackedObjectObservation {
            let request = VNTrackObjectRequest(detectedObjectObservation: observation)
            request.trackingLevel = .accurate
            do {
                try sequenceHandler.perform([request], on: buffer, orientation: orientation)
                if let updated = request.results?.first as? VNDetectedObjectObservation,
                   updated.confidence >= 0.30,
                   updated.boundingBox.width > 0.01,
                   updated.boundingBox.height > 0.01 {
                    trackedObjectObservation = updated
                    return PersonFollowTracker.fromVisionRects([updated.boundingBox])
                }
            } catch {
                // Fall through and reset stale sequence handler if tracking fails.
            }
            trackedObjectObservation = nil
            sequenceHandler = VNSequenceRequestHandler()
        }
        return (try? detect(buffer, orientation)) ?? []
    }

    private static func defaultVisionDetect(pixelBuffer: CVPixelBuffer, orientation: CGImagePropertyOrientation) throws -> [CGRect] {
        let request = VNDetectHumanRectanglesRequest()
        request.upperBodyOnly = true
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: orientation, options: [:])
        try handler.perform([request])
        let visionRects = (request.results ?? []).map(\.boundingBox)
        return PersonFollowTracker.fromVisionRects(visionRects)
    }
}
