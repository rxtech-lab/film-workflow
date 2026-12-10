import Foundation

nonisolated enum CameraMoveDirection: String, CaseIterable, Codable, Sendable {
    case up = "Up"
    case down = "Down"
    case left = "Left"
    case right = "Right"
}

nonisolated enum CameraTrackingMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case off = "Off"
    case onDevicePersonFollow = "On-Device Person Follow"
    case cameraTracking = "Camera Tracking"
    var id: String { rawValue }
}

nonisolated enum BuiltInTrackingState: String, Codable, Sendable {
    case inactive
    case active
    case unchecked
    case unsupported
}

nonisolated enum CameraHardwareModel: String, Codable, Hashable, Sendable {
    case insta360Link2Pro = "Insta360 Link 2 Pro"
    case insta360Link2CPro = "Insta360 Link 2C Pro"
    case insta360Other = "Insta360 Link"

    static func classify(name: String, modelID: String?, productID: UInt16?) -> CameraHardwareModel {
        let combined = "\(name) \(modelID ?? "")".lowercased()
        if combined.contains("link 2c") { return .insta360Link2CPro }
        if combined.contains("link 2 pro") || combined.contains("link 2") { return .insta360Link2Pro }
        return .insta360Other
    }
}

/// Per-feature results from the signed-build hardware trial for a specific camera model.
/// Every control stays gated until its signed-build trial passes.
nonisolated struct CameraHardwareTrialResult: Codable, Hashable, Sendable {
    var panTiltVerified: Bool = false
    var stopVerified: Bool = false
    var centerVerified: Bool = false
    var zoomVerified: Bool = false
    var builtInTrackingReadVerified: Bool = false
    var builtInTrackingToggleVerified: Bool = false
    var summary: String = "Pending signed-build hardware trial"

    static let unverified = CameraHardwareTrialResult()

    var hasAnyVerifiedControl: Bool {
        (panTiltVerified && stopVerified) || centerVerified || zoomVerified || builtInTrackingToggleVerified
    }
}

/// Gate determining which controls are approved for release on each hardware model.
/// Unlisted models default to `.unverified` so third-party motor control stays gated
/// until verified per model while webcam recording ships independently.
nonisolated struct CameraHardwareTrialGate: Sendable {
    var resultsByModel: [CameraHardwareModel: CameraHardwareTrialResult]

    init(resultsByModel: [CameraHardwareModel: CameraHardwareTrialResult] = [:]) {
        self.resultsByModel = resultsByModel
    }

    func result(for model: CameraHardwareModel) -> CameraHardwareTrialResult {
        resultsByModel[model] ?? .unverified
    }

    /// Gate with no verified models (all hardware controls disabled).
    static let unverified = CameraHardwareTrialGate()

    /// Production default: Insta360 Link 2 Pro UVC pan/tilt, stop, center, and zoom
    /// controls are enabled; other models remain gated until verified separately.
    static let production = CameraHardwareTrialGate(resultsByModel: [
        .insta360Link2Pro: CameraHardwareTrialResult(
            panTiltVerified: true,
            stopVerified: true,
            centerVerified: true,
            zoomVerified: true,
            builtInTrackingReadVerified: false,
            builtInTrackingToggleVerified: false,
            summary: "Verified UVC pan/tilt, center, and zoom on Insta360 Link 2 Pro"
        )
    ])
}

nonisolated struct CameraControlRange: Codable, Hashable, Sendable {
    var min: Double
    var max: Double
    var step: Double
    var unit: String
}

nonisolated struct CameraControlCapabilities: Codable, Hashable, Sendable {
    var supportsPanTilt: Bool = false
    var supportsRelativePanTilt: Bool = false
    var supportsAbsolutePanTilt: Bool = false
    var supportsVerifiedStop: Bool = false
    var supportsCenter: Bool = false
    var supportsZoom: Bool = false
    var supportsBuiltInTrackingRead: Bool = false
    var supportsBuiltInTrackingToggle: Bool = false
    var panRange: CameraControlRange?
    var tiltRange: CameraControlRange?
    var zoomRange: CameraControlRange?
    var hardwareTrialStatus: String = "Unverified pending signed-build trial"
    var controlHint: String?
    var deliveryGaps: [String] = []

    var hasAnyControl: Bool {
        supportsPanTilt || supportsCenter || supportsZoom || supportsBuiltInTrackingToggle
    }

    var availableTrackingModes: [CameraTrackingMode] {
        var modes: [CameraTrackingMode] = [.off]
        if supportsPanTilt && supportsVerifiedStop { modes.append(.onDevicePersonFollow) }
        if supportsBuiltInTrackingToggle { modes.append(.cameraTracking) }
        return modes
    }

    static let empty = CameraControlCapabilities()

    static func virtualHint(_ hint: String) -> CameraControlCapabilities {
        var cap = CameraControlCapabilities()
        cap.controlHint = hint
        return cap
    }
}

nonisolated struct CameraReadableSettings: Codable, Hashable, Sendable {
    var pan: Double?
    var tilt: Double?
    var zoom: Double?
    var builtInTracking: BuiltInTrackingState = .unchecked
}

nonisolated struct CameraHardwareTrialEntry: Codable, Hashable, Sendable, Identifiable {
    var id = UUID()
    var timestamp = Date()
    var macOSVersion: String
    var deviceName: String
    var deviceModel: String
    var usbLocationID: String
    var vendorID: String
    var productID: String
    var firmwareVersion: String
    var format: String
    var feature: String
    var commandResult: String
    var visibleMovement: Bool?
    var stoppedReliably: Bool?
    var linkControllerRunning: Bool
    var recordingActive: Bool
    var notes: String = ""
}

nonisolated enum CameraControlError: LocalizedError, Sendable, Equatable {
    case notAttached
    case unsupported(String)
    case deviceNotFound(String)
    case ambiguousUSBDevice(String)
    case transportFailed(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .notAttached: "Camera control adapter is not attached."
        case .unsupported(let detail): detail
        case .deviceNotFound(let detail): detail
        case .ambiguousUSBDevice(let detail): detail
        case .transportFailed(let detail): detail
        case .cancelled: "Camera command was cancelled."
        }
    }
}

nonisolated struct USBDeviceIdentity: Codable, Hashable, Sendable {
    var locationID: UInt32?
    var vendorID: UInt16?
    var productID: UInt16?

    /// Extracts USB locationID, vendorID, and productID from macOS AVFoundation
    /// `uniqueID` (e.g. `0x142000002e1a4c04` or `0x1000002e1a4c06` when macOS
    /// omits leading zeros on `locationID`) and/or `modelID`
    /// (`UVC Camera VendorID_11802 ProductID_19462`).
    static func parse(uniqueID: String, modelID: String?) -> USBDeviceIdentity {
        var locationID: UInt32?
        var vendorID: UInt16?
        var productID: UInt16?

        let trimmed = uniqueID.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("0x") {
            let hex = String(trimmed.dropFirst(2))
            if (9...16).contains(hex.count) {
                let locLen = hex.count - 8
                let locHex = hex.prefix(locLen)
                let vidHex = hex.dropFirst(locLen).prefix(4)
                let pidHex = hex.suffix(4)
                if let loc = UInt32(locHex, radix: 16),
                   let vid = UInt16(vidHex, radix: 16),
                   let pid = UInt16(pidHex, radix: 16) {
                    locationID = loc
                    vendorID = vid
                    productID = pid
                }
            }
        }

        if let modelID {
            if vendorID == nil, let v = extractDecimal(after: "VendorID_", in: modelID), v <= UInt16.max {
                vendorID = UInt16(v)
            }
            if productID == nil, let p = extractDecimal(after: "ProductID_", in: modelID), p <= UInt16.max {
                productID = UInt16(p)
            }
        }

        return USBDeviceIdentity(locationID: locationID, vendorID: vendorID, productID: productID)
    }

    private static func extractDecimal(after marker: String, in text: String) -> UInt32? {
        guard let range = text.range(of: marker) else { return nil }
        let digits = text[range.upperBound...].prefix { $0.isNumber }
        return UInt32(digits)
    }
}

nonisolated protocol CameraControlAdapter: AnyObject, Sendable {
    var deviceID: String { get }
    var deviceName: String { get }
    var capabilities: CameraControlCapabilities { get }

    func attach() async throws -> CameraControlCapabilities
    func detach() async
    func readSettings() async throws -> CameraReadableSettings
    func startMove(direction: CameraMoveDirection, speed: Double) async throws
    func nudge(panDelta: Double, tiltDelta: Double) async throws
    func setTrackingVelocity(pan: Double, tilt: Double) async throws
    func stopMovement() async throws
    func center() async throws
    func setZoom(_ value: Double) async throws
    func setBuiltInTracking(enabled: Bool) async throws
    func readBuiltInTrackingState() async -> BuiltInTrackingState
    func cancelPendingCommands() async
    func updateCaptureContext(format: String?, recordingActive: Bool) async
    func trialLog() async -> [CameraHardwareTrialEntry]
}

extension CameraControlAdapter {
    func updateCaptureContext(format: String?, recordingActive: Bool) async {}
    func setTrackingVelocity(pan: Double, tilt: Double) async throws {
        if abs(pan) <= 0.001 && abs(tilt) <= 0.001 {
            try await stopMovement()
        } else {
            try await nudge(panDelta: pan, tiltDelta: tilt)
        }
    }
}

nonisolated enum CameraAdapterResolution: Sendable {
    case adapter(any CameraControlAdapter)
    case virtualHint(String)
    case none
}

nonisolated enum CameraAdapterRegistry {
    /// Insta360 USB Vendor ID (Arashi Vision / Insta360).
    static let insta360VendorID: UInt16 = 0x2E1A

    static func resolution(
        for source: RecordingSource,
        trialGate: CameraHardwareTrialGate = .production
    ) -> CameraAdapterResolution {
        let lowerName = source.name.lowercased()
        let lowerModel = (source.modelID ?? "").lowercased()
        let isInsta360Name = lowerName.contains("insta360") || lowerName.contains("link 2") || lowerModel.contains("insta360")
        let identity = USBDeviceIdentity.parse(uniqueID: source.id, modelID: source.modelID)

        if source.isVirtualCamera == true {
            if isInsta360Name {
                return .virtualHint("Select the physical Link 2 Pro to control movement.")
            }
            return .none
        }

        if identity.vendorID == insta360VendorID || isInsta360Name {
            return .adapter(Insta360Link2ProAdapter(source: source, trialGate: trialGate))
        }

        return .none
    }
}

/// Jerk-limited "fluid head" velocity profile for one gimbal axis.
///
/// The axis velocity follows the commanded velocity through a critically damped
/// second-order response, so acceleration is continuous (no jerk spikes) and every
/// start, speed change, and stop is an S-curve ease rather than a snap. Acceleration
/// is additionally capped so large corrections never whip the camera.
nonisolated struct CinematicAxisMotion: Sendable, Equatable {
    /// Natural frequency (rad/s) while speeding up — lower = gentler ease-in.
    var accelerationResponse: Double
    /// Natural frequency (rad/s) while slowing down — a touch higher so the camera
    /// lands cleanly instead of drifting past the subject.
    var decelerationResponse: Double
    /// Maximum axis acceleration in units/s² (same units as velocity per second).
    var maxAcceleration: Double

    private(set) var velocity: Double = 0
    private(set) var acceleration: Double = 0

    init(accelerationResponse: Double, decelerationResponse: Double, maxAcceleration: Double) {
        self.accelerationResponse = accelerationResponse
        self.decelerationResponse = decelerationResponse
        self.maxAcceleration = maxAcceleration
    }

    var isAtRest: Bool { velocity == 0 && acceleration == 0 }

    mutating func reset() {
        velocity = 0
        acceleration = 0
    }

    /// Advances the profile by `dt` seconds toward `target` velocity and returns the new velocity.
    /// Internally sub-steps so the response is independent of timer jitter.
    @discardableResult
    mutating func step(toward target: Double, dt: Double, restThreshold: Double) -> Double {
        guard dt > 0 else { return velocity }
        let subSteps = max(1, Int((dt / 0.004).rounded(.up)))
        let h = dt / Double(subSteps)
        for _ in 0..<subSteps {
            let slowingDown = abs(target) < abs(velocity) || (target * velocity < 0)
            let omega = slowingDown ? decelerationResponse : accelerationResponse
            let jerk = omega * omega * (target - velocity) - 2.0 * omega * acceleration
            acceleration = max(-maxAcceleration, min(maxAcceleration, acceleration + jerk * h))
            let previous = velocity
            velocity += acceleration * h
            // Never coast through zero when asked to stop — that would read as a bounce.
            if target == 0, previous != 0, (previous > 0) != (velocity > 0) {
                velocity = 0
                acceleration = 0
            }
        }
        if target == 0, abs(velocity) < restThreshold, abs(acceleration) < restThreshold * 4 {
            velocity = 0
            acceleration = 0
        }
        return velocity
    }
}
